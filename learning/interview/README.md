# AI-Agent Engineering Interview Kit

A prep kit for software engineers interviewing for **AI-agent engineering** roles: agent product,
agent infra/platform, coding agents, evals, and forward-deployed work at frontier labs (OpenAI,
Anthropic, Google DeepMind), coding-agent companies (Cursor, Cognition, Sourcegraph, Replit,
Vercel v0, Factory, Augment), agent platform startups (Sierra, Decagon, LangChain, etc.), and
"AI teams" inside larger companies.

The study anchor is the **OpenAI Codex CLI** source tree in this repo (`codex-rs/`). It is a
production coding agent whose design decisions line up closely with what interviewers ask about:
the agent loop, tool routing, sandboxing, approvals, context compaction, sub-agents, memory,
retries, and prompt-cache stability. When this kit says "in Codex, X lives in
`codex-rs/core/src/...`", go read that file. Interviewers can tell the difference between someone
who has read a real agent harness and someone who has only used LangChain.

> Snapshot date: 2026-12-14. Loop formats change quickly. Treat the loop descriptions below as
> "what is common," and always ask your recruiter for the exact format of each round. Recruiters
> at these companies will usually tell you a lot if you ask directly.

---

## Contents

| File | What it is | When to use it |
|---|---|---|
| `README.md` (this) | Role taxonomy, loop formats, study plan | Day 1, and again the week before onsite |
| `01-question-bank.md` | 133 conceptual questions with strong answers; red-flag answers on the top 40 | Daily flashcards; out-loud practice |
| `02-live-coding-drills.md` | 12 timed practical drills (45-90 min) in Python with hints and solution sketches | 3-4 drills/week, timed, no AI assistance |
| `03-system-design.md` | 5 agent-product system design questions with full model answers | Whiteboard practice; read Codex code alongside |
| `04-project-deep-dive-and-story-bank.md` | How to pitch and defend your "mini-codex" replication project; STAR stories; resume bullets | Before any screen; refine as the project matures |
| `05-mock-interview-scripts.md` | 4 full mock scripts with follow-ups and rubrics; self-grading rubric | Last 2 weeks; run with a friend or an LLM |

---

## 1. What these roles are

"AI engineer" is an overloaded title. Before you prepare, figure out which of these four you are
actually interviewing for, because the loops weight different skills.

### 1.1 Agent product engineer (applied AI / "AI engineer")

**What they build:** The user-facing agent: the loop, tools, prompts, UX of approvals and
streaming, evals for their product's tasks. Think "the Codex CLI team," "Cursor Agent," "Claude
Code," "Devin's planner," "Sierra's customer-service agent," "v0."

**Core skills:**
- Writing an agent loop from scratch and knowing where it breaks (tool errors, loops, stop
  conditions, context overflow).
- Tool design: schemas, descriptions, error messages written for a model, output truncation.
- Context engineering: what goes in the window, in what order, and how to keep the prefix
  cache-stable.
- Pragmatic evals: building a task set, graders, regressions on prompt/model changes.
- Product sense: when to ask the human, how to show progress, how to make failure legible.

**What the loop over-indexes on:** LLM-practical coding ("build an agent in 60 minutes"),
product-flavoured system design, project deep dive.

### 1.2 Agent infra / platform engineer

**What they build:** The runtime under many agents: sandboxes and execution environments,
tool-calling gateways, MCP hosting, session/state stores, rollouts and replay, model routing,
rate limiting, cost accounting, observability/tracing, durable execution for long-running tasks.
Think "Codex cloud environments," "Anthropic Managed Agents," "Modal/E2B/Daytona sandboxes,"
"LangGraph Platform," "Temporal for agents."

**Core skills:**
- Distributed systems fundamentals (queues, idempotency, backpressure, durability, multi-tenancy).
- Isolation: containers vs gVisor vs Firecracker microVMs vs seccomp/landlock; network egress
  control; secrets handling.
- Streaming protocols (SSE, WebSockets), long-lived sessions, resumability.
- Cost/latency: prompt caching, KV-cache reuse, batching, speculative execution of tools.

**What the loop over-indexes on:** classic coding, infra-heavy system design (but with agent
twists: "design a sandbox fleet for 100k concurrent agent sessions"), and debugging.

