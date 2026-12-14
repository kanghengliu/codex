# 11 — Extensibility: Config Layers, AGENTS.md, Skills, Hooks, Plugins, Memories, Extensions, Slash Commands

> Code refs are `path:line` against HEAD `35f04c93ba`. Crate paths are under `codex-rs/`.

---

## TL;DR

Codex is customized through **files, not code**, stacked from "who sets policy" to "what the model reads":

| Mechanism | File(s) | Who reads it | When | Effect |
| --- | --- | --- | --- | --- |
| **Config layers** | `/etc/codex/config.toml`, `~/.codex/config.toml` (+`[profiles.x]`), `<repo>/.codex/config.toml`, `-c k=v`, managed/cloud layers; `requirements.toml` | Codex | startup / reload | Settings with per-key provenance; requirements *constrain* allowed values. |
| **AGENTS.md** | `~/.codex/AGENTS.md` (global), `AGENTS.override.md` / `AGENTS.md` / fallbacks from repo root → cwd | Model | every fresh context window | Free-form instructions, 32 KiB budget. |
| **Skills** | `SKILL.md` (YAML front-matter + body) under `~/.agents/skills`, `<repo>/.agents/skills`, `.codex/skills`, plugins… | Model (progressive disclosure) | catalog each turn; body on demand | Reusable procedures + scripts/assets. |
| **Hooks** | `hooks.json` or `[hooks]` in any config layer, plugin `hooks/hooks.json` | Codex (runs processes / MCP tools) | 14 lifecycle events | Block/modify tool calls, add context, gate permissions. Hash-based trust. |
| **MCP servers** | `[mcp_servers.*]`, plugin `.mcp.json` | Codex + model | session start | New tools/resources (file 10). |
| **Plugins** | `.codex-plugin/plugin.json` (also `.claude-plugin/…`, `.cursor-plugin/…`) + `skills/`, `hooks/hooks.json`, `.mcp.json`, `.app.json` | Codex | install / session start | Distributable bundles of the above, from marketplaces. |
| **Memories** | `~/.codex/memories/{memory_summary.md, MEMORY.md, rollout_summaries/, skills/}` | Background pipeline + model | after sessions / every turn | Cross-session learning, auto-generated. |
| **Extensions** | `codex-rs/ext/*` implementing `codex-extension-api` traits | Codex (compiled in) | install at startup | First-party features as plugins-in-code (goals, queue, guardian, web search…). |
| **Agent roles** | `[agents.<role>]` + role TOML files | Codex | spawn time | Sub-agent personas (file 12). |
| **Slash commands** | built-in enum in TUI | User | interactive | UI actions (`/init` writes AGENTS.md, `/compact`, `/review`, …). |

The design principle: **progressive disclosure + layered trust**. Cheap metadata always in context,
expensive content loaded on demand; user/project content is untrusted until trusted, managed content is
trusted and can clamp everything else.

---

## Mental model

```mermaid
flowchart TB
  subgraph Policy["Policy plane (Codex reads)"]
    REQ["requirements.toml<br/>(allowed_* constraints, managed hooks)"]
    LAYERS["config layers<br/>Packaged(-10) < MDM(0) < System(10) < Enterprise(15)<br/>< User(20) < User+profile(21) < Project(25, trusted only)<br/>< SessionFlags(30) < LegacyManaged(40,50)"]
    HOOKS["hooks (hooks.json / [hooks])<br/>trust = sha of normalized identity"]
    PLUG["plugins (manifest + components)"]
    EXT["ext/* contributors (compiled)"]
  end
  subgraph Prompt["Prompt plane (model reads)"]
    BASE["base + developer instructions"]
    AGM["AGENTS.md chain<br/>(global → root … cwd)"]
    SKC["skills catalog (names + descriptions)"]
    SKB["SKILL.md bodies (read on demand)"]
    MEMS["memory_summary.md (≤2.5k tokens)<br/>+ memory tools"]
  end
  REQ --> LAYERS --> CORE["Session / TurnContext"]
  PLUG --> HOOKS & SKC & MCP["MCP servers"]
  HOOKS --> CORE
  EXT --> CORE
  CORE --> BASE & AGM & SKC & MEMS
  SKC -. "model decides" .-> SKB
  CORE -->|"after session"| MEMPIPE["memories pipeline<br/>phase1 extract → phase2 consolidate (sub-agent)"]
  MEMPIPE --> MEMS
```

---

## Code walkthrough

### 1. Config layers & requirements — `config/`

Precedence is explicit and numeric:

```rust
// config/src/config_layer_source.rs:80-98
pub fn precedence(&self) -> i16 {
    match self {
        ConfigLayerSource::PackagedDefaults { .. } => -10,
        ConfigLayerSource::Mdm { .. } => 0,
        ConfigLayerSource::System { .. } => 10,
        ConfigLayerSource::EnterpriseManaged { .. } => 15,
        ConfigLayerSource::User { profile, .. } => if profile.is_some() { 21 } else { 20 },
        ConfigLayerSource::Project { .. } => 25,
        ConfigLayerSource::SessionFlags => 30,
        ConfigLayerSource::LegacyManagedConfigTomlFromFile { .. } => 40,
        ConfigLayerSource::LegacyManagedConfigTomlFromMdm => 50,
    }
}
```

