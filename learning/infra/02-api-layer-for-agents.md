# 02 — The API Layer for Agents

> Verified against public docs and the Codex repo (`codex-rs/codex-api`, `codex-rs/core/src/client*.rs`, `codex-rs/codex-client`) as of 2026-12-14. Provider APIs change fast, so cite docs pages, not memory.

## TL;DR

- **Three wire shapes dominate:**
  - OpenAI **Chat Completions**: stateless list of `messages`, with tool calls nested inside assistant messages.
  - OpenAI **Responses**: a list of typed **items** (`message`, `function_call`, `function_call_output`, `reasoning`, …). It can be stateful (`previous_response_id`, `store`) or stateless with **encrypted reasoning** carried by the client.
  - Anthropic **Messages**: `system` + alternating `user`/`assistant` turns made of content **blocks** (`text`, `tool_use`, `tool_result`, `thinking`).
- **Tool calling is "the model emits JSON matching a schema; you run it; you send back a result tied to a call ID."** The differences are envelope details: where the call ID lives, whether arguments arrive as a string or an object, and parallel-call semantics.
- **Structured outputs** are guaranteed by **constrained decoding**: compile a JSON Schema or grammar into an automaton and mask invalid tokens at each step (Outlines FSM, XGrammar PDA with token-mask caching, llguidance Earley/derivative parser).
- **Streaming** is usually **SSE** (`data:` lines, typed events). Agent clients increasingly use **WebSockets** for multi-turn sessions. Partial tool-call JSON arrives as string deltas: buffer it, and parse incrementally only if you need early UI.
- **Prompt caching rewards append-only, stable-prefix prompts.** Order the request as tools → system/instructions → stable context → history → new input, and never mutate the front. Codex does exactly this: `instructions` + `tools` + append-only `input` items, a session-stable `prompt_cache_key`, sticky routing, and WebSocket incremental continuation.
- **Reliability layer:**
  - Retry only retryable errors (429, 5xx, connection, timeout), with **exponential backoff plus jitter**, and honour `Retry-After`.
  - Cap attempts.
  - Make side-effecting operations idempotent.
  - Fail over across models or providers behind a gateway (LiteLLM, OpenRouter, Portkey).

---

## 1. Wire formats side by side

### 1.1 OpenAI Chat Completions (2023 → still universal)

```json
POST /v1/chat/completions
{
  "model": "gpt-x",
  "messages": [
    {"role": "system", "content": "You are a coding agent."},
    {"role": "user", "content": "List files"},
    {"role": "assistant", "content": null,
     "tool_calls": [{"id": "call_1", "type": "function",
                     "function": {"name": "shell", "arguments": "{\"cmd\":[\"ls\"]}"}}]},
    {"role": "tool", "tool_call_id": "call_1", "content": "README.md\nsrc/"}
  ],
  "tools": [{"type": "function", "function": {"name": "shell", "parameters": {"type":"object", "properties": {"cmd": {"type":"array","items":{"type":"string"}}}, "required":["cmd"]}}}],
  "tool_choice": "auto", "parallel_tool_calls": true, "stream": true
}
```

- `arguments` is a **string** of JSON, which can be malformed unless `strict: true` structured outputs are used.
- The API is fully stateless: the client resends everything each turn.
- It became a de facto standard. vLLM, SGLang, llama.cpp, Ollama, and most gateways speak it, so it is the lingua franca for multi-provider routing.

### 1.2 OpenAI Responses API (2025 →)

```json
POST /v1/responses
{
  "model": "gpt-x",
  "instructions": "You are a coding agent...",
  "input": [
    {"type": "message", "role": "user", "content": [{"type":"input_text","text":"List files"}]},
    {"type": "reasoning", "id": "rs_1", "summary": [], "encrypted_content": "gAAAA..."},
    {"type": "function_call", "call_id": "call_1", "name": "shell", "arguments": "{\"cmd\":[\"ls\"]}"},
    {"type": "function_call_output", "call_id": "call_1", "output": "README.md\nsrc/"}
  ],
  "tools": [{"type": "function", "name": "shell", "parameters": {...}, "strict": false}],
  "tool_choice": "auto", "parallel_tool_calls": true,
  "reasoning": {"effort": "medium", "summary": "auto"},
  "store": false,
  "include": ["reasoning.encrypted_content"],
  "prompt_cache_key": "<session id>",
  "stream": true
}
```

