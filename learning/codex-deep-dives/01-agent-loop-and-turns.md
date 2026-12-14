# 01: The Agent Loop: Sessions, Threads, Turns, and Steering

> Source snapshot: branch `learning-path`, commit `35f04c93ba`. Paths are relative to
> `codex-rs/`. Line numbers were checked against this snapshot. Later commits will shift them,
> so search for the quoted symbol if a number has drifted.
>
> Scope: how a user prompt becomes a turn, how the turn loops through model calls and tool
> calls, how a turn ends, and how interrupts and mid-turn input ("steering") work. Tool
> execution internals (sandboxing, approvals, `apply_patch`) are covered elsewhere. This
> document stops at the point where a tool call is handed off.

---

## TL;DR

- **The core is an actor that uses two channels.** Clients send `Submission { id, op }` into a
  bounded `async_channel` (capacity 512). One `submission_loop` task owns the `Session` and
  sends `Event { id, msg }` out on an unbounded channel. Every client (TUI, `codex exec`,
  app-server, sub-agents) uses this same pair of queues.
- **Thread is the conversation, turn is one unit of agent work, step is one model request.**
  A turn is a spawned `SessionTask` (`RegularTask`, `CompactTask`, `ReviewTask`) that owns a
  `CancellationToken`. Inside a regular turn, `run_turn` loops over *sampling steps* until the
  model stops asking for tools and no user input is queued.
- **The loop condition is "did the model emit a tool call?", not `finish_reason`.**
  `needs_follow_up` is set when a streamed `OutputItemDone` parses as a tool call, when the
  server reports `end_turn == Some(false)`, or when steer input is waiting. Tool futures start
  **while the stream is still arriving** (`FuturesOrdered`). They are drained and their outputs
  are recorded only after `response.completed`.
- **Steering and interrupting are different paths.** New user input during a turn is
  appended to `TurnState.pending_input` and read at the top of the next sampling step, so the
  turn is not restarted. `Op::Interrupt` cancels the task's token, waits up to 100 ms for a
  graceful exit, then aborts the task. It records a `<turn_aborted>` marker in history so the
  *next* request tells the model what happened.
- **Ending a turn is a race against late steers, and the code closes it under a lock.**
  `on_task_finished` checks for pending input while holding the `active_turn` lock. If a steer
  arrived after the last sampling step, the same task re-enters `run_turns` and does not emit
  `TurnComplete`.

---

## Mental model

### Vocabulary

| Term | Rust type | Lifetime | Analogy |
|---|---|---|---|
| **Thread** | `CodexThread` (`core/src/codex_thread.rs:264`) | Whole conversation, survives restarts through rollout | A chat |
| **Session** | `Session` (`core/src/session/session.rs:79`) | In-memory runtime for one loaded thread | A process serving that chat |
| **Submission / Op** | `Submission`, `Op` (`protocol/src/protocol.rs:701`) | One client request | An RPC call |
| **Event** | `Event { id, msg: EventMsg }` (`protocol/src/protocol.rs:1525`) | One notification | A server-push message |
| **Turn** | `TurnContext` + `RunningTask` in `ActiveTurn` | One user prompt until `TurnComplete`/`TurnAborted` | One "assistant reply", which can include many tool calls |
| **Step** | `StepContext` (`core/src/session/step_context.rs:41`) | One model request inside a turn | One API call |
| **Task** | `trait SessionTask` (`core/src/tasks/mod.rs:210`) | Implements the turn's behavior | Strategy object |

### End-to-end sequence for one prompt

```mermaid
sequenceDiagram
    autonumber
    participant UI as Client (TUI / exec / app-server)
    participant IO as SessionIo (tx_sub / rx_event)
    participant SL as submission_loop (actor)
    participant TI as turn_input::admit
    participant TK as Task (tokio::spawn)
    participant RT as run_turn loop
    participant MC as ModelClientSession
    participant TR as ToolCallRuntime

    UI->>IO: submit_turn_input(UserInput, StartOrSteer)
    IO->>SL: Submission{id, SubmissionOp::TurnInput}
    SL->>TI: admit()
    alt a regular turn is active
        TI->>TK: enqueue into TurnState.pending_input (steer)
        TI-->>UI: TurnInputSubmission::Steered
    else idle
        TI->>TK: spawn_task(TurnContext, input, RegularTask)
        TI-->>UI: TurnInputSubmission::Started{turn_id}
    end
    TK->>UI: EventMsg::TurnStarted
    TK->>RT: run_turn()
    RT->>RT: maybe pre-turn compaction; record context diff + user message
    loop until !needs_follow_up
        RT->>RT: drain pending_input (steers) into history
        RT->>MC: open_model_response(Prompt{history, tools, instructions})
        MC-->>RT: ResponseEvent stream (deltas, OutputItemDone, Completed)
        RT->>UI: AgentMessageDelta / ItemStarted / ItemCompleted
        RT->>TR: tool call -> in_flight.push_back(handle_tool_call)
        RT->>RT: after Completed, drain in_flight and record outputs
        RT->>RT: needs_follow_up = tool_called or end_turn==false or pending input
        RT->>RT: maybe mid-turn compaction if token limit reached
    end
    RT->>TK: Ok(last_agent_message)
    TK->>TK: on_task_finished (re-check for late steer under lock)
    TK->>UI: EventMsg::TurnComplete{last_agent_message}
```

### The three nested loops

```mermaid
flowchart TD
    A[submission_loop: one per session<br/>handlers.rs:701] -->|TurnInput / Op| B{active turn?}
    B -- no --> C[spawn_task -> tokio::spawn task_future<br/>tasks/mod.rs:302]
    B -- yes, regular --> S[steer_input: enqueue pending_input<br/>turn_input.rs:1098]
    C --> D[RegularTask::run_turns loop<br/>regular.rs:154]
    D --> E[run_turn: sampling-step loop<br/>turn.rs:576]
    E --> F[run_sampling_request: retry loop<br/>turn.rs:2302]
    F --> G[try_run_sampling_request: stream loop<br/>turn.rs:3560 select!]
    G -->|tool call| H[in_flight FuturesOrdered]
    H -->|drain after Completed| E
    E -->|no follow-up| D
    D -->|pending input left?| E
    D -->|done| I[on_task_finished -> TurnComplete<br/>tasks/mod.rs:861]
    I -->|late steer won race| D
```

---

## Code walkthrough

### 1. The protocol: `Op` in, `Event` out

`protocol/src/protocol.rs:701` defines the submission vocabulary. Abridged:

