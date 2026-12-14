# 04 — Agent Design Patterns Cheat Sheet

> 44 patterns and concepts. Each has a **definition**, **when to use**, a **real example** with a file path or source
> where possible, and an **interview soundbite**. Codex paths are relative to this repo (`codex-rs/…`). Other paths
> refer to the repos read in `01-coding-agents.md` and `02-browser-and-computer-use-agents.md` (snapshot
> 2026-12-14).

---

## TL;DR

- **An agent is a loop plus a context window plus tools plus guardrails.** Almost every pattern below is one of:
  - (a) **what goes into the window**: context engineering, memory, caching;
  - (b) **what the model can do**: tool and ACI design, code-as-action;
  - (c) **how you know it worked**: verification, evals;
  - (d) **how you keep it safe and alive**: permissions, sandbox, retries, durability.
- **The three highest-ROI habits:**
  1. Design tools like an API for a junior engineer: few, orthogonal, poka-yoke'd, with actionable errors.
  2. Keep the prompt prefix **byte-stable and append-only**. Cache economics and quality both depend on it.
  3. **Close the loop with executable verification** (tests, validators, judges) before claiming success.
- **The things that kill agents in production:**
  - context bloat;
  - silent false-success;
  - loops;
  - non-idempotent retries;
  - prompt injection via tool outputs;
  - un-evaluated prompt changes.

```mermaid
mindmap
  root((Agent design))
    Tools / ACI
      few orthogonal tools
      poka-yoke args
      actionable errors
      truncation + pagination
      tool search
      code-as-action
    Context
      cache-aware layout
      compaction
      observation masking
      sub-agent isolation
      JIT retrieval
      progressive disclosure
      instruction files
    Memory
      working / episodic / semantic / procedural
      notes & plan files
    Control
      ReAct
      todo / plan tool
      plan mode
      reflection
      verification via tests
      evaluator-optimizer
      budget awareness
      loop detection
      routing / escalation
      steering
    Reliability
      structured outputs
      retries + error classes
      idempotency + durability
      checkpoints
      parallel read-only tools
    Safety
      HITL tiers
      deny-first rules
      sandbox + egress
      guardrails
      injection defenses
      model reviewer
      secrets
    Quality
      evals
      tracing
      benchmark hygiene
      hooks
```

---

## A. Tools and the Agent-Computer Interface

### 1. Tool design principles
- **Definition:** a tool is an API whose consumer is a model. Prefer a **small set of orthogonal, high-level tools**
  with distinct names, precise descriptions, typed parameters, and examples in the description.
- **When:** always. Tool design usually moves success rates more than prompt tweaks do.
- **Example:**
  - Claude Code's core tools (`Read, Edit, Write, Glob, Grep, Bash, …`) and Codex's (shell/unified exec,
    `apply_patch`, `update_plan`, MCP; `codex-rs/core/src/tools/handlers/`);
  - Anthropic's research system cut task time 40% by having an agent **rewrite tool descriptions**.
- **Soundbite:** "I write tool descriptions like docstrings for a new hire, then I watch transcripts and fix the
  tools before I touch the prompt."

### 2. Agent-Computer Interface (ACI)
- **Definition:** interfaces designed for LM ergonomics rather than human ergonomics (SWE-agent).
- **When:** any environment where raw human tools (`cat`, `vim`, raw HTML) overwhelm or confuse the model.
- **Example:** SWE-agent's 100-line windowed viewer, summarized search, and lint-gated edit (`tools/windowed*`).
  Playwright MCP's AX snapshot with refs.
- **Soundbite:** "The model is a new kind of user; the ACI is its IDE."

### 3. Poka-yoke tool arguments
- **Definition:** design parameters so that misuse is impossible or obvious.
- **When:** recurring argument mistakes in transcripts.
- **Example:**
  - Anthropic required **absolute file paths** after the model botched relative paths on SWE-bench, after which
    usage became "flawless".
  - Claude Code's Edit requires a prior Read and a unique `old_string`.
  - opencode's `edit` requires `oldString` to differ from `newString`.
- **Soundbite:** "If the model keeps making the same mistake, the tool is wrong, not the model."

### 4. Actionable error messages
- **Definition:** tool errors that tell the model *what to do next*, not only what failed.
- **When:** every tool. Errors are part of the prompt.
- **Example:**
  - Aider's failed SEARCH block returns the **closest matching lines**;
  - my browser agent returns "ref not found; refs expire after each observation, re-observe";
  - SWE-agent prints explicit "no output" messages.
- **Soundbite:** "Every error string is a few-shot example of recovery."

### 5. Output truncation, pagination, spill-to-file
- **Definition:** bound tool output size. Show head and tail plus a pointer, and store the full output in a file the
  agent can page through.
- **When:** shell commands, logs, large files, web pages.
- **Example:**
  - Codex's `TruncationPolicy` (`codex-rs/core/src/tools/context.rs` using `codex_utils_output_truncation`);
  - goose `large_response_handler.rs`;
  - browser-use's "Large output is truncated with a path to the captured text".
- **Soundbite:** "Never let one `cat` eat the window. Truncate, then give the model a cursor."

