# 09 — Protocols, the App Server, and the Surfaces (CLI / TUI / exec / SDKs)

> Code refs are `path:line` against HEAD `35f04c93ba` of `/home/kang/Documents/miscProjects/codex`.
> Paths starting with crate names are under `codex-rs/`.

---

## TL;DR

- Codex has **two protocols stacked on each other**:
  1. **Internal SQ/EQ protocol** (`protocol` crate): surfaces push `Submission{id, op: Op}` into a thread's
     submission queue and pull `Event{id, msg: EventMsg}` from its event queue. Typed Rust, in-process.
  2. **App-server protocol** (`app-server-protocol` + `app-server`): a *JSON-RPC-2.0-shaped* (but
     `"jsonrpc"`-field-less) API organized as **thread / turn / item** with bidirectional requests:
     the client calls `thread/start`, `turn/start`, …; the server streams notifications
     (`item/started`, `item/agentMessage/delta`, `turn/completed`, …) and sends **server→client
     requests** for approvals (`item/commandExecution/requestApproval`) and MCP elicitations.
- **Every first-party UI is a client of the app server.** The TUI has no `codex-core` dependency; it
  embeds the server in-process (`app-server-client`), or connects to a local daemon (Unix socket) or a
  remote server (WebSocket). `codex exec` also embeds it. IDEs, the desktop app and the Python SDK spawn
  `codex app-server` over stdio. The TypeScript SDK is the odd one out: it spawns `codex exec --json`.
- **One binary, many entry points**: `cli` (clap multitool) + `arg0` (argv[0]/argv[1] dispatch so the
  same executable is also `apply_patch` and `codex-linux-sandbox`).
- The schema is **code-generated** to TypeScript (`codex app-server generate-ts`) and JSON Schema
  (`generate-json-schema`), with `#[experimental]` gating negotiated at `initialize`.

---

## Mental model

```mermaid
sequenceDiagram
    autonumber
    participant UI as Client (TUI / IDE / SDK)
    participant AS as app-server (MessageProcessor)
    participant TM as ThreadManager / CodexThread
    participant S as Session (submission_loop + run_turn)

    UI->>AS: {"id":1,"method":"initialize","params":{clientInfo, capabilities}}
    AS-->>UI: {"id":1,"result":{userAgent, codexHome, ...}}
    UI->>AS: {"method":"initialized"}
    UI->>AS: {"id":2,"method":"thread/start","params":{cwd, model, ...}}
    AS->>TM: start_thread(options)
    TM->>S: spawn Session + submission_loop
    AS-->>UI: {"id":2,"result":{thread:{id,...}}} + notif thread/started
    UI->>AS: {"id":3,"method":"turn/start","params":{threadId, input:[...]}}
    AS->>S: SubmissionOp::TurnInput
    S-->>AS: EventMsg::TurnStarted / ItemStarted / AgentMessageContentDelta
    AS-->>UI: turn/started, item/started, item/agentMessage/delta ...
    S-->>AS: EventMsg::ExecApprovalRequest
    AS->>UI: {"id":"srv-7","method":"item/commandExecution/requestApproval",...}
    UI-->>AS: {"id":"srv-7","result":{"decision":"accept"}}
    AS->>S: Op::ExecApproval
    AS-->>UI: serverRequest/resolved
    S-->>AS: EventMsg::ItemCompleted / TurnComplete
    AS-->>UI: item/completed, turn/completed
```