```rust
// protocol/src/protocol.rs:701
#[non_exhaustive]
pub enum Op {
    /// Abort current task without terminating background terminal processes.
    /// This server sends [`EventMsg::TurnAborted`] in response.
    Interrupt,
    InterruptAgent,
    InterruptIfNoPendingInput { turn_id: String, reply: oneshot::Sender<bool> },
    RecoverTurn { thread_settings, start_options, reply },
    ThreadSettings { thread_settings, reply },           // change settings without a turn
    ExecApproval { id, turn_id, decision },              // answer to an approval request event
    PatchApproval { id, decision },
    Compact,                                             // manual /compact
    Review { review_request },
    Shutdown,
    RunUserShellCommand { command, timeout_ms },         // "!cmd" in the TUI
    // ... realtime, MCP elicitation, dynamic tools ...
}
```

Note what is **missing**: there is no `Op::UserTurn` in this snapshot. User input travels as a
core-private `SubmissionOp::TurnInput` with a `oneshot` reply channel
(`core/src/session/submission.rs:15`):

```rust
// core/src/session/submission.rs:15
pub(crate) enum SubmissionOp {
    AttachEnvironment(Box<super::environment_attach::EnvironmentAttach>),
    Protocol(Box<Op>),
    Answer(Box<super::prompts::QueuedAnswer>),
    StopWorker(oneshot::Sender<std::sync::Arc<super::worker_stop::WorkerSlots>>),
    TurnInput {
        request: Box<TurnInputRequest<ResolvedUserInput>>,
        mode: TurnInputMode,
        reply: oneshot::Sender<CodexResult<TurnInputSubmission>>,
    },
}
```

**Why a reply channel?** The submitter needs a *synchronous routing decision*: did this start a
new turn (and which `turn_id`), was it steered into the running turn, or was it rejected
(`NotSubmittedReason::ActiveTurnNotSteerable`, `ServerDraining`, ...)? Fire-and-forget would
force the client to correlate this from the event stream. Everything after routing, such as
hooks, recording, and sampling, still reports through events. `TurnInputMode`
(`protocol/src/turn_input.rs:258`) encodes the caller's intent:

```rust
pub enum TurnInputMode {
    StartOrSteer,                                   // normal user typing
    StartIfIdle,                                    // automatic work; never interrupts
    ContinueIfIdle { expected_previous_turn_id: String },
    Steer { expected_turn_id: String },             // optimistic concurrency on turn id
}
```

`Event` (`protocol.rs:1525`) is `{ id: String, msg: EventMsg }`, where `id` correlates the event
with the submission. `EventMsg` (`protocol.rs:1543`) is a large tagged enum. The lifecycle
variants are `TurnStarted` (`:1594`, serialized as `task_started` for v1 compatibility),
`TurnComplete` (`:1603`), and `TurnAborted` (`:1732`). Streaming variants include
`AgentMessageDelta`, `AgentReasoning*`, `ItemStarted`/`ItemCompleted`, `TokenCount`, and
`StreamError`.

### 2. The queue pair: `SessionIo`

```rust
// core/src/session/mod.rs:497
pub(crate) struct SessionIo {
    // The bounded channel reserves all its slots at session startup.
    // Boxing reserves only a pointer for the payload in each slot ...
    pub(crate) tx_sub: Sender<Box<Submission>>,
    pub(crate) rx_event: Receiver<Event>,
    pub(crate) agent_status: watch::Receiver<AgentStatus>,
    pub(crate) session_loop_termination: SessionLoopTermination,
}
```

The channels are created at `core/src/session/mod.rs:880-881`:

```rust
let (tx_sub, rx_sub) = async_channel::bounded(SUBMISSION_CHANNEL_CAPACITY); // 512
let (tx_event, rx_event) = async_channel::unbounded();
```

and the actor is spawned at `mod.rs:1305-1311`:

```rust
let session_loop_handle = tokio::spawn(Box::pin(storage_originator.scope(async move {
    submission_loop(session_for_loop, configured_config, rx_sub)
        .instrument(info_span!("session_loop", thread_id = %thread_id))
        .await;
    ...
})));
```

The design is asymmetric:

- **Submissions are bounded.** Backpressure on a misbehaving client is acceptable. `submit`
  awaits a slot, and the error maps to `CodexErr::InternalAgentDied` when the loop is gone
  (`mod.rs:~1376`).
- **Events are unbounded.** The agent must never block on a slow UI. If `send_event` could
  block, a stalled TUI would stall the model stream, and the provider might hit its idle timeout.
- **`agent_status` is a `watch` channel.** Readers only need the latest status, not the
  history of changes.
- **Submission IDs are UUIDv7** (`new_submission_id`, `mod.rs:1479`). Their timestamp ordering
  is relied on: *"Some use cases take advantage of the fact that these are UUID7 which encodes a
  timestamp."* The ID of a submission that starts a turn **becomes the turn ID** (`sub_id`).

`submit_turn_input` (`mod.rs:1391`) shows the RPC-over-channel pattern:

```rust
let (reply_tx, reply_rx) = oneshot::channel();
self.submit_with_id(Box::new(Submission { id, op: SubmissionOp::TurnInput { request, mode, reply: reply_tx }, .. })).await?;
reply_rx.await.unwrap_or(Err(CodexErr::InternalAgentDied))
```

### 3. The actor: `submission_loop`

`core/src/session/handlers.rs:701`. One task per session. It is the only code that pulls from
`rx_sub`, and it multiplexes several wake sources with a **biased** `select!`:

```rust
// core/src/session/handlers.rs:721 (abridged)
loop {
    let sub = tokio::select! {
        biased;
        _ = sess.services.local_agent_runtime.shutdown.cancelled() => { /* drain children, break */ }
        update = catalog_updates.changed() => { model_catalog_settings::apply(&sess).await; continue; }
        sub = submissions.next() => match sub { Some(sub) => *sub, None => break },
        _ = sess.input_queue.pending_work_wake.notified() => {
            sess.maybe_start_turn_for_pending_work().await;   // e.g. sub-agent mail arrived
            continue;
        }
        update = admission_updates.changed() => { ... }
        update = mailbox.changed() => { ... }
    };
    // dispatch: SubmissionOp::TurnInput -> turn_input::admit(...)
    //           Op::Interrupt -> interrupt(&sess)
    //           Op::Compact   -> compact(&sess, sub.id)
    //           Op::Shutdown  -> shutdown(&sess, sub.id) -> exit
}
```

Why `biased`? Shutdown must beat new work. Without `biased`, tokio picks ready branches at
random, so a burst of submissions could delay a shutdown. Placing `submissions.next()` ahead of
the internal wake sources means explicit client requests win over automatic work.

**Handlers are short.** A handler decides, mutates state under a lock, and returns. Long work
(the turn) is moved into its own `tokio::spawn`. If the actor awaited a turn inline, it could not
process `Op::Interrupt` or `ExecApproval` for that turn, and the turn would deadlock waiting for
its own approval.

### 4. Admission: start a turn, or steer the running one?

`turn_input::admit` (`core/src/session/turn_input.rs:304`) dispatches on mode. The main path is
`start_or_steer` (`turn_input.rs:505`):