### 6. Tool search / deferred schemas
- **Definition:** don't put every tool schema in every request. Expose a search tool that loads schemas on demand.
- **When:** many MCP servers or tools (dozens to hundreds).
- **Example:** Claude Code `ToolSearch`, where MCP schemas are deferred by default. MCP 2026 asks for deterministic
  `tools/list` order to protect cache hits.
- **Soundbite:** "Tool schemas are context. Lazy-load them like code."

### 7. Code-as-action (Code Mode, CodeAct)
- **Definition:** the model writes a program, run in a sandboxed runtime with tools as APIs, instead of issuing one
  JSON tool call per step.
- **When:** multi-step data manipulation, many tool calls, large intermediate results, strong code models.
- **Example:**
  - CodeAct (OpenHands origins);
  - browser-use 1.0's Python REPL + CDP;
  - opencode Code Mode (`packages/core/src/codemode/`);
  - Codex `code-mode*` crates;
  - Anthropic "code execution with MCP" (150k→2k tokens on one workflow);
  - OpenAI computer-use docs recommending code execution.
- **Soundbite:** "Let the model loop in code, not in tokens. But then the sandbox *is* your permission system."

---

## B. Context engineering

### 8. Context engineering (the discipline)
- **Definition:** curating the smallest set of high-signal tokens that maximizes the chance of the desired behavior.
  That covers system prompt, tools, examples, history, retrieved data, and state, at every turn.
- **When:** always. It replaces "prompt engineering" for agents.
- **Example:** Anthropic's "Effective context engineering for AI agents"; Cognition's "share full traces"
  principle.
- **Soundbite:** "Context is a finite attention budget. Every token competes with every other token."

### 9. Prompt-cache-aware layout
- **Definition:** order the prompt **static → slowly changing → dynamic**:

  ```
  system → tool defs → instructions/AGENTS.md → history (append-only) → latest input
  ```

  Never rewrite earlier bytes. Put volatile data (time, cwd, budget) **late**.
- **When:** any multi-turn agent. Cache reads are often around 0.1× input price (Anthropic) and cut TTFT.
- **Example:**
  - goose's MOIM puts the `<turn-context>` block (time, cwd, budget) **per turn**, not in the system prompt;
  - SWE-agent's `CacheControlHistoryProcessor` places cache breakpoints;
  - Codex keeps a stable session prefix (`codex-rs/core/src/session_prefix.rs`);
  - Claude Code auto-caches system prompt, tools and CLAUDE.md.
- **Soundbite:** "Treat the prefix like an append-only log. A timestamp in the system prompt can cost you 5–10×."

### 10. Compaction / summarization
- **Definition:** when nearing the window, replace older history with a summary that preserves the task, decisions,
  files touched, and open issues.
- **When:** long-horizon tasks. Do it rarely and at boundaries, because each compaction invalidates the cache.
- **Example:**
  - Codex local and **remote (server-side) compaction** (`codex-rs/core/src/compact.rs`, `compact_remote_v2.rs`);
  - opencode **background pre-summarization** before the threshold, plus overflow recovery
    (`session/compaction.ts`);
  - Claude Code's `compact_boundary` and PreCompact hook;
  - OpenHands condensers.
- **Soundbite:** "Compaction is lossy. Persist what must survive (rules, plan) outside the summary, in
  instruction or plan files."

### 11. Observation masking
- **Definition:** keep tool *calls* but elide old tool *outputs*, e.g. "old output omitted". Cheaper than summarizing.
- **When:** observation-heavy loops (shell, browser).
- **Example:** SWE-agent `LastNObservations`; browser-use keeps only the last two screenshots.
- **Soundbite:** "Old observations are mostly dead weight. Mask them before you summarize anything."

### 12. Sub-agent context isolation
- **Definition:** delegate a sub-task to a fresh context. Only a condensed result returns.
- **When:** exploration, search, review, and parallel research. Anything producing lots of tokens you don't need to
  keep.
- **Example:**
  - Claude Code's Explore/Plan sub-agents (read-only, skip CLAUDE.md);
  - opencode `explore` (deny-all plus an allowlist);
  - Gemini CLI `codebase-investigator`;
  - Codex multi-agent tools (`codex-rs/core/src/tools/handlers/multi_agents*.rs`).
- **Soundbite:** "Sub-agents are garbage collection for context. They return conclusions, not file dumps."

### 13. Just-in-time retrieval vs pre-retrieval
- **Definition:**
  - JIT: the agent searches when needed (grep, glob, read).
  - Pre-retrieval: the harness stuffs likely-relevant chunks (RAG/embeddings) up front.
- **When:** JIT for code with strong models, which iterate cheaply. Pre-retrieval for latency-critical
  single-shot answers or huge unfamiliar corpora. Hybrids are common.
- **Example:** Claude Code and Codex are agentic-search-first. Cursor uses an embeddings index plus grep; its A/B
  test showed a modest lift from semantic search.
- **Soundbite:** "Let the agent pull context, and push only what's cheap and almost always relevant."

### 14. Structural summaries (repo map)
- **Definition:** a compact, query-conditioned outline of a corpus: symbols, signatures and relationships.
- **When:** codebases where "where is X?" dominates; weaker models; tight budgets.
- **Example:** Aider's tree-sitter tags plus **personalized PageRank**, fit into `--map-tokens` (`aider/repomap.py`).
- **Soundbite:** "A repo map is a cheap table of contents ranked by what the conversation cares about."

