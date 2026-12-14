# τ-bench: A Benchmark for Tool-Agent-User Interaction in Real-World Domains

**Citation:** Shunyu Yao, Noah Shinn, Pedram Razavi, Karthik Narasimhan (Sierra). 2024 (ICLR 2025). arXiv [2406.12045](https://arxiv.org/abs/2406.12045).
**Follow-up (P1):** τ²-bench, Barres et al. 2025, arXiv [2506.07982](https://arxiv.org/abs/2506.07982), a dual-control setting where the user also acts on shared state (telecom domain).
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
Agent benchmarks ignored two things that matter in deployment: (1) **multi-turn interaction with a
human user** who reveals information gradually, and (2) **following domain policies** (refund rules,
baggage rules). They also measured one-shot success, not **consistency** across millions of interactions.

## Core method

```
 LLM-simulated user (temp 1.0, given hidden task instruction)
        ▲   │ natural-language messages
        │   ▼
 Agent LLM (temp 0) + domain policy doc + API tools (read & write)
        │ tool calls
        ▼
 Database (users, orders, flights...)   ──▶  final DB state == annotated goal state ?  → reward 0/1
                                             (+ required info conveyed to user)
```

- Domains: **τ-retail** and **τ-airline**, with realistic databases, a policy document, and 13–15 tools
  (write and non-write). Tasks are capped at 30 agent actions.
- **Evaluation by state comparison**: correct means the final DB equals the goal DB, regardless of the
  conversational path. That makes it robust and cheap.
- **pass^k metric** (new): the probability that *all k* i.i.d. trials succeed. Unbiased estimate per task:
  `pass^k = C(c, k) / C(n, k)`, where c successes out of n trials. Compare
  `pass@k = 1 − C(n−c, k)/C(n, k)` (at least one success). pass@k rises with k. **pass^k falls with k**,
  which exposes inconsistency.

## Key results
- The best model at the time, **gpt-4o with function calling, got pass^1 61.2% retail and 35.2% airline**
  (Claude 3 Opus: 44.2 / 34.7).
- **pass^8 < 25% in retail** for gpt-4o. Reliability drops sharply across repeated trials.
- Native function calling beats text ReAct and Act-only for most models.
- Failure analysis: wrong arguments or info, **policy violations**, and failing compound requests.

## Limitations
- The user simulator is an LLM: it can make mistakes, leak the goal, or be unrealistic. Some tasks have
  noisy labels (τ²-bench and later audits refined this).
- Two domains with synthetic data. Customer-service-shaped, not coding.
- Final-state equality ignores conversation quality, latency, and partial credit.

## How this shows up in Codex / Claude Code / opencode
- **pass^k is the right mental model for agent reliability.** A coding agent that succeeds 80% of the time
  per run, but whose users run it 20 times a day, needs per-run consistency. That is why harness work goes into
  determinism: stable prompts, structured tools, validated edits.
- **Policy following** corresponds to AGENTS.md / CLAUDE.md rules and sandbox and approval policy. Codex's
  prompt includes AGENTS.md precedence rules (`core/gpt_5_2_prompt.md`), and τ-bench shows models
  routinely violate written policy under conversational pressure.
- **Clarifying questions**: τ²-bench's dual control maps to Codex tools like `request_user_input`
  (`core/src/tools/handlers/request_user_input.rs`), where the agent must coordinate with a human who can act.
- Final-state checking is the same philosophy as SWE-bench and Terminal-Bench: grade outcomes, not
  trajectories.

## Interview soundbites
- "pass@k measures capability and pass^k measures reliability. Production needs pass^k."
- "Grade agents by final environment state, not by matching a reference trajectory."
- "Even gpt-4o-class agents broke policy and were inconsistent: under 25% pass^8 in retail."
- "Simulated users are a scalable but leaky proxy. Audit your simulator."

## Questions an interviewer might ask
1. **Define pass^k and explain why it matters.** It is the probability that k independent attempts all
   succeed, estimated by C(c,k)/C(n,k). It penalizes inconsistency. If p is the per-trial success,
   pass^k ≈ p^k for independent trials, so 90% per trial gives about 43% at k=8.
2. **How would you raise pass^k without a better model?** Lower temperature, constrain tools (typed args,
   validation), add explicit policy checks before write actions, use confirmation steps, use structured
   checklists or plans, and run self-verification against policy.
3. **Why compare DB states instead of trajectories?** Many valid paths reach the same goal. State
   comparison is objective, cheap, and path-agnostic.
4. **What are the risks of using an LLM as a user simulator?** Inconsistent persona, leaking hidden info,
   being too cooperative or adversarial, and evaluation noise. Mitigate with multiple simulations and
   human audits.
