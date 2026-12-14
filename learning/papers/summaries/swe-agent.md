# SWE-agent: Agent-Computer Interfaces Enable Automated Software Engineering

**Citation:** John Yang, Carlos E. Jimenez, Alexander Wettig, Kilian Lieret, Shunyu Yao, Karthik Narasimhan, Ofir Press. NeurIPS 2024. arXiv [2405.15793](https://arxiv.org/abs/2405.15793).
**Tier:** P0 · **Reading time:** about 75 min (sections 1–5. Read the ablation table carefully.)

## Problem
LM agents were given interfaces built for humans, such as a raw Linux shell. These are verbose,
unforgiving, and give poor feedback. Do LM agents need their own interfaces, the way humans need IDEs?

## Core method: the Agent-Computer Interface (ACI)
Design principles: **actions should be simple and compact; actions should be efficient
(consolidate common operations); feedback should be informative but concise; guardrails should catch
errors early.**

| Component | Design | Why |
|---|---|---|
| Search | `find_file`, `search_file`, `search_dir`. Results are **suppressed when verbose** (at most 50 results; otherwise the agent is asked to refine the query) | Avoid flooding context with grep output |
| File viewer | `open`, `goto`, `scroll_up/down`. Shows a **100-line window** with line numbers and "(N lines above/below)" | The agent needs location awareness without full-file dumps |
| Editor | `edit start:end <replacement>`, with a **linter guardrail**: syntax errors reject the edit and show the before/after snippet | Prevents cascading broken states |
| Context mgmt | Observations older than the last 5 are each collapsed into a single line | Keeps context focused |
| Feedback | Explicit "Your command ran successfully and did not produce any output" | Empty output confuses models |

The loop is ReAct-style: thought plus one command per turn.

## Key results
- **SWE-bench full: 12.47%** with GPT-4 Turbo, vs. a previous best of **3.8%** (non-interactive RAG).
  **HumanEvalFix: 87.7%.**
- Ablations on a 300-instance Lite subset (GPT-4 Turbo, about 18.0% baseline):
  - Editor **without linting: 15.0 (−3.0)**. **No edit command at all: 10.3 (−7.7)**.
  - **Iterative search** (shell-like "next result"): 12.0 (−6.0). **No search**: 15.7 (−2.3).
  - File window **30 lines: 14.3 (−3.7)**. **Full file: 12.7 (−5.3)**. **100 lines is best.**
  - Keeping the **full history** instead of the last 5 observations: 15.0 (−3.0).
  - Shell-only (no ACI) is much worse.

## Limitations
- The ACI was tuned for GPT-4-era models and Python repos. Stronger models later did fine with plain
  bash plus a file editor (see mini-SWE-agent, about 100 lines, from the same group *(from memory)*).
- One action per turn is slow. There is no parallel tool calls and no test-time scaling.
- ACI design was hand-iterated, not learned.

## How this shows up in Codex / Claude Code / opencode
- **Tool design is ACI design.** Codex exposes:
  - `apply_patch`, a custom diff format (`codex-rs/apply-patch/`, `core/src/tools/handlers/apply_patch*.rs`)
    that validates and fails loudly on context mismatch. That is the linter-guardrail idea: reject bad
    edits instead of corrupting files. Claude Code's `Edit` tool (exact string replace, must be unique)
    and opencode's edit tool play the same role.
  - The shell / `unified_exec` tool (`core/src/unified_exec/`) with a **truncated** output (head and
    tail) to save context, the "concise feedback" principle.
  - Read tools with line ranges (Claude Code `Read` with offset and limit, which outputs line numbers),
    the 100-line window idea.
- The Codex prompt (`core/gpt_5_2_prompt.md`) tells the model to use `rg` and to avoid re-reading files
  after `apply_patch`. Those are guardrails expressed in the prompt.
- Old-observation collapsing corresponds to compaction and tool-output truncation in modern harnesses.

## Interview soundbites
- "LMs are a new kind of user, so they deserve their own UI: the agent-computer interface."
- "Most of SWE-agent's gain came from interface design, not the model. Removing the editor cost about 8 points."
- "Good tool outputs are short, structured, and tell the model what to do next, including when they are empty."
- "Validate edits at the tool boundary. A rejected edit is cheaper than a broken repo three turns later."

## Questions an interviewer might ask
1. **Give an example of ACI design improving results.** Summarized search vs. iterative search (+6), linted
   edits (+3), 100-line windows vs. full files (+5). Each change reduces noise or catches errors early.
2. **Why might full-file viewing hurt?** Context dilution (lost in the middle), cost, and the model losing
   its place. Windowing gives localized attention plus explicit position.
3. **How would you design an edit tool for a coding agent?** Use an anchor-based format (unique string or
   context lines) rather than line numbers that drift, validate atomically, return a concise diff or error,
   optionally run a formatter or linter, and never apply partial edits silently.
4. **Is the ACI still needed with stronger models?** Less of it. Strong models cope with bash, but output
   truncation, edit validation, and concise feedback still pay off in cost and reliability.