```rust
// core/src/session/turn_input.rs:556 (abridged)
match session.steer_input(dispatch_span, &mut input, ..., /*expected_turn_id*/ None, ...).await {
    Ok((turn_id, root_turn_id)) => {
        settings.apply_steered(session, submission_id).await?;
        Ok(TurnInputSubmission::Steered { turn_id, root_turn_id })
    }
    Err(NotSubmittedReason::NoActiveTurn) => {
        let Some(admission) = session.services.extensions.admit_turn_start() else {
            return Ok(TurnInputSubmission::NotSubmitted { reason: NotSubmittedReason::ServerDraining });
        };
        let turn_context = settings.apply_started(session, submission_id.clone(), TurnStartKind::User).await?;
        ...
        Ok(session.spawn_task(turn_context, task_input, RegularTask::new()).await)
    }
    Err(reason) => Ok(TurnInputSubmission::NotSubmitted { reason }),
}
```

The code tries **steer first, then start**. `steer_input` (`turn_input.rs:1098`) holds the
`active_turn` mutex, checks that the task kind is steerable, and appends:

```rust
// core/src/session/turn_input.rs:1145
match active_task.kind {
    crate::state::TaskKind::Regular => {}
    crate::state::TaskKind::Review  => return Err(ActiveTurnNotSteerable { turn_kind: Review }),
    crate::state::TaskKind::Compact => return Err(ActiveTurnNotSteerable { turn_kind: Compact }),
}
...
let mut state = active_turn.turn_state.lock().await;
self.input_queue.enqueue_and_notify(&mut state, vec![InputQueueEntry { input, additional_context }]);
```

Reviews and compactions cannot be steered. A review has a fixed rubric, and a compaction is
rewriting history at that moment.

There is a subtle step before enqueueing. If a *sampling interrupt* was requested but its turn has
not yet published its terminal event, `steer_input` waits on `interrupt.finished` and retries.
Without that wait, the steer would land in a turn that is about to die and the input would be
lost (`turn_input.rs:1110-1128`).

### 5. Spawning the turn: `spawn_task` / `register_task`

`core/src/tasks/mod.rs:302`:

```rust
pub async fn spawn_task<T: SessionTask>(self: &Arc<Self>, turn_context: Arc<TurnContext>,
                                        input: Vec<TurnInput>, task: T) -> TurnInputSubmission {
    self.abort_all_tasks(TurnAbortReason::Replaced).await;   // one active turn per session
    self.clear_connector_selection().await;
    self.start_task(turn_context, input, task).await
}
```

**Invariant: at most one active turn per session.** Starting a turn replaces any old one, and the
old turn gets `TurnAborted { reason: Replaced }`. Parallelism comes from **multiple threads**
(sub-agents are separate `CodexThread`s), not from concurrent turns in one thread. This keeps
the history append-only and single-writer.

`register_task` (`tasks/mod.rs:327`) has three phases:

1. **Reserve the slot** under `active_turn.lock()`. Setting `turn.turn_id` before the task exists
   means a concurrent registration sees `Superseded`.
2. **Run turn-start lifecycle hooks** without the lock, so extensions can do I/O.
3. **Re-take the lock, check that the reservation was not superseded**, move mailbox items into
   the turn's pending input, build the `task_future`, and `tokio::spawn` it (`tasks/mod.rs:580`).

The spawned future owns finalization (`tasks/mod.rs:~533-571`):

```rust
loop {
    if let Err(err) = session.flush_rollout().await { /* warn but continue */ }
    if task_cancellation_token.is_cancelled() { break; }
    let Some(requirements) = session.on_task_finished(Arc::clone(&ctx_for_finish), task_result).await
    else { break; };
    // A steer won the race against completion: keep sampling in the same turn.
    task_result = RegularTask::run_turns(Arc::clone(&session), Arc::clone(&ctx_for_finish),
                                         Vec::new(), requirements, None,
                                         task_cancellation_token.child_token()).await;
}
done_clone.notify_waiters();
```

The rollout is flushed **before** the terminal event. A client that sees `TurnComplete` and
immediately resumes the thread from disk must find every item of that turn on disk.

The `RunningTask` stored in `ActiveTurn` holds an `AbortOnDropHandle`, the `CancellationToken`,
and a `Notify`. Dropping the `RunningTask` aborts the tokio task, so it is hard to leak an
orphaned turn.

### 6. `RegularTask` and the outer "turns" loop

`core/src/tasks/regular.rs`. `run` emits `TurnStarted`, consumes a prewarmed websocket session
when one exists (see doc 02), then calls `run_turns`:

```rust
// core/src/tasks/regular.rs:154
loop {
    let last_agent_message = Box::pin(run_turn(Arc::clone(&sess), Arc::clone(&ctx), next_input,
        &mut mcp_startup_requirements, prewarmed_client_session.take(),
        cancellation_token.child_token())).await?;
    // Preserve pending input for the next turn after an error, exhausted budget,
    // or interrupt instead of reopening this turn.
    if ctx.terminal_error.lock().await.is_some()
        || sess.work_budget().is_exhausted()
        || SamplingInterrupt::is_requested_for(&sess, &ctx).await
        || !sess.input_queue.has_pending_input(&sess.active_turn).await
    {
        return Ok(Some(RegularTaskOutput { last_agent_message, mcp_startup_requirements }));
    }
    next_input = Vec::new();
}
```

`run_turn` can return while input is still queued, for example when a stop hook decided the turn
was over. In that case the same turn re-enters `run_turn` so the queued steer is answered in the
turn that accepted it.

### 7. `run_turn`: the sampling-step loop

`core/src/session/turn.rs:234`, about 900 lines. The structure:

**Preamble (before the loop):**

1. `run_pre_sampling_compact` (`turn.rs:1892`). If history is already over the auto-compact
   limit, or the model changed to one with a smaller window or an incompatible compaction hash,
   compaction runs *before* the new input is recorded. `preserve_initial_input_during` makes sure
   the user's prompt is still recorded if compaction fails.
2. `capture_step_context_with_required_mcp_servers` freezes per-step settings: model, tools,
   permissions, environments.
3. `record_step_context` publishes the **context diff**. On the first turn of a window this is
   the full initial context. Later turns get only changed sections (doc 03).
4. `run_hooks_and_record_input_entries(... PersistContext::TurnStart)` runs `UserPromptSubmit`
   hooks and appends the user message to history and to the rollout. A hook can block the
   prompt, in which case the function returns `Ok(None)`.
5. Skill and plugin injection items are recorded.

**The loop (`turn.rs:576`):**