`config/src/loader/README.md` documents the API: `load_config_layers_state(...) -> ConfigLayerStack`
with `effective_config()`, `origins()` (which layer won each key — powers `config/read` and
`/debug-config`), and per-layer **versions** (fingerprints for optimistic concurrency when the app-server
writes config via `config/value/write`). Layers with a `disabled_reason` (e.g. an untrusted project) are
shown in UI but ignored.

Notable details:
- **Profiles**: `[profiles.fast] model = "…"` + `codex -p fast`; implemented as a User layer at
  precedence 21.
- **Project trust**: project `.codex/config.toml` (and project hooks/AGENTS.md) only apply if the project
  is trusted (`config/src/project_trust.rs`; `AGENTS.md` loading bails if
  `config.active_project.is_untrusted()`, `core/src/agents_md.rs:74`).
- **Key aliases** normalize renamed keys before merge (`config/src/key_aliases.rs:12-25`, e.g.
  `agents.max_threads` → `agents.max_concurrent_threads_per_session`).
- **Requirements are constraints, not overrides**: `ConfigRequirementsToml`
  (`config/src/config_requirements.rs:1248-1275`) has `allowed_approval_policies`,
  `allowed_sandbox_modes`, `allowed_model_providers`, `allowed_permission_profiles`,
  `allowed_login_methods`… Values outside the allowed set are rejected/clamped (`Constrained<T>` in core,
  e.g. `Constrained::allow_only(AskForApproval::Never)` in `core/src/codex_delegate.rs:76`). Admins can set
  `allow_managed_hooks_only = true` (`docs/config.md`).
- **Strict mode**: `--strict-config` errors on unknown keys.

### 2. AGENTS.md — `core/src/agents_md.rs`, `codex-home/src/instructions/mod.rs`

```rust
// core/src/agents_md.rs:1-18
//! Project-level documentation is primarily stored in files named `AGENTS.md`.
//! Additional fallback filenames can be configured via `project_doc_fallback_filenames`.
//! ...
//! 1.  Determine the project root by walking upwards from the current working
//!     directory until a configured `project_root_markers` entry is found.
//!     When `project_root_markers` is unset, the default marker list is used
//!     (`.git`). If no marker is found, only the current working directory is
//!     considered. An empty marker list disables parent traversal.
//! 2.  Collect every `AGENTS.md` found from the project root down to the
//!     current working directory (inclusive) and concatenate their contents in
//!     that order.
//! 3.  We do **not** walk past the project root.
```

Per directory, the **first existing** of `AGENTS.override.md`, `AGENTS.md`, then
`project_doc_fallback_filenames` (e.g. `CLAUDE.md`) wins (`candidate_filenames`, `:391-415`;
`agents_md_paths` loop, `:270-285`). Fallback names containing path separators/`..` are rejected —
using the *executor's* path convention because "resolving a Windows network path can send ambient
credentials even during metadata probes" (`:401-407`).

Budget: `project_doc_max_bytes` default **32 KiB** (`config/src/config_toml.rs:76`); files are truncated
in order with a warning that tells the user to trim or raise the limit (`:185-195`). 0 disables. Discovery
has a 5-minute shared deadline and runs up to 256 concurrent metadata probes because the filesystem may
be *remote* (exec-server) (`:58-65`).

Global instructions come from `$CODEX_HOME/AGENTS.override.md` or `$CODEX_HOME/AGENTS.md`
(`codex-home/src/instructions/mod.rs`), with last-good caching on read failure.

Rendering (`legacy_text`, `:496-530`): user/global instructions first, then project files, with a
separator `--- project-doc ---` inserted exactly at the transition, so the model knows where
workspace-scoped instructions begin. When multiple environments are attached, text is labeled per
environment (`environment_labeled_text`). The result is injected as a contextual user fragment
`# AGENTS.md instructions for <cwd>\n\n<INSTRUCTIONS>…</INSTRUCTIONS>`
(`core/src/context/contextual_user_message_tests.rs:35`). `AgentsMdManager`
(`core/src/agents_md_manager.rs`) serializes refreshes and lets sub-agents inherit snapshots.

`/init` (TUI slash command) asks the agent to *write* an AGENTS.md for the repo.

### 3. Skills — `skills/`, `ext/skills/`, `core/src/skills.rs`

A skill is a directory with `SKILL.md`:

```markdown
---
name: release-notes
description: Draft release notes from merged PRs since the last tag. Use when asked for changelogs.
metadata:
  short-description: Draft release notes
---
1. Run `scripts/collect_prs.sh` ...
```

