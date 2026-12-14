# 06 — Shell execution (`exec_command` / unified exec) and `apply_patch`

> The two tools that do almost all the real work in a coding agent: *run a command* and *edit a file*.
> Generic dispatch (router/registry/parallelism/truncation) is in [05-tool-system.md](05-tool-system.md).
> How the sandbox wraps the spawned process is in [07-sandboxing.md](07-sandboxing.md). How
> approvals, execpolicy rules and Guardian decide whether a command may run is in
> [08-approvals-execpolicy-guardian.md](08-approvals-execpolicy-guardian.md).
>
> Paths are relative to the repo root; line numbers are from commit `35f04c93ba` (`learning-path` branch).

---

## TL;DR

- **The shell tool is a session, not a function call.** `exec_command` starts a process, waits up to
  `yield_time_ms` (default 10s, clamped 250ms–30s) and returns either the exit code or a `session_id` for a
  still-running process; `write_stdin` polls it or types into it. Up to 64 processes are kept per session,
  with LRU pruning that protects the 8 most recently used (`codex-rs/core/src/unified_exec/process_manager.rs:1846-1918`).
- **Pipes by default, PTY on request.** `tty` defaults to `false` (`codex-rs/core/src/tools/handlers/unified_exec.rs:122-124`);
  pipes give clean, deterministic output and closed stdin; a PTY is for REPLs, `ssh`, TUIs. The environment is
  forced model-friendly: `NO_COLOR=1 TERM=dumb PAGER=cat GIT_PAGER=cat LANG=C.UTF-8` (`process_manager.rs:92-103`).
- **Output is bounded at every stage:** a 1 MiB head+tail capture buffer (`codex-rs/utils/head-tail-buffer`), then
  a token-budgeted middle truncation (≤10k tokens, or less if the model asks) with a structured header.
- **`apply_patch` is a custom, line-oriented, context-anchored patch format** (`*** Begin Patch` / `*** Update File:` /
  `@@ context` / `-old` / `+new`), defined by a Lark grammar used for **constrained decoding**
  (`codex-rs/core/assets/tools/apply_patch.lark`). No line numbers; hunks are located by fuzzy context search
  (exact → rstrip → trim → Unicode-normalized; `codex-rs/apply-patch/src/seek_sequence.rs`).
- **Patches are verified before they are approved or applied** (all target files read, all hunks located,
  unified diffs computed), then executed through the same orchestrator as shell commands. Writes are **not
  transactional**: a mid-patch I/O failure leaves earlier files changed, and the tool reports exactly which.

---

## Mental model

```mermaid
sequenceDiagram
    participant M as Model
    participant H as ExecCommandHandler
    participant P as Preparation (args → argv, cwd, perms)
    participant O as ToolOrchestrator
    participant R as UnifiedExecRuntime
    participant S as spawn_process (pipe | PTY, sandbox-wrapped argv)
    participant B as Output buffers (HeadTail 1MiB)
    participant St as ProcessStore (≤64)

    M->>H: exec_command{cmd, workdir?, tty?, yield_time_ms?, sandbox_permissions?}
    H->>H: intercept apply_patch heredoc? → patch pipeline
    H->>P: parse + prepare → ["bash","-lc",cmd], approval requirement (execpolicy)
    H->>O: open_session_with_sandbox
    O->>O: approval (skip / ask user / Guardian / forbid)
    O->>R: run(attempt 1, sandbox = platform)
    R->>S: env + shell snapshot + network proxy → spawn
    S-->>R: process (+150ms early-exit sandbox-denial check)
    alt denied by sandbox & policy allows
      O->>O: ask "retry without sandbox?"
      O->>R: run(attempt 2, sandbox = none)
    end
    R-->>H: UnifiedExecProcess
    S-->>B: stdout/stderr chunks (also streamed to UI as deltas)
    H->>B: collect until exit OR yield deadline
    alt still running
      H->>St: store process, reply "Process running with session ID N"
      M->>H: write_stdin{session_id:N, chars:""}  (poll)
    else exited
      H-->>M: "Process exited with code X" + truncated output
    end
```

```mermaid
flowchart LR
    A["apply_patch freeform text<br/>(Lark-constrained)"] --> B["parse_patch<br/>lenient: strips heredoc"]
    B --> C["verify_apply_patch_args<br/>read files, seek_sequence hunks,<br/>build new content + unified diff"]
    C --> D["assess_patch_safety<br/>AutoApprove / AskUser / Reject"]
    D --> E["ToolOrchestrator<br/>approval → sandboxed FS context"]
    E --> F["apply_hunks_to_files<br/>write / delete / move<br/>record AppliedPatchDelta"]
    F --> G["Success. Updated the following files:<br/>A x<br/>M y<br/>D z"]
```

---

## Code walkthrough — Part 1: `exec_command`

### 1.1 The tool spec the model sees

`codex-rs/core/src/tools/handlers/shell_spec.rs:32-111` builds `exec_command`:

| arg | meaning |
|---|---|
| `cmd` (required) | shell command string |
| `workdir` | relative to the env cwd |
| `tty` | "True allocates a PTY for the command; false or omitted uses plain pipes." |
| `yield_time_ms` | "Wait before yielding output. Defaults to 10000 ms; effective range is 250-30000 ms." |
| `max_output_tokens` | "Defaults to 10000 tokens; larger requests may be capped by policy." |
| `shell`, `login` | override shell binary / login-shell startup |
| `sandbox_permissions` | `use_default` \| `with_additional_permissions` \| `require_escalated` |
| `justification`, `prefix_rule` | why escalation is needed; a proposed execpolicy prefix to remember (see doc 08) |

and `write_stdin{session_id, chars, yield_time_ms, max_output_tokens}` (`shell_spec.rs:113-151`), where empty
`chars` means "just poll". The output schema (`shell_spec.rs:203-235`) documents `chunk_id`, `wall_time_seconds`,
`exit_code`, `session_id`, `original_token_count`, `output`.

The **model itself can request escalation** (`sandbox_permissions: "require_escalated"` + `justification`). That's a
key Codex design idea: rather than the agent silently failing inside the sandbox, it can ask for a specific,
justified exception that goes through approval.

There's also a **one-shot** variant when unified exec is disabled by managed policy
(`codex-rs/core/src/tools/handlers/unified_exec/exec_command.rs:363-393`): it removes `tty`/`yield_time_ms`/`session_id`,
adds `timeout_ms` (default 10 s, `codex-rs/core/src/exec.rs:68`), and the description changes to
"Runs a command to completion … terminated on timeout or cancellation and cannot be resumed."