```rust
loop {
    // 1) Steered input from the UI goes into history before the next request.
    let pending_input = if can_drain_pending_input && sess.work_budget().can_receive_turn_input(..) {
        sess.input_queue.get_pending_input(&sess.active_turn).await.0
    } else { Vec::new() };
    if run_hooks_and_record_input_entries(.., &pending_input, PersistContext::SteeredUserInput).await? {
        break;
    }
    // 2) Re-capture the step context if new input arrived (it may mention new MCP servers).
    let step_context = match next_step_context.take() { ... };            // turn.rs:628
    // 3) Snapshot history and sample.
    let sampling_request_input = SamplingInput::capture(&sess, &turn_context).await; // turn.rs:698
    let Some((output, notifications)) = run_sampling_request(...).await? else { return Ok(None) };
    // 4) Decide whether to loop.
    let needs_follow_up = model_needs_follow_up || has_pending_input || resume_prompt; // turn.rs:791
    // 5) Compact mid-turn if needed, then continue.
    let should_roll_over = reset_requested
        || (auto_compaction_enabled && needs_follow_up && (token_limit_reached || candidate.is_some())); // turn.rs:850
    if should_roll_over { run_auto_compact(.., CompactionPhase::MidTurn, ..).await; continue; }
    // 6) No follow-up: Stop hooks may force another iteration; else optional post-turn compaction; break.
    if !needs_follow_up { /* turn.rs:924 */ ... break; }
}
```

Several details here are worth calling out in an interview.

- **Initial input is not "pending input".** On the first iteration `can_drain_pending_input` is
  false when there was explicit input, so the user's prompt is sampled before any steer that
  arrived in the meantime. A steer that arrived during turn setup is folded in on step 2.
- **Mid-turn compaction only happens when the loop continues anyway.** If the model is finished,
  compacting would waste a call. `turn_end_compaction_threshold_reached` handles the post-turn
  case separately, and only when `model_post_turn_compact_threshold_percent > 0`.
- **Stop hooks can reopen the loop.** When `stop_outcome.should_block` is true, the hook's
  continuation prompt is recorded as a new message and the loop continues with
  `stop_hook_active = true`. This is how "keep going until tests pass" automations work.
- **Errors end the turn but not the session.** The final `Err(e)` arm emits `EventMsg::Error` and
  `break`s with the comment `// let the user continue the conversation`. Only
  `ends_turn_as_interrupted` errors propagate as `Err`, and those become `TurnAborted`.

### 8. One sampling step: streaming and tool handoff

`run_sampling_request` (`turn.rs:2257`) wraps a **retry loop** (`turn.rs:2302`) around
`try_run_sampling_request`. Each attempt re-projects history (`for_prompt_annotated`, which
normalizes call/output pairs), builds a `Prompt` with `build_prompt` (`turn.rs:2192`), and on a
retryable error calls `handle_response_stream_error` (`turn.rs:2506`, detailed in doc 02).

`try_run_sampling_request` (`turn.rs:3352`) is the streaming state machine. Its core is the
`select!` at `turn.rs:3560`:

```rust
let event = tokio::select! {
    biased;
    () = tool_cancellation.cancelled(), if interrupt_at_boundary && between_items => break Err(CodexErr::TurnAborted),
    () = tool_cancellation.cancelled(), if interrupt_at_boundary && !stopping_tools => { stopping_tools = true; continue; }
    Some(output) = in_flight.next(), if stopping_tools && !in_flight.is_empty() => { completed_tools.push(output); continue; }
    event = receive => event,   // next ResponseEvent, or'd with preempt + cancellation tokens
};
```

`receive` is `resampling.next(&mut stream).or_cancel(&preempt).or_cancel(&cancellation_token)`,
so a user interrupt *or* a steer preemption breaks a wait on a stalled stream right away.

The event handling (`turn.rs:3667-4270`):

| `ResponseEvent` | Action |
|---|---|
| `Created { response_id }` | Stash the id (used for Guardian review and websocket continuation) |
| `OutputItemAdded(item)` | Emit `ItemStarted`, begin streaming parsers |
| `OutputTextDelta` / `Reasoning*Delta` | Forward as `AgentMessageContentDelta` / reasoning events. **Not persisted** |
| `OutputItemDone(item)` | `handle_output_item_done`: either a tool call goes to `in_flight`, or a message/reasoning item is recorded |
| `Completed { token_usage, end_turn, .. }` | Record usage (`TokenCount`), set `response_completed`, `if let Some(false) = end_turn { needs_follow_up = true }` (`turn.rs:4111`) |
| `RateLimits`, `ServerModel`, `ModelsEtag` | Side-channel metadata from headers |

The **handoff to tools** is in `core/src/stream_events_utils.rs:356`:

```rust
match ctx.step_context.tool_router.build_tool_call(item.clone()) {
    // The model emitted a tool call; log it, persist the item immediately, and queue the tool execution.
    Ok(Some(call)) => {
        record_completed_response_item(ctx.sess.as_ref(), ctx.step_context.as_ref(), &item).await;
        let cancellation_token = ctx.cancellation_token.child_token();
        let runtime = ctx.tool_runtime.clone();
        let dispatch = |allowed: bool| -> InFlightFuture<'static> {
            if allowed && !cancellation_token.is_cancelled() {
                Box::pin(runtime.handle_tool_call(call, cancellation_token))
            } else {
                Box::pin(std::future::ready(Ok(ToolCallRuntime::aborted_before_dispatch(&call).into_response(false))))
            }
        };
        output.tool_future = Some(/* dispatch(...) */);
        output.needs_follow_up = true;               // <- the loop condition
    }
    Ok(None) => { /* message / reasoning: emit ItemCompleted, record into history */ }
    Err(FunctionCallError::RespondToModel(message)) => { /* unknown tool etc.: synthesize an error output */ }
    ...
}
```

Back in `try_run_sampling_request`, `in_flight.push_back(tool)` (`turn.rs:3810`). The
`FuturesOrdered` is not polled by the main `select!` (except while stopping). The tool futures are
lazily driven when they are drained after the stream ends (`turn.rs:4275`):

```rust
if !in_flight.is_empty() || !completed_tools.is_empty() {
    let mut outputs = futures::stream::iter(completed_tools).chain(in_flight);
    drain_in_flight(&mut outputs, Arc::clone(&sess), &step_context, tool_cancellation).await;
}
```

`drain_in_flight` (`turn.rs:3318`) records each `FunctionCallOutput` into history **in model
order**. `FuturesOrdered` yields results in push order even when they finish out of order.
Within `ToolCallRuntime` (`core/src/tools/parallel.rs:54`), an `RwLock` (`parallel_execution`)
lets tools marked parallel-safe run concurrently, while others take the write lock and run
alone. This is the boundary where the tools document takes over.

A note on "concurrent" here. The futures are created during streaming, but their first `poll`
generally happens in the drain. The actual dispatch work (approval, exec) runs inside
`handle_tool_call` when it is polled. What streaming buys is that call items are **recorded into
history and rollout immediately** at `OutputItemDone`, so a crash mid-stream still leaves the call
on disk. On the next resume, `normalize` pairs it with a synthetic `"aborted"` output (doc 03).

