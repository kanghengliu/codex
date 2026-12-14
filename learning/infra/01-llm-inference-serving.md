# 01 — LLM Inference Serving (for agent engineers)

> Verified against public sources as of 2026-12-14. The numbers here are meant to teach. Re-check anything vendor-reported before quoting it in an interview as current.

## TL;DR

- **Generation has two phases.** *Prefill* processes the whole prompt in parallel, so it is **compute-bound**. *Decode* produces one token per step per sequence and must re-read every weight and the whole KV cache each step, so it is **memory-bandwidth-bound**. Most serving optimizations either move decode toward compute-bound (batching, speculative decoding) or avoid prefill work entirely (prefix caching, KV reuse).
- **The KV cache is the scarce resource.** For a Llama-3-70B-class model (80 layers, 8 KV heads via GQA, head_dim 128) in FP16, the cache costs about **320 KiB per token**: 2.5 GiB for an 8k-token sequence and 40 GiB at 128k. Batch size, and therefore throughput, is limited by how many KV blocks fit in HBM.
- **vLLM's PagedAttention** applies OS-style paging to the KV cache. Fixed-size blocks and a block table remove fragmentation and allow copy-on-write sharing. **Continuous batching** (Orca's iteration-level scheduling) lets requests join and leave the batch at every decode step.
- **Prefix caching** (SGLang RadixAttention, vLLM automatic prefix caching) reuses the KV of shared prefixes. **Chunked prefill** stops long prompts from stalling decodes. **Disaggregated prefill/decode** (DistServe, Mooncake, NVIDIA Dynamo) runs the two phases on separate GPU pools and ships KV between them.
- **Speculative decoding** (draft model, Medusa, EAGLE-1/2/3) spends spare compute to emit several tokens per weight-read. **Quantization** (AWQ, GPTQ, FP8, INT4) cuts the bytes moved per step.
- **Agents are a distinct workload.** They have long, mostly-shared prefixes (system prompt, tools, repo context), many short turns, append-only history, and pauses for tool execution that last from seconds to minutes. Cache hit rate, KV retention and offload across those pauses, and cache-aware routing matter more than peak tokens/sec.

---

## 1. Transformer inference from first principles

### 1.1 Autoregressive generation

A decoder-only transformer computes `p(x_t | x_<t)`. To generate N tokens:

```
prefill:  run the model on prompt tokens x_1..x_P in parallel -> logits for x_{P+1}, plus K,V for every layer and position
decode:   for t = P+1 .. P+N:
             run the model on ONE new token, attending to the cached K,V of all previous positions
             append that token's K,V to the cache
             sample the next token
```

Without a KV cache, step t would recompute K,V for all t previous tokens, which is O(t) work per step and O(N²) in total. With the cache, each step does O(1) projection work plus an O(t) attention read.

### 1.2 FLOPs and bytes per token

For a dense model with N parameters:

- **FLOPs per token (forward):** about `2N` for the matmuls (one multiply-add per parameter), plus attention, `≈ 4 · n_layers · d_model · context_len` (QKᵀ and AV).
- **Bytes read per decode step:** every weight once (`N × bytes_per_param`), plus the KV cache of every sequence in the batch.

**Arithmetic intensity** (AI) is FLOPs per byte moved. A GPU has a *ridge point* `peak_FLOPs / peak_bandwidth`. A kernel below the ridge is memory-bound and one above it is compute-bound.

| GPU (dense BF16) | Peak TFLOPS | HBM BW | Ridge (FLOP/byte) |
|---|---|---|---|
| A100 80GB SXM | ~312 | ~2.0 TB/s | ~156 |
| H100 SXM | ~989 | ~3.35 TB/s | ~295 |
| H200 | ~989 | ~4.8 TB/s | ~206 |
| B200 | ~2,250 | ~8 TB/s | ~280 |

(Spec-sheet numbers. Achieved figures are usually 60–80% of them.)

**Decode with batch size B.** A weight matmul `[B × d] · [d × d']` does `2·B·d·d'` FLOPs and reads `2·d·d'` bytes of FP16 weights, so **AI ≈ B**. At B=1, AI is about 1 against a ridge near 300: the GPU spends almost all of its time waiting on HBM. Weight matmuls would only become compute-bound at a batch of around 300.

**The attention part of decode does not amortize this way.** Each sequence reads its own KV cache, so batching adds no reuse. With GQA the K/V for one KV head serves `g = n_q_heads / n_kv_heads` query heads, which gives AI ≈ g (8 for Llama-3-70B). Attention in decode is memory-bound at any batch size. As contexts grow, KV reads dominate weight reads, which is why long-context agent traffic suffers.

**Prefill with P tokens.** AI ≈ P for the weight matmuls, so prompts longer than a few hundred tokens are compute-bound. That is good: prefill uses the tensor cores efficiently.

### 1.3 Worked latency floors (Llama-3-70B, FP16, 8×H100, TP=8)