Parsing (`skills/src/parser.rs`): front-matter required; `name` ≤ 64 chars (defaults to directory name),
`description` required, both collapsed to single lines; a **repair pass** tolerates common invalid YAML
like `description: Build for AWS: ECS` (`:48-58`). Optional `agents/openai.yaml` adds UI interface,
dependencies (e.g. required MCP servers) and policy (`allow_implicit_invocation`, product restriction)
(`skills/src/interface.rs:13`, `skills/src/model.rs:8-29`).

Roots (`ext/skills/src/host_roots.rs:140-190`):

| Layer | Root | Scope |
| --- | --- | --- |
| Project config folder | `<repo>/.codex/skills` | Repo |
| User | `$CODEX_HOME/skills` (deprecated) and `~/.agents/skills` | User |
| User (system cache) | bundled system skills | System |
| System | `/etc/codex/skills` | Admin |
| Repo ancestors | `<dir>/.agents/skills` from cwd up to project root | Repo |
| Plugins | each plugin's `skills/` | Plugin |
| Extra roots | `skills/extraRoots/set` app-server call | User |

Bundled samples: `skills/src/assets/samples/{skill-creator, skill-installer, openai-docs, imagegen,
review-agent, create-statusline, match-settings-to-the-task}`.

**Progressive disclosure** is enforced by the prompt text the catalog carries
(`ext/skills/src/catalog_prompt.rs:14-30`):

```text
- Trigger rules: If the user names a skill (with `$SkillName` or plain text) OR the task clearly matches a
  skill's description shown above, you must use that skill for that turn. ...
- How to use a skill (progressive disclosure):
  1) After deciding to use a skill, the main agent must read its `SKILL.md` completely before taking task
     actions. ...
  3) ... Do not delegate reading, summarizing, or interpreting skill instructions to a subagent.
  4) For filesystem-backed skills, prefer running or patching provided scripts instead of retyping large
     code blocks.
- Context hygiene: ... Avoid deep reference-chasing ...
```

So the context carries only `name + description + locator` per skill; the body is read with a `skills.read`
tool (namespace `skills`, `ext/skills/src/tools/mod.rs:57`) or the shell for filesystem skills. Users
mention skills explicitly with `$skill-name` (or `[$name](path)` links), parsed in
`skills/src/mentions.rs:79`. Skills can be executor-owned (remote environment), cloud, or host;
`file-watcher` hot-reloads them (`skills/changed` notification).

### 4. Hooks — `hooks/`, `protocol/src/hooks.rs`, `config/src/hook_config.rs`

Events (`hooks/src/lib.rs`):

```rust
pub const HOOK_EVENT_NAMES: [&str; 14] = [
    "PreModelRequest", "PostModelRequest", "PreToolUse", "PermissionRequest", "PostToolUse",
    "PreCompact", "PostCompact", "SessionStart", "SessionEnd", "UserPromptSubmit",
    "SubagentStart", "SubagentStop", "Stop", "Interrupt",
];
```

Matchers apply to tool/compaction/session/subagent events (`HOOK_EVENT_NAMES_WITH_MATCHERS`).
Configuration shape mirrors Claude Code's (event → list of `{matcher, hooks:[handler]}`):

```json
{ "hooks": { "PreToolUse": [ { "matcher": "Bash|exec_command",
    "hooks": [ { "type": "command", "command": "python3 .codex/hooks/guard.py", "timeout": 30,
                 "statusMessage": "checking command", "onFailure": "block" } ] } ] } }
```

Handler types (`protocol/src/hooks.rs:150-230`): `command` (with `commandWindows`, `timeout`,
`statusMessage`, `onFailure`, `includeWorkspaceRoots`, `additionalContextLimit` default 2,500 tokens
before spilling to disk), `mcp_tool` (call an MCP tool as the hook), and `prompt`/`agent` which are
**declared but skipped** ("prompt hooks are not supported yet", `hooks/src/engine/discovery.rs:824-834`).

Sources: `hooks.json` next to any config layer and `[hooks]` tables in config TOML
(`discovery.rs:181, 441`), plugin `hooks/hooks.json`, managed requirements.

Protocol: the hook gets a JSON payload on stdin (session id, cwd, tool name/input, …). Output:
- exit 0 + optional JSON: universal fields `continue`, `stopReason`, `suppressOutput`, `systemMessage`
  plus event-specific `decision`/`reason`/`hookSpecificOutput` (`hooks/src/schema.rs:91-250`):
  PreToolUse `permissionDecision` (allow/deny/ask) + reason + `updatedInput`; PostToolUse
  `additionalContext` and `updatedMCPToolOutput`; PermissionRequest `decision{behavior, updatedInput,
  updatedPermissions, message, interrupt}`.
- **exit 2 = block**, reason on stderr:

