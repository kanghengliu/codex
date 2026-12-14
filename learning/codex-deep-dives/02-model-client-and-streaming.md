# 02: Model Client & Streaming: Responses API, SSE/WebSocket, Retries, Reasoning, Caching

> Source snapshot: branch `learning-path`, commit `35f04c93ba`. Paths are relative to
> `codex-rs/`. Line numbers are from this snapshot.
>
> Scope: everything between "the turn loop has a `Prompt`" and "the turn loop receives a stream of
> typed `ResponseEvent`s". That covers request construction, transport choice (WebSocket vs.
> HTTP+SSE), incremental `previous_response_id` continuation, SSE parsing, error classification,
> retries/backoff/fallback, reasoning items, and prompt-cache hints. Auth/token refresh is only
> sketched.

---

## TL;DR

- **Two layers, two lifetimes.** `ModelClient` lives for the whole session and holds auth,
  provider, transport fallback state, and the cached websocket. `ModelClientSession` is created
  per turn and holds the websocket connection, the last request/response (used for incremental
  continuation), and the `x-codex-turn-state` sticky-routing token. That token must be replayed
  within one turn and must never cross turns.
- **Stateless by default.** Every request has `store: false` and carries the full normalized
  history in `input`. The only server-side state is used **opportunistically over WebSocket**:
  if the new request's `input` is an exact extension of the previous request plus that response's
  output, Codex sends only the delta with `previous_response_id`. Any mismatch falls back to
  sending the full request.
- **One canonical event enum.** SSE (`codex-api/src/sse/responses.rs`) and WebSocket frames are
  both mapped to `ResponseEvent` (`Created`, `OutputItemAdded/Done`, `OutputTextDelta`,
  `Reasoning*Delta`, `Completed{usage, end_turn}`, `RateLimits`, ...) and delivered through a
  bounded mpsc (capacity 1600), with a 300 s idle timeout per chunk by default.
- **Retries are classified by error type, not by string matching.** `CodexErr::retry_policy`
  maps every error to `Never | ServerDirected | Backoff | FallBackToHttp`. The stream-level retry
  (`responses_retry.rs`) allows `stream_max_retries` (default 5) with 200 ms·2ⁿ ±10% jitter or the
  server's `Retry-After`. Below that, the HTTP layer retries the request itself (5xx/transport,
  default 4, **not** 429).
- **Reasoning and caching are first-class.** Requests always ask for
  `include: ["reasoning.encrypted_content"]` so encrypted chain-of-thought can be replayed
  statelessly in later requests. `prompt_cache_key` defaults to the session/thread id, and the
  prompt layout is kept append-only (instructions, tools, and the initial context are stable, and
  changes are sent as diffs) so the provider's prefix cache keeps hitting.

---

## Mental model

### Layers

```mermaid
flowchart TB
    subgraph core["codex-core"]
        T["run_sampling_request (turn.rs:2257)<br/>retry loop + handle_response_stream_error"]
        P["build_prompt (turn.rs:2192)<br/>Prompt{input, tools, base_instructions, output_schema}"]
        S["ModelClientSession (client.rs:405)<br/>turn-scoped: ws conn, last_request, turn_state"]
        C["ModelClient (client.rs:372)<br/>session-scoped: provider, auth, ws fallback, cache key"]
        R["build_responses_request (client.rs:1318)<br/>store=false, stream=true, include=[reasoning.encrypted_content]"]
    end
    subgraph api["codex-api"]
        WS["responses_websocket.rs<br/>response.create frames"]
        HTTP["endpoint/responses.rs<br/>POST /responses"]
        SSE["sse/responses.rs<br/>spawn_response_stream / process_sse"]
        ERR["sse/responses_error.rs + error.rs<br/>classify failures"]
    end
    subgraph client["codex-client"]
        TR["HttpTransport + RetryPolicy<br/>(request-level retries, 5xx/transport)"]
    end
    T --> P --> S
    S --> C --> R
    S -- "websocket enabled & healthy" --> WS
    S -- "fallback / disabled" --> HTTP --> TR
    HTTP --> SSE
    WS --> SSE2["ws frame -> ResponseEvent"]
    SSE --> EV["mpsc<ResponseEvent> (cap 1600)"]
    SSE2 --> EV
    ERR -.-> SSE
    EV --> T
```

### Wire-level sequence for one sampling step (HTTP+SSE)

```mermaid
sequenceDiagram
    participant RT as try_run_sampling_request
    participant MS as ModelClientSession
    participant API as Responses API
    RT->>MS: open_model_response(prompt, model, effort, summary, tier)
    MS->>API: POST /v1/responses {model, input:[...full history...], tools, store:false, stream:true, include:[reasoning.encrypted_content], prompt_cache_key}
    API-->>MS: 200 + headers (x-codex-turn-state, OpenAI-Model, rate limits, X-Reasoning-Included)
    MS-->>RT: ServerModel / RateLimits / ServerReasoningIncluded (from headers)
    API-->>RT: event: response.created {id}
    API-->>RT: response.output_item.added {reasoning}
    API-->>RT: response.reasoning_summary_text.delta*  -> ReasoningSummaryDelta
    API-->>RT: response.output_item.done {reasoning, encrypted_content}
    API-->>RT: response.output_item.added {function_call}
    API-->>RT: response.output_item.done {function_call, call_id, arguments}
    API-->>RT: response.completed {usage, end_turn}
    Note over RT: tools drained, outputs recorded, next request appends<br/>[reasoning, function_call, function_call_output]
```

---

## Code walkthrough

### 1. `ModelClient` vs. `ModelClientSession`

The module doc comment at `core/src/client.rs:1-26` is worth reading in full. The key parts:

```rust
//! `ModelClient` is intended to live for the lifetime of a Codex session and holds the stable
//! configuration and state needed to talk to a provider (auth, provider selection, conversation id,
//! and transport fallback state).
//! ...
//! A [`ModelClientSession`] is created per turn and is used to stream one or more Responses API
//! requests during that turn. It caches a Responses WebSocket connection (opened lazily) and stores
//! per-turn state such as the `x-codex-turn-state` token used for sticky routing.
//!
//! WebSocket prewarm is a v2-only `response.create` with `generate=false`; it waits for completion
//! so the next request can reuse the same connection and `previous_response_id`.
```