- Weights: 70.6B × 2 B ≈ **141 GB**, about 17.6 GB per GPU.
- **Decode floor (B=1):** each step reads 17.6 GB per GPU at 3.35 TB/s, which is **≈ 5.3 ms/token**, or roughly 190 tok/s for a single stream as a theoretical maximum. Real systems reach about 15–30 ms/token because of all-reduce latency (2 per layer × 80 layers), kernel launch overhead, sampling, and the scheduler.
- **Prefill of 8k tokens:** 2 × 70.6e9 × 8192 ≈ 1.16 PFLOP for the matmuls, plus causal attention of about `2 · n_layers · d · P²` ≈ 2·80·8192·8192² ≈ 0.09 PFLOP. At 8 × 989 TFLOPS × ~50% MFU ≈ 4 PFLOP/s effective, that takes **≈ 0.3 s**. The two phases behave very differently: an 8k prompt costs about as much GPU time as 50 or more decode steps.

**Interview soundbite:** "Decode latency is about weight bytes divided by bandwidth at small batch. Throughput comes from batching until KV memory or the latency SLO stops you. Prefill latency is about FLOPs divided by achievable compute."

---

## 2. KV cache sizing

### 2.1 Formula

```
KV bytes per token = 2 (K and V) × n_layers × n_kv_heads × head_dim × bytes_per_elem
```

### 2.2 Worked example: 70B with GQA (Llama-3-70B shape)

| Param | Value |
|---|---|
| n_layers | 80 |
| d_model | 8192 |
| n_q_heads | 64 |
| n_kv_heads | 8 (GQA group size 8) |
| head_dim | 128 |
| dtype | FP16 (2 bytes) |

```
per token = 2 × 80 × 8 × 128 × 2 B = 327,680 B ≈ 320 KiB
8k   context:   8,192 × 320 KiB ≈ 2.5 GiB per sequence
32k  context:  32,768 × 320 KiB ≈ 10 GiB
128k context: 131,072 × 320 KiB ≈ 40 GiB  (about the size of one H100 at FP16, for ONE sequence)
```

**Without GQA** (MHA, 64 KV heads) the cost is 8× higher: 2.5 MiB/token, or 20 GiB for an 8k sequence. This is the reason GQA, MQA, and DeepSeek's MLA exist. MLA stores a compressed latent (≈ 512 + 64 dims per layer) instead of per-head K/V, which reduces KV by roughly an order of magnitude compared with GQA.

### 2.3 How many concurrent sequences fit?

8×H100 = 640 GB HBM.
- Weights take 141 GB.
- Activations, CUDA graphs, NCCL buffers, and fragmentation reserve take about 10% (64 GB).
- About **435 GB** remains for KV, which is ≈ 1.39M tokens at 320 KiB/token.

| Avg context | Max concurrent seqs (FP16 KV) | With FP8 KV |
|---|---|---|
| 2k | ~680 | ~1,360 |
| 8k | ~170 | ~340 |
| 32k | ~42 | ~85 |
| 128k | ~10 | ~21 |

**Takeaway:** long-context agent sessions shrink the batch, and a smaller batch lowers throughput per GPU (decode AI ≈ B). The levers are FP8/INT8 KV (2× capacity), prefix sharing (one copy for N sessions), KV offload to CPU or SSD between turns, and MLA-style architectures.

### 2.4 Throughput model

At steady state with batch B, step time is

```
t_step ≈ (W_bytes + Σ_i KV_bytes_i) / BW_eff  +  comm + overhead
throughput ≈ B / t_step
```

As B grows, weight reads amortize, but the KV term grows linearly with B × context. Eventually t_step grows linearly in B and throughput levels off, or you run out of HBM first.

---

## 3. PagedAttention and vLLM

### 3.1 The problem

Early servers (FasterTransformer, the first HF TGI) reserved a contiguous KV buffer sized to `max_seq_len` for each request. The vLLM paper (Kwon et al., SOSP 2023) measured that only **20–38%** of the KV memory in such systems held actual token state. The rest was lost to:
- **Internal fragmentation:** space reserved for tokens that were never generated.
- **External fragmentation:** gaps between buffers of different sizes.
- **No sharing:** parallel sampling and beam search duplicated the prompt KV.

### 3.2 The mechanism

- The KV cache is split into **fixed-size blocks** (for example 16 tokens × all layers × KV heads).
- Each sequence has a **block table** mapping logical block i to a physical block, like a page table.
- A custom attention kernel gathers K/V by following the block table, so physical blocks need not be contiguous.
- Blocks are **reference-counted**. Forks (n>1 sampling, beam search, shared prefix) share blocks, and a write to a shared last block triggers **copy-on-write**.
- Waste is limited to under one block per sequence. The paper reports **2–4× throughput** over FasterTransformer and Orca at equal latency.

```mermaid
flowchart LR
  subgraph Logical["Seq A logical blocks"]
    L0[blk0: tok 0-15] --> L1[blk1: tok 16-31] --> L2[blk2: tok 32-40]
  end
  subgraph Physical["GPU KV pool"]
    P7[phys 7]:::shared
    P3[phys 3]
    P9[phys 9]
  end
  L0 --> P7
  L1 --> P3
  L2 --> P9
  B0[Seq B blk0, same prefix] --> P7
  classDef shared fill:#ffd;
```

### 3.3 Preemption

When the pool runs out mid-decode, vLLM **preempts** sequences. It either *swaps* their blocks to CPU or *recomputes* them later by re-prefilling. Recompute is often cheaper because prefill is compute-efficient. Interviewers like asking about this trade-off.

