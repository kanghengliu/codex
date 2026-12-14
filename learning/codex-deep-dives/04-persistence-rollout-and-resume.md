# 04: Persistence: Rollout Files, Thread Store, Resume, and Fork

> Source snapshot: branch `learning-path`, commit `35f04c93ba`. Paths are relative to
> `codex-rs/`. Line numbers are from this snapshot.
>
> Scope: how a live thread is written to disk (rollout JSONL), what is and is not persisted,
> durability barriers, the `ThreadStore` abstraction, how a thread is resumed or forked by
> replaying the rollout, and how compaction checkpoints bound that replay. The SQLite metadata
> index (`state` crate) and trace bundles (`rollout-trace`) are sketched only.

---

## TL;DR

- **A thread is an append-only JSONL file:** `~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<thread_id>.jsonl`.
  Every line is `{"timestamp", "ordinal"?, "type", "payload"}` where `type` is a `RolloutItem`
  variant: `session_meta`, `response_item`, `event_msg`, `turn_context`, `world_state`,
  `compacted`, `token_usage_record`, and so on (`history/src/lib.rs:453`).
- **Writes go through a single writer task fed by a channel** (`RolloutRecorder`,
  `rollout/src/recorder.rs:85`). Appends are fire-and-forget. `flush()` and `persist()` are
  explicit **barriers** that return only once the writes are durable. The turn loop uses them at
  the points that matter: before `TurnComplete`/`TurnAborted`, and when user input is accepted.
- **Creation is lazy.** A new thread's file is not created until something forces
  materialization, normally the first accepted user turn. Opening Codex and quitting leaves no
  empty session file. Failed writes keep the unwritten suffix in memory, reopen the file, and
  retry once per barrier.
- **A persistence policy filters what reaches disk.** Model-visible items, lifecycle events,
  settings, context baselines, and compaction checkpoints are kept. Streaming deltas
  (`AgentMessageContentDelta`, `ExecCommandOutputDelta`, reasoning deltas) and
  `CompactionTrigger` sentinels are dropped (`rollout/src/policy.rs`). Tool outputs are stored
  **untruncated**, while live history truncates them.
- **Resume = replay, bounded by the newest compaction.** `reconstruct_rollout`
  (`core/src/session/rollout_reconstruction.rs:226`) scans the items **backward** to find the
  newest usable `Compacted` checkpoint, its turn state, and rollback markers. It then installs the
  checkpoint's `replacement_history` and replays only the suffix **forward**. Context baselines and
  previous-turn settings are restored so the next turn sends diffs instead of re-injecting everything.

---

## Mental model

```mermaid
flowchart LR
    subgraph Live session
      S[Session::record_* / send_event] -->|RolloutItem| P[persist_rollout_items<br/>session/mod.rs:6001]
      P --> LT[LiveThread::append_items<br/>thread-store/src/live_thread.rs:302]
      LT --> TS[(ThreadStore trait<br/>thread-store/src/store.rs:192)]
    end
    TS -->|LocalThreadStore| RR[RolloutRecorder<br/>mpsc RolloutCmd]
    RR --> W[rollout_writer task<br/>recorder.rs:1977]
    W -->|policy filter + ordinal| F[(rollout-....jsonl)]
    TS -->|metadata| DB[(SQLite state DB<br/>thread list / search)]
    F -->|load_rollout_items<br/>recorder.rs:1141| IH[InitialHistory::Resumed / Forked]
    IH --> RI[Session::record_initial_history<br/>session/mod.rs:1963]
    RI --> RC[reconstruct_rollout<br/>reverse scan + forward replay]
    RC --> CM[ContextManager + baselines]
```

### Lifecycle of the rollout across one turn

```mermaid
sequenceDiagram
    participant T as Turn task
    participant S as Session
    participant W as rollout writer
    participant D as Disk
    T->>S: record user message (PersistContext::TurnStart)
    S->>W: AddItems([event_msg UserMessage, response_item user msg, turn_context, world_state])
    S->>W: Persist (materialize if deferred)
    W->>D: create file, write session_meta, write pending items, flush
    loop sampling steps
        T->>S: record reasoning / function_call / function_call_output
        S->>W: AddItems(...)  (fire-and-forget, written if materialized)
        T->>S: send_event(deltas)  (filtered out by policy)
    end
    T->>S: flush_rollout()          (barrier before terminal event)
    W->>D: write + flush
    T->>S: send_event(TurnComplete) -> AddItems(event_msg)
    T->>S: flush_rollout()          (barrier after terminal event)
```

---

## Code walkthrough

### 1. The on-disk record: `RolloutItem` and `RolloutLine`

`history/src/lib.rs:453`:

```rust
pub enum RolloutItem {
    SessionMeta(Box<SessionMetaLine>),          // id, cwd, originator, cli_version, model_provider, base_instructions, git, ...
    DynamicToolsUpdated { thread_id, tools },
    ResponseItem(ResponseItemEnvelope),         // the model-visible transcript, with harness metadata
    InterAgentCommunication(InterAgentCommunication),
    InterAgentCommunicationMetadata { trigger_turn: bool },
    Compacted(Box<CompactedItem>),              // compaction checkpoint (see section 6)
    TurnContext(TurnContextItem),               // per-turn settings: model, cwd, policies, comp_hash, ...
    TokenUsageRecord(TokenUsageRecord),
    WorldState(WorldStateItem),                 // context-diff baseline (doc 03)
    SecurityRiskScore(SecurityRiskScore),
    RetainedContext(RetainedContextEvent),
    EventMsg { event: EventMsg, metadata: Option<RolloutEventMetadata> },  // the protocol events
    RealtimeItem(RealtimeItem),
}
```

