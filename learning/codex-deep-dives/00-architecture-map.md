# 00 — Architecture Map of the Codex CLI Monorepo

> Scope: the whole repository at `/home/kang/Documents/miscProjects/codex` as of branch `learning-path`
> (HEAD `35f04c93ba`, installed binary `codex-cli 0.177.0`). All paths are relative to the repo root
> unless noted; `codex-rs/` is the Rust workspace (176 crates).
>
> Companion files: `09-protocol-app-server-and-surfaces.md`, `10-mcp-integration.md`,
> `11-extensibility-agentsmd-skills-hooks-plugins-memory.md`, `12-multi-agent-orchestration.md`.

---

## TL;DR

- **Codex is a "thin surfaces, fat engine" design.** One Rust engine (`codex-core`) runs *threads*
  (conversations) as actors that receive `Op`s on a submission queue and emit `Event`s on an event
  queue (SQ/EQ). Everything else is either a **surface** that drives that engine or a **capability**
  plugged into it.
- **Every first-party surface is an app-server client.** The TUI (`codex-rs/tui`) does not even depend
  on `codex-core`; it speaks the app-server JSON-RPC protocol, either *in-process* (via
  `codex-app-server-client`), to a *local daemon* over a Unix socket, or to a *remote* server over
  WebSocket. `codex exec` does the same in-process. IDE extensions / the desktop app / the Python SDK
  spawn `codex app-server` over stdio. Only the TypeScript SDK still shells out to `codex exec --json`.
- **One binary, many personalities.** `codex-rs/arg0` inspects `argv[0]`/`argv[1]` before `main` so the
  same executable can act as `apply_patch`, `codex-linux-sandbox`, an fs/exec helper, or the Windows
  sandbox wrapper. It drops symlinks into `$CODEX_HOME/tmp/arg0-<os>/…` and prepends them to `PATH`.
- **Extensibility is layered**: config layers (`codex-config`) → instructions (`AGENTS.md`) → skills
  (`SKILL.md`) → hooks (`hooks.json`) → MCP servers → plugins (bundles of all of the above) → native
  in-tree *extensions* (`codex-rs/ext/*`, via `codex-extension-api` contributor traits).
- **Multi-agent = more threads in the same `ThreadManager`**, addressed by `AgentPath` (`/root/a/b`),
  communicating via mailboxes of `InterAgentCommunication`, with spawn slots/depth limits in
  `AgentRegistry`.

---

## 1. Repository top level

| Path | What it is |
| --- | --- |
| `codex-rs/` | The Rust Cargo workspace (176 members). The product. |
| `codex-cli/` | npm package `@openai/codex`: `bin/codex.js` resolves the platform triple (e.g. `aarch64-apple-darwin` → `@openai/codex-darwin-arm64`) and `spawn`s the native binary. No logic. |
| `sdk/typescript/` | `@openai/codex-sdk`: `Codex`/`Thread` API that spawns `codex exec --experimental-json` (`sdk/typescript/src/exec.ts:95`) and parses JSONL `ThreadEvent`s. |
| `sdk/python/` | `openai_codex`: typed JSON-RPC client over `codex app-server --listen stdio://` (`sdk/python/src/openai_codex/client.py:215,256`). Generated models from the app-server schema live in `generated/`. |
| `sdk/python-runtime/` | Packaging helper that ships a Codex binary inside a Python wheel. |
| `docs/` | Mostly pointers to developers.openai.com (e.g. `docs/agents_md.md`, `docs/skills.md`) plus `docs/config.md` (managed hooks note) and `docs/install.md`. |
| `justfile` | Developer entry points; runs in `codex-rs/` (`just codex`, `just exec`, `just test`, `just app-server-test-client`, `just bazel-*`, `just fmt`, `just clippy`). |
| `MODULE.bazel`, `BUILD.bazel`, `defs.bzl`, `rbe.bzl`, `bazel/` | Hermetic Bazel build alongside Cargo (every crate has a `BUILD.bazel`); used for CI/remote execution and release packaging. |
| `flake.nix` | Nix dev shell. |
| `scripts/`, `tools/`, `patches/`, `third_party/` | Release tooling, vendored patches (e.g. to dependencies), helper scripts (`scripts/just-shell.py` is the justfile shell). |