### 3.4 vLLM V1 (2025+)

The V1 engine rewrite brought:
- A unified scheduler that treats prefill and decode tokens alike (a "token budget" per step), which gives chunked prefill naturally.
- Prefix caching on by default with near-zero overhead.
- Persistent batches.
- A separate process for the API server and detokenization, so the GPU loop is not blocked by Python.

Use V1 behaviour as your mental model. The vLLM blog and docs are the source of truth.

---

## 4. Continuous batching (Orca)

**Static batching** waits for a batch to form, runs every sequence until the longest finishes, and only then admits new work. Short requests wait on long ones (head-of-line blocking), and slots sit idle after their sequence finishes.

**Orca (Yu et al., OSDI 2022)** introduced **iteration-level scheduling**: the scheduler decides batch membership at every forward pass. A finished sequence leaves immediately and a waiting request joins at the next step. Orca also introduced *selective batching*: token-parallel ops (matmuls) are batched across sequences with different lengths by flattening tokens, while attention runs per sequence.

```
time →   step1 step2 step3 step4 step5
slot0:   A     A     A(done) D    D
slot1:   B     B     B     B     B
slot2:   C     C(done) E   E     E
```

The prefill/decode mix becomes the next issue: a new request's prefill in step k makes everyone's step k slower, which shows up as a latency spike for running decodes. Chunked prefill addresses that.

---

## 5. Prefix caching: SGLang RadixAttention and vLLM APC

### 5.1 RadixAttention (SGLang, Zheng et al. 2023/2024)

- All cached KV lives in a **radix tree** keyed by token sequences. Edges hold token spans and nodes point to KV blocks.
- When a request arrives, the server does a **longest-prefix match**, reuses those KV blocks, and prefills only the suffix.
- Nodes are evicted LRU when memory is needed. Nodes referenced by running requests are pinned.
- **Cache-aware scheduling:** SGLang sorts the waiting queue by matched-prefix length. A longest-shared-prefix-first order approximates DFS over the tree and maximizes hits, with a fairness caveat.
- This works for few-shot prompts, multi-turn chat, tree-of-thought, and agent loops without any user annotation.

### 5.2 vLLM Automatic Prefix Caching (APC)

- Each full block is identified by `hash(parent_block_hash, tokens_in_block, extra_keys such as LoRA ID and multimodal hashes)`. That makes it a **hash chain**: a block hit implies the whole prefix before it matched.
- A global hash-to-block map is checked when a request is scheduled. Freed blocks stay in an evictable LRU list until they are reused.
- Partial last blocks are not cached. Hit granularity is the block size, usually 16 tokens.

### 5.3 Why it matters (worked agent example)

A coding agent turn has a system prompt and tool schemas of 12k tokens, then conversation history that grows by about 2k tokens per turn (tool output plus assistant message). Over 40 turns:

```
Without prefix caching, total prefill tokens:
  Σ_{i=0}^{39} (12k + 2k·i) = 40·12k + 2k·(39·40/2) = 480k + 1,560k = 2.04M tokens
With perfect prefix caching (only new tokens per turn):
  12k + 39·2k = 90k tokens        → ~23× less prefill compute
```

TTFT per turn is close to flat with caching. Without it, TTFT grows linearly with turn number, and turn 40 prefills 90k tokens, which is several seconds on the 8×H100 example above.

**What breaks prefix hits:**
- Anything that changes early tokens: a timestamp in the system prompt, reordered tool definitions, non-deterministic JSON key order, an injected "current directory listing" placed early.
- Routing the same session to a different replica, since each replica's cache is local. This is why cache-aware routing (§7) exists, and why Codex sends a session-stable `prompt_cache_key`.

---

## 6. Chunked prefill

**Problem:** a 32k-token prefill entering a continuous batch makes that iteration take hundreds of milliseconds, so every running decode stalls and inter-token latency (ITL) spikes.

**Mechanism (Sarathi / Sarathi-Serve, Agrawal et al. 2023/2024):**
- Split each prefill into chunks of C tokens (for example 512–2048).
- Each iteration has a **token budget**, such as 2048 tokens: all running decodes (one token each) plus one or more prefill chunks to fill it ("stall-free batching").
- Decodes, which are memory-bound, *piggyback* on the compute-bound prefill chunk. The GPU stays busy and each step's duration is bounded.

**Trade-offs:**
- Smaller chunks give smoother ITL but lower prefill efficiency, because attention to earlier chunks re-reads their KV and per-step overhead grows. TTFT for long prompts goes up.
- Chunk size is the knob for TTFT vs ITL.

---

## 7. Disaggregated prefill/decode

### 7.1 Why

Prefill and decode interfere when colocated. They also want different parallelism: prefill favours high TP for compute, decode favours large batches and memory. Different SLOs apply as well: TTFT for prefill, TPOT for decode.

**DistServe (Zhong et al., OSDI 2024)** puts the phases on separate GPU pools, tunes parallelism for each, and optimizes **goodput**, the request rate served within both TTFT and TPOT SLOs. It reports up to 7.4× more requests, or 12.6× tighter SLOs, compared with colocated baselines.

### 7.2 Mechanism