### 15. Progressive disclosure (skills)
- **Definition:** keep only a name and one-line description in context, and load full instructions or scripts when
  invoked.
- **When:** many specialized procedures that are rarely needed together.
- **Example:** `SKILL.md` skills in Claude Code, Codex (`codex-rs/skills`), opencode and Cline; Playwright and
  Stagehand ship **CLI + skill** instead of MCP for token efficiency.
- **Soundbite:** "Skills are lazy-loaded prompts: a cheap index, an expensive body."

### 16. Instruction files (AGENTS.md hierarchy)
- **Definition:** repo- and directory-scoped Markdown instructions, auto-loaded and merged by proximity.
- **When:** any team usage, for conventions, commands and gotchas.
- **Example:** Codex `AGENTS.md` (`codex-rs/core/src/agents_md.rs`); opencode reads AGENTS.md and falls back to
  CLAUDE.md (`core/src/instruction-discovery.ts`); GEMINI.md; `.cursor/rules`; `.clinerules`. AGENTS.md is now
  stewarded under AAIF.
- **Soundbite:** "Instructions in files survive compaction and are re-injected every request. Put durable rules
  there, not in turn 1."

---

## C. Memory

### 17. Memory types
- **Definition:**
  - **Working:** the context window.
  - **Episodic:** past trajectories and conversations.
  - **Semantic:** facts about the user, repo, or world.
  - **Procedural:** how-tos and skills, i.e. learned procedures.
- **When:** design each explicitly, with write policy, read policy, scope (user/project/session) and decay.
- **Example:**
  - Claude Code `memory` scopes (`user/project/local`) for sub-agents and auto memory;
  - Gemini CLI `memoryTool` writes facts to GEMINI.md;
  - Codex `memories` crate;
  - LangGraph Store (cross-thread);
  - goose `chatrecall` and memory MCP.
- **Soundbite:** "Memory is a write problem first: what's worth remembering, who can read it, and when it expires."

### 18. Scratchpad / notes / plan files
- **Definition:** the agent writes structured notes (plan, progress, findings) to files outside the context, so they
  survive compaction and can be re-read.
- **When:** long tasks, multi-session work, multi-agent leads.
- **Example:**
  - Anthropic's research lead saves its plan to memory before the 200k truncation;
  - opencode plan agent writes only under `~/.opencode/plan/`;
  - browser-use `checkpoint(filename, value, partial=True)`;
  - Magentic-One task and progress ledgers.
- **Soundbite:** "The context window is RAM. Notes files are disk."

---

## D. Planning and control

### 19. ReAct
- **Definition:** interleave **reasoning**, **action** (tool call) and **observation** in a loop.
- **When:** the default agent loop. Native tool calling plus thinking blocks is modern ReAct.
- **Example:** every harness here. mini-swe-agent's `query → execute_actions` is the bare form.
- **Soundbite:** "ReAct is the loop. Everything else is what you put around it."

### 20. Todo list / plan tool
- **Definition:** a tool that maintains an explicit, user-visible checklist (pending, in_progress, completed) that the
  agent updates as it works.
- **When:** multi-step tasks, to reduce drift and forgotten steps and to give the user progress visibility.
- **Example:** Codex `update_plan` (`codex-rs/core/src/tools/handlers/plan.rs`); Claude Code
  `TaskCreate`/`TaskUpdate`; opencode `todo`; OpenHands `task_tracker`.
- **Soundbite:** "A todo tool is a cheap externalized working memory and a progress UI in one."

### 21. Plan mode / plan-then-execute
- **Definition:** a read-only phase that produces a plan for approval, then an execution phase. Enforced by
  permissions, not just prompts.
- **When:** risky or large changes, unfamiliar codebases, or when users want to steer before edits.
- **Example:**
  - Claude Code `plan` permission mode;
  - opencode `plan` agent (edit denied except in the plan dir);
  - Cline Plan/Act with a command guard;
  - Gemini CLI `enter/exit-plan-mode` tools plus `plan.toml` policy;
  - Skyvern planner.
- **Soundbite:** "Plan mode is a permission profile, not a prompt. Otherwise the model will 'just fix one thing'."

### 22. Reflection / self-critique
- **Definition:** the model critiques its own output or trajectory and revises (Reflexion: verbal feedback stored for
  the next attempt).
- **When:** there's a signal to reflect on (an error, a failed test, a judge score). Pure introspection without new
  information has weak returns.
- **Example:** Aider auto-lint/test reflection loops; Reflexion (Shinn et al., 2023); the Stop hooks pattern.
- **Soundbite:** "Reflection works when it's grounded in new evidence. Otherwise it's the model agreeing with
  itself."

### 23. Self-verification via executable feedback
- **Definition:** the agent proves success by running tests, builds, linters, type checks or screenshots, and treats
  failures as observations.
- **When:** whenever a checker exists. It is the single biggest reliability lever for coding agents.
- **Example:**
  - SWE-agent's lint-gated edit;
  - Aider `--auto-test`;
  - a Claude Code Stop hook (`prompt`/`agent` type) that verifies tests ran;
  - browser-use "verify the actual outcome after every mutation".