Key differences:
- **Items, not messages.** Tool calls and outputs are first-class siblings in the list, not nested in a message. That makes history plain **append-only** and easy to persist and replay.
- **Reasoning items.** Reasoning models produce hidden chain-of-thought. With `store: false` (stateless, ZDR-friendly), the client asks for `include: ["reasoning.encrypted_content"]` and gets an opaque encrypted blob, which it **echoes back** in the next request. The server decrypts it and the model keeps its reasoning context across tool calls without the provider storing anything and without exposing raw CoT.
- **Server state is optional.** `store: true` + `previous_response_id` lets the client send only new items. Codex runs with `store: false` and resends the full input over HTTP. Over **WebSocket mode** it uses `previous_response_id` against per-connection in-memory state, which works even with `store=false`.
- **Built-in tools** (web search, file search, code interpreter, computer use, remote MCP) run server-side.
- **Semantic streaming events** (`response.output_item.added`, `response.output_text.delta`, `response.function_call_arguments.delta`, `response.completed`, …) replace raw chunk deltas.

**What Codex actually sends** (`codex-rs/codex-api/src/common.rs`, `ResponsesApiRequest`):

```rust
pub struct ResponsesApiRequest {
    // Keep routing fields first: serde serializes struct fields in declaration order, and
    // gateways may inspect request bodies incrementally before potentially multi-megabyte input.
    pub model: String,
    pub stream: bool,
    pub service_tier: Option<String>,
    pub input: Vec<ResponseItem>,
    pub tools: Option<ResponsesApiTools>,
    pub tool_choice: String,
    pub parallel_tool_calls: bool,
    pub reasoning: Option<Reasoning>,
    pub store: bool,
    pub include: Vec<String>,             // e.g. "reasoning.encrypted_content"
    pub prompt_cache_key: Option<String>, // session-derived
    pub prompt_cache_options: Option<PromptCacheOptions>,
    ...
}
```

The comment about **field order** is a real infrastructure detail. Gateways can route on `model` and `service_tier` after reading a few bytes, without buffering a multi-MB `input` array.

### 1.3 Anthropic Messages API

```json
POST /v1/messages
{
  "model": "claude-...",
  "max_tokens": 4096,
  "system": [{"type":"text","text":"You are a coding agent...", "cache_control": {"type":"ephemeral"}}],
  "tools": [{"name":"shell","description":"...","input_schema":{...}}],
  "messages": [
    {"role":"user","content":"List files"},
    {"role":"assistant","content":[
      {"type":"thinking","thinking":"...","signature":"..."},
      {"type":"tool_use","id":"toolu_1","name":"shell","input":{"cmd":["ls"]}}]},
    {"role":"user","content":[
      {"type":"tool_result","tool_use_id":"toolu_1","content":"README.md\nsrc/"}]}
  ],
  "stream": true
}
```

- Tool `input` is a parsed **object**, not a string, in the final message. While streaming, it arrives as `input_json_delta` partial-JSON strings.
- Tool results go in a **user** turn. Roles must alternate.
- **Thinking blocks carry a `signature`.** You must pass them back unmodified during tool-use loops. This is the analogue of encrypted reasoning: the server verifies it produced them.
- **Explicit caching:** up to **4 `cache_control` breakpoints**. The prefix order is `tools → system → messages`. Reads cost **0.1×** base input; writes cost **1.25×** (5-min TTL) or **2×** (1h TTL). There is a **20-block lookback** per breakpoint, and the minimum cacheable length is model-specific (512–4096 tokens).

### 1.4 Comparison table

| Concern | Chat Completions | Responses | Anthropic Messages |
|---|---|---|---|
| Unit | message | typed item | message with content blocks |
| Tool call args | JSON string | JSON string | JSON object (streamed as partial string) |
| Call ID link | `tool_call_id` | `call_id` | `tool_use_id` |
| Server-side state | none | optional (`store`, `previous_response_id`, conversations) | none (client resends) |
| Reasoning continuity | n/a (hidden) | reasoning items / `encrypted_content` | `thinking` blocks + `signature` (or redacted) |
| Caching | automatic prefix (≥1024 tokens) | automatic + `prompt_cache_key` + retention options | explicit `cache_control` breakpoints (plus automatic mode) |
| Streaming | SSE chunk deltas | SSE semantic events; WebSocket mode | SSE typed events |
| Built-in tools | limited | many (search, files, code, computer, MCP) | server tools (web search, code execution, …) |

---

## 2. Tool calling: what happens under the hood

1. The provider **renders tool schemas into the prompt** using a model-specific template (special tokens or a TypeScript-like namespace). That is why tool definitions count as input tokens and why **changing tools invalidates the cache** for everything after them.
2. The model emits a special "tool call" token sequence. The server parses it into structured `tool_calls`. With `strict` mode, decoding of arguments is **constrained** to the schema.
3. **Parallel tool calls:** the model may emit several calls in one turn. The client runs them, possibly concurrently, and must return *all* outputs before the next sampling. A missing output for a `call_id` is a 400 error with both OpenAI and Anthropic.
4. **`tool_choice`:** `auto` | `required` / `any` | a specific function | `none`. Forcing a tool is how you get "structured output via tools" on providers without native JSON mode.