```mermaid
flowchart LR
  C[Client] --> R[Router<br/>KV-aware]
  R --> P1[Prefill pool<br/>high TP, compute-bound]
  P1 -- KV transfer<br/>NVLink / RDMA --> D1[Decode pool<br/>big batch, memory-bound]
  D1 --> C
  P1 -.-> KVS[(KV store:<br/>CPU DRAM / SSD<br/>Mooncake-style)]
  KVS -.-> P1
```

- **KV transfer cost:** 8k tokens × 320 KiB = 2.5 GiB. Over 400 Gb/s RDMA (≈ 50 GB/s) that is about **50 ms**, small next to a ~300 ms prefill. It is pipelined layer by layer.
- **Mooncake (Moonshot AI, Kimi; FAST 2025 best paper)** is a **KVCache-centric** architecture. A disaggregated KV pool uses the idle CPU DRAM and SSD of the GPU cluster. A global scheduler ("Conductor") picks the prefill node by prefix-cache hit and load, and there is early rejection under overload. Mooncake reported large capacity gains on Kimi's long-context traffic and powers Kimi in production.
- **NVIDIA Dynamo (GTC 2025):**
  - Datacenter-scale, engine-agnostic orchestration over vLLM, SGLang, and TensorRT-LLM.
  - A **KV-aware Smart Router** sends each request to the worker with the highest KV overlap rather than round-robin.
  - The **Planner** shifts GPUs between prefill and decode pools as load changes.
  - The **KV Block Manager** offloads KV to CPU memory, SSD, or network storage.
  - **NIXL** is the transfer library (RDMA, NVLink, storage).
  - NVIDIA reports about 3× TTFT improvement from KV-aware routing on real R1 queries, plus large vendor-projected gains for DeepSeek-R1 on GB200 NVL72.
- **llm-d** (Red Hat, Google, IBM et al., 2025) is the Kubernetes-native equivalent: vLLM with a prefix-aware inference gateway and disaggregation.

### 7.3 When disaggregation is not worth it

- Short prompts with short outputs: the transfer and scheduling overhead dominate.
- Small clusters: the pools cannot each be sized efficiently.
- A high prefix-cache hit rate already makes prefill tiny, which is often true for agents. Each turn then prefills only a few thousand new tokens.

---

## 8. Speculative decoding

### 8.1 Core idea (Leviathan et al. 2023; Chen et al. 2023)

Decode at small batch is memory-bound and leaves compute idle. To use that compute:
1. A cheap **draft** proposes k tokens.
2. The **target** model verifies all k in **one forward pass**. This costs about the same as one decode step because the step is memory-bound.
3. Proposals are accepted left to right using *rejection sampling*: draft token x is accepted with probability `min(1, p_target(x)/p_draft(x))`. On the first rejection, the next token is resampled from `norm(max(0, p_target − p_draft))`. **The output distribution is exactly the target's**, so the method is lossless.

### 8.2 Expected speedup

If each draft token is accepted independently with probability α, the expected tokens per target pass are

```
E[tokens] = (1 − α^{k+1}) / (1 − α)
α=0.8, k=4: (1 − 0.8^5)/0.2 = (1 − 0.328)/0.2 = 3.36 tokens / pass
α=0.6, k=4: (1 − 0.6^5)/0.4 = 2.31
```

Wall-clock speedup is roughly `E[tokens] / (1 + k·c)`, where c is the draft cost relative to the target. Each draft step costs ~0.05 target steps when the draft is about 20× smaller.

**Batch-size caveat:** at large batch, decode approaches compute-bound and the "free" compute disappears. Speculation can then *reduce* throughput. Production systems turn it down or off under high load (vLLM supports dynamic speculation). A 2026 study (arXiv 2601.11580) found real vLLM gains at large batch smaller than research prototypes suggest.

### 8.3 Variants

| Method | Draft source | Notes |
|---|---|---|
| Draft model | A separate small LM from the same family (e.g. 1B for 70B) | Needs a matching tokenizer. Extra memory. α depends on how well the two align. |
| Prompt lookup / n-gram | Copies spans from the prompt | Free. Very effective for **code editing and RAG**, where output repeats input. Good for agents. |
| Medusa (Cai et al. 2024) | Extra decoding heads on the target's last hidden state predict t+1..t+k; tree attention verifies multiple candidates | No separate model. Heads are fine-tuned. Medusa-2 also fine-tunes the backbone (not lossless versus the original). |
| EAGLE / EAGLE-2 (Li et al. 2024) | Light autoregressive head operating at the *feature* level (second-to-top layer) plus the shifted token; EAGLE-2 uses dynamic draft trees from confidence | Higher acceptance than Medusa. |
| EAGLE-3 (NeurIPS 2025) | Fuses low, mid, and high-level features and drops feature-prediction loss via "training-time test" | Up to 6.5× in the paper and 1.38× throughput at batch 64 in SGLang. Production reports: about 2–3× latency (Vertex/LMSYS) and up to 2.5× in vLLM (Red Hat). |
| MTP (DeepSeek-V3) | Multi-token-prediction modules trained with the model | Reused as a speculative draft at inference. |

---

## 9. Quantization

Fewer bytes per weight means less HBM traffic in decode, and, with low-precision tensor cores, more FLOPs in prefill.