Each line is a `RolloutLine` (`history/src/lib.rs:701`): `{ timestamp, ordinal?, #[flatten] item }`.
The wire enum (`history/src/rollout_payload.rs:50`) is `#[serde(tag = "type", rename_all = "snake_case")]`
with a `payload` field, so a line looks like:

```json
{"timestamp":"2024-01-01T00:00:01.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"fix the test"}]}}
```

(This is the same format the tests synthesize, for example `core/tests/suite/client.rs:~1176`.)

**Why store two parallel streams, `ResponseItem` *and* `EventMsg`?** They serve two consumers.
`ResponseItem`s are what the **model** saw, and resume rebuilds the `ContextManager` from them.
`EventMsg`s are what the **UI** saw (`UserMessage`, `AgentMessage`, `TurnStarted/Complete/Aborted`,
`ExecCommandEnd`, ...), and a client rebuilds its transcript view and turn boundaries from them.
They can legitimately differ. Contextual injections are model-visible but not shown as user
messages, and compaction rewrites the model's view while the UI transcript keeps the original turns.

### 2. Where items enter persistence

All writes go through `Session::persist_rollout_items` (`core/src/session/mod.rs:6001`), which
calls `LiveThread::append_items`:

```rust
pub(crate) async fn persist_rollout_items(&self, items: &[RolloutItem]) -> bool {
    Self::append_rollout_items(self.live_thread(), &self.services.local_agent_runtime, self.thread_id, items).await
}
// append_rollout_items: on error -> error!("failed to record rollout items: {e:#}") and return false
```

There are two main producers:

- **Conversation items**: `record_conversation_items` (`mod.rs:4383`) leads to
  `record_prepared_items`, which appends to the in-memory `ContextManager` *and* persists the
  same envelopes. Before persisting, it stamps tool outputs with the
  `history_truncation_token_limit` that live history used (`mod.rs:~4446`), so replay truncates
  identically.
- **Events**: every `send_event` goes through `send_event_raw_with_persistence`
  (`mod.rs:3245`):

```rust
// Persist the event into rollout storage; the store applies its persistence policy.
if persist {
    let rollout_items = vec![RolloutItem::EventMsg { event: event.msg.clone(), metadata }];
    self.persist_rollout_items(&rollout_items).await;
}
self.services.rollout_thread_trace.record_protocol_event(&event.msg);
...
self.deliver_event_raw(event).await;      // only AFTER persistence is enqueued
```

The **persist-then-deliver** ordering is deliberate. Once a client observes an event, that event
is at least queued for the rollout, in the same order the client saw it.

### 3. The persistence policy

`rollout/src/policy.rs` (`persisted_rollout_item`) decides what reaches disk:

```rust
match item {
    RolloutItem::ResponseItem(response_item) =>
        should_persist_response_item(&response_item.item).then_some(Cow::Borrowed(item)),
    RolloutItem::EventMsg { event: ev, metadata } => persisted_event_msg(ev, history_mode)...,
    RolloutItem::RealtimeItem(_) => matches!(history_mode, ThreadHistoryMode::Paginated).then_some(..),
    // Persist Codex executive markers so we can analyze flows (e.g., compaction, API turns).
    RolloutItem::Compacted(_) | RolloutItem::TurnContext(_) | RolloutItem::TokenUsageRecord(_)
    | RolloutItem::WorldState(_) | RolloutItem::RetainedContext(_) | ... | RolloutItem::SessionMeta(_) => Some(Cow::Borrowed(item)),
}
```

- `ResponseItem::CompactionTrigger` and `Other` are **not** persisted. The trigger is a
  request-only sentinel (doc 03).
- Streaming deltas (`AgentMessageContentDelta`, `ExecCommandOutputDelta`, `PlanDelta`,
  `ReasoningContentDelta`, ...) return `None`. The final items carry the full content, so deltas
  would only multiply file size.
- Large MCP payloads and command output in events are truncated for persistence
  (`PERSISTED_MCP_RESULT_MAX_BYTES = 64 KiB`, `PERSISTED_COMMAND_OUTPUT_MAX_BYTES = 64 KiB`).
  These are *display* copies. The model-visible `function_call_output` in the `ResponseItem`
  stream stays intact.
- `ThreadHistoryMode` (`Legacy` vs `Paginated`) changes a few rules. Paginated stores keep
  realtime items and certain sub-agent activity events differently.

### 4. The writer: a single task, buffered, with barriers

`RolloutRecorder` (`rollout/src/recorder.rs:85`) is a cloneable handle around
`tx: Sender<RolloutCmd>`:

```rust
enum RolloutCmd {
    AddItems(Vec<RolloutItem>),
    ReadUnpersistedSessionMeta { ack },
    Persist  { ack: oneshot::Sender<std::io::Result<()>> },   // materialize + write everything
    Flush    { ack: oneshot::Sender<std::io::Result<()>> },   // "Ensure all prior writes are processed"
    Shutdown { ack },
    Discard  { ack },
}
```