### 1.3 Research engineer: evals / RL / post-training for agents

**What they build:** Benchmarks and graders (SWE-bench-style, terminal tasks, tool-use
benchmarks), RL environments for agentic training, reward models/graders, data pipelines from
agent trajectories, and analysis tooling.

**Core skills:**
- Eval design: contamination, variance, pass@k vs pass^k, grader reliability, statistical
  significance with small N.
- RL environment design: reward hacking, verifiable rewards, episode resets, determinism.
- ML fundamentals: transformers, sampling, fine-tuning (SFT, DPO, RLHF/RLAIF/RLVR), KV cache.
- Strong Python, data wrangling, and comfort reading trajectories at scale.

**What the loop over-indexes on:** ML/LLM fundamentals, an eval-design discussion, coding (often
numpy/pandas or harness code), research taste ("what would you measure next?").

### 1.4 Forward-deployed / solutions / applied engineer

**What they build:** Agents for specific customers on top of the platform: integrating
customer tools/APIs, writing prompts and evals for the customer domain, debugging production
failures with the customer, turning repeated patterns into product feedback.

**Core skills:** Speed of building, communication, scoping, debugging under ambiguity,
customer empathy, the ability to say "no, that's unsafe" diplomatically.

**What the loop over-indexes on:** customer-conversation simulation (role-play with an
interviewer acting as the customer), take-home builds, behavioral.

### 1.5 Quick fit table

| Signal you have | Strongest fit |
|---|---|
| Shipped LLM features to users, love UX/prompts/evals | Agent product |
| Backend/infra background, k8s, sandboxes, queues | Agent infra/platform |
| ML degree or research, can talk about RL and eval statistics | Research engineer (evals/RL) |
| Consulting/solutions background, love customers, fast prototyper | Forward-deployed |

Most people interviewing from a general SWE background with a strong agent side project (like
the mini-codex replication in `learning/replication/`) are best positioned for **agent product**
or **agent infra** roles. Frame your story accordingly.

---

## 2. What the loops look like (late 2026)

Common pattern across companies: 4-6 rounds after a recruiter screen. Usually only one is a
classic algorithms round; the rest are applied. Several companies now run a **take-home or
live "build an agent"** exercise and a follow-up discussion of it. Some companies allow, or even
expect, AI coding assistants in some rounds; others ban them. **Ask, for every round.**

### 2.1 Round types

#### A. Recruiter / hiring-manager screen (30 min)
- "Why agents? Why us?" Have a crisp answer tied to something you built.
- 2-minute project pitch (see `04-project-deep-dive-and-story-bank.md`).
- They are checking for: genuine hands-on experience, not just API wrapping; ability to explain
  trade-offs; level calibration.

#### B. Classic coding (45-60 min)
- LeetCode medium, sometimes with a practical skin: "implement an LRU cache," "rate limiter,"
  "parse this log format," "topological sort of tasks," "interval merging for diff hunks."
- Agent-flavoured variants appear: "implement a token-bucket rate limiter for an LLM API,"
  "implement a trie for tool-name autocompletion," "diff two files line-by-line (LCS)."
- Prep: standard practice, plus drills 2, 3, 4, 6, 7, 9 in `02-live-coding-drills.md`, which are
  also good algorithmic practice.

#### C. LLM-practical / "build an agent" (60-90 min live, or 2-8 hour take-home)
This is the round most specific to agent roles. Typical prompts:
- "Here is an OpenAI-compatible endpoint and a key. Build an agent that can answer questions
  about this repo using `read_file`, `list_dir`, and `grep` tools." (60 min)
- "Build a CLI agent that fixes the failing test in this small repo." (90 min, or take-home)
- "Here is a buggy agent loop. Find out why it loops forever / why it fails on tool errors."
- "Add streaming output and parallel tool calls to this agent."
- "Implement a context-compaction strategy and show it works on this long transcript."
- "Write an eval for this agent; tell us what its pass rate is and why it fails."

What they grade:
1. **Does it work end-to-end** in the time box (most important)? A working ugly loop beats an
   elegant unfinished abstraction.
2. **Loop hygiene:** max iterations, tool errors returned to the model as observations (not
   crashes), every tool call answered with a tool result, clear stop condition.
