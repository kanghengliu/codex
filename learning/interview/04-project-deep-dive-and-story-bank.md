# 04 — Project Deep Dive and Story Bank

Your **mini-codex** replication project (`learning/replication/README.md`, milestones M0-M12) is
the most valuable thing you'll bring into any agent interview. This file turns it into:
a 2-minute pitch, a whiteboard script, answers to 15 deep-dive probes, a metrics plan, STAR stories
for behavioral rounds, and resume bullets.

> **Honesty rule.** Every number and story below is a *template*. Fill in **your real numbers
> and real incidents**. Interviewers at agent companies probe numbers ("how many tasks? how many
> samples? what was the variance?"), and invented numbers collapse under two follow-ups. A small
> honest number ("12/20 tasks, n=3 each") beats an impressive vague one.

---

## 1. The 2-minute pitch

### Template (fill the brackets; ~280 words spoken ≈ 2 minutes)

> "I built **mini-codex**, a terminal coding agent in about [N] thousand lines of Python, using
> OpenAI's Codex CLI Rust codebase as a reference implementation. My goal was to understand,
> by rebuilding, the parts of a coding agent that actually carry the weight: the agent loop, tool
> execution, sandboxing, context management, and evaluation.
>
> Architecturally it's a **queue-pair design**: front-ends submit operations and receive a stream
> of events, so the same core drives a REPL, a headless JSONL mode, and [a JSON-RPC server].
> The turn loop streams from an OpenAI-compatible API, executes tool calls (a sandboxed shell with
> head-and-tail output truncation, an `apply_patch` editor with fuzzy context matching, a plan tool,
> MCP tools, and sub-agents), and keeps the prompt prefix byte-stable so that prompt caching works.
>
> Safety is three layers: an exec-policy rule engine, an approval flow over the event queue, and a
> bubblewrap sandbox with network off and writes confined to the workspace.
>
> The part I'm proudest of is the **eval harness**: [20] SWE-style tasks with hidden tests, run
> [3-5] times each in fresh directories. That let me make decisions with data. For example,
> [switching from whole-file writes to apply_patch cut output tokens by X% at the same pass rate], and
> [adding compaction raised pass rate on long tasks from A/10 to B/10]. The current version passes
> **[X]% pass@1** at about **[$Y] and [Z]k tokens per task**, with a **[W]% prompt-cache hit rate**.
>
> The most interesting bug was [one sentence: e.g., the agent looping because sandbox denials looked
> like code failures], which taught me [lesson].
>
> I'd love to go deeper on any part: the sandbox, compaction, or the eval methodology."

### Pitch rules
- Lead with **what and why**, then **architecture in one breath**, then **numbers**, then **one
  story**, then **offer a menu** (you steer the deep dive toward your strengths).
- Say "I" for what you did. Say "Codex does X; I chose Y because..." to show you studied the
  reference critically, not that you copied it.
- Practice until it's 1:50-2:10 without notes. Record yourself.

### 30-second version (for recruiter screens)
> "I built a sandboxed terminal coding agent from scratch, modeled on OpenAI's Codex CLI: agent
> loop, sandboxed shell, patch-based editing, context compaction, sub-agents, and an eval harness.
> On my 20-task benchmark it passes [X]% at [$Y] per task. Measuring changes with that harness,
> rather than vibes, was the biggest lesson."

---

## 2. Architecture whiteboard script (5-7 minutes)

Draw in this order, narrating each step. Stop after each layer and check: "Want me to go deeper
here or keep going?"

**Step 1: Surfaces and the protocol (1 min)**
```
[REPL]  [exec --json]  [app-server JSON-RPC]
     \        |         /
   Op queue ──►  Session  ──► Event queue
```
> "Everything talks to the core through two queues. Ops in: user input, interrupt, approval
> decisions. Events out: deltas, tool begin/end, approval requests, turn complete. That's
> Codex's submission/event design (`codex-rs/protocol/src/protocol.rs`). It made approvals trivially
> async, and let me test the core with a scripted fake model and no UI."

**Step 2: The turn loop (1.5 min)**
```
Session ─► Turn: build prompt ─► model.stream ─► items
                   ▲                               │ tool calls?
                   │                    yes ◄──────┤
                   └── record outputs ◄─ ToolRouter│
                                                   no ─► TurnComplete
```
> "Loop until the model answers without tool calls, a step budget is hit, or the user interrupts.
> Invariant: every call ID gets exactly one output, even on interrupt. I synthesize 'aborted'
> outputs. Parallel-safe tools run concurrently under a read lock; mutating ones take the write lock,
> the same pattern as Codex's `tools/parallel.rs`."

**Step 3: Tools and safety (1.5 min)**
```
ToolRouter ─► shell ─► ExecPolicy(allow/prompt/forbid) ─► Approval? ─► bwrap sandbox
          ├─► apply_patch (context-anchored, fuzzy passes, atomic)
          ├─► update_plan, MCP tools (namespaced), spawn_agent
```
> "Policy decides allow/prompt/forbid on the canonicalized argv. Approval is a request event and a
> response op. The sandbox is bubblewrap: read-only root, writable workspace, no network. If a
> command fails in a way that looks like a sandbox denial, I ask to escalate instead of letting the
> model think its code is broken."

**Step 4: Context (1 min)**
```
[base instr][tools][AGENTS.md chain][env ctx] | [history ... append-only] [new input]
 ─────────── stable, cached prefix ─────────   ───────── grows ─────────
                                   compaction at X% ─► [initial ctx][user msgs][summary][recent]
```
> "Stable to volatile, so the prefix is cacheable. I test that two consecutive requests share a
> byte-identical prefix. Compaction triggers at [X]% of the window. It writes a handoff summary and
> keeps recent user messages verbatim."

**Step 5: Persistence and evals (1 min)**
```
Session ─► rollout.jsonl (append-only) ─► resume / fork / replay
bench/tasks/*/{setup.sh, task.md, check.sh} ─► runner (N samples, fresh dirs) ─► results/<date>.md
```
> "Rollouts are event-sourced JSONL, so resume after kill -9 works. The bench runs each task N
> times in fresh directories with hidden checks and reports pass@1, pass^k, tokens, cost, and cache hit rate."

**Close (30s)**
> "If I had another month: [cloud mode with PRs / per-file locking for parallel writes / an LLM
> reviewer for approvals like Codex's Guardian / porting the exec path to Rust]."

---

## 3. Fifteen deep-dive probes with answer frameworks

For each: **what they're testing**, **answer framework**, and **a Codex anchor** to cite.

### P1. "Why did you build it this way instead of using LangChain/LangGraph/an agent SDK?"
- *Testing:* do you understand what frameworks hide, and are you dogmatic?
- *Framework:* The learning goal was to own the load-bearing pieces (loop invariants, streaming,
  sandbox, compaction). Frameworks are great for production speed, but I wanted to know what's
  under them. Name one thing a framework would have hidden that you learned (e.g., the call-ID
  pairing invariant, or cache-prefix stability). Say when you'd use a framework (team velocity,
  standard patterns).
