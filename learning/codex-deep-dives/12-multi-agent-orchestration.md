# 12 — Multi-Agent Orchestration: Spawning, Messaging, Waiting, Supervising

> Code refs are `path:line` against HEAD `35f04c93ba`. Crate paths are under `codex-rs/`.

---

## TL;DR

- A **sub-agent is just another thread** (`CodexThread` + `Session`) in the same `ThreadManager`,
  created with `SessionSource::SubAgent(SubAgentSource::ThreadSpawn { parent_thread_id, depth,
  agent_path, agent_nickname, agent_role })`. It has its own history, tools, rollout file and turn loop.
- Agents are addressed by a **filesystem-like `AgentPath`**: root is `/root`, children are
  `/root/<task_name>`, grandchildren `/root/a/b`; references resolve relative to the caller
  (`protocol/src/agent_path.rs`, `core/src/agent/control/target.rs:33-60`).
- The model drives orchestration with **collaboration tools**. Three generations coexist, selected by
  `MultiAgentVersion::{Disabled, V1, V2, V3}`:
  - **V1** (`multi_agent_v1` namespace): `spawn_agent`, `send_input`, `wait_agent`, `resume_agent`,
    `close_agent` — id-addressed, depth-limited (`agents.max_depth`, default **1**), max **6** threads.
  - **V2** (namespace `collaboration` by default): `spawn_agent{task_name, message, agent_type?, model?,
    fork_turns?}`, `send_message` (queue, no new turn), `followup_task` (wake/steer), `wait_agent`
    (wait for *mailbox activity*, returns a summary not content), `list_agents`, `interrupt_agent`;
    path-addressed, default **4** concurrent threads, results are **pushed** to the parent's mailbox.
  - **V3** workers: turn-scoped execution slots, a report tool, `stop_agent`, `list_agents`.
- Communication = **mailboxes** of `InterAgentCommunication { author, recipient, content,
  trigger_turn }` held by the runtime (`core/src/agent/control/mailbox.rs`), drained into the
  recipient's input queue at message boundaries. Completion is reported back to the parent as an
  `InterAgentCompletionMessage` ("Message Type: FINAL_ANSWER …").
- Supervision: spawn-slot reservation and limits in `AgentRegistry`, persisted parent→child edges in
  `agent-graph-store`, residency/eviction, tree shutdown waits for children, approval policy/sandbox
  **inherited** from the live parent turn, `interrupt_agent`/`InterruptAgent` op, and telemetry for every
  send/receive.
- Other "multi-agent" patterns in the codebase: **delegates** (`codex_delegate.rs`: review and Guardian
  reviewers run as sub-Codex threads with approval forced to `never`), **memory consolidation**
  sub-agent (collab disabled), and the **message board** (channels/threads/posts for many agents, also
  exposed over MCP).

---

## Mental model

```mermaid
flowchart TB
  subgraph TM["ThreadManager (one process)"]
    direction TB
    ROOT["/root<br/>CodexThread (user-facing)"]
    A["/root/explore_api<br/>role: explorer"]
    B["/root/fix_tests<br/>role: worker"]
    B1["/root/fix_tests/run_ci<br/>(V2: nested allowed)"]
    ROOT -- spawn_agent --> A
    ROOT -- spawn_agent --> B
    B -- spawn_agent --> B1
  end
  RT["LocalAgentRuntime<br/>• AgentRegistry (slots, paths, nicknames)<br/>• Mailboxes (per ThreadId)<br/>• residency / eviction<br/>• tree shutdown"]
  GS[("agent-graph-store<br/>parent→child edges (SQLite)")]
  ROOT & A & B & B1 --- RT
  RT --- GS
  A -- "completion → InterAgentCommunication<br/>(FINAL_ANSWER)" --> MBR["mailbox(/root)"]
  B -- completion --> MBR
  MBR -- "drained at message boundary<br/>(wait_agent wakes)" --> ROOT
  ROOT -- "send_message (QueueOnly)<br/>followup_task (TriggerTurn)" --> MBA["mailbox(/root/fix_tests)"] --> B
```

Lifecycle of one child:

```mermaid
stateDiagram-v2
  [*] --> PendingInit: reserve slot + path<br/>(AgentRegistry)
  PendingInit --> Running: initial message (TriggerTurn)
  Running --> Completed: turn ends<br/>(final message)
  Running --> Errored
  Running --> Interrupted: interrupt_agent / Op::InterruptAgent
  Interrupted --> Running: followup_task
  Completed --> Running: followup_task / send_input
  Completed --> Shutdown: close_agent / tree shutdown
  Errored --> Shutdown
  Shutdown --> [*]: release slot,<br/>edge status closed
  note right of Completed: parent receives<br/>InterAgentCompletionMessage
```

`AgentStatus` = `PendingInit | Running | Interrupted | Completed(Option<String>) | Errored(String) |
Shutdown | NotFound` (`protocol/src/protocol.rs:2060-2076`).

---

## Code walkthrough

### 1. Which tools the model gets — `core/src/tools/spec_plan.rs`