**Build system notes.** Cargo is the day-to-day tool (`cargo build -p codex-cli`, `cargo test -p codex-core`).
Bazel mirrors the graph for reproducible builds; the justfile has `bazel-lock-update`/`bazel-lock-check`
recipes to keep `MODULE.bazel.lock` in sync with `Cargo.lock`. The `rmcp` MCP SDK is pinned to a git rev
(`codex-rs/Cargo.toml:498`). Edition 2024 is set workspace-wide.

---

## 2. Layered crate map (all 176 workspace members)

Layers go from "what the user touches" down to "what everything uses". Purposes come from crate doc
comments/READMEs where present; otherwise from exports and call sites (marked *inferred*).

### 2.1 Entry & packaging

| Crate (path) | Purpose |
| --- | --- |
| `cli` | `codex` multitool binary: clap `Subcommand` enum (`cli/src/main.rs:144-235`) for `exec`, `review`, `login`, `mcp`, `plugin`, `app-server`, `remote-control`, `sandbox`, `debug`, `resume`, `fork`, `queue`, `exec-server`, `features`, … ; default (no subcommand) launches the TUI. |
| `arg0` | Pre-`main` dispatch on `argv[0]`/`argv[1]` + PATH alias setup (`arg0/src/lib.rs:68`, `:228`). |
| `build-info` | Resolve packaged version, commit and target triple at runtime. |
| `install-context` | Package layout/manifest (standalone vs npm vs brew) for updates and helper discovery. |
| `process-hardening` | `pre_main_hardening()` via `#[ctor]`: disable core dumps / ptrace, scrub env. |
| `codex-home` | `$CODEX_HOME` helpers; global `AGENTS.md`/`AGENTS.override.md` provider. |

### 2.2 Surfaces & client/server plumbing

| Crate | Purpose |
| --- | --- |
| `tui` | Ratatui full-screen UI. An app-server *client* (no `codex-core` dependency). |
| `exec` | `codex exec`: headless runner; human or JSONL output (`exec/src/exec_events.rs`). |
| `app-server` | JSON-RPC server over stdio / Unix socket / WebSocket: threads, turns, approvals, config, fs, MCP status, plugins… |
| `app-server-protocol` | Wire types: `ClientRequest`, `ServerRequest`, `ServerNotification` (v1 + v2), TS + JSON-Schema export. |
| `app-server-protocol-noop-macros` | No-op schema derives for production builds (keeps binary small). |
| `codex-experimental-api-macros` | `#[experimental(...)]` gating for methods/fields. |
| `app-server-transport` | Transports (stdio, unix socket, websocket, remote-control) + outgoing message routing. |
| `app-server-client` | In-process facade used by TUI and exec; `AppServerClient::{Cloud,InProcess,Remote}` (`app-server-client/src/lib.rs:287`). |
| `app-server-remote-client` | Wire client + WebSocket codec without runtime deps. |
| `app-server-daemon` | Managed long-lived app-server lifecycle serialized across CLI invocations/updater. |
| `app-server-test-client` | Dev tool: `just app-server-test-client …` (serve, send-message-v2, trigger-cmd-approval, watch). |
| `cloud-client` | Client for Codex Cloud threads (gRPC + voice signaling). |
| `responses-api-proxy` | Internal proxy that holds the API key so children never see it. |
| `realtime-webrtc`, `voice-host` | Realtime voice conversations; helper process owning audio devices. |
| `terminal-detection` | Detect terminal emulator/capabilities. |
| `mermaid` | Terminal-native Mermaid rendering prototype (TUI). |
| `tcp-tunnel` | SSH-owned tunnel to a Cloud Portals gateway (hidden `codex tcp-tunnel`). |
| `websocket-auth` | Auth for incoming app-server/exec-server WebSocket upgrades (token digests / JWT). |
| `uds` | Cross-platform async Unix-domain-socket helpers. |