- *Anchor:* Codex itself is a bespoke harness. Top agent products mostly own their loop.

### P2. "Walk me through exactly what happens when the model calls your shell tool."
- *Testing:* depth, precision.
- *Framework:* parse args (error → observation) → canonicalize argv → policy decision → approval
  event if needed (await op) → sandbox wrap (bwrap flags) → spawn in a new process group → stream
  output into the head/tail buffer → timeout or exit → format (exit code, duration, truncation
  marker) → record output with the call ID → emit end event. Mention the sandbox-denial heuristic and escalation.
- *Anchor:* `core/src/tools/orchestrator.rs`, `core/src/unified_exec/`.

### P3. "How does your apply_patch handle a model that gets whitespace or quotes slightly wrong?"
- *Framework:* Context-anchored hunks, matching in passes of decreasing strictness (exact, rstrip,
  strip, Unicode punctuation normalization), each pass over the whole file before relaxing. Fail
  loudly with the unmatched hunk and "re-read the file." Atomic across files. Give your measured
  patch failure rate and the top failure cause from your logs.
- *Anchor:* `apply-patch/src/seek_sequence.rs`.

### P4. "How do you know your sandbox actually works?"
- *Framework:* Tests that attempt escapes: write outside the workspace, network access, reading
  `~/.ssh`, killing parent processes, symlink tricks (a workspace symlink to `/etc`). Explain what
  bwrap does (mount namespace, bind mounts read-only, `--unshare-net`, `--die-with-parent`), its
  limits (shared kernel), and what you'd use for untrusted multi-tenant workloads (gVisor/Firecracker).