### 9. Ending the turn: `on_task_finished`

`core/src/tasks/mod.rs:861`. This is the most race-sensitive code in the loop:

```rust
// A late steer cannot reopen the stopped rollout after the turn loop has finished.
let can_continue = regular_output.is_some()
    && turn_context.terminal_error.lock().await.is_none()
    && !self.work_budget().is_exhausted();
...
{
    let mut active = self.active_turn.lock().await;          // same lock steer_input takes
    let active_turn = active.as_mut()?;
    if !Arc::ptr_eq(&active_turn.task.as_ref()?.turn_context, &turn_context) { return None; }
    if can_continue && !sampling_interrupted {
        let state = active_turn.turn_state.lock().await;
        if state.accepts_mailbox_delivery_for_current_turn() && !state.pending_input.is_empty() {
            return regular_output.map(|output| output.mcp_startup_requirements); // keep going!
        }
    }
    let task = active_turn.task.take()?;   // from here on, steer_input sees NoActiveTurn
    active_turn.finishing = Some(finishing);
    ...
}
```

Pending input is checked and the task is taken in one critical section, under the same mutex
`steer_input` uses. So exactly one of these happens:

- the steer lands before the check, and the turn continues with it, or
- the steer arrives after `task.take()`, sees `NoActiveTurn`, and **starts a new turn**.

Without the lock, a steer could be enqueued into a turn whose loop has already exited, and the
input would be silently dropped. After this point the function records leftover input, emits
error events, computes per-turn token deltas, and emits `TurnComplete` (`tasks/mod.rs:1157`):

```rust
EventMsg::TurnComplete(TurnCompleteEvent {
    root_turn_id: Some(turn_context.root_turn_id()),
    turn_id: turn_context.sub_id.clone(),
    last_agent_message, error, started_at, completed_at, duration_ms, time_to_first_token_ms,
})
```

followed by another `flush_rollout()`.

### 10. Interrupts

`Op::Interrupt` leads to `handlers::interrupt` (`handlers.rs:163`), then
`Session::interrupt_task` (`tasks/mod.rs:707`), then `abort_taken_tasks`, then
`handle_task_abort` (`tasks/mod.rs:1321`):

```rust
task.cancellation_token.cancel();                       // cooperative signal
// ... interrupt code-mode cells, cancel git enrichment ...
let grace = Duration::from_millis(GRACEFULL_INTERRUPTION_TIMEOUT_MS);   // 100 ms (tasks/mod.rs:88)
let joined = match tokio::time::timeout(grace, &mut handle).await {
    Ok(joined) => joined,
    Err(_) => { handle.abort(); handle.await }          // hard abort
};
...
if reason == TurnAbortReason::Interrupted {
    self.record_pending_agent_mail(&task.turn_context, active_turn).await;
    if record_interrupted_turn_marker {
        self.record_interrupted_turn_history(&task.turn_context, ...).await; // <turn_aborted> marker
    }
    self.flush_rollout_before_terminal_event().await;
    run_turn_interrupt_hooks(self, &task.turn_context, turn_state).await;
}
self.send_event(task.turn_context.as_ref(), EventMsg::TurnAborted(TurnAbortedEvent { reason, .. })).await;
```

The marker is defined in `core/src/context/turn_aborted.rs:12`:

> "The user interrupted the previous turn on purpose. Any running unified exec processes may
> still be running in the background. If any tools/commands were aborted, they may have
> partially executed."

It is wrapped in `<turn_aborted>...</turn_aborted>` and recorded as a contextual user message.
Two reasons it exists:

1. **Model honesty.** Without it, the next request shows a dangling tool call with an `"aborted"`
   synthetic output, and the model may assume the command ran to completion.
2. **Background processes outlive the turn.** `Op::Interrupt` deliberately does *not* kill
   unified-exec background terminals. There is a separate `Op::CleanBackgroundTerminals` for that.

Cancellation tokens form a tree. The `RunningTask` owns the root. The task future gets a
`child_token()`, each `run_turn` gets another child, each sampling request another, and each tool
call yet another. A cancel at the root propagates down. A child can be cancelled alone, for
example `tool_cancellation` for sampling interrupts in multi-agent v3, without killing the turn.

### 11. Steering, from both sides

| Step | Where | What happens |
|---|---|---|
| Client sends input while busy | `start_or_steer` leads to `steer_input` (`turn_input.rs:1098`) | Under `active_turn` lock: enqueue into `TurnState.pending_input`, reply `Steered` |
| Turn is waiting on the model stream | `try_run_sampling_request` | If `step_context.preempt` is set (feature-dependent), `input_queue.watch_user_input` cancels `preempt`, the `receive` future resolves `Ok(Err(_))`, and the stream is drained for billing, then `needs_follow_up = true` |
| Next loop iteration | `run_turn` (`turn.rs:579`) | `get_pending_input` drains the queue, records it as `PersistContext::SteeredUserInput`, and builds a new request with the steer appended after the tool outputs |
| Turn already finished sampling | `on_task_finished` | Sees pending input under lock and calls `run_turns` again in the same turn |
| Tool call was buffered (`AfterCompleteResponse` mode) | `stream_events_utils.rs:405-424` | If the user steered while the response settled, the tool is **not dispatched** (`aborted_before_dispatch`). The user's newer intent wins |

By default a steer does not cancel the in-flight request. The model finishes its current
response, tools run, and the steer appears in the *next* request. This avoids paying for half a
response twice, and it keeps tool call/output pairs consistent.

### 12. The thin facades: `CodexThread` and `ThreadManager`

`CodexThread` (`core/src/codex_thread.rs:264`) wraps `Arc<Session>` and `SessionIo`. Its public
API (`submit`, `start_or_steer_turn` at `:706`, `steer_turn` at `:905`, `next_event`,
`shutdown_and_wait`) is what `exec`, `tui`, and `app-server` call. `ThreadManager`
(`core/src/thread_manager.rs:392`) is the registry: `start_thread` (`:1592`),
`resume_thread_with_history` (`:1806`), `fork_thread_from_history` (`:2043`), and
`remove_thread`. It owns shared services such as the auth manager, models manager, MCP manager,
and thread store, which are reused across threads.

---

## Design decisions & trade-offs

### Why an SQ/EQ actor instead of method calls?

- **Transport independence.** The TUI calls in-process, `codex exec` runs headless, and the
  app-server exposes JSON-RPC over stdio or websocket. All of them speak `Op`/`Event`. The
  app-server maps JSON-RPC requests to submissions and forwards events as notifications, so no
  second API surface is needed.
- **Single-writer history.** Only the actor and the one task it spawned mutate `SessionState`.
  Locks still exist (`state: Mutex<SessionState>`, `active_turn: Mutex<Option<ActiveTurn>>`)
  because the actor and the task run concurrently. The *ordering* of user-visible mutations comes
  from the queue.