### 2.3 Protocol & domain types

| Crate | Purpose |
| --- | --- |
| `protocol` | Core↔surface types: `Op`, `Event`/`EventMsg`, `TurnItem`, approvals, sandbox policy, `AgentPath`, MCP types. "Minimal dependencies, no business logic" (`protocol/README.md`). |
| `protocol/tests/support` | Test fixtures for protocol. |
| `history` | Model-history and persisted-rollout domain types (`InitialHistory`, …). |
| `thread-context-ids` (+ `tests/support`) | Allocate context-window IDs shared by history and inference. |
| `tool-call-id` | Identity of a tool invocation (incl. nested Code Mode calls). |
| `user-input` | Capture user attachments and render resolved input. |
| `context-fragments` | Typed prompt fragments (`ContextualUserFragment`) injected into model input. |
| `network-policy-types` | Network policy/credential definitions shared by protocol, config, proxy. |
| `environment-id` | Pair executor IDs with model-facing aliases. |
| `exec-server-protocol` | Types for the exec-server JSON-RPC (also `DISCOVERABLE_PLUGIN_MANIFEST_PATHS`). |
| `code-mode-protocol` | gRPC types for the Code Mode JS runtime. |
| `codex-backend-openapi-models` | Generated models for the ChatGPT/Codex backend API. |

### 2.4 Core runtime (the engine)

| Crate | Purpose |
| --- | --- |
| `core` | The agent engine: `ThreadManager`, `CodexThread`, `Session`, turn loop (`core/src/session/turn.rs:234 run_turn`), tool router/orchestrator, approvals, MCP glue, multi-agent control, compaction, AGENTS.md. |
| `core-api` | Public facade for thread management built on `codex-core`. |
| `thread-manager-sample` | One-shot example binary that starts a thread with `ThreadManager` — great for learning. |
| `thread-store` | Storage-neutral thread persistence traits. |
| `rollout` | JSONL rollout persistence under `$CODEX_HOME/sessions` (`rollout/src/lib.rs:95`). |
| `state` | SQLite state DB (thread metadata, memories jobs, logs). |
| `agent-graph-store` | Parent/child spawn-edge topology for sub-agents. |
| `attachment-store` | Storage-neutral attachment persistence. |
| `prompts` | Base/system prompts: compaction, guardian, model and multi-agent instructions. |
| `collaboration-mode-templates` | Templates for collaboration modes (e.g. plan mode). *inferred* |
| `turn-milestones` | Per-turn milestone timing watches. |
| `features` | Centralized feature flags (`codex features list`). |
| `models-manager` | Model catalog fetch/cache, presets. |
| `model-provider`, `model-provider-info` | Provider registry & resolution (OpenAI, Azure, OSS, Bedrock…). |
| `codex-api` | Typed clients for Codex/OpenAI APIs (Responses API, SSE/WebSocket). |
| `codex-client` | Request policy (retry, headers) over `http-client`. |
| `http-client` | Low-level HTTP transport. |
| `http-headers-helper` | Run a local helper that prints dynamic HTTP headers (bounded). |
| `websocket-client` | Proxy-aware WebSocket setup. |
| `lmstudio`, `ollama`, `utils/oss` | Local OSS model providers (`--oss`). |
| `statsig` | Account-scoped Statsig gate/config evaluations. |

### 2.5 Tools & execution

