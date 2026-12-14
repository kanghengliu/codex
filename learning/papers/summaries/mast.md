# Why Do Multi-Agent LLM Systems Fail? (MAST)

**Citation:** Mert Cemri, Melissa Z. Pan, Shuyi Yang, Lakshya A. Agrawal, Bhavya Chopra, Rishabh Tiwari, Kurt Keutzer, Aditya Parameswaran, Dan Klein, Kannan Ramchandran, Matei Zaharia, Joseph E. Gonzalez, Ion Stoica. NeurIPS 2025 Datasets & Benchmarks. arXiv [2503.13657](https://arxiv.org/abs/2503.13657).
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
Multi-agent systems (MAS) such as ChatDev, MetaGPT, AG2/AutoGen, and HyperAgent are popular, but their gains over
single-agent baselines on benchmarks are often minimal. Why do they fail?

## Core method
- Collected traces from **7 MAS frameworks** (GPT-4 and Claude families; coding, math, and general agent tasks).
- **Grounded-theory analysis** of 150 traces by experts led to a taxonomy, validated by **inter-annotator
  κ = 0.88**.
- **MAST-Data**: **1,642 annotated traces**, plus an **LLM-as-judge annotator** that agrees closely with humans.

### The taxonomy: 14 failure modes in 3 categories

| Category | Failure modes |
|---|---|
| **1. System design issues** | 1.1 Disobey task specification · 1.2 Disobey role specification · 1.3 Step repetition · 1.4 Loss of conversation history · 1.5 Unaware of termination conditions |
| **2. Inter-agent misalignment** | 2.1 Conversation reset · 2.2 Fail to ask for clarification · 2.3 Task derailment · 2.4 Information withholding · 2.5 Ignored other agent's input · 2.6 Reasoning-action mismatch |
| **3. Task verification** | 3.1 Premature termination · 3.2 No or incomplete verification · 3.3 Incorrect verification |

## Key results
- The failure distribution is spread across all three categories. Figure 5 of the paper reports about
  **41.8% system design, 36.9% inter-agent misalignment, 21.3% task verification** *(the PDF's Figure 1 shows
  slightly different per-category numbers for the annotated set; check the version you read)*.
- Individually large modes include step repetition, reasoning-action mismatch, and no or incomplete verification.
- **Interventions** (better role prompts, topology changes, a verification step) help but do not fix
  everything. For example, adding a high-level task-objective verification step to ChatDev gave
  **+15.6%** on ProgramDev.
- Conclusion: many failures come from **system design**, not just model capability. Better MAS need
  organizational design ("high-reliability organization" ideas), not only better prompts.

## Limitations
- Taxonomy boundaries are fuzzy, and one trace can have several co-occurring failures.
- Frameworks and models are mostly 2024-era. Stronger models may shift the distribution.
- The LLM judge has its own biases.

## How this shows up in Codex / Claude Code / opencode
- **Single primary agent plus scoped sub-agents** is the dominant production design (Claude Code's Task
  subagents, Codex's multi-agent tools in `core/src/tools/handlers/multi_agents*.rs`, `agent-roles/`,
  `message-board*/`). This avoids many inter-agent misalignment modes by keeping one owner of the task and
  using sub-agents for bounded, read-heavy work (search, review) that returns a summary.
- **Information withholding and loss of history** are why sub-agent handoffs need explicit, complete
  briefs and structured return reports. Compaction prompts ("handoff summary for another LLM") target
  the same failure.
- **Task verification failures** are why agent prompts say "run tests before you finish" and why
  separate review passes exist (Codex `/review`, guardian reviewers in `core/src/guardian/`).
- **Termination awareness** maps to explicit stop conditions in the turn loop, and **step repetition** maps
  to turn and token limits.

## Interview soundbites
- "MAST: 14 failure modes in 3 buckets: system design, inter-agent misalignment, task verification."
- "Most MAS failures are organizational, not model IQ: unclear roles, lost context, no one verifying."
- "Default to one agent. Add sub-agents for parallel, isolated, summarize-back work."
- "A verification step alone gave ChatDev +15.6%. Cheap checks beat more agents."

## Questions an interviewer might ask
1. **When are multi-agent systems worth it?** For parallelizable, independent subtasks (broad search,
   multiple hypotheses), for context isolation (keeping the main context clean), and for adversarial review.
   Not for tightly coupled sequential work where handoffs lose information.
2. **Name three failure modes and a mitigation for each.** Step repetition: loop detection and
   turn limits. Information withholding: structured handoff schemas. Premature termination: explicit
   completion criteria plus an independent verifier.
3. **How would you evaluate a multi-agent system?** End-to-end task success vs. a single-agent baseline at
   equal cost, trace-level failure annotation (MAST or an LLM judge), and cost and latency per success.
4. **How do sub-agents in Claude Code or Codex avoid MAS pitfalls?** The parent keeps ownership.
   Sub-agents get narrow scope and tools, isolated context, and return a single report. There is no free-form
   multi-party chat.