**Codex specifics:**
- Shell is a function tool taking an argv array, plus `apply_patch`, which is offered as a **custom/freeform tool** whose input is a grammar-constrained patch body rather than JSON.
- MCP tools are namespaced and converted to function tools.
- Codex tracks whether `tools`, `tool_choice`, `parallel_tool_calls`, `reasoning`, `store`, `include`, `service_tier`, or `prompt_cache_key` changed between requests (`codex-rs/core/src/client.rs`, around line 570). Any such change prevents **incremental** WebSocket continuation and forces a full request, because the cached server-side state no longer matches.

### Design guidance for tool schemas (interview-worthy)

- Use few, orthogonal tools with crisp descriptions. Each tool costs prompt tokens and makes selection harder.
- Prefer **enums** and **required** fields. Flatten nesting, because deeply nested schemas raise error rates.
- Return **compact, truncated, structured** tool output (head/tail plus "N lines omitted"). Tool output is the main source of context growth.
- Keep tool definitions **stable across turns** for caching. Toggle availability via instructions or allowlists in the executor, not by removing a tool mid-session.

---

## 3. Structured outputs and constrained decoding

### 3.1 Why prompting is not enough

Even at 99% JSON validity per call, a 50-step agent hits about 40% chance of at least one malformed call (`1 − 0.99^50 ≈ 0.39`). **Constrained decoding** makes invalid output impossible.

### 3.2 Mechanism

At each decode step:

```
logits = model(...)
mask   = allowed_tokens(parser_state)     # bitmask over vocab (~100k–200k)
logits[~mask] = -inf
tok = sample(logits)
parser_state = advance(parser_state, tok)
```

The hard part is computing `mask` quickly enough. Decode steps take 10–30 ms and the mask must not slow them down. Tokens are multi-character and do not line up with grammar terminals.

| Engine | Formalism | Key trick |
|---|---|---|
| **Outlines** (Willard & Louf 2023) | Regex or JSON-schema → regex → **FSM** | Precompute, for each FSM state, the set of vocab tokens that keep the FSM valid (an index from state to token list). O(1) lookup per step. Cannot do true recursion (nested JSON of unbounded depth) because regular languages lack it, so schemas are depth-bounded. |
| **XGrammar** (Dong et al. 2024; default in vLLM, SGLang, TRT-LLM) | Context-free grammar → **pushdown automaton** | Splits vocab into **context-independent tokens**, whose validity is decided by the current PDA position alone and is *precomputed and cached*, and a small set of **context-dependent** tokens checked at runtime against the stack. Adaptive mask cache, persistent stack, and mask generation **overlapped with GPU compute**. Reports near-zero overhead. |
| **llguidance** (Microsoft; used by Guidance, llama.cpp, and the OpenAI structured-outputs stack per public statements) | Earley parser over a lexer, with derivative-based regex lexing | Computes masks over a token trie with the lexer splitting work. About 50 µs per token for a 128k vocab. No heavy precompute, so new schemas start fast. |
| llama.cpp GBNF | grammar | Built-in grammar sampler (llguidance optional) |

**Trade-offs:**
- **Compile-time vs runtime:** FSM/PDA precompute is slow for big schemas, while Earley is lazy. Cache compiled grammars by schema hash.
- **Quality:** constraining can force the model down a low-probability path. Mitigations: let it "think" first in a free-text field, or use a reasoning model whose reasoning is unconstrained. Field order matters, so put `reasoning` before `answer`.
- **Tokenization artifacts:** a constraint that bans a token splitting a string boundary can distort the distribution (the "token healing" problem).
- **Schema subset:** OpenAI strict mode requires `additionalProperties: false`, all fields `required` (express optional fields as nullable), and limits on nesting depth and property count.

---

## 4. Streaming

### 4.1 Server-Sent Events

- HTTP response with `Content-Type: text/event-stream`. The body is a sequence of events separated by a **blank line**. Each line is `field: value`, where the field is one of `event`, `data`, `id`, or `retry`. Multiple `data:` lines in one event join with `\n`. Lines starting with `:` are comments, often used as keepalive.
- It is one-directional, rides on HTTP/1.1 or HTTP/2, is proxy-friendly, and is easy to debug with curl.
- **OpenAI Chat:** `data: {chunk}` ... `data: [DONE]`.
- **Responses:** `event: response.output_text.delta\ndata: {...}`. The stream ends with `response.completed`, `response.failed`, or `response.incomplete`.
- **Anthropic:** `message_start` → (`content_block_start` → `content_block_delta`* → `content_block_stop`)* → `message_delta` (stop_reason, usage) → `message_stop`, plus `ping` and `error`.

