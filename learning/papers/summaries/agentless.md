# Agentless: Demystifying LLM-based Software Engineering Agents

**Citation:** Chunqiu Steven Xia, Yinlin Deng, Soren Dunn, Lingming Zhang. 2024 (FSE 2025). arXiv [2407.01489](https://arxiv.org/abs/2407.01489).
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
Agent systems were complex, expensive, and hard to analyze. Do we really need the LLM to decide its own
next actions with rich tools?

## Core method: a fixed three-phase pipeline

```
Issue + repo
  │
  ├─ 1. LOCALIZATION (hierarchical)
  │     repo tree ─LLM→ suspicious files (+ embedding retrieval)
  │     files' skeletons (classes/func signatures) ─LLM→ relevant classes/functions
  │     code of those ─LLM→ fine-grained edit locations (lines)
  │
  ├─ 2. REPAIR
  │     sample N candidate patches in a simple Search/Replace diff format
  │
  └─ 3. PATCH VALIDATION
        generate reproduction test(s) for the issue (LLM), run them
        run existing regression tests
        filter, then rerank by majority vote over normalized patches → submit 1
```

The LLM never chooses the control flow. It only fills in each stage.

## Key results
- **SWE-bench Lite: 32.00% (96/300)** at about **$0.70** per issue, the best open-source result at the time
  and much cheaper than agents.
- OpenAI used Agentless as the scaffold for reporting GPT-4o and o1 SWE-bench results.
- Benchmark audit of Lite: **4.3%** of issues contain the exact patch in the description, **10.0%** lack
  critical information, and **5.0%** contain misleading solutions. The authors built **SWE-bench Lite-S**
  without them.

## Limitations
- The fixed pipeline cannot adapt. It cannot install dependencies, explore when localization fails, or
  handle tasks that are not "localize and patch" (features, migrations, debugging that needs execution).
- It relies on sampling many candidates plus reranking, which is test-time compute in another form.
- As models improved, agentic scaffolds overtook it, though Agentless-style localize-and-validate stages
  are often embedded inside agents.

## How this shows up in Codex / Claude Code / opencode
- It is the baseline argument behind Anthropic's "workflows vs. agents" framing: use the simplest
  structure that works. Codex's design leans agentic, letting the model drive the turn loop, but it embeds
  workflow-like structure: the `update_plan` tool, `/review` mode, and the compaction templates.
- **Reproduction tests before fixing** is exactly the practice coding-agent prompts encourage: reproduce
  the bug, fix it, rerun.
- **Best-of-N plus reranking** corresponds to "attempts" features such as Codex Cloud's multiple attempts per
  task *(product detail from memory)* and to DeepSWE/R2E-Gym's hybrid verifiers for test-time scaling.

## Interview soundbites
- "Agentless asked whether we need an agent, and for a while the answer on SWE-bench Lite was no."
- "Localize, repair, validate. Every coding agent implicitly does those three things."
- "Cheap pipelines plus sampling and test-based reranking are a strong, debuggable baseline."
- "Their benchmark audit is a reminder to read your eval's data before trusting its numbers."

## Questions an interviewer might ask
1. **When would you choose a fixed workflow over an agent?** When the task shape is stable and well
   understood, when cost, latency, and debuggability matter, and when failure analysis per stage is valuable.
   Choose an agent when the tasks are open-ended or need environment interaction.
2. **How does Agentless select among candidate patches?** It runs regression tests and the generated
   reproduction tests to filter, then picks by majority vote among normalized equivalent patches.
3. **What's the main failure mode?** Localization errors: if the right file or function isn't found,
   repair can't succeed, and there is no mechanism to recover.
4. **How does hierarchical localization save context?** It shows the repo tree first, then code skeletons
   (signatures only), then full code for a few spans. That is progressive disclosure.