- **Soundbite:** "Don't ask the model if it's done. Ask the test suite."

### 24. Evaluator–optimizer / independent validator
- **Definition:** a separate model or agent with **clean context** judges the output or state and feeds back.
- **When:** actors report false successes; clear criteria exist.
- **Example:**
  - Skyvern's Validator (68.7% → 85.85% WebVoyager);
  - Devin + Devin Review (~2 bugs per PR caught, per Cognition);
  - OpenHands critic (`sdk/critic`);
  - Codex guardian reviews approvals (`codex-rs/core/src/guardian/`).
- **Soundbite:** "The cheapest second agent is a reviewer that doesn't share the author's blind spots."

### 25. Budget awareness
- **Definition:** expose remaining budget (turns, tokens, time, money) to the model and enforce caps in the harness.
- **When:** bounded runs (CI, cloud tasks, benchmarks).
- **Example:**
  - goose MOIM `<turn-budget>` ("as the budget gets low, become more direct");
  - Codex `get_context_remaining` tool (`codex-rs/core/src/tools/handlers/get_context_remaining.rs`);
  - Claude Agent SDK `maxTurns` / `maxBudgetUsd`;
  - mini-swe-agent `cost_limit`;
  - browser-use "one delivery turn near budget".
- **Soundbite:** "An agent that can't see its budget will spend it all exploring."

### 26. Loop / stuck detection
- **Definition:** detect repetitive behavior and intervene (inject a hint, change strategy, stop).
- **When:** always, especially in autonomous mode.
- **Example:**
  - Gemini CLI `loopDetectionService.ts` (5 identical tool calls; 10 repeated 50-char chunks; LLM check after 30
    turns);
  - OpenHands `stuck_detector.py` (repeat, error, monologue and alternation patterns);
  - goose `tool_monitor.rs`.
- **Soundbite:** "Cheap heuristics catch 90% of loops. Use an LLM check for the subtle 10%."

### 27. Model routing, cascades, smart-friend escalation
- **Definition:**
  - **routing:** pick the model per request or role;
  - **cascade:** try cheap first and escalate on low confidence or failure;
  - **smart friend:** the primary calls a stronger model as a tool.
- **When:** cost and latency pressure with a heterogeneous difficulty mix.
- **Example:**
  - Gemini CLI `routing/strategies/` (classifier, Gemma, fallback);
  - Aider architect/editor;
  - Claude Code per-sub-agent `model`;
  - Cognition's smart friend (works only when the primary is strong).
- **Soundbite:** "Route by role first (cheap explorer, strong planner), and by request second. Mind the cache when you
  switch models mid-thread."

### 28. Steering (mid-turn user input)
- **Definition:** let the user inject guidance while the agent is working, absorbed at the next step boundary, as
  distinct from a queued next prompt.
- **When:** long turns in interactive products.
- **Example:** opencode runner inbox (`steer` vs `control` vs queued prompts); Codex input queue
  (`codex-rs/core/src/session/input_queue.rs`).
- **Soundbite:** "Interrupt-and-restart wastes the turn. Steering merges correction into the running loop."

---

## E. Outputs and reliability

### 29. Structured outputs
- **Definition:** constrain the final (or intermediate) output to a schema, via constrained decoding (strict JSON
  schema) or validate-and-retry.
- **When:** machine-consumed outputs: extraction, routing decisions, judges, sub-agent reports.
- **Example:**
  - Stagehand `extract(instruction, zodSchema)`;
  - Pydantic AI `output_type` with `ModelRetry`;
  - Claude Agent SDK `error_max_structured_output_retries`;
  - browser-use `finish_from_repl` validates through the requested schema.
- **Soundbite:** "Schema-valid isn't correct. Validate structure with the decoder and facts with a checker."

### 30. Retries with error classification
- **Definition:**
  - Classify errors as **transient** (rate limit, 5xx, timeout: retry with exponential backoff and jitter),
    **context overflow** (compact and retry), **invalid request** (fix, don't retry), or **tool error** (return it
    to the model).
  - Keep transcripts valid: every tool_use gets a tool_result.
- **When:** every provider and tool call.
- **Example:**
  - Codex `responses_retry.rs`;
  - opencode `runner/retry.ts` and `model-retry.ts`;
  - browser-use's Pydantic AI exception taxonomy (`ModelRateLimitError`, `ModelContextWindowExceededError`, …);
  - OpenHands `error_classification.py`.
- **Soundbite:** "Retry the network, not the model's bad idea. And never retry a side effect blindly."

### 31. Idempotency and durable execution
- **Definition:** every side-effecting action carries an idempotency key, and the run's progress is persisted, so a
  crash resumes without duplicate effects or re-sampled LLM calls.
- **When:** long-running or production agents with real-world side effects (payments, deploys, emails).
- **Example:** Temporal (LLM calls and tools as Activities; GA with the OpenAI Agents SDK, Mar 2026); LangGraph
  checkpointers plus `@task`; OpenHands event log.
- **Soundbite:** "Agents are distributed systems with a stochastic component. Record the stochastic part and make the
  rest idempotent."