| Crate | Purpose |
| --- | --- |
| `tools` | Shared tool definitions, `ToolSpec`, `ToolExecutor`, `ToolExposure::{Direct,Deferred,…}` (`tools/src/tool_executor.rs:51`). |
| `apply-patch` | The `apply_patch` patch grammar/parser/applier (also invoked via arg0). |
| `shell-command` | Command parsing, safety classification, shell detection/snapshots. |
| `exec-server`, `exec-server-cli` | JSON-RPC process/filesystem executor (local or remote) used for all tool execution; `codex exec-server`. |
| `file-system` | Executor-agnostic filesystem trait with sandbox contexts. |
| `file-search` | Fast fuzzy file search (`@` mentions). |
| `file-watcher` | Subscribed file/dir change notifications (skills hot reload). |
| `utils/pty` | Spawn under PTY or pipes. |
| `code-mode`, `code-mode-host`, `code-mode-runtime` | "Code Mode": model writes JS that calls tools; runs in a V8 host over gRPC. |
| `plugin-host` | Bounded IPC for the dedicated V8 plugin process. |
| `v8-poc` | Bazel-wired V8 proof-of-concept placeholder. |
| `git-utils`, `utils/git-discovery` | Git helpers, patch application, bounded root discovery. |
| `worktree` | Managed git worktrees for parallel sessions. |
| `direct-tool-timing` | Tool batch timing recorder. |

### 2.6 Sandbox, policy & safety

| Crate | Purpose |
| --- | --- |
| `sandboxing` | Platform-neutral sandbox policy transforms; `linux` (bwrap/landlock) and `seatbelt` (macOS). |
| `linux-sandbox` | Linux helper entry point (`codex-linux-sandbox` arg0 personality). |
| `bwrap` | Bubblewrap integration. *inferred* |
| `mxc-sandbox` | Native Windows MXC helper. |
| `windows-sandbox-service`, `windows-sandbox-rs/tests/support` | Windows sandbox service and shared test accounts. |
| `execpolicy`, `execpolicy-rules` | Starlark `prefix_rule(...)` command policy (allow/prompt/forbid). |
| `network-proxy` | Local network policy enforcement proxy. |
| `guardian-context` | Context sections for "Guardian" automatic approval review. |
| `utils/approval-presets`, `utils/sandbox-summary` | Built-in approval/permission presets; human summaries. |

### 2.7 Integrations & extensibility

| Crate | Purpose |
| --- | --- |
| `codex-mcp` | MCP connection manager, tool catalog, naming, elicitation, sandbox metadata (`codex-mcp/README.md`). |
| `rmcp-client` | Wraps the official `rmcp` SDK: stdio/streamable-HTTP transports, OAuth, retries. |
| `message-board`, `message-board-mcp`, `agent-message-board-client`, `agent-message-board-host` | Channel/thread "message board" for agents, local/in-memory/remote backends, exposed as tools and over MCP/HTTP. |
| `connectors` | ChatGPT "apps"/connectors accessibility, filtering, merging. |
| `skills` | `SKILL.md` parsing, mentions (`$skill`), selection, bundled samples. |
| `hooks` | Lifecycle hooks engine (14 events; command / MCP-tool / prompt / agent handlers). |
| `plugin`, `plugin-archive-verification`, `plugin-materialization`, `core-plugins`, `core-plugin-common`, `utils/plugins` | Plugin manifests, marketplaces, install/verify/cache, loading into sessions. |
| `config`, `config-schema`, `cloud-config` | Layered TOML config + requirements, schema generation, cloud-managed bundles. |
| `memories/read`, `memories/write` | Memory read-path injection and two-phase write pipeline. |
| `agent-roles` | Load `[agents.<role>]` role declarations and role TOML files. |
| `external-agent-migration` | Import other agents' config (e.g. Claude Code) into Codex. |
| `ext/extension-api` | Contributor traits (`ToolContributor`, `ContextContributor`, `TurnLifecycleContributor`, …). |
| `ext/agent-message-board`, `ext/connectors`, `ext/goal`, `ext/git-attribution`, `ext/guardian-reviewer`, `ext/guardian-v2`, `ext/guardian-v3`, `ext/history-notes`, `ext/image-generation`, `ext/items`, `ext/memories`, `ext/mcp`, `ext/multi-env-copy-file`, `ext/queue`, `ext/skills`, `ext/web-search` | In-tree extensions installed into the core via `install(...)`: each owns one feature (e.g. `/goal`, durable queue, memories tools, skills catalog, web search, Guardian reviewers). |