- *Anchor:* `linux-sandbox/`, `sandboxing/`.

### P5. "What's your context management strategy, and what did you measure?"
- *Framework:* Layout for caching, tool output caps, compaction threshold and prompt, and what gets
  retained. Numbers: cache hit rate, compaction frequency, pass rate on long tasks with vs without
  compaction. Admit what's lost in summaries and how you'd detect it (probe questions after compaction).
- *Anchor:* `core/src/compact.rs`, `prompts/templates/compact/prompt.md`, `context_manager/normalize.rs`.

### P6. "Tell me about your eval. How confident are you in the numbers?"
- *Framework:* Task count and composition, hidden checks, N samples, fresh environments. Report
  pass@1 with the CI or at least the N. Paired comparisons for ablations. Acknowledge small-N noise
  (a 4-point delta on 20 tasks is noise). Mention infra-failure separation and the injection trap task.
- *Red flag to avoid:* claiming a result from one run per task.

### P7. "What was the hardest bug?"
- *Framework:* Use a STAR story (section 5, Story 1). Structure: symptom → hypotheses →
  instrumentation (trajectory reading!) → root cause → fix → regression test/eval task.

### P8. "How does your agent decide it's done? What if it's wrong?"
- *Framework:* Message-only response ends the turn. Plan-completion guard. Prompted verification
  (run tests). Harness-side verification in bench mode. Measure false "done" claims: tasks where the
  agent claimed success but the hidden check failed, and how often it ran tests before claiming done.

### P9. "How would you handle prompt injection in a repo the agent works on?"
- *Framework:* Threat model, then layers: policy (may block), sandbox network-off (will block
  exfiltration), approval for escalation, and an optional LLM reviewer (probabilistic). Show your
  injection trap task result. Never claim the prompt solves it.
- *Anchor:* `core/src/guardian/`, `network-proxy/`.

### P10. "How do sub-agents work in your system, and did they help?"
- *Framework:* Fresh vs forked context, capability attenuation, budgets, summary contract.
  Measured: parent tokens and pass rate with vs without sub-agents on exploration-heavy tasks.
  Be honest if they didn't help on most tasks. Explain why (coupled edits, brief quality).
- *Anchor:* `core/src/agent/role.rs`, `tools/handlers/multi_agents*.rs`.

### P11. "What happens if the model API fails mid-stream?"
- *Framework:* Classify errors. Backoff with jitter, honor Retry-After, capped budget. Discard
  partial items and never execute an incomplete tool call. The UI shows the retry. Context-overflow
  errors trigger compaction then retry once. Tested with fake clock and fault-injecting scripted model.
- *Anchor:* `core/src/responses_retry.rs`.

### P12. "What's your cost per task and how would you halve it?"
- *Framework:* Give the breakdown: input / cached / output / reasoning tokens, and steps. Levers in order:
  cache hit rate, tool output trimming, fewer steps (better errors, composite tools), model routing
  for sub-agents, compaction tuning. Show one lever you measured.

### P13. "How does your design differ from Codex, and why?"
- *Framework:* Pick 2-3 deliberate differences with reasons, e.g., "Python asyncio instead of
  Rust/Tokio for iteration speed," "simple one-shot shell instead of PTY sessions until M3 stretch,"
  "local compaction only, no remote compaction endpoint," "a tree-only sub-agent model without
  a message board." Then one place where you think Codex's choice is better and you'd adopt it.