**Pitfalls:**
- **Proxy buffering.** Nginx `proxy_buffering on` and some corporate proxies hold chunks. Send `X-Accel-Buffering: no` and disable compression on the stream.
- **Idle timeouts.** Load balancers often cut idle connections at 60 s, which reasoning models can exceed with no visible tokens. Providers emit keepalives (`ping`, `response.in_progress`), and clients set their own **stream idle timeout**. Codex defaults to 300 s (`model-provider-info/src/lib.rs`, `DEFAULT_STREAM_IDLE_TIMEOUT_MS`).
- **Mid-stream failure.** The HTTP status is already 200, so errors arrive as events (`response.failed` or an `error` event). Your retry logic must handle "stream broke after N tokens". Codex has separate `request_max_retries` (default 4) and `stream_max_retries` (default 5).
- **Multi-byte UTF-8 split across TCP chunks:** decode bytes incrementally and only split on `\n` after decoding.

### 4.2 WebSockets for agent loops

Each turn over HTTP pays for TLS and HTTP setup, request-body upload (tens to hundreds of KB of history), auth, routing, and server-side reconstruction of state. OpenAI's **Responses WebSocket mode** keeps a socket to `/v1/responses` open:
- Each `response.create` carries only **new input items plus `previous_response_id`**.
- Recent response state lives in a **per-connection in-memory cache**, which also works with `store=false` and ZDR.
- `generate: false` performs a **warmup** that returns a response ID to chain from.
- `stream_id` multiplexes parallel conversations over one socket.

OpenAI reported that Codex moved most of its Responses traffic to this mode with significant latency gains.

In the Codex code:
- `codex-rs/core/src/client.rs` documents a per-turn `ModelClientSession` that caches the socket.
- Prewarm is "a v2-only `response.create` with `generate=false`".
- An `x-codex-turn-state` token pins **sticky routing** within a turn.
- Cached connections and incremental state are discarded when auth ownership changes.
- If any non-input parameter changed, Codex falls back to a full request (the `*_changed` reasons around `client.rs:570`).
- HTTP SSE remains the fallback transport.

### 4.3 Partial tool-call JSON

Arguments stream as string fragments:

```
response.output_item.added            {item: {type: function_call, call_id, name: "shell", arguments: ""}}
response.function_call_arguments.delta {"delta": "{\"cmd\": [\"ca"}
response.function_call_arguments.delta {"delta": "rgo\", \"test\"]}"}
response.function_call_arguments.done  {"arguments": "{\"cmd\":[\"cargo\",\"test\"]}"}
response.output_item.done              {item: {...complete...}}
```