```rust
// hooks/src/events/pre_tool_use.rs:285-301
Some(2) if handler.can_apply_control_effects() => {
    if let Some(reason) = common::trimmed_non_empty(&run_result.stderr) {
        status = HookRunStatus::Blocked;
        should_block = true;
        block_reason = Some(reason.clone());
        entries.push(HookOutputEntry { kind: HookOutputEntryKind::Feedback, text: reason });
    } else {
        status = HookRunStatus::Failed;
        entries.push(HookOutputEntry { kind: HookOutputEntryKind::Error,
            text: "PreToolUse hook exited with code 2 but did not write a blocking reason to stderr".to_string() });
    }
}
```

Note the fail-safe: blocking without a reason is treated as a *failure*, not a silent block — the model
needs the reason to adapt.

**Trust** (`hooks/src/engine/discovery.rs:1088-1105`, `:955-975`):

```rust
fn hook_trust_status(is_managed: bool, is_builtin: bool, current_hash: &str, trusted_hash: Option<&str>) -> HookTrustStatus {
    if is_builtin { HookTrustStatus::Trusted }
    else if is_managed { HookTrustStatus::Managed }
    else { match trusted_hash {
        Some(trusted_hash) if trusted_hash == current_hash => HookTrustStatus::Trusted,
        Some(_) => HookTrustStatus::Modified,
        None => HookTrustStatus::Untrusted,
    } }
}
```

A non-managed hook runs only if its **hash of the normalized identity** (event + matcher + handler config,
so TOML and JSON spellings converge, `:1060-1075`) matches the recorded `trusted_hash` in
`[hooks.state]` — like `direnv allow`. Editing a hook flips it to `Modified` and disables it until
re-approved (TUI `/hooks` review at startup; `hooks/list` in app-server). Escape hatch:
`--dangerously-bypass-hook-trust`. Why: a cloned repo's `.codex/hooks.json` is arbitrary code execution.

Core wiring: `core/src/hook_runtime.rs`, `hook_environment_executor.rs` (hooks run in the thread's
execution environment, possibly remote), `hook_mcp_executor.rs`, and tool handlers produce
`PreToolUsePayload`/`PostToolUsePayload` with hook-visible tool names like `mcp__server__tool`.

### 5. Plugins — `plugin/`, `core-plugins/`, `plugin-materialization/`

Manifest (`plugin/src/manifest.rs:8-60`): `name`, `version`, `description`, `keywords`, `paths{skills[],
onboarding_skill, mcp_servers, apps, hooks}`, `interface{display_name, short/long description,
developer_name, category, capabilities, URLs, default_prompt, brand_color, icons, screenshots}`.

Conventional layout (`core-plugins/src/loader.rs:74-77`):

```
my-plugin/
  .codex-plugin/plugin.json      # or .claude-plugin/plugin.json or .cursor-plugin/plugin.json
  skills/<skill>/SKILL.md
  hooks/hooks.json
  .mcp.json
  .app.json                      # ChatGPT app/connector declarations
```

```rust
// exec-server-protocol/src/protocol.rs:56-60
pub const DISCOVERABLE_PLUGIN_MANIFEST_PATHS: &[&str] = &[
    ".codex-plugin/plugin.json",
    ".claude-plugin/plugin.json",
    ".cursor-plugin/plugin.json",
];
```

That list is a strategic choice: **ecosystem compatibility** — Claude Code and Cursor plugins are
loadable. Marketplaces are git repos/npm packages with `.agents/plugins/marketplace.json`
(`core-plugins/src/loader.rs:505`); `codex plugin marketplace add|list|upgrade|remove`, `codex plugin
add|list|remove`. Materialization verifies archives (`plugin-archive-verification`), installs to
`~/.codex/plugins/cache`, and tracks remote plugin ids. In sessions, plugins contribute skills (scope
Plugin), MCP servers, hooks (with plugin trust/fingerprints, `hooks/src/engine/plugin_trust.rs`,
`plugin_fingerprint.rs`), and app connectors; `@plugin` mentions are parsed in
`core/src/plugins/mentions.rs`; disabled plugin ids flow into turns (`turn/start.disabledPluginIds`).
Legacy custom prompts are migrated into plugin commands (`plugin-materialization/src/command_migration/`).

### 6. Memories — `memories/write`, `memories/read`, `ext/memories`

Start condition:

```rust
// memories/write/src/start.rs:24-37
pub fn start_memories_startup_task(thread_manager: Arc<ThreadManager>, thread_id: ThreadId,
    thread: Arc<CodexThread>, config: Arc<Config>, parent_permission_profile: PermissionProfile,
    source: &SessionSource) {
    if config.ephemeral
        || !config.features.enabled(Feature::MemoryTool)
        || source.is_non_root_agent()
    {
        return;
    }
    ...
```

Pipeline (`memories/README.md`):
- **Phase 1 (per-rollout extraction, parallel)**: claim eligible rollouts from the state DB (interactive
  sources, within age window, idle long enough, not leased by another worker, bounded per startup); filter
  to memory-relevant items; ask a model for structured output `{raw_memory, rollout_summary,
  rollout_slug?}`; **redact secrets**; store as stage-1 outputs; failures get retry backoff. Leases
  prevent duplicate work across concurrent Codex processes.