3. **Tool design:** good names/descriptions/JSON schemas, truncated outputs, useful errors.
4. **Verification habit:** did you run it, look at transcripts, add a tiny eval?
5. **Communication:** narrating trade-offs ("I'm truncating to 10k chars head+tail because...").

Prep: all 12 drills, especially 1, 2, 4, 5, 10. Practice with a timer and with an actual API.
Have a personal "starter kit" you can type from memory in 5 minutes (drill 1's skeleton).

#### D. System design (45-60 min)
Two flavours:
- **Agent product architecture:** "Design a coding agent," "design sub-agents," "design memory,"
  "design a support agent with HITL." See `03-system-design.md`.
- **Infra with agent twist:** "Design a sandbox service for millions of agent runs," "design the
  serving path for a tool-calling API with prompt caching," "design a trajectory store for RL."

What they grade: requirements gathering (especially **trust boundaries and failure modes**),
a clear loop/state diagram, where state lives, how you handle context limits, how you evaluate
and roll out changes, and cost/latency numbers. Agent design rounds punish hand-waving about
"the LLM decides" — they want to know what the harness enforces deterministically.

#### E. ML / LLM fundamentals (30-60 min)
Heavier for research-engineer roles; lighter (often folded into other rounds) for product/infra.
Topics: tokenization, attention and KV cache, sampling (temperature/top-p), context windows and
long-context degradation, fine-tuning vs prompting, function calling mechanics, reasoning models,
eval statistics. See section 1 of `01-question-bank.md`.

#### F. Project deep dive (45-60 min)
An interviewer picks your best project and drills down until you hit the edge of your knowledge.
For agent roles they push on: why this architecture, how you measured it, what broke, what you'd
do with 10x users, and safety. See `04-project-deep-dive-and-story-bank.md`.

#### G. Behavioral / values (30-45 min)
Standard STAR, but with agent-specific themes: shipping under eval uncertainty, a safety call you
made, debugging non-deterministic failures, disagreeing about a model/product trade-off,
working with researchers. Frontier labs additionally probe for **safety mindset** and mission
alignment — have a genuine, specific view, not a slogan.

#### H. Customer simulation (forward-deployed / some product roles)
An interviewer plays a customer with a vague, partly unsafe request ("we want the agent to
issue refunds automatically"). Graded on discovery questions, scoping, risk identification,
and proposing a phased plan with HITL and evals.

### 2.2 Representative loops by company type

These are typical shapes based on candidate reports and company guidance; verify with your
recruiter.

| Company type | Typical loop |
|---|---|
| Frontier lab, applied/product | Recruiter → tech screen (practical coding) → take-home or live build → onsite: system design, coding, project deep dive, behavioral/values |
| Frontier lab, research engineer | Recruiter → coding screen → onsite: ML fundamentals, coding (often numpy/harness), eval/research design discussion, deep dive, behavioral |
| Coding-agent startup (Cursor, Cognition, etc.) | Founder/HM call → hard practical coding (sometimes a paid work trial of 1-5 days) → system design → team fit |
| Agent platform startup | HM screen → take-home "build an agent" → walkthrough of take-home → applied system design → behavioral |
| Big-tech AI team | Standard SWE loop (2 DSA, 1 design, 1 behavioral) + 1 LLM/ML round |

**Work trials** (paid, 1-5 days working on the real codebase) are common at small, fast-growing
companies. Treat them like a real job: ship something small and finished, write a clear PR,
ask good questions early.

### 2.3 Trends to be ready for (late 2026)

- **AI-assisted rounds.** Some companies let you use Cursor/Claude Code/Codex in a coding round
  and grade how you direct and verify the agent. Practice both: coding without assistance, and
  coding with an agent while narrating how you review its output. If allowed, never paste output
  you haven't read; interviewers watch for that.
- **Evals as a first-class skill.** Expect "how would you know it got better?" in every round.
  Have numbers from your own project.
- **Failure-mode questions.** "The tool call timed out — did the refund go through?" tests
  idempotency and state reconciliation, not prompting.
- **Context engineering > prompt engineering.** Questions about compaction, memory, retrieval,
  tool output budgets, and cache stability have replaced "write a good prompt."
- **Agent security.** Prompt injection via tool outputs, sandbox escapes, approval UX, egress
  control, and least-privilege tools are now standard topics, not niche ones.
- **Multi-agent skepticism.** Interviewers like candidates who can say when *not* to use multiple
  agents and who understand context isolation as the real benefit.
- **MCP literacy.** Know the protocol shape (JSON-RPC, stdio vs streamable HTTP, tools/resources/
  prompts, capability negotiation) and its security problems (tool poisoning, confused deputy).

---

## 3. How to use this kit

### 3.1 The six-week plan (adjust to your timeline)

| Week | Focus | Concrete output |
|---|---|---|
| 1 | Fundamentals + Codex reading | Read `codex-rs/core/src/session/turn.rs` (turn loop doc comment), `tools/router.rs`, `tools/parallel.rs`, `tools/orchestrator.rs`, `compact.rs`. Do questions 1-40 of the bank out loud. Drills 1, 2. |
| 2 | Tools and editing | Drills 3, 4, 6. Read `codex-rs/apply-patch/src/seek_sequence.rs` and `codex-rs/core/src/unified_exec/mod.rs`. Questions 41-80. |
| 3 | Context, reliability, evals | Drills 5, 7, 9, 10. Read `context_manager/`, `responses_retry.rs`. Questions 81-133. Start collecting metrics on your mini-codex. |
| 4 | System design | All 5 designs in `03-system-design.md`, each first from a blank page (45 min) then compare. Drills 8, 11, 12. |
| 5 | Project + stories | Write your pitch, whiteboard script, 6 STAR stories. Have someone grill you with the 15 probes. |
| 6 | Mocks | Run all 4 mock scripts at least once, two of them twice. Redo the drills you were slowest on. |

### 3.2 How to practice each file

- **Question bank:** Do not read answers silently. Answer out loud first (60-90 seconds), then
  compare. Mark each question green/yellow/red. Re-do red ones every 3 days. The "red flag"
  answers show what *sounds* reasonable but signals inexperience; make sure you are not giving them.
- **Drills:** Set a timer. No AI assistance for the first attempt. Use a real OpenAI-compatible
  endpoint (OpenAI, a local vLLM/Ollama server, or an OpenRouter key) so you hit real failure
  modes (malformed arguments, missing tool calls, rate limits). Reveal hints one at a time only
  when stuck for 5+ minutes. After the timer, compare with the reference sketch and write down
  the one thing you'd do differently.
- **System design:** Talk through each design out loud with a whiteboard (Excalidraw is fine).
  Record yourself once; most people discover they never state requirements or never mention evals.
- **Project deep dive:** Your mini-codex project is your single highest-leverage asset. A
  candidate who can say "my agent passes 23/40 of my SWE-style tasks at $0.11/task; compaction
  raised pass rate on long tasks from 4/10 to 7/10; here's the trajectory where it failed" beats
  one with three more LeetCode hards solved.
- **Mocks:** Use the scripts with a friend, or paste the interviewer section into an LLM and
  tell it to stay in character, ask follow-ups, and grade you with the rubric at the end.

### 3.3 Codex reading map (where to look for each interview topic)

All paths relative to `codex-rs/`.

| Topic | Where in Codex |
|---|---|
| Overall crate layout | `core/` (agent engine), `tui/` (interactive UI), `exec/` (headless `codex exec`), `cli/` (entry/multitool), `app-server/` (JSON-RPC server for IDE/desktop clients), `protocol/` (Op/Event types) |
| Submission/event protocol | `protocol/src/protocol.rs` (`enum Op`, `struct Event`, `enum EventMsg`), `docs/protocol_v1.md` |
| The turn loop | `core/src/session/turn.rs` (doc comment: sample → function calls → execute → resample until a message-only response), `core/src/tasks/mod.rs` (`SessionTask` trait: regular, review, compact, user shell) |
| Tool routing and registry | `core/src/tools/router.rs` (exposure modes: direct, deferred, hidden, code-mode-only), `core/src/tools/registry.rs`, `core/src/tools/handlers/` |
| Parallel tool calls | `core/src/tools/parallel.rs` (an `RwLock` gate: parallel-safe tools take a read lock, others take the write lock) |
| Approval + sandbox + retry | `core/src/tools/orchestrator.rs` (approval → sandbox selection → run → on sandbox denial, maybe retry with escalated permissions), `core/src/tools/sandboxing.rs` |
| Sandbox policy types | `protocol/src/protocol.rs` (`SandboxPolicy::{ReadOnly, WorkspaceWrite, DangerFullAccess}`, `AskForApproval::{UnlessTrusted, OnRequest, Granular, Never}`) |
| OS sandboxes | `sandboxing/` (platform selection; macOS Seatbelt), `linux-sandbox/` (bubblewrap + seccomp + network namespaces), `windows-sandbox-rs/`; `network-proxy/` for egress policy |
| Command allow/deny rules | `execpolicy/` and `docs/execpolicy.md` (at repo root) |
| Shell tool | `core/src/unified_exec/` (PTY processes, `exec_command` + `write_stdin`, yield times, output caps), `utils/head-tail-buffer/` |
| Output truncation | `utils/output-truncation/`, `core/src/tools/mod.rs` (formatting exec output with truncation policy) |
| File editing | `apply-patch/` (`parser.rs`, `seek_sequence.rs` fuzzy context matching, `streaming_parser.rs`), `core/src/tools/handlers/apply_patch.rs` |
| Plans | `core/src/tools/handlers/plan.rs` (`update_plan` tool) |
| Context / history | `core/src/context_manager/history.rs`, `normalize.rs` (stable synthetic IDs to keep prompt-cache reuse) |
| Compaction | `core/src/compact.rs`, `compact_remote*.rs`, `compact_token_budget.rs`, `session/async_compaction.rs`; prompt in `prompts/templates/compact/prompt.md` |
| Project instructions | `core/src/agents_md.rs` (AGENTS.md discovery from project root to cwd) |
| Sub-agents | `core/src/agent/` (`control.rs`, `role.rs`, `registry.rs`), tools `spawn_agent`, `send_input`, `wait_agent`, `close_agent`, `resume_agent` in `core/src/tools/handlers/multi_agents*.rs` |
| LLM-based approval reviewer | `core/src/guardian/` |
| Long-term memory | `memories/README.md` (two-phase pipeline: per-rollout extraction then consolidation) |
| Persistence/resume | `rollout/` (JSONL transcripts), `state/` (SQLite state DB) |
| Retries | `core/src/responses_retry.rs` |
| MCP | `codex-mcp/`, `rmcp-client/`, `core/src/mcp_tool_call.rs`, `core/src/tools/handlers/mcp.rs`; deferred tools via `tool_search` |
| Hooks | `hooks/`, `core/src/hook_runtime.rs` (PreToolUse/PostToolUse, pre/post compact) |

### 3.4 Answer style that reads as "senior"

Across every round, strong candidates do the same few things:

1. **State the failure mode before the solution.** "The danger with naive truncation is you cut
   the error at the end of the build log, so I'd keep head and tail."
2. **Name what the harness enforces vs what the model decides.** "The model *proposes*
   `rm -rf build/`; the harness decides whether it runs, under which sandbox, with whose approval."
3. **Quantify.** Tokens, dollars, milliseconds, pass rates, cache hit rates. Rough is fine.
4. **Evaluate.** Every design ends with "and here's how I'd know it works / didn't regress."
5. **Cite real systems.** "Codex does X in `tools/parallel.rs`; Claude Code does Y; I'd pick X
   here because..." Shows you've read the code, not just the blog posts.
6. **Admit uncertainty precisely.** "I don't know the exact cache TTL for that provider; I'd
   design so it doesn't matter by keeping the prefix byte-stable."

### 3.5 Things to have ready before your first screen

- [ ] A 2-minute pitch of your mini-codex project (rehearsed, timed).
- [ ] 3 numbers from your project (pass rate, cost/task, one improvement delta).
- [ ] One trajectory you can describe where the agent failed and what you changed.
- [ ] A 5-minute-from-memory agent loop skeleton in Python (drill 1).
- [ ] A crisp "why agents / why this company" answer that references their product specifically.
- [ ] Two questions to ask each interviewer about their eval and safety practices.

### 3.6 Prep weighting by target role

Use this to decide where to spend the marginal hour.

| Kit component | Agent product | Agent infra/platform | Research eng (evals/RL) | Forward-deployed |
|---|---|---|---|---|
| Question bank §1 (LLM fundamentals) | medium | low-medium | **high** | medium |
| §2-3 (loop, tools) | **high** | high | medium | **high** |
| §4 (context, memory) | **high** | medium | medium | high |
| §6 (evaluation) | high | medium | **very high** | high |
| §7 (reliability) | medium | **very high** | low | medium |
| §8 (safety, sandboxing) | high | **very high** | medium | high |
| §10 (infra, cost, latency) | medium | **very high** | low | medium |
| Drills 1, 3, 5, 11, 12 | **must** | nice | nice | **must** |
| Drills 2, 4, 6, 7, 8, 9 | should | **must** | nice | should |
| Drill 10 (eval harness) | should | nice | **must** | should |
| System designs 1-2 | **must** | should | nice | should |
| System designs 3-5 | should | **must** (5) | nice | **must** (4) |
| Mock A | **must** | should | should | **must** |
| Mock B | should | **must** | nice | should |
| Mock C | should | should | **must** | nice |
| Mock D | **must** | **must** | **must** | **must** |

Additional prep per role, not covered in depth here:
- **Infra:** classic distributed-systems design (queues, consistency, multi-tenancy) and
  `learning/infra/` (serving, API layer, sandboxes, evals/observability, design scenarios).
- **Research engineer:** transformer internals from scratch (attention, KV cache in numpy), RL basics
  (policy gradient, PPO/GRPO intuition, reward hacking), and `learning/papers/` summaries.
- **Forward-deployed:** practice the customer simulation with a friend playing a difficult customer;
  prepare a story about translating a vague business ask into a scoped, evaluated deliverable.

### 3.7 Good questions to ask your interviewers

Asking these signals that you've done the work, and the answers tell you a lot about the team.
- "How do you evaluate changes to the agent before shipping? What's the suite size, and how do you
  handle variance?"
- "What fraction of your agent's failures are model limitations vs harness/environment issues?"
- "How do you decide what the harness enforces deterministically vs what you trust the model with?"
- "What's your approach to prompt-cache stability as the product adds features?"
- "What's the most recent safety or security issue you found in the agent, and how was it caught?"
- "How do model upgrades work for you: who re-tunes prompts and tools, and how long does it take?"
- "What does a great first 90 days look like in this role?"

### 3.8 Day-of checklist

- [ ] Recruiter told you the format of every round (AI tools allowed? language? shared editor?).
- [ ] For practical rounds: Python env ready, `openai`/`httpx` installed, API key tested, your
      starter skeleton memorized (drill 1).
- [ ] Pitch rehearsed once that morning. Numbers sheet visible to you (not to them) on video calls.
- [ ] Water, quiet room, a whiteboard tool (Excalidraw) open and tested for design rounds.
- [ ] After each round: write down questions asked within 15 minutes, for your log and the next loop.

---

## 4. Sources and further reading

- Candidate-report guides on 2026 applied-AI loops (verify specifics with recruiters):
  [Exponent: Sierra agent engineer interview](https://www.tryexponent.com/guides/sierra-agent-engineer-interview),
  [techinterview.org: what applied-AI engineer interviews test in 2026](https://www.techinterview.org/post/3233476824/ai-engineer-interview-rag-agents-evals/?format=md),
  [Applied Intuition: Hiring engineers for the age of agents](https://www.appliedintuition.com/engineering-blog/hiring-engineers-age-of-agents),
  [PromptLayer: the agentic system design interview](https://blog.promptlayer.com/the-agentic-system-design-interview-how-to-evaluate-ai-engineers/),
  [Dataford: agentic AI engineer guides](https://dataford.io/interview-guides/agentic-ai/agentic-ai-engineer).
- Anthropic, "Building effective agents" and "Effective context engineering for AI agents"
  (engineering blog) — vocabulary interviewers use (workflows vs agents, context rot).
- OpenAI Codex docs: https://developers.openai.com/codex/cli and the security/sandbox docs
  linked from `docs/sandbox.md`.
- Model Context Protocol specification (modelcontextprotocol.io).
- SWE-bench / SWE-bench Verified, Terminal-Bench, tau-bench papers — for eval-design vocabulary.
