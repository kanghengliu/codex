# 03: Context Management: History, Injected Context, Token Accounting, and Compaction

> Source snapshot: branch `learning-path`, commit `35f04c93ba`. Paths are relative to
> `codex-rs/`. Line numbers are from this snapshot.
>
> Scope: what the model actually sees on each request, how it is built, how Codex knows how full
> the context window is, and what happens when it fills up: local summarization, remote opaque
> compaction, and token-budget resets.

---

## TL;DR

- **History is an append-only `Vec<ResponseItemEnvelope>` owned by `ContextManager`.** It is
  wrapped in `Arc` for cheap snapshots. Each request uses a *projection* of it
  (`for_prompt_annotated`) that repairs invariants: every tool call has an output (missing ones
  get a synthetic `"aborted"`), orphan outputs are removed, and unsupported media is stripped. The
  stored history itself is not mutated by projection.
- **Injected context is diffed, not re-sent.** Instructions, permissions, AGENTS.md, environment
  (cwd, shell, sandbox), tools, collaboration mode, and so on are modeled as `WorldStateSection`s.
  The first turn of a context window writes them in full. Later turns write only sections that
  changed (for example *"These AGENTS.md instructions replace all previously provided..."*). This
  keeps the prompt append-only, so it stays prompt-cache friendly.
- **Context fullness = last server-reported usage + local estimate since then.** Usage comes from
  `response.completed`. Items added after it are estimated at about 4 bytes/token, with special
  cases for images, audio, and encrypted reasoning. Auto-compaction triggers at
  `min(configured limit, 90% of the context window)`, with a hard cap at 95% of the window
  (`effective_context_window_percent`).
- **Compaction runs at four points:** pre-turn (before recording new input), mid-turn (only if the
  loop needs to continue), post-turn (optional, by percentage), and manual `/compact`. There are
  three strategies: **local** (ask the model to summarize with `SUMMARIZATION_PROMPT`, keep about
  20k tokens of recent user messages verbatim, append the summary), **remote v2** (send history
  plus a `CompactionTrigger` item, get back one opaque encrypted `Compaction` item, keep about 64k
  tokens of client items), and **token-budget reset** (no summary, start a fresh window).
- **After compaction the canonical context is re-injected,** because the new window starts with
  no baseline. The replacement history is persisted as a `Compacted` rollout item, so a resume
  does not need to replay pre-compaction items (doc 04).

---

## Mental model

### What one request's `input` looks like

```text
┌──────────────────────────────────────────────────────────────────────────────────────┐
│ [0] developer: <base instructions>          (models-manager/prompt.md, id = hash)    │  stable prefix
│ [1] developer: permissions / sandbox / collaboration mode / apps / plugins ...       │  (written once per
│ [2] user:      # AGENTS.md instructions for <dir> ... </INSTRUCTIONS>                │   context window)
│ [3] user:      <environment_context> cwd, shell, network, ... </environment_context> │
├──────────────────────────────────────────────────────────────────────────────────────┤
│ [4] user:      "fix the failing test"                                                │  turn 1
│ [5] reasoning  {summary, encrypted_content}                                          │
│ [6] function_call  {name: exec_command, call_id: c1, arguments}                      │
│ [7] function_call_output {call_id: c1, output: "...truncated to ~10KB..."}           │
│ [8] assistant: "Fixed it by ..."                                                     │
├──────────────────────────────────────────────────────────────────────────────────────┤
│ [9] user:      <environment_context> (only the changed fields, e.g. new cwd)         │  diff, turn 2
│[10] user:      "now run clippy"                                                      │
│ ...                                                                                  │
└──────────────────────────────────────────────────────────────────────────────────────┘
After local compaction:
  [initial context re-rendered] + [recent real user messages, ≤ 20k tokens] + [user: SUMMARY_PREFIX + summary]
After remote v2 compaction:
  [initial context re-rendered] + [retained client items, ≤ 64k tokens] + [compaction {encrypted}]
```

### When and how compaction runs

```mermaid
flowchart TD
    A[run_turn starts] --> B{pre-turn:<br/>token_limit_reached<br/>or ready async candidate<br/>or model downshift / comp_hash changed?}
    B -- yes --> C[run_auto_compact PreTurn]
    B -- no --> D[record context diff + user input]
    C --> D
    D --> E[sample]
    E --> F{needs_follow_up?}
    F -- yes --> G{token_limit_reached<br/>or candidate ready<br/>or new_context requested?}
    G -- yes --> H[run_auto_compact MidTurn] --> E
    G -- no --> E
    F -- no --> I{post_turn_percent > 0<br/>and threshold reached<br/>and no pending input?}
    I -- yes --> J[run_auto_compact PostTurn<br/>failure is non-fatal]
    I -- no --> K[TurnComplete]
    J --> K
    subgraph run_auto_compact [run_auto_compact turn.rs:2027]
      X{Feature TokenBudget?} -- yes --> X1[start_new_context_window: no summary]
      X -- no --> Y{provider remote_compaction}
      Y -- V2 --> Y1[compact_remote_v2: history + CompactionTrigger -> opaque Compaction item]
      Y -- Unsupported --> Y2[compact.rs local: SUMMARIZATION_PROMPT -> summary text]
    end
```

---

## Code walkthrough

### 1. `ContextManager`: the transcript

`core/src/context_manager/history.rs:128`:

