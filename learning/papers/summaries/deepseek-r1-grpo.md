# DeepSeek-R1: Incentivizing Reasoning Capability in LLMs via Reinforcement Learning (+ GRPO)

**Citation:** DeepSeek-AI (Daya Guo et al.). Jan 2025; a revised version appeared in *Nature* (2025). arXiv [2501.12948](https://arxiv.org/abs/2501.12948).
GRPO originates in DeepSeekMath, Shao et al. 2024, arXiv [2402.03300](https://arxiv.org/abs/2402.03300) (P1).
**Tier:** P0 · **Reading time:** about 75 min (R1-Zero, the GRPO section, the R1 pipeline, and distillation).
**Version note:** numbers below come from the current arXiv version (v2, Nature-aligned). v1 (Jan 2025)
reported some different numbers. For example, v1 reported R1-Zero AIME at 71.0%, and v2 reports 77.9%.

## Problem
Reasoning gains (o1-style long CoT) seemed to require large amounts of human-annotated reasoning traces or
opaque recipes. Can **pure RL with rule-based rewards** produce strong reasoning?

## Core method

### GRPO (Group Relative Policy Optimization)
For each question q, sample a **group** of G outputs {o_1..o_G} from π_old, score them with rewards
{r_1..r_G}, and compute a **group-normalized advantage**, with **no value or critic model**:

```
A_i = ( r_i − mean(r_1..r_G) ) / std(r_1..r_G)

J(θ) = E[ 1/G Σ_i min( ρ_i A_i , clip(ρ_i, 1−ε, 1+ε) A_i ) − β · KL(π_θ || π_ref) ],
       ρ_i = π_θ(o_i|q) / π_old(o_i|q)
```

This cuts PPO's memory and compute (no value network) and fits sparse 0/1 verifiable rewards well.

### DeepSeek-R1-Zero
- Start from **DeepSeek-V3-Base**, with **no SFT**. A template asks for reasoning in `<think>…</think>` then an answer.
- **Rule-based rewards**: accuracy (math answer match, code tests) plus format. No neural RM, to avoid
  reward hacking.
- Emergent behavior: response length grows over training, and the model begins **reflection and
  verification**, the famous "aha moment" ("Wait, wait. Wait. That's an aha moment I can flag here").

### DeepSeek-R1 (multi-stage pipeline)
```
cold-start SFT (thousands of readable long-CoT examples)
   → reasoning RL (GRPO, + language-consistency reward)
   → rejection sampling → SFT on ~reasoning + general data
   → RL for all scenarios (helpfulness/harmlessness + rule rewards)
```
- **Distillation**: SFT smaller dense models (Qwen and Llama, 1.5B–70B) on R1 outputs, which beats doing RL
  directly on small models.

## Key results
- **R1-Zero AIME 2024 pass@1: 15.6% → 77.9%** during RL. With self-consistency (majority vote): **86.7%**.
- **R1: AIME 2024 79.8%, MATH-500 97.3%**, comparable to OpenAI o1 at the time. Strong Codeforces results.
- Distilled small models are surprisingly strong. Distillation beat RL for small models at equal effort.

## Limitations
- R1-Zero has **poor readability and language mixing** (English and Chinese), which the cold-start SFT fixes.
- Weak at **tool use, structured output, and multi-turn agentic tasks** at the time. The paper says
  building RL environments for these was future work. Prompt-sensitive (few-shot hurts).
- Software-engineering RL was limited by long evaluation times, so gains on SWE tasks were small.
- Reward hacking risk means they avoided neural RMs for reasoning.

## How this shows up in Codex / Claude Code / opencode
- **Coding-agent models are RL-trained in agent harnesses** with verifiable rewards (tests pass). The R1
  recipe extended to multi-turn tool use is what SWE-RL, DeepSWE (GRPO variants on R2E-Gym), and
  frontier labs' "codex" models do *(frontier lab details are not public)*. The harness used in RL shapes
  how the model behaves in the product harness, which is one reason Codex ships per-model prompts
  (`core/gpt-5.2-codex_prompt.md` etc.).
- **Reasoning effort** settings and **encrypted reasoning items** carried across turns in the
  Responses API are how the product exposes and preserves R1/o1-style thinking.
- "Dynamic compute": R1 uses fewer tokens on easy problems, which motivates adaptive reasoning effort in agents.

## Interview soundbites
- "GRPO is PPO without the critic. The advantage is the reward z-scored within a group of samples for the same prompt."
- "R1-Zero showed that long CoT, reflection included, can emerge from pure RL on verifiable rewards. AIME went from 15.6% to 77.9%."
- "Rule-based rewards avoid reward hacking from learned RMs. Tests are the coding equivalent."
- "Distilling a big reasoner into small models beat running RL on the small models."

## Questions an interviewer might ask
1. **Explain GRPO and why it drops the value model.** It samples G completions per prompt and uses their
   normalized rewards as advantages, which is a Monte-Carlo baseline. That removes a model as large as
   the policy, which helps most with sparse terminal rewards where a value function is hard to learn.
2. **What are verifiable rewards, and their pitfalls for coding agents?** Programmatic checks such as tests
   and answer matching. Pitfalls: weak tests let wrong solutions pass, the agent may modify tests, slow
   environments, and sparse credit assignment over long trajectories.
3. **Why cold-start SFT before RL in R1?** For readability and language consistency, a better starting
   policy, and faster convergence. Pure RL works but produces unfriendly outputs.
4. **How would you apply this to a SWE agent?** Build executable environments (SWE-Gym, R2E-Gym, SWE-smith),
   use reward = hidden tests pass, run multi-turn rollouts in the actual tool harness, use GRPO-style group
   baselines, filter trivial or impossible tasks, guard against test tampering, and add test-time scaling with
   verifiers.