| Scheme | What | Mechanism | Typical use |
|---|---|---|---|
| **GPTQ** (Frantar et al. 2022) | W4/W3, weight-only, post-training | Quantizes weights column by column and uses approximate second-order (Hessian from calibration activations) information to *update the remaining columns* to compensate for error (OBQ-style) | INT4 weights, FP16 activations. Decode speedup from memory savings. |
| **AWQ** (Lin et al., MLSys 2024 best paper) | W4, weight-only | About 1% of weight channels matter disproportionately, identified by **activation** magnitude. Scales those channels up before quantizing (with an equivalent inverse on activations), searched per layer. No backprop or reordering. | Fast, robust INT4. Widely supported (vLLM, TGI, TRT-LLM). |
| **SmoothQuant** | W8A8 | Moves activation outliers into weights with per-channel scaling so both quantize well | INT8 GEMMs |
| **FP8 (E4M3/E5M2)** | W8A8 on Hopper/Blackwell | Native tensor-core FP8 at 2× BF16 FLOPs. Per-tensor or per-channel/block scales. E4M3 for forward. | The default "almost free" production quantization for H100+. DeepSeek-V3 trained in FP8. |
| **FP4 / MXFP4 / NVFP4** | Blackwell | Micro-scaled block formats (shared scale per 16–32 elements) | gpt-oss ships MXFP4 MoE weights. Growing in 2025–26. |
| **KV cache quantization** | FP8/INT8 KV | Halves KV bytes, which doubles concurrent sequences | Very high leverage for long-context agents |

**Pitfalls:**
- Weight-only INT4 *helps decode* (memory-bound) but can *hurt prefill*, because dequantization overhead is significant in compute-bound GEMMs.
- Quality loss is task-dependent. Code and math are more sensitive. Evaluate on *your* agent evals, not on perplexity.

---

## 10. Parallelism

| Type | Splits | Communication | Good for | Cost |
|---|---|---|---|---|
| **Tensor parallel (TP)** (Megatron) | Each matmul across GPUs (column then row parallel) | 2 all-reduces per layer, on the critical path | Lower per-token latency. Model fits. Within an NVLink node. | All-reduce latency × 2 × layers. Bad across nodes. |
| **Pipeline parallel (PP)** | Layers into stages | Point-to-point activations between stages | Models larger than a node. Cross-node. | Bubbles. Adds latency per token (stages are sequential for one token). Needs micro-batching. |
| **Data parallel (DP)** | Replicas | None at inference | Throughput scaling | Memory × replicas |
| **Expert parallel (EP)** | MoE experts across GPUs | **All-to-all** dispatch/combine per MoE layer | Large MoE (DeepSeek-V3: 256 routed experts, 8 active) | Load imbalance (hot experts). All-to-all latency. DeepEP-style kernels. |
| **Sequence/context parallel** | The sequence dimension (ring attention) | KV ring pass | Very long-context prefill | Complexity |

**A typical 2025–26 large-MoE deployment** (the DeepSeek-V3/R1 inference report and SGLang's large-scale EP blog) uses attention with DP plus MLA, experts with EP across many GPUs, and disaggregated prefill/decode with separate EP degrees. Decode uses wide EP (e.g. EP=144/320 in DeepSeek's published setup) so each GPU holds few experts and batches are large.

**MoE math:** a model with 671B total and 37B active parameters (DeepSeek-V3) does about 74 GFLOPs per token of compute, *but* decode must read whichever experts the tokens in the batch route to. At large batch, nearly all experts are touched, so memory traffic is close to "all experts / EP degree" per GPU. That is why EP is wide.

---

## 11. Latency and throughput metrics

| Metric | Definition | Driven by |
|---|---|---|
| **TTFT** (time to first token) | Request arrival → first output token | Queueing + prefill (uncached tokens) + network |
| **TPOT** (time per output token) | (E2E − TTFT) / (N_out − 1), averaged per request | Decode step time, which depends on batch size, KV size, and spec decoding |
| **ITL** (inter-token latency) | Gap between consecutive tokens, as a distribution | Same as TPOT, but shows **jitter** such as prefill interference spikes |
| **E2E latency** | TTFT + TPOT × (N−1) | |
| **Throughput** | Output tok/s (or total tok/s) per GPU or cluster | Batch size |
| **Goodput** | Requests/s (or tokens/s) that **meet SLOs** (e.g. TTFT ≤ 2 s and TPOT ≤ 50 ms at P90) | The metric that matters. DistServe popularized it. |
| **MFU / MBU** | Model FLOPs / bandwidth utilization | Efficiency diagnostics. Decode should be judged by MBU. |

Report percentiles (P50, P90, P99), not means. Note that TPOT averages hide ITL spikes. For agents, also track **time to first tool call** and **cache hit rate** (cached tokens over prompt tokens).

---

## 12. Why agents are a distinct workload

| Property | Chatbot | Coding agent (e.g. Codex CLI) |
|---|---|---|
| Prompt length | 0.5–4k | 10k–200k (tools, AGENTS.md, files, history) |
| Output per call | 300–1000 tokens of prose | Often short: a tool call (50–300 tokens) plus reasoning |
| Calls per task | 1–3 | 10s–100s |
| Prefix reuse across calls | Low–medium | **Very high (>90%)**: append-only history |
| Gaps between calls | Human think time (seconds–minutes) | **Tool execution**: ms (read file) to minutes (test suite, build) |
| Parallelism | Independent users | Sub-agents and parallel tool calls fan out from the *same* prefix |
| Latency sensitivity | TTFT for UX | Total task wall-clock = Σ(TTFT + decode) + Σ tool time |