### 2.8 Auth & identity

| Crate | Purpose |
| --- | --- |
| `login` | ChatGPT/API-key auth, `AuthManager`, token refresh. |
| `keyring-store`, `secrets` | OS keyring abstraction; local secrets backend. |
| `aws-auth` | AWS profile discovery (Bedrock). |
| `agent-identity`, `workload-identity`, `runtime-agent-instance`, `user-verification` | Agent/device identities, assertion→token exchange, user-verification signing. |
| `backend-client` | ChatGPT backend client (analytics session, credits, …). |

### 2.9 Observability

| Crate | Purpose |
| --- | --- |
| `otel`, `otel-trace-websocket` | OpenTelemetry providers, `SessionTelemetry`, metrics; forward OTLP traces to a WebSocket. |
| `analytics` | Product analytics events client/reducer. |
| `feedback` | `/feedback` bundles: logs, rollouts, diagnostics upload. |
| `rollout-trace` | Trace bundle format + writer + reducer (`codex debug trace-reduce`). |
| `diagnostics` | Process-local gauges (e.g. `core.mailbox.pending`). |
| `response-debug-context` | Extract debug context from transport errors. |

### 2.10 Utilities

`async-utils` (cancellation `OrCancelExt`, backoff), `ansi-escape`, `test-binary-support`,
`utils/{absolute-path, audio, path-uri, cargo-bin, cache, cached-str, critical-path, head-tail-buffer,
image, json-to-toml, home-dir, process, redacted-string, rustls-provider, string, cli, elapsed,
model-facing-id, sleep-inhibitor, output-truncation, path-utils, fuzzy-match, stream-parser, template}`.
Notable: `head-tail-buffer` (keep prefix + suffix of huge outputs), `output-truncation` (token/byte
truncation for model-visible output), `model-facing-id` (Feistel-permuted short IDs so the model never sees
raw UUIDs), `stream-parser` (incremental parsing of streamed text).

---

## 3. The big picture

```mermaid
flowchart TB
  subgraph Clients["Clients / surfaces"]
    NPM["codex-cli (npm)<br/>bin/codex.js"] --> CLI
    CLI["cli: codex<br/>(arg0 dispatch)"]
    TUI["tui (ratatui)"]
    EXEC["exec: codex exec [--json]"]
    IDE["IDE ext / desktop app"]
    PYSDK["sdk/python"]
    TSSDK["sdk/typescript"]
  end

  CLI --> TUI & EXEC & APPS
  TSSDK -- "spawn codex exec --experimental-json<br/>JSONL ThreadEvent" --> EXEC
  PYSDK -- "spawn codex app-server<br/>JSON-RPC/stdio" --> APPS
  IDE -- "JSON-RPC stdio / ws / unix" --> APPS
  TUI -- "in-process or daemon/remote" --> ASC
  EXEC -- in-process --> ASC

  subgraph Server["app-server layer"]
    ASC["app-server-client<br/>(InProcess | Remote | Cloud)"] --> APPS
    APPS["app-server<br/>MessageProcessor"]
    APT["app-server-transport<br/>stdio/unix/ws"] --- APPS
    APP_PROTO["app-server-protocol<br/>v2 thread/turn/item"] --- APPS
  end

  APPS -- "Op / Event" --> CORE

  subgraph Engine["codex-core"]
    CORE["ThreadManager → CodexThread → Session<br/>submission_loop / run_turn"]
    ROUTER["ToolRouter + Orchestrator<br/>(approvals, sandbox)"]
    AGENTS["agent control<br/>(spawn, mailbox, registry)"]
    CORE --> ROUTER
    CORE --> AGENTS
    AGENTS -->|child threads| CORE
  end

  CORE -- "Responses API (SSE / WS)" --> API["codex-api / model-provider"]
  ROUTER --> EXECSRV["exec-server<br/>(local or remote executor)"]
  EXECSRV --> SANDBOX["sandboxing<br/>seatbelt / bwrap+landlock / windows"]
  ROUTER --> MCP["codex-mcp → rmcp-client<br/>stdio / streamable HTTP"]
  MCP --> EXT_MCP[("external MCP servers")]

  subgraph Ext["Extensibility inputs"]
    CFG["config layers<br/>(config.toml, requirements.toml)"]
    AGMD["AGENTS.md"]
    SK["skills (SKILL.md)"]
    HK["hooks.json"]
    PL["plugins<br/>(.codex-plugin/plugin.json)"]
    EXTS["ext/* contributors"]
    MEM["memories"]
  end
  Ext --> CORE

  CORE --> PERSIST["rollout JSONL + state SQLite<br/>+ agent-graph-store"]
  CORE --> OBS["otel / analytics / rollout-trace / feedback"]
```