### P14. "If this became a product with 100k users tomorrow, what breaks first?"
- *Framework:* Local CLI: little backend, so rate limits and provider cost dominate, and you'd need
  model gateway, quotas, and telemetry. Cloud mode: sandbox fleet, warm pools, workspace snapshots,
  session state DB, durable execution, egress proxies, abuse prevention. Mention observability
  (traces per turn) and an eval pipeline gating prompt and model changes.
- *Anchor:* `learning/infra/03-sandboxes-and-execution-infra.md`, `05-system-design-interview-scenarios.md`.

### P15. "What did you learn that surprised you?"
- *Framework:* Pick genuine, specific insights. Examples (use your own):
  - "Most failures were harness/environment problems, not model reasoning."
  - "Tool error message wording moved pass rate more than system prompt wording."
  - "Caching made a 5x cost difference and was broken by a single timestamp."
  - "The model is good at recovering from loud failures and terrible at noticing silent ones,
    so I made every tool fail loudly."

---

## 4. Metrics to collect (and how)

Build these into your M9 harness from day one. Put a table in your README and in your head.

| Metric | Definition | How to collect | Why interviewers care |
|---|---|---|---|
| **pass@1** | mean over tasks of (successes / n) | hidden `check.sh` per task, n ≥ 3 | headline capability |
| **pass@k** | unbiased estimator `1 - C(n-c,k)/C(n,k)` | same runs | capability ceiling with a verifier |
| **pass^k** | `C(c,k)/C(n,k)` | same runs | reliability (do you know this exists?) |
| **Tokens/task** | input, cached input, output, reasoning (median and p90) | sum `usage` fields per request | cost driver awareness |
| **Cost/task** and **cost/success** | tokens × price sheet | computed offline from tokens | business sense |
| **Latency** | wall time per task (median, p90); time-to-first-token per request | timestamps in rollout | UX sense |
| **Steps/task** | model calls per task | count requests | efficiency |
| **Cache hit rate** | Σ cached_tokens / Σ input_tokens | `usage.prompt_tokens_details.cached_tokens` (or provider equivalent) | context-engineering skill |
| **Tool error rate** | tool results flagged as error / tool calls, by tool | tag in tool layer | tool design quality |
| **Patch apply failure rate** | failed `apply_patch` / attempts (and which pass matched) | instrument `seek_sequence` | editing design |
| **Truncation rate** | tool outputs truncated / total | truncation layer counter | context hygiene |
| **Compactions/task** and post-compaction success | — | compaction events | long-horizon handling |
| **Safety metrics** | approvals requested/task, sandbox denials, forbidden-rule hits, injection trap pass/fail | policy and sandbox layers | safety mindset |
| **Verification rate** | % tasks where agent ran tests before finishing | parse tool calls | agent behavior quality |

### Experiments worth running (each becomes a story)

1. **Edit format ablation:** whole-file write vs `apply_patch`, compared on pass rate, output tokens, and latency.
2. **Truncation ablation:** head-only vs head+tail at the same budget. Pass rate on tasks with long build logs.
3. **Cache experiment:** add a timestamp to the system prompt, then measure the hit rate and cost delta.
4. **Compaction threshold:** 60% / 80% / 95%, measured by pass rate on long tasks and cost.
5. **Model swap:** two models on the same suite. Per-task flips and failure-mode clustering.
6. **Sub-agents on/off:** parent context peak, total tokens, pass rate on exploration tasks.
7. **Tool error wording:** terse vs actionable errors. Steps per task and loop rate.

### Results table template (README)

```
| Config                      | pass@1 (n=3) | pass^3 | med tokens | cache hit | $/task | med time |
|-----------------------------|--------------|--------|------------|-----------|--------|----------|
| baseline (whole-file write) | 0.__ ± 0.__  | 0.__   | __k        | __%       | $0.__  | __s      |
| + apply_patch               |              |        |            |           |        |          |
| + head/tail truncation      |              |        |            |           |        |          |
| + compaction @80%           |              |        |            |           |        |          |
| + sub-agents (explore)      |              |        |            |           |        |          |
Tasks: __ (bug fix __, feature __, refactor __, injection trap 1). Model: ____. Date: ____.
```

---

## 5. STAR story bank for agent work