```rust
/// Transcript of thread history
#[derive(Clone)]
pub(crate) struct ContextManager {
    ...
    /// The oldest items are at the beginning of the vector. Snapshots share the vector until a
    /// caller needs to mutate it, avoiding deep copies for read-only history consumers.
    items: Arc<Vec<ResponseItemEnvelope>>,
    ...
    /// Bumped whenever history is rewritten, such as compaction or rollback.
    history_version: u64,
    token_info: Option<TokenUsageInfo>,
    /// History items at this index and later are estimated on top of the saved token count.
    last_server_reported_usage_item_count: usize,
    /// Reference context snapshot used for diffing and producing model-visible
    /// settings update items. ...
    /// When this is `None`, settings diffing treats the next turn as having no
    /// baseline and emits a full reinjection of context state.
    reference_context_item: Option<TurnContextItem>,
    /// World-state comparison checkpoint. After compaction this may contain only
    /// extension metadata, with model-visible context still awaiting reinjection.
    world_state_baseline: Option<WorldStateSnapshot>,
}
```

Design notes:

- **`Arc<Vec<_>>` with copy-on-write (`Arc::make_mut`).** `SamplingInput::capture`
  (`turn.rs:2240`) clones the whole `ContextManager` under the session lock. That is cheap, a
  refcount bump. The request is then built *outside* the lock while the turn keeps appending.
- **`ResponseItemEnvelope = { item: ResponseItem, metadata: Option<CodexHarnessMetadata> }`.**
  The item is exactly what goes on the wire. Metadata (turn id, sequence numbers, provenance,
  truncation limits) is harness-only and stripped before sending.
- **`history_version`** lets background work (async compaction, websocket continuation) detect
  that history was rewritten under it.
- **`reference_context_item` + `world_state_baseline`** are the "what did we last tell the model
  about its environment" baselines that diffing relies on (section 3).

**Recording with truncation.** `record_items` (`history.rs:791`) leads to
`record_item_with_metadata`, which truncates **tool outputs** for the live history
(`history.rs:~916-920`):

```rust
let policy = metadata
    .and_then(|metadata| metadata.history_truncation_token_limit)
    ...
    .unwrap_or_else(|| with_serialization_allowance(policy));
truncate_function_output_payload(output, policy, estimate_tool_audio_tokens);
```

The policy comes from the model (`truncation_policy`, default `bytes(10_000)` in
`models-manager/src/model_info.rs:129`). The rollout stores the *untruncated* output
(*"Tool output truncation applies only to live history, preserving full rollout payloads"*,
`history.rs:802`). Because the original limit is written into the envelope metadata
(`history_truncation_token_limit`, set in `record_prepared_items`, `session/mod.rs:~4446`), a
resume reproduces the same truncation even if the model changed.

### 2. Projection for the prompt: invariant repair

`for_prompt_annotated` (`history.rs:965`) consumes a *clone*:

```rust
pub(crate) async fn for_prompt_annotated(mut self, input_modalities: &[InputModality],
                                         image_store: &dyn AttachmentStore) -> Vec<ResponseItemEnvelope> {
    self.normalize_history(input_modalities);
    replace_unresolvable_media_files(Arc::make_mut(&mut self.items).iter_mut().map(|e| &mut e.item), image_store).await;
    self.project_file_audio_for_prompt();
    Arc::unwrap_or_clone(self.items)
}
```

`normalize_history` (`history.rs:1423`):

```rust
/// This function enforces a couple of invariants on the in-memory history:
/// 1. every call (function/custom) has a corresponding output entry
/// 2. every output has a corresponding call entry or names an external tool event
/// 3. unsupported image and audio content is stripped from messages and tool outputs
pub(crate) fn normalize_history(&mut self, input_modalities: &[InputModality]) {
    let items = Arc::make_mut(&mut self.items);
    normalize::ensure_call_outputs_present(items, self.restored_through_sequence);
    normalize::remove_orphan_outputs(items);
    normalize::strip_unsupported_media(input_modalities, items);
    ...
}
```

`ensure_call_outputs_present` (`core/src/context_manager/normalize.rs:92`) inserts a synthetic
output right after any unanswered call:

```rust
ResponseItem::FunctionCallOutput {
    id: synthetic_output_id("fco", id),
    call_id: Some(call_id.to_owned()),
    output: FunctionCallOutputPayload::from_text("aborted".to_string()),
    ..
}
```

and calls `error_or_panic` (it panics in debug builds) for cases that should be impossible.
Forks and recovered sessions are an exception: they may legitimately inherit an unfinished call
(`may_be_unfinished`, checked against `restored_through_sequence`).

**Why repair at projection time instead of at write time?** The Responses API rejects a request
with a dangling `function_call` or an orphan `function_call_output`. Those states occur naturally
mid-turn (calls recorded at `OutputItemDone`, outputs after drain), after interrupts, after crashes,
and after compaction drops one side. Repairing the *projection* keeps the stored history truthful
(the call happened, no output was produced) while always sending a valid request. The debug-build
panic makes sure real bugs are not hidden by the repair.

### 3. What gets injected, and why it is diffed: world state

Every piece of model-visible context besides the conversation is a `WorldStateSection`
(`core/src/context/world_state/mod.rs:394`):

```rust
pub(crate) trait WorldStateSection: Send + Sync + 'static {
    const ID: &'static str;
    type Snapshot: DeserializeOwned + Serialize;
    ...
    /// Returns an optional snapshot update and ordered model-context updates.
    /// A missing snapshot leaves the stored comparison state unchanged.
    fn render_diff(&self, previous: PreviousSectionState<'_, Self::Snapshot>)
        -> SectionTransition<Self::Snapshot>;
}
```

