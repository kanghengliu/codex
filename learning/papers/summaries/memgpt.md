# MemGPT: Towards LLMs as Operating Systems

**Citation:** Charles Packer, Sarah Wooders, Kevin Lin, Vivian Fang, Shishir G. Patil, Ion Stoica, Joseph E. Gonzalez. 2023. arXiv [2310.08560](https://arxiv.org/abs/2310.08560). The project became **Letta**.
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
Fixed context windows limit long conversations and large-document analysis. Simply extending context
costs quadratic compute, and models use long context poorly anyway (citing Lost in the Middle).

## Core method
"Virtual context management", modeled on OS virtual memory and paging:

```
┌────────────────────── Main context (prompt tokens) ─────────────────────┐
│ System instructions (read-only) │ Working context (editable facts) │ FIFO queue (recent msgs + recursive summary) │
└──────────────────────────────────────────────────────────────────────────┘
        ▲  page in (search results)                │ evict / summarize (on memory pressure)
        │                                          ▼
┌─────────── External context ───────────┐
│ Recall storage (full message history)   │
│ Archival storage (vector DB of documents)│
└──────────────────────────────────────────┘
```

- The LLM manages its own memory with **function calls**: `working_context.append/replace`,
  `recall_storage.search`, `archival_storage.insert/search` (paginated).
- A **queue manager** emits a "memory pressure" system alert once prompt tokens pass a warning threshold
  (the paper's example is 70% of the window) and evicts and recursively summarizes the oldest messages when the window overflows.
- **Control flow**: events (user message, system alert, timer) trigger the LLM. Function calls can request
  `heartbeat` chaining, so the agent can take several steps before yielding, like interrupts.

## Key results
- Multi-session chat: better **consistency** (Deep Memory Retrieval task) and **engagement**
  (conversation openers using recalled facts) than fixed-context baselines.
- Document QA and nested key-value retrieval: performance stays stable as the number of documents grows,
  while fixed-context baselines degrade once they truncate. Paging lets MemGPT do multi-hop KV lookups
  that baseline GPT-4 fails.

## Limitations
- It depends on the model being good at function calling and at memory management decisions. Weaker models
  mismanage memory.
- Retrieval quality limits recall, and summaries are lossy.
- Extra LLM calls add latency and cost. Paging adds turns.

## How this shows up in Codex / Claude Code / opencode
- **Compaction is MemGPT's recursive summary.** Codex's `codex-rs/core/src/compact.rs` replaces history
  with a handoff summary using `prompts/templates/compact/prompt.md` ("CONTEXT CHECKPOINT COMPACTION…
  create a handoff summary for another LLM"). Auto-compaction triggers on a token budget
  (`compact_token_budget.rs`), the counterpart of the "memory pressure" alert. Claude Code `/compact`
  and opencode's auto-compaction are the same idea.
- **Agent-driven memory tools**: Codex has `get_context_remaining` and `new_context_window` handlers
  (`core/src/tools/handlers/`). The model itself can inspect its budget or reset context, as in MemGPT's
  self-managed memory. See also the P1 "Context as a Tool" (2512.22087).
- **Tiered storage**: AGENTS.md and CLAUDE.md act as read-only system context. `memories/` acts as an archival
  store. The rollout files (`rollout/`) and history act as recall storage that can be resumed.
- **Retained tool outputs** (`compact_retained_tool_outputs.rs`) decide what survives eviction, like
  MemGPT's working-context policy.

## Interview soundbites
- "MemGPT treats the context window like RAM and external stores like disk. The LLM pages its own memory
  with tool calls."
- "Compaction in Codex and Claude Code is MemGPT's recursive summarization, triggered by a token-budget
  'memory pressure' signal."
- "Bigger context windows do not remove the need for memory management, because attention quality and
  cost still degrade."

## Questions an interviewer might ask
1. **When should an agent compact vs. retrieve?** Compact when history is mostly done work whose details
   are not needed, keeping decisions, open TODOs, and file paths. Retrieve when specific past facts are
   needed verbatim (exact error messages, user preferences).
2. **What gets lost in summarization, and how do you mitigate it?** Exact identifiers, numbers, partial
   diffs, and constraints. Mitigate with structured summary templates, keeping recent turns verbatim, keeping
   key tool outputs, and letting the agent re-read files instead of relying on memory.
3. **Why let the model manage memory rather than a fixed heuristic?** The model knows what matters for the
   task. The downside is that it is unreliable and costs tokens. Hybrids use a heuristic trigger plus
   model-written summaries.
4. **How does prompt caching interact with memory management?** Rewriting early context invalidates the
   cached prefix, so append-only histories are cache-friendly and compaction resets the cache. Compact
   rarely and at clear boundaries.