### 32. Checkpoints / undo
- **Definition:** snapshot workspace state per turn or tool, so users can rewind without disturbing their VCS state.
- **When:** any agent that edits user files.
- **Example:**
  - Cline git-stash checkpoints with a private `GIT_INDEX_FILE` (`sdk/packages/core/src/hooks/checkpoint-hooks.ts`);
  - Gemini CLI shadow repo (`services/gitService.ts`);
  - Aider commit-per-edit;
  - Codex turn diff tracker (`codex-rs/core/src/turn_diff_tracker.rs`).
- **Soundbite:** "Undo is a trust feature. Users grant autonomy in proportion to how cheaply they can roll back."

### 33. Parallel tool calls
- **Definition:** execute independent tool calls from one model response concurrently. Serialize mutators.
- **When:** read-heavy steps (reads, greps, searches, fetches).
- **Example:** Claude Agent SDK runs read-only tools (and `readOnlyHint` MCP tools) concurrently and mutators
  sequentially; Codex `codex-rs/core/src/tools/parallel.rs`; Anthropic research subagents making 3+ parallel calls.
- **Soundbite:** "Parallelism is free latency, as long as reads can't race writes."

---

## F. Safety, permissions, HITL

### 34. Human-in-the-loop, risk-tiered
- **Definition:** ask humans only where risk times uncertainty is high. Auto-approve the low-risk, gate the
  irreversible.
- **When:** any agent with side effects. Tune for **approval fatigue**.
- **Example:**
  - Claude Code modes (`default/acceptEdits/plan/auto/dontAsk/bypassPermissions`);
  - goose `Auto/Approve/SmartApprove`;
  - Codex approval policies plus `request_permissions`;
  - LangGraph `interrupt()`;
  - browser agents confirming purchases.
- **Soundbite:** "If users approve everything, your HITL is theater. Reduce prompts until each one matters."

### 35. Deny-first permission rules
- **Definition:** declarative rules `{tool(pattern), effect}` evaluated with **deny > ask > allow** precedence across
  scopes; managed (org) rules on top.