```rust
// core/src/tools/spec_plan.rs:987-1004 (abridged)
fn collab_tools_enabled(turn_context: &TurnContext, model_info: &ModelInfo) -> bool {
    match turn_context.multi_agent_version {
        MultiAgentVersion::Disabled => false,
        MultiAgentVersion::V1 => !exceeds_thread_spawn_depth_limit(
            next_thread_spawn_depth(&turn_context.session_source),
            turn_context.config.agent_max_depth,
        ),
        MultiAgentVersion::V2 => {
            !turn_context.config.multi_agent_v2.disable_native_tools
                && model_allows_delegation(turn_context, model_info)
        }
        MultiAgentVersion::V3 => {
            // Even workers without delegation support need to report results and stop themselves.
            !turn_context.config.multi_agent_v2.disable_native_tools
```

and the required management tools per version (`:1022-1062`): V1 → `send_input, wait_agent,
resume_agent, close_agent`; V2 → `send_message, followup_task, interrupt_agent, list_agents` (or just
`interrupt_agent, list_agents` when `disable_direct_message`), plus `wait_agent` if enabled; V3 →
`<report tool>, stop_agent, list_agents`.

Key point: **the version is a property of the *model*** (`ModelInfo.multi_agent_version`, visible in
`model/list` as `"multiAgentVersion":"v2"`), not just a config flag. Tool contracts are co-designed with
model training. `model_allows_delegation` (`:980`): in V2, a non-root agent can only spawn further if the
model supports the V2 runtime — recursion is opt-in per model.

The specs live in `core/src/tools/handlers/multi_agents_spec.rs`. V1 tools are wrapped in a
`multi_agent_v1` namespace (`:14`); V2 tools are plain functions that `multi_agent_v2_handler`
(`core/src/tools/multi_agent_tool.rs:22-87`) can re-namespace (`collaboration`, `core/src/config/mod.rs:292`)
and whose descriptions/parameters can be overridden by the model catalog — while **harness-owned
fields are protected**: "Catalog overrides cannot enable the selector or require it" (`:38-58`), and
`encrypted` parameter markers are preserved (`message` fields can carry model-encrypted content).

Tool descriptions worth reading verbatim (`multi_agents_spec.rs`):
- `send_message`: "Send a message to an existing agent. The message will be delivered promptly. Does
  not trigger a new turn." (`:243-260`)
- `followup_task`: "…trigger a turn if it is idle. If the target is already running, deliver the task
  promptly at message boundaries while sampling, or after the pending tool call completes." (`:276-292`)
- `wait_agent` (V2): "Wait for a mailbox update from any live agent… Does not return the content;
  returns either a summary of which agents have updates…, an interruption summary for steered input, or
  a timeout summary…" (`:326-340`)