- **Replayability.** Events are serializable values. The rollout file (doc 04) is largely the
  event stream plus response items. A UI can rebuild itself from the same data it saw live.
- **Cost.** Turn-scoped questions such as "is the turn still active?" need care. Both
  `steer_input` and `on_task_finished` hold `active_turn` to make check-then-act atomic. An RPC
  design would have the same races, but the queue makes them explicit.

### Why is the loop condition "tool call emitted" and not `finish_reason == "tool_calls"`?

Responses API items are self-describing. A `function_call` item *is* the request for a follow-up,
and its `call_id` must be answered by a `function_call_output` in the next request.
`end_turn: Option<bool>` from the server is used **only to force** a follow-up
(`Some(false)`), never to suppress one, because some providers do not set it. Relying only on
the presence of tool calls is robust across providers.

### Why start tool futures during streaming but drain after `Completed`?

- Recording the call item immediately makes crashes recoverable: it is on disk with its
  `call_id`.
- Draining after `Completed` keeps request *n+1* well-formed. All outputs exist, in the same order
  as the calls, before the next prompt is built.
- What is given up: a long-running tool cannot start before the model finishes its response.
  Claude Code and opencode usually execute tools after the assistant message completes too,
  because the Anthropic and AI SDK streams deliver tool-use blocks whole at block end.

### Why one active turn per session?

Concurrent turns would interleave writes into one append-only history, and the API requires a
strict call/output pairing. Codex scales by **threads** instead: sub-agents and Guardian
reviewers are separate sessions with their own queues, linked by `parent_thread_id`.
OpenHands takes a similar approach (one controller per agent and delegate agents). Claude Code's
sub-agents ("Task" tool) are also separate conversations.

### Steer vs. interrupt vs. replace

- *Steer* (default for typing while busy) preserves work and pairing.
- *Interrupt* (Esc / Ctrl-C) is lossy but immediate. It records a `<turn_aborted>` marker.
- *Replace* (`spawn_task` calls `abort_all_tasks(Replaced)`) is used by `/compact` and
  `/review`, which need a clean slate.

Aider has no mid-turn steering: you wait or Ctrl-C. Claude Code queues messages typed during a
turn and injects them at the next tool boundary, which is close to Codex's steer.

### What breaks if you change...

| Change | Consequence |
|---|---|
| Make the event channel bounded | A stuck UI backs up into `send_event` and stalls the model stream. The provider idle timeout (300 s default) fires, and the turn retries or errors |
| Remove the `active_turn` lock around the pending-input check in `on_task_finished` | Late steers get lost: input enqueued into a turn whose loop has exited |
| Await turns inline in `submission_loop` | `ExecApproval` for the running turn can never be processed, causing deadlock |
| Drop the 100 ms grace period | Tools never get to record partial output or tear down cleanly, leaving more dangling calls in history |
| Skip `flush_rollout` before `TurnComplete` | A client that immediately resumes from disk sees a truncated turn |

---

## Failure modes & edge cases the code handles

1. **The interrupt arrives while the stream is stalled.** `receive` is wrapped with
   `.or_cancel(&cancellation_token)`, so it does not need the next SSE chunk to notice.
2. **The interrupt arrives during tool execution.** The tool's child token is cancelled. After
   100 ms the task is hard-aborted. `normalize::ensure_call_outputs_present` later synthesizes an
   `"aborted"` output for any call without one (doc 03).
3. **A steer arrives as the turn ends.** This is resolved atomically in `on_task_finished`.
4. **A steer arrives as an interrupt is processed.** `steer_input` waits on
   `interrupt.finished`, then opens a new turn instead of joining the dying one.
5. **A steer targets a review or compact turn.** The client gets `ActiveTurnNotSteerable`, so
   the input is not lost silently.
6. **Optimistic concurrency.** `TurnInputMode::Steer { expected_turn_id }` gets
   `ExpectedTurnMismatch` if the turn has changed, so a stale UI cannot steer the wrong turn.
7. **A hook blocks the prompt.** `run_hooks_and_record_input_entries` returns `true`, and the
   turn ends with `Ok(None)` without sampling.
8. **Pre-turn compaction fails.** The user prompt is still recorded
   (`preserve_initial_input_during`), so a retry has it in history.
9. **The stream closes before `response.completed`.** `try_run_sampling_request` turns this into
   `CodexErr::Stream("stream closed before response.completed")` (`turn.rs:3618`), which is
   retryable (doc 02).
10. **The work budget is exhausted.** `work.accept_response` and `sess.work_budget()` stop the
    loop. Pending input is preserved for the next turn instead of extending this one.
11. **The server is draining.** `admit_turn_start()` returns `None`, and the client gets
    `NotSubmitted { ServerDraining }`. Already-admitted work can still finish.
12. **The task panics.** `AbortOnDropHandle` plus `joined` returns `Err`. Timing is invalidated
    with `IncompleteReason::Unclassified`, and `TurnAborted` is still emitted.

---

## Replicate it: mini-codex agent loop (~300 lines of Python, asyncio)

### Interfaces

```python
# protocol.py
@dataclass
class Submission:  id: str; op: "Op"
@dataclass
class Event:       id: str; msg: dict          # {"type": "turn_started" | "agent_message_delta" | ...}

class Op: ...
@dataclass
class UserInput(Op):  text: str; mode: Literal["start_or_steer", "steer"] = "start_or_steer"; expected_turn_id: str | None = None
@dataclass
class Interrupt(Op):  pass
@dataclass
class Shutdown(Op):   pass

# session.py
class Session:
    def __init__(self, model: "ModelClient", tools: "ToolRouter", history: "History"):
        self.sq: asyncio.Queue[tuple[Submission, asyncio.Future]] = asyncio.Queue(maxsize=512)
        self.eq: asyncio.Queue[Event] = asyncio.Queue()           # unbounded
        self.active: ActiveTurn | None = None
        self.lock = asyncio.Lock()                                  # guards self.active

    async def submit(self, op: Op) -> dict: ...                     # returns routing decision via Future
    async def next_event(self) -> Event: ...
    async def run(self) -> None: ...                                # the actor loop

@dataclass
class ActiveTurn:
    turn_id: str
    task: asyncio.Task
    cancel: asyncio.Event            # or anyio CancelScope
    pending: list[dict]              # steered user messages
```

### Pseudocode