### 1.2 From JSON to argv

`ExecCommandArgs` (`codex-rs/core/src/tools/handlers/unified_exec.rs:67-90`) deserializes the call; `get_command`
(`unified_exec.rs:158-186`) chooses the shell and asks it to derive argv. `Shell::derive_exec_args`
(`codex-rs/core/src/shell.rs:24-51`):

```rust
ShellType::Zsh | ShellType::Bash | ShellType::Sh => {
    let arg = if use_login_shell { "-lc" } else { "-c" };
    vec![self.shell_path.to_string_lossy().to_string(), arg.to_string(), command.to_string()]
}
ShellType::PowerShell => { /* [-NoProfile] -Command <cmd> */ }
ShellType::Cmd => { /* /c <cmd> */ }
```

So every model command becomes `["/bin/zsh", "-lc", "<cmd>"]`. That is why **execpolicy and safety checks must
parse the script inside `bash -lc`** (the "canonicalization" problem; see doc 08) — otherwise every command would
look like "run zsh".

`PreparedExecCommand::prepare` (`codex-rs/core/src/tools/handlers/unified_exec/preparation.rs:233-347`) also:
- forces `tty = false` and sets `completion_timeout` for one-shot mode (`preparation.rs:275-284`);
- rejects escalation requests outright if the approval policy can't prompt (`preparation.rs:303-311`):
  *"approval policy is Never; reject command — you cannot ask for escalated permissions…"*;
- merges permissions the user already granted for this turn/session.

`approval_requirement` (`preparation.rs:66-131`) calls
`exec_policy.create_exec_approval_requirement_for_shell(...)` with the argv, approval policy, permission profile,
requested sandbox permissions and the model's `prefix_rule` — producing the `ExecApprovalRequirement` the
orchestrator consumes.

### 1.3 The handler: interception, then the process manager

`ExecCommandHandler::handle_call` (`exec_command.rs:182-360`) is short and shows the flow:

```rust
let parsed = ParsedExecCommand::parse(&arguments, &session, &step_context, turn_environment)?;
...
let prepared = parsed.prepare(self.lifetime)?;
...
let intercepted_patch = intercept_apply_patch(
    &prepared.resolved.command, &prepared.cwd, &prepared.turn_environment,
    context.session.clone(), Arc::clone(&context.step_context),
    context.cancellation_token.clone(), Some(&tracker), &context.call_id, "exec_command",
).await;
...
if let Some(output) = intercepted_patch {
    return Ok(boxed_tool_output(InterceptedApplyPatchOutput { ... }));
}
...
let process_id = manager.allocate_process_id().await;
...
let result = match request.prepared.completion_timeout {
    Some(timeout) => UnifiedExecProcessManager::exec_command_to_completion(request, &context, timeout).await,
    None => manager.exec_command(request, &context).await,
};
```

Notice the **apply_patch interception** (`exec_command.rs:234-272`): if the model writes
`apply_patch <<'EOF' … EOF` (or `cd dir && apply_patch <<'EOF'…`) as a *shell* command, Codex does **not** run a
shell. It parses the heredoc with tree-sitter-bash (`codex-rs/apply-patch/src/invocation.rs:380-470`) and sends it
through the patch pipeline, so patch approval and file-level permissions apply. The query is strict — any extra
redirect, argument, or leading statement returns `UnsupportedInvocation` rather than guessing
(`invocation.rs:430-448`) — because a lenient match here could be abused to disguise a different command as a patch.

Sandbox denial is converted to a **normal tool output**, not an error (`exec_command.rs:324-351`): the model sees
the denial text and exit code and can choose to retry with `require_escalated` + justification.

### 1.4 Process manager → orchestrator → runtime → spawn

`UnifiedExecProcessManager::open_session_with_sandbox` (`codex-rs/core/src/unified_exec/process_manager.rs:1596-1683`)
builds the environment and delegates policy to the orchestrator:

```rust
let local_policy_env = create_env(shell_environment_policy, None);
let mut env = local_policy_env.clone();
env.insert(CODEX_THREAD_ID_ENV_VAR.to_string(), context.session.thread_id.to_string());
set_tool_call_id_env_var(&mut env, Some(&context.call_id));
inject_session_env(&mut env, context.session.session_id());
inject_apply_patch_env(&mut env);
...
let mut env = apply_unified_exec_env(env);   // NO_COLOR, TERM=dumb, PAGER=cat, ...
...
let mut orchestrator = ToolOrchestrator::new();
let mut runtime = UnifiedExecRuntime::new(self);
let exec_approval_requirement = prepared.approval_requirement(&context.session, &context.step_context).await;
...
let result = orchestrator.run(&mut runtime, &req, &tool_ctx).await
```

`create_env` applies the user's `shell_environment_policy` (inherit all/core/none, include/exclude patterns,
explicit `set`) — the place where secrets like `*_TOKEN` can be filtered out of the child's environment.

The runtime (`codex-rs/core/src/tools/runtimes/unified_exec.rs:228-673`) does the platform-specific heavy lifting
for one attempt: obtain a **shell snapshot** (below), wire a **network proxy** if the sandbox needs managed
network, then build a sandbox-transformed `ExecRequest` (`attempt.env_for(...)`, `unified_exec.rs:631-645`) and
launch it (`unified_exec.rs:650-667`). Locally that ends in `codex_sandboxing::spawn_process`
(`codex-rs/sandboxing/src/spawn.rs:55-156`):

```rust
let spawned = if tty {
    codex_utils_pty::pty::spawn_process(request.program, request.args, request.cwd,
        request.env, request.arg0, TerminalSize::default(), request.inherited_fds).await
} else if request.stdin_open {
    codex_utils_pty::pipe::spawn_process(...).await
} else {
    codex_utils_pty::pipe::spawn_process_no_stdin(...).await
};
```

(`request.program/args` are already the *sandbox wrapper* argv — e.g. `codex-linux-sandbox … -- bash -lc cmd`
or `/usr/bin/sandbox-exec -p <profile> …`; doc 07.) Remote environments and some snapshot cases instead go to
an **exec-server** over JSON-RPC (`process_manager.rs:1481-1518`), which runs the same PTY code on the other machine.