### Concentric view (what depends on what)

```mermaid
flowchart LR
  P[protocol + history + tools types] --> C[core]
  C --> AS[app-server]
  AS --> ASC[app-server-client]
  ASC --> T[tui]
  ASC --> E[exec]
  AS --> CLI[cli]
  C --> E
  X[codex-mcp, hooks, skills, plugins, config, memories] --> C
  S[sandboxing, exec-server, execpolicy] --> C
```

Observation worth saying in an interview: **the protocol crate is the "narrow waist".** It is depended on
by almost everything, and has a stated rule of no business logic. The app-server-protocol crate is a
*second* narrow waist for out-of-process clients, generated to TypeScript and JSON Schema.

---

## 4. The 15 files to read first (in order)

| # | Path | Why |
| --- | --- | --- |
| 1 | `codex-rs/cli/src/main.rs` (lines 144–235, 1033+) | The full product surface in one enum; see how each subcommand is routed. |
| 2 | `codex-rs/arg0/src/lib.rs` (68–130, 340–440) | The single-binary/multi-personality trick and PATH alias setup. |
| 3 | `codex-rs/protocol/src/protocol.rs` (701 `Op`, 1525 `Event`, 1543 `EventMsg`) | The SQ/EQ contract between engine and surfaces. |
| 4 | `codex-rs/protocol/src/items.rs` | `TurnItem` — the typed, UI-friendly view of a turn (messages, commands, file changes, MCP calls, collab calls). |
| 5 | `codex-rs/core/src/thread_manager.rs` (392 `ThreadManager`, 1592 `start_thread`) | Owner of all live threads and shared services. |
| 6 | `codex-rs/core/src/codex_thread.rs` (264 `CodexThread`, 368 `submit`, 1222 `next_event`) | The per-thread handle every surface ultimately uses. |
| 7 | `codex-rs/core/src/session/handlers.rs` (701 `submission_loop`) | The actor loop: how ops are dequeued and dispatched. |
| 8 | `codex-rs/core/src/session/turn.rs` (234 `run_turn`, 2257 `run_sampling_request`) | The agent loop: build prompt → stream model → run tools → repeat. |
| 9 | `codex-rs/core/src/tools/router.rs` + `tools/orchestrator.rs` (112 `run`) | Tool dispatch, approvals, sandbox selection and retry-without-sandbox. |
| 10 | `codex-rs/app-server-protocol/src/protocol/common.rs` (219 macro, 551, 2012, 2160) | Every JSON-RPC method in one macro table. |
| 11 | `codex-rs/app-server/src/message_processor.rs` (1021–1080) + `bespoke_event_handling.rs` (688+) | How JSON-RPC maps onto core ops and how approvals become server→client requests. |
| 12 | `codex-rs/app-server-client/src/lib.rs` (1–20, 287) | Why TUI/exec run an in-process server. |
| 13 | `codex-rs/codex-mcp/src/tools.rs` (135) + `core/src/mcp_tool_call.rs` (168, 1943, 3102) | MCP tool naming and approval policy. |
| 14 | `codex-rs/core/src/agents_md.rs` (1–80, 218) + `ext/skills/src/catalog_prompt.rs` | How project instructions and skills reach the model. |
| 15 | `codex-rs/core/src/thread_spawn.rs` + `core/src/agent/control/mailbox.rs` | Sub-agent creation and message delivery. |