Sections are assembled per step in `Session::build_world_state_for_step`
(`core/src/session/world_state.rs:150`). This snapshot registers, among others: model
instructions, top-level tools, token-budget context, context-window guidance, realtime state,
**AGENTS.md** (`AgentsMdState`), **permissions** (sandbox and approval policy), collaboration
mode, **environments** (`<environment_context>`: cwd, shell, network), apps, plugins, the tools
budget, multi-agent mode, the model catalog, and managed developer instructions.

A concrete `render_diff`, from `core/src/context/world_state/agents_md.rs`:

```rust
fn render_diff(&self, previous: PreviousSectionState<'_, Self::Snapshot>) -> SectionTransition<Self::Snapshot> {
    let current = /* AgentsMdSnapshot { directory, text } */;
    if matches!(previous, PreviousSectionState::Known(previous) if previous == &current) {
        return (None, Vec::new());                                        // unchanged: emit nothing
    }
    let previous_may_contain_instructions = match previous {
        PreviousSectionState::Known(previous) => previous.text.is_some(),
        PreviousSectionState::Unknown => true,
        PreviousSectionState::Absent => false,
    };
    let instructions = match (&self.instructions, previous_may_contain_instructions) {
        (Some(i), true)  => UserInstructions { text: format!("{REPLACEMENT_NOTICE}\n\n{}", i.text), .. },
        (Some(i), false) => i.clone(),
        (None, true)     => UserInstructions { directory: None, text: REMOVAL_NOTICE.to_string() },
        (None, false)    => return (Some(current), Vec::new()),
    };
    (Some(current), vec![WorldStateUpdate::fragment(instructions)])
}
```

with `REPLACEMENT_NOTICE = "These AGENTS.md instructions replace all previously provided AGENTS.md
instructions."` Changing directories mid-thread therefore **appends** a superseding message. The
old one stays in the prefix, so the cache still hits.

`Session::record_step_context` (`core/src/session/mod.rs:6176`) is the entry point used by
`run_turn`:

```rust
let previous = loop {
    if let Some(previous) = self.reference_context_item().await { break previous; }
    // No baseline (new thread, or right after compaction) -> publish FULL initial context.
    if let Some(world_state) = self.try_publish_initial_context(step_context, with_input).await? {
        return Ok(world_state);
    }
};
let mut world_state = self.build_world_state_for_step(step_context, /*new_window*/ false).await?;
let (snapshot, mut fragments, world_state_item) =
    self.state.lock().await.history.render_step_world_state(&world_state);   // diffs vs baseline
...
let items = crate::context_manager::updates::merge_world_state_updates(fragments);
```

`merge_world_state_updates` (`core/src/context_manager/updates.rs`) groups adjacent fragments
with the same role into one message, so a turn adds at most a few context messages. The new
snapshot is persisted as `RolloutItem::WorldState` so the baseline survives a resume (doc 04).

**Where the text comes from:**

| Context | Source |
|---|---|
| Base instructions | `models-manager/prompt.md` (`BASE_INSTRUCTIONS`, `model_info.rs:17`), or per-model from the catalog, or `config.base_instructions` |
| AGENTS.md | `core/src/agents_md.rs`: walk from the project root (first `.git` or `project_root_markers`) down to cwd, concatenate every `AGENTS.md` (`AGENTS.override.md` takes precedence locally), capped by `project_doc_max_bytes`. Skipped for untrusted projects |
| Permissions / sandbox | `prompts/templates/permissions/*` via `codex_prompts` |
| Compaction prompt / summary prefix | `prompts/templates/compact/prompt.md`, `summary_prefix.md` |
| Interrupt marker | `core/src/context/turn_aborted.rs` |

### 4. Token accounting

`ContextManager::get_total_token_usage` (`history.rs:1393`):

```rust
pub(crate) fn get_total_token_usage(&self) -> i64 {
    let last_tokens = self.token_info.as_ref().map(|info| info.last_token_usage.total_tokens).unwrap_or(0);
    let unreported_tokens = self.estimated_tokens_since_last_usage();
    if self.token_info.as_ref().is_some_and(|info| info.last_usage_includes_reasoning == Some(true)) {
        last_tokens.saturating_add(unreported_tokens)
    } else {
        last_tokens
            .saturating_add(self.get_non_last_reasoning_items_tokens())
            .saturating_add(unreported_tokens)
    }
}
```

- **Ground truth** is the server's `total_tokens` from the last `response.completed`
  (`update_token_info`, `history.rs:1318`). `last_server_reported_usage_item_count` marks which
  history index that figure covers.
- **Estimated tail.** Items appended since then, mostly tool outputs and new user input, are
  estimated (`estimate_item_token_count_with_audio`, about 4 bytes/token via
  `approx_tokens_from_byte_count`, plus special cases: images at a fixed ~7.4 KB estimate or a
  patch count, audio by duration, encrypted reasoning as `len*3/4 - 650`, `history.rs:1535`).
- **Reasoning correction.** Some providers' `input_tokens` exclude past reasoning items that the
  client will send again. If the server did not declare `X-Reasoning-Included`, encrypted
  reasoning items before the last user turn are added in.

Why a hybrid and not a local tokenizer? Codex is model-agnostic, encrypted items cannot be
tokenized locally, and server usage is authoritative for what was billed and prefilled. The
estimator only needs to be close for the *tail* since the last response.

### 5. Thresholds: when is the context "full"?

`ModelInfo::auto_compact_token_limit` (`protocol/src/openai_models.rs:609`):