**Strategies:**
1. **Buffer until done** (simplest and correct). Codex's SSE parser (`codex-rs/codex-api/src/sse/responses.rs`) *ignores* `response.function_call_arguments.delta` and acts on `response.output_item.done`, which carries the complete item. Text deltas are surfaced for UI.
2. **Incremental / partial JSON parsing** for early UI, such as showing a file path before the full patch arrives. Use a tolerant parser that auto-closes open strings, arrays, and objects (`partial-json` in JS, `jiter` with `partial_mode` in Python/Rust, or Pydantic's `from_json(..., allow_partial=True)`). **Never execute** on partial arguments.
3. **Parallel calls** interleave by `output_index` or `item_id` (Responses) or `index` (Chat and Anthropic `content_block` index). Key your buffers by that index.

---

## 5. Prompt caching: mechanics and layout

### 5.1 Mechanics

- The provider hashes the prompt prefix, in blocks or chunks, after rendering tools, system, and messages into tokens. On a hit it loads saved KV instead of recomputing it (see 01 §5).
- **OpenAI:**
  - Automatic for prompts of **≥1024 tokens**, with hits in **128-token increments**.
  - Routing hashes an initial prefix (historically ~256 tokens) combined with `prompt_cache_key`. Requests with the same key go to the same machines, and very high request rates per key can overflow onto other machines and miss.
  - Default retention was in-memory, about 5–10 min idle and up to ~1 h. Extended retention (`prompt_cache_retention: "24h"`) is available, and newer models changed defaults and parameters (`prompt_cache_options.ttl`). **Check the docs for your model.**
  - Usage reports `usage.input_tokens_details.cached_tokens`.
- **Anthropic:**
  - Explicit `cache_control` breakpoints (max 4) or automatic caching.
  - Invalidation hierarchy `tools → system → messages`: changing tools invalidates everything, and toggling images or `tool_choice` invalidates messages.
  - Usage reports `cache_creation_input_tokens` / `cache_read_input_tokens`.
  - Pricing: write 1.25× (5m) or 2× (1h), read 0.1×.

### 5.2 Cost math

Agent session: a 20k stable prefix with 40 turns, each adding 2k tokens. Use Anthropic-style multipliers and base price `p` per token.

```
No cache:  Σ_{i=0}^{39} (20k + 2k·i) · p = (800k + 1,560k) · p = 2.36M · p
Cache (5m TTL, breakpoint at end of each turn):
  turn i reads the prefix written by turn i−1 and writes the new 2k
  reads ≈ Σ (20k + 2k·(i−1)) · 0.1p ≈ 0.1 · (2.36M − ~0.1M) p ≈ 0.226M · p
  writes ≈ (20k + 39·2k) · 1.25p ≈ 0.12M · p
  total ≈ 0.35M · p      → ~6.7× cheaper; TTFT also flat instead of linear
```

### 5.3 Layout rules (the checklist)

1. **Static first:** tools, then system instructions, then durable context (AGENTS.md, repo summary), then conversation.
2. **Append-only history.** Never edit earlier turns. If you must compact, do it rarely and in one step: replace history with a summary and accept a single cache miss. Do not trim a sliding window every turn, because that moves the front of the prompt and misses on every turn.
3. **Dynamic data last:** current time, cwd listing, environment info, and per-turn reminders go *in the new user turn*, not the system prompt. Codex sends environment context as an input item, not in `instructions`.
4. **Deterministic serialization:** stable tool order, sorted JSON keys in tool outputs, no random IDs in early content.
5. **Stable routing key:** `prompt_cache_key` per session or thread. Codex derives it from the session ID, and sub-agents derive it from the parent thread (`client.rs`, `session_derived_cache_key`; test `internal_session_prompt_cache_key_is_scoped_to_parent_thread`), so forks share the parent's cache shard.
6. **Do not toggle tools, images, or reasoning settings mid-session.** All of these invalidate the cache.
7. **Watch TTL vs tool latency.** A 10-minute test run can expire a 5-minute cache. Use the 1h TTL (Anthropic) or extended retention (OpenAI).
8. **Measure:** log cached_tokens / input_tokens per request and alert when it drops.

---

## 6. Reasoning tokens and encrypted reasoning

- Reasoning models generate hidden tokens before answering. They are **billed as output tokens** and count against `max_output_tokens` (OpenAI `usage.output_tokens_details.reasoning_tokens`).
- **Why carry reasoning across turns?** In a tool loop the model reasons, calls a tool, and resumes. If it loses its earlier reasoning, it re-derives its plan, which costs tokens and reduces coherence. OpenAI reports gains in both cache utilization and quality from passing reasoning items back.
- **Stateless and private:** with `store:false`, the provider encrypts the reasoning with a key only it holds and returns `encrypted_content`. The client stores the opaque blob in its history and sends it back. The server decrypts it in memory and discards it afterwards. Codex includes `"reasoning.encrypted_content"` in `include`.
- **Anthropic:** `thinking` blocks come with a cryptographic `signature`, and `redacted_thinking` blocks contain encrypted content. They must be returned unmodified in tool-use continuations. Newer models preserve thinking across turns by default, which affects cache invalidation rules.
- **Summaries:** `reasoning.summary: "auto"` streams a human-readable summary (`response.reasoning_summary_text.delta`) for UI. This is not the raw CoT.
- **Budgeting:** `reasoning.effort` (`minimal` … `high` / `xhigh`) or a thinking `budget_tokens`. Effort is a latency and cost dial. Agents often use lower effort for routine tool steps.

---

## 7. Rate limits, retries, idempotency

### 7.1 Rate limits

- Providers enforce **RPM**, **TPM** (input+output, often counted against `max_tokens` up front), and per-model or per-tier concurrency.
- Headers include `x-ratelimit-remaining-requests/tokens` and `x-ratelimit-reset-*` (OpenAI) and `anthropic-ratelimit-*` (Anthropic), plus `retry-after` on 429.
- Codex parses rate-limit headers into snapshots (`codex-rs/codex-api/src/rate_limits.rs`) to show plan usage.
- Usually implemented as a **token bucket**, `capacity C, refill r/s`, with a **leaky** or GCRA variant at gateways. In distributed form, use Redis with a Lua script (atomic `INCRBY` + TTL) or local buckets with periodic sync.

### 7.2 Retries done right

```
retryable    = 408, 409 (some), 429, 500, 502, 503, 504, 529 (Anthropic overloaded), connection reset, timeout, stream idle
non-retryable = 400 (bad request / context length), 401, 403, 404, 422, content policy
```

**Backoff:** `sleep = min(cap, base · 2^attempt) · jitter`.
- **Full jitter** (AWS): `random(0, min(cap, base·2^n))`. This is the best way to de-correlate a thundering herd.
- Codex's `codex-client/src/retry.rs`:

  ```rust
  pub fn backoff(base: Duration, attempt: u64) -> Duration {
      if attempt == 0 { return base; }
      let exp = 2u64.saturating_pow(attempt as u32 - 1);
      let raw = base.as_millis() as u64 * exp;
      let jitter: f64 = rand::rng().random_range(0.9..1.1);   // ±10% jitter
      Duration::from_millis((raw as f64 * jitter) as u64)
  }
  ```

  It also honours `retry_after` carried on `ApiError::{Retryable, RateLimitExceeded, ServerOverloaded}` (`codex-api/src/api_bridge.rs`).

**Why ±10% jitter and not full jitter?** For a single interactive client, predictable delays help UX. A fleet would prefer full jitter. Mention this trade-off in interviews.

**Other rules:**
- **Retry budgets** cap retries at about 10% of traffic across the fleet so retries do not amplify an outage (Google SRE).
- **Deadline propagation:** do not retry if the remaining user budget is smaller than the expected latency.
- **Streaming retries:** if a stream fails after emitting tokens, either restart and discard what was shown (and tell the UI) or, with server state, resume. Do **not** re-execute tool calls that already ran.

### 7.3 Idempotency

- LLM generation is *not* deterministic, so a retry yields a different answer. That is acceptable because sampling has no side effects. Billing double-counts on duplicates, though.
- **Side effects live in tools.** `create_pr`, `send_email`, and `charge_card` need **idempotency keys** derived from `(session_id, call_id)`, so a replayed tool call (after a crash, retry, or resumed trajectory) is a no-op. Store `call_id → result` and return the cached result on replay.
- Some APIs accept an `Idempotency-Key` header (Stripe-style) for request dedupe at the gateway.
- **Exactly-once** in an agent comes down to at-least-once delivery plus idempotent handlers plus a durable event log.

---

## 8. Model routing and fallbacks

**Routing policies:**
- **Static by task:** a cheap model for classification and summarization, a strong model for planning and code.
- **Learned router** (RouteLLM-style): predict whether the cheap model suffices from the query, then threshold to trade cost for quality.
- **Cascade:** try the cheap model, verify (tests pass, schema valid, self-consistency), and escalate on failure. Verification makes this work well for agents.
- **Latency- or cost-aware:** choose the provider or region by live P50 TTFT and price.
- **Cache-aware stickiness:** do **not** bounce a session between models or providers. Each switch is a full cache miss, and reasoning items are model-specific. Fail over per session, not per request, where possible.

**Fallback semantics:**
- Map errors to actions: 429 → try another key or deployment of the same model; 5xx or overloaded → another provider for the same model family; context overflow → compact, or use a longer-context model.
- **Behavioural compatibility:** tool-call formats, system-prompt sensitivity, and reasoning formats differ, so fallbacks must be **eval'd**.
- **Circuit breakers:** open after N failures in a window and probe half-open.

---

## 9. LLM gateways

| Gateway | Type | Notable |
|---|---|---|
| **LiteLLM** | OSS Python SDK + proxy server | Translates 100+ providers to the OpenAI format. Router with retries, fallbacks, cooldowns, load balancing (simple-shuffle, least-busy, latency-based, usage-based). Virtual keys, per-key/team budgets, spend tracking in Postgres, Redis for distributed rate limits, callbacks to Langfuse and others. |
| **OpenRouter** | Hosted marketplace | One API key and billing across hundreds of models and providers. Provider routing preferences (price, throughput, latency, `order`, `allow_fallbacks`, data-policy filters). Model fallbacks via `models: [...]`. Normalizes tool calling. |
| **Portkey** | Hosted or OSS gateway (TypeScript, edge) | Configs with fallback, load-balance, conditional routing, retries; simple and semantic caching; guardrails; observability; virtual keys. |
| Others | Cloudflare AI Gateway, Kong AI Gateway, Envoy AI Gateway, Helicone, TensorZero | Edge caching and logging. Envoy and Kong for k8s-native policy. TensorZero adds experimentation. |

**What a gateway gives you:** key management, central auth, quotas, unified logging and cost, failover, caching, PII redaction, and policy.

**What it costs:** an extra hop of ~5–30 ms, a single point of failure (run it HA), and **lowest-common-denominator APIs**. Translating Responses or Anthropic features (encrypted reasoning, cache_control, server tools) through an OpenAI-chat-shaped proxy can drop them silently. Codex's request field order and its "routing fields first" comment exist for gateways.

---

## 10. Interview questions (with model answers)

**Q1. Responses API vs Chat Completions: why did OpenAI build Responses, and what changes for an agent?**
Chat nests tool calls inside messages and is stateless, and reasoning models lose their hidden reasoning between calls. Responses makes everything a typed item in an append-only list, adds reasoning items (encrypted for stateless/ZDR use), optional server-side state (`previous_response_id`), built-in tools, semantic streaming events, and WebSocket mode. For agents this means better reasoning continuity across tool calls, simpler history management, and better cache utilization.

**Q2. How does `store:false` coexist with multi-turn reasoning?**
Request `include: ["reasoning.encrypted_content"]`. The provider returns reasoning items encrypted under a provider-held key. The client stores and resends them, and the provider decrypts them in memory for the next call without persisting anything. The client never sees raw CoT and the provider keeps no state. Codex does exactly this.

**Q3. Design the prompt layout for an agent to maximize cache hits.**
Tools (stable order) → system instructions → durable context → append-only history → new user turn with dynamic context (time, cwd, env). Set a stable `prompt_cache_key` per session, use sticky routing, and never mutate the front. Compact rarely, in one step. Do not toggle tools, images, or reasoning settings. Use a long TTL when tool runs exceed the default. Monitor cached-token ratios.

**Q4. Explain how constrained decoding guarantees valid JSON, and its costs.**
Compile the schema to an automaton (FSM for regular subsets, PDA or Earley for CFGs). At every step compute the vocabulary mask of tokens that keep the parser in a viable state and set the others to −inf. Costs: mask computation time (XGrammar precomputes context-independent tokens and overlaps with GPU work; llguidance uses an Earley parser with about 50 µs per token), grammar compile latency (cache by schema hash), and possible quality degradation when the constraint pushes the model off-distribution. Mitigate by putting free-form reasoning fields first.

**Q5. Why might an agent client ignore `function_call_arguments.delta` events?**
Arguments are not actionable until complete. Partial JSON may be invalid and you must never execute on it. Buffering until `output_item.done` is simpler and correct. Only parse partials (with a tolerant parser) for UI previews.

**Q6. Write the retry policy for an LLM client.**
- Retry 408/429/5xx/529/network/idle-timeout. Do not retry 4xx validation, auth, or context-length errors.
- Exponential backoff with full jitter, capped (e.g. base 200 ms, cap 30 s, at most 4–5 attempts). Honour `Retry-After`.
- Use a fleet-wide retry budget and per-request deadlines.
- For streams, retry only if nothing irreversible happened. Never replay executed tool calls.
- Log every attempt with the request ID.

**Q7. SSE vs WebSockets for an agent product?**
- SSE: simple, works through most proxies, one-way, a new request per turn, and HTTP/2 multiplexes it well.
- WebSockets: bidirectional, persistent. They avoid resending context each turn (incremental items plus `previous_response_id` against in-memory state), allow prewarm, and multiplex streams. Costs: sticky load balancing, connection-lifetime management, reconnection logic, harder debugging, and proxy and firewall issues.
- Use WebSockets for long tool-heavy loops and keep SSE as a fallback, as Codex does.

**Q8. A gateway sits in front of OpenAI and Anthropic. What breaks if it normalizes to Chat Completions?**
- Anthropic `cache_control` breakpoints and thinking signatures.
- OpenAI reasoning items and encrypted content, built-in tools, and `previous_response_id`.
- Provider-specific usage fields (cached tokens).
- Streaming event semantics.

Prefer pass-through for native APIs plus a thin common envelope for auth, logging, and quotas, or translate carefully and test round-trips.

**Q9. How do you make tool side effects safe under retries and crashes?**
Derive an idempotency key from `(session, call_id)`. Keep a durable log of tool executions. On replay, return the recorded result. Make external calls idempotent with provider idempotency keys. Separate the *decision* (model output) from the *effect* (executor), with an approval step for irreversible actions.

**Q10. When should a router send a request to a cheaper model, and how do you validate it?**
Send it when the task class has a verifier (schema validity, unit tests, exact match) or low stakes, and cascade on failure. Train a router or set thresholds from offline evals on your traffic distribution. Validate with A/B tests on task success, cost per *successful* task, and latency, not per-call accuracy. Keep sessions sticky to avoid cache loss.

**Q11. How are input tokens for a cached prefix billed, and why does that matter for agent economics?**
Cache reads are discounted heavily (Anthropic 0.1×; OpenAI's cached-input discount is model-dependent and large on recent models). Writes may carry a premium (Anthropic 1.25×/2×). Agents re-send growing contexts, so without caching cost is quadratic in turns. With caching it is roughly linear in new tokens plus a small read fee on the prefix. A 5–10× cost difference per task is common.

**Q12. What is the purpose of `parallel_tool_calls`, and what can go wrong?**
It lets the model emit several independent calls in one turn, such as reading three files, which cuts round trips. Risks: dependent calls issued in parallel (write then read), race conditions on shared state, and the ordering of returned outputs. Every `call_id` must get an output. Executors should serialize mutating tools or use per-resource locks.

---

## 11. Hands-on mini-projects

### H1. Tiny SSE parser + partial tool-call assembler (Python, about 60 lines)

```python
# sse.py: spec-compliant-enough SSE parser + Responses tool-call assembler
import json, codecs

def sse_events(byte_chunks):
    dec = codecs.getincrementaldecoder("utf-8")()
    buf, event, data = "", None, []
    for chunk in byte_chunks:
        buf += dec.decode(chunk)
        while "\n" in buf:
            line, buf = buf.split("\n", 1)
            line = line.rstrip("\r")
            if line == "":                      # dispatch
                if data:
                    yield event or "message", "\n".join(data)
                event, data = None, []
            elif line.startswith(":"):
                continue                        # comment / keepalive
            else:
                field, _, value = line.partition(":")
                value = value[1:] if value.startswith(" ") else value
                if field == "event": event = value
                elif field == "data": data.append(value)

def assemble(events):
    calls = {}                                  # output_index -> {"name","args"}
    for ev, data in events:
        if data == "[DONE]": break
        obj = json.loads(data)
        t = obj.get("type", ev)
        if t == "response.output_item.added" and obj["item"]["type"] == "function_call":
            calls[obj["output_index"]] = {"name": obj["item"]["name"], "args": ""}
        elif t == "response.function_call_arguments.delta":
            calls[obj["output_index"]]["args"] += obj["delta"]
            # optional: preview via partial JSON parser here (never execute)
        elif t == "response.output_item.done" and obj["item"]["type"] == "function_call":
            c = calls.pop(obj["output_index"])
            yield c["name"], json.loads(obj["item"]["arguments"])   # authoritative copy
        elif t == "response.output_text.delta":
            print(obj["delta"], end="", flush=True)
```

Tests to write: events split mid-line, mid-UTF-8 character (split "é" across chunks), `\r\n` line endings, multi-line `data:`, `:` keepalives, two interleaved parallel calls. Then compare with Codex's parser in `codex-rs/codex-api/src/sse/responses.rs`.

### H2. Cache-hit experiment against a real API

Send 10 turns of a growing conversation with a 5k-token stable system prompt and log `cached_tokens`. Then (a) add a timestamp at the top, (b) shuffle tool order, (c) drop the oldest turn each time. Plot the cache ratio per variant.

### H3. Constrained decoding by hand

Using HF `transformers` with a tiny model, implement a `LogitsProcessor` that allows only tokens keeping a regex `\{"ok": (true|false)\}` viable (use `interegular` or a hand-written DFA over characters, then precompute token→next-state). Compare the speed to `xgrammar`'s HF integration.

### H4. Mini gateway

Write a FastAPI proxy with a Redis token bucket per API key (Lua script), a primary→fallback model list, a circuit breaker, full-jitter retries, and a per-request JSON log line (`tenant, model, input_tokens, cached_tokens, output_tokens, latency, attempt`). Load-test with `hey` or `vegeta`, inject 30% 503s upstream, and verify the retry budget caps amplification.

### H5. Read Codex

Trace one turn: `core/src/client.rs` (`ModelClientSession`, prewarm, incremental continuation) → `codex-api/src/endpoint/responses_websocket.rs` → `codex-api/src/sse/responses.rs`. Write down every condition that forces a non-incremental request and explain why each one would break server-side state.

---

## 12. Sources

- OpenAI Responses API reference: https://platform.openai.com/docs/api-reference/responses
- OpenAI migrate to Responses guide: https://platform.openai.com/docs/guides/migrate-to-responses
- OpenAI reasoning models / encrypted reasoning: https://platform.openai.com/docs/guides/reasoning
- OpenAI function calling: https://platform.openai.com/docs/guides/function-calling
- OpenAI structured outputs: https://platform.openai.com/docs/guides/structured-outputs
- OpenAI streaming events: https://platform.openai.com/docs/api-reference/responses-streaming
- OpenAI prompt caching guide: https://developers.openai.com/api/docs/guides/prompt-caching
- OpenAI Prompt Caching 201 cookbook: https://developers.openai.com/cookbook/examples/prompt_caching_201
- OpenAI WebSocket mode: https://developers.openai.com/api/docs/guides/websocket-mode
- OpenAI, "Speeding up agentic workflows with WebSockets": https://openai.com/index/speeding-up-agentic-workflows-with-websockets/
- Anthropic Messages API: https://platform.claude.com/docs/en/api/messages
- Anthropic tool use: https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview
- Anthropic prompt caching: https://platform.claude.com/docs/en/build-with-claude/prompt-caching
- Anthropic extended thinking: https://platform.claude.com/docs/en/build-with-claude/extended-thinking
- Anthropic streaming: https://platform.claude.com/docs/en/build-with-claude/streaming
- Anthropic pricing: https://platform.claude.com/docs/en/about-claude/pricing
- SSE spec (WHATWG HTML): https://html.spec.whatwg.org/multipage/server-sent-events.html
- Outlines paper: https://arxiv.org/abs/2307.09702
- XGrammar paper: https://arxiv.org/abs/2411.15100
- llguidance: https://github.com/guidance-ai/llguidance
- AWS, "Exponential backoff and jitter": https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/
- Google SRE book, "Handling Overload": https://sre.google/sre-book/handling-overload/
- RouteLLM: https://arxiv.org/abs/2406.18665
- LiteLLM routing: https://docs.litellm.ai/docs/routing
- OpenRouter provider routing: https://openrouter.ai/docs/features/provider-routing
- Portkey gateway: https://github.com/Portkey-AI/gateway
- Codex sources: `codex-rs/codex-api/src/common.rs`, `codex-rs/codex-api/src/sse/responses.rs`, `codex-rs/codex-api/src/endpoint/responses_websocket.rs`, `codex-rs/core/src/client.rs`, `codex-rs/codex-client/src/retry.rs`, `codex-rs/model-provider-info/src/lib.rs`