Bonus: `codex-rs/thread-manager-sample/` — the smallest runnable program using the engine directly.

---

## 5. How a request flows through the crates

Scenario: user types `fix the failing test` in the TUI, the model runs `cargo test`, edits a file, and
finishes.

1. **Process start.** `codex` (`cli/src/main.rs:1033`) calls `arg0_dispatch_or_else`
   (`arg0/src/lib.rs:228`). arg0 checks if it was invoked as `apply_patch` / `codex-linux-sandbox` /
   helper flags; if not, it prepares `$CODEX_HOME/tmp/arg0-linux/codex-arg0XXXX/` with `apply_patch` and
   `codex-linux-sandbox` symlinks to itself, prepends that dir to `PATH`, and runs the real main.
   `process-hardening` already ran pre-main.
2. **Config.** `codex-config` loads layers (packaged defaults < MDM < `/etc/codex/config.toml` < cloud
   managed < `~/.codex/config.toml` (+ profile) < trusted project `.codex/config.toml` < `-c` session
   flags < legacy managed) — see `config/src/config_layer_source.rs:80`. `requirements.toml` adds
   *constraints* that clamp values instead of overriding them.
3. **Surface boot.** No subcommand → `codex-tui`. The TUI chooses an `AppServerTarget` (embedded,
   local daemon over a Unix socket, or remote WebSocket; `tui/src/app_server_connection.rs`), and for the
   embedded case calls `InProcessAppServerClient::start` (`tui/src/lib.rs:346`). It sends
   `initialize` → `thread/start`.
4. **Server → engine.** `app-server`'s `MessageProcessor::handle_client_request`
   (`app-server/src/message_processor.rs:1021`) rejects anything before `initialize`, gates
   `#[experimental]` methods, and routes `thread/start` to `ThreadManager::start_thread`
   (`core/src/thread_manager.rs:1592`), which builds a `Session` and spawns its `submission_loop`.
5. **Turn start.** The TUI sends `turn/start {threadId, input:[{type:"text",…}]}`. The server converts
   it into a `SubmissionOp::TurnInput` for the thread. `run_turn` (`core/src/session/turn.rs:234`)
   assembles the prompt: base instructions (`prompts`), developer instructions, `AGENTS.md`
   (`core/src/agents_md.rs`), skills catalog (`ext/skills`), environment context, plugin/app
   instructions, memories, and history.
6. **Model call.** `codex-api` streams a Responses API request (SSE or WebSocket) through
   `model-provider`. Deltas become `EventMsg::AgentMessageContentDelta` etc.; the server maps them to
   `item/agentMessage/delta` notifications and the TUI renders them.
7. **Tool call.** The model emits a `shell`/`exec_command` function call. `ToolRouter` finds the handler;
   the `ToolOrchestrator` (`core/src/tools/orchestrator.rs:112`) evaluates `execpolicy` rules and the
   approval policy, runs `PreToolUse` hooks, and if approval is needed emits
   `EventMsg::ExecApprovalRequest`. The app-server turns that into a **server→client JSON-RPC request**
   `item/commandExecution/requestApproval` (`app-server/src/bespoke_event_handling.rs:688-790`); the TUI
   shows a modal and replies; the decision flows back as `Op::ExecApproval`.
8. **Execution.** The command runs via `exec-server` (in-process for local, or remote executor) inside a
   platform sandbox (`sandboxing`: Seatbelt on macOS, bwrap+landlock via the `codex-linux-sandbox`
   personality on Linux). Output streams as `item/commandExecution/outputDelta`.
9. **Patch.** The model calls `apply_patch`; `codex-apply-patch` parses and applies hunks, emitting
   `PatchApplyBegin/End`, `TurnDiff` → `turn/diff/updated`.
