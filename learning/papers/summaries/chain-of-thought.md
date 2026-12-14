# Chain-of-Thought Prompting Elicits Reasoning in Large Language Models

**Citation:** Jason Wei, Xuezhi Wang, Dale Schuurmans, Maarten Bosma, Brian Ichter, Fei Xia, Ed Chi, Quoc Le, Denny Zhou. NeurIPS 2022. arXiv [2201.11903](https://arxiv.org/abs/2201.11903).
**Tier:** P0 · **Reading time:** about 45 min (sections 1–3 and the scaling figure).

## Problem
Scaling model size alone did not give big gains on multi-step reasoning (arithmetic, commonsense,
symbolic). Can prompting unlock latent reasoning?

## Core method
Few-shot exemplars of the form `<input, chain of thought, output>` instead of `<input, output>`:

```
Q: Roger has 5 tennis balls. He buys 2 more cans of 3 tennis balls each. How many now?
A: Roger started with 5 balls. 2 cans of 3 balls each is 6 balls. 5 + 6 = 11. The answer is 11.
```

There is no training. The model imitates the intermediate-step format, spends more tokens (compute) per
answer, and decomposes the problem.

## Key results
- With **PaLM 540B and 8 CoT exemplars**, it reached state of the art on **GSM8K**, beating fine-tuned GPT-3
  with a verifier (the paper reports about 57% vs. 55% *(exact figures from memory; check Fig. 2)*).
- **CoT is an emergent ability of scale**: it hurts or does nothing for small models (under about 10B) and
  helps a lot for about 100B and up.
- Ablations: "equation only" and "variable compute only (dots)" do not match CoT, so the natural-language
  intermediate steps matter. Putting the CoT *after* the answer does not help.

## Limitations
- There is no guarantee that the chain is faithful to the real computation. Correct answers can come from
  wrong chains and vice versa.
- It needs large models. Exemplar quality and order matter.
- Later work: zero-shot "Let's think step by step" (Kojima et al. 2022), Self-Consistency (sample many
  chains and vote), and RL-trained reasoning (o1, DeepSeek-R1) that makes CoT native.

## How this shows up in Codex / Claude Code / opencode
- **Reasoning effort settings** (`model_reasoning_effort` in Codex config, extended thinking budgets in
  Claude) are the productized "how much CoT to spend". The system prompts no longer need "think step by step".
- **Planning tools** externalize a coarse chain of thought for the user. Codex's `update_plan` tool
  (`codex-rs/core/src/tools/handlers/plan.rs`) shows the plan in the UI, and Claude Code's TodoWrite
  does the same.
- **CoT monitorability** (see the P1 Korbak et al. 2025) matters for safety reviewers such as Codex's
  guardian/approval reviewers, which reason about intent.

## Interview soundbites
- "CoT trades tokens for accuracy. It is test-time compute via prompting."
- "It was emergent at around 100B parameters. Reasoning models now get it from RL rather than exemplars."
- "The chain is not guaranteed to be faithful, so treat CoT as a useful but imperfect monitoring signal."

## Questions an interviewer might ask
1. **Why does CoT help?** It decomposes problems into steps the model can do reliably, gives variable
   computation per problem, and conditions later tokens on explicit intermediate results.
2. **Is a CoT a faithful explanation?** Not necessarily. Studies show models can reach answers through
   paths their stated reasoning does not reflect. Use it as evidence, not proof.
3. **How does CoT relate to reasoning models like o1 or R1?** They are trained (often with RL on verifiable
   rewards) to produce long CoT natively, including backtracking and verification. Prompting is no longer the
   lever. Effort and budget settings are.
4. **When would you *not* want much reasoning in an agent?** For latency-sensitive, simple tool calls
   (for example, reading a file), in high-frequency loops where cost dominates, and when the task needs
   environment feedback more than thought.