- **Phase 2 (global consolidation, serialized)**: take a global lock; select top-N stage-1 outputs ranked
  by `usage_count` then recency, dropping ones unused for `max_unused_days`; sync
  `raw_memories.md` and `rollout_summaries/` into `~/.codex/memories/` which is a **git baseline
  directory**; write `phase2_workspace_diff.md`; if anything changed, spawn an internal **consolidation
  sub-agent** (no approvals, no network, local writes only, *collab disabled to prevent recursive
  delegation*) that updates `MEMORY.md`, `memory_summary.md`, and `skills/`; heartbeat the lease; reset
  the git baseline on success.
- **Read path**: `memory_summary.md` (truncated at 2,500 tokens,
  `ext/memories/src/lib.rs:16`) is injected into developer instructions with guidance on when to consult
  `MEMORY.md`, `rollout_summaries/`, and memory skills (`ext/memories/templates/memories/read_path.md`);
  dedicated memory tools (`list`, `read`, `search`, `ad_hoc_note`) in `ext/memories/src/tools/`.
  Citations are parsed and usage is tracked (`memories/read/src/citations.rs`, `usage.rs`) to feed
  ranking.
- Safety: `memories.disable_on_external_context` (formerly `no_memories_if_mcp_or_web_search`) and the
  "polluted" thread memory mode when MCP/web content entered (`core/src/mcp_tool_call.rs:1171`).
- Config (`config/src/types.rs:345-366`): `version`, `dual_write`, `generate_memories`, `use_memories`,
  `dedicated_tools`, `max_raw_memories_for_consolidation`, `max_unused_days`, `max_rollout_age_days`,
  `max_rollouts_per_startup`. UI: `/memories`, `/memory-drop`, `/memory-update`; app-server
  `memory/status`, `memory/reset`, `thread/memoryMode/set`.

(Note: the README says Phase 1/2 orchestration "still lives in codex-core under `core/src/memories/`",
but that directory no longer exists — the runtime is now in `memories/write/src/{phase1,phase2,start}.rs`.
Docs drift is normal; trust the code.)

### 7. In-tree extensions — `ext/extension-api`

```rust
// ext/extension-api/src/contributors.rs:443-474 (abridged)
/// Extension contribution that exposes native tools owned by a feature.
pub trait ToolContributor: Send + Sync {
    fn trace_name(&self) -> &'static str { std::any::type_name::<Self>() }
    /// Prepares step state once, before tools are built and without rendering.
    fn prepare_for_step<'a>(&'a self, _input: StepPreparationInput<'a>) -> ExtensionFuture<'a, ()> { Box::pin(async {}) }
    /// Returns native tools bound to the supplied extension state.
    fn tools(&self, _session_store: &ExtensionData, _thread_store: &ExtensionData) -> Vec<Arc<dyn ToolExecutor>> { Vec::new() }
    /// Returns native tools bound to one sampling step.
    fn tools_for_step(&self, session_store: &ExtensionData, thread_store: &ExtensionData,
                      _step_store: &ExtensionData) -> Vec<Arc<dyn ToolExecutor>> {
        self.tools(session_store, thread_store)
    }
}
```