```python
async def run(self):                                   # actor
    while True:
        sub, reply = await self.sq.get()
        match sub.op:
            case UserInput():  reply.set_result(await self.admit(sub))
            case Interrupt():  await self.interrupt(); reply.set_result(None)
            case Shutdown():   await self.interrupt(); return

async def admit(self, sub):
    async with self.lock:
        if self.active and not self.active.finishing:
            if sub.op.expected_turn_id and sub.op.expected_turn_id != self.active.turn_id:
                return {"not_submitted": "expected_turn_mismatch"}
            self.active.pending.append(user_msg(sub.op.text))
            return {"steered": self.active.turn_id}
        turn = ActiveTurn(turn_id=sub.id, cancel=asyncio.Event(), pending=[])
        turn.task = asyncio.create_task(self.turn_task(turn, [user_msg(sub.op.text)]))
        self.active = turn
        return {"started": sub.id}

async def turn_task(self, turn, initial):
    await self.emit(turn.turn_id, {"type": "turn_started"})
    self.history.extend(initial)
    try:
        while True:
            last = await self.run_turn(turn)
            async with self.lock:                      # late-steer race
                if turn.pending:
                    continue
                turn.finishing = True
                self.active = None
            break
        await self.history.flush()
        await self.emit(turn.turn_id, {"type": "turn_complete", "last_agent_message": last})
    except asyncio.CancelledError:
        self.history.append(dev_msg("<turn_aborted>The user interrupted ...</turn_aborted>"))
        await self.history.flush()
        await self.emit(turn.turn_id, {"type": "turn_aborted", "reason": "interrupted"})

async def run_turn(self, turn) -> str | None:
    last = None
    while True:
        self.history.extend(turn.pending); turn.pending.clear()
        prompt = self.history.for_prompt()                     # normalize call/output pairs
        calls, last, end_turn = [], last, None
        async for ev in self.model.stream(prompt, self.tools.specs()):
            if ev.type == "output_text.delta": await self.emit(turn.turn_id, {"type": "delta", "text": ev.delta})
            elif ev.type == "output_item.done":
                self.history.append(ev.item)                     # persist call immediately
                if ev.item["type"] == "function_call": calls.append(ev.item)
                elif ev.item["type"] == "message":     last = text_of(ev.item)
            elif ev.type == "completed": end_turn = ev.end_turn
        outputs = await asyncio.gather(*(self.tools.dispatch(c, turn.cancel) for c in calls))
        self.history.extend(outputs)                             # same order as calls
        if not calls and end_turn is not False and not turn.pending:
            return last

async def interrupt(self):
    async with self.lock:
        turn, self.active = self.active, None
    if turn:
        turn.cancel.set()
        try: await asyncio.wait_for(asyncio.shield(turn.task), 0.1)
        except asyncio.TimeoutError: turn.task.cancel()
```

### Acceptance tests to write (use a fake `ModelClient` that yields scripted events)

1. **Single text reply.** Script `[delta "hi", item_done(message "hi"), completed]`. Expect
   events `turn_started`, `delta`, `turn_complete(last="hi")` and exactly **1** model call.
2. **Tool loop.** Script call 1 to return a `function_call` and call 2 a message. Expect **2**
   model calls, and the 2nd prompt contains `function_call` followed by `function_call_output`
   with the same `call_id`.
3. **Parallel tools stay ordered.** Two calls where tool B finishes before A. The outputs in
   history must be `[out_A, out_B]`.
4. **Steer is folded in.** Submit a prompt with a tool whose dispatch waits on an event. While it
   waits, submit a second input and assert the reply is `steered`. Release the tool. The 2nd model
   request must contain the steer after the tool output, and only **one** `turn_complete` is
   emitted.
5. **Late steer race.** Inject a hook between `run_turn` returning and taking the lock. Submit a
   steer there. Assert it is either answered in the same turn or starts a new turn, and is never
   dropped. Run it 1000 times with random sleeps.
6. **Interrupt during tool.** The tool sleeps 10 s. Interrupt and expect `turn_aborted` within
   about 200 ms. The next turn's prompt contains a synthetic `"aborted"` output for the call and
   the `<turn_aborted>` marker.
7. **`end_turn=false` forces a follow-up** even without a tool call.
8. **The event queue never blocks.** A consumer that never reads must not stop the turn from
   completing (check the turn task finishes).

---

## Interview questions

1. **Why does Codex use a submission queue and an event queue instead of a direct async API?**
   It turns the agent into an actor with a single serialized entry point, so every front end
   (TUI, headless exec, JSON-RPC app-server, sub-agent parents) drives the same state machine. All
   mutations of thread state are ordered by the queue, and long work is spawned so the actor stays
   responsive to approvals and interrupts. Events are plain serializable values, so they can be
   persisted to the rollout and replayed to rebuild UI state on resume. The cost is that
   check-then-act operations across the actor and the turn task need explicit locking, as in
   `steer_input` versus `on_task_finished`. A strong answer also notes the asymmetry: bounded
   submissions give backpressure, and unbounded events ensure the model stream never waits on a
   slow UI.

2. **Walk me through what happens between the user pressing Enter and the first token appearing.**
   The client calls `start_or_steer_turn`, which submits `SubmissionOp::TurnInput` with a oneshot
   reply. `submission_loop` calls `turn_input::admit`, which first tries `steer_input` and gets
   `NoActiveTurn`, so it builds a `TurnContext` and calls `spawn_task(RegularTask)`. That aborts
   any old turn, reserves the `ActiveTurn` slot under lock, and `tokio::spawn`s the task. The reply
   `Started{turn_id}` goes back. The task emits `TurnStarted`, then `run_turn` may compact, records
   the context diff and user message (also to the rollout), captures history, builds a `Prompt`,
   and `open_model_response` sends it over a websocket (or HTTP SSE). The first
   `OutputTextDelta` is forwarded as an `AgentMessageContentDelta` event.

3. **How does Codex decide whether to make another model call?** `needs_follow_up` is the OR of
   these: a streamed item parsed as a tool call (set in `handle_output_item_done`), the server
   reporting `end_turn == Some(false)`, user input queued by a steer, or a retained prompt that
   resolved. If true, and the token limit is reached, it compacts mid-turn and then continues.
   If false, it runs Stop hooks (which can force continuation with a prompt), optionally runs
   post-turn compaction, and breaks. It does not rely on `finish_reason`, because Responses API
   items are self-describing and `end_turn` is optional across providers.

4. **What exactly happens on Ctrl-C?** `Op::Interrupt` takes the active turn out of the slot under
   lock, cancels its `CancellationToken`, waits up to 100 ms for the task to finish cooperatively,
   then hard-aborts the tokio task. Pending input is cleared, a `<turn_aborted>` contextual
   message is recorded so the next request explains the interruption, the rollout is flushed, and
   `TurnAborted{reason: Interrupted}` is emitted. Background terminals are deliberately left
   running. Any tool call left without an output gets a synthetic `"aborted"` output when history
   is next normalized, which keeps the API's call/output pairing valid.