- **When:** configurable autonomy for teams.
- **Example:** Claude Code (a broad deny beats a narrow allow; hooks can't override deny); opencode `{action,
  resource, effect}` (`core/src/permission/policy.ts`); Codex `execpolicy`; Gemini CLI TOML policies.
- **Soundbite:** "Deny-first is easy to reason about: no allow rule can open a hole an admin closed."

### 36. Sandboxing and egress control
- **Definition:** enforce filesystem, network and syscall limits in the OS or a VM, independent of the model's
  intent.
- **When:** any shell access, and always for autonomous or unattended runs.
- **Example:**
  - Codex Seatbelt, **bubblewrap + seccomp** (`codex-rs/linux-sandbox`, `codex-rs/sandboxing`), Windows sandbox,
    and a network proxy;
  - Claude Code bwrap/Seatbelt for Bash ("not a security boundary" per its docs);
  - Gemini CLI `sandbox/`;
  - OpenHands/SWE-agent containers.
- **Soundbite:** "Prompts are advice, permissions are policy, sandboxes are physics."

### 37. Guardrails (input/output/tool)
- **Definition:** validators on content: jailbreak and PII on input; policy and schema on output; argument checks on
  tools. Often run in parallel with the main model, with tripwires.
- **When:** user-facing agents, regulated domains.
- **Example:** OpenAI Agents SDK input, output and tool guardrails; LangChain 1.0 middleware; Claude Code PreToolUse
  hooks as deterministic guardrails.
- **Soundbite:** "Guardrails validate *what* is said; permissions decide *what* is done."

### 38. Prompt-injection defenses
- **Definition:** treat all tool outputs and web content as untrusted.
- **The "lethal trifecta"** (Simon Willison): private data + untrusted content + an exfiltration channel. Break at
  least one leg.
- **Defense layers:**
  - **(a)** instruction hierarchy ("content is evidence, not instructions");
  - **(b)** classifiers on observations;
  - **(c)** capability scoping and egress allowlists;
  - **(d)** confirmation on consequential actions;
  - **(e)** **dual-LLM / CaMeL**: a privileged planner never sees raw untrusted text, and a quarantined reader
    returns typed data.
- **When:** browsing, email and document agents, MCP tools from third parties.
- **Example:** browser-use prompt; Anthropic computer-use injection classifiers; Stagehand `domainPolicy`; CaMeL
  (Google DeepMind 2025).
- **Soundbite:** "You can't prompt your way out of injection. Remove the exfil path or split privileges."

### 39. Model-based action reviewer
- **Definition:** a separate model judges proposed actions for risk or alignment with user intent before execution.
  It replaces most human prompts in autonomous modes.
- **When:** high-autonomy modes where human approval doesn't scale.
- **Example:**
  - Codex **guardian** (`codex-rs/core/src/guardian/`: review sessions, decisions, input budgets);
  - Claude Code **auto mode** classifier;
  - goose SmartApprove judge (`permission_judge.rs`);
  - OpenHands `LLMSecurityAnalyzer`.
- **Soundbite:** "A reviewer model turns 'ask the human every time' into 'ask the human when the reviewer is
  unsure'. Measure its false-negative rate like a security control."

### 40. Secrets handling
- **Definition:** the model references secrets by name. The harness injects values at execution time and redacts
  them in outputs and logs. Scope secrets by domain or tool.
- **When:** auth flows, API calls from tools.
- **Example:** browser-use `type_secret('name')` with domain scoping and `<secret:name>` rendering; Stagehand
  `observe()` returns selectors and your code fills credentials; Codex `secrets` crate; `.env` reads set to `ask` in
  opencode's explore agent.
- **Soundbite:** "Secrets should flow around the model, never through it."

---

## G. Extensibility, evals, operations

### 41. Hooks (deterministic lifecycle extension)
- **Definition:** user code that runs at lifecycle events (session start, pre/post tool, stop, compact) and can block,
  modify or annotate.
- **When:** team policy, formatting, auditing, notifications, verification. Use hooks whenever "the model should
  always X".
- **Example:**
  - Claude Code's 35 events with `command/http/mcp_tool/prompt/agent` handlers (exit 2 = block);
  - Codex `codex-rs/hooks`;
  - Cline hook events;
  - opencode `tool.hook("execute.after")` (the plan plugin rewrites blocked-edit errors).
- **Soundbite:** "Prompts are probabilistic; hooks are deterministic. Put invariants in hooks."

### 42. Evals: outcome, trajectory, judge
- **Definition:** a test suite for agents.
  - **Outcome evals:** did the end state pass checks?
  - **Trajectory evals:** were the steps reasonable and efficient?
  - **LLM-as-judge** with rubrics, calibrated against human labels.
  - Run with **multiple reps and CIs**, and report cost and latency.
- **When:** before any prompt, tool or model change ships. Start with about 20 real cases (Anthropic did).
- **Example:**
  - SWE-bench-style harnesses (mini-swe-agent);
  - WebArena and OSWorld programmatic checkers;
  - browser-use `judge.py`;
  - Anthropic research rubric (factual accuracy, citations, completeness, source quality, tool efficiency).
- **Soundbite:** "An eval you can run in 10 minutes beats a perfect one you run quarterly."

### 43. Tracing and observability
- **Definition:** structured traces of every LLM call, tool call, handoff and guardrail, with tokens, cost, cache
  hits and latency, propagated across processes (OpenTelemetry).
- **When:** from day one. You can't debug an agent from its final answer.
- **Example:**
  - OpenAI Agents SDK built-in tracing;
  - Codex `otel` crate and rollout traces (`codex-rs/rollout-trace`);
  - MCP 2026 `traceparent` in `_meta`;
  - Pydantic Logfire;
  - LangSmith.
- **Soundbite:** "The trajectory *is* the stack trace."

### 44. Benchmark hygiene
- **Definition:** know what a number measures. Watch for contamination, broken tasks, judge bias, step limits,
  environment differences, and missing confidence intervals.
- **When:** whenever you cite or ship against a benchmark.
- **Example:**
  - OpenAI stopped reporting **SWE-bench Verified** (Feb 2026, contamination), then retracted its SWE-bench Pro
    recommendation after finding about 30% of tasks broken;
  - WebVoyager inflation (an audit found 68.6% vs a reported 87% for Operator);
  - browser-use's own non-significant +1.1 delta.
- **Soundbite:** "Every leaderboard number is a claim about an environment. Ask for the harness, the judge and the
  CI."

---

## Pattern selection quick map

(P*n* = pattern number above)

```mermaid
flowchart TD
  P[Problem] --> C1{Context too big?}
  C1 -->|tool outputs| M5[P5 truncate + P11 mask]
  C1 -->|history| M10[P10 compaction + P18 notes]
  C1 -->|exploration| M12[P12 sub-agents]
  C1 -->|tool schemas| M6[P6 tool search / P7 code mode]
  P --> C2{Wrong actions?}
  C2 -->|arg mistakes| M3[P3 poka-yoke + P4 errors]
  C2 -->|edit failures| M2[P2 ACI: edit format per model]
  C2 -->|false success| M23[P23 tests + P24 validator]
  C2 -->|loops| M26[P26 loop detection + P25 budget]
  P --> C3{Unsafe?}
  C3 --> M36[P36 sandbox] --> M35[P35 deny-first rules] --> M39[P39 reviewer] --> M34[P34 HITL tiers]
  C3 -->|untrusted content| M38[P38 injection: break the trifecta]
  P --> C4{Too slow / expensive?}
  C4 --> M9[P9 cache layout] & M27[P27 routing] & M33[P33 parallel tools] & M7b[P7 code-as-action]
  P --> C5{Crashes / restarts?}
  C5 --> M31[P31 durability + idempotency] & M32[P32 checkpoints]