```rust
pub fn auto_compact_token_limit(&self) -> Option<i64> {
    let context_limit = self.resolved_context_window().map(|context_window| (context_window * 9) / 10);
    let config_limit = self.auto_compact_token_limit;
    if let Some(context_limit) = context_limit {
        return Some(config_limit.map_or(context_limit, |limit| std::cmp::min(limit, context_limit)));
    }
    config_limit
}
```

`context_window_token_status_with_config` (`core/src/session/context_window.rs`) computes all
the flags the loop uses:

```rust
// The model's full context window is a hard cap, independent of the auto-compaction scope.
let full_context_window_limit = model_info.resolved_context_window()
    .map(|w| w.saturating_mul(model_info.effective_context_window_percent) / 100);   // 95% by default
...
let buffered_auto_compact_limit = auto_compact_scope_limit
    .map(|limit| limit.saturating_add(auto_compact_fallback_buffer_tokens));        // token-budget feature
let full_context_window_limit_reached = full_context_window_limit.is_some_and(|l| active_context_tokens >= l);
let token_limit_reached = buffered_auto_compact_limit.is_some_and(|l| auto_compact_scope_tokens >= l)
    || full_context_window_limit_reached;
let turn_end_compaction_threshold_reached = post_turn_percent > 0
    && (token_limit_reached || full_context_window_limit.is_some_and(|limit|
        i128::from(active_context_tokens) * 100 >= i128::from(limit) * i128::from(post_turn_percent)));
```

- **Scope `Total`** (default) counts the whole context. **Scope `BodyAfterPrefix`** counts only
  tokens added after the window's initial prefill (`auto_compact_window_snapshot().prefill_input_tokens`),
  for setups with a large fixed prefix.
- **Why 90% and 95%?** Compaction is itself a model call that must *fit*. It sends the full history
  plus the summarization prompt and must leave room for output. Triggering at 90% leaves headroom
  for that call, for the next request's growth (one more tool output), and for estimation error in
  the tail. The 95% hard cap matches `effective_context_window_percent`: the window Codex treats as
  usable, leaving a margin for provider overhead.

### 6. The triggers

| Phase | Where | Condition | Notes |
|---|---|---|---|
| **Pre-turn** | `run_pre_sampling_compact` (`turn.rs:1892`) | `token_limit_reached` or an async candidate is ready | Runs before the new prompt is recorded, so the summary does not swallow the new request. The prompt is re-recorded on failure |
| **Model switch** | `maybe_run_previous_model_inline_compact` (`turn.rs:1936`) | `comp_hash` changed (compaction format incompatible), or switching to a smaller window while over its limit (`ModelDownshift`) | The **previous** model summarizes its own window, and the new model's context is installed as the replacement |
| **Mid-turn** | `run_turn` (`turn.rs:850`) | `needs_follow_up && (token_limit_reached \|\| candidate)` or a `new_context` tool request | Only when the loop continues anyway |
| **Post-turn** | `run_turn` (`turn.rs:~995`) | `model_post_turn_compact_threshold_percent > 0` and the threshold is reached, no pending input | Failure only logs a warning, because the answer is already delivered |
| **Manual** | `Op::Compact` leads to `handlers::compact` (`handlers.rs:378`), then `CompactTask` (`tasks/compact.rs`) | User `/compact` | Replaces the active turn (`abort_all_tasks(Replaced)`). Not steerable |
| **Async (background)** | `session/async_compaction.rs` | `async_compaction_threshold_percent` | Speculatively computes a remote compaction in the background. The loop adopts it at checkpoints via `take_ready` if `history_version`, model, and auth owner still match |

### 7. Dispatch: `run_auto_compact`

`core/src/session/turn.rs:2027`:

```rust
if turn_context.config.features.enabled(Feature::TokenBudget) {
    crate::compact_token_budget::run_inline_auto_compact_task(Arc::clone(sess), replacement_step_context, world_state).await?;
    return Ok(true);
}
match turn_context.provider.capabilities().remote_compaction {
    RemoteCompactionSupport::V2 => { ... run_inline_remote_auto_compact_task_v2(...) ... }
    RemoteCompactionSupport::Unsupported => {
        run_inline_auto_compact_task(Arc::clone(sess), step_context, replacement_step_context, world_state, reason, phase).await
    }
}
```

`world_state` is built with `new_window = true` *before* compaction. The replacement window's
full context is rendered from the **replacement** step context, which can belong to a different
model than the compactor.

### 8. Local compaction (summarize with the model)

Entry: `run_inline_auto_compact_task` (`core/src/compact.rs:127`) uses `config.compact_prompt` or
`SUMMARIZATION_PROMPT`:

> You are performing a CONTEXT CHECKPOINT COMPACTION. Create a handoff summary for another LLM
> that will resume the task. Include: current progress and key decisions made; important context,
> constraints, or user preferences; what remains to be done (clear next steps); any critical data,
> examples, or references needed to continue. (`prompts/templates/compact/prompt.md`)

Core: `run_compact_task_inner_impl` (`compact.rs:271`):

