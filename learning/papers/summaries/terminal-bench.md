# Terminal-Bench: Benchmarking Agents on Hard, Realistic Tasks in Command Line Interfaces

**Citation:** Mike A. Merrill, et al. (85 authors, including Ludwig Schmidt and Nicholas Carlini; Stanford / Laude Institute). ICLR 2026. arXiv [2601.11868](https://arxiv.org/abs/2601.11868) (submitted Jan 2026). Site: tbench.ai.
**Tier:** P0 · **Reading time:** about 60 min (sections 1–4 and the failure taxonomy).

## Problem
Existing agent benchmarks either do not reflect real terminal work or are too easy or saturated to
separate frontier agents. CLI agents (Codex CLI, Claude Code, OpenHands) need an eval of end-to-end
terminal tasks: building, configuring, debugging, reverse engineering, and ML training.

## Core method
- **Task format** (the "Harbor" format and harness): each task is
  `instruction + Dockerfile (environment) + tests (verify final container state) + oracle solution`.
  The agent runs inside the container. Afterwards the tests are copied in and executed.
- **Terminal-Bench 2.0**: **89 tasks**, each **manually verified by 3 reviewers** for specificity
  (tests pass iff the task is done), solvability (an oracle exists), and integrity (no cheating shortcuts).
  Authors provide junior and expert time estimates and categories. Software engineering is the largest
  category but not a majority.
- The harness supports **Claude Code, Codex CLI, OpenHands, mini-SWE-agent**, and their own neutral
  agent **Terminus 2**. It runs 32–100 containers in parallel. 26 other benchmarks have been adapted to
  the same format.

```
 instruction ──▶ Agent (harness + model) ──tmux/shell──▶ Docker container
                                                          │ (agent finishes)
                                       tests copied in ──▶ pytest on final state ──▶ pass/fail
```

## Key results
- **Frontier models and agents resolve under 65%**. Smaller models score around 15%.
- **Top: Codex CLI + GPT-5.2 at 63%**, then Terminus 2 + Claude Opus 4.5 (58%) and Terminus 2 + Gemini 3
  Pro (57%). Proprietary models hold the top 13 spots.
- There is **essentially no correlation between the number of turns and success**, and higher token usage
  does not imply success. Some runs used about 100M tokens on a single task.
- Command-level error rates range from **9.2% (Grok 4) to 26.7% (GPT-OSS-120B)**. The paper gives a failure-mode
  taxonomy for commands and trajectories.

## Limitations
- 89 tasks means high variance, so small leaderboard gaps are noise. Run multiple trials.
- Docker-based, so GUI, multi-machine, and long-running service tasks are underrepresented.
- Harness and model are confounded. Terminus 2 exists to isolate the model, but "agent" scores mix both.
- Public tasks invite contamination over time.

## How this shows up in Codex / Claude Code / opencode
- **Codex CLI is literally on the leaderboard** and was the top entry in the paper. Interviewers at
  OpenAI or Anthropic may ask what about a harness moves Terminal-Bench scores: robust command execution
  with timeouts and backgrounding (`core/src/unified_exec/`), output truncation, interactive-process
  handling (PTY), sandbox and approval mode (full-auto in evals), and context compaction for long tasks.
- Container plus final-state tests is the same evaluation idea as `codex exec` in CI. Codex's own integration
  tests run the agent against mock model servers *(see `core/tests/`)*.
- Its failure taxonomy (command errors, timeouts, premature completion) is a checklist for harness
  improvements: handling hung processes, interactive prompts, and verifying before declaring done.

## Interview soundbites
- "Terminal-Bench 2.0: 89 hand-verified Docker tasks, judged by tests on the final container state."
- "Codex CLI + GPT-5.2 led at 63%. Even the best agents fail over a third of realistic terminal tasks."
- "More turns or tokens doesn't mean more success. Efficient exploration and verification matter."
- "The harness matters: the same model can swing a lot depending on the agent scaffold."

## Questions an interviewer might ask
1. **How would you improve an agent's Terminal-Bench score without changing the model?** Better process
   management (timeouts, background jobs, PTY for interactive tools), truncated but informative output,
   explicit verification before finishing, retry on transient failures, and compaction for long runs.
2. **What makes a good agent benchmark task?** A well-specified instruction, tests that pass iff the task is
   done, a reproducible environment, an oracle solution, no shortcuts, and realistic difficulty.
3. **Why separate "agent" from "model" in evals?** To attribute gains correctly. Neutral harnesses
   (Terminus 2, mini-SWE-agent) measure the model, and product harnesses measure the whole system.
4. **How many trials would you run, and why?** Several (for example, 5 or more) per task, reporting mean
   and CIs, because with 89 tasks one task is about 1.1 points and agents are stochastic. Consider pass^k
   for reliability.