5. **How is steering implemented, and why not just restart the turn with the new message?** A
   steer is enqueued into the active turn's `pending_input` under the `active_turn` lock. The
   `run_turn` loop drains it at the top of the next sampling step, after the current response's
   tool outputs are recorded. Restarting would discard a partially streamed response and in-flight
   tools (wasted tokens and time) and risk leaving unpaired calls. With steering, the model sees a
   coherent transcript: its own actions, their results, then the new user message. Optionally,
   `preempt` can cut a streaming response short when the user types. Even then the stream is
   drained for billing and the follow-up is forced.

6. **Describe the race at turn completion and how it is closed.** The loop may decide it is done
   just as a steer arrives. If the completion path removed the task without checking for queued
   input, a steer that slipped in would sit in a dead turn's queue forever. `on_task_finished`
   checks `pending_input` and does `task.take()` in one critical section under the same mutex
   `steer_input` takes. Either the steer is seen and the same task loops again, or it arrives
   after `take()`, gets `NoActiveTurn`, and starts a fresh turn. This is a standard
   linearization-point argument.

7. **Why is there only one active turn per session, and how does Codex still run work in
   parallel?** A turn appends to a strictly ordered history in which every call needs a matching
   output before the next request. Two concurrent turns would interleave and break that invariant,
   and the prompt-cache prefix. Parallelism comes from (a) concurrent tool execution within a step,
   gated by a read/write lock for tools that are not parallel-safe, and (b) separate threads for
   sub-agents and reviewers, each with its own session, queue, and rollout, linked by parent
   thread id.

8. **Why are tool calls recorded at `OutputItemDone` but tool outputs only after
   `response.completed`?** Recording the call immediately puts it in the rollout even if the
   process crashes mid-stream. On resume, normalization pairs it with an `"aborted"` output, so the
   transcript is honest. Outputs are drained after the response completes so that the next request
   is built from a complete, ordered set of call/output pairs, and so that a retried stream cannot
   produce duplicate outputs. `FuturesOrdered` keeps outputs in call order regardless of finish
   order.

9. **(System design) You need to serve 10,000 concurrent Codex threads from one server. What
   changes?** The actor-per-thread model maps well to an async runtime. Each idle session costs a
   parked task and two channels, so the main limits are memory for histories and websocket
   connections to the provider. I would cap in-memory sessions with an LRU that evicts idle threads
   to the rollout store (Codex has a residency gate, `residency_gate: Arc<RwLock<()>>` on
   `CodexThread`, for exactly this), and rehydrate on the next submission via rollout
   reconstruction. Bound the per-thread event channel with drop-oldest semantics for deltas only,
   while keeping terminal events lossless, or move fan-out to a separate broadcaster. Rate-limit
   admission globally (`admit_turn_start`) and share connection pools per auth owner.

10. **(System design) How would you make the turn loop survive a process crash mid-turn?** Persist
    every model output item and tool output as it is produced, which Codex already does to the
    rollout, and persist turn boundaries (`TurnStarted`/`TurnComplete`). On restart, scan for a
    turn with `TurnStarted` but no terminal event. Codex has `Op::RecoverTurn` and
    `recover_turn_if_idle` for this. Reconstruct history, synthesize `"aborted"` outputs for calls
    without one, inject a marker explaining the interruption, and either resume sampling or
    surface the state to the user. Side-effecting tools need idempotency keys (`call_id`) so a
    replayed tool does not run twice. Exactly-once execution needs a tool-side journal, since a
    crash can happen after execution but before the output is persisted.

11. **Why does the code wait 100 ms before hard-aborting an interrupted task, and what is the
    trade-off?** Cooperative cancellation lets in-flight tool futures observe the token, flush
    partial output, kill child processes cleanly, and let the turn record what actually happened.
    Hard abort drops futures at an arbitrary `.await`, which can leave unpaired history and orphaned
    processes. 100 ms is short enough to feel instant to a human and long enough for well-behaved
    futures. The trade-off is that a tool that ignores cancellation still gets cut off, so cleanup
    has to be robust to drop (RAII guards, `AbortOnDropHandle`).

12. **How does `TurnInputMode::Steer { expected_turn_id }` help multi-client setups?** It is
    optimistic concurrency control. A UI that last saw turn X only steers if X is still active.
    Otherwise it gets `ExpectedTurnMismatch` with the actual id. This prevents a stale tab or a
    remote client from injecting input into a turn the user never saw, and avoids starting a turn
    unintentionally. `StartIfIdle` and `ContinueIfIdle` serve the same purpose for automation:
    they never interrupt or join user-driven work.

---

## Exercises in this repo

1. **Trace a turn with logs.** Run a test that drives a two-step tool loop with `RUST_LOG`
   enabled and read the spans:
   ```bash
   cd codex-rs
   RUST_LOG=codex_core=debug,codex_core::session=trace \
     cargo test -p codex-core --test all suite::stream_no_completed::retries_on_early_close -- --nocapture
   ```
   Find the `Submission` debug line (`handlers.rs:~808`), the `run_turn` span, and the
   `retrying response stream` warning. Predict before running: how many HTTP requests does the
   mock server see? (The assertion says 2. Explain why from `stream_max_retries: Some(1)`.)

2. **Add a trace at the loop decision point.** In `core/src/session/turn.rs` near line 791 (`let
   needs_follow_up = ...`), add
   `tracing::info!(model_needs_follow_up, has_pending_input, resume_prompt, "loop decision");`.
   Run `cargo test -p codex-core --test all suite::tool_parallelism -- --nocapture` and confirm one
   `true` per tool round and a final `false`. Revert afterwards.

3. **Read and predict: steering.** Open `core/tests/suite/turn_input_submission.rs:1696`
   (`turn_input_submission_reports_started_and_steered_for_concurrent_submissions`). Before running
   it, write down which submission gets `Started` and which gets `Steered`, and how many
   `TurnComplete` events you expect. Then run it:
   `cargo test -p codex-core --test all turn_input_submission_reports_started_and_steered -- --nocapture`.

4. **Interrupt marker.** Read `core/tests/suite/abort_tasks.rs:751`
   (`interrupt_persists_turn_aborted_marker_in_next_request`). Identify where `<turn_aborted>` is
   asserted in the second request body. Then change `GRACEFULL_INTERRUPTION_TIMEOUT_MS`
   (`tasks/mod.rs:88`) to `0` locally, run the `abort_tasks` suite, and explain any failure. Revert
   afterwards.

5. **Find the race.** In `on_task_finished` (`tasks/mod.rs:~890-905`), comment out the early
   `return regular_output.map(...)` that continues on pending input. Which tests in
   `suite::pending_input` or `suite::turn_input_submission` fail, and what user-visible bug would
   ship? (Do not commit. This is a thought exercise backed by running
   `cargo test -p codex-core --test all suite::pending_input`.)

> **Skipped/abridged in this doc:** realtime voice conversations, multi-agent v2/v3 mailbox
> delivery details (`input_queue` mailbox phases), Guardian reviewer sessions, plan mode, and
> code-mode cells. They all reuse the same turn and task machinery described above.