```rust
let mut history = sess.clone_history().await;
history.record_items(&[initial_input_for_turn.into()], ...);     // append the summarization prompt as a user message
let mut client_session = sess.services.model_client.new_session();
let compaction_response = loop {
    let mut turn_input = history.clone().for_prompt_annotated(..).await;
    let prompt = Prompt { input: turn_input, base_instructions, ..Default::default() };   // NO tools
    match drain_to_completed(&mut request, &sess, &step_context, &mut client_session, ..).await {
        Ok(response) => break response,
        Err(e) if matches!(e.details(), CodexErrorDetails::ContextWindowExceeded) => {
            if turn_input_len > 1 {
                // Trim from the beginning to preserve cache (prefix-based) and keep recent messages intact.
                error!("Context window exceeded while compacting; removing oldest history item. Error: {e}");
                history.remove_first_item();
                retry_state = ResponsesStreamRetryState::default();
                continue;
            }
            sess.set_total_tokens_full(turn_context.as_ref()).await;
            return Err(e);
        }
        Err(e) => { handle_response_stream_error(.., ResponsesStreamRequest::LocalCompaction(phase)).await??; }
    }
};
let summary_text = format!("{SUMMARY_PREFIX}\n{summary_suffix}");
let mut new_history = build_compacted_history(&history_snapshot, &summary_text);
...
let rendered = world_state.render_full_with_host_roster().await;
let (window_number, window_ids) = sess.advance_auto_compact_window().await;
let (updates, world_state_baseline) = sess.assemble_initial_context(&replacement_step_context, rendered).await;
let new_history = assemble_compaction_history(new_history, prefix, merge_world_state_updates(context));
sess.replace_compacted_history(new_history, replacement_step_context.to_turn_context_item(),
                               world_state_baseline, Default::default(),
                               CompactedHistoryMetadata { message: summary_text, window_number, .. }).await;
sess.recompute_token_usage(&replacement_step_context.turn).await;
```

`build_compacted_history_with_limit` (`compact.rs:771`) decides what survives:

1. Items explicitly pinned or "always retained" (`retained_client_items`).
2. **Real user messages, newest first, until `COMPACT_USER_MESSAGE_MAX_TOKENS = 20_000`**
   (`compact.rs:73`). Text-only messages that fit are kept verbatim. Others are truncated, and
   images and audio are dropped.
3. The summary, appended **as a user message** (`CompactionSummary` fragment). It starts with
   `SUMMARY_PREFIX`: *"Another language model started to solve this problem and produced a summary
   of its thinking process... Here is the summary produced by the other language model..."*

Assistant messages, reasoning, and tool calls/outputs are **all dropped**. The summary is supposed
to carry their content. Finally, the canonical initial context is inserted before the last real
user message (`insert_initial_context_before_last_real_user_or_summary`, `compact.rs:707`), so the
history reads *[context] [user asks] [summary of what happened]*, with the summary as the most
recent item.