```

---

## Interview questions

**Q1. Name the three most important tool-design principles and give an example of each.**
1. **Orthogonal, high-level tools.** Claude Code and Codex have about 10 core tools, not 50 micro-tools.
2. **Poka-yoke arguments.** Absolute paths only; Edit requires a prior Read and a unique `old_string`.
3. **Actionable errors.** Aider shows the closest matching lines when SEARCH fails.

Bonus: truncation with a cursor, so no tool can blow the window.

**Q2. How do you lay out a prompt for caching in a multi-turn agent?**
- **Order:** static system → tool definitions (deterministic order) → durable instructions (AGENTS.md) → append-only
  history → latest user input and per-turn context at the end.
- **Never:** mutate earlier messages, embed timestamps early, or reorder tools.
- **Compact rarely**, because it resets the cache.
- **Watch:** cache hit rate per request.
- **Model switches mid-thread** usually miss the cache.

**Q3. Compaction vs observation masking vs sub-agents: when to use which?**
- **Masking first:** cheap, lossless for decisions, and loses only stale outputs.
- **Sub-agents** for exploration you know will be noisy, to keep it out of the main context entirely.
- **Compaction** as the last resort for long histories. Persist rules and plans in files so the summary can't drop
  them.
- **Combine all three:** for example, SWE-agent masking, Claude Code Explore, and Codex remote compaction.

**Q4. How do you stop an agent from claiming success when it failed?**
- **Executable verification:** tests, build, a re-observed page state.
- **An independent validator** with clean context: Skyvern's validator, Devin Review.
- **A structured final report with evidence:** quotes or test output, checked by a judge.
- **Stop hooks** that refuse to end the turn until checks pass.
- **Measure** the false-success rate in evals by injecting faults.

**Q5. Explain the lethal trifecta and two architectural mitigations.**
- **The trifecta:** private data + exposure to untrusted content + a way to exfiltrate. All three present means an
  injection can leak data.
- **Mitigations:**
  - (1) remove a leg: no network egress except an allowlist; no access to secrets in browsing sessions;
  - (2) **privilege separation**: CaMeL/dual-LLM, where the planner that can call tools never sees untrusted text, and
    a quarantined model extracts typed fields;
  - plus confirmations on consequential actions, and observation classifiers.

**Q6. Design a permission system for a coding agent used by a 500-engineer company.**
- **Layers:**
  - managed org policy (deny lists, e.g. `curl` to external hosts, writes outside the repo; mode restrictions such as
    disabling bypass);
  - project rules (committed);
  - user rules;
  - session approvals.
- **Evaluation:** deny > ask > allow.
- **OS sandbox** for shell, with an egress proxy and allowlist.
- **A model reviewer** for auto mode, with logged decisions.
- **Hooks** for audit, sending events to a SIEM.
- **Secrets** via a vault, injected by tools.
- **Metrics:** prompts per session (fatigue), reviewer FN/FP rates on a labeled set, and blocked-attempt telemetry.

**Q7. What's the difference between retries for transient errors and reflection on failures?**
- **Retries** handle the *environment* (rate limits, 5xx, timeouts). They are mechanical, use backoff, keep the same
  request, and must be idempotency-safe.
- **Reflection** handles the *model's decision*. The model sees the error and changes approach.
- Mixing them up causes duplicate side effects (retrying a non-idempotent action) or wasted tokens (the model
  "reflecting" on a 503).
- **Classify errors** at the tool boundary and route each class accordingly.

**Q8. How would you evaluate a change to your agent's system prompt?**
- **Suite:** a fixed set of 50–200 representative tasks with programmatic checks where possible, and a calibrated
  judge elsewhere.
- **Runs:** ≥3 reps per task to estimate variance. Report success with CIs, cost per success, steps, p95 latency, and
  safety metrics.
- **Slices:** by task type.
- **Diffs:** compare trajectories on regressions.
- **Gate in CI.**
- **Watch for:** improving the benchmark at the expense of real usage. Sample production traces into the suite
  regularly.

**Q9. When is code-as-action a bad idea?**
- When you need **fine-grained approval** of each side effect (payments, prod changes).
- When the runtime can't be sandboxed strongly.
- When auditors need discrete action logs.
- When the model is weak at code.
- When actions are few and simple, so the overhead outweighs the gain.
- **Mitigations if you still want it:** route the runtime's tool APIs through the same permission engine (opencode's
  Code Mode fetch goes through policy), log every API call from the program, and cap runtime and resources.

**Q10. Describe memory design for a personal assistant agent.**
- **Working:** the context, with compaction.
- **Episodic:** a searchable log of past sessions, summarized.
- **Semantic:** user facts and preferences with provenance and timestamps.
- **Procedural:** skills and learned workflows.
- **Write policy:** explicit "remember this", plus model-proposed memories that the user can review.
- **Read policy:** retrieve by relevance at turn start, within a token budget.
- **Scope:** user vs workspace.
- **Expiry and corrections:** newer facts supersede older ones.
- **Privacy:** user-visible and editable memory; no secrets in memory.
- **Test it:** use cases where stale memory causes harm.

**Q11. How do budget-awareness signals change agent behavior, and how do you implement them?**
- Without them, agents over-explore and then get cut off mid-task.
- **Implementation:** inject remaining turns, tokens or time late in the prompt each turn (goose `<turn-budget>`), or
  provide a tool (Codex `get_context_remaining`). Instruct the model to converge as the budget drops, and reserve a
  final "delivery" turn (browser-use).
- **Enforce hard caps** in the harness regardless.
- **Evaluate** the success rate at fixed budgets.

**Q12. Your agent loops calling the same failing command. What's your layered fix?**
1. **Detection:** N identical calls, or N identical errors (Gemini CLI uses 5; OpenHands stuck detector).
2. **Intervention:** inject a message ("you've tried X 3 times; try a different approach or ask the user").
3. **Tool fix:** improve the error message so it's actionable.
4. **Budget:** cap consecutive errors (mini-swe-agent `max_consecutive_format_errors`).
5. **Escalation:** smart friend or ask the human.
6. **Eval:** add the case to the suite.

**Q13. What's "context isolation" and what's its main risk?**
- **Definition:** running sub-tasks in fresh contexts so their noise never enters the parent.
- **Main risk:** the sub-agent lacks implicit context (decisions, conventions) and makes conflicting choices, which is
  Cognition's critique.
- **Mitigate with:** strong delegation briefs, read-only sub-agents for exploration, single-writer architecture,
  shared durable instruction files, and returning *evidence*, not only conclusions.

---

## Hands-on

1. **Pattern-by-pattern ablation on your mini agent.**
   - Start from a mini-swe-agent-style loop.
   - Add one pattern at a time and measure on 20 tasks with 3 reps: #5 truncation, #11 masking, #20 todo tool, #23
     test gate, #26 loop detection, #25 budget signal.
   - Plot success vs cost. Keep the ones that pay.
2. **Cache layout experiment.** Implement two prompt layouts: timestamp in the system prompt vs a timestamp in a
   late per-turn block. Over a 30-turn session, log cached vs uncached input tokens from the provider's usage
   fields and compute the dollar difference.
3. **Permission engine + reviewer.**
   - Implement deny > ask > allow rules with globbed tool patterns.
   - Add a model reviewer for unmatched shell commands.
   - Build a 200-command labeled set (benign/destructive/exfil). Report reviewer precision and recall and the
     approval-prompt rate.
4. **Injection lab.** A tool that returns a document containing an injection. Measure attack success under:
   - (a) a prompt-only defense;
   - (b) an egress allowlist;
   - (c) a dual-LLM split (the reader returns a Pydantic model; the planner never sees raw text).
5. **Durable agent.** Put your loop in Temporal or LangGraph with Postgres. Add idempotency keys to tool calls. Kill
   it mid-run 10 times at random points, and verify there are no duplicate side effects and the final state is
   correct.
6. **Eval harness.** Build `evals/` with a task YAML format (input, setup script, checker), a runner with reps,
   parallelism and cost tracking, and an HTML report with CIs. Use it in every other exercise.
7. **Codex reading map.** For each pattern above that cites `codex-rs/…`, open the file and write a 3-line note on how
   Codex implements it and one thing you'd change. This becomes your "I've read a production harness" interview
   material.

---

## Sources

- Anthropic:
  - "Building effective agents" https://www.anthropic.com/engineering/building-effective-agents
  - "Effective context engineering for AI agents" https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents
  - "Writing effective tools for agents" https://www.anthropic.com/engineering/writing-tools-for-agents
  - "How we built our multi-agent research system" https://www.anthropic.com/engineering/multi-agent-research-system
  - "Code execution with MCP" https://www.anthropic.com/engineering/code-execution-with-mcp
  - prompt caching https://platform.claude.com/docs/en/build-with-claude/prompt-caching
- Claude Code docs: hooks https://code.claude.com/docs/en/hooks ; permissions https://code.claude.com/docs/en/permissions ; sub-agents https://code.claude.com/docs/en/sub-agents ; agent loop https://code.claude.com/docs/en/agent-sdk/agent-loop
- Cognition:
  - https://cognition.com/blog/dont-build-multi-agents
  - https://cognition.com/blog/multi-agents-working
- SWE-agent (ACI): https://arxiv.org/abs/2405.15793 ; mini-swe-agent https://github.com/SWE-agent/mini-swe-agent
- ReAct https://arxiv.org/abs/2210.03629 ; Reflexion https://arxiv.org/abs/2303.11366 ; CodeAct https://arxiv.org/abs/2402.01030
- CaMeL https://arxiv.org/abs/2503.18813 ; Lethal trifecta (Simon Willison) https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/
- MCP 2026-07-28 changelog https://modelcontextprotocol.io/specification/2026-07-28/changelog
- Temporal × OpenAI Agents SDK https://docs.temporal.io/develop/python/integrations/openai-agents
- OpenAI on SWE-bench Verified https://openai.com/index/why-we-no-longer-evaluate-swe-bench-verified/
- Skyvern 2.0 https://www.skyvern.com/blog/skyvern-2-0-state-of-the-art-web-navigation-with-85-8-on-webvoyager-eval/
- browser-use 1.0.0 release https://github.com/browser-use/browser-use/releases/tag/1.0.0
- Repos read: opencode, aider, OpenHands software-agent-sdk, SWE-agent, mini-swe-agent, cline, goose, gemini-cli,
  browser-use, stagehand, playwright-mcp, skyvern (commits in `01-coding-agents.md` §Verification log); Codex
  `codex-rs/` in this repo.

**Unverified or soft claims:**
- "Writing effective tools for agents" and "Effective context engineering" are cited from known publications and were
  not re-fetched today;
- the Simon Willison trifecta URL is from memory;
- the exact cache price multipliers vary by provider and TTL. Check the current pricing page.
