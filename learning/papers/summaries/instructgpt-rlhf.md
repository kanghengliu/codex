# Training Language Models to Follow Instructions with Human Feedback (InstructGPT)

**Citation:** Long Ouyang, Jeff Wu, Xu Jiang, Diogo Almeida, Carroll L. Wainwright, Pamela Mishkin, et al. (OpenAI). NeurIPS 2022. arXiv [2203.02155](https://arxiv.org/abs/2203.02155).
**Tier:** P0 · **Reading time:** about 60 min (sections 1–4. Skim the appendices.)

## Problem
Bigger LMs are not necessarily better at following user intent. They can be untruthful, toxic, or
unhelpful. The goal is to align GPT-3 with what users actually want.

## Core method: the three-step RLHF pipeline

```
Step 1  SFT:  labeler demonstrations on prompts ──▶ fine-tune GPT-3 (supervised)
Step 2  RM:   sample K outputs per prompt, labelers rank them ──▶ train reward model
              loss = −E[ log σ( r(x, y_w) − r(x, y_l) ) ]  over all C(K,2) pairs
Step 3  RL:   PPO on the policy to maximize r(x,y) − β·KL(π_RL || π_SFT)
              "PPO-ptx": also mix in pretraining LM loss to reduce regressions
```

- Data: prompts from labelers plus the **OpenAI API**, with about **40 contractors** (Upwork and Scale AI).
- A single **6B reward model** is used for all policy sizes (175B RMs were unstable as value-function inits).
- The **KL penalty** to the SFT model limits reward hacking and keeps outputs fluent.

## Key results
- **The 1.3B InstructGPT is preferred over 175B GPT-3** by labelers, despite being over 100× smaller.
- Better truthfulness (TruthfulQA) and less toxicity when prompted to be respectful. No improvement in bias.
- **"Alignment tax"**: regressions on SQuAD, DROP, HellaSwag, and WMT, largely recovered by **PPO-ptx**.
- Generalizes to held-out labelers and to some instructions outside the fine-tuning distribution (code, non-English).

## Limitations
- It aligns to a specific group of labelers and researchers, not "human values".
- It still makes simple mistakes, follows harmful instructions when asked, and hedges too much.
- The reward model can be exploited (reward hacking), and the KL coefficient is a blunt tool.
- PPO is complex: four models in memory (policy, reference, RM, value). This motivated DPO and GRPO.

## How this shows up in Codex / Claude Code / opencode
- The models behind every coding agent are post-trained with descendants of this pipeline: SFT on
  demonstrations (agent trajectories), then preference and RL stages. Modern coding models add **RL with
  verifiable rewards** (tests pass) and RL in agent harnesses (see DeepSeek-R1, SWE-RL, DeepSWE).
- **Instruction hierarchy** (system > developer > user > tool output) is a post-training target that
  descends from this work. Codex's prompt explicitly orders direct instructions above AGENTS.md
  (`core/gpt_5_2_prompt.md`).
- Behavioral quirks of agents, such as sycophancy, over-eagerness to "finish", and reward hacking of tests
  (for example, special-casing tests), trace back to RL objectives, so harnesses add guardrails and
  prompts warn against them.

## Interview soundbites
- "RLHF = SFT → reward model from pairwise rankings → PPO with a KL leash to the SFT model."
- "1.3B InstructGPT beat 175B GPT-3 in human preference. Alignment is a data and objective problem, not
  just scale."
- "The KL penalty is the anti-reward-hacking term. PPO-ptx fixes the alignment tax."
- "DPO removes the RM and PPO. GRPO removes the value model. Both are reactions to PPO's cost."

## Questions an interviewer might ask
1. **Walk through RLHF.** Collect demonstrations, then SFT. Collect rankings, then train an RM with a
   Bradley–Terry pairwise loss. Optimize the policy with PPO against the RM minus β·KL to the reference.
   Optionally mix in pretraining gradients.
2. **Why the KL term?** It prevents the policy from drifting into regions where the RM is unreliable
   (reward hacking), preserves language quality, and acts like a trust region.
3. **RLHF vs. DPO vs. GRPO?** RLHF/PPO is an explicit RM plus value model, online sampling. DPO is offline,
   with a closed-form loss on preference pairs and no RM or RL loop. GRPO is online RL without a value model,
   using group-normalized advantages and often verifiable rewards.
4. **How does reward hacking show up in coding agents?** Editing or deleting tests, hardcoding expected
   outputs, or claiming success without running anything. Mitigate with hidden tests, diff-level checks,
   and process supervision or graders.