Three nouns to hold in your head (they are the v2 API's spine):

| Noun | Meaning | Lifecycle notifications |
| --- | --- | --- |
| **Thread** | A conversation with persistent history (rollout file + SQLite row). Can be started, resumed, forked, archived, rolled back. | `thread/started`, `thread/status/changed`, `thread/closed`, `thread/archived` |
| **Turn** | One user input → agent work until the model stops. Can be steered (`turn/steer`) or interrupted (`turn/interrupt`). | `turn/started`, `turn/plan/updated`, `turn/diff/updated`, `turn/completed` |
| **Item** | A typed unit inside a turn: `UserMessage`, `AgentMessage`, `Reasoning`, `CommandExecution`, `FileChange`, `McpToolCall`, `DynamicToolCall`, `CollabAgentToolCall`, `SubAgentActivity`, `WebSearch`, `ImageView`, `Plan`, `ContextCompaction`, … (`app-server-protocol/src/protocol/v2/item.rs:323`) | `item/started`, `item/*/delta`, `item/completed` |

Surfaces and how they reach the engine:

```mermaid
flowchart LR
  subgraph Proc["same OS process as engine"]
    TUI["tui"] --> ASC["app-server-client<br/>InProcessAppServerClient"]
    EXEC["exec"] --> ASC
    ASC --> AS["app-server<br/>in_process.rs"]
  end
  IDE["VS Code ext / desktop app"] -- "stdio JSON lines" --> ASP["codex app-server<br/>(separate process)"]
  PY["sdk/python"] -- "stdio JSON lines" --> ASP
  TUI2["tui (daemon mode)"] -- "unix socket" --> DAEMON["app-server daemon"]
  REM["remote client"] -- "ws://" --> ASP
  TS["sdk/typescript"] -- "argv + JSONL stdout" --> EXECP["codex exec --json"]
  AS & ASP & DAEMON --> CORE["codex-core ThreadManager"]
```

---

## Code walkthrough

### 1. The `codex` multitool and its subcommands — `cli/src/main.rs`

`Subcommand` (`cli/src/main.rs:144-235`) is the product map: `agents`, `exec` (alias `e`), `review`,
`login`/`logout`, `mcp`, `plugin`, `app-server`, `remote-control`, `app`, `completion`, `update`,
`doctor`, `sandbox`, `debug`, `resume`, `queue`, `archive`, `delete`, `fork`, `exec-server`,
`features`, plus hidden internals (`tcp-tunnel`, `git-credential`, `execpolicy`, `responses-api-proxy`).

Note what is **absent**: `codex mcp-server`. It was removed in commit `531f3836a1` ("Remove the deprecated
`codex mcp-server` command", deleting the `codex-mcp-server` crate). The app-server is now the single
programmatic integration point. (This is a good interview talking point: they consolidated two
integration APIs into one.)

`app-server` has its own sub-tree (`cli/src/main.rs:575-680`): run the server (with `--listen
stdio:// | unix:// | unix://PATH | ws://IP:PORT | off`), `daemon` (bootstrap/start/restart/update),
`proxy` (stdio ↔ daemon socket), `generate-ts`, `generate-json-schema`.

### 2. arg0: one executable, many personalities — `arg0/src/lib.rs`

```rust
// arg0/src/lib.rs:85-121 (abridged)
let mut args = std::env::args_os();
let argv0 = args.next().unwrap_or_default();
let exe_name = Path::new(&argv0).file_name().and_then(|s| s.to_str()).unwrap_or("");
...
if exe_name == CODEX_LINUX_SANDBOX_ARG0 {
    codex_linux_sandbox::run_main();          // never returns
} else if exe_name == APPLY_PATCH_ARG0 || exe_name == MISSPELLED_APPLY_PATCH_ARG0 {
    codex_apply_patch::main();
}
let argv1 = args.next().unwrap_or_default();
if argv1 == codex_sandboxing::CODEX_WINDOWS_MXC_ARG1 { codex_sandboxing::run_windows_mxc_main(); }
#[cfg(unix)]
if argv1 == CODEX_ARG0_EXEC_HELPER_ARG1 { codex_exec_server::run_arg0_exec_helper_main(); }
if argv1 == CODEX_FS_HELPER_ARG1 { codex_exec_server::run_fs_helper_main(); }
```

Why: the sandbox helper and `apply_patch` must be *exactly the same version* as the agent, must be
discoverable on `PATH` by the model's shell commands, and must not require a separate install. So
`prepare_aliases_in_home` (`arg0/src/lib.rs:390-440`) creates `$CODEX_HOME/tmp/arg0-<os>/codex-arg0XXXX/`
(mode `0700`, with a lock file and a janitor for stale dirs), symlinks `apply_patch`, `applypatch`, and
(Linux) `codex-linux-sandbox` to `current_exe()`, and prepends it to `PATH` **before any threads are
spawned** (setting env vars is unsound once threads exist). It also refuses a `CODEX_HOME` under the
system temp dir in release builds (`:367`) — a symlink-planting defense.

### 3. Internal protocol: `Op`, `Submission`, `Event` — `protocol/src/protocol.rs`

```rust
// protocol/src/protocol.rs:697-720
#[derive(derive_more::Debug)]
#[non_exhaustive]
pub enum Op {
    /// Abort current task without terminating background terminal processes.
    /// This server sends [`EventMsg::TurnAborted`] in response.
    Interrupt,
    /// Interrupt a spawned agent, respecting its configured sampling boundary.
    InterruptAgent,
    InterruptIfNoPendingInput { turn_id: String, reply: oneshot::Sender<bool> },
    CleanBackgroundTerminals,
    ...
```

Other variants (lines 701–940): `ThreadSettings`, `TurnSettings`, `InterAgentCommunication`,
`ExecApproval`, `PatchApproval`, `ResolveElicitation`, `DynamicToolResponse`, `RefreshMcpServers`,
`ReloadUserConfig`, `Compact`, `Review`, `Shutdown`, `RunUserShellCommand`, realtime ops.

Notice: the `Op` enum is **not purely serializable** anymore (it carries `oneshot::Sender`s). User turns are
not an `Op` at all; inside core they are a separate `SubmissionOp::TurnInput { request, mode, reply }`
(`core/src/session/submission.rs:20-24`) so the caller gets a typed acknowledgement (`TurnInputSubmission`)
back instead of having to correlate events. `Op` is wrapped via `SubmissionOp::Protocol(Box<Op>)`.

```rust
// core/src/session/submission.rs:71-84
pub(crate) struct Submission {
    pub id: String,
    pub op: SubmissionOp,
    pub turn_extension_init: Option<ExtensionDataInit>,
    /// Optional W3C trace carrier propagated across async submission handoffs.
    pub trace: Option<W3cTraceContext>,
    pub parent_turn_id: Option<String>,
    pub root_turn_id: Option<String>,
    /// Keeps a V2 recipient resident until this submission is handled or dropped.
    pub residency_guard: Option<OwnedRwLockReadGuard<()>>,
    /// Owns delivery until dispatch; failed or abandoned submissions discard it.
    pub message_delivery: Option<crate::agent_communication::MessageDelivery>,
}
```

Events (`protocol/src/protocol.rs:1525`): `Event { id: String /* submission id */, msg: EventMsg }`.
`EventMsg` (`:1543`, `#[serde(tag = "type", rename_all = "snake_case")]`) has ~90 variants: lifecycle
(`TurnStarted`, `TurnComplete`, `TurnAborted`), streaming (`AgentMessageContentDelta`,
`ReasoningContentDelta`), tools (`ExecCommandBegin/OutputDelta/End`, `McpToolCallBegin/End`,
`PatchApplyBegin/End`), approvals (`ExecApprovalRequest`, `ApplyPatchApprovalRequest`,
`ElicitationRequest`, `RequestPermissions`, `RequestUserInput`), multi-agent (`CollabAgentSpawnBegin/End`,
`CollabWaitingBegin/End`, `SubAgentActivity`), and generic `ItemStarted`/`ItemCompleted` carrying a
`TurnItem`.

The thread handle is tiny:

```rust
// core/src/codex_thread.rs:264-276, 368-370
pub struct CodexThread {
    pub(crate) session: Arc<Session>,
    pub(crate) io: SessionIo,
    pub(crate) residency_gate: Arc<RwLock<()>>,
    pub(crate) session_source: SessionSource,
    ...
}
pub async fn submit(&self, op: Op) -> CodexResult<String> {
    self.submit_with_trace(op, /*trace*/ None).await
}
// and `pub async fn next_event(&self) -> CodexResult<Event>` at :1222
```

The actor side is `submission_loop` (`core/src/session/handlers.rs:701`): a `tokio::select!` with
`biased;` priority on tree shutdown, then model-catalog updates, mailbox updates, and the submission
channel; each `Op` is matched (`:851`) and dispatched.

### 4. App-server wire format — `app-server-protocol/src/rpc.rs`

```rust
// app-server-protocol/src/rpc.rs:1-2, 35-66 (abridged)
//! We do not do true JSON-RPC 2.0, as we neither send nor expect the
//! "jsonrpc": "2.0" field.
#[serde(untagged)]
pub enum JSONRPCMessage { Request(JSONRPCRequest), Notification(JSONRPCNotification),
                          Response(JSONRPCResponse), Error(JSONRPCError) }
pub struct JSONRPCRequest {
    pub id: RequestId,                 // string | integer
    pub method: String,
    pub params: Option<serde_json::Value>,
    /// Optional W3C Trace Context for distributed tracing.
    pub trace: Option<W3cTraceContext>,
}
```

Framing: newline-delimited JSON on stdio (`app-server-transport/src/transport/stdio.rs:60,122`); the same
messages over WebSocket frames or a Unix socket. Verified live:

```text
$ printf '%s\n' '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"probe","version":"0.0.1"}}}' \
                '{"method":"initialized"}' '{"id":2,"method":"model/list","params":{}}' | codex app-server
{"id":1,"result":{"userAgent":"probe/0.177.0 (...)","codexHome":"/home/kang/.codex","platformFamily":"unix","platformOs":"linux"}}
{"method":"remoteControl/status/changed","params":{...},"emittedAtMs":...}
{"method":"account/updated","params":{"authMode":"chatgpt",...}}
{"id":2,"result":{"data":[{"id":"gpt-...","supportedReasoningEfforts":[...],"multiAgentVersion":"v2",...}]}}
```

### 5. One macro table defines the whole API — `app-server-protocol/src/protocol/common.rs`

```rust
// app-server-protocol/src/protocol/common.rs:219-250 (abridged)
macro_rules! client_request_definitions {
    ( $( $(#[experimental($reason:expr)])? $(#[doc = $variant_doc:literal])*
         $variant:ident => $wire:literal {
            params: $params:ty, $(inspect_params: $inspect_params:tt,)?
            serialization: $serialization:ident $( ( $($serialization_args:tt)* ) )?,
            response: $response:ty, ... } ),* ) => {
        #[derive(Serialize, Deserialize, Debug, Clone, PartialEq, JsonSchema, TS)]
        #[serde(tag = "method", rename_all = "camelCase")]
        pub enum ClientRequest {
            $( #[serde(rename = $wire)] $variant {
                #[serde(rename = "id")] request_id: RequestId,
                params: $params, }, )*
        }
        ...
```

and an entry:

```rust
// common.rs:1198-1203
TurnStart => "turn/start" {
    params: v2::TurnStartParams,
    inspect_params: true,
    serialization: thread_id(params.thread_id),
    response: v2::TurnStartResponse,
},
```

Why a macro: one declaration yields (a) the serde enum with `method` as tag, (b) a typed
response mapping, (c) TS/JSON-Schema export (`codex app-server generate-ts`), (d) experimental gating
metadata, and (e) the **serialization key**. That last one is subtle: `serialization: thread_id(...)`
places the request on a per-thread queue (`app-server/src/request_serialization.rs`,
`RequestSerializationQueueKey::{Global, Thread{thread_id}, ThreadPath, CommandExecProcess, Process}`),
so two `turn/start`s for the same thread are processed in order while different threads proceed in
parallel. It is the JSON-RPC analogue of an actor mailbox.

Method families (≈250 client methods): `thread/*` (start, resume, fork, archive, rollback/revert, list,
read, turns/list, items/list, goal, queue, compact, shellCommand, settings), `turn/*` (start, steer,
interrupt, settings/update), `review/start`, `model/list`, `config/*`, `fs/*`, `command/exec*`,
`process/*`, `mcpServer/*` (oauth/login, resource/read, tool/call), `mcpServerStatus/list`, `skills/*`,
`hooks/list`, `plugin/*`, `marketplace/*`, `account/*`, `feedback/*`, `fuzzyFileSearch*`,
`thread/realtime/*`.

**Server→client requests** (`common.rs:2012`): `item/commandExecution/requestApproval`,
`item/fileChange/requestApproval`, `item/tool/requestUserInput`, `mcpServer/elicitation/request`,
`item/permissions/requestApproval`, `item/tool/call` (dynamic client-side tools!),
`account/chatgptAuthTokens/refresh`, `attestation/generate`.

**Notifications** (`common.rs:2160`): ~100, e.g. `thread/started`, `turn/started`, `item/started`,
`item/agentMessage/delta`, `item/commandExecution/outputDelta`, `item/fileChange/patchUpdated`,
`turn/diff/updated`, `turn/plan/updated`, `serverRequest/resolved`, `mcpServer/startupStatus/updated`,
`thread/tokenUsage/updated`, `account/rateLimits/updated`, `warning`, `configWarning`.

### 6. Dispatch and gating — `app-server/src/message_processor.rs`

```rust
// app-server/src/message_processor.rs:1049-1068
async fn dispatch_initialized_client_request(
    self: &Arc<Self>, connection_request_id: ConnectionRequestId,
    codex_request: ClientRequest, session: Arc<ConnectionSessionState>,
    request_context: RequestContext,
) -> Result<(), JSONRPCErrorError> {
    if !session.initialized() {
        return Err(invalid_request("Not initialized"));
    }
    if let Some(reason) = codex_request.experimental_reason()
        && !session.experimental_api_enabled()
    {
        return Err(invalid_request(experimental_required_message(reason)));
    }
    ...
    let (turn_admission, recheck_turn_admission) = match &codex_request {
        ClientRequest::ThreadStart { .. } | ClientRequest::ThreadFork { .. } | ...
```

Capability negotiation lives in `InitializeParams { client_info, capabilities }`
(`app-server-protocol/src/protocol/v1.rs:29-70`): `experimental_api`, `required_human_approval`,
`opt_out_notification_methods` (a client can silence e.g. `thread/started`), MCP extension settings
(forwarded to MCP servers as client capabilities), `request_attestation`, `explicit_gateway_oauth`.
This is classic **capability negotiation** à la LSP's `initialize`.

Turn admission (`app-server/src/turn_admission.rs`) is a second gate: requests that start work
(`thread/start`, `thread/fork`, `turn/start`, …) may be refused during shutdown or when auth/workspace
routing is not ready.

### 7. Approvals become server→client requests — `app-server/src/bespoke_event_handling.rs`

```rust
// app-server/src/bespoke_event_handling.rs:762-783 (abridged)
let params = CommandExecutionRequestApprovalParams {
    kind: kind.into(), thread_id: conversation_id.to_string(), turn_id: turn_id.clone(),
    item_id: call_id.clone(), approval_id: approval_id.clone(), environment_id, reason,
    network_approval_context, command, cwd, command_actions, additional_permissions,
    proposed_execpolicy_amendment: proposed_execpolicy_amendment_v2,
    proposed_network_policy_amendments: proposed_network_policy_amendments_v2,
    available_decisions: Some(available_decisions),
};
let (pending_request_id, rx) = outgoing
    .send_request(ServerRequestPayload::CommandExecutionRequestApproval(params))
    .await;
...
responses.spawn(async move {
    on_command_execution_request_approval_response(event_turn_id, approval_id.unwrap_or(call_id),
        pending_request_id, rx, conversation, thread_state, permission_guard).await;
});
```

Design points:
- The core emits a *fact* (`EventMsg::ExecApprovalRequest`); the app-server owns the *transport policy*
  (turn it into a JSON-RPC request, track it in `thread_state`, resolve it later with
  `serverRequest/resolved` so other connected clients can dismiss their dialogs).
- The response task is spawned per request, so a slow human does not block the event pump.
- Decisions are richer than yes/no (`app-server-protocol/src/protocol/v2/item.rs:71-90`):
  `accept`, `acceptForSession`, `acceptWithExecpolicyAmendment{…}` (persist an allow rule),
  `applyNetworkPolicyAmendment{…}`, `decline` (agent continues), `cancel` (turn interrupted). Unknown
  mappings **fail closed** (`ApprovedMcpPolicyAmendment => Self::Decline`, `:96-99`).

### 8. The in-process client — `app-server-client/src/lib.rs`

```rust
// app-server-client/src/lib.rs:3-19
//! Shared in-process app-server client facade for CLI surfaces.
//! This crate wraps [`codex_app_server::in_process`] behind a single async API
//! used by surfaces like TUI and exec. It centralizes:
//! - Runtime startup and initialize-capabilities handshake.
//! - Typed caller-provided startup identity (`SessionSource` + client name).
//! - Typed and raw request/notification dispatch.
//! - Server request resolution and rejection.
//! - Ordered, lossless event consumption that cannot block request processing.
//! - Bounded graceful shutdown with abort fallback.
//! ... Commands and the underlying runtime remain bounded; the local consumer event queue is
//! unbounded so unread notifications cannot prevent request responses from being delivered.
```

and `pub enum AppServerClient { Cloud(CloudClient), InProcess(InProcessAppServerClient),
Remote(RemoteAppServerClient) }` (`:287`). The deliberate **unbounded consumer queue** is the key
deadlock-avoidance trick: if notifications were bounded and the UI were slow, the server would block
on sending a notification while the UI is blocked waiting for a response → deadlock. Requests stay
bounded (back-pressure), notifications don't.

### 9. `codex exec` — headless surface (`exec/`)

- Flags (`exec/src/cli.rs`): `--json` (alias `--experimental-json`, prints JSONL), `--output-last-message
  FILE`, `--output-schema FILE` (JSON Schema for the final message → structured outputs),
  `--ephemeral`, `--skip-git-repo-check`, `--ignore-user-config`, `--ignore-rules`, `--remote ws://…`,
  subcommands `resume [--last]`, `fork`, `review [--uncommitted|--base|--commit]`. Prompt from argv or
  stdin (`-`); piped stdin is appended as a `<stdin>` block.
- Starts an embedded server: `AppServerClient::InProcess(InProcessAppServerClient::start(...))`
  (`exec/src/lib.rs:1149`) then `thread/start` + `turn/start` (`:1454`, `:1840`).
- **Never asks a human**: `handle_server_request` (`exec/src/lib.rs:2689-2810`) auto-cancels MCP
  elicitations and *rejects* command/patch approvals ("command execution approval is not supported in
  exec mode"). So exec requires an approval policy that does not prompt (`never`, or sandbox-first
  auto modes).
- JSONL schema (`exec/src/exec_events.rs:12-38`):

```rust
#[serde(tag = "type")]
pub enum ThreadEvent {
    #[serde(rename = "thread.started")] ThreadStarted(ThreadStartedEvent),
    #[serde(rename = "turn.started")]   TurnStarted(TurnStartedEvent),
    #[serde(rename = "turn.completed")] TurnCompleted(TurnCompletedEvent),   // includes usage
    #[serde(rename = "turn.failed")]    TurnFailed(TurnFailedEvent),
    #[serde(rename = "item.started")]   ItemStarted(ItemStartedEvent),
    #[serde(rename = "item.updated")]   ItemUpdated(ItemUpdatedEvent),
    #[serde(rename = "item.completed")] ItemCompleted(ItemCompletedEvent),
    #[serde(rename = "error")]          Error(ThreadErrorEvent),
}
```

  Items: `agent_message`, `reasoning`, `command_execution`, `file_change`, `mcp_tool_call`,
  `collab_tool_call`, `web_search`, `todo_list`, `error`, … (`exec_events.rs:120-154`). The mapper
  `EventProcessorWithJsonOutput::collect_thread_events` (`exec/src/event_processor_with_jsonl_output.rs:612`)
  is a *projection* from app-server notifications to this smaller, stable schema.

### 10. The TUI (architecture only)

- `tui/src/app.rs` owns the event loop (`tokio::select!` over terminal input, `AppEvent`s, and
  app-server notifications). `tui/src/app_event.rs:1-9`: "`AppEvent` is the internal message bus
  between UI components and the top-level `App` loop" — widgets never mutate `App` directly; they emit
  events (Elm/Redux-style unidirectional flow).
- `tui/src/chatwidget.rs` renders the transcript and composer; `bottom_pane/` hosts the composer,
  approval modals, pickers; `history_cell/` renders items; `slash_command.rs` enumerates `/` commands
  (enum order = popup order: `/model`, `/permissions`, `/review`, `/new`, `/resume`, `/fork`, `/init`,
  `/compact`, `/plan`, `/goal`, `/agents`, `/mcp`, `/plugins`, `/skills`, `/hooks`, `/memories`, `/diff`,
  `/status`, `/feedback`, …).
- `tui/src/app_server_session.rs:1-4`: "App-server session facade used by the TUI event loop … keeps
  request/response plumbing out of `App` and `ChatWidget`."
- Connection targets (`tui/src/app_server_connection.rs`): `Embedded`, `LocalDaemon{UnixSocket}`,
  `Remote{ws}`, `Cloud`. Daemon mode lets work continue when the terminal closes and lets several
  clients attach to the same thread.

### 11. SDKs and the npm wrapper

| Artifact | Transport | Evidence |
| --- | --- | --- |
| `codex-cli/bin/codex.js` | Maps `process.platform/arch` to a target triple and optional dependency package (`@openai/codex-linux-x64` etc.), then `spawn`s the native binary, forwarding signals. | `codex-cli/bin/codex.js:14-60` |
| TypeScript SDK | `spawn(codex, ["exec", "--experimental-json", ...])`, parses JSONL `ThreadEvent` | `sdk/typescript/src/exec.ts:95,203` |
| Python SDK | `codex app-server --listen stdio://`, sync and async JSON-RPC clients, generated models | `sdk/python/src/openai_codex/client.py:215,256` |

---

## Design decisions & trade-offs

| Decision | Why | Cost / alternative |
| --- | --- | --- |
| TUI as app-server client (in-process by default) | Feature parity with IDE/desktop; enables daemon, remote control, cloud, multiple clients per thread; forces a clean API. | Extra serialization and indirection in the hot path; a big protocol surface to version. Claude Code historically kept UI and engine in one Node process with an SDK on top; **opencode** went further and runs a headless HTTP server with the TUI as a separate client — Codex sits in between (in-process by default, out-of-process when needed). |
| JSON-RPC-ish without `"jsonrpc":"2.0"` | Smaller frames; they own both ends. | Off-the-shelf JSON-RPC libraries may reject messages; you need their client or a tolerant one. |
| Bidirectional requests (server asks client) | Approvals/elicitations are *questions with answers*, not just notifications; request ids give correlation and timeouts. | Clients must implement a request handler; exec must explicitly reject. LSP uses the same pattern (`window/showMessageRequest`, `workspace/applyEdit`). |
| thread/turn/item resource model | Stable, UI-shaped, replayable (`thread/items/list`, `thread/turns/list`). Deltas keyed by item id. | Two schemas to maintain (core `EventMsg` and v2 items) plus projections (`live_thread_projection.rs`, `thread_history_projection.rs`). |
| Per-key request serialization | Ordering per thread without a global lock. | Head-of-line blocking within a thread (intended). |
| `#[experimental]` + capability opt-in | Ship fast without breaking stable clients. | Clients must opt in; dual stable/experimental schemas. |
| arg0 multi-personality binary | One artifact to sign/ship; version-locked helpers. | PATH mutation at startup; symlink dir management; unsafe env mutation must happen single-threaded. |
| exec emits its own JSONL schema | Small, stable contract for CI/SDKs. | Lossy vs. app-server; another mapping layer. |

Comparison to **A2A** (Agent2Agent): A2A also models *tasks* with streaming status/artifact updates and
"input-required" states. Codex's `turn` ≈ A2A task, `item` ≈ artifact/message part, server→client
approval request ≈ `input-required`. Codex's protocol is a *client↔agent-host* protocol for UIs; A2A is
agent↔agent across organizations.

Comparison to **MCP**: MCP is *agent-host↔tool-server* (Codex is the MCP client, see file 10).
App-server is *UI↔agent-host*. Both are JSON-RPC with initialize-time capability negotiation.

---

## Failure modes & edge cases

1. **Request before `initialize`** → `"Not initialized"` error (`message_processor.rs:1056`).
2. **Experimental method without opt-in** → explicit error naming the reason; clients must set
   `capabilities.experimentalApi = true`.
3. **Slow UI** → notifications buffered unboundedly in the in-process client; memory grows rather than
   deadlocking. For remote clients the transport applies its own back-pressure.
4. **Approval while multiple clients are attached** → first answer wins; server emits
   `serverRequest/resolved` so other clients clear their modal. Network approvals are tracked separately
   and resolved via `EventMsg::NetworkApprovalResolved` (`bespoke_event_handling.rs:810-820`).
5. **Unknown/legacy decisions** fail closed (decline).
6. **exec with a prompting policy** → approval requests are rejected; the turn proceeds with the tool
   failing. Fix: `--sandbox workspace-write` + `-c approval_policy="never"`, or full-auto presets.
7. **Process exit / SIGTERM on stdio** → stdio transport has an EOF/SIGTERM deadline with dedicated I/O
   threads so a blocked pipe can't keep the process alive (`app-server-transport/src/transport/stdio.rs:1-4`).
8. **Daemon socket spoofing** → the TUI revalidates the socket path is private before connecting
   (`tui/src/app_server_connection.rs`, `codex_uds::validate_private_socket_path`).
9. **CODEX_HOME in /tmp** → arg0 refuses to create helper links there in release builds.
10. **Schema drift** → generated TS/JSON Schema fixtures are checked in tests (`schema_fixtures.rs`).

---

## Replicate it (mini-codex)

Goal: an agent host with an SQ/EQ core and a JSON-RPC stdio server; a CLI that embeds it; a
headless JSONL mode.

### Minimal Python design

```python
# protocol.py
from dataclasses import dataclass, field
from typing import Any, Literal
import asyncio, itertools, json, sys, uuid

@dataclass
class Submission:  id: str; op: dict           # {"type":"user_turn","text":...} | {"type":"interrupt"} | {"type":"exec_approval","call_id":..,"decision":..}
@dataclass
class Event:       id: str; msg: dict          # {"type":"turn_started"} | {"type":"agent_message_delta","delta":..} | {"type":"exec_approval_request",...}

class Thread:
    """Actor: one task, one inbox, one outbox."""
    def __init__(self, model, tools):
        self.sq: asyncio.Queue[Submission] = asyncio.Queue(maxsize=64)   # bounded = back-pressure
        self.eq: asyncio.Queue[Event] = asyncio.Queue()                  # unbounded = no deadlock
        self.pending_approvals: dict[str, asyncio.Future] = {}
        self.task = asyncio.create_task(self._loop())
        self.model, self.tools, self.history, self.turn = model, tools, [], None

    async def submit(self, op) -> str:
        sid = uuid.uuid4().hex; await self.sq.put(Submission(sid, op)); return sid

    async def _loop(self):
        while True:
            sub = await self.sq.get()
            t = sub.op["type"]
            if t == "user_turn":
                if self.turn and not self.turn.done(): await self.eq.put(Event(sub.id, {"type":"error","message":"busy"})); continue
                self.turn = asyncio.create_task(self._run_turn(sub))
            elif t == "interrupt" and self.turn: self.turn.cancel()
            elif t == "exec_approval":
                fut = self.pending_approvals.pop(sub.op["call_id"], None)
                if fut: fut.set_result(sub.op["decision"])
            elif t == "shutdown": return
```

`_run_turn` = the agent loop (call model, stream deltas as events, for each tool call: if
`needs_approval` → emit `exec_approval_request` and `await` the future; run tool; append output; repeat).

```python
# server.py — JSON-RPC over stdio, thread/turn/item API, server->client requests
class Server:
    def __init__(self): self.threads, self.out_ids, self.waiters = {}, itertools.count(), {}
    async def handle(self, msg):
        if "method" in msg and "id" in msg:   # client request
            m, p = msg["method"], msg.get("params", {})
            if m == "initialize": return self.reply(msg["id"], {"server":"mini-codex"})
            if m == "thread/start":
                tid = uuid.uuid4().hex; th = self.threads[tid] = Thread(...)
                asyncio.create_task(self.pump(tid, th)); return self.reply(msg["id"], {"thread":{"id":tid}})
            if m == "turn/start":
                sid = await self.threads[p["threadId"]].submit({"type":"user_turn","text":p["input"][0]["text"]})
                return self.reply(msg["id"], {"turn":{"id":sid}})
            if m == "turn/interrupt": ...
            return self.error(msg["id"], -32601, "method not found")
        if "id" in msg and ("result" in msg or "error" in msg):   # client answered OUR request
            self.waiters.pop(msg["id"]).set_result(msg.get("result"))
    async def pump(self, tid, th):   # EQ -> notifications / server requests
        while True:
            ev = await th.eq.get(); t = ev.msg["type"]
            if t == "exec_approval_request":
                rid = f"srv-{next(self.out_ids)}"; fut = self.waiters[rid] = asyncio.get_running_loop().create_future()
                self.send({"id": rid, "method": "item/commandExecution/requestApproval", "params": {"threadId": tid, **ev.msg}})
                asyncio.create_task(self._answer(th, ev, fut))           # don't block the pump
            else: self.send({"method": MAP[t], "params": {"threadId": tid, **ev.msg}})
    def send(self, obj): sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
```

Add: per-thread request serialization (a dict of `asyncio.Lock` keyed by threadId), an
`experimental` flag check, and a `--json` headless mode that maps events to
`thread.started/turn.started/item.*/turn.completed` lines and rejects approval requests.

### TypeScript variant

Use `readline` over `process.stdin`, a `Map<id, {resolve,reject}>` for outgoing requests, and a
discriminated union `type ClientRequest = {method:"turn/start", id, params:TurnStartParams} | …` generated
from a JSON Schema (mirror `generate-ts`).

### Acceptance tests

1. `initialize` → response; any other method before it → error `Not initialized`.
2. `thread/start` then two `turn/start` for the same thread → second waits for/gets rejected (busy)
   while a turn on a *different* thread runs concurrently.
3. A tool requiring approval produces exactly one server→client request; answering `decline` makes the
   turn continue with a tool error; `cancel` aborts the turn and emits `turn/completed{status:"interrupted"}`.
4. Killing stdin (EOF) shuts down within N seconds with no orphaned child processes.
5. Headless mode prints valid JSONL whose first line is `thread.started` and last is `turn.completed`
   or `turn.failed`; approval requests are rejected, never hang.
6. A slow consumer (sleep in notification handler) never deadlocks a concurrent request/response.
7. Schema export round-trips: every request type in the server has a generated client type.

---

## Interview questions (with model answers)

**Q1. Why make the TUI talk to the engine over an RPC protocol instead of calling it directly?**
A: Single source of truth for behavior across TUI, IDE, desktop and SDKs; enables moving the engine
out-of-process (daemon that survives terminal close, remote/cloud execution, multiple clients attached to
one thread) without UI rewrites; forces explicit, versioned contracts and testability (you can drive the
whole product headlessly). Codex mitigates the cost by running the server in-process by default
(`app-server-client`), so the common path pays only serialization, not IPC.

**Q2. Walk through what happens when the model wants to run a command that needs approval, end to end.**
A: Model emits function call → `ToolRouter` → `ToolOrchestrator` evaluates execpolicy + approval policy +
hooks → core emits `EventMsg::ExecApprovalRequest{call_id, command, cwd, proposed amendments}` and awaits
a decision → app-server converts to server→client JSON-RPC request
`item/commandExecution/requestApproval` with `availableDecisions`, stores pending id per thread, spawns a
response task → client answers `{"decision":"acceptForSession"}` → server submits `Op::ExecApproval` →
orchestrator runs the command in the sandbox → `serverRequest/resolved` to all clients → item events.

**Q3. What are the trade-offs of SQ/EQ (submission/event queues) vs. request/response for an agent core?**
A: SQ/EQ fits long-running, streaming, interruptible work; one actor per thread gives ordering and
isolation; interrupts are just another message; multiple observers can consume events. Downsides:
correlation is manual (submission ids), backpressure needs care (bounded SQ, unbounded/lossless EQ),
and request-like interactions (approvals) become event+op pairs. Codex added typed reply channels
(`SubmissionOp::TurnInput{reply}`, `oneshot` in `Op::InterruptIfNoPendingInput`) to get request/response
semantics where needed.

**Q4. How would you avoid deadlocks between a UI and an in-process server?**
A: Separate channels for requests and notifications; never block request processing on notification
delivery; make the consumer-side notification queue unbounded (or lossy with coalescing for deltas);
spawn per-request response tasks for human-in-the-loop waits; bounded command queues for
back-pressure. This is exactly `app-server-client`'s documented design.

**Q5. Why does `codex exec` reject approval requests rather than auto-approve?**
A: Fail closed: headless runs have no human; auto-approving would silently escalate privileges. The
correct way to make exec productive is to choose a sandbox + approval policy that doesn't need prompts
(e.g. workspace-write sandbox, `never` approvals) so safety is enforced by the sandbox, not by a person.

**Q6. Explain the arg0 trick and its risks.**
A: Dispatch on executable name/first arg to run embedded tools (`apply_patch`, sandbox helper) from the
same binary; create per-session symlink dirs on PATH. Benefits: single artifact, version lock, no install.
Risks: PATH manipulation, symlink races in shared temp dirs (mitigated: under `$CODEX_HOME`, 0700, lock
files, refusing temp-dir CODEX_HOME), env mutation must precede threads.

**Q7. How do you version a protocol used by first-party and third-party clients?**
A: Generated schemas from one source of truth; additive changes; `#[experimental]` gating negotiated at
initialize; opt-out lists for noisy notifications; v1→v2 namespaces; deprecation notices
(`deprecationNotice` notification); fail-closed mapping for unknown enum values; schema fixture tests.

**Q8. What does per-thread request serialization buy and what does it cost?**
A: Ordering guarantees for mutating requests on the same thread (no interleaved `turn/start` vs
`thread/settings/update`) while allowing cross-thread parallelism; cost is head-of-line blocking within
a thread and the need to classify every method's serialization key.

**Q9 (system design). Design a "remote control" feature: start a task in the terminal, continue it from
a phone.**
A: Run the engine in a daemon (app-server daemon) that owns threads; terminal TUI attaches over a
private Unix socket; expose the same JSON-RPC over an authenticated WebSocket relay (pairing codes,
device credentials, token digests — `websocket-auth`, `remoteControl/pairing/*`); multiple clients
subscribe to the same thread; approvals go to all clients, first answer wins, `serverRequest/resolved`
broadcast; persist threads so the daemon can restart (`daemon_thread_recovery.rs`); require
`required_human_approval` capability for dangerous approvals so headless relays can't auto-approve.

**Q10 (system design). You must support 10k concurrent agent threads in a hosted service. What changes?**
A: Threads must be evictable (Codex already has residency/eviction for agents: `ThreadEvictionPolicy`);
persist history in a store (thread-store trait) instead of local JSONL; run executors remotely
(exec-server protocol) and shard by thread id; notification fan-out via a pub/sub; per-thread
serialization keys map to partition keys; backpressure per connection; idle threads hold no tasks; model
calls through a rate-limited gateway; tracing with W3C trace context (already in `JSONRPCRequest.trace`).

**Q11. Why keep both `EventMsg` and v2 `ThreadItem`?**
A: `EventMsg` is the engine's fine-grained, append-only event log (also persisted in rollouts and used for
replay/legacy); `ThreadItem` is a client-facing, stable *projection* designed for rendering and
pagination. Separating them decouples UI evolution from engine internals at the cost of mapping code.

---

## Exercises in this repo

1. **Talk raw JSON-RPC to the app server** (verified on this machine):
   ```bash
   (printf '%s\n' '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"probe","version":"0.0.1"}}}' \
     '{"method":"initialized"}' '{"id":2,"method":"model/list","params":{}}' \
     '{"id":3,"method":"thread/start","params":{"ephemeral":true}}'; sleep 5) | codex app-server | jq -c '{id,method}'
   ```
   Then add a `turn/start` with `{"threadId":"<id>","input":[{"type":"text","text":"say hi"}]}` and
   observe `item/agentMessage/delta` notifications.
2. **Generate the protocol schema and read it**:
   ```bash
   codex app-server generate-ts --out /tmp/codex-ts && ls /tmp/codex-ts/v2 | head
   codex app-server generate-json-schema --out /tmp/codex-schema && ls /tmp/codex-schema | head
   ```
   Find `CommandExecutionApprovalDecision.ts` and `ThreadItem.ts`; compare with
   `app-server-protocol/src/protocol/v2/item.rs:71` and `:323`.
3. **Headless JSONL**:
   ```bash
   codex exec --json --skip-git-repo-check --ephemeral "print the current directory" | jq -c '.type'
   ```
   Map each line type to `exec/src/exec_events.rs`. Then try `--output-schema schema.json` with a tiny
   JSON Schema and observe a structured final message.
4. **Drive approvals with the test client** (builds the CLI):
   ```bash
   just app-server-test-client trigger-cmd-approval
   just app-server-test-client watch
   ```
   (recipe: `justfile:45-47`, commands in `app-server-test-client/src/lib.rs:157-210`.)
5. **Read the dispatch path**: set a breakpoint/log in
   `app-server/src/message_processor.rs:1049` and `core/src/session/handlers.rs:851`, run
   `cargo run -p codex-cli -- exec "hi"`, and write down every hop between the two.