**Consequences for serving:**

1. **Prefix caching is the primary cost and latency lever.** Providers discount cached input tokens (Anthropic charges 0.1× for cache reads; OpenAI gives a model-dependent cached-input discount) because it saves real prefill FLOPs.
2. **KV retention across tool pauses.** If a `cargo test` runs for 90 s, the session's KV may be evicted from HBM. Options:
   - (a) Recompute on the next turn: costs prefill.
   - (b) Offload to CPU DRAM or SSD and reload. 2.5 GiB at ~25 GB/s PCIe5 takes about 100 ms, cheaper than a 300 ms+ recompute.
   - (c) Pin with a TTL. This is what "1h cache TTL" products sell.
   Mooncake, Dynamo KVBM, and LMCache exist largely for this.
3. **Sticky, cache-aware routing.** Every turn of a session should land on a replica that holds its prefix. Codex sets a session-derived `prompt_cache_key` (see `codex-rs/core/src/client.rs`, `prompt_cache_key()` / `session_derived_cache_key()`) and an `x-codex-turn-state` sticky-routing token. OpenAI's docs say requests are routed by `prompt_cache_key` with a prefix hash as a secondary key.
4. **Many short decodes** mean TTFT, and therefore uncached-prefill latency, dominates per-call latency. Speculative decoding helps a little. Prompt-lookup speculation helps a lot for code edits, where the output copies input.
5. **Fan-out from one prefix.** Parallel sub-agents or `n` samples share prefix blocks through copy-on-write: one KV copy, N tails.
6. **Bursty, correlated load.** RL rollouts and eval sweeps launch thousands of agents at once with identical system prompts. Cache warm-up and admission control matter.
7. **Persistent connections.** OpenAI's Responses **WebSocket mode** (2026) keeps a socket open and sends only new items plus `previous_response_id`, with per-connection in-memory state that also works with `store=false`. OpenAI says Codex moved most of its Responses traffic to it. This cuts per-turn request-construction and transfer overhead; see file 02.

---

## 13. Interview questions (with model answers)

**Q1. Why is decode memory-bound while prefill is compute-bound? Quantify it.**
For a weight GEMM with B tokens in flight, FLOPs = 2·B·params and bytes ≈ 2·params (FP16), so arithmetic intensity ≈ B. An H100's ridge is about 295 FLOP/byte. Decode at B=1 has AI≈1, so the GPU waits on HBM for about 99% of the step. Prefill of P≥~300 tokens has AI≈P, so it is compute-bound. Attention in decode stays memory-bound at any batch because each sequence reads its own KV; GQA raises its AI only to the group size.

**Q2. Size the KV cache for a 70B GQA model at 32k context, and say how many sessions fit on 8×H100.**
2·80·8·128·2 B = 320 KiB/token, so 32k tokens is about 10 GiB per session. 640 GB minus 141 GB of weights minus ~10% overhead leaves about 435 GB, which holds about 42 sessions at FP16 KV and about 85 at FP8 KV. With heavy prefix sharing (one 20k shared prefix plus a 12k unique tail each), effective capacity goes up by about 2.5×.

**Q3. Explain PagedAttention. What does it buy, and what does it cost?**
It splits KV into fixed blocks with per-sequence block tables, like virtual-memory paging. Benefits: under one block of waste per sequence (versus 60–80% waste before), copy-on-write sharing for forks and prefixes, and a much larger effective batch, which gave 2–4× throughput. Costs: an indirection in the attention kernel (gather through the block table, slightly slower than contiguous access), block-size tuning, and scheduler complexity around preemption (swap vs recompute).

**Q4. What is continuous batching, and why did it matter?**
It is iteration-level scheduling (Orca): the batch is recomputed at every forward step, so finished sequences leave and new ones join at once. It removes head-of-line blocking and idle slots of static batching and raises GPU utilization by several times. It introduces prefill/decode interference, which chunked prefill and disaggregation address.

**Q5. Compare RadixAttention with vLLM's hash-based APC.**
Both reuse KV for shared prefixes. Radix keeps an explicit token-trie with LRU eviction of leaves and supports cache-aware queue ordering (longest prefix first). APC identifies blocks by a chained hash of (parent hash, block tokens, extras), so a hit at block i implies the entire prefix matched. It is simpler and integrates with paged blocks, with block-size granularity. Semantically they are equivalent. Radix makes prefix-aware *scheduling* more natural.

**Q6. A customer's agent has a 15k-token system prompt, and the cache hit rate is 5%. Debug it.**
Check, in order:
- Is anything dynamic early in the prompt (timestamp, request ID, randomized tool order, unsorted JSON keys)?
- Are requests from one session routed to different replicas or orgs? Is `prompt_cache_key` set and stable?
- Is the prompt under the provider's minimum cacheable length or breakpoint rules (Anthropic needs explicit `cache_control` breakpoints, has a 20-block lookback, and model-specific minimums of 512–4096 tokens)?
- Is the TTL expiring during long tool runs (5-min default; use the 1h TTL or keepalive)?
- Are tool definitions or images toggled per turn? Tool changes invalidate everything after them.
- Is history being *rewritten* (summarized or truncated at the front) rather than appended?

