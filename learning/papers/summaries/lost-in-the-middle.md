# Lost in the Middle: How Language Models Use Long Contexts

**Citation:** Nelson F. Liu, Kevin Lin, John Hewitt, Ashwin Paranjape, Michele Bevilacqua, Fabio Petroni, Percy Liang. TACL 2024. arXiv [2307.03172](https://arxiv.org/abs/2307.03172).
**Tier:** P0 · **Reading time:** about 40 min.

## Problem
Context windows were growing (4K, then 32K, then 100K tokens), but do models actually *use* information
anywhere in a long context?

## Core method: controlled experiments
1. **Multi-document QA** (NaturalQuestions-Open): 1 document contains the answer and k−1 are distractors
   (k = 10, 20, 30). Vary **the position of the gold document**.
2. **Synthetic key-value retrieval**: a JSON of k random UUID key-value pairs, retrieve the value for one key.
   Vary the position and the number of pairs.
3. Models: GPT-3.5-Turbo (4K and 16K), Claude-1.3 (8K and 100K), MPT-30B-Instruct, LongChat-13B (16K).
   Further analyses: encoder-decoder vs. decoder-only, **query-aware contextualization** (put the query
   before *and* after the docs), and instruction tuning.

## Key results
- **A U-shaped curve**: best when relevant info is at the **beginning (primacy)** or **end (recency)**,
  worst in the **middle**.
- GPT-3.5-Turbo multi-doc QA drops by **more than 20%**. In the worst case, with 20 and 30 documents, it is
  **below closed-book performance (56.1%)**, so adding the documents made it worse than no documents.
- **Extended-context models are not better at using context**. When the input fits both, performance
  is nearly identical to the shorter-window counterparts.
- Key-value retrieval: some models are near-perfect, others show the same U-shape.
- Query-aware contextualization fixes KV retrieval but helps multi-doc QA little.
- For retrieval-augmented QA, accuracy saturates well before recall does. More retrieved docs give
  diminishing or negative returns.

## Limitations
- 2023-era models. Newer long-context models (2024–2026) do much better on needle-in-a-haystack-style
  tests, but **multi-hop reasoning and aggregation over long contexts still degrade** (see RULER and
  "context rot" style evaluations *(later work, not verified here)*).
- QA-centric tasks. Agent trajectories are a different distribution (tool outputs, code).

## How this shows up in Codex / Claude Code / opencode
- **Placement of critical instructions**: harnesses put the system and developer prompt first (primacy) and
  inject reminders, the current plan, or the latest user message at the end (recency). Codex injects
  environment context and AGENTS.md as early developer and user messages (`core/src/agents_md.rs`,
  `context-fragments/`). Claude Code adds `<system-reminder>` blocks near the end of context.
- **Tool-output truncation**: long command outputs are cut to head and tail (`core/src/tools/`
  truncation, `unified_exec` output limits), because dumping everything buries the signal in the middle
  and raises cost.
- **Compaction and sub-agents** keep the working context short and dense. Sub-agents read broadly and return
  a conclusion, so the parent never holds the haystack.
- **Retrieval discipline**: agents grep and read targeted line ranges instead of loading whole files. That is
  Lost-in-the-Middle-aware context engineering (see also SWE-agent's 100-line window ablation).

## Interview soundbites
- "Long context does not mean good use of context. Accuracy is U-shaped over position."
- "With 20–30 docs, GPT-3.5 did worse than with no docs at all. More context can hurt."
- "Put instructions first, put the question last, and keep the middle small."
- "Context engineering is curation: truncate, summarize, delegate, retrieve precisely."

## Questions an interviewer might ask
1. **Why might models favor the beginning and end of context?** Training data and positional patterns:
   instructions usually come first, and the most relevant text is near the query. Attention-sink effects
   and causal masking also give early tokens special status. Recency comes from local attention.
2. **How should an agent harness lay out the prompt?** Stable system and tool specs first (also good for
   caching), then project instructions, then history (compacted), then the latest observations and the user
   request, with key reminders at the end.
3. **Does a 1M-token window remove the need for retrieval or compaction?** No. Cost and latency scale with
   tokens, cache invalidation is expensive, and reasoning quality over very long contexts still degrades.
4. **How would you test your agent for this failure mode?** Plant a critical fact or instruction at
   varying positions in long synthetic trajectories and measure whether the agent uses it. Track
   success vs. context length in production traces.