Right after launch, `with_launch_failure_events` calls `check_for_early_sandbox_denial`
(`codex-rs/core/src/tools/runtimes/unified_exec/launch.rs:41`, `codex-rs/core/src/unified_exec/process.rs:370-433`):
if the process exits within **150 ms** (`EARLY_EXIT_GRACE_PERIOD`) with a failure that looks like a sandbox
denial (`codex-rs/sandboxing/src/denial.rs:13-42`: keyword scan for "operation not permitted", "read-only file
system", "landlock", "seccomp"…, exit 128+SIGSYS, but *not* 2/126/127), it becomes `SandboxErr::Denied`, which is
what triggers the orchestrator's escalate-and-retry branch.

### 1.5 Process hygiene: process groups and kill semantics

`codex-rs/utils/pty/src/process_group.rs:1-18` documents the contract:

- `setpgid(0,0)` in `pre_exec` → the child leads its own process group;
- `setsid()` for non-interactive children so they don't inherit the controlling TTY;
- `PR_SET_PDEATHSIG(SIGTERM)` on Linux so children die if Codex dies;
- termination uses `killpg(pgid, SIGKILL)` — killing grandchildren too (`process_group.rs:100-135`).

Why it matters: `bash -lc "npm run dev"` spawns node which spawns workers; killing only `bash` leaks orphans that
hold ports and files. Process-group kill is the minimum viable cleanup.

### 1.6 Collecting output: yield, deadline, head/tail

Output from the child is appended to two `HeadTailBuffer<1 MiB>`s (`process.rs:44-56`): `pending` (what the next
poll returns) and `transcript` (the whole run, for the completion event). The buffer keeps the first 512 KiB and the
last 512 KiB and counts omitted bytes (`codex-rs/utils/head-tail-buffer/src/lib.rs:1-60`).

`exec_command_inner` (`process_manager.rs:562-…`) computes the deadline (`process_manager.rs:759-768`):

```rust
let yield_time_ms = clamp_yield_time(prepared.yield_time_ms);   // 250..=30_000 (Windows floor 10s)
let wait = completion.as_ref().map_or_else(
    || Duration::from_millis(yield_time_ms),
    |completion| completion.timeout,
);
let deadline = start.checked_add(wait)...;
```

and `collect_output_until_deadline` (`process_manager.rs:1696-1785`) loops: drain `pending`; if empty and the process
has exited and output is closed → stop; if the deadline passed → stop; after exit, wait at most 50 ms
(`POST_EXIT_CLOSE_WAIT_CAP`) for trailing output. Two details worth stealing:

```rust
// Subscribe before draining. If closure races the drain, wake and
// drain again so the last chunk cannot land between an empty read and exit.
let notified = output_notify.notified();
let closed = output_closed.is_cancelled();
let drained_output = std::mem::take(&mut output_buffer.lock().await.pending);
```

— the classic lost-wakeup fix; and the `pause_state` receiver: while an approval or elicitation is pending, the
yield deadline is *extended by the paused time* (`process_manager.rs:1717-1723`), so a user taking 20 s to answer a
prompt doesn't make the command look like it hung.

If the process is still alive at the deadline, it's stored (`ProcessStore`) and the reply header says
`Process running with session ID N` (`codex-rs/core/src/tools/context.rs:616-618`). The UI separately receives
streamed `ExecCommandOutputDelta` events (8 KiB chunks, capped count; `codex-rs/core/src/unified_exec/async_watcher.rs:41-63`).

### 1.7 `write_stdin`: polling, typing, interrupting

`write_stdin_inner` (`process_manager.rs:1019-…`) looks up the process, then (`process_manager.rs:1138-1156`):

```rust
if has_input && !remote_exited {
    if !tty {
        if request.input == INTERRUPT {          // "\u{3}"  (Ctrl-C)
            process.interrupt().await?;
        } else {
            return Err(UnifiedExecError::StdinClosed);
        }
    } else if let Err(err) = process.write(request.input.as_bytes()).await && !process.has_exited() {
        ...
    }
}
```

So non-PTY sessions have **closed stdin** (no accidental hangs on `read`), but the model can still send `\x03` to
interrupt. Empty polls wait longer (≥5 s, up to the background-terminal max of 300 s;
`codex-rs/core/src/unified_exec/mod.rs:69-74`) so a model babysitting a long build doesn't burn a turn every 250 ms.
Stdin to an *escalated* (unsandboxed) process can itself require approval (`unified_exec/stdin_approval.rs`), because
typing into a privileged shell is equivalent to running new commands with those privileges.

### 1.8 Shell snapshots

Running a login shell (`-lc`) on every command is slow (sourcing `.zshrc` can take seconds) and non-deterministic.
Codex captures a **snapshot** of the user's shell environment (functions, aliases, exported vars) once per session
(`codex-rs/core/src/shell_snapshot.rs`, retained 3 days) and wraps commands to source it
(`maybe_wrap_shell_lc_with_snapshot`, `codex-rs/core/src/tools/runtimes/mod.rs:286`), re-applying Codex-owned
overrides (proxy env, PATH prepends) afterwards. Faster, and the user's `nvm`/`pyenv` setup still works.

---

## Code walkthrough — Part 2: `apply_patch`

### 2.1 The format and its grammar

`codex-rs/core/assets/tools/apply_patch.lark` (the entire grammar):

```lark
start: begin_patch hunk+ end_patch
begin_patch: "*** Begin Patch" LF
end_patch: "*** End Patch" LF?

hunk: add_hunk | delete_hunk | update_hunk
add_hunk: "*** Add File: " filename LF add_line+
delete_hunk: "*** Delete File: " filename LF
update_hunk: "*** Update File: " filename LF change_move? change?

filename: /(.+)/
add_line: "+" /(.*)/ LF -> line

change_move: "*** Move to: " filename LF
change: (change_context | change_line)+ eof_line?
change_context: ("@@" | "@@ " /(.+)/) LF
change_line: ("+" | "-" | " ") /(.*)/ LF
eof_line: "*** End of File" LF
```

Example (from the portable fixtures, `codex-rs/apply-patch/tests/fixtures/scenarios/003_multiple_chunks/patch.txt`):

```
*** Begin Patch
*** Update File: multi.txt
@@
-line2
+changed2
@@
-line4
+changed4
*** End Patch
```

Properties that make it LLM-friendly:
- **No line numbers** (unified diff's `@@ -12,7 +12,8 @@` are exactly what models get wrong).
- **File operations are explicit** (Add/Delete/Update/Move) instead of `/dev/null` conventions.
- `@@ <context>` takes **one anchor line** (e.g. `class Foo:` / `def bar():`) to disambiguate repeated snippets.
- Full file creation is just `*** Add File:` with `+` lines — no separate "write file" tool needed.

The tool is registered as a **freeform/custom tool with this grammar** (`codex-rs/core/src/tools/handlers/apply_patch_spec.rs:9-28`):

```rust
ToolSpec::Freeform(FreeformTool {
    name: "apply_patch".to_string(),
    description: "The `apply_patch` tool can be used to edit files. This is a FREEFORM tool, so do not wrap the patch in JSON.".to_string(),
    defer_loading: None,
    format: FreeformToolFormat { r#type: "grammar".to_string(), syntax: "lark".to_string(), definition },
})
```

Because the provider constrains sampling to the grammar, **syntax errors are impossible by construction**; only
semantic errors (context not found) remain.

### 2.2 Parsing (lenient by necessity)

`parse_patch` (`codex-rs/apply-patch/src/parser.rs:140-147`) always uses `ParseMode::Lenient`; the comment
explains why (`parser.rs:150-187`): GPT-4.1 often produced `["apply_patch", "<<'EOF'\n*** Begin Patch…EOF\n"]`
via exec-style tools, where the heredoc is *not* interpreted by a shell. Lenient mode strips `<<EOF`/`<<'EOF'`/
`<<"EOF"` … `EOF` wrappers and tolerates whitespace around markers. The actual hunk parsing is done by a
`StreamingPatchParser` (`codex-rs/apply-patch/src/streaming_parser.rs`) — the same parser powers **live progress
events while the model is still streaming the patch** (`ApplyPatchArgumentDiffConsumer`,
`codex-rs/core/src/tools/handlers/apply_patch.rs:81-150`, throttled to one UI update per 500 ms).

Hunks become (`parser.rs:65-128`):

```rust
pub enum Hunk {
    AddFile { path: PathBuf, contents: String },
    DeleteFile { path: PathBuf },
    UpdateFile { path: PathBuf, move_path: Option<PathBuf>, chunks: Vec<UpdateFileChunk> },
}
pub struct UpdateFileChunk {
    pub change_context: Option<String>,   // the "@@ ..." anchor
    pub old_lines: Vec<String>,           // ' ' and '-' lines
    pub new_lines: Vec<String>,           // ' ' and '+' lines
    pub context_line_indices: Vec<(usize, usize)>,
    pub is_end_of_file: bool,
}
```

### 2.3 Locating hunks: `seek_sequence` (the fuzzy part)

`codex-rs/apply-patch/src/seek_sequence.rs:12-110` tries four passes of decreasing strictness, starting from the
current cursor (and from EOF for `*** End of File` chunks):

1. exact line equality;
2. equal after `trim_end()` (trailing whitespace drift);
3. equal after `trim()` (indentation drift);
4. equal after normalizing Unicode punctuation — en/em dashes → `-`, curly quotes → `'`/`"`, NBSP & friends → space.

```rust
fn normalise(s: &str) -> String {
    s.trim().chars().map(|c| match c {
        '\u{2010}' | '\u{2011}' | '\u{2012}' | '\u{2013}' | '\u{2014}' | '\u{2015}' | '\u{2212}' => '-',
        '\u{2018}' | '\u{2019}' | '\u{201A}' | '\u{201B}' => '\'',
        '\u{201C}' | '\u{201D}' | '\u{201E}' | '\u{201F}' => '"',
        '\u{00A0}' | '\u{2002}' | ... | '\u{3000}' => ' ',
        other => other,
    }).collect::<String>()
}
```

Pass 4 exists because models "helpfully" emit ASCII where the file has typographic characters (and vice versa).
The first match wins — there's no ambiguity detection, so the `@@` anchor and the cursor (hunks must be in file
order) are what keep it from editing the wrong occurrence.

`compute_replacements` (`codex-rs/apply-patch/src/file_update.rs:60-166`):
- seeks the `@@` anchor line first, moves the cursor past it;
- pure insertions (`old_lines` empty) append at EOF;
- if the match fails and the pattern ends with an empty line (the trailing-newline sentinel), retries without it;
- **keeps original context lines in place** rather than rewriting them, so mixed line endings and exact bytes in
  context survive (`file_update.rs:120-147`);
- fails with `Failed to find expected lines in <path>:\n<old lines>` — an error message designed for the model to
  read and self-correct (usually by re-reading the file).

Line endings are preserved (`codex-rs/apply-patch/src/text_file.rs`; fixtures `023_preserves_crlf_line_endings`,
`024_preserves_mixed_line_endings`), signalled by the env var injected in `inject_apply_patch_env`
(`codex-rs/core/src/exec_env.rs:76-82`) so older binaries behave the same.

### 2.4 Verify → assess safety → orchestrate

The core handler (`codex-rs/core/src/tools/handlers/apply_patch.rs:304-336`) receives `ToolPayload::Custom`,
then `prepare_patch_request` → `verify_apply_patch_args` (`codex-rs/apply-patch/src/invocation.rs:172-236`):

```rust
for hunk in hunks {
    let path = hunk.resolve_path(cwd)?;
    if changes.contains_key(&path) {
        return Err(ParseError::InvalidPatchError(format!(
            "multiple operations target {}", path.inferred_native_path_string())).into());
    }
    match hunk {
        Hunk::AddFile { contents, .. } => { changes.insert(path, ApplyPatchFileChange::Add { content: contents }); }
        Hunk::DeleteFile { .. } => { let content = fs.read_file_text(&path, Default::default(), sandbox).await...; }
        Hunk::UpdateFile { move_path, chunks, .. } => {
            let ApplyPatchFileUpdate { unified_diff, content: contents, .. } =
                unified_diff_from_chunks(&path, &chunks, fs, sandbox).await?;
            ...
```

So **before asking anyone**, Codex knows the exact post-patch content and a unified diff for every file. That
diff is what the user approves (and what Guardian reviews), and it's computed through the *sandboxed*
filesystem abstraction (reads outside the allowed roots fail here).

`prepare_verified_patch` (`apply_patch.rs:617-675`) computes which paths need write permission
(`write_permissions_for_paths`) and the approval requirement via `assess_patch_safety`
(`codex-rs/core/src/apply_patch.rs:15-47`): `AutoApprove` → `Skip`, `AskUser` → `NeedsApproval`,
`Reject{reason}` → error to the model (details in doc 08: e.g., writes inside writable roots auto-approve under
`on-request`; writes outside need approval; protected paths like `.git` are rejected or escalated).

Execution (`execute_prepared_patch`, `apply_patch.rs:677-716`) emits `PatchApplyBegin`, runs the
`ToolOrchestrator` with `ApplyPatchRuntime`, then emits `PatchApplyEnd` with the **actually committed** delta.

### 2.5 Applying (in-process, sandboxed FS, not transactional)

`ApplyPatchRuntime::run` (`codex-rs/core/src/tools/runtimes/apply_patch.rs:173-…`) does *not* spawn a process
anymore; it calls `codex_apply_patch::apply_patch_with_options` against the environment's filesystem with a
`FileSystemSandboxContext` that encodes the allowed write roots:

```rust
let result = codex_apply_patch::apply_patch_with_options(
    &req.action.patch,
    ApplyPatchOptions {
        // Only reject links when an otherwise-required sandbox was bypassed.
        // Executor-managed sandboxes can have SandboxType::None.
        follow_symlinks: attempt.sandbox_requested
            || !attempt.manager.should_sandbox(attempt.permissions, self.sandbox_preference(),
                                                attempt.enforce_managed_network),
    },
    &req.action.cwd, &mut stdout, &mut stderr, fs.as_ref(), sandbox.as_ref(),
).await;
```

The `follow_symlinks` rule is a symlink-escape defense: if the sandbox was bypassed after approval, the patch
refuses to follow symlinks (a link in the repo pointing at `~/.ssh/authorized_keys` would otherwise turn an approved
"edit `config`" into an edit of something else). Tests: `codex-rs/apply-patch/tests/suite/no_follow.rs`.

`apply_hunks_to_files` (`codex-rs/apply-patch/src/lib.rs:438-…`) applies hunks **sequentially**, recording an
`AppliedPatchDelta` (with overwritten/deleted content for undo) and creating missing parent dirs
(`lib.rs:765-…`). If a later hunk fails, earlier writes stay — fixture
`015_failure_after_partial_success_leaves_changes` pins this for the standalone binary. In the agent path most such
failures are caught earlier by verification, and the runtime reports the committed delta even on failure
(`runtimes/apply_patch.rs:228-235`) so the UI/turn diff tracker reflect reality. Success output:

```
Success. Updated the following files:
A src/new.rs
M src/lib.rs
D old.txt
```

(`codex-rs/apply-patch/src/lib.rs:826-841`). On sandbox denial the orchestrator can retry the *same* edits with
approval (`orchestrator.rs:460-469`: "A patch retries the same edits").

### 2.6 `apply_patch` inside the shell: the arg0 trick

Models trained on older harnesses still run `apply_patch` as a shell command. Codex makes that work *inside* the
sandbox without installing anything: at startup `codex-rs/arg0` creates a temp dir with an `apply_patch` symlink
to the Codex binary and prepends it to `PATH` (`codex-rs/arg0/src/lib.rs:352-440`); when the binary is invoked as
`apply_patch` it dispatches to `codex_apply_patch::main()` (`arg0/src/lib.rs:109-111`). Same trick for
`codex-linux-sandbox`. (And as shown in 1.3, the common heredoc form is intercepted before a shell even starts.)

---

## Design decisions & trade-offs

**PTY vs pipes.**
| | Pipes (default) | PTY (`tty: true`) |
|---|---|---|
| Output | clean, separate streams possible, no ANSI (with `TERM=dumb`, `NO_COLOR`) | merged, may contain control sequences, `\r` progress bars |
| Programs that require a TTY (`ssh`, `python` REPL, `vim`, `top`, password prompts) | misbehave or buffer | work |
| Stdin | closed → no hangs waiting for input | open → model can type |
| Buffering | many programs block-buffer stdout when not a TTY (late output) | line-buffered |
| Risk | low | interactive programs can wait forever; terminal query responses needed (`respond_to_terminal_queries`, `spawn.rs:57-63`) |

Codex defaults to pipes and lets the model opt in — the right default for an agent whose consumer is an LLM.

**Session-based shell vs one-shot.** One-shot (`subprocess.run(timeout=…)`) is simpler but can't handle dev servers,
watchers, REPLs or long builds; the model either times out or blocks a whole turn. Unified exec turns "long-running"
into a first-class concept: yield after N ms, return a handle, poll later. Cost: process-lifetime management
(store cap, LRU pruning, cleanup on shutdown, approval for stdin into escalated sessions). SWE-agent and early
OpenHands used a persistent bash session with output markers; Claude Code's Bash tool is one-shot with a timeout
plus explicit `run_in_background` + output polling.

**Custom patch format vs unified diff vs search/replace vs whole-file rewrite.**
- *Unified diff:* models hallucinate line numbers/counts; strict `patch`/`git apply` reject on any drift. Aider
  measured this: unified diffs work only when line numbers are dropped and matching is flexible.
- *Search/replace blocks (Aider's `<<<<<<< SEARCH`, Claude Code's `Edit{old_string,new_string}`):* simple and robust;
  require an exact (Claude Code: unique) match, which forces the model to include enough context; one edit per
  block/call; needs JSON escaping when sent as a function argument.
- *Whole-file rewrite:* trivially robust, but output tokens scale with file size and models silently drop code.
- *Codex `apply_patch`:* diff-like, multi-file, multi-hunk, add/delete/move in one atomic-looking call; anchored
  by context + optional `@@` symbol line; fuzzy whitespace/Unicode matching; grammar-constrained so it's always
  well-formed. The trade-off is that it's a format the model must be **trained** on — which OpenAI can do, and
  others can't easily. First-match semantics can also edit the wrong duplicate if context is thin.

**Verify-then-approve.** Computing the full new content before approval gives reviewers an exact diff and avoids
"approve then fail halfway". The cost is a TOCTOU window (file may change between verification and write); Codex
accepts it because the agent is the main writer in the workspace.

**In-process patch application with a sandboxed FS context** (instead of spawning a sandboxed helper per patch):
lower latency and works identically for remote executors; the trade-off is that enforcement for patches lives
in Codex's FS layer rather than the kernel — which is why symlink following is disabled whenever the sandbox is bypassed.

**Model-friendly environment** (`TERM=dumb`, `NO_COLOR`, pagers → `cat`, `LANG=C.UTF-8`): prevents the single most
common agent hang (`git log` opening `less`) and reduces junk tokens.

---

## Failure modes & edge cases

| Scenario | Behavior / mitigation |
|---|---|
| Command waits on stdin (`read`, `git commit` without `-m`, `npm init`) | pipes mode: stdin closed → EOF immediately; PTY mode: model sees the prompt and can `write_stdin` or `\x03` |
| Pager opens (`git log`, `man`) | `PAGER=cat GIT_PAGER=cat GH_PAGER=cat` |
| Dev server never exits | yields after `yield_time_ms` with a `session_id`; keeps running; poll or interrupt later |
| Process ignores SIGINT | termination escalates to process-group `SIGKILL` |
| Orphaned grandchildren | process groups + `PR_SET_PDEATHSIG` |
| 100k-line output | 1 MiB head/tail capture + ≤10k-token middle truncation; header reports `Original token count` |
| Too many background processes | cap 64; LRU prune preferring exited, protecting the 8 most-recent |
| Approval prompt takes 30s | yield deadline paused for the wait |
| Command denied by sandbox *after* 150 ms (e.g. writes at the end of a build) | no automatic escalation for the live session; model sees the error text and can rerun with `require_escalated` |
| Sandbox-denial heuristic false positive (a test prints "permission denied") | may offer an unnecessary "retry without sandbox?" prompt; exit codes 2/126/127 are excluded to reduce noise |
| `bash -lc` sources a broken `.zshrc` | shell snapshot isolates most of this; errors appear in output |
| Patch context not found | error lists the expected lines → model re-reads the file and retries |
| Duplicate snippet in file | first match after cursor wins → use `@@ def name` anchor; no ambiguity error (unlike Claude Code's uniqueness check) |
| Same file targeted twice in a patch | rejected: "multiple operations target …" |
| Partial failure mid-patch | earlier files stay changed; committed delta is reported |
| Symlink pointing outside workspace | sandboxed FS context checks; symlinks not followed when sandbox bypassed |
| Model wraps patch in heredoc / JSON | lenient parsing for heredoc; JSON-wrapping prevented by the grammar |
| `apply_patch` via shell with extra redirects/args | `UnsupportedInvocation` error rather than guessing |

---

## Replicate it

### A. A resumable shell tool (Python, asyncio)

```python
import asyncio, os, signal, itertools, time

SAFE_ENV = {"NO_COLOR": "1", "TERM": "dumb", "PAGER": "cat", "GIT_PAGER": "cat", "LANG": "C.UTF-8"}
MAX_BYTES, MAX_PROCS = 1 << 20, 64

class HeadTail:
    def __init__(self, cap=MAX_BYTES): self.cap, self.head, self.tail, self.omitted = cap, bytearray(), bytearray(), 0
    def push(self, b: bytes):
        room = self.cap // 2 - len(self.head)
        self.head += b[:max(room, 0)]; rest = b[max(room, 0):]
        self.tail += rest
        if len(self.tail) > self.cap // 2:
            drop = len(self.tail) - self.cap // 2; self.omitted += drop; del self.tail[:drop]
    def take(self) -> bytes:
        out = bytes(self.head) + (f"\n…{self.omitted} bytes omitted…\n".encode() if self.omitted else b"") + bytes(self.tail)
        self.head, self.tail, self.omitted = bytearray(), bytearray(), 0
        return out

class Proc:
    def __init__(self, p): self.p, self.pending, self.notify, self.last_used = p, HeadTail(), asyncio.Event(), time.monotonic()

class ShellSessions:
    def __init__(self, sandbox_wrap):           # sandbox_wrap(argv, cwd) -> argv  (bwrap/docker/none)
        self.procs: dict[int, Proc] = {}; self.ids = itertools.count(1); self.wrap = sandbox_wrap

    async def exec_command(self, cmd, cwd, yield_ms=10_000, max_tokens=10_000):
        yield_ms = min(max(yield_ms, 250), 30_000)
        argv = self.wrap(["bash", "-c", cmd], cwd)
        p = await asyncio.create_subprocess_exec(*argv, cwd=cwd, env={**os.environ, **SAFE_ENV},
              stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT,
              start_new_session=True)              # new process group (setsid)
        proc = Proc(p); asyncio.create_task(self._pump(proc))
        return await self._collect(proc, yield_ms, max_tokens, new_id=True)

    async def write_stdin(self, session_id, chars="", yield_ms=None, max_tokens=10_000):
        proc = self.procs[session_id]; proc.last_used = time.monotonic()
        if chars == "\x03": os.killpg(proc.p.pid, signal.SIGINT)
        elif chars: raise ValueError("stdin is closed (start with tty=true for interactive programs)")
        return await self._collect(proc, yield_ms or (5_000 if not chars else 250), max_tokens, sid=session_id)

    async def _pump(self, proc):
        while chunk := await proc.p.stdout.read(8192):
            proc.pending.push(chunk); proc.notify.set()
        proc.notify.set()

    async def _collect(self, proc, yield_ms, max_tokens, new_id=False, sid=None):
        deadline, buf = time.monotonic() + yield_ms / 1000, bytearray()
        while True:
            proc.notify.clear()                     # subscribe BEFORE draining (lost-wakeup fix)
            buf += proc.pending.take()
            if proc.p.returncode is not None and proc.p.stdout.at_eof(): break
            remaining = deadline - time.monotonic()
            if remaining <= 0: break
            try: await asyncio.wait_for(proc.notify.wait(), remaining)
            except asyncio.TimeoutError: break
        header = [f"Wall time: {yield_ms/1000:.1f}s"]   # measure real elapsed in real code
        if proc.p.returncode is not None:
            header.append(f"Process exited with code {proc.p.returncode}")
            if sid: self.procs.pop(sid, None)
        else:
            sid = sid or self._store(proc); header.append(f"Process running with session ID {sid}")
        return "\n".join(header + ["Output:", truncate_middle(buf.decode(errors='replace'), max_tokens * 4)])

    def _store(self, proc):
        if len(self.procs) >= MAX_PROCS:
            protected = set(sorted(self.procs, key=lambda k: -self.procs[k].last_used)[:8])
            victims = [k for k in sorted(self.procs, key=lambda k: self.procs[k].last_used) if k not in protected]
            victim = next((k for k in victims if self.procs[k].p.returncode is not None), victims[0])
            os.killpg(self.procs.pop(victim).p.pid, signal.SIGKILL)
        sid = next(self.ids); self.procs[sid] = proc; return sid
```

Add PTY support with `pty.openpty()` / `ptyprocess` (Python) or `node-pty` (TS), and a `kill_all()` on shutdown.

### B. An `apply_patch` implementation (core algorithm)

```python
def parse_patch(text: str) -> list[Hunk]:
    lines = text.strip().splitlines()
    if lines and lines[0].strip() in ("<<EOF", "<<'EOF'", '<<"EOF"') and lines[-1].strip().endswith("EOF"):
        lines = lines[1:-1]                                 # lenient heredoc stripping
    assert lines[0].strip() == "*** Begin Patch" and lines[-1].strip() == "*** End Patch"
    # state machine over lines: "*** Add File: p" (+lines), "*** Delete File: p",
    # "*** Update File: p" [ "*** Move to: q" ] then chunks:
    #   "@@" | "@@ ctx" starts a chunk; " x" -> old+new; "-x" -> old; "+x" -> new; "*** End of File" -> eof flag
    ...

def seek(lines, pat, start, eof=False):
    norms = [lambda s: s, str.rstrip, str.strip, lambda s: unicode_ascii(s.strip())]
    begin = max(start, len(lines) - len(pat)) if eof else start
    for f in norms:
        for i in range(begin, len(lines) - len(pat) + 1):
            if all(f(lines[i + k]) == f(p) for k, p in enumerate(pat)): return i
    return None

def apply_update(original: str, chunks) -> str:
    lines, cursor, edits = original.split("\n"), 0, []
    for c in chunks:
        if c.context:
            i = seek(lines, [c.context], cursor)
            if i is None: raise PatchError(f"Failed to find context '{c.context}'")
            cursor = i + 1
        if not c.old: edits.append((len(lines), 0, c.new)); continue
        i = seek(lines, c.old, cursor, c.eof)
        if i is None: raise PatchError("Failed to find expected lines:\n" + "\n".join(c.old))
        edits.append((i, len(c.old), c.new)); cursor = i + len(c.old)
    for i, n, new in sorted(edits, reverse=True): lines[i:i + n] = new   # apply bottom-up
    return "\n".join(lines)

def apply_patch(text, root, allowed_roots):
    plan = {}                                          # VERIFY everything first
    for h in parse_patch(text):
        path = safe_resolve(root, h.path, allowed_roots)   # reject '..', absolute outside roots, symlink escapes
        if path in plan: raise PatchError(f"multiple operations target {path}")
        plan[path] = compute_new_content(h, path)       # None for delete
    for path, content in plan.items(): write_or_delete(path, content)  # then commit (optionally via temp+rename)
    return summary(plan)
```

Improvements you can make over Codex in a mini version: write all files via temp files and `rename` for
per-file atomicity, and keep a backup map to roll back on mid-patch failure.

### Acceptance tests

Reuse Codex's **portable fixture suite** directly: each directory in
`codex-rs/apply-patch/tests/fixtures/scenarios/` has `input/`, `patch.txt`, `expected/` (see its `README.md`). A
harness that copies `input/` to a temp dir, applies `patch.txt`, and diffs against `expected/` gives you 25+
conformance tests for free (add file, multiple chunks, move, rejects missing context, CRLF preservation, EOF marker,
Unicode, whitespace-padded markers, partial-failure behavior).

Shell tool tests:
1. `echo hi` returns `exit code 0` and `hi` within one call.
2. `sleep 5; echo done` with `yield_ms=500` returns a `session_id`; polling after 5 s returns `done` and exit 0.
3. `yes | head -c 50000000` output ≤ budget, contains head and tail, reports omitted size.
4. `bash -c 'sleep 100 & sleep 100'` then kill → no `sleep` processes remain (`pgrep sleep` is empty).
5. `read x` (pipes) returns immediately (EOF), doesn't hang.
6. `git log` in a repo doesn't hang (pager disabled).
7. 65th background process evicts an exited/LRU one, never one of the 8 most recent.
8. `\x03` to a running `sleep 100` session ends it.

---

## Interview questions

**Q1. Why does Codex's shell tool return a session ID instead of just waiting for the command to finish?**
Agents frequently start things that don't terminate (dev servers, watchers, REPLs) or take minutes (builds, test
suites). Blocking the turn until completion wastes the model's time and risks hitting hard timeouts that kill useful
work. Unified exec waits up to `yield_time_ms` (default 10 s), returns whatever output is available plus a session ID,
and lets the model poll with `write_stdin` (empty input) or interact. This turns long-running processes into a
first-class resource with explicit lifecycle (cap of 64, LRU pruning, kill on shutdown).

**Q2. PTY or pipes for an agent's shell? Defend the default.**
Pipes by default: deterministic output without control sequences, stdin closed so programs that prompt get EOF
instead of hanging, and simpler buffering. PTY only when needed — interactive programs (ssh, REPLs, TUIs, password
prompts) and programs that change behavior when not on a TTY. Codex also sets `TERM=dumb`, `NO_COLOR`, and pagers
to `cat` to make output model-friendly. The cost of pipes is that some programs block-buffer and only flush at exit,
which delays partial output in the yield window.

**Q3. Walk through how Codex handles a command that's blocked by the sandbox.**
The runtime spawns the sandbox-wrapped argv. If the process exits within 150 ms with a denial signature (keyword
match like "operation not permitted"/"read-only file system", or SIGSYS from seccomp), the launch is converted to
`SandboxErr::Denied`. The orchestrator then checks whether the tool escalates on failure and whether the approval
policy allows asking (e.g. `untrusted`), asks "command failed; retry without sandbox?", and on approval reruns
unsandboxed. If the policy is `never`/`on-request` it returns the denial output to the model, which can rerun with
`sandbox_permissions: require_escalated` plus a justification (which triggers an approval up front). Approvals can
be cached per session so repeated identical escalations don't re-prompt.

**Q4. Why a custom patch format? What's wrong with unified diffs?**
Unified diffs encode line numbers and hunk lengths, which LLMs routinely get wrong; strict `patch` then rejects the
whole hunk. They also mix file metadata conventions (`/dev/null`, `a/`/`b/` prefixes) that add failure points.
Codex's format drops line numbers, makes file ops explicit, anchors hunks by context plus an optional `@@` symbol line,
and applies with fuzzy matching (whitespace and Unicode punctuation). Combined with grammar-constrained decoding,
the patch is always syntactically valid; only semantic mismatches remain, which produce precise, recoverable errors.
The trade-off is reliance on model training for the format and first-match ambiguity when context is thin.

**Q5. Compare apply_patch to Claude Code's Edit tool and Aider's search/replace blocks.**
All three avoid line numbers. Claude Code's `Edit` takes `old_string`/`new_string` and requires `old_string` to be
unique in the file (or `replace_all`) and that the file was read first — strong safety against editing the wrong
spot, but one location per call and JSON escaping. Aider's SEARCH/REPLACE blocks are similar but text-based and
can batch many edits. Codex's patch can do many files and hunks, create/delete/move files in one call, and
tolerates whitespace drift; it doesn't check uniqueness, relying on cursor order and `@@` anchors. In interviews, the
key axes are: robustness to model mistakes, token cost, ambiguity handling, atomicity, and reviewability (Codex
computes a unified diff for approval).

**Q6. (System design) Design a shell tool for an agent that serves 10,000 concurrent users.**
Run each user's session in an isolated runtime (container or microVM, e.g. Firecracker/gVisor) with an exec-server
API like Codex's (`start`, `write`, `poll`, `terminate`, `read_file`, `write_file`) over JSON-RPC/WebSocket. Keep the
agent loop stateless and the process state in the sandbox host; persist output in bounded head/tail buffers and
stream deltas to clients. Enforce quotas (CPU, memory via cgroups, pids, disk, max processes per session, max wall
time for background processes), egress via a policy proxy, and idle reaping. Use yield/poll semantics so model
requests never hold connections for long. Observability: per-call spans, exit codes, truncation stats, denial rates.

**Q7. (System design) How would you make multi-file patch application transactional?**
Verify the whole patch first (Codex already does: all files read and all hunks located). Then stage: write each new
content to a temp file in the same directory, fsync, and only after all succeed `rename` into place (atomic per
file on POSIX). Keep the original contents (Codex records them in `AppliedPatchDelta`) to roll back already-renamed
files if a later rename fails. For moves and deletes, stage via rename to a trash dir. Re-check mtimes/hashes just
before commit to detect concurrent modification (TOCTOU). Cross-file atomicity is still best-effort without a
filesystem transaction; a git-stash-style snapshot is another option.

**Q8. (Security) A model emits `apply_patch <<'EOF' ... EOF` inside a shell command. Why does Codex parse it
instead of just running it, and what are the risks of that parsing?**
If it ran as a shell command, approval would see an opaque command and sandbox policy would apply instead of
file-level patch policy; parsing gives the reviewer an exact diff and applies `assess_patch_safety`. The risk is a
parser differential: if Codex's interpretation differs from bash's, an attacker could craft a string that Codex
treats as a harmless patch while bash would do something else. Codex mitigates by using a real bash grammar
(tree-sitter), only accepting a tiny set of exact shapes (`apply_patch <<EOF`, optionally preceded by a single
literal `cd dir &&`), rejecting extra redirects/arguments/errors, and — crucially — never *also* running the shell
command: it either handles it as a patch or treats it as a normal command.

**Q9. (Security) What symlink and path-traversal attacks apply to a patch tool and how are they mitigated?**
Patch paths like `../../.ssh/authorized_keys`, absolute paths, or a repo symlink `docs -> /etc` can redirect writes
outside the workspace. Codex resolves every hunk path against the environment cwd, checks the computed write paths
against the filesystem sandbox policy (`write_permissions_for_paths`), performs reads/writes through a sandboxed FS
context, and refuses to follow symlinks when the patch runs with the sandbox bypassed. Protected metadata paths
(`.git`, `.codex`) are treated specially by the safety check. A mini implementation should `realpath` each target
(and its parent for new files), require it to be under an allowed root, and open with `O_NOFOLLOW`.

**Q10. How do you keep shell output from blowing the context window, and what info must survive truncation?**
Cap capture memory (1 MiB head+tail ring), then truncate to a per-model token budget in the middle, keeping the start
(command echo, first errors) and end (final errors, summary, exit status). Always keep a small structured header —
exit code or session ID, wall time, original token count — so the model knows the result was truncated and can rerun
with `| tail -n 200`, `rg`, or a larger `max_output_tokens`. Avoid double truncation by reserving room for headers.

**Q11. What goes wrong with `bash -lc` and how does Codex mitigate it?**
Login shells source user profiles on every call: slow, sometimes interactive, sometimes broken, and they can change
PATH or aliases unexpectedly (e.g. `alias rm='rm -i'` waiting for input). Codex snapshots the shell environment
once and sources the snapshot in a plain `-c`-style wrapper, re-applying Codex-owned env overrides afterwards. For
policy, `bash -lc "<script>"` must be parsed so rules match the inner commands rather than "bash" (doc 08).

---

## Exercises in this repo

1. **Run the patch conformance suite and the parser/seek tests.**
   ```bash
   cd codex-rs
   cargo test -p codex-apply-patch
   cargo test -p codex-apply-patch --test all scenarios -- --nocapture
   ```
   Add a new fixture `025_unicode_dash_context/` whose file contains `foo – bar` (en dash) and whose patch uses
   `-foo - bar`; confirm it passes thanks to `seek_sequence` pass 4.

2. **Use the standalone binary.**
   ```bash
   cargo build -p codex-apply-patch --bin apply_patch      # from codex-rs/
   APPLY=$PWD/target/debug/apply_patch
   mkdir -p /tmp/ap && cd /tmp/ap && printf 'a\nb\nc\n' > f.txt
   $APPLY $'*** Begin Patch\n*** Update File: f.txt\n@@\n a\n-b\n+B\n*** End Patch'
   # -> Success. Updated the following files:\n M f.txt
   $APPLY $'*** Begin Patch\n*** Update File: f.txt\n@@\n-zzz\n+y\n*** End Patch'; echo "exit=$?"
   # -> Failed to find expected lines in /tmp/ap/f.txt:\n zzz   (exit=1)
   ```
   That second message is exactly the text the model receives when its context is wrong. (Verified: the crate's
   28 tests pass with `cargo test -p codex-apply-patch`.)

3. **Probe unified exec behavior with the integration tests.**
   ```bash
   cargo test -p codex-core --test all unified_exec -- --nocapture
   cargo test -p codex-core --test all unified_exec_intercepts_apply_patch_exec_command
   ```
   Read `codex-rs/core/tests/suite/unified_exec.rs:638` and explain which events are emitted when a shell call is
   intercepted as a patch.

4. **Head/tail buffer properties.**
   ```bash
   cargo test -p codex-utils-head-tail-buffer
   cargo test -p codex-utils-pty
   ```
   Write a property test: for any sequence of chunks, `retained_bytes() <= MAX_BYTES` and
   `total_bytes() == sum(chunk lens)`.

5. **Observe yield/poll end to end.** In the TUI (or `codex exec`), ask: *"run `for i in $(seq 1 30); do echo $i;
   sleep 1; done` and tell me the last number"*. Watch the model receive `Process running with session ID …`,
   then call `write_stdin` with empty `chars` to poll. Repeat with `tty: true` requested explicitly and compare.

---

**What this doc skipped:** Windows/PowerShell specifics (`prepare_powershell_command_for_windows_sandbox`), the
network-proxy credential broker and its interaction with shell snapshots, remote exec-server protocol details,
`user_shell_command` (the user's own `!cmd` in the TUI), plugin attribution/metrics for commands, and Code Mode's
nested exec results.