Measure with `cached_tokens` / `cache_read_input_tokens` in the usage fields.

**Q7. When would you disaggregate prefill and decode, and when not?**
Disaggregate when prompts are long, TTFT and TPOT SLOs are both strict, the scale is large enough to size two pools, and there is a fast interconnect for KV transfer (RDMA or NVLink; 2.5 GiB per 8k prompt takes about 50 ms at 50 GB/s). Avoid it for short prompts, small fleets, or when prefix-cache hit rates already make prefill tiny. Then chunked prefill on colocated workers is simpler.

**Q8. Derive the speculative-decoding speedup, and say when it hurts.**
E[tokens/pass] = (1−α^{k+1})/(1−α). Speedup ≈ E/(1 + k·c_draft). With α=0.8, k=4, and c=0.05, that is about 3.36/1.2 ≈ 2.8×. It hurts at high batch (decode becomes compute-bound, so verifying rejected tokens wastes FLOPs), at low acceptance (creative sampling, high temperature, domain mismatch), and when the draft model's memory reduces the KV budget. For agents, n-gram or prompt-lookup drafts are free and excel at code edits.

**Q9. Is speculative decoding lossless? Prove the key step.**
Yes, with the standard rejection rule. P(output x) = q(x)·min(1, p(x)/q(x)) + P(reject)·p'(x), where p'(x) = max(0, p(x)−q(x))/Z. The first term is min(q,p). Z = Σ max(0, p−q) = 1 − Σ min(p,q) = P(reject). So the total is min(p,q) + max(0, p−q) = p(x).

**Q10. AWQ vs GPTQ vs FP8: which would you deploy for an agent model on H100s?**
FP8 W8A8 (plus FP8 KV) is the default. It has native tensor-core support, roughly 2× compute and half the memory traffic of BF16, and negligible quality loss on most evals. Use INT4 AWQ or GPTQ when memory is the binding constraint (fitting on fewer GPUs, edge). It helps memory-bound decode but costs dequant overhead in prefill and has a higher risk of regressions on code and reasoning. Validate on agent task-success evals, not perplexity.

**Q11. TP vs PP vs EP for serving a 600B MoE?**
- TP within a node for attention: low latency, but all-reduce per layer limits it to NVLink domains.
- EP across nodes for experts: all-to-all per MoE layer. Wide EP keeps each GPU's experts few and batches large. Load balancing is critical.
- PP only if the model will not fit otherwise. It adds per-token latency and bubbles.
- DeepSeek's published setup uses DP-attention plus wide EP, with disaggregated prefill/decode at different EP degrees.

**Q12. What metrics would you put on a dashboard for an agent-serving fleet?**
- Per model and route: TTFT P50/P99 split into queue and prefill, ITL P99, output tok/s per GPU, and goodput at SLO.
- **Prefix-cache hit rate** (cached/prompt tokens), KV utilization and eviction rate, preemptions/s.
- Batch size distribution, spec-decode acceptance rate, error and timeout rates.
- Per tenant: cost per task and tokens per task.
- For agents specifically: time to first tool call, and turns per task.

**Q13. Why does a long tool call (90 s test run) hurt the next turn's latency, and how do you mitigate it?**
The session's KV may be evicted under memory pressure or by TTL, so the next turn re-prefills the full context. Mitigations:
- Tiered KV offload (HBM → DRAM → SSD) with reload faster than recompute.
- Longer or explicit cache TTLs (Anthropic 1h, OpenAI extended retention).
- Session-sticky routing.
- Prewarm: Codex's WebSocket `generate=false` warmup readies request state ahead of the turn.
- Keep the prompt append-only so the cached prefix stays valid.

---

## 14. Hands-on mini-projects

### H1. TTFT vs prompt length, with and without prefix caching (vLLM)

```bash
# GPU box. Small model so it fits anywhere (e.g. Qwen2.5-1.5B-Instruct).
pip install vllm
vllm serve Qwen/Qwen2.5-1.5B-Instruct --max-model-len 32768             # prefix caching ON (V1 default)
vllm serve Qwen/Qwen2.5-1.5B-Instruct --max-model-len 32768 --no-enable-prefix-caching   # baseline
```

```python
# ttft.py: measure TTFT via streaming
import time, json, requests, random, string
URL = "http://localhost:8000/v1/chat/completions"
def prompt(n_words, seed=0):
    random.seed(seed)
    return " ".join("".join(random.choices(string.ascii_lowercase, k=5)) for _ in range(n_words))
def ttft(text, suffix):
    t0 = time.perf_counter()
    r = requests.post(URL, stream=True, json={
        "model": "Qwen/Qwen2.5-1.5B-Instruct", "stream": True, "max_tokens": 16,
        "messages": [{"role": "system", "content": text}, {"role": "user", "content": suffix}]})
    for line in r.iter_lines():
        if line.startswith(b"data: ") and b"content" in line:
            return time.perf_counter() - t0
for n in [500, 2000, 8000, 16000]:
    base = prompt(n)
    cold = ttft(base, "q1")          # first time: full prefill
    warm = ttft(base, "q2")          # same prefix, new suffix: should hit cache
    print(f"{n:>6} words  cold={cold*1000:7.1f}ms  warm={warm*1000:7.1f}ms")
```