The writer loop (`recorder.rs:1977`) processes commands strictly in order, so a `Flush` ack means
every earlier `AddItems` has been handled:

```rust
while let Some(cmd) = rx.recv().await {
    match cmd {
        RolloutCmd::AddItems(items) => { state.add_items(items); state.flush_if_materialized().await; }
        RolloutCmd::Persist { ack }  => { let _ = ack.send(state.persist().await); }
        RolloutCmd::Flush { ack }    => { let _ = ack.send(state.flush().await); }
        RolloutCmd::Discard { ack }  => { let _ = ack.send(()); break; }
        RolloutCmd::Shutdown { ack } => match state.shutdown().await {
            Ok(()) => { let _ = ack.send(Ok(())); break; }
            Err(err) => { let _ = ack.send(Err(err)); }     // stay alive so the caller can retry
        },
        ...
    }
}
```

`RolloutWriterState` (`recorder.rs:~1758`) carries the durability logic:

```rust
/// Items are first appended to `pending_items`; persist/flush/shutdown remove each item from that
/// queue only after it is written successfully. I/O failures drop the file handle but keep the
/// unwritten suffix so the next barrier can reopen the file and retry.
struct RolloutWriterState {
    writer: Option<JsonlWriter>,
    /// True until a newly created rollout is first materialized.
    deferred_creation: bool,
    pending_items: Vec<RolloutItem>,
    meta: Option<(SessionMeta, RolloutGitInfo)>,   // written as the first line on materialization
    ordinal_state: RolloutOrdinalState,
    ...
}
```

- **Lazy creation.** `is_deferred() = writer.is_none() && deferred_creation`. `AddItems` only
  buffers while deferred. The first `persist()` opens the file, writes `session_meta`, then
  drains `pending_items`. When an untouched session is shut down, `shutdown()` sees
  `is_deferred() && pending_items.is_empty()` and returns without creating a file.
- **At-least-once write with reopen.** `write_pending_with_recovery` tries once. On failure it
  drops the handle (`enter_recovery_mode`), reopens, and retries. Items are removed from
  `pending_items` only after `write_rollout_item` succeeds. A transient error (a full disk that
  was then cleared, NFS hiccups) costs at most a retry and never silently loses items.
- **Ordinals.** Each written line gets a monotonically increasing `ordinal`. Forks reference
  parent history by ordinal (`history_base`, `forked_from_ordinal_exclusive`) instead of copying it.
- **Writer lock** (`rollout/src/writer_lock.rs`): *"Shared cross-process ownership for local thread
  writers"*. Two Codex processes cannot append to the same rollout at once.

Who triggers barriers in the turn loop:

| Barrier | Where | Why |
|---|---|---|
| `persist(PersistContext::TurnStart)` | when the first turn input is recorded | Materialize the file so the thread is listable and resumable once the user commits to it |
| `persist(SteeredUserInput)` | steer recorded | Accepted user text must not be lost |
| `flush_rollout()` before the terminal event | task future loop (`tasks/mod.rs:~533`), `flush_rollout_before_terminal_event` in abort | Anything the UI considers "done" must be on disk |
| `flush_rollout()` after `TurnComplete`/`TurnAborted` | `tasks/mod.rs:~1180`, `:1459` | Buffering writers might not otherwise flush the terminal line |
| `flush` at resume | `record_initial_history` | The `ThreadSettingsApplied` written on resume is durable |

`PersistContext::allows_background_persistence` (`thread-store/src/store.rs:167`) lets a store
enqueue `TurnStart`/`SteeredUserInput`/`SubagentSpawn` checkpoints and fence them at the next
barrier, so sampling is not blocked on fsync-like latency.

### 5. The `ThreadStore` abstraction

`thread-store/src/store.rs:192`:

```rust
/// Storage-neutral thread persistence boundary.
pub trait ThreadStore: Any + Send + Sync {
    fn create_thread(&self, params: CreateThreadParams) -> ThreadStoreFuture<'_, ()>;
    fn resume_thread(...);
    /// Appends raw rollout items to a live thread.
    /// Implementations should apply the shared rollout persistence policy before writing ...
    fn append_items(&self, params: AppendThreadItemsParams) -> ThreadStoreFuture<'_, ()>;
    /// Materializes the thread if persistence is lazy, then persists all queued items.
    fn persist_thread(&self, thread_id: ThreadId, context: PersistContext) -> ThreadStoreFuture<'_, ()>;
    /// Flushes all queued items and returns once they are durable/readable.
    fn flush_thread(&self, thread_id: ThreadId) -> ThreadStoreFuture<'_, ()>;
    fn shutdown_thread(&self, thread_id: ThreadId) -> ThreadStoreFuture<'_, ()>;
    fn load_history(...);
    fn read_thread(&self, params: ReadThreadParams) -> ThreadStoreFuture<'_, StoredThread>;
    fn list_threads(&self, params: ListThreadsParams) -> ThreadStoreFuture<'_, ThreadPage>;
    ...
}
```