`ModelClientSession` (`client.rs:405`):

```rust
pub struct ModelClientSession {
    client: ModelClient,
    websocket_session: WebsocketSession,
    /// Startup keeps the generation it checked out. Only a real request can adopt a newer one.
    websocket_generation: u64,
    /// Turn state for sticky routing.
    /// ... we receive it at turn start, keep sending it unchanged between turn requests (e.g.,
    /// for retries, incremental appends, or continuation requests), and must not send it between
    /// different turns.
    turn_state: Arc<OnceLock<String>>,
}
```

Why split the two? **Routing affinity is per turn, connection reuse is per session.** The backend
can pin a turn to a specific inference cluster (warm KV cache) with `x-codex-turn-state`. Sending
that token into the next turn would pin unrelated work to a possibly overloaded node. The
expensive websocket connection, however, should outlive turns. `Drop for ModelClientSession`
(`client.rs:1838`) hands the websocket back to the `ModelClient` cache:

```rust
impl Drop for ModelClientSession {
    fn drop(&mut self) {
        let mut state = self.client.websocket_state();
        if state.is_current(self.websocket_generation) {
            state.cached = std::mem::take(&mut self.websocket_session);
        }
    }
}
```

`new_session` (`client.rs:873`) takes the cache back out and resets it if the **auth owner**
changed (account switch), so one account's connection, routing, or continuation state never
leaks to another. The *generation* counter invalidates sessions that were checked out before an
HTTP fallback was activated.