Other contributor traits: `ContextContributor` (prompt fragments, `:130`), `ThreadLifecycleContributor`,
`TurnLifecycleContributor`, `TurnInputContributor`, `ConfigContributor`, `TokenUsageContributor`,
`SkillInvocationContributor`, `ToolLifecycleContributor` (observe tool execution; "Use `ToolContributor`
for owning a tool implementation and hooks for policy that changes tool payloads", `:476-481`),
`ApprovalReviewContributor`, `TurnItemContributor`, `McpServerContributor`. State lives in typed
`ExtensionData` maps at session/thread/turn/step scope. Delegated sessions can be
`SessionIsolation::Isolated` → empty extension registry (`core/src/codex_delegate.rs:94-98`).

This is how first-party features stay out of the core loop: `/goal` (`ext/goal`), durable message queue
(`ext/queue`), Guardian auto-review (`ext/guardian-*`), web search, image generation, memories, skills,
MCP plugin providers, git attribution, message board.

### 8. Slash commands — `tui/src/slash_command.rs`

`SlashCommand` is a strum enum whose **declaration order is the popup order** ("DO NOT ALPHA-SORT!",
`:13-14`). Each has a description and availability rules (e.g. some disabled during a running turn).
Commands are UI actions that usually translate into app-server calls: `/compact` → `thread/compact/start`,
`/review` → `review/start`, `/fork` → `thread/fork`, `/mcp` → `mcpServerStatus/list`, `/skills`,
`/hooks`, `/plugins`, `/memories`, `/agents`, `/goal`, `/plan`, `/init` (prompt the agent to create
AGENTS.md), `/diff`, `/status`, `/feedback`. Users extend the slash menu today via **skills**
(`$name`) and plugins rather than free-form custom prompt files.

---

## Design decisions & trade-offs

| Decision | Why | Trade-off |
| --- | --- | --- |
| AGENTS.md concatenated root→cwd, nearest last | Nearest instructions are most specific and get recency in the prompt. | No explicit conflict resolution; 32 KiB budget truncates late (most specific!) files first — a real footgun. |
| `AGENTS.override.md` wins per directory | Local, uncommitted personal overrides without editing team files. | Another file to remember; can hide team instructions. |
| Fallback filenames (`CLAUDE.md`…) opt-in | Compatibility with other agents' conventions. | Must be configured; one file per dir. |
| Skills as progressive disclosure | Scales to hundreds of skills at constant context cost; descriptions double as a router. | Relies on the model choosing well; description quality = recall. Same pattern as Anthropic Agent Skills (Codex's `SKILL.md` format is compatible-shaped). |
| Hooks as external processes with JSON I/O | Language-agnostic, sandboxable, CI-friendly; mirrors Claude Code's schema so hooks are portable. | Process spawn latency on hot events; trust management needed. |
| Hash-based hook trust | Repo-supplied code shouldn't run on clone. | Friction on every edit. |
| Plugins accept Claude/Cursor manifests | Ride existing ecosystems. | Must track others' schema changes; semantics may differ. |
| Memories as offline two-phase pipeline with git-diffed workspace | Bounded cost at startup, deduplicated work via DB leases, auditable diffs, LLM consolidation sees only changes. | Latency (memories appear next session); risk of learning wrong lessons → usage-based ranking, redaction, disable on external content. |
| Compiled extensions behind traits | Keep core small; features testable in isolation; isolation for delegated sessions. | Not user-installable (that's what plugins are for). |
| Requirements as constraints | Admins can bound, not dictate, so users keep freedom inside the box. | Two config systems to explain. |

Comparisons:
- **Claude Code**: `CLAUDE.md` hierarchy (incl. `~/.claude/CLAUDE.md`, imports with `@path`), skills
  (`SKILL.md`), hooks (same event/matcher/exit-2 model), plugins and marketplaces, slash commands from
  markdown files, settings layering (enterprise > CLI > local > project > user), and "memory" =
  editing CLAUDE.md. Codex's distinct choices: automatic memory pipeline, numeric layer precedence with
  provenance, hash-trusted hooks, compiled extension API.
- **opencode**: `AGENTS.md` + config JSON + plugin JS modules (code-level hooks) + custom agents — more
  "code" extensibility, less policy layering.
- **OpenAI Agents SDK**: instructions/tools/guardrails are code; no file-based discovery. Codex's
  file conventions are what make it a product rather than a library.
- **LangGraph**: memory = checkpointer + store APIs (you build the pipeline); Codex ships an opinionated
  pipeline.

---

## Failure modes & edge cases

1. **AGENTS.md over budget** → truncated with a warning; most-specific (deepest) file is the one cut.
2. **No `.git` marker** → only cwd is considered; monorepos with nested `.git` need
   `project_root_markers`.
3. **Untrusted project** → project config, project AGENTS.md, project hooks ignored. Users are surprised
   "my AGENTS.md is ignored" → trust the project.
4. **Remote executor slow** → AGENTS.md/skills discovery bounded by deadlines; warnings, not failures.
5. **Bad SKILL.md YAML** → repair pass for common colon issues; otherwise a load warning and the skill is
   skipped. Missing description = invalid.
6. **Skill name collisions** across roots → merged identity with scope/plugin attribution and aliases
   (`ext/skills/src/aliases.rs`).
7. **Hook edited** → `Modified`, disabled until re-trusted; managed hooks always run; `onFailure =
   "block"` not allowed on some events (`SessionEnd`, `PreModelRequest`, … `discovery.rs:661-670`).
8. **Hook exit 2 without stderr** → failure, not block. Hook timeouts default 600 s (`discovery.rs:1056`),
   session-end hooks clamped shorter.
9. **Hook output huge** → `additionalContext` spilled to a file over ~2,500 tokens with a preview
   (`hooks/src/output_spill.rs`).
10. **Plugin tampering** → archive verification and content fingerprints; plugin hooks trusted by plugin
    content hash.
11. **Memory poisoning** (prompt injection persisted into memories) → secrets redaction, external-context
    disable switch, usage-based selection, git-diff audit, consolidation agent sandboxed without network.
12. **Concurrent Codex processes** → phase-1 leases, phase-2 global lock, refresh locks.

---

## Replicate it (mini-codex extensibility)

### Minimal design (Python)

```python
# instructions.py
from pathlib import Path
def find_root(cwd: Path, markers=(".git",)) -> Path | None:
    for d in [cwd, *cwd.parents]:
        if any((d / m).exists() for m in markers): return d
    return None

def agents_md_chain(cwd: Path, budget=32 * 1024, names=("AGENTS.override.md", "AGENTS.md")) -> str:
    root = find_root(cwd) or cwd
    dirs = [d for d in [cwd, *cwd.parents] if d.is_relative_to(root)][::-1]   # root ... cwd
    parts, left = [], budget
    for d in dirs:
        f = next((d / n for n in names if (d / n).is_file()), None)
        if not f or left <= 0: continue
        text = f.read_bytes()[:left].decode(errors="ignore"); left -= len(text.encode())
        parts.append(text)
    return "\n\n".join(parts)

# skills.py — progressive disclosure
import yaml
def load_skills(roots: list[Path]) -> list[dict]:
    out = []
    for r in roots:
        for p in r.glob("*/SKILL.md"):
            fm = p.read_text().split("---")[1]
            meta = yaml.safe_load(fm); assert meta.get("description"), p
            out.append({"name": meta.get("name", p.parent.name)[:64], "description": " ".join(meta["description"].split()), "path": str(p)})
    return out
def skills_catalog(skills) -> str:
    rows = "\n".join(f"- {s['name']}: {s['description']} (file: {s['path']})" for s in skills)
    return f"## Skills\n{rows}\nIf a task matches a skill, read its SKILL.md fully before acting."

# hooks.py — command hooks with exit-2 blocking and hash trust
import hashlib, json, subprocess
def hook_hash(event, group) -> str: return hashlib.sha256(json.dumps([event, group], sort_keys=True).encode()).hexdigest()
def run_pre_tool_use(hooks_cfg, trusted: dict, tool_name, tool_input) -> tuple[bool, str | None]:
    for group in hooks_cfg.get("PreToolUse", []):
        if not re.fullmatch(group.get("matcher") or ".*", tool_name): continue
        if trusted.get(hook_hash("PreToolUse", group)) is None: continue          # untrusted -> skip
        for h in group["hooks"]:
            r = subprocess.run(h["command"], shell=True, input=json.dumps({"tool_name": tool_name, "tool_input": tool_input}),
                               capture_output=True, text=True, timeout=h.get("timeout", 600))
            if r.returncode == 2: return (False, r.stderr.strip() or None)        # block (reason required)
            if r.returncode == 0 and r.stdout.strip().startswith("{"):
                out = json.loads(r.stdout).get("hookSpecificOutput", {})
                if out.get("permissionDecision") == "deny": return (False, out.get("permissionDecisionReason"))
    return (True, None)
```

Config layering: represent each layer as `(precedence, source, dict)`; deep-merge low→high; record
`origins[key] = source`; requirements as `allowed_*` sets checked after merge.

Memories: after each session, enqueue the transcript; a background job (with a SQLite lease) asks a model
for `{raw_memory, summary}` with secret redaction; a serialized consolidation step rewrites
`memory_summary.md` (≤ N tokens) that is injected into the system prompt next time.

### Acceptance tests

1. `repo/AGENTS.md` + `repo/pkg/AGENTS.md` + cwd `repo/pkg/sub` → both included, root first; adding
   `repo/pkg/AGENTS.override.md` replaces `repo/pkg/AGENTS.md` only.
2. Budget 100 bytes with two 80-byte files → second truncated to 20 bytes and a warning emitted.
3. Skill without `description` is rejected; `description: Build for AWS: ECS` still parses (repair).
4. Catalog contains only names/descriptions; SKILL.md body is not in the prompt until requested.
5. PreToolUse hook exiting 2 with stderr "nope" blocks the tool and the model sees "nope"; exit 2 with
   empty stderr is reported as hook failure; editing the hook disables it until re-trusted.
6. Project layer ignored when project untrusted; `-c model=x` beats project; requirements with
   `allowed_approval_policies=["on-request"]` reject `never`.
7. Plugin directory with `.claude-plugin/plugin.json` and `skills/x/SKILL.md` contributes skill `plugin:x`.
8. Memory job runs once even when two processes start simultaneously (lease).

---

## Interview questions (with model answers)

**Q1. How does Codex decide which AGENTS.md files apply, and in what order?**
A: Find project root by walking up to a marker (`.git` by default, configurable); collect one
instruction file per directory from root to cwd (first of `AGENTS.override.md`, `AGENTS.md`, configured
fallbacks), concatenate root→cwd within a 32 KiB budget; prepend global `~/.codex/AGENTS.md`, insert a
`--- project-doc ---` separator at the transition; skip entirely for untrusted projects.

**Q2. Why progressive disclosure for skills? What's the failure mode?**
A: Context is the scarcest resource; listing name+description costs O(skills × ~30 tokens) while bodies
can be thousands of tokens each. The model acts as a router. Failure mode: poor descriptions → missed or
wrong skill; mitigations: explicit `$skill` mentions, product/implicit-invocation policies, telemetry on
invocation, short descriptions in UI.

**Q3. Design a secure hook system for an agent that runs in users' repos.**
A: Out-of-process handlers with a JSON contract; events at tool/permission/turn/session boundaries;
matchers; timeouts; fail-open vs fail-closed per hook (`onFailure`); exit-code protocol with required
reason; trust by content hash with re-approval on change; managed hooks for admins and
`allow_managed_hooks_only`; run in the session's sandbox/environment; output size limits/spilling;
observability (`hook/started`, `hook/completed` notifications).

**Q4. What's the difference between hooks, MCP tools, skills, and extensions in Codex?**
A: Hooks = deterministic policy/automation on lifecycle events (Codex invokes). MCP tools = capabilities
the *model* invokes. Skills = instructions/procedures the model reads (can reference scripts/MCP).
Extensions = compiled first-party features via contributor traits. Plugins = packaging/distribution for
skills+hooks+MCP+apps.

**Q5. How would you prevent memory from learning prompt-injected instructions?**
A: Separate extraction from consolidation; redact secrets; skip or mark sessions with external content
(MCP/web) as polluted; rank by actual usage; keep an auditable diffed workspace; run the consolidator
without network and with write access only to the memory dir; let users inspect/reset (`/memories`,
`memory/reset`); cap summary size.

**Q6. Why numeric layer precedence plus `origins()`?**
A: Deterministic merges, easy to insert new sources (cloud, MDM) at the right level, and explainability:
"why is my model X?" is answerable by provenance. Fingerprints per layer enable safe concurrent edits from
UIs (optimistic concurrency).

**Q7. Codex loads `.claude-plugin/plugin.json`. Pros/cons?**
A: Pro: instant ecosystem, lower switching cost for users/publishers. Con: schema/semantic drift
(different hook payloads, tool names), security assumptions of the other ecosystem, maintenance burden;
needs conformance tests and graceful degradation for unsupported fields.

**Q8. How are hooks and approvals ordered for a tool call?**
A: PreToolUse hooks can deny/modify input first; then approval requirement computation; then
PermissionRequest hooks and reviewer policy (Guardian/user) — "The user prompt is polled only after
PermissionRequest hooks and reviewer policy" (`core/src/mcp_tool_call.rs:2001`); then execution;
PostToolUse hooks can add context or replace MCP output.

**Q9 (system design). Design an org-wide "agent policy" system for 2,000 engineers.**
A: Managed `requirements.toml` via MDM/cloud bundle: allowed sandbox modes/approval policies/model
providers, MCP allow-list with approval modes, managed hooks only (audit/logging hooks, secret scanners),
curated plugin marketplace, global AGENTS.md via managed config, telemetry to OTEL gateway; per-repo
AGENTS.md and skills owned by teams; policy evaluation is layered with provenance so support can debug;
staged rollouts via feature flags.

**Q10 (system design). Build a skills marketplace with hot reload and remote execution environments.**
A: Skills packaged in plugins with signatures; installed to a content-addressed cache; roots resolved per
environment (host vs executor-owned); file watchers emit `skills/changed`; catalog deltas instead of full
re-render to preserve prompt cache (`ext/skills/src/catalog_delta.rs`); `skills.read` tool abstracts
access (filesystem vs cloud package vs executor); dependency declarations (required MCP servers) checked
before invocation; telemetry for invocation and success.

---

## Exercises in this repo

1. **Watch AGENTS.md in the prompt**:
   ```bash
   mkdir -p /tmp/agdemo/pkg && cd /tmp/agdemo && git init -q
   echo "Root rule: always answer in French." > AGENTS.md
   echo "Pkg rule: prefer tabs." > pkg/AGENTS.md
   cd pkg && codex debug prompt-input "hi" | jq -r '.. | .text? // empty' | grep -A3 'AGENTS.md instructions'
   ```
   (Trust the dir first if prompted; then add `pkg/AGENTS.override.md` and re-run.)
2. **Write a skill and see the catalog**:
   ```bash
   mkdir -p ~/.agents/skills/hello-skill && cat > ~/.agents/skills/hello-skill/SKILL.md <<'EOF'
   ---
   name: hello-skill
   description: Greets the user in pirate speak. Use when the user says ahoy.
   ---
   Reply only with "Arr!" followed by the answer.
   EOF
   codex debug prompt-input "ahoy" | jq -r '.. | .text? // empty' | grep -n hello-skill
   ```
   Then `codex exec --skip-git-repo-check "ahoy, what is 2+2?"`.
3. **A blocking PreToolUse hook**: create `.codex/hooks.json` in a trusted test repo with a `command`
   hook that `exit 2`s with `echo "no rm" >&2` when stdin contains `rm `; start `codex`, approve the hook
   in the startup review (`/hooks`), ask it to delete a file, and observe the block reason. Inspect
   `hooks/src/events/pre_tool_use.rs:285`.
4. **Config provenance**: `codex features list`, then run `codex -c model=foo debug prompt-input hi`
   and in the TUI use `/debug-config`; read `config/src/config_layer_source.rs:80`.
5. **Read the memory pipeline**: `ls ~/.codex/memories` (if enabled), `sed -n 1,140p
   codex-rs/memories/README.md`, and list templates in `codex-rs/memories/write/templates/memories/`.
