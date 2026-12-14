# SWE-bench: Can Language Models Resolve Real-World GitHub Issues?

**Citation:** Carlos E. Jimenez, John Yang, Alexander Wettig, Shunyu Yao, Kexin Pei, Ofir Press, Karthik Narasimhan. ICLR 2024. arXiv [2310.06770](https://arxiv.org/abs/2310.06770).
**Tier:** P0 · **Reading time:** about 60 min (sections 1–5. Skim the appendix tables on patch statistics.)
**Follow-ups to know:** SWE-bench Lite (300 tasks), **SWE-bench Verified** (500 human-validated tasks, OpenAI, Aug 2024),
SWE-bench Multimodal ([2410.03859](https://arxiv.org/abs/2410.03859)), SWE-bench-Live ([2505.23419](https://arxiv.org/abs/2505.23419)), SWE-Bench Pro ([2509.16941](https://arxiv.org/abs/2509.16941)).

## Problem
Code benchmarks such as HumanEval were saturated, self-contained, and function-level. Real software
engineering means navigating large repos, understanding an issue, and making coordinated edits across
files that pass the project's tests.

## Core method: benchmark construction

```
~90,000 PRs from 12 popular Python repos (django, sympy, scikit-learn, astropy, ...)
   │ 1. Attribute filter: PR is merged, resolves an issue, and modifies test files
   ▼
   │ 2. Execution filter: apply the PR's tests; keep instances with ≥1 FAIL_TO_PASS test
   │    (fails before the gold patch, passes after) and no install/runtime errors
   ▼
2,294 task instances
```

- **Input:** the issue text plus a repo snapshot at the base commit. **Output:** a patch (diff).
- **Evaluation:** apply the patch, run **FAIL_TO_PASS** tests (did you fix it?) and **PASS_TO_PASS**
  tests (did you break anything?; a median of about 51 per task). "Resolved" means all of them pass.
- **Baseline settings:** **BM25 retrieval** of files up to a context limit vs. the **"oracle"** setting
  (the files the gold patch edits). Also SWE-Llama 7B/13B fine-tuned on SWE-bench-train (about 19k instances).

## Key results
- Best model at publication: **Claude 2 solved 1.96%** with BM25 retrieval. GPT-4 was evaluated on a 25% subset.
- Performance drops as context grows (more retrieved files means worse results), an early sign of
  "lost in the middle" for code.
- Generated patches are shorter and simpler than gold patches. Models struggle with multi-file edits.
- Trajectory: SWE-agent reached 12.5% (2024). Agentless + GPT-4o reached 32% on Lite. By 2025–2026, frontier
  agents report above 70% on Verified *(rough; leaderboard numbers change often)*.

## Limitations (very interview-relevant)
- **Underspecified issues and over-specific tests**: some tests check behaviors the issue never mentions,
  so correct fixes fail. This motivated **SWE-bench Verified**, where annotators filtered tasks to make them
  solvable and fairly tested.
- **Solution leakage**: Agentless found that about 4.3% of Lite issues contain the exact solution in the
  description, and some have misleading solutions (Lite-S removes them).
- **Contamination**: the repos and PRs are public and predate training cutoffs. This motivated Live and Pro.
- Python only, 12 repos, and bug-fix-shaped tasks. It does not measure feature work, refactors, UX, or
  collaboration. Pass/fail ignores patch quality.

## How this shows up in Codex / Claude Code / opencode
- SWE-bench Verified is the headline number in model and agent launches (GPT-5-Codex, Claude Sonnet/Opus).
  Harness choices such as tools, edit format, test running, and context management shift scores by double digits.
- The eval contract (patch in, tests decide) matches how Codex works: the model produces edits through
  `apply_patch`, then runs tests through the shell / `unified_exec` tools. `codex exec` is the headless
  mode used to run such evals.
- PASS_TO_PASS is why agent prompts say "run the existing tests" and "don't fix unrelated failures".
  Regressions count as failures.

## Interview soundbites
- "SWE-bench: 2,294 real GitHub issues, judged by fail-to-pass and pass-to-pass tests in Docker."
- "Verified exists because a meaningful fraction of the original tasks were unfair: underspecified or
  over-tested."
- "A big chunk of the progress from 2% to 70%+ is harness engineering, not just model scaling."
- "Contamination is the elephant in the room. That's why Live and Pro exist."

## Questions an interviewer might ask
1. **How is "resolved" defined?** The patch applies cleanly. All FAIL_TO_PASS tests now pass, and all
   PASS_TO_PASS tests still pass, run in the task's pinned environment.
2. **What are SWE-bench's main weaknesses as an eval?** Contamination, underspecification, test
   overfitting, a narrow domain (12 Python repos), binary metrics that ignore quality and cost, and harness variance.
3. **Why does BM25 retrieval underperform the oracle, and what fixed that?** Retrieval misses relevant
   files and dilutes context. Agents fixed it by exploring interactively (search, open, run)
   instead of one-shot retrieval.
4. **How would you design an internal SWE-style eval for your product?** Mine your own repos' PRs with
   tests, run them in hermetic containers, add hidden tests, track cost, turns, and time, refresh
   regularly, and hand-validate a subset.