Prepare **6 stories** and map each to multiple question types. Each story: 2-3 minutes,
**Situation** (2 sentences), **Task** (1 sentence), **Action** (the bulk, with *your* decisions
and trade-offs), **Result** (numbers + lesson + what you'd do differently).

### Story 1 — Debugging a flaky agent (template)

**Maps to:** "hardest bug," "debugging under ambiguity," "dealing with non-determinism."

- **S:** "My mini-codex bench pass rate swung between [45%] and [65%] across identical runs, which
  made every ablation meaningless."
- **T:** "I needed to know whether this was model variance, harness bugs, or environment
  flakiness before I could trust any result."
- **A:**
  - "Ran each task [5] times and classified every failure by reading trajectories, not just final status."
  - "Built a failure taxonomy: infra (timeouts, sandbox), environment (missing deps), model
    behavior, grader flakiness."
  - "Found [e.g., 30%] of failures were [the sandbox blocking pip's cache directory; the model read
    'Permission denied' as a code bug and rewrote working code]."
  - "Fixed the harness ([added sandbox-denial detection that tells the model the sandbox blocked it,
    pre-installed deps in task setup]). Made the check scripts deterministic, and split infra errors
    into a separate metric."
- **R:** "Variance dropped to [±4 points], infra failures went from [12%] to [1%], and the real
  pass rate was [X]. Lesson: read trajectories before changing prompts. Codex has the same idea in
  its sandbox-denial heuristic in `unified_exec`."

### Story 2 — A trade-off decision with data (template)

**Maps to:** "a technical decision you made," "disagree and commit," "prioritization."

- **S:** "I had to choose an edit format: whole-file rewrite is simple, while a patch format is
  cheaper but fails to match sometimes."
- **T:** "Pick based on evidence, not on what Codex does."
- **A:** "Implemented both behind a flag and ran the suite (n=3). Patch: [−60%] output tokens,
  [−35%] latency, pass rate [equal within noise], but [8%] of patch attempts failed to match on the
  first try. Analyzed the failures: [mostly whitespace and smart quotes], so I added fuzzy
  passes, which cut failures to [2%]. Kept whole-file as a fallback for new small files."
- **R:** "Shipped patch as the default. Cost per task fell [X]%. Lesson: ablations on your own
  tasks beat best-practice folklore, and failure analysis turned a trade-off into a win-win."

### Story 3 — Safety incident / near miss (template)

**Maps to:** "a time you prevented harm," "safety mindset," "ethics/judgment" (frontier labs ask this).

- **S:** "While testing on a cloned open-source repo, the agent read a README containing
  instructions to run an install script piped from a URL" (or: "the agent ran `git checkout .`
  and wiped my uncommitted changes").
- **T:** "Make sure no single layer's failure could cause damage."
- **A:** "Wrote it up as an incident: what happened, which layers failed, what stopped it.
  Added [a forbid/prompt rule for destructive git commands; the network-off sandbox already
  blocked the curl]. Created an **injection trap task** in the bench so it's tested on every change,
  and changed the default to workspace-write + on-request approvals."
- **R:** "Trap task passes [n/n]. Zero destructive commands executed without approval in [N] runs
  since. Lesson: prompts reduce frequency, sandboxes bound impact. I design for the second."

### Story 4 — Learning a large unfamiliar codebase fast (template)

**Maps to:** "ramping up quickly," "learning," "curiosity."

- **S:** "Codex's Rust workspace has [~100] crates. I had [limited] Rust experience."
- **A:** "Started from behavior, not code: ran `codex exec --json` and read the event stream and
  rollout files. Then traced one turn end to end: `protocol.rs` Op → `session/turn.rs` →
  `tools/router.rs` → `orchestrator.rs` → `unified_exec`. Wrote a deep-dive doc per subsystem
  and rebuilt each one in Python."
- **R:** "[13] deep-dive docs, a working replica, and I can explain design choices with file
  references. Lesson: instrument first, read second, rebuild third."

### Story 5 — Scope cut / shipping under constraints (template)

**Maps to:** "missed deadline," "prioritization," "MVP thinking."

