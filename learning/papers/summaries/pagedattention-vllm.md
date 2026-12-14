# Efficient Memory Management for Large Language Model Serving with PagedAttention (vLLM)

**Citation:** Woosuk Kwon, Zhuohan Li, Siyuan Zhuang, Ying Sheng, Lianmin Zheng, Cody Hao Yu, Joseph E. Gonzalez, Hao Zhang, Ion Stoica. SOSP 2023. arXiv [2309.06180](https://arxiv.org/abs/2309.06180).
**Related (P1):** Orca (OSDI 2022, continuous batching), SGLang/RadixAttention [2312.07104](https://arxiv.org/abs/2312.07104).
**Tier:** P0 · **Reading time:** about 60 min (sections 1–4).

## Problem
LLM serving is **memory-bound by the KV cache**. On a 13B model on a 40GB A100, weights take about 65% of memory
and KV cache about 30%. Existing systems pre-allocate **contiguous** KV memory per request at the max length,
which causes internal fragmentation (unused reserved slots), external fragmentation, and no sharing. Only
**20.4%–38.2%** of KV memory held actual token states. Less usable memory means smaller batches, which means lower throughput.

## Core method: OS virtual memory for the KV cache

```
Request A logical blocks:  [L0][L1][L2]          Block table A: L0→P7, L1→P1, L2→P3
Request B logical blocks:  [L0][L1]              Block table B: L0→P7 (shared prefix, refcount=2), L1→P5
Physical KV blocks (GPU):  P0 P1 P2 P3 P4 P5 P6 P7 ...   (fixed-size, e.g., 16 tokens each)
```

- **PagedAttention kernel**: attention computed block-wise over **non-contiguous** physical blocks found
  through a per-sequence **block table** (like page tables).
- **Allocate on demand**: a new block only when the previous one fills, so waste is limited to the last
  partial block per sequence ("near-zero waste").
- **Sharing with copy-on-write**: parallel sampling, beam search, and shared prompt prefixes map logical
  blocks to the same physical blocks with reference counts. A copy happens only when a sequence writes to a
  shared block.
- **Preemption**: when memory runs out, evict all blocks of a sequence (all-or-nothing), then either **swap**
  them to CPU or **recompute** later (recompute is cheap: prompt plus generated tokens are prefilled in one pass).
- Scheduler: FCFS with **iteration-level (continuous) batching**, from Orca.

## Key results
- **2–4× higher throughput** at the same latency vs. FasterTransformer and Orca. Gains are larger with longer
  sequences, larger models, and complex decoding (beam search, parallel sampling).
- Memory saved by sharing (Alpaca trace): **6.1–9.8% for parallel sampling, 37.6–55.2% for beam search**
  (ShareGPT: 16.2–30.5% and 44.3–66.3%).

## Limitations
- The indirection adds kernel overhead (**20–26% higher attention-kernel latency** than FasterTransformer's kernel), offset by larger batches.
- Block size trade-off: bigger blocks give better kernel efficiency but more fragmentation.
- Prefix sharing in the original paper had to be declared explicitly. Automatic prefix caching came
  later (vLLM APC, SGLang RadixAttention).

## How this shows up in Codex / Claude Code / opencode
- **Why prompt caching exists and why agent harnesses care**: an agent turn re-sends the whole conversation
  each step. Provider-side prefix caching (built on paged or radix KV caches) makes the repeated prefix cheap
  and fast, *if the prefix is stable*. Codex keeps history **append-only** and puts stable content (system
  prompt, tool specs, AGENTS.md) first. Compaction (`core/src/compact*.rs`) is a deliberate cache reset.
  Changing tool definitions mid-session also breaks the cache, which is one reason deferred tool loading
  (`tool_search`) is designed carefully.
- **Cost model for agents**: input tokens dominate agent cost. Cache hits are billed at a large discount by
  OpenAI and Anthropic *(pricing details vary; check provider docs)*.
- **Self-hosting**: Codex supports local providers (`ollama/`, `lmstudio/` crates, OpenAI-compatible
  endpoints), which are typically served by vLLM, SGLang, or llama.cpp.

## Interview soundbites
- "PagedAttention is virtual memory for the KV cache: fixed-size blocks, block tables, copy-on-write sharing."
- "Contiguous pre-allocation wasted 60–80% of KV memory. Paging brings waste near zero, so batches are bigger
  and throughput is 2–4× higher."
- "Agent loops resend a growing prefix every step. Prefix caching is what makes them affordable, so keep
  prompts append-only."
- "Continuous batching (Orca) plus paged KV (vLLM) plus radix prefix sharing (SGLang) is the modern serving stack."

## Questions an interviewer might ask
1. **Why is LLM decoding memory-bound, and why does KV memory limit throughput?** Each decode step reads
   all weights plus the KV cache for one token per sequence. Throughput comes from batching, and batch size
   is limited by KV memory.
2. **Explain copy-on-write in vLLM.** Multiple sequences point at the same physical block (refcount > 1).
   When one needs to append to that block, vLLM allocates a new block, copies, decrements the refcount, and
   updates that sequence's block table.
3. **Swap vs. recompute on preemption?** Swap costs PCIe bandwidth and CPU memory. Recompute costs
   prefill FLOPs but is fast because it is one batched forward pass. Small blocks favor recompute.
4. **How would you design an agent harness to maximize cache hits?** Keep a stable system prompt and tools
   first, append-only history, avoid timestamps and nondeterminism early in the prompt, batch tool-schema
   changes, compact rarely, and reuse session or cache keys.
