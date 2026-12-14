# ReAct: Synergizing Reasoning and Acting in Language Models

**Citation:** Shunyu Yao, Jeffrey Zhao, Dian Yu, Nan Du, Izhak Shafran, Karthik Narasimhan, Yuan Cao. ICLR 2023. arXiv [2210.03629](https://arxiv.org/abs/2210.03629) (submitted Oct 2022).
**Tier:** P0 · **Reading time:** about 60 min (sections 1–4 plus the Figure 1 trajectories).

## Problem
Chain-of-thought reasoning is "closed-book": the model reasons only over what it already knows, so it
hallucinates facts and its errors compound. Earlier acting-only agents (for example, WebGPT-style or SayCan)
issue actions without an explicit plan, so they lose track of goals over long trajectories. ReAct asks
whether interleaving the two helps.

## Core method
The model is few-shot prompted to emit an interleaved trajectory:

```
Question: ...
Thought 1: I need to search X, find Y, then ...
Action 1: Search[X]
Observation 1: <environment output>
Thought 2: The paragraph says ... so next I should ...
Action 2: Lookup[Y]
Observation 2: ...
...
Action n: Finish[answer]
```

- The action space is augmented with a "language" action, the thought. A thought does not change the
  environment. It updates the context: it decomposes the goal, tracks progress, handles exceptions, and
  extracts information from observations.
- The environment provides observations, such as a Wikipedia API (`search`, `lookup`, `finish`),
  ALFWorld text actions, or WebShop clicks and searches.
- Dense thoughts are used for knowledge tasks. Sparse thoughts ("think when useful") are used for
  long decision-making tasks.
- Combined with CoT-SC as a fallback: ReAct → CoT-SC when ReAct fails within N steps, and CoT-SC → ReAct
  when majority-vote confidence is low.

```
           ┌──────── LLM ────────┐
 context ─▶│ thought + action    │──action──▶ Environment / tools
    ▲      └─────────────────────┘                │
    └──────────── observation appended ◀──────────┘
```

## Key results (from the paper)
- ALFWorld and WebShop: ReAct beats imitation-learning and RL baselines by an **absolute 34% and 10%**
  success rate, using only **1–2 in-context examples**.
- HotpotQA and FEVER: ReAct alone is competitive with CoT. It hallucinates less but makes more "reasoning
  error / search loop" mistakes. The **ReAct + CoT-SC combination** gives the best prompting result.
- Fine-tuning PaLM-8B/62B on 3,000 correct ReAct trajectories makes ReAct the best method: fine-tuned
  PaLM-8B beats all PaLM-62B prompting methods, and fine-tuned 62B beats all 540B prompting methods. This is an
  early sign of "train on agent trajectories".

## Limitations
- The input length of in-context demonstrations limits it, and so does the base model's ability to follow
  the format.
- Failure modes include repetitive loops (the same thought and action again and again), getting derailed
  by uninformative search results, and greedy commitment.
- Free-text action parsing is brittle. Modern systems replace it with structured function calling.

## How this shows up in Codex / Claude Code / opencode
- **The turn loop is ReAct.** `codex-rs/core/src/session/turn.rs::run_turn` samples the model. If the
  response contains a function call, it executes it and feeds the output back as the next input item. If
  the model emits only an assistant message, the turn ends. That is Thought/Action/Observation with
  native tool calling in place of regex-parsed `Action[...]`. Claude Code's agent loop and opencode's
  session loop have the same structure.
- **Thoughts became hidden reasoning.** With reasoning models (o-series, GPT-5, Claude extended thinking),
  the "Thought" is produced in a reasoning channel, and the Responses API carries encrypted reasoning items
  between turns. The ReAct idea survives without an explicit prompt format.
- **"Finish[answer]" maps to the final assistant message.** The loop's termination condition is "no
  more tool calls".
- **Loop pathologies are still real.** Harnesses add turn limits, tool-output truncation, and
  user-interrupt handling, all of which counter ReAct's "repetitive loop" failure.

## Interview soundbites
- "ReAct is the agent loop: think, act, observe, repeat. Every coding agent harness is a ReAct
  loop with structured tool calls."
- "Reasoning grounds the actions, and observations ground the reasoning. That cuts hallucination
  compared with pure CoT."
- "The paper's ReAct-to-CoT-SC fallback was an early version of combining tool use with test-time
  sampling."
- "Today the 'Thought' lives in the reasoning tokens, not in the prompt format."

## Questions an interviewer might ask
1. **How does ReAct differ from chain-of-thought?** CoT reasons only over internal knowledge. ReAct
   interleaves reasoning with actions whose observations bring in external information, so it can
   correct itself and hallucinates less, at the cost of more steps and new failure modes such as search loops.
2. **What fails in a naive ReAct loop, and how do production agents mitigate it?** Infinite or repetitive
   loops (turn limits, loop detection), huge observations that blow up context (truncation, head/tail
   output, compaction), brittle parsing (native function calling with JSON schemas), and premature
   finish (verification steps or tests).
3. **Why did a fine-tuned small model beat a prompted large one?** Training on successful trajectories
   teaches the format and the policy directly. This is the seed of today's agentic SFT and RL on tool-use traces.
4. **Where would you put the stop condition in a coding-agent loop?** Stop when the model returns no tool
   calls, with guards for max turns or tokens, user interrupt, and fatal errors. In Codex the turn
   completes when the sampled response contains only a message.
