# Measuring AI Ability to Complete Long Tasks (METR time horizons)

**Citation:** Thomas Kwa, Ben West, Joel Becker, et al. (METR; 26 authors). 2025. arXiv [2503.14499](https://arxiv.org/abs/2503.14499). The arXiv title (v4) is *"Measuring AI Ability to Complete Long Software Tasks"*. It was first released as "…Long Tasks".
**Tier:** P0 · **Reading time:** about 60 min (sections 1–4 plus limitations).

## Problem
Benchmark scores saturate quickly and don't translate into real-world meaning ("85% on X" means what?).
The paper proposes a capability metric in **human time units** that can be compared across years and models.

## Core method
1. **Task suite of 170 tasks**: **HCAST** (diverse software, ML, and cyber tasks), **RE-Bench** (about 8-hour
   ML research engineering tasks), and **SWAA** (66 new short "software atomic actions", seconds long,
   to measure older models).
2. **Human baselines**: skilled professionals attempt tasks, and the time of successful humans sets the task length.
3. **Agent runs**: each model plus scaffold attempts tasks multiple times, recording success rate.
4. **Fit a logistic curve per agent**:
   `p_success(agent, task) = σ( (log h_agent − log t_task) · β_agent )`.
   The **50% time horizon** `h_agent` is the human task length at which the agent succeeds 50% of the time.
5. Plot h against model release date (GPT-2 in 2019 through o3 and Claude 3.7 in 2025).

```
log(time horizon)
   │                                  ● o3 (~110 min)
   │                         ●  ●
   │                 ●  ●             slope ⇒ doubling ≈ 7 months
   │         ●
   │  ●
   └──────────────────────────────────── release date (2019 → 2025)
```

## Key results
- **Frontier (o3) 50% horizon: about 110 minutes.**
- **Doubling about every 7 months since 2019** (about 207 days). **2023–2025 growth is about 20% faster.**
- The **80% horizon is 4–6× shorter** than the 50% horizon, with a similar doubling time (about 204 days).
  Models can sometimes do long tasks but can't do them reliably.
- Drivers of improvement: **reliability, adapting to mistakes, logical reasoning, and tool use**.
- Validation on SWE-bench Verified (with its time estimates) shows a similar or faster trend.
- Extrapolation: within about 5 years, AI could automate many software tasks that take humans a month
  *(the authors frame this as conditional on external validity)*.

## Limitations
- **External validity**: tasks are self-contained, well-specified, automatically scored, and low-context.
  They have little "messiness" compared with real work. The paper's messiness analysis shows lower success on messier tasks.
- Human baseliners lack repo context, so times may overestimate expert time on familiar codebases.
- Small sample at the high end, with wide CIs. The trend fit is sensitive to which models are included.
- Later METR work (for example, the 2025 RCT where experienced OSS developers were slower with AI tools)
  complicates the picture *(from memory; check before citing)*.

## How this shows up in Codex / Claude Code / opencode
- **Product direction**: the shift from autocomplete to agents to long-running background agents (Codex Cloud,
  `codex exec`, Claude Code background tasks) tracks the time-horizon curve. Harness features for
  multi-hour runs matter more each year: compaction (`core/src/compact*.rs`), plan tracking (`update_plan`),
  resumable rollouts (`rollout/`), and sub-agents.
- **The 80% vs. 50% gap** is the gap between demo and production, and why reliability engineering in the
  harness (validation, verification, retries) is a big lever.
- Expect interview prompts such as "Where will coding agents be in 2 years?" Anchor on time horizons, not
  benchmark percentages.

## Interview soundbites
- "METR measures capability in human-minutes: the task length an agent completes 50% of the time."
- "It has doubled roughly every 7 months since 2019. o3 was about 110 minutes in early 2025."
- "80% horizons are 4–6× shorter, so reliability, not peak capability, is the deployment bottleneck."
- "The caveat is external validity: benchmark tasks are cleaner than real work."

## Questions an interviewer might ask
1. **How is the time horizon computed?** Time skilled humans on tasks. Run agents for success rates. Fit a
   logistic regression of success on log(human time) per agent. The 50% crossing is the horizon.
2. **Why use human time as the unit?** It is interpretable, comparable across task types and eras, and
   maps to economic value. It also avoids benchmark saturation, since longer tasks always exist.
3. **What would make you doubt the extrapolation?** Messy, underspecified real tasks, the context
   requirements of real codebases, compute or data bottlenecks, or a regime change in scaling, plus selection
   effects in task suites.
4. **What does this imply for agent harness design?** Optimize for long runs: robust context management,
   checkpointing and resume, verification, cost control, and human checkpoints for high-stakes steps.