In `run_turn`, one `ModelClientSession` is reused across all sampling steps and retries of a turn
(`turn.rs:269` and the comment at `turn.rs:566`: *"`ModelClientSession` is turn-scoped and caches
WebSocket + sticky routing state, so we reuse one instance across retries within this turn."*).

### 2. From `Prompt` to the request body

`Prompt` (`core/src/client_common.rs:26`):

```rust
pub struct Prompt {
    pub input: Vec<ResponseItem>,                 // normalized history snapshot
    pub(crate) tools: Arc<[ToolSpec]>,            // model-visible tools for this step
    pub(crate) parallel_tool_calls: bool,
    pub base_instructions: BaseInstructions,      // the big system prompt (models-manager/prompt.md)
    pub output_schema: Option<Value>,             // --output-schema / final JSON
    pub output_schema_strict: bool,
    pub(crate) prompt_cache_ttl: Option<crate::PromptCacheTtl>,
    pub(crate) cyber_access_program: Option<...>,
}
```

`build_responses_request` (`client.rs:1318`) does the wire conversion. Abridged, with notes:

```rust
let mut input = prompt.get_formatted_input_for_request(model_info);   // image detail normalization
...
if !prompt.base_instructions.text.is_empty() {
    // Base instructions become the FIRST INPUT ITEM (a contextual message with a
    // content-derived id), not the top-level `instructions` field.
    let mut instructions = ContextualUserFragment::into(BaseInstructionsFragment(prompt.base_instructions.text.clone()));
    instructions.set_id(Some(request_ids.id_by_content("msg", prompt.base_instructions.text.as_bytes())));
    prefix.push(instructions);
}
input.splice(0..0, prefix);
if !is_openai {
    for item in &mut input {
        // Third-party providers cannot decrypt OpenAI-encrypted payloads: strip them,
        // except reasoning/compaction items whose encrypted content IS the payload.
        if !matches!(item, ResponseItem::Reasoning { .. } | ResponseItem::Compaction { .. } | ResponseItem::ContextCompaction { .. }) {
            item.clear_encrypted_content();
        }
    }
}
let reasoning = self.build_reasoning(model_info, effort, summary);
let mut include = vec!["reasoning.encrypted_content".to_string()];
...
let request = ResponsesApiRequest {
    model: model_info.slug.clone(),
    input, tools, tool_choice: "auto".to_string(),
    parallel_tool_calls: prompt.parallel_tool_calls && !model_info.use_responses_lite,
    reasoning: Some(reasoning),
    store: false,                         // <- stateless / ZDR-compatible
    stream: true,
    stream_options, include, service_tier,
    prompt_cache_key: self.prompt_cache_key(responses_metadata),
    prompt_cache_options: prompt.prompt_cache_ttl.map(|ttl| codex_api::PromptCacheOptions { ttl }),
    text,                                 // verbosity + JSON schema
    client_metadata: Some(client_metadata),
    ..
};
```

Things to notice:

- **`ResponsesApiRequest` (`codex-api/src/common.rs:410`) has no `instructions` field.** Base
  instructions are sent as a message at position 0 with an id derived from a content hash. A
  stable first item with a stable id keeps the cache prefix byte-identical across requests and
  turns, and it lets compaction or history logic recognize the item.
- **Field order is intentional.** The struct comment says *"Keep routing fields first: serde
  serializes struct fields in declaration order, and gateways may inspect request bodies
  incrementally before potentially multi-megabyte input."* So `model`, `stream`, and
  `service_tier` come before `input`.
- **`ConfigurationUpdate` items** (reasoning-effort overrides recorded in history) are filtered
  out of the *request copy* when the model does not support them. Persisted history is not
  changed.
- **`build_reasoning`** (`client.rs:1295`) picks the effort (or the model default), requests
  reasoning summaries only if both provider and model support them, and sets
  `context: AllTurns` for "Responses Lite" models.

### 3. Transport selection

`open_model_response` (`client.rs:3016`):

```rust
match wire_api {
    WireApi::Responses => {
        if let Some(generation) = self.client.active_websocket_generation() {
            if self.websocket_generation != generation { self.websocket_session.reset(Some("other")); self.websocket_generation = generation; }
            match self.stream_responses_websocket(prompt, model_info, session_telemetry, sampling.clone(),
                                                  responses_metadata, /*warmup*/ false, request_trace, inference_trace).await? {
                WebsocketStreamOutcome::Stream(stream) => return Ok(*stream),
                WebsocketStreamOutcome::FallbackToHttp => {}
            }
        }
        ResponsesHttpExecutor::new(&self.client).stream_responses_http(&self.turn_state, None, ...).await
    }
}
```

`WireApi` (`model-provider-info/src/lib.rs:122`) has a single variant, `Responses`. The older Chat
Completions path is gone from this snapshot, so every provider, including OSS ones through
compatible servers, has to speak the Responses item model.

### 4. Incremental continuation over WebSocket (`previous_response_id`)

This is the most interview-relevant piece of the client. `get_incremental_items`
(`client.rs:1930`):

```rust
/// Checks whether the current request is an incremental extension of the previous request.
/// We only reuse an incremental input delta when non-input request fields are unchanged and
/// `input` extends or equals the previous known input. Server-returned output items
/// are treated as part of the baseline so we do not resend them.
fn get_incremental_items(&self, request: &ResponsesApiRequest, last_response: &LastResponse)
    -> Result<Vec<ResponseItem>, NonIncrementalReason> {
    let previous_request = self.websocket_session.last_request.as_ref().ok_or(NoPreviousRequest)?;
    if let Some(reason) = responses_request_properties_mismatch(previous_request, request) {
        return Err(RequestPropertyChanged { reason });          // model/tools/reasoning changed
    }
    let previous_items = previous_request.input.iter().chain(&last_response.items_added);
    let mut current_items = request.input.iter();
    for previous in previous_items {
        let Some(current) = current_items.next() else { return Err(InputShortened { .. }) };
        if !response_items_equal_ignoring_internal_metadata(previous, current) {
            return Err(InputMismatch { .. });                    // e.g. compaction rewrote history
        }
    }
    Ok(current_items.cloned().collect())                        // just the new suffix
}
```

Then at `client.rs:2734`:

```rust
let mut ws_payload = ResponseCreateWsRequest {
    previous_response_id,                                   // Some(id) only when incremental
    input: incremental_items.as_deref().unwrap_or(&request.input),
    generate: if warmup { Some(false) } else { None },      // prewarm: build cache, don't generate
    ..ResponseCreateWsRequest::from(request.as_ref())
};
```

The prefix check is the safety mechanism. The server resolves `previous_response_id` to
"previous input + previous output". If the client's view diverges, for example because
compaction replaced history, a steer changed ordering, the tools changed, or reasoning effort
changed, then sending a delta would make the server and client disagree about context. Codex
therefore only sends deltas when it can prove equality, and otherwise sends the full input. A
telemetry counter (`WEBSOCKET_CONTINUATION_COUNT_METRIC` with `mode`/`reason`) records which path
was taken.

**Prewarm.** `prewarm_websocket` (`client.rs:2926`) sends a `response.create` with
`generate=false` built from the initial context. The server ingests the prefix, so the KV cache
is warm, and returns a response id. The first real request in the turn then sends only `[user
message]` with `previous_response_id = warmup_id`. `RegularTask::run` consumes the prewarmed
session (`regular.rs`, `consume_startup_prewarm_for_regular_turn`).

### 5. HTTP + SSE parsing

`ResponsesClient::stream_request_with_observer` (`codex-api/src/endpoint/responses.rs`) encodes
the body, adds session headers (`x-client-request-id`, `session_id`, `x-openai-subagent`), optionally
zstd-compresses it, and posts through `EndpointSession` (which applies the HTTP-level
`RetryPolicy`). The response goes to `spawn_response_stream` (`codex-api/src/sse/responses.rs:41`):

```rust
pub fn spawn_response_stream(stream_response: StreamResponse, idle_timeout: Duration, ...,
                             turn_state: Option<Arc<OnceLock<String>>>) -> ResponseStream {
    let rate_limit_snapshots = parse_all_rate_limits(&stream_response.headers);
    ...
    if let Some(turn_state) = turn_state.as_ref()
        && let Some(header_value) = stream_response.headers.get(X_CODEX_TURN_STATE_HEADER)...
    { let _ = turn_state.set(header_value.to_string()); }     // OnceLock: first value wins for the turn
    let (tx_event, rx_event) = mpsc::channel::<Result<ResponseEvent, ApiError>>(1600);
    tokio::spawn(async move {
        // Header-derived events are emitted first, before any SSE body event.
        if let Some(model) = server_model { let _ = tx_event.send(Ok(ResponseEvent::ServerModel(model))).await; }
        for snapshot in rate_limit_snapshots { let _ = tx_event.send(Ok(ResponseEvent::RateLimits(snapshot))).await; }
        ...
        process_sse_with_treatment(stream_response.bytes, tx_event, idle_timeout, telemetry, ...).await;
    });
    ResponseStream { rx_event, upstream_request_id, .. }
}
```

`process_sse_with_treatment` (`sse/responses.rs:622`) is the read loop:

```rust
loop {
    let response = tokio::select! {
        biased;
        _ = tx_event.closed() => return,                       // consumer dropped -> stop reading
        response = timeout(idle_timeout, stream.next()) => response,
    };
    let sse = match response {
        Ok(Some(Ok(sse))) => sse,
        Ok(Some(Err(e))) => { send(Err(ApiError::Stream(e.to_string()))); return; }
        Ok(None) => { send(Err(ApiError::Stream("stream closed before response.completed".into()))); return; }
        Err(_)   => { send(Err(ApiError::Stream("idle timeout waiting for SSE".into()))); return; }
    };
    let event: ResponsesStreamEvent = match serde_json::from_str(&sse.data) {
        Ok(event) => event,
        Err(e) => { debug!(...); continue; }                    // tolerate unknown/garbled events
    };
    ... process_responses_event(event) ...
}
```

`process_responses_event` (`sse/responses.rs:414`) is the type mapping:

| SSE `type` | `ResponseEvent` |
|---|---|
| `response.created` | `Created { response_id }` |
| `response.output_item.added` / `.done` | `OutputItemAdded(item)` / `OutputItemDone(item)` |
| `response.output_text.delta` | `OutputTextDelta(String)` |
| `response.custom_tool_call_input.delta` | `ToolCallInputDelta` (streams `apply_patch` input) |
| `response.reasoning_summary_text.delta` / `.done` | `ReasoningSummaryDelta` / `ReasoningSummaryDone` |
| `response.reasoning_text.delta` | `ReasoningContentDelta` (raw CoT, when enabled) |
| `response.completed` / `response.incomplete` | `Completed { response_id, token_usage, end_turn, .. }` or `Err(ResponseIncomplete)`. `incomplete` with reason `content_filter` maps to `Err(ContentFilter)` |
| `response.failed`, `error` | `Err(ApiError::...)` via `parse_failed_response` / `parse_error_event` |
| `response.in_progress`, `*.done` part events, `function_call_arguments.delta` | ignored |

Three design points:

1. **Every event carries a full item at `.done`.** Codex never reassembles function-call
   arguments from deltas. It waits for `output_item.done` and takes the complete JSON. Deltas are
   UI-only, and the code never persists them (doc 04).
2. **The channel is bounded at 1600** and `tx_event.closed()` is polled with priority. If the
   turn is cancelled and drops the receiver, the reader stops pulling bytes on its next
   iteration, which closes the HTTP stream.
3. **The idle timeout is per chunk, not per request.** Long reasoning responses are fine as long
   as the server sends something (deltas or keepalives) every `stream_idle_timeout_ms`
   (default 300 000 ms, `model-provider-info/src/lib.rs:75`).

### 6. Error classification

`codex-api/src/error.rs` maps provider error codes to typed errors, for example:

```rust
("context_length_exceeded", None | Some(StatusCode::BAD_REQUEST)) => Some(ApiError::ContextWindowExceeded),
("api_key_spend_limit_exceeded", ...) => Some(ApiError::SpendLimitExceeded(SpendLimitScope::ApiKey)),
("content_policy_violation", ...) => Some(ApiError::ContentPolicyViolation { .. }),
```

`parse_failed_response` (`codex-api/src/sse/responses_error.rs`) handles `response.failed`:
`server_is_overloaded` maps to `ServerOverloaded{retry_after}`, and `rate_limit_exceeded` maps to
`RateLimitExceeded{retry_after}`. The retry-after value comes either from a header or from parsing
*"try again in 1.5s"* out of the message with a regex (`try_parse_retry_delay`). Anything else
with a message becomes `Retryable`.

`api_bridge.rs` converts `ApiError` into `CodexErr`. Each `CodexErr` then gets a **retry policy**
(`protocol/src/error.rs:~531`):

```rust
fn retry_policy(&self) -> RetryPolicy {
    match self.details() {
        // Terminal: retrying cannot help, or would double-charge / re-violate policy.
        TurnAborted | Interrupted | Fatal(_) | InvalidRequest(_) | ContextWindowExceeded
        | UsageLimitReached(_) | QuotaExceeded | ContentPolicyViolation{..} | ResponseIncomplete(_)
        | UsageAccountingFailed(_) | ... => RetryPolicy::Never,
        // Server says when: obey Retry-After exactly.
        ServerOverloaded | PolicyCapacityUnavailable | RetryLimit(_) => RetryPolicy::ServerDirected,
        // Message too big for a WS frame: switch transport.
        WebsocketMessageTooLarge => RetryPolicy::FallBackToHttp,
        // Transient: exponential backoff (or server advice if present).
        Stream(..) | ContentFilter | RateLimitExceeded(_) | Timeout | RequestTimeout
        | UnexpectedStatus(_) | ResponseStreamFailed(_) | ConnectionFailed(_)
        | InternalServerError | Io(_) | Json(_) | ... => RetryPolicy::Backoff,
    }
}

pub fn retry_delay(&self, retry_count: u64) -> Option<Duration> {
    match self.retry_policy() {
        RetryPolicy::Never => None,
        RetryPolicy::ServerDirected => self.server_retry_delay(),
        RetryPolicy::Backoff | RetryPolicy::FallBackToHttp =>
            Some(self.server_retry_delay().unwrap_or_else(|| backoff(retry_count))),
    }
}
```

`backoff` (`async-utils/src/backoff.rs:12`): `200ms × 2^(attempt-1) × U(0.9, 1.1)`.

`ContextWindowExceeded` is **not retryable** at this layer. It propagates to `run_turn`, which
compacts in specific cases (for example the Guardian budget path at `turn.rs:~1020`) or surfaces
an error. `run_sampling_request` first calls `sess.set_total_tokens_full(...)`, so the UI shows
100% context usage and the *next* turn's pre-sampling compaction triggers.

### 7. The stream retry loop

`handle_response_stream_error` (`core/src/responses_retry.rs`) is called from
`run_sampling_request` (`turn.rs:2506`) and from the compaction paths. Its decision order:

```rust
// 0. Content filter: record model-specific guidance into history BEFORE retrying,
//    so the retried request is different and has a chance to pass.
if Sampling && ContentFilter { sess.record_conversation_items(.., ContentFilterGuidance { .. }) }

// 1. Terminal? -> give up.
let Some(delay) = err.retry_delay(retry_count) else { return Err(err) };

// 2. Feature UnboundedConnectionRetries: pure connectivity loss waits forever with
//    5s -> 60s capped exponential delay, telling the UI "Reconnecting... waiting for network".
if enabled && ConnectionFailed && !post_turn && !internal { sleep(delay); delay = min(2*delay, 60s); return Ok(()) }

// 3. Out of budget on WebSocket, or the error requires HTTP: switch transport (5-minute cooldown,
//    or longer if Retry-After says so), and reset the retry counter.
let switched = (requires_http_fallback || retries >= max_retries) && client_session.try_switch_fallback_transport(..);
if switched || requires_http_fallback { retry_state.retries = 0; return Ok(()) }

// 4. Normal retry: emit StreamError "Reconnecting... n/max" (quiet for fast first WS retry),
//    sleep until Retry-After deadline or now+backoff.
if retries < max_retries { ...; sleep_until(retry_at).await; return Ok(()) }

// 5. Exhausted: remember server advice for the UI (ExhaustedResponseRetry), propagate.
Err(err)
```

`max_retries` is `provider.stream_max_retries()` (default **5**, hard cap 100;
`model-provider-info/src/lib.rs:76-82`). For optional **post-turn remote compaction** it is
lowered to 2 (`MAX_POST_TURN_REMOTE_COMPACTION_RETRIES`), because that work is optional and should
not keep the user waiting.

The caller wraps this in `.or_cancel(&preempt).or_cancel(&cancellation_token)`, so a backoff sleep
is interruptible by Ctrl-C or by a steer. A preempted retry returns `needs_follow_up: true` with an
empty message, and the turn loop picks up the steer instead (`turn.rs:2516-2533`).

**Two retry layers:**

| Layer | Where | Retries | Budget |
|---|---|---|---|
| HTTP request (connect, status before body) | `codex-client/src/retry.rs` via `ApiRetryConfig` (`model-provider-info/src/lib.rs:514`) | 5xx, transport errors. **Not 429** (`retry_429: false`) | `request_max_retries` default 4, base 200 ms |
| Stream (anything after the request is accepted, plus classified API errors) | `core/src/responses_retry.rs` | Per `retry_policy()` | `stream_max_retries` default 5 |

Why not retry 429 at the HTTP layer? A 429 usually carries `Retry-After` or a usage-limit payload
that must reach the user (`UsageLimitReached` updates the rate-limit snapshot, `turn.rs:2463`).
Silent retries below would hide that and burn quota.

### 8. Interpreting events in the turn

Doc 01 covers the `select!` loop in `try_run_sampling_request`. Model-client-specific details:

- **`Completed { token_usage, end_turn }`** leads to `record_token_usage_info` (updates
  `ContextManager.token_info`, used by compaction thresholds in doc 03), and later
  `send_token_count_event`. The event is emitted after tools drain, so the UI does not show
  progress while a tool such as `request_user_input` is intentionally paused.
- **`ServerReasoningIncluded(true)`** (from the `X-Reasoning-Included` header) tells the token
  estimator that the server's `input_tokens` already includes past reasoning, so the client should
  not add its own estimate for encrypted reasoning items (`history.rs:1393`,
  `get_total_token_usage`).
- **`RateLimits(snapshot)`** is parsed from `x-codex-*` rate-limit headers before the body. It
  drives the "you've used X% of your 5h limit" UI.
- **Resampling.** `crate::guardian::ResponseResampling` can reject a finished response and
  re-issue a modified prompt within the same step (`retry_prompt` at `turn.rs:~4015`). The usage
  of the discarded attempt is still recorded as `SpendingOnly`.

### 9. Reasoning items

Responses API reasoning models emit `ResponseItem::Reasoning { summary, encrypted_content, .. }`.
With `store: false` the server keeps nothing, so to let the model "remember" its earlier reasoning
in a multi-step turn, the client must **send the encrypted blob back**. That is why `include`
always contains `"reasoning.encrypted_content"`. These items are:

- recorded in history like any other output item,
- replayed in later requests (OpenAI providers only, since others cannot decrypt them),
- counted specially in token estimates (`estimate_reasoning_length` in `history.rs:1535`:
  `encoded_len * 3/4 - 650`, roughly base64 decode minus envelope),
- shown to users only as **summaries** (`ReasoningSummaryDelta` events). Raw `reasoning_text`
  deltas are shown only when configured.

### 10. Prompt caching hints

OpenAI prompt caching is automatic and **prefix-based**. Codex helps it in four ways:

1. **`prompt_cache_key`** (`client.rs:837-859`). By default it is the session/thread id
   (`PromptCacheKey::SessionDerived`). Internal sub-sessions use `"{source}:{parent_thread_id}"`
   so they share the parent's cache shard. It can be overridden or omitted. This routes all
   requests of a conversation to the same cache.
2. **A stable prefix.** Base instructions are item 0 with a content-hashed id. Tools are
   serialized deterministically. The initial context (permissions, AGENTS.md, environment) is
   written **once** per context window, and later changes are appended as *diffs* instead of
   rewriting the prefix (doc 03). The test suite `core/tests/suite/prompt_caching.rs` asserts
   this, for example `prefixes_context_and_instructions_once_and_consistently_across_requests`
   and `per_turn_overrides_keep_cached_prefix_and_key_constant`.
3. **`prompt_cache_options.ttl`** (`PromptCacheTtl`) for hosts that want longer cache lifetime.
4. **WebSocket incremental continuation and prewarm.** The server keeps the KV state for the
   previous response on the same connection or node (sticky via `x-codex-turn-state`), so only
   the delta needs prefill.

---

## Design decisions & trade-offs

### Stateless full history (`store:false`) vs. server state (`previous_response_id`)

| | Full history every request (Codex default) | `previous_response_id` (server-side state) |
|---|---|---|
| Privacy / ZDR | Nothing retained server-side | Requires `store: true` or a live connection-scoped cache |
| Portability | Works with any Responses-compatible provider | Provider-specific |
| Client-side history edits (compaction, rollback, normalization, image stripping) | Trivial: just send the new list | Break the chain, so a full resend is needed anyway |
| Retries | Idempotent: resend the same body | Must track which id is valid |
| Bandwidth / latency | Payload grows linearly, reprefill unless cached | Small deltas |

Codex combines the two. The **source of truth is the client's `ContextManager`**, which makes
compaction, resume, fork, and rollback simple. The server-state optimization is applied only when
a strict prefix-equality proof succeeds, on a websocket, within a sticky route. If the proof
fails, the cost is a full resend, never a correctness bug. This is the main design takeaway to
mention in an interview.

Other agents:
- **Claude Code** uses the Anthropic Messages API, which is stateless. The full conversation is
  sent every time, and caching is explicit via `cache_control` breakpoints on the system prompt,
  tools, and recent messages.
- **opencode** uses the Vercel AI SDK `streamText` over many providers, sends full history, and
  adds provider-specific cache hints (for example Anthropic cache control).
- **Aider** goes through LiteLLM with full history and optional Anthropic caching. Edits are
  parsed out of text instead of tool calls.

Codex is unusual in having a websocket transport with server-side incremental continuation.

### WebSocket vs. HTTP SSE

A WebSocket saves TLS and HTTP setup per step, which matters with 20+ tool round trips per turn.
It allows `generate=false` prewarm and incremental deltas. HTTP is the universal fallback: some
networks or proxies break websockets, and large frames fail (`WebsocketMessageTooLarge`). Fallback
is **sticky for a cooldown** (5 minutes, `WEBSOCKET_FALLBACK_COOLDOWN`, `client.rs:191`) so a bad
network does not cause a websocket attempt on every request. It is bounded by a *generation*
counter so stale sessions cannot re-enable websockets.

### Typed retry policy

Centralizing "is this retryable?" in `CodexErr::retry_policy` keeps the stream loop, local
compaction, and remote compaction consistent, and makes the decision testable per variant. The
`Never` list is the important part: retrying `ContextWindowExceeded` would loop forever, retrying
`ResponseIncomplete` would double-bill, and retrying `ContentPolicyViolation` would re-send flagged
content.

### What breaks if you change...

| Change | Consequence |
|---|---|
| Send the turn-state token across turns | Sticky routing pins new turns to old nodes. This violates the documented client/server contract (`client.rs:395-404`) |
| Send deltas without the prefix-equality check | After compaction or a steer reorder, the server context silently diverges from the client's, so the model sees stale or duplicate history |
| Drop `include: reasoning.encrypted_content` | Reasoning models lose their chain of thought between steps, which hurts multi-step quality and cache efficiency |
| Retry 429 at the HTTP layer | Usage-limit errors are hidden and quota is burned. Server-directed delays are ignored |
| Raise the SSE idle timeout to infinity | A dead TCP connection hangs a turn forever. Lowering it too far kills long silent reasoning phases |
| Make the event channel unbounded | A slow consumer leads to unbounded memory. Bounded with `closed()` priority gives backpressure and prompt cancellation |

---

## Failure modes & edge cases handled

1. **The stream closes before `response.completed`.** `ApiError::Stream("stream closed before
   response.completed")` is classified `Backoff` and retried with the full request. The partial
   items from the failed attempt were already recorded (calls are recorded at `OutputItemDone`).
   Normalization handles call/output pairing, and sampling restarts from the updated history.
2. **Idle timeout** (no SSE chunk for 300 s). Stream error, then retry.
3. **429 / server overloaded.** `ServerDirected` sleeps until `Retry-After`. A long first wait
   emits a `StreamError` "Reconnecting... 1/5" so the user knows why (`should_report_first_websocket_retry`).
4. **Usage limit or spend limit.** `Never`. The rate-limit snapshot is updated and the error is
   surfaced with "Try again at <UTC time>" (`terminal_error_event` in `responses_retry.rs`).
5. **WebSocket frame too large** gets `FallBackToHttp`, an immediate transport switch, and the
   retry counter is reset.
6. **Network loss** (with the `UnboundedConnectionRetries` feature) waits indefinitely, from 5 s
   to a 60 s cap, without consuming the retry budget (`stream_no_completed.rs:111` tests this).
7. **401 Unauthorized.** `stream_responses_http` runs auth recovery (token refresh, then provider
   auth recovery) once and retries, via `PendingUnauthorizedRetry` / `handle_unauthorized`
   (`client.rs:~2420-2445`). The UI gets `AuthRecoveryStarted/Completed` events.
8. **Content filter.** Guidance is recorded into history, then the request is retried, so the
   next attempt differs.
9. **`response.incomplete`** (for example max output tokens). `ResponseIncomplete` is terminal.
   Partial usage is recorded (`record_incomplete_response_usage`) so billing and context counters
   stay correct.
10. **Account switch mid-session.** `new_session` detects that the auth owner changed and resets
    the websocket, continuation, and routing state.
11. **A steer during a retry backoff.** The sleep is `or_cancel(&preempt)`, so it returns early
    with `needs_follow_up: true` and the steer is processed.
12. **Unknown SSE event types or malformed JSON.** Logged and skipped (`continue`), so new server
    events do not break old clients.

---

## Replicate it: a Responses client in ~300 lines of TypeScript

### Interfaces

```ts
// events.ts
export type ResponseEvent =
  | { type: "created"; responseId?: string }
  | { type: "item_added"; item: ResponseItem }
  | { type: "item_done"; item: ResponseItem }
  | { type: "text_delta"; delta: string }
  | { type: "reasoning_summary_delta"; delta: string; index: number }
  | { type: "completed"; responseId: string; usage?: TokenUsage; endTurn?: boolean }
  | { type: "rate_limits"; snapshot: RateLimits };

export type RetryPolicy = "never" | "server_directed" | "backoff";
export class ModelError extends Error {
  constructor(public kind: "stream" | "timeout" | "rate_limited" | "overloaded" | "context_window"
              | "usage_limit" | "invalid_request" | "auth" | "content_filter",
              public retryAfterMs?: number) { super(kind); }
  policy(): RetryPolicy { /* table like CodexErr::retry_policy */ }
}

// client.ts
export interface Prompt { input: ResponseItem[]; tools: ToolSpec[]; instructions: string; outputSchema?: object }
export class ModelClient {                                // session-scoped
  constructor(cfg: { baseUrl: string; apiKey: string; model: string; cacheKey: string;
                     idleTimeoutMs?: number; streamMaxRetries?: number }) {}
  newTurn(): TurnClient                                   // turn-scoped (sticky token, last request)
}
export class TurnClient {
  stream(p: Prompt, signal: AbortSignal): AsyncIterable<ResponseEvent>   // one attempt
}
export async function* sampleWithRetry(tc: TurnClient, buildPrompt: () => Prompt, signal: AbortSignal,
                                       onRetry: (n: number, max: number, err: ModelError) => void)
  : AsyncIterable<ResponseEvent>
```

### Key pseudocode

```ts
function buildBody(p: Prompt, cfg): object {
  return {
    model: cfg.model, stream: true, store: false,
    input: [{ type: "message", role: "developer", id: hashId(p.instructions),
              content: [{ type: "input_text", text: p.instructions }] }, ...p.input],
    tools: p.tools, tool_choice: "auto", parallel_tool_calls: true,
    reasoning: { effort: cfg.effort, summary: "auto" },
    include: ["reasoning.encrypted_content"],
    prompt_cache_key: cfg.cacheKey,
    ...(p.outputSchema && { text: { format: { type: "json_schema", strict: true, schema: p.outputSchema } } }),
  };
}

async function* parseSSE(body: ReadableStream<Uint8Array>, idleMs: number) {
  const reader = body.pipeThrough(new TextDecoderStream()).getReader();
  let buf = "";
  while (true) {
    const chunk = await withTimeout(reader.read(), idleMs, () => new ModelError("timeout"));
    if (chunk.done) throw new ModelError("stream");        // closed before response.completed
    buf += chunk.value;
    for (const frame of splitFrames(buf)) {                // split on "\n\n"; keep remainder
      const data = frame.data; let ev: any;
      try { ev = JSON.parse(data); } catch { continue; }   // tolerate garbage
      const mapped = mapEvent(ev);                          // table from section 5
      if (mapped) yield mapped;
      if (mapped?.type === "completed") return;
    }
  }
}

async function* sampleWithRetry(tc, buildPrompt, signal, onRetry) {
  for (let attempt = 1; ; attempt++) {
    try { yield* tc.stream(buildPrompt(), signal); return; }      // rebuild prompt each attempt!
    catch (e) {
      const err = toModelError(e); const pol = err.policy();
      if (pol === "never" || attempt > max) throw err;
      const delay = err.retryAfterMs ?? 200 * 2 ** (attempt - 1) * (0.9 + Math.random() * 0.2);
      onRetry(attempt, max, err);
      await abortableSleep(delay, signal);
    }
  }
}
```

Optional stretch goal: `TurnClient` keeps `lastRequest` and `lastResponse {id, outputItems}`.
`computeDelta(req)` returns the suffix if `req.input` starts with
`lastRequest.input ++ lastResponse.outputItems` and the other fields are equal, otherwise `null`.
(Only meaningful against a server that supports `previous_response_id`. With `store:false` over
HTTP, keep it as a unit-tested pure function.)

### Acceptance tests

1. **SSE mapping.** Feed a recorded SSE transcript (created, item_added, two text deltas,
   item_done, completed). Assert the exact event sequence and that `completed.usage` is parsed.
2. **Early close.** The transcript ends without `response.completed`, so the error kind is
   `stream`. With `streamMaxRetries=1` and a server that succeeds on the 2nd call, exactly **2**
   HTTP requests are made. (This mirrors `core/tests/suite/stream_no_completed.rs:27`.)
3. **Idle timeout.** The server sends headers and then nothing. With `idleTimeoutMs=50`, a
   timeout error fires in under 100 ms.
4. **Retry-After honored.** A 1st attempt with `response.failed {code: rate_limit_exceeded,
   message: "try again in 1.5s"}`. The 2nd request arrives at or after 1.5 s (use fake timers).
5. **Terminal errors are not retried.** `context_length_exceeded` produces exactly 1 request and
   the error is surfaced as `context_window`.
6. **Abort during backoff.** Abort the signal mid-sleep. The function rejects within 10 ms.
7. **Prompt rebuilt per attempt.** `buildPrompt` is called once per attempt (because history may
   have grown with partial items).
8. **Delta function.** `computeDelta` returns the suffix for an extension, `null` for a changed
   tools list, and `null` when an earlier item differs.

---

## Interview questions

1. **Why does Codex send the full conversation on every request instead of relying on
   `previous_response_id`?** The client's `ContextManager` is the source of truth. Codex compacts,
   rolls back, normalizes call/output pairs, strips unsupported media, and resumes from disk, and
   all of those rewrite history, which a server-side chain cannot represent. `store:false` also
   provides zero data retention and works with any Responses-compatible provider. Retries become
   idempotent because they resend the same body. The cost (bandwidth and reprefill) is reduced by
   prompt caching and, on websockets, by sending a delta with `previous_response_id` only when the
   new input provably extends the previous request plus its output.

2. **Explain the incremental-continuation safety check.** The session remembers the last request
   and the output items of its response. For the next request it checks that all non-input fields
   (model, tools, reasoning, etc.) are equal and that the new `input` starts with
   `previous_input ++ previous_output`, ignoring internal metadata. If so, it sends only the
   suffix plus `previous_response_id`. Otherwise it sends everything and logs the reason
   (`InputMismatch`, `RequestPropertyChanged`, ...). This turns a potential correctness hazard
   (divergent context) into a performance-only fallback.

3. **What is the difference between `ModelClient` and `ModelClientSession`, and what bug does the
   split prevent?** `ModelClient` is session-lived configuration and caches (provider, auth,
   websocket fallback state, cached connection). `ModelClientSession` is turn-lived: it holds the
   `x-codex-turn-state` sticky-routing token, the live socket, and continuation state. The token
   must be replayed for every request within a turn and must never be sent in a different turn.
   Reusing a session across turns would pin new turns to old backends. The connection is still
   reused across turns because `Drop` returns it to the client cache, keyed by generation and
   auth owner.

4. **How are retries structured, and why are 429s handled differently from 5xx?** There are two
   layers. The HTTP layer retries connection failures and 5xx before the stream starts, up to
   `request_max_retries` (default 4). The stream layer retries classified errors after the
   request is accepted (`stream_max_retries`, default 5), using `Retry-After` or a 200 ms
   exponential backoff with ±10% jitter. 429 is not retried at the HTTP layer because it often
   carries usage-limit semantics that must update the UI's rate-limit state, and because
   server-directed delays must be respected. Overload and rate-limit errors get
   `ServerDirected`/`Backoff` at the stream layer, and usage limits are `Never`.

5. **What happens when the SSE stream drops halfway through a response that already contained a
   function call?** The call item was recorded into history and the rollout at `OutputItemDone`.
   The stream error is classified `Backoff`, `handle_response_stream_error` sleeps, and the loop
   rebuilds the prompt from current history. Normalization synthesizes a missing output for the
   orphaned call (or the call's tool future was dropped), so the request is valid. The model sees
   what happened and can re-issue the call. A stricter design would discard partial items from a
   failed attempt. Codex prefers keeping evidence of what the model already decided.

6. **Why does Codex request `reasoning.encrypted_content`?** With `store:false` the server forgets
   the model's hidden reasoning after each response. Including the encrypted blob in the output
   and sending it back in later requests lets the model keep its chain of thought across the tool
   calls of one turn, and across turns when the reasoning context is `AllTurns`, without the
   provider storing anything. Third-party providers cannot decrypt these blobs, so Codex keeps
   them only for OpenAI providers and strips other encrypted payloads.

7. **How does Codex maximize prompt-cache hits?** It routes with a stable `prompt_cache_key` (the
   thread id), keeps a byte-stable prefix (base instructions as item 0 with a content-hash id,
   deterministic tool JSON, initial context written once per window), and appends settings
   changes as diff messages instead of editing earlier items. Within a turn it can also use
   websocket continuation and prewarm so the server keeps KV state. Tests in `prompt_caching.rs`
   assert the prefix and key remain constant across turns with overrides. Compaction necessarily
   starts a new prefix, which is one reason compaction thresholds are conservative.

8. **What is the role of the 1600-slot bounded channel and the `tx_event.closed()` branch?** The
   SSE reader runs in its own task and pushes typed events to the turn. The bound provides
   backpressure if the turn stops consuming, for example while blocked on an approval. The biased
   `closed()` branch means that once the turn drops the receiver (interrupt), the reader stops
   pulling bytes, so the HTTP response is dropped and the server can stop generating. Without the
   bound, memory could grow without limit. Without `closed()`, cancelled turns would keep
   downloading tokens.

9. **(System design) You are building a gateway in front of multiple LLM providers for 1000
   agent sessions. How do you design streaming and retries?** Normalize every provider into one
   typed event stream (like `ResponseEvent`) with full items at "done" and deltas for UI only.
   Classify errors into retry policies in one place, enforce per-session retry budgets plus a
   global token bucket per provider and key, and honor `Retry-After` with jitter to avoid
   synchronized retry storms. Use circuit breakers per provider and region and fall back to
   alternate transports or providers. Keep request bodies replayable (stateless history) so
   failover is trivial. Add idle timeouts and cancel propagation so aborted sessions stop billing.
   For observability, attach a request id and a turn id to every attempt, as Codex does with
   `x-client-request-id` and trace contexts.

10. **(System design) How would you add a non-OpenAI provider (for example Anthropic) to this
    architecture?** Codex now only supports `WireApi::Responses`, so the options are (a) a
    translating proxy that speaks Responses on one side and Messages on the other, or (b) a new
    `WireApi` variant with its own request builder and event mapper that emits the same
    `ResponseEvent` enum. The difficult parts are semantic. Reasoning items differ (Anthropic
    thinking blocks carry signatures that must be replayed verbatim). Tool-call ids and parallel
    calls differ. Caching is explicit (`cache_control`) instead of automatic, so the stable-prefix
    discipline would need breakpoints. Error codes need their own mapping into the retry-policy
    table. Encrypted OpenAI blobs must be stripped from history, which Codex already does for
    non-OpenAI providers.

11. **Why are base instructions sent as the first input item rather than the `instructions`
    field?** Codex keeps an exact, id-stamped item at position 0, so the cached prefix is
    byte-identical and the item is recognizable in history. Compaction, for example, looks for
    `BaseInstructionsFragment` to decide whether to re-add instructions. It also makes the prompt
    layout uniform across HTTP, websocket deltas (where the prefix is not resent), and compaction
    requests. The trade-off is depending on the provider to treat that message like a system
    prompt, which is why it is sent as a `developer`-role message (`core/src/context/base_instructions.rs:46`) in the format the models are trained on.

12. **How does Codex avoid hammering a broken WebSocket path?** On a fallback-requiring error, or
    after exhausting retries on websockets, `try_switch_fallback_transport` sets
    `HttpFallback::Until(now + max(5 min, Retry-After))`, resets the cached socket, and bumps a
    generation counter. Sessions created earlier see a stale generation and cannot re-enable
    websockets. HTTP is used until the cooldown expires. The retry counter is reset on a switch,
    so the HTTP path gets a fresh budget, but the server's `Retry-After` deadline is still
    respected.

---

## Exercises in this repo

1. **SSE parser unit tests.** Run them and read one table-driven test:
   ```bash
   cd codex-rs
   cargo test -p codex-api sse::responses -- --nocapture
   ```
   Open `codex-api/src/sse/responses.rs:1563` (`table_driven_event_kinds`) and `:977`
   (`error_when_missing_completed`). Predict which events produce `None` (ignored) and which
   produce errors, then check your answers against `process_responses_event` (`:414`).

2. **Retry classification.** In `protocol/src/error.rs` (`retry_policy`), find which variant
   `RateLimitExceeded` maps to and which `UsageLimitReached` maps to. Write a two-sentence
   justification for each. Then run
   `cargo test -p codex-core responses_retry::tests -- --nocapture` and read
   `core/src/responses_retry_tests.rs:145` (`stream_retry_preserves_deadline_across_delayed_notification`).
   What property of `Retry-After` handling does it protect?

3. **Early close and retry count.** Run
   `cargo test -p codex-core --test all suite::stream_no_completed -- --nocapture`. Change
   `stream_max_retries: Some(1)` to `Some(0)` in the first test, predict the failure, run it, and
   revert. Then read the second test (`connection_failure_pauses_retry_budget_until_provider_is_reachable`)
   and identify which branch of `handle_response_stream_error` it exercises.

4. **Prompt-cache prefix invariants.** Run
   `cargo test -p codex-core --test all suite::prompt_caching -- --nocapture`. In
   `prefixes_context_and_instructions_once_and_consistently_across_requests` (`prompt_caching.rs:379`),
   find the assertion that compares the request prefixes. Then add a temporary
   `tracing::debug!(?request.prompt_cache_key)` in `build_responses_request` (`client.rs:~1460`)
   and confirm that the key is identical across turns.

5. **WebSocket incremental continuation.** Read `core/tests/suite/client_websockets.rs:1531`
   (`responses_websocket_v2_incremental_requests_are_reused_across_turns`). Before running it,
   predict the `previous_response_id` and the `input` length of the second `response.create`
   frame. Run `cargo test -p codex-core --test all responses_websocket_v2_incremental -- --nocapture`
   and compare. Then explain which `NonIncrementalReason` you would expect if compaction ran
   between the two turns.

> **Skipped/abridged:** realtime (WebRTC/voice) client paths, Guardian/agent-identity headers and
> attestation, Bedrock/GCP auth specifics, request compression details, "Responses Lite"
> interrupt-and-drain billing, inference trace recording (`rollout-trace`), and model catalog
> (`models-manager`) fetching.