Why keep user messages verbatim? User intent and constraints ("don't touch the public API", "use
pnpm") are the highest-value and lowest-redundancy tokens, and summaries tend to paraphrase them
away. Tool outputs are the bulkiest and most re-derivable, since the agent can re-run `cat`.

### 9. Remote compaction v2 (opaque server-side checkpoint)

For providers with `RemoteCompactionSupport::V2` (OpenAI), the compaction request is **the normal
history plus a sentinel item** (`core/src/compact_remote_v2_attempt.rs:278`):

```rust
Arc::make_mut(&mut prompt).input.push(ResponseItem::CompactionTrigger {});
```

The server responds with exactly one `ResponseItem::Compaction { encrypted_content }`, and the
client checks the count (`compact_remote_v2.rs:573`: *"remote compaction v2 expected exactly one
compaction output item, got {compaction_count}..."*). `build_v2_compacted_history`
(`compact_remote_v2.rs:587`) keeps client-authored items (user messages, pinned items, pending
mail) up to `RETAINED_MESSAGE_TOKEN_BUDGET = 64_000` (`compact_remote_v2.rs:101`) and inserts the
opaque checkpoint item.

Trade-offs between local and remote:

| | Local summary | Remote v2 opaque checkpoint |
|---|---|---|
| Content | Human-readable text the model wrote | Encrypted, model-native representation (can be richer than prose) |
| Portability | Any provider | Only the same provider, and models with a compatible `comp_hash` |
| Debuggability | Summary visible in the rollout and UI | Opaque |
| Retained raw items | ~20k tokens of user messages | ~64k tokens of client items |
| Model switch | Free | Needs re-compaction when `comp_hash` changes (`CompHashChanged`) |

`comp_hash` is why `maybe_run_previous_model_inline_compact` exists. An opaque checkpoint from
model A may not be readable by model B, so when the hash changes, the **previous** model
re-compacts before the switch.

### 10. Token-budget reset (no summarization)

With `Feature::TokenBudget`, `compact_token_budget.rs` does not summarize at all.
`start_new_context_window` installs fresh initial context and drops the conversation body, and a
`new_context` tool lets the model request this itself. It still goes through the compaction
lifecycle (hooks, `ContextCompaction` item) so UIs and extensions see the same events. This suits
agents that keep durable state outside the context (plans, files, memory).

---

## Design decisions & trade-offs

1. **Client-owned history with projection-time repair.** This matches the stateless request
   design (doc 02). Everything downstream (compaction, resume, fork, rollback, sub-agent context
   inheritance) is a pure function of a `Vec<ResponseItem>`.
2. **Diff-based context injection versus re-rendering the system prompt each turn.**
   Re-rendering a system prompt that contains cwd, git status, and time on every turn (as some
   agents do) invalidates the cache prefix whenever anything changes. Codex appends updates and
   accepts some redundancy ("previous instructions are superseded") to keep the prefix
   byte-stable. The cost is complexity: baselines must be persisted and invalidated correctly on
   compaction or rollback, and the `reference_context_item = None` logic in
   `trim_pre_turn_context_updates` exists for that.
3. **Summary placement.** The summary goes last, as a user message, after retained user messages.
   Models give recent text the most weight. The summary describes the *state* to resume from, and
   older user requests are context for it.
4. **Thresholds.** 90% gives one compaction attempt room to run. If it still overflows, local
   compaction drops the oldest item and retries, which degrades gracefully. The trade-off is that
   compacting earlier loses detail sooner, and compacting later risks a failed compaction and a
   hard `ContextWindowExceeded`.
5. **Mid-turn compaction only when continuing.** A compaction costs a full-context model call, so
   doing it at the end of a turn that may never be continued is wasteful unless configured
   (`post_turn_percent`).

Other agents:
- **Claude Code** auto-compacts when the conversation approaches the window limit by asking the
  model for a structured summary, then continues with the summary as context. `/compact [instructions]`
  allows guided summaries. Its system prompt and tools are cached via `cache_control` breakpoints.
- **Aider** summarizes older chat history in the background with a cheaper model (`ChatSummary`)
  once it exceeds a token budget, keeping the most recent messages verbatim. Repository context
  comes from a separate, regenerated "repo map".
- **OpenHands** has pluggable **condensers** (for example keeping the first and last N events,
  masking old observations, or LLM summarization of a dropped middle segment) applied to its event
  stream.
- **opencode** prunes old tool outputs first (cheap), then summarizes the session when close to
  overflow.

Codex's distinctive features are the diffed world state, the strict call/output repair, and the
opaque remote checkpoint option.

### What breaks if you change...

| Change | Consequence |
|---|---|
| Re-render the full context every turn | Cache misses on every turn. Higher latency and cost. Websocket incremental continuation fails because the prefix no longer matches |
| Drop `normalize::ensure_call_outputs_present` | Any interrupt or crash leaves a dangling call, and the next request gets a 400 from the API |
| Raise the auto-compact limit to 100% | The compaction request itself overflows and the oldest-item trimming loop runs repeatedly. A mid-turn tool output can push the next sampling request over the limit, causing `ContextWindowExceeded` |
| Keep tool outputs in the compacted history | The compacted window starts close to full, so compactions become frequent and the cache resets more often |
| Forget to re-inject the initial context after compaction | The model loses its permissions, AGENTS.md, and cwd. It may ask for approvals it does not need, or run commands in the wrong directory |

---

## Failure modes & edge cases handled

1. **The compaction request overflows.** Remove the oldest item and retry, and reset the retry
   budget (`compact.rs:391`). If only one item is left, mark the context as full and fail.
2. **Pre-turn compaction fails.** The new user input is still recorded, the error is reported
   after hooks, and `run_turn` returns `Ok(None)`. The user can retry and the prompt is not lost.
3. **Post-turn compaction fails.** Only a warning, because the answer was already delivered.
   Usage-limit errors are still reported to extensions. Interrupts return the answer while keeping
   interrupt state.
4. **A remote compaction returns 0 or more than 1 `Compaction` items.** This is treated as an
   error instead of installing a corrupted window.
5. **Model switch to a smaller window while over its limit.** The previous model compacts first
   (`ModelDownshift`).
6. **Compaction model switch** (`comp_hash` changed) when an opaque checkpoint is incompatible.
   Handled by `CompHashChanged` re-compaction.
7. **Pending mail or steers during compaction.** Pending-input items are preserved and ordered
   after the summary (`compact_pending_input::insert_summary`) so they are not summarized away.
8. **Background compaction goes stale.** A candidate is adopted only if the `history_version`,
   model, compaction hash, and auth owner still match (`CompactionAttempt` in `async_compaction.rs`).
9. **Unsupported media** (images on a text-only model, audio). Stripped at projection.
   Unresolvable media file references are replaced.
10. **Huge tool outputs.** Truncated in live history to the model's policy (about 10 KB by
    default) with the original limit recorded, while the full text stays in the rollout.
11. **A guardian review overflows its budget.** One extra compaction per step, guarded by a flag
    (`guardian_budget_compacted`) so ineffective compaction cannot loop.

---

## Replicate it: history + compaction in ~350 lines of Python

### Interfaces

```python
@dataclass
class Item:                     # wire item
    type: Literal["message", "function_call", "function_call_output", "reasoning"]
    role: str | None = None
    text: str | None = None
    call_id: str | None = None
    name: str | None = None
    arguments: str | None = None
    output: str | None = None
    meta: dict = field(default_factory=dict)   # harness-only, never sent

class ContextSection(Protocol):
    id: str
    def snapshot(self) -> dict: ...
    def render_full(self) -> Item: ...
    def render_diff(self, prev: dict | None) -> Item | None: ...   # None when unchanged

class History:
    items: list[Item]
    last_usage_total: int | None
    last_usage_index: int
    baselines: dict[str, dict] | None          # section id -> last snapshot; None = need full reinjection
    def record(self, items: list[Item], tool_output_limit_bytes=10_000) -> None
    def update_usage(self, total_tokens: int) -> None
    def estimated_tokens(self) -> int           # last_usage_total + bytes(items[last_usage_index:]) / 4
    def for_prompt(self) -> list[Item]          # copy + normalize
    def apply_context(self, sections: list[ContextSection]) -> list[Item]   # full or diffs
    def replace(self, items: list[Item]) -> None   # compaction install; baselines = None

class Compactor(Protocol):
    async def compact(self, history: History, sections) -> list[Item]
```

### Pseudocode

```python
def normalize(items):
    calls = {i.call_id for i in items if i.type == "function_call"}
    outs  = {i.call_id for i in items if i.type == "function_call_output"}
    fixed = []
    for i in items:
        if i.type == "function_call_output" and i.call_id not in calls:
            continue                                         # orphan output
        fixed.append(i)
        if i.type == "function_call" and i.call_id not in outs:
            fixed.append(Item("function_call_output", call_id=i.call_id, output="aborted"))
    return fixed

def apply_context(self, sections):
    if self.baselines is None:                               # new window
        msgs = [s.render_full() for s in sections]
        self.baselines = {s.id: s.snapshot() for s in sections}
    else:
        msgs = [m for s in sections if (m := s.render_diff(self.baselines.get(s.id)))]
        self.baselines.update({s.id: s.snapshot() for s in sections})
    self.record(merge_same_role(msgs))
    return msgs

def limits(window):  return dict(auto=int(window * 0.9), hard=int(window * 0.95))

class LocalCompactor:
    async def compact(self, h, sections, model):
        hist = h.for_prompt() + [user("You are performing a CONTEXT CHECKPOINT COMPACTION ...")]
        while True:
            try: summary = await model.complete(hist, tools=[]); break
            except ContextWindowExceeded:
                if len(hist) <= 2: raise
                hist.pop(0)                                   # drop oldest, retry
        kept, budget = [], 20_000
        for m in reversed([i for i in h.items if is_real_user(i)]):
            t = approx_tokens(m.text)
            if budget <= 0: break
            kept.insert(0, m if t <= budget else truncate(m, budget)); budget -= t
        h.replace([])                                          # baselines -> None
        ctx = h.apply_context(sections)                        # full reinjection
        h.items = ctx + kept + [user(SUMMARY_PREFIX + "\n" + summary)]

async def maybe_compact(h, phase, needs_follow_up, window, compactor):
    lim = limits(window)
    used = h.estimated_tokens()
    if phase == "pre" and used >= lim["auto"]: await compactor.compact(h, ...)
    if phase == "mid" and needs_follow_up and used >= lim["auto"]: await compactor.compact(h, ...)
```

### Acceptance tests

1. **Normalize.** `[call c1]` gives `[call c1, out c1 "aborted"]`. `[out c9]` gives `[]`. Calls in
   the middle get outputs inserted *immediately after* them.
2. **Truncation.** Recording a 50 KB tool output keeps at most 10 KB plus a marker in `items`. The
   rollout writer (stub) receives the full 50 KB.
3. **Context diff.** First `apply_context` emits 3 messages. Calling it again with no changes emits
   0. Changing cwd emits exactly 1 message, which contains only the environment section.
4. **Token estimate.** After `update_usage(1000)` and recording 4000 bytes, the estimate is
   `~2000`.
5. **Compaction shape.** After compaction the history is
   `[context..., kept user msgs..., summary]`, with no function calls, outputs, or assistant
   messages, and the kept user messages total 20k tokens or less.
6. **Overflow during compaction.** The fake model raises `ContextWindowExceeded` until fewer than
   5 items remain. Compaction succeeds and the oldest items are the ones dropped.
7. **Baselines reset.** After compaction, `apply_context` emits full context again. Tests 3 and 7
   together prevent the "lost AGENTS.md after compaction" bug.
8. **Mid-turn only when continuing.** With `needs_follow_up=False` and usage over the limit, no
   compaction happens in the mid phase.

---

## Interview questions

1. **How does Codex know how full the context window is without a local tokenizer?** It takes the
   server-reported `total_tokens` from the last completed response as ground truth and remembers
   which history index it covers. Items appended since then are estimated with a byte heuristic
   (about 4 bytes/token) plus special cases for images, audio, and encrypted reasoning. If the
   server did not include past reasoning in its count, the reasoning items are estimated and
   added. This is accurate where it matters (the bulk of the context) and conservative for the
   tail, and it works with encrypted items that cannot be tokenized locally.

2. **Walk through local compaction end to end.** Clone the history, append the summarization
   prompt as a user message, and run a tool-less sampling request on a fresh client session. If it
   overflows, drop the oldest item and retry, and use the normal retry policy for other errors.
   Take the last assistant message as the summary and prefix it with a handoff preamble. Build the
   new history from pinned items, up to 20k tokens of the most recent real user messages, and the
   summary. Re-render the full initial context for the new window and insert it before the last
   user message. Atomically replace the history, persist a `Compacted` rollout item containing the
   replacement history, and recompute token usage.

3. **Why are tool outputs and assistant messages dropped while user messages are kept?** User
   messages carry intent and constraints that are expensive to lose and cheap to keep. Tool outputs
   are the largest items and can usually be recreated by re-running a command. The summary is meant
   to capture conclusions drawn from them. Keeping raw assistant reasoning would also duplicate the
   summary. The 20k cap stops a long-running thread with many user messages from producing a
   compacted history that is itself near the limit.

4. **What is the difference between local and remote compaction, and when would you choose
   each?** Local compaction asks the model to write a prose summary. It is portable, inspectable,
   and model-agnostic, but lossy and limited by what prose can express. Remote v2 sends history
   plus a sentinel item and gets back one encrypted, model-native checkpoint. It can be denser and
   higher fidelity, and the server is optimized for it, but it is opaque, provider-specific, and
   tied to a compaction-compatibility hash, so model switches can force re-compaction. Use remote
   when it is supported and you stay within one model family. Use local for third-party providers
   or when auditability matters.

5. **Why is context injected as diffs rather than as a re-rendered system prompt?** Prompt caching
   is prefix-based. If cwd or permissions are interpolated into the system prompt, every change
   invalidates the cache for the whole conversation. Codex writes the full context once per window
   and later appends only changed sections, with explicit "replaces previous" wording, so the
   prefix stays byte-identical and the model still learns about the change. Baselines are persisted
   in the rollout so resume can keep diffing instead of re-injecting.

6. **What invariants does history normalization enforce, and why does it happen at projection
   time?** Every function or custom tool call must have an output, every paired output must have a
   call, and unsupported media must be removed. Otherwise the Responses API rejects the request.
   These states arise naturally (mid-stream crash, interrupt, compaction trimming), so repairing a
   copy at request time keeps the stored history truthful while guaranteeing a valid request. Debug
   builds panic on cases that should never happen, so real bugs are not masked.

7. **Why does compaction trigger at 90% and not at 100%?** The compaction call itself needs room:
   it sends the full history plus a prompt and needs output tokens. The next sampling request may
   also add a large tool output before the next check, and the token count is partly estimated.
   90% (and a 95% hard cap of "usable" window) leaves margin for all of these. Too low wastes
   context and compacts too often, losing detail and cache. Too high risks failed compactions and
   hard overflow errors.

8. **What happens when the user switches to a model with a smaller context window mid-thread?**
   Before the next turn records input, `maybe_run_previous_model_inline_compact` checks whether the
   current usage exceeds the new model's limits. If so, it compacts using the **previous** model,
   which can still read the current window, and installs the new model's initial context as the
   replacement. It does the same when the compaction-compatibility hash changes, because an opaque
   checkpoint may be unreadable by the new model.

9. **(System design) Design memory for an agent that runs for days on one task.** Combine (a)
   rolling compaction with structured summaries (progress, decisions, open TODOs, key file paths),
   (b) externalized state the agent can re-read, such as plan files, notes, and a scratchpad
   (Codex's token-budget "new window" mode assumes this), (c) retrieval over the full rollout or
   archived tool outputs for details the summary dropped, and (d) pinned user constraints that
   always survive. Keep compaction deterministic and testable: fixed retention budgets and
   checkpoint items persisted for resume. Measure summary quality offline by replaying rollouts and
   checking whether the agent repeats work after compaction.

10. **(System design) How would you make compaction cheaper and less disruptive at scale?** Run it
    speculatively in the background once usage crosses a lower threshold (Codex's async compaction)
    and adopt the result at a safe checkpoint only if history has not been rewritten. Use a cheaper
    or faster model for summarization when quality allows. Prune obviously stale tool outputs first
    without a model call (opencode's approach). Keep the retained prefix stable after compaction so
    the next requests hit cache. Cap compaction retries for optional post-turn compaction so users
    are not blocked.

11. **How does Codex make sure AGENTS.md or permission changes are not lost after compaction?**
    Installing compacted history resets the context baseline (`reference_context_item` and
    `world_state_baseline`). Compaction renders the full world state for the replacement window
    (`build_world_state_for_step(new_window=true)` and `assemble_initial_context`) and splices it
    into the new history. Subsequent turns diff against this new baseline, and the baseline is
    persisted with the `Compacted` item so resume sees the same state.

12. **Why does local compaction drop the *oldest* item on overflow?** The oldest items are usually
    the least relevant to the current state, and the most recent ones (latest tool outputs, latest
    user requests) are what the summary must capture. Dropping from the front degrades gracefully,
    and the source comment frames it as keeping recent messages intact. The trade-off is that early
    context that matters (an original requirement buried in turn 1) can be lost, which is partly
    mitigated by retaining user messages verbatim in the compacted history.

---

## Exercises in this repo

1. **Normalization tests.** Run
   `cargo test -p codex-core context_manager::history::tests::normalize -- --nocapture` and read
   `core/src/context_manager/history_tests.rs:3182` (`normalize_mixed_inserts_and_removals`).
   Predict the exact output vector before reading the assertion. Then read `:3456` and explain why
   the same scenario panics in debug builds for custom tool calls.

2. **Compaction shape.** Run `cargo test -p codex-core compact::tests -- --nocapture` and study
   `core/src/compact_tests.rs:564` (`build_token_limited_compacted_history_truncates_overlong_user_messages`).
   Change `COMPACT_USER_MESSAGE_MAX_TOKENS` (`compact.rs:73`) to `100` locally, predict which tests
   break, run them, and revert.

3. **End-to-end compaction with a mock server.** Read `core/tests/suite/compact.rs:539`
   (`summarize_context_three_requests_and_instructions`). List the three requests it expects and
   what each body must contain (summarization prompt, summary prefix, retained user message). Run
   `cargo test -p codex-core --test all suite::compact::summarize_context_three_requests -- --nocapture`.

4. **Trace the thresholds.** In `core/src/session/turn.rs` the `trace!` at `~810` already logs
   `auto_compact_scope_tokens`, `token_limit_reached`, and so on. Run any compaction suite test with
   `RUST_LOG=codex_core::session::turn=trace` and find the line where `token_limit_reached=true`.
   Compute by hand `context_window * 9 / 10` for the model used in the test and check that it
   matches.

5. **Context diffing.** Run `cargo test -p codex-core --test all suite::prompt_caching -- --nocapture`
   and read `send_user_turn_with_no_changes_does_not_send_environment_context` (`prompt_caching.rs:885`)
   and `send_user_turn_with_changes_sends_environment_context` (`:1021`). Then find the
   `WorldStateSection` implementation that produces `<environment_context>` (in
   `core/src/context/world_state/environment.rs`) and identify its `render_diff` early-return for
   the unchanged case.

> **Skipped/abridged:** audio-specific compaction (`compact_audio.rs`), Guardian reviewer history
> budgeting, retained-context and realtime carryover, image budget handling in remote compaction,
> and rollback (`drop_last_n_user_turns`, which exists only for legacy replay).