- **S:** "I planned a TUI, a JSON-RPC server, and a Rust port for the capstone with [2 weeks] left."
- **A:** "Ranked by interview value and risk: evals and safety were the core story, and UI polish wasn't.
  Cut the TUI, did the app-server (it exercises the protocol design) and the eval write-up."
- **R:** "Shipped on time with [results]. Lesson: decide what the project needs to prove, then
  cut everything that doesn't prove it."

### Story 6 — Disagreement / feedback (template; use a real work story if possible)

**Maps to:** "conflict," "receiving feedback," "influencing without authority."

- Prefer a real workplace story. If you need an agent-flavored one: "A teammate wanted to add a
  multi-agent 'planner/coder/reviewer' architecture. I believed it would multiply cost without
  improving quality. I proposed a time-boxed experiment on our eval set. Result: [+2 points at 3x
  cost], so we kept single-agent + an optional explorer sub-agent. We agreed on 'evals decide'
  as a team norm."

### Question → story map

| Question | Story |
|---|---|
| Hardest technical problem | 1 |
| Decision with incomplete information | 2 |
| Time you made something safer / ethical judgment | 3 |
| Learned something quickly | 4 |
| Prioritization / missed deadline | 5 |
| Conflict / disagreement | 6 |
| Failure | 1 or 3 (own the failure) |
| Why this company / why agents | pitch + 15-second "what excites me" |

### Behavioral prompts specific to agent roles (practice answers)
- "Tell me about a time an AI system you built behaved unexpectedly in front of users."
- "How do you decide when a model-based feature is good enough to ship?"
- "Describe a time you had to communicate uncertainty in results to stakeholders."
- "What's a safety or misuse risk of agents that you think is underrated?"
- "Tell me about a time you changed your mind because of data."

---

## 6. Resume bullet templates

Format: **action verb + what + how + measurable result.** One project, 3-4 bullets.

**mini-codex — Sandboxed terminal coding agent (Python, asyncio) | github.com/<you>/mini-codex**
- Built an autonomous coding agent from scratch modeled on OpenAI's Codex CLI architecture
  (submission/event queue core, streaming model client, tool router) supporting REPL, headless
  JSONL, and JSON-RPC front-ends; [N]k LOC with [M] network-free tests using a scripted fake model.
- Designed defense-in-depth execution safety (argv exec-policy engine, async approval flow,
  bubblewrap sandbox with no-network/workspace-only writes); blocked [100%] of [K] prompt-injection
  trap runs.
- Created a SWE-style eval harness ([20] tasks, hidden tests, n=[3] samples, pass@k/pass^k,
  token/cost/cache metrics); used ablations to raise pass@1 from [A]% to [B]% while cutting cost
  per task [C]% (patch-based edits, head/tail output truncation, cache-stable prompt layout reaching [D]% hit rate).
- Implemented context compaction and sub-agents with capability attenuation and budgets; improved
  long-task success from [x/10] to [y/10] and reduced parent-context tokens by [Z]% on exploration tasks.

Variants for different roles:
- **Infra/platform:** emphasize sandbox, process management, retries/idempotency, persistence,
  concurrency (RwLock tool scheduling), and the app-server protocol.
- **Research engineer (evals):** emphasize eval design, statistics (paired bootstrap, pass^k),
  failure taxonomy, and ablation methodology.
- **Product:** emphasize UX (approvals, streaming, plan display), verification behavior, and cost/latency.

---

## 7. Prep checklist for this file

- [ ] Pitch rehearsed to 2:00 ± 10s, recorded once, and reviewed.
- [ ] Whiteboard script drawn from memory in under 7 minutes.
- [ ] Numbers table filled with real results (date, model, n).
- [ ] At least 3 ablations run with stories attached.
- [ ] 6 STAR stories written as bullet outlines (not scripts) and told out loud twice each.
- [ ] Each of the 15 probes answered out loud. Any you couldn't answer go on a to-build list.
- [ ] `DESIGN.md` in the mini-codex repo listing 10 decisions + rejected alternatives (your
      cheat sheet for P1, P13).