Expected: cold TTFT grows roughly linearly, then super-linearly as attention takes over at long lengths. Warm TTFT stays near flat with caching on and matches cold with it off. Then put a timestamp at the *start* of the system prompt and watch the cache hits vanish.

### H2. llama.cpp on a laptop (no big GPU)

```bash
llama-server -m qwen2.5-1.5b-instruct-q4_k_m.gguf -c 16384 --port 8080
# llama.cpp reuses KV for the common prefix with the slot's previous prompt (cache_prompt: true)
```

Use the same script against `/v1/chat/completions` and compare `cache_prompt: true/false` (send it in the body). Record `timings.prompt_n` and `prompt_ms` from the non-streaming response.

### H3. KV calculator

Write `kv.py` that takes a HF `config.json` and prints bytes/token, max concurrent sequences for a given GPU set, and context length. Check it against Llama-3-70B (expect 320 KiB) and DeepSeek-V3 (MLA: `kv_lora_rank` + `qk_rope_head_dim` per layer).

### H4. Speculative decoding simulation

Simulate acceptance with α ∈ {0.5…0.9} and k ∈ {1…8}. Plot E[tokens/pass] and the speedup with c=0.05, and find the optimal k for each α. Then run vLLM with `--speculative-config '{"method":"ngram","num_speculative_tokens":4,"prompt_lookup_max":4}'` on a "rewrite this file with one change" prompt and measure the acceptance rate.

### H5. Batch-size sweep (roofline in practice)

Use `vllm bench serve` (or `benchmarks/benchmark_serving.py`) at request rates 1, 4, 16, 64. Plot output tok/s against P99 ITL, find the knee, and relate it to KV usage in the `/metrics` endpoint (`vllm:gpu_cache_usage_perc`, `vllm:num_requests_waiting`).

---

## 15. Sources

- vLLM / PagedAttention paper (Kwon et al., SOSP 2023): https://arxiv.org/abs/2309.06180
- vLLM V1 announcement: https://blog.vllm.ai/2025/01/27/v1-alpha-release.html
- vLLM automatic prefix caching design: https://docs.vllm.ai/en/latest/design/prefix_caching.html
- Orca (OSDI 2022): https://www.usenix.org/conference/osdi22/presentation/yu
- SGLang / RadixAttention: https://arxiv.org/abs/2312.07104 and https://lmsys.org/blog/2024-01-17-sglang/
- Sarathi-Serve (chunked prefill): https://arxiv.org/abs/2403.02310
- DistServe (OSDI 2024): https://arxiv.org/abs/2401.09670
- Mooncake: https://arxiv.org/abs/2407.00079 and https://github.com/kvcache-ai/Mooncake
- NVIDIA Dynamo architecture: https://docs.nvidia.com/dynamo/latest/architecture/architecture.html
- NVIDIA Dynamo blog: https://developer.nvidia.com/blog/introducing-nvidia-dynamo-a-low-latency-distributed-inference-framework-for-scaling-reasoning-ai-models/
- llm-d: https://llm-d.ai/
- Speculative decoding (Leviathan et al.): https://arxiv.org/abs/2211.17192 ; Chen et al.: https://arxiv.org/abs/2302.01318
- Medusa: https://arxiv.org/abs/2401.10774
- EAGLE: https://arxiv.org/abs/2401.15077 ; EAGLE-2: https://arxiv.org/abs/2406.16858 ; EAGLE-3: https://arxiv.org/abs/2503.01840
- EAGLE-3 in vLLM (Red Hat): https://developers.redhat.com/articles/2025/07/01/fly-eagle3-fly-faster-inference-vllm-speculative-decoding
- EAGLE-3 on Vertex / SGLang (LMSYS): https://lmsys.org/blog/2025-12-01-eagle3-vertex/
- Spec decoding in practice at scale (2026): https://arxiv.org/abs/2601.11580
- GPTQ: https://arxiv.org/abs/2210.17323 ; AWQ: https://arxiv.org/abs/2306.00978 ; SmoothQuant: https://arxiv.org/abs/2211.10438
- FP8 formats: https://arxiv.org/abs/2209.05433
- Megatron-LM tensor parallelism: https://arxiv.org/abs/1909.08053
- DeepSeek-V3 tech report (MLA, MTP, FP8, EP): https://arxiv.org/abs/2412.19437
- SGLang large-scale EP deployment: https://lmsys.org/blog/2025-05-05-large-scale-ep/
- GQA: https://arxiv.org/abs/2305.13245
- OpenAI prompt caching guide: https://developers.openai.com/api/docs/guides/prompt-caching
- Anthropic prompt caching: https://platform.claude.com/docs/en/build-with-claude/prompt-caching
- OpenAI WebSocket mode: https://developers.openai.com/api/docs/guides/websocket-mode
- OpenAI, "Speeding up agentic workflows with WebSockets": https://openai.com/index/speeding-up-agentic-workflows-with-websockets/
- LMCache (KV offload layer): https://github.com/LMCache/LMCache
- Codex source: `codex-rs/core/src/client.rs` (prompt cache key, sticky routing, WS prewarm)