10. **Loop & finish.** Tool outputs are appended to history; `run_sampling_request` repeats until the
    model ends without tool calls. `TurnComplete` → `turn/completed`. `PostToolUse`/`Stop` hooks fire.
11. **Persistence & telemetry.** Every response item and event is appended to the rollout JSONL
    (`rollout`), thread metadata to SQLite (`state`), spans/metrics to OTEL (`otel`), optionally a
    rollout trace bundle (`rollout-trace`). On the next startup, the memories pipeline may summarize
    this rollout (`memories/write`).

The same flow with `codex exec --json "…"` differs only at the edges: exec starts an in-process
app-server (`exec/src/lib.rs:1149`), never prompts (approval defaults to non-interactive), and prints
`thread.started` / `turn.started` / `item.*` / `turn.completed` JSON lines.

---

## 6. Architectural themes to articulate in interviews

1. **Actor + queues (SQ/EQ) at the core.** Each thread is a task fed by a bounded channel of
   `Submission{id, op}`; events are correlated by submission id. Benefits: natural cancellation
   (`Op::Interrupt`), back-pressure, easy multiplexing of many threads, deterministic ordering.
2. **Protocol-first surfaces.** By making the TUI a client of the same JSON-RPC API that IDEs use, the
   team guarantees feature parity and can move the engine out-of-process (daemon, remote control,
   cloud) without UI rewrites. Same idea as opencode's client/server split or LSP.
3. **Executors are remote-able.** Tool execution goes through `exec-server` (JSON-RPC) and the
   `ExecutorFileSystem` trait, so the agent loop can run on one machine while commands run in another
   environment (multiple "environments" per thread, with model-facing environment IDs).
4. **Policy everywhere, layered.** Sandbox policy, approval policy, execpolicy rules, network policy,
   MCP tool approval modes, managed `requirements.toml`, hook trust. Users can relax, admins can clamp.
5. **Extensibility by files, not code**: AGENTS.md, SKILL.md, hooks.json, `.mcp.json`, plugin.json.
   Codex even accepts `.claude-plugin/plugin.json` and `.cursor-plugin/plugin.json` manifests
   (`exec-server-protocol/src/protocol.rs:56`) — deliberate ecosystem compatibility.
6. **Everything observable.** Session telemetry, rollout JSONL for replay, trace bundles with a reducer,
   feedback bundles. Agent systems are non-deterministic; you need traces to debug them.

---

## 7. Quick self-check questions

1. Why does the TUI not depend on `codex-core`? *(It is an app-server client; parity + remotability.)*
2. What does `arg0` buy you operationally? *(One signed binary; sandbox helper and apply_patch are
   guaranteed same-version; no PATH install step.)*
3. Where would you add a new JSON-RPC method? *(`client_request_definitions!` in
   `app-server-protocol/src/protocol/common.rs`, a processor in `app-server/src/request_processors/`,
   regenerate TS/JSON schema.)*
4. Where does a sub-agent live? *(Another `CodexThread` in the same `ThreadManager`, with
   `SessionSource::SubAgent(ThreadSpawn{parent_thread_id, depth, agent_path…})`.)*
5. Which file decides whether an MCP tool needs approval? *(`core/src/mcp_tool_call.rs:3102`.)*

## 8. Exercises

```bash
# Explore the workspace graph
cd codex-rs && cargo metadata --no-deps --format-version 1 | jq -r '.packages[].name' | sort | wc -l

# Who depends on codex-core directly? (tui should NOT appear)
grep -l '^codex-core = ' */Cargo.toml */*/Cargo.toml   # note: '\b' would also match codex-core-plugins

# See the arg0 aliases being created
ls -la ~/.codex/tmp/arg0-linux/*/ 2>/dev/null   # apply_patch, applypatch, codex-linux-sandbox -> codex

# Smallest engine-only program
sed -n 1,80p codex-rs/thread-manager-sample/README.md
```
