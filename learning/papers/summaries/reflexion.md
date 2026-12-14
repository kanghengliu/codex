# Reflexion: Language Agents with Verbal Reinforcement Learning

**Citation:** Noah Shinn, Federico Cassano, Edward Berman, Ashwin Gopinath, Karthik Narasimhan, Shunyu Yao. NeurIPS 2023. arXiv [2303.11366](https://arxiv.org/abs/2303.11366).
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
RL fine-tuning of LLM agents needs many samples and expensive weight updates. Can an agent learn from
trial and error within a few attempts, without gradient updates?

## Core method
Three components plus memory:

```
         ┌─────────── Actor M_a (LLM, e.g. ReAct / CoT) ───────────┐
 task ──▶│  trajectory τ_t  (conditioned on memory of reflections)  │──▶ Environment
         └──────────────────────────────────────────────────────────┘
                     │ τ_t                                 │ reward / feedback
                     ▼                                     ▼
          Evaluator M_e (exact match, heuristics, unit tests, LLM judge) ──▶ scalar/binary signal
                     │
                     ▼
          Self-Reflection M_sr: "I failed because X; next time I should Y."
                     │
                     ▼
          Episodic memory (sliding window of 1–3 reflections) ──▶ prepended on next trial
```

- "Verbal reinforcement": a sparse reward is turned into a natural-language lesson, which acts as a
  semantic gradient.
- For code, the agent **writes its own unit tests** (internal evaluator), runs them, and reflects on failures.

## Key results
- **HumanEval pass@1 91%**, vs. GPT-4's 80% at the time.
- Over strong baselines: **+22% ALFWorld** (12 trials), **+20% HotPotQA**, **up to +11% HumanEval**.
- Ablations: self-reflection beats "just retry" and beats episodic memory without reflection.

## Limitations
- It relies on a good evaluator. Self-generated tests can be wrong (false positives or negatives), and
  the paper notes reduced gains on MBPP from flaky self-tests.
- Memory is a tiny sliding window. There is no long-term consolidation.
- It can get stuck in local minima, and it is weak when the task needs exploration or creativity (for
  example, WebShop showed little gain).
- It needs multiple trials, which is not always possible (irreversible actions, user-facing chat).

## How this shows up in Codex / Claude Code / opencode
- **Run tests → read failure → fix → rerun** is Reflexion inside a single episode. Coding agents use
  test, lint, and compile output as the evaluator. The Codex system prompts tell the model to validate its
  work with tests (`codex-rs/core/gpt_5_2_prompt.md`).
- **Tool-error feedback**: when `apply_patch` fails to apply, or a command exits non-zero, the error text
  goes back to the model as the observation. That is an external evaluator signal.
- **Persistent memories**: Codex `memories/` and AGENTS.md, and Claude Code's CLAUDE.md and memory,
  hold cross-session "lessons learned", which is Reflexion's episodic memory made durable.
- **Retry loops at the harness level** (`core/src/responses_retry.rs`) are *not* Reflexion. They are
  transport retries with no learning. Be ready to name the difference.

## Interview soundbites
- "Reflexion turns a scalar reward into a natural-language lesson stored in memory. It is RL without
  gradients."
- "The evaluator is everything. Self-written tests are the weak link."
- "Coding agents do in-episode Reflexion every time they rerun a failing test."
- "Reflection needs a real signal. Self-critique without ground truth can make things worse."

## Questions an interviewer might ask
1. **How is Reflexion different from Self-Refine?** Self-Refine iterates on one output using the LLM's own
   critique, with no environment signal and no cross-trial memory. Reflexion uses an evaluator signal
   (often external) and stores reflections across trials.
2. **What evaluator would you use for a coding agent?** Prefer hidden or repo tests, type checkers, and
   linters. If none exist, generate reproduction tests (as Agentless does), and treat self-tests as weak
   evidence.
3. **Risks of self-reflection in production?** Hallucinated "lessons" that persist, memory poisoning
   (including by prompt injection), extra cost and latency, and overfitting to flaky tests.
4. **How would you add Reflexion to an existing agent?** After a failed attempt, summarize the trajectory
   plus the failure signal into a short lesson, store it keyed by task or repo, and inject it on retry.
   Cap the memory size and give it a TTL.