Built-in roles (`core/src/agent/role.rs:316-380`) are injected into the `agent_type` description:
`default`, `explorer` ("fast and authoritative… spawn multiple explorers in parallel… Reuse existing
explorers"; config `core/assets/agent/builtins/explorer.toml`), `worker` ("Explicitly assign
**ownership** … tell workers they are **not alone in the codebase**"). `awaiter` is commented out. Users
add roles with `[agents.<name>] description, config_file, nickname_candidates`
(`config/src/config_toml.rs:808-842`); role files are discovered under `<config>/agents/*.toml`
(`agent-roles/src/loader.rs:78`, `discovery.rs`). A role can override `developer_instructions`, `model`,
reasoning, verbosity, personality, service tier, features and skills, but "never replace the parent
session's authority" (`core/src/agent/role.rs:1-4`).

### 2. Spawning — `core/src/thread_spawn.rs`, `core/src/agent/control/spawn.rs`

V2 handler parses args strictly (`#[serde(deny_unknown_fields)]`, `multi_agents_v2/spawn.rs:209-221`):
`message`, `task_name`, `agent_type?`, `model?`, `reasoning_effort?`, `service_tier?`,
`environment_ids?` (explicit `null` rejected so it can't mean "unrestricted"), `fork_turns?`
(`none` | `all`, **default `all`** → `SpawnAgentForkMode::FullHistory`; legacy numbers accepted but
treated as full; `fork_context` is rejected in V2, `:232-256`).

```rust
// core/src/thread_spawn.rs:106-135 (abridged)
pub(crate) async fn spawn(session: &Session, step_context: &StepContext, call_id: &ToolCallId,
    request: ThreadSpawnRequest, environment_ids: Option<Vec<String>>,
) -> Result<ThreadSpawnResult, ThreadSpawnError> {
    let (request, message) = request.into_parts()?;          // rejects empty message
    let (mut settings, task_name) = prepare(session, step_context, call_id, request).await?;
    if let Some(ids) = environment_ids {
        let selected = step_context.inherited_environments.select_for_child(&ids)
            .map_err(ThreadSpawnError::Preparation)?;         // child ⊆ parent environments
        settings.options.environments = Some(selected);
        settings.config.spawn_environment_ids = Some(ids);
    }
    let request = SpawnRequest {
        caller: session.thread_id, config: settings.config,
        input: AgentInput::Message { message, mode: MessageDeliveryMode::TriggerTurn, source_tool_call_id: ... },
        source: settings.source, options: settings.options,
    };
    let (agent, config) = session.services.agent_control.spawn(request).await?;
```

`prepare` (`:151-252`) builds the child config via `prepare_agent_spawn_config` (role + model
overrides), computes the child's `AgentPath` = caller path `.join(task_name)`, sets
`SessionSource::SubAgent(ThreadSpawn{ parent_thread_id, depth: next_thread_spawn_depth(..), agent_path,
agent_role })`, and fills `SpawnAgentOptions` with lineage (`parent_turn_id`, `root_turn_id`,
`fork_parent_spawn_call_id`), inherited environments, disabled plugins, client metadata, and V2 usage
hints.

Child config inherits **live runtime policy**, not stale config:

```rust
// core/src/agent/child_config.rs:214-242 (abridged)
/// Copies runtime-only turn state onto a child config before it is handed to `AgentControl`.
/// These values are chosen by the live turn rather than persisted config, so leaving them stale can
/// make a child agent disagree with its parent about approval policy, cwd, or sandboxing.
fn apply_spawn_agent_runtime_overrides(config: &mut Config, turn: &TurnContext) -> Result<(), String> {
    config.permissions.approval_policy.set(turn.approval_policy())...;
    config.approvals_reviewer = turn.config.approvals_reviewer;
    config.spawn_environment_ids.clone_from(&turn.config.spawn_environment_ids);
    config.cwd = turn.cwd.clone();
    config.permissions.set_permission_profile_from_session_snapshot(
        turn.config.permissions.permission_profile_state().snapshot())...;
    Ok(())
}
```

`LocalAgentControl::spawn_agent_internal` (`core/src/agent/control/spawn.rs:678-1095`) then: admits the
start against tree shutdown (`runtime.admit_start()`), resolves the effective multi-agent version,
checks execution capacity, generates the child thread id, reserves V2 residency, **reserves a spawn slot**
(`reserve_spawn_slot(max_threads)` → `AgentLimitReached` error), reserves the agent path and a nickname,
prepares forked history if requested, starts the thread in the `ThreadManager`, sends the initial input,
`reservation.commit(metadata)` (`:1050`), persists the graph edge (`control.rs:712-716`
`upsert_thread_spawn_edge`), and notifies listeners (`notify_thread_created`). The reservation object
releases everything on `Drop` if any step fails (`registry.rs:391-412`) — RAII rollback.

Limits (`core/src/agent/registry.rs:85-122`, `core/src/config/mod.rs:287-297`):

```rust
pub(crate) fn next_thread_spawn_depth(session_source: &SessionSource) -> i32 {
    session_depth(session_source).saturating_add(1)
}
pub(crate) fn exceeds_thread_spawn_depth_limit(depth: i32, max_depth: i32) -> bool { depth > max_depth }
// DEFAULT_AGENT_MAX_THREADS = Some(6); DEFAULT_AGENT_MAX_DEPTH = 1;
// DEFAULT_MULTI_AGENT_V2_MAX_CONCURRENT_THREADS_PER_SESSION = 4
```

V1's spawn handler returns a model-facing error rather than failing the turn: "Agent depth limit
reached. Solve the task yourself." (`core/src/tools/handlers/multi_agents/spawn.rs:79-83`) — an error
message designed as an *instruction*.

### 3. Messaging — `message_tool.rs`, `AgentControl::send`, mailboxes

```rust
// core/src/agent/types.rs:74-81
pub enum MessageDeliveryMode {
    /// Deliver to the mailbox without starting an idle agent.
    QueueOnly,
    /// Send an ordinary message, starting a turn for an idle worker.
    WakeWorker,
    /// Deliver to the active turn or start work if the agent is idle.
    TriggerTurn,
}
```

`send_message` uses `QueueOnly`; `followup_task` uses `TriggerTurn`; spawn's initial message is
`TriggerTurn`. The shared handler (`core/src/tools/handlers/multi_agents_v2/message_tool.rs:38-100`)
resolves the target path, builds a `SendRequest{caller, target: AgentTarget::Id, input:
AgentInput::Message{message, mode}, start_options{parent_turn_id (only if not QueueOnly), root_turn_id}}`,
and emits a `SubAgentActivity{kind: Interacted}` item for the UI.

The wire type between agents:

```rust
// protocol/src/protocol.rs:969-986
pub struct InterAgentCommunication {
    pub id: Option<ResponseItemId>,
    pub author: AgentPath,
    pub recipient: AgentPath,
    pub other_recipients: Vec<AgentPath>,
    pub content: String,
    pub encrypted_content: Option<String>,
    pub internal_chat_message_metadata_passthrough: Option<InternalChatMessageMetadataPassthrough>,
    pub trigger_turn: bool,
}
```

Delivery path: `Op::InterAgentCommunication` → `inter_agent_communication`
(`core/src/session/handlers.rs:185-203`):

```rust
pub async fn inter_agent_communication(sess: &Arc<Session>, sub_id: String,
    communication: crate::PendingAgentMessage, start_options: TurnStartOptions) {
    let trigger_turn = communication.trigger_turn;
    sess.input_queue.enqueue_mailbox_communication(communication, start_options).await;
    crate::agent_communication::emit_agent_communication_receive(&sub_id);
    if trigger_turn || sess.features.enabled(Feature::WakeOnAgentMessages) || sess.has_outstanding_durable_sleep() {
        sess.maybe_start_turn_for_pending_work_with_sub_id(sub_id).await;
    }
}
```

So messages land in the recipient's **input queue** and are injected into history at the next message
boundary (between sampling requests or after the pending tool call) — no mid-token interruption. When a
recipient thread is *unloaded* (evicted), mail is retained by the runtime's `Mailboxes`
(`core/src/agent/control/mailbox.rs:1-2`: "Retains queue-only mail while local sessions are unloaded.
Eviction transfers mail before releasing the recipient's residency guard."). Note the ordering detail
in `enqueue` (`:36-61`): mail returned by eviction is **spliced to the front** ("predates results
published while its writer closed") — preserving causal order across eviction. A `watch::Sender<bool>`
per mailbox is how `wait_agent` wakes without polling.

`PendingAgentMessage` (`core/src/agent_communication.rs:112-120`) carries shared ownership of delivery
state: "Only history commitment consumes mail; dropping its last owner releases its attachments." Every
send/receive emits a `codex.agent_communication` tracing event with sender/receiver ids
(`:76-110`) — the audit log for agent conversations.

### 4. Completion & results — `core/src/agent/control/completion.rs`

When a child's turn ends, `notify_parent_of_terminal_turn` (`:29+`) derives the parent path from the
child path (`rsplit_once('/')`), emits a `SubAgentActivity` item in the parent's current turn, and (V2)
enqueues an inter-agent message rendered by `format_inter_agent_completion_message`
(`core/src/session_prefix.rs:20-42`):

```rust
let payload = match status {
    AgentStatus::Completed(Some(message)) => message.clone(),
    AgentStatus::Completed(None) => String::new(),
    AgentStatus::Errored(error) => {
        let error = truncate_text(error, TruncationPolicy::Tokens(ERROR_MAX_TOKENS));
        format!("Agent errored: {error}\n\n{ERROR_NEXT_ACTION}")
    }
    AgentStatus::Shutdown => "Agent shut down.".to_string(),
    AgentStatus::NotFound => "Agent was not found.".to_string(),
    AgentStatus::PendingInit | AgentStatus::Running | AgentStatus::Interrupted => return None,
};
```

which becomes, in the parent's context (`core/src/context/inter_agent_completion_message.rs`, role
`assistant`):

```text
Message Type: FINAL_ANSWER
Task name: /root/fix_tests
Sender: /root/fix_tests
Payload:
<child's final message>
```

Design choice: **push, not pull**. In V1 the parent had to call `wait_agent` to fetch final messages; in V2
results arrive in the mailbox and `wait_agent` only *blocks until activity*, returning a summary
("which agents have updates") — content is already in context, avoiding duplication.

### 5. Waiting — `core/src/tools/handlers/multi_agents_v2/wait.rs`

`wait_agent` clamps `timeout_ms` to `[min, max]` (defaults 10 s min, 30 s default, 1 h max,
`core/src/config/mod.rs:289-291`; a timeout above max is an error message to the model), subscribes to
input activity for the current turn (`subscribe_input_activity`), emits a `CollabAgentToolCall{tool:
Wait, status: InProgress}` item, and returns on: new mailbox mail, **user steering** (new user input in
the active turn ends the wait early — the human stays in control), or timeout.

### 6. Supervision, lifecycle and isolation

- **Interrupt**: `Op::InterruptAgent` ("respecting its configured sampling boundary",
  `protocol/src/protocol.rs:706`) and the `interrupt_agent` tool; `agents.interrupt_message` controls
  whether a model-visible "turn aborted" note is recorded.
- **Close/resume (V1)**: `close_agent` releases the slot; `resume_agent` reloads from rollout and re-checks
  depth (`multi_agents/resume_agent.rs:57`).
- **Tree shutdown**: in `submission_loop` (`core/src/session/handlers.rs:715-740`), on tree shutdown the
  root keeps accepting *result* mail until all direct children stop (`runtime.wait_for_children`), then
  drains buffered submissions — so no child result is lost on graceful suspension.
- **Residency/eviction**: V2 threads can be unloaded to bound memory (`ThreadEvictionPolicy`,
  `control/residency.rs`); `ensure_v2_agent_loaded` reloads on demand; mail survives.
- **Persistence**: parent→child edges in `agent-graph-store` (`LocalAgentGraphStore` over the state DB)
  with `list_thread_spawn_descendants` breadth-first (`agent-graph-store/src/store.rs:15-70`), used when
  resuming a tree (`resume_agent_tree_from_rollout`, `control/spawn.rs:1118`) and in
  `ThreadManager` (`thread_manager.rs:1566`).
- **Backend abstraction**: `trait AgentControl` (`core/src/agent/api.rs`) — `spawn`, `send`,
  `take_mailbox`, `watch_mailbox`, `interrupt`, `list`, `admit_turn`, `record_usage`… "Coordination of
  one agent tree, independent of where its threads run" — the local runtime is one implementation;
  `core/src/agent/host/` adapts to a host-provided backend. Remote agents are a backend swap, not a
  rewrite.
- **Budget**: rollout budgets and usage recording per tree (`control/budget.rs`), V2 usage hints injected
  into prompts.
- **Approvals**: children inherit the parent turn's approval policy and reviewer; their approval
  requests surface as requests on *their own thread id* via the app-server, which listens for newly
  created threads (`thread_created_receiver`, `app-server/src/lib.rs:1083,1309`); the TUI shows sub-agent
  threads in `/agents` and an agent picker (`tui/src/multi_agents.rs`).
- **Events for UIs**: `CollabAgentSpawnBegin/End`, `CollabAgentInteractionBegin/End`,
  `CollabWaitingBegin/End`, `CollabCloseBegin/End`, `SubAgentActivity` (EventMsg) →
  `CollabAgentToolCall` / `SubAgentActivity` thread items; exec JSONL shows `collab_tool_call` items.
- **Hooks**: `SubagentStart` / `SubagentStop` events with matchers (file 11).

### 7. Delegates: fixed-purpose sub-agents — `core/src/codex_delegate.rs`

```rust
// core/src/codex_delegate.rs:49-76 (abridged)
/// Start an interactive sub-Codex thread and return its runtime and IO channels.
/// Delegates never request approvals, and the returned IO yields their public events.
pub(crate) async fn run_codex_thread_interactive(mut config: Config, ..., parent_session: Arc<Session>,
    ..., subagent_source: SubAgentSource, isolation: codex_extension_api::SessionIsolation, ...
) -> Result<(Arc<Session>, SessionIo), CodexErr> {
    if config.permissions.approval_policy.value() != AskForApproval::Never {
        return Err(CodexErr::InvalidRequest("Codex delegates require approval policy `never`".to_string()));
    }
    if cancel_token.is_cancelled() { return Err(CodexErr::TurnAborted); }
    config.permissions.approval_policy = Constrained::allow_only(AskForApproval::Never);
```

Used by `/review` (`core/src/tasks/review.rs:127`, `run_codex_thread_one_shot`) and Guardian reviewers:
the parent supervises via cancellation tokens and event forwarding; isolated delegates get an **empty
extension registry**. This is the "agent as a function call" pattern (like the OpenAI Agents SDK's
`agent.as_tool()`), distinct from the conversational sub-agents above.

### 8. Message board — `message-board/`, `ext/agent-message-board`, `message-board-mcp`

A shared blackboard: `MessageBoardTool::{CreateChannel, UpsertChannel, GetChannels, GetChannelNames,
ListThreads, SearchPosts, ReadThread, ReadPost, Subscribe, Unsubscribe, Post, Append}`
(`message-board/src/tools/selection.rs:6-23`). `Post` subscribes the author and **notifies**
subscribers; `Append` writes evidence without notifications. Backends: local SQLite, in-memory, remote
(`agent-message-board-client`, credentials scoped to one session and hidden from tools). It is exposed as
native tools *and* over MCP/HTTP (`message-board-mcp`) where "Bound adapters fix caller identity; HTTP
validates it against the configured host" — so external agents can join without impersonation. Guardian
V3 uses a board as its evidence store with a "housekeeper" routing posts to topic channels and reviewers
owning subscriptions (`ext/guardian-v3/src/lib.rs:1-3`).

---

## Design decisions & trade-offs

| Decision | Why | Trade-off |
| --- | --- | --- |
| Sub-agent = full thread | Reuse everything (tools, sandbox, persistence, UI, resume); children are inspectable and resumable. | Heavier than a function call; each child pays prompt/context costs. |
| Path addressing (`/root/a/b`) | Human/model-readable, hierarchical, relative references, stable across reloads (ids can change). | Name collisions → reservation; task names must be valid identifiers. |
| Mailboxes + message-boundary delivery | No mid-stream corruption; causal ordering; survives eviction. | Latency until the next boundary; need `followup_task` to wake idle agents. |
| Push completion to parent (V2) | Parent doesn't need to poll; `wait_agent` returns summaries only, saving tokens. | Parent context can be flooded by many children's final answers → keep children's finals concise (role instructions). |
| Default full-history fork (V2) | Children understand the task without re-explaining; good for "continue this in parallel". | Expensive context; leaks unrelated context; `fork_turns: "none"` for clean-room tasks. |
| Inherit live approval/sandbox | Children cannot escalate privileges; consistent UX. | Children can't be *more* permissive even when it would be safe. |
| Depth/slot limits | Prevents runaway recursion and cost explosions. | Models must handle "limit reached" errors (phrased as instructions). |
| Model-specific tool versions | Tool contracts co-trained with models. | Three APIs to maintain; behavior differs by model. |
| `AgentControl` trait | Swap local runtime for remote/host backends. | Abstraction overhead; consistency semantics ("accepted, not read") must be documented. |
| Delegates force `never` approvals | A reviewer shouldn't ask humans; safety via read-only sandbox. | Delegates can't do anything needing approval. |

Comparisons:
- **Claude Code subagents / Task tool**: the parent calls a tool, a sub-agent with its own context
  window runs to completion and returns *one* result; subagent types are markdown files with
  frontmatter (tools, model). Codex V1 ≈ this plus `wait`/`send_input`; Codex V2 goes further:
  long-lived peers, async messaging, follow-ups, nested spawns, push notifications. Claude Code's
  agent-teams/"swarm" style designs (shared task lists, inter-agent messages) are closer to V2 + message
  board.
- **OpenAI Agents SDK handoffs**: control *transfers* to another agent (one active agent at a time,
  shared conversation) vs. Codex sub-agents running *concurrently* with separate contexts. Agents SDK
  `agent.as_tool()` ≈ Codex delegates.
- **LangGraph**: explicit graph/state machine with supervisor nodes and shared state; deterministic
  routing in code. Codex is model-driven orchestration (the LLM decides when to spawn/wait) with runtime
  guardrails; LangGraph's checkpointer ≈ Codex rollouts + graph store.
- **A2A**: inter-organization agent protocol (agent cards, tasks, messages, artifacts over HTTP).
  Codex's `InterAgentCommunication` is an in-process analogue; the message-board-over-MCP is the closest
  thing to an external multi-agent interface.

---

## Failure modes & edge cases

1. **Runaway spawning** → slot reservation (`AgentLimitReached{max_threads}`), depth limit (V1), V2
   delegation only for capable models, budgets.
2. **Spawn fails midway** → `SpawnReservation` `Drop` releases slot/path/nickname; graph edge may exist
   before metadata ("The edge may be published before the child's metadata or history exists",
   `store.rs`) — readers must tolerate that.
3. **Empty message** → rejected before spawning (`thread_spawn.rs:61-66`).
4. **Unknown target path** → "live agent path `…` not found" (`control/target.rs:56-59`).
5. **Parent shuts down while children run** → tree shutdown waits for children and drains result mail.
6. **Recipient evicted** → mail retained and transferred; ordering preserved with front-splice.
7. **Child errors** → parent gets `Agent errored: <truncated>` plus next-action guidance; error text
   token-truncated to protect parent context.
8. **User types while parent is in `wait_agent`** → wait ends early with an interruption summary.
9. **Conflicting edits by parallel workers** → only guidance ("assign ownership", "not alone in the
   codebase"); no locking. Worktrees (`codex-rs/worktree`) are the structural answer for heavy
   parallelism.
10. **Context bloat from fork** → choose `fork_turns: "none"`; roles with focused instructions.
11. **Recursive delegation in internal agents** → memory consolidation agent runs with collab disabled.
12. **Catalog overrides trying to unlock harness fields** → stripped (`multi_agent_tool.rs:38-58`).
13. **`timeout_ms` above max** → explicit error to the model rather than silent clamp (min is clamped).

---

## Replicate it (mini-codex multi-agent)

### Minimal design (Python asyncio)

```python
import asyncio
from dataclasses import dataclass, field

@dataclass
class Mail: author: str; recipient: str; content: str; trigger_turn: bool

class Registry:
    def __init__(self, max_threads=4, max_depth=2):
        self.max_threads, self.max_depth = max_threads, max_depth
        self.by_path: dict[str, "Agent"] = {}
    def reserve(self, path: str, depth: int):
        if depth > self.max_depth: raise ToolError("Agent depth limit reached. Solve the task yourself.")
        live = [a for a in self.by_path.values() if a.status in ("pending", "running", "idle")]
        if len(live) >= self.max_threads: raise ToolError(f"agent limit reached ({self.max_threads})")
        if path in self.by_path: raise ToolError(f"agent {path} already exists")
        self.by_path[path] = None  # reserved; filled on commit, removed on failure (try/finally)

class Agent:
    def __init__(self, path, parent, runtime, history, policy):
        self.path, self.parent, self.rt, self.history, self.policy = path, parent, runtime, history, policy
        self.mailbox: list[Mail] = []; self.mail_event = asyncio.Event()
        self.status, self.turn_task = "pending", None

    def deliver(self, mail: Mail):
        self.mailbox.append(mail); self.mail_event.set()
        if mail.trigger_turn and (self.turn_task is None or self.turn_task.done()):
            self.turn_task = asyncio.create_task(self.run_turn())

    async def run_turn(self):
        self.status = "running"
        try:
            while True:
                self.history += [m.content for m in self.mailbox]; self.mailbox.clear()   # message boundary
                resp = await self.rt.model(self.history, tools=self.rt.tools_for(self))
                if not resp.tool_calls: break
                for call in resp.tool_calls: self.history.append(await self.rt.dispatch(self, call))
            self.status = "completed"; final = resp.text
        except Exception as e:
            self.status, final = "errored", f"Agent errored: {str(e)[:500]}"
        if self.parent:                                                  # push result upward
            self.parent.deliver(Mail(self.path, self.parent.path,
                f"Message Type: FINAL_ANSWER\nTask name: {self.path}\nSender: {self.path}\nPayload:\n{final}", False))

# tools
async def spawn_agent(caller, task_name, message, fork="all"):
    path = f"{caller.path}/{task_name}"; depth = path.count("/") - 1
    caller.rt.registry.reserve(path, depth)
    try:
        child = Agent(path, caller, caller.rt, list(caller.history) if fork == "all" else [], caller.policy)  # inherit policy
        caller.rt.registry.by_path[path] = child
    except: caller.rt.registry.by_path.pop(path, None); raise
    child.deliver(Mail(caller.path, path, message, trigger_turn=True)); return {"task_name": path}

async def send_message(caller, target, message):  resolve(caller, target).deliver(Mail(caller.path, target, message, False))
async def followup_task(caller, target, message): resolve(caller, target).deliver(Mail(caller.path, target, message, True))
async def wait_agent(caller, timeout_ms=30_000):
    caller.mail_event.clear()
    try: await asyncio.wait_for(caller.mail_event.wait(), timeout_ms / 1000)
    except asyncio.TimeoutError: return {"status": "timeout"}
    return {"updates": sorted({m.author for m in caller.mailbox})}      # summary, not content
```

Add: relative path resolution (`resolve("../sibling")`), `interrupt_agent` (cancel `turn_task` at a
boundary), persistence of edges `(parent, child, status)` in SQLite, tree shutdown that awaits children,
and an event stream (`spawn_begin/end`, `waiting_begin/end`) for the UI.

### Acceptance tests

1. Root spawns `a` and `b` concurrently; both run in parallel (wall time < sum); root receives two
   FINAL_ANSWER messages and `wait_agent` returns `{"updates": ["/root/a", "/root/b"]}` without content.
2. Spawning a 5th agent with `max_threads=4` → model-visible error; no partial registry state remains.
3. `depth > max_depth` → "Agent depth limit reached. Solve the task yourself."
4. `send_message` to an idle agent does not start a turn; `followup_task` does; message delivered to a
   running agent appears in its history only after the current tool call completes.
5. Child inherits parent's approval policy; attempting to spawn with a more permissive policy is
   impossible via tool args.
6. Parent shutdown while child is running → child result still recorded before shutdown completes.
7. Child raising an exception → parent receives `Agent errored: …` (truncated) and continues.
8. User input during `wait_agent` → wait returns early with an interruption marker.
9. Restart process → tree reconstructed from persisted edges; `list_agents` shows the same paths.

---

## Interview questions (with model answers)

**Q1. How does Codex implement sub-agents? What is a sub-agent physically?**
A: A separate `CodexThread`/`Session` in the same `ThreadManager`, tagged with
`SessionSource::SubAgent(ThreadSpawn{parent, depth, agent_path, role})`, with its own history and rollout;
created through `AgentControl::spawn` after reserving a slot/path in `AgentRegistry`; parent→child edge
persisted in `agent-graph-store`; it inherits the parent's live approval policy, sandbox/permission
profile, cwd and environments (optionally narrowed).

**Q2. Compare V1 and V2 multi-agent APIs. Why did they change?**
A: V1: id-addressed, depth-limited (default depth 1), parent pulls results with `wait_agent`,
`send_input` with optional interrupt, explicit close/resume. V2: path-addressed tasks, results pushed to
the parent's mailbox, `wait_agent` waits for any activity and returns summaries (token-efficient), separate
`send_message` (queue) vs `followup_task` (wake), `interrupt_agent`, `list_agents`, nested delegation for
capable models, default full-history forks. Motivation: long-lived collaborative agents, fewer polling
turns, less duplicated content, better human steering.

**Q3. How do agents communicate, and what ordering/delivery guarantees exist?**
A: `InterAgentCommunication` items enqueued into the recipient's mailbox/input queue; delivered at message
boundaries; `trigger_turn` decides whether to start a turn; "successful delivery means accepted, not read
by the model"; mail survives eviction and is re-spliced to preserve order; every send/receive is traced.

**Q4. What prevents runaway costs or infinite recursion?**
A: Max concurrent threads per session (6 V1 / 4 V2 default), V1 depth limit, V2 delegation only for
models trained for it, rollout budgets, model-facing limit errors, internal agents with collab disabled,
wait timeouts with a hard max.

**Q5. A parent spawned three workers editing the same repo. What can go wrong and how would you fix it?**
A: Conflicting edits, reverted work, inconsistent builds. Codex mitigates by prompting (ownership, "not
alone in the codebase") only. Stronger designs: per-worker git worktrees and merge step; file-level
leases on a message board; assign disjoint file sets; a reviewer agent; serialize writes through the
parent.

**Q6. Why push child results into the parent's context instead of returning them from `wait`?**
A: Avoid polling turns and duplication; results arrive even if the parent is doing other work; the
parent's next model call sees them at a boundary; `wait` becomes a cheap synchronization primitive. Risk:
context flooding — mitigated by concise final answers and summaries.

**Q7. How does Codex keep a sub-agent from escalating privileges?**
A: Runtime overrides copy the live parent turn's approval policy, reviewer, cwd, permission profile;
roles "never replace the parent session's authority"; environment selection must be a subset of the
parent's; delegates are forced to `never` approvals; catalog overrides can't expose harness-only
parameters.

**Q8. What's the difference between a delegate (review/Guardian) and a spawned sub-agent?**
A: Delegate: fixed-purpose, started by the harness (not the model), `never` approvals, often isolated
extensions, result consumed programmatically (agent-as-function). Spawned sub-agent: model-initiated,
conversational, addressable, can receive follow-ups, results delivered as messages.

**Q9 (system design). Design a multi-agent coding system where agents run on different machines.**
A: Keep the `AgentControl` contract (spawn/send/interrupt/list/mailbox) and implement a remote backend:
a coordinator service owns the agent tree and durable mailboxes (queue per agent path, at-least-once with
idempotent message ids — `InterAgentCommunication.id`), executors run threads near the code (exec-server
protocol), graph edges in a DB, leases/heartbeats for liveness, budgets per tree, W3C trace context across
hops, approvals routed to the human's client via the app-server, cancellation propagation down the tree,
and residency/eviction to scale.

**Q10 (system design). Design the orchestration for "migrate 200 services to a new logging library".**
A: Root planner enumerates services → spawns workers with `fork_turns: "none"` and a focused role
(instructions + skill for the migration recipe), bounded concurrency (slots), each in its own worktree;
workers report structured results (FINAL_ANSWER with JSON: status, PR link, failing tests); a message
board channel for shared learnings ("gotcha in service X"); root uses `wait_agent` loops, retries failures
with `followup_task`, aggregates; hooks enforce tests before commit; budget per worker; human approval only
at PR level.

**Q11. How would you test multi-agent behavior deterministically?**
A: Scripted mock model (responses keyed by agent path and turn), virtual clock for timeouts, assertions on
mailbox contents and event sequences, fault injection (spawn failure mid-way, eviction during delivery,
shutdown during child turn), property tests on registry invariants (slots never exceed max, no leaked
reservations). Codex's `core/src/agent/control_tests.rs` (6k+ lines) and
`core/src/tools/handlers/multi_agents_tests.rs` are the reference.

---

## Exercises in this repo

1. **See the collaboration tools your model gets** (verified on this machine — the default model reports
   `"multiAgentVersion":"v2"`):
   ```bash
   codex debug prompt-input "hi" | jq -r '.. | objects | select(.type=="namespace" or .type=="function") | .name'
   # -> ... collaboration, followup_task, interrupt_agent, list_agents, send_message, spawn_agent, wait_agent
   codex debug prompt-input "hi" | jq '.. | objects | select(.name=="spawn_agent")' | head -60
   ```
2. **Run a real fan-out and watch the items**:
   ```bash
   codex exec --json --skip-git-repo-check --ephemeral \
     "Spawn two explorer sub-agents in parallel: one counts .rs files under codex-rs/core/src/agent, the other under codex-rs/core/src/tools. Wait for both and report the totals." \
     | jq -c 'select(.item.type? == "collab_tool_call" or .type == "turn.completed")'
   ```
   Map the lines to `CollabToolCallItem` in `codex-rs/exec/src/exec_events.rs`.
3. **Define a custom role**: add to `~/.codex/config.toml`
   ```toml
   [agents.reviewer]
   description = "Read-only reviewer. Use to double-check diffs."
   config_file = "./agents/reviewer.toml"
   ```
   with `~/.codex/agents/reviewer.toml` containing `developer_instructions = "Only review; never edit."`
   then re-run exercise 1 and confirm `reviewer` appears in the `agent_type` description.
4. **Read the invariants via tests**:
   ```bash
   cd codex-rs && cargo test -p codex-core agent::registry -- --nocapture
   cargo test -p codex-core multi_agents -- --list | head -40
   ```
   Pick three tests and explain which invariant each protects (slots, paths, depth, mailbox order).
5. **Trace a message**: `codex exec` logs to stderr only when you opt in with `RUST_LOG`
   (`exec/src/lib.rs:281-394`), so run exercise 2 as
   `RUST_LOG=codex_otel.agent_communication=info codex exec --json ... 2> comm.log >/dev/null` and grep
   `comm.log` for `state="send"` / `state="receive"` pairs (`core/src/agent_communication.rs:76-110`).
   Note: content is logged only in encrypted/`[plaintext]`-placeholder form (`send_log_content`, `:64`).