Implementations include `LocalThreadStore` (`thread-store/src/local/`), which uses
`RolloutRecorder` plus a SQLite metadata index (`state` crate: *"SQLite-backed state for rollout
metadata... extracts rollout metadata from JSONL rollouts and mirrors it into a local SQLite
database"*), and an `in_memory.rs` store for tests. `LiveThread` (`thread-store/src/live_thread.rs:44`)
is the per-thread handle the session holds. It forwards appends to the store and keeps metadata
(title, timestamps, git info) in sync.

**Why the indirection?** The core should not know whether a thread lives in a local file, a
remote service, or memory. The JSONL file is the source of truth locally. SQLite is a
rebuildable **index** for fast listing and search, and it can be backfilled from the JSONL files
(`start_background_rollout_migration` in `ThreadManager`).

Separately, `message-history` (`~/.codex/history.jsonl`) is a global, cross-session log of prompts
used for up-arrow recall in the TUI. It is written with single `O_APPEND` `write(2)` calls so that
concurrent processes do not interleave lines. It plays no part in resume.

### 6. Compaction checkpoints: `CompactedItem`

`history/src/lib.rs:622`:

```rust
pub struct CompactedItem {
    pub message: String,                                   // summary text (local) / description
    pub replacement_history: Option<Vec<ResponseItemEnvelope>>, // the FULL new model-visible history
    pub guardian_history: Option<GuardianHistoryCheckpoint>,
    pub retained_context: Option<RetainedContext>,
    pub window_number: Option<u64>,
    pub first_window_id / previous_window_id / window_id: Option<ContextWindowId>,
    /// Responses API ID for the model-backed compaction request, when one exists.
    pub compaction_response_id: Option<String>,
    /// Snapshot of the latest reachable token usage record when this compaction was written.
    ...
    pub resume_metadata: Option<...>,                     // previous turn settings, last started turn, ...
}
```

Storing the **entire replacement history** in the checkpoint makes resume cost proportional to
*items since the last compaction*, not the length of the thread. Without it (legacy rollouts with
`replacement_history: None`), resume has to replay everything and re-run
`build_compacted_history` at each legacy checkpoint (`rollout_reconstruction.rs:~620-640`).

### 7. Resume: `record_initial_history` and `reconstruct_rollout`

Flow: `ThreadManager::resume_thread_with_history` (`core/src/thread_manager.rs:1806`) spawns a new
session with `InitialHistory::Resumed(ResumedHistory { conversation_id, history, rollout_path })`,
loaded via `RolloutRecorder::get_rollout_history` (`recorder.rs:1209`, which calls
`load_rollout_items`, `:1141`). `load_rollout_items` is tolerant: it skips lines that fail to
parse (counting `parse_errors`), skips legacy `ghost_snapshot` lines, rejects unknown history modes,
and takes the thread id from the **first** `SessionMeta` (later ones can come from copied fork
history).

`Session::record_initial_history` (`core/src/session/mod.rs:1963`), resumed branch:

```rust
InitialHistory::Resumed(resumed_history) => {
    let turn_context = self.new_default_turn().await;
    let rollout_items = resumed_history.history;
    // last status was Interrupted? keep it so the UI can offer recovery
    let previous_turn_settings = self.apply_rollout_reconstruction(&turn_context, &rollout_items).await;
    // If resuming, warn when the last recorded model differs from the current one.
    if let Some(prev) = previous_turn_settings.as_ref().map(|s| s.model.as_str()).filter(|m| *m != curr) {
        self.send_event(&turn_context, EventMsg::Warning(WarningEvent { message: format!(
            "This session was recorded with model `{prev}` but is resuming with `{curr}`. ...") })).await;
    }
    // Seed usage info from the recorded rollout so UIs can show token counts immediately.
    if let Some(info) = Self::last_token_info_from_rollout(&rollout_items) { state.set_token_info(Some(info)); }
    // Persist changed effective settings even when no turn follows the resume.
    if persisted_settings != Some(&current_settings) { self.persist_rollout_items(&[ThreadSettingsApplied ..]).await; }
    // Defer seeding the session's initial context until the first turn starts ...
    if !is_subagent { let _ = self.flush_rollout().await; }
    None
}
```

`ContextManager::reconstruct_rollout` (`rollout_reconstruction.rs:226`) does the replay in two
passes.

**Pass 0: choose the checkpoint.** `select_input_compaction` (`:67`) takes only the **newest**
`Compacted` item:

```rust
// Only the newest compaction can bound replay. If it is incomplete, an older compaction
// cannot replace the history or window state that the newer one may have changed.
if compacted.replacement_history.is_none() || compacted.window_number.is_none()
    || (compacted.resume_metadata.is_none() && !matches!(history_mode, ThreadHistoryMode::Paginated)) {
    return None;                       // fall back to full replay
}
Some(ReplayCheckpoint { compacted, suffix: &rollout_items[index + 1..] })
```

**Pass 1: reverse scan** over the suffix (`:~333-520`). Walking backward and grouping items into
*turn segments* (closed by `TurnStarted`) finds, cheaply and correctly:

- the latest `TurnContextItem`. That gives `previous_turn_settings` (model, `comp_hash`, ...) and
  the `reference_context_item` **diff baseline**. A compaction seen in the same segment before any
  `TurnContext` marks the baseline as `Cleared` (*"Looking backward, compaction clears any older
  baseline unless a newer `TurnContextItem` in this same segment has already re-established it."*),
- **rollbacks**: `ThreadRolledBack { num_turns }` becomes "skip the next N user-turn segments we
  finalize". In reverse order, dropping the newest N turns is simply skipping,
- `WorldState` items to rebuild the world-state baseline,
- late `TurnComplete` events whose turn id does not match (stop hooks can finish after a newer
  turn has started), which are tracked instead of mis-attributed.

**Pass 2: forward replay** (`:~562-650`). Install the checkpoint's `replacement_history`
(`history.replace_annotated`), then for each suffix item: `ResponseItem` goes to
`history.replay_annotated_item(.., truncation_policy)`, `InterAgentCommunication` is converted to
a model input item, `RetainedContext` is applied, and so on.

**Why reverse then forward?** The state needed to *continue*, such as the latest settings, the
latest baseline, and which turns rollback removed, is determined by the *end* of the log, and
rollback semantics are naturally expressed from the end. The transcript itself has to be rebuilt
in order. Doing both in one forward pass would mean tentatively applying turns and then undoing
them when a later rollback marker appears.

After reconstruction, `apply_rollout_reconstruction` (`mod.rs:2164`) installs the history,
reference context, world-state baseline, window ids, and token info. The **initial context is not
re-injected on resume** if a baseline was restored. The next turn diffs against the persisted
baseline, so a resumed conversation looks to the model like one that never stopped, and the cached
prefix is identical.

### 8. Fork

`InitialHistory::Forked(Vec<RolloutItem>)` (same function, the `Forked` arm) replays the parent's
items the same way (assigning ids to items that lack them). Then, depending on `ForkPersistence`:

- `Referenced { inherited_item_count, history_base }`: the child's rollout **does not copy** the
  parent's lines. It records a `history_base` (parent thread plus ordinal range) and only the
  child's own settings (`rollout_items.drain(..*inherited_item_count)`). This makes cheap forks and
  sub-agents possible without duplicating megabytes.
- `Copied` / `CopiedDeferred`: the prefix is copied into the child's file (deferred for sub-agent
  spawns so the durability fence can overlap with other work).

Forks also handle the unfinished-call case. A fork taken mid-turn may contain a `function_call`
whose output never arrived in the parent. `restored_through_sequence` tells normalization that
such calls "may be unfinished", so a synthetic output is inserted silently instead of tripping
the debug panic (doc 03).

### 9. Recovering an interrupted turn

When the process died mid-turn, the log ends with `TurnStarted` and no terminal event.
`last_started_turn_id` and `turn_attribution` from reconstruction, plus `Op::RecoverTurn` /
`CodexThread::recover_turn_if_idle` (`codex_thread.rs:807`), let a host resume that **same turn
id**. Its history is already restored, dangling calls are paired with `"aborted"` outputs at
projection time, and sampling continues. `suite::turn_input_submission::recover_turn_if_idle_preserves_id_and_resumes_plan_mode`
covers this.

---

## Design decisions & trade-offs

1. **JSONL append-only log as the source of truth.** It is human-inspectable (`jq`), crash-tolerant
   (a torn last line is just a parse error that gets skipped), and append is the cheapest durable
   write. Event sourcing means resume, fork, rollback, analytics, and eval replays are all functions
   of the log. The cost is that reads need replay, which compaction checkpoints bound, and listing
   or search needs an index (SQLite).
2. **A single writer task with a channel instead of a mutex around a file.** Callers never block on
   I/O for ordinary appends. Ordering is the channel order. Barriers are ordinary commands with
   oneshot acks, so "flush" means exactly "everything enqueued before this is on disk". A
   per-thread writer also isolates a stuck disk to that thread.
3. **Lazy materialization.** It avoids empty session files, and it makes "what counts as a thread"
   a product decision (the first accepted input). The risk is losing pre-materialization state on a
   crash, which is acceptable because nothing user-authored exists yet.
4. **Persist model view and UI view separately.** This costs some duplication (a user message
   appears as both an `EventMsg::UserMessage` and a `ResponseItem`) but allows faithful rebuilding
   of both the model's context and the user's transcript, even after compaction rewrote the former.
5. **Store full tool outputs, truncate live.** The rollout is an audit and eval record. Truncation
   is a model-context concern recorded as metadata so replay stays consistent.
6. **Compaction checkpoints carry the full replacement history.** The checkpoints get larger, but
   resume time stays O(items since the last compaction).

Other agents:
- **Claude Code** stores each session as JSONL under `~/.claude/projects/<project>/<session-id>.jsonl`
  (one message or event per line) and supports `--continue`/`--resume`. Compaction boundaries are
  recorded so resumed sessions start from the summary.
- **OpenHands** is explicitly event-sourced: an `EventStream` of Actions and Observations persisted
  to a file store, with agent state restorable from the stream.
- **Aider** keeps `.aider.chat.history.md` (human-readable markdown) and `.aider.input.history`.
  Restoring a chat is optional and less structured (`--restore-chat-history`).
- **opencode** persists sessions, messages, and parts as JSON documents in its storage directory,
  keyed by ids, which is closer to a document store than to a log.

### What breaks if you change...

| Change | Consequence |
|---|---|
| Deliver events before persisting them | A client can show something that never reaches disk, so resume shows a different transcript |
| Remove the flush before `TurnComplete` | "Done" turns can be missing their last items after a crash or quick resume |
| Persist deltas | Files grow by 10-100x, and replay must ignore them anyway |
| Store only the summary in `CompactedItem` | Resume must replay from the beginning and re-run compaction logic, which is slow and can diverge |
| Forward-only replay with rollback | Turns have to be applied and then undone. Baselines after rollback are wrong unless carefully reverted |
| Truncate tool outputs on disk | Evals and audits lose evidence, and changing the model's truncation limit cannot be replayed faithfully |

---

## Failure modes & edge cases handled

1. **Disk write fails.** Items stay in `pending_items`, the handle is dropped and reopened, and the
   write is retried once per barrier. Turn finalization emits a `Warning` ("Failed to save the
   conversation transcript; Codex will continue retrying") instead of failing the turn
   (`tasks/mod.rs:~540`).
2. **Writer task dies.** `terminal_failure` is recorded, and later calls return that error instead of
   hanging.
3. **Shutdown with pending items fails.** The writer stays alive (`Err` arm does not `break`) so the
   caller can retry.
4. **Corrupt or partial lines.** Skipped with a warning and counted. An empty file is an error
   ("empty session file").
5. **Unknown history mode** written by a newer version is rejected early instead of being
   misinterpreted.
6. **Resume with a different model.** A warning is emitted, previous-turn settings are restored so
   pre-turn compaction can handle a context-window downshift, and base instructions are preserved
   (`suite::resume::resume_switches_models_preserves_base_instructions`).
7. **Legacy compaction without `replacement_history`.** Full replay with in-place rebuild, and the
   baseline is cleared so context is re-injected (*"accept the temporary out-of-distribution prompt
   shape"*).
8. **Rollback beyond the number of user turns.** History and metadata are cleared consistently
   (`reconstruct_history_rollback_clears_history_and_metadata_when_exceeding_user_turns`).
9. **Late `TurnComplete` from a stop hook** after a newer `TurnStarted`. Tracked in
   `late_completed_turn_ids` so it is not attributed to the wrong segment.
10. **Two processes on one thread.** The writer lock prevents concurrent appends.
11. **Crash mid-turn.** `TurnStarted` without a terminal event is detected, and the turn can be
    recovered under the same id. Dangling calls are repaired at projection.
12. **Session opened and closed without input.** No file is created (deferred plus empty
    shutdown).

---

## Replicate it: a rollout store in ~250 lines of Python

### Interfaces

```python
@dataclass
class RolloutLine:
    timestamp: str
    ordinal: int
    type: str            # "session_meta" | "response_item" | "event_msg" | "turn_context" | "compacted" | ...
    payload: dict

class RolloutWriter:
    def __init__(self, path: Path, meta: dict): ...       # deferred: no file yet
    def append(self, items: list[tuple[str, dict]]) -> None   # non-blocking, enqueue
    async def persist(self) -> None                        # materialize + write all pending
    async def flush(self) -> None                          # barrier
    async def shutdown(self) -> None
    # internal: asyncio.Queue of commands; one consumer task; pending list; reopen-and-retry once

PERSIST_TYPES = {"session_meta", "response_item", "turn_context", "compacted", "world_state", "token_usage_record"}
PERSIST_EVENTS = {"user_message", "agent_message", "turn_started", "turn_complete", "turn_aborted", "error", "thread_rolled_back"}

def load(path: Path) -> list[RolloutLine]                  # tolerant parser
def reconstruct(lines: list[RolloutLine]) -> "Reconstruction"
@dataclass
class Reconstruction:
    history: list[dict]
    baseline: dict | None
    last_settings: dict | None
    last_started_turn: str | None
    unfinished_turn: bool
```

### Pseudocode

```python
async def _run(self):                                  # writer task
    while (cmd := await self.q.get()):
        match cmd:
            case ("add", items): self.pending += [i for i in items if keep(i)]; await self._write_if_open()
            case ("persist", fut): fut.set_result(await self._write(materialize=True))
            case ("flush", fut):   fut.set_result(await self._write(materialize=False))
            case ("shutdown", fut):
                if self.f is None and not self.pending: fut.set_result(None); return
                try: await self._write(True); fut.set_result(None); return
                except Exception as e: fut.set_exception(e)       # stay alive

async def _write(self, materialize):
    for attempt in range(2):
        try:
            if self.f is None:
                if not materialize and self.deferred: return
                self.f = open(self.path, "a"); self.deferred = False
                if self.meta: self._line("session_meta", self.meta); self.meta = None
            n = 0
            for t, p in self.pending:
                self._line(t, p); n += 1
            self.f.flush(); del self.pending[:n]; return
        except OSError:
            self.f = None                                         # reopen and retry once
            if attempt: raise

def reconstruct(lines):
    idx = max((i for i, l in enumerate(lines) if l.type == "compacted" and l.payload.get("replacement_history")), default=None)
    base = lines[idx].payload["replacement_history"] if idx is not None else []
    suffix = lines[idx + 1:] if idx is not None else lines
    # reverse pass: settings, baseline, rollback
    skip, settings, baseline, started, completed = 0, None, None, None, set()
    for l in reversed(suffix):
        if l.type == "event_msg" and l.payload["type"] == "thread_rolled_back": skip += l.payload["num_turns"]
        elif l.type == "turn_context" and settings is None: settings = l.payload
        elif l.type == "world_state" and baseline is None: baseline = l.payload
        elif l.type == "event_msg" and l.payload["type"] == "turn_complete": completed.add(l.payload["turn_id"])
        elif l.type == "event_msg" and l.payload["type"] == "turn_started" and started is None: started = l.payload["turn_id"]
    # forward pass: rebuild transcript, dropping the newest `skip` user turns
    history = list(base) + [l.payload for l in suffix if l.type == "response_item"]
    history = drop_last_user_turns(history, skip)
    return Reconstruction(history, baseline, settings, started, started is not None and started not in completed)
```

### Acceptance tests

1. **Lazy creation.** Create a writer and shut it down. No file exists.
2. **Materialization order.** Append 3 items, `persist()`. The file has `session_meta` first, then
   3 lines with ordinals 0..3 in order.
3. **Barrier semantics.** `append` 1000 items, then `flush()`. After it resolves, the file has
   exactly 1000 more lines (no race).
4. **Retry.** Inject an `OSError` on the first write. `flush()` still succeeds, with no duplicates
   and no gaps.
5. **Policy.** Appending an `agent_message_delta` event writes nothing. Appending `turn_complete`
   writes one line.
6. **Tolerant load.** A file with a truncated last line loads all earlier lines and reports 1 parse
   error.
7. **Compaction-bounded replay.** For a log `[u1, a1, compacted{replacement=[ctx, u1, S]}, u2, a2]`,
   the reconstructed history is `[ctx, u1, S, u2, a2]`, and `u1`/`a1` are not replayed twice.
8. **Rollback.** For `[u1, a1, u2, a2, rolled_back{1}]` the history is `[u1, a1]`.
9. **Unfinished turn.** A trailing `turn_started` without `turn_complete` gives
   `unfinished_turn = True`, and a dangling `function_call` gets an `"aborted"` output after
   normalization (reuse doc 03).
10. **Resume equivalence.** Run a scripted 3-turn session live, then resume from disk. The model
    request built for turn 4 is byte-identical in both cases (this checks the baseline and diff
    logic).

---

## Interview questions

1. **Why does Codex persist sessions as an append-only JSONL log instead of a database row per
   conversation?** Appends are the cheapest durable operation and are naturally crash-tolerant. A
   torn final line costs one item, not the file. The log is inspectable with standard tools, and
   it fits the event-sourced architecture: resume, fork, rollback, analytics, and eval replays are
   all functions of the same stream. Query needs (listing, search, titles) are served by a SQLite
   index that can be rebuilt from the logs. The trade-off is that reads require replay, which is
   why compaction checkpoints store the full replacement history.

2. **How does Codex make sure a turn the UI shows as complete is actually on disk?** Events are
   persisted (enqueued) before they are delivered to the client. The task future calls
   `flush_rollout()`, an ordered barrier through the single writer task, *before* sending
   `TurnComplete`/`TurnAborted`, and flushes again afterwards so the terminal line itself is
   durable. Accepted user input triggers a `persist` checkpoint. Because the writer processes
   commands in order, a flush ack means every earlier append is written.

3. **Explain lazy materialization and why it matters.** A new thread's recorder starts deferred:
   appends only buffer in memory, and the file (with its `session_meta` header) is created on the
   first `persist`, normally when the first user turn is accepted. Shutting down a deferred
   recorder with nothing pending creates no file. This avoids cluttering the session list with
   empty threads and defines a thread as existing once the user commits input. The risk window,
   a crash before the first persist, contains no user-authored data.

4. **What is persisted and what is not, and why?** Model-visible items, lifecycle and user-visible
   events, per-turn settings, world-state baselines, token usage, and compaction checkpoints are
   persisted. Streaming deltas and request-only sentinels are not, because final items carry the
   complete content and deltas would bloat files without adding information. Tool outputs are
   stored in full even though live history truncates them, because the rollout is the audit
   record and the truncation limit is stored as metadata to reproduce the model's view.

5. **Walk through resume.** Load the JSONL tolerantly (skip bad lines, take the thread id from the
   first `session_meta`). Pick the newest compaction checkpoint that has a replacement history.
   Reverse-scan the suffix to find the latest turn context (settings and diff baseline), world
   state, rollbacks, and the last started turn. Install the replacement history and forward-replay
   the suffix's response items. Restore token usage so the UI shows context fullness right away,
   warn if the model changed, and persist the effective settings. The initial context is not
   re-injected when a baseline exists, so the next request continues the same cached prefix.

6. **Why does reconstruction scan backward first?** The state needed to continue is defined by the
   end of the log, and rollback is "drop the newest N user turns". Scanning backward lets the code
   skip rolled-back segments without applying and undoing them, and stop at the first relevant
   checkpoint. The transcript is then rebuilt forward, which is required for ordering. One forward
   pass would need speculative application and undo whenever a later rollback or compaction
   appears.

7. **How do forks avoid copying the parent's whole history?** In `Referenced` mode the child's
   rollout records a `history_base`, a reference to the parent thread and an ordinal range, plus
   only its own new items. Loading the child resolves the base from the parent's file. Ordinals,
   monotonically assigned to each written line, make this addressing stable. `Copied` mode still
   exists for cases that need an independent file.

8. **What happens to a turn that was running when the process crashed?** The log shows
   `TurnStarted` without `TurnComplete`/`TurnAborted`. Reconstruction exposes the last started
   turn and its attribution, and the host can call `recover_turn_if_idle` to continue the same
   turn id. Calls with no output are paired with `"aborted"` outputs when the prompt is projected,
   and the model continues from an honest transcript. A side-effecting tool that ran but whose
   output was not persisted could be re-run. True exactly-once execution would need tool-side
   idempotency keyed by `call_id`.

9. **(System design) Move Codex's persistence to a multi-tenant cloud service with 1M threads.**
   Keep the event-log model but store it in an append-optimized store (object storage segments
   plus a write-ahead log, or a log service), partitioned by thread id, with a single-writer lease
   per thread (the cloud version of the writer lock). Keep metadata (title, updated_at, owner, cwd)
   in a relational or KV index updated asynchronously from the log, so the index is rebuildable.
   Store compaction checkpoints as snapshot objects so cold resume reads only snapshot plus tail.
   Encrypt per tenant, apply retention policies at the segment level, and expose the same
   `ThreadStore` trait so core code does not change. The trait already allows background
   persistence with later fences.

10. **(System design) How would you guarantee resume equivalence, so a resumed thread sends exactly
    the same next request as if it had never stopped?** Persist everything the request builder
    depends on: items with their truncation metadata, per-turn settings, world-state baselines,
    window ids, and token usage. Make reconstruction deterministic and version the format. Add a
    golden test that runs a scripted session live, resumes it from disk, and diffs the next
    request body byte for byte. Codex's `compact_resume_fork` and `prompt_caching` suites do
    variants of this. Any field that affects the prompt but is not persisted shows up as a diff.

11. **Why keep both `EventMsg` and `ResponseItem` streams in the same file?** They answer different
    questions: what the user saw versus what the model saw. Compaction replaces the model's view
    while the user's transcript should keep showing the original turns, and injected context is
    model-only. Interleaving both in one ordered log keeps them consistent with each other (one
    ordering, one durability barrier) and lets a client rebuild its UI and the core rebuild the
    context from the same file.

12. **What would you change if writes had to be fsync-durable on every user message?** Make
    `persist` for `TurnStart`/`SteeredUserInput` perform `sync_data` (Codex already syncs file and
    directory entries for realtime seals), and batch fsyncs across concurrent threads (group
    commit) to amortize latency. Keep model-output appends asynchronous with a periodic or
    turn-end fsync, because they can be regenerated more easily than user input. Measure the p99
    latency impact on time-to-first-token, since persist happens before sampling.

---

## Exercises in this repo

1. **Inspect a real rollout.** Run Codex once (or use any file under `~/.codex/sessions/`), then:
   ```bash
   f=$(ls -t ~/.codex/sessions/*/*/*/rollout-*.jsonl | head -1)
   jq -c '{t: .type, p: (.payload.type // "")}' "$f" | sort | uniq -c | sort -rn
   ```
   Confirm that there are no `*_delta` events, find the `turn_context` and `world_state` lines,
   and identify the first and last lines of one turn (`task_started` to `task_complete`).

2. **Writer semantics.** Read `rollout/src/recorder_tests.rs` and run
   `cargo test -p codex-rollout recorder -- --nocapture`. Find a test that covers deferred
   creation or retry after an I/O error. Before running it, predict whether the file exists after
   `shutdown()` with no items.

3. **Reconstruction and rollback.** Read
   `core/src/session/rollout_reconstruction_tests.rs:621`
   (`reconstruct_history_rollback_keeps_history_and_metadata_in_sync_for_completed_turns`). Draw
   the rollout items on paper, simulate the reverse scan by hand (which segments are skipped?),
   then run
   `cargo test -p codex-core rollout_reconstruction_tests -- --nocapture`.

4. **Compaction plus resume plus fork end to end.** Run
   `cargo test -p codex-core --test all suite::compact_resume_fork -- --nocapture` and read
   `compact_resume_after_second_compaction_preserves_history` (`compact_resume_fork.rs:351`).
   Which `Compacted` item bounds the replay? Add a temporary `tracing::info!` in
   `select_input_compaction` (`rollout_reconstruction.rs:67`) printing the suffix length, run the
   test, and check your answer. Revert afterwards.

5. **Baseline restoration.** Read `record_initial_history_restores_world_state_baseline`
   (`rollout_reconstruction_tests.rs:499`). Explain what would happen to the *next* model request
   if `apply_rollout_reconstruction` dropped `world_state_baseline` (hint: doc 03, full
   re-injection, and prompt-cache impact). Verify by reading
   `suite::prompt_caching::send_user_turn_with_no_changes_does_not_send_environment_context`.

> **Skipped/abridged:** paginated thread-history internals (`thread_history_materialization*`),
> rollout compression and archive migration, the SQLite schema and backfill, realtime item sealing,
> the trace bundle format in `rollout-trace` (debug-oriented inference and tool traces, written
> separately from the rollout), and thread revert (which creates a new immutable rollout file with
> a `_<rollout_id>` suffix).
