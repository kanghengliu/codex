# 05 — Mock Interview Scripts

Four full mock interviews with interviewer prompts, follow-up trees, timing, and rubrics, plus a
self-grading rubric you apply after every mock. Run each at least once in the final two weeks, and
re-run your weakest one.

| Mock | Simulates | Length |
|---|---|---|
| A | LLM-practical: build an agent live | 75 min |
| B | Agent system design: cloud background coding agent | 50 min |
| C | LLM and agent fundamentals rapid-fire with drill-down | 45 min |
| D | Project deep dive + behavioral | 60 min |

## How to run these

**With a friend:** Give them this file and ask them to read only the "Interviewer" sections aloud,
use the follow-ups, and fill in the rubric. They don't need AI expertise. The "listen for" notes
tell them what good answers contain.

**With an LLM:** Paste this prompt and then the chosen mock's interviewer section:

```text
You are a senior interviewer at an AI-agent company running the mock interview below.
Rules:
- Stay in character. Ask one question at a time. Wait for my answer.
- Use the listed follow-ups; pick the ones that probe the weakest part of my answer.
  Invent at most 2 additional follow-ups of the same style if my answer opens a gap.
- Do not teach, hint, or validate during the interview ("great answer" is banned).
  If I'm stuck for a long time, give only the listed hint.
- Keep time: announce when each section's time is up and move on.
- At the end, grade me with the rubric: score each dimension 1-4 with one sentence of
  evidence quoted from my answers, list my 3 biggest gaps, and give a hire/no-hire
  recommendation for a [mid/senior] agent engineer role. Be strict, like a real hiring bar.
[PASTE MOCK HERE]
```

**Recording:** Record audio (or the coding screen for Mock A). Listening back is where most of
the improvement comes from: filler words, rambling, never stating requirements, never mentioning evals.

---

## Mock A — LLM-practical: "Build a repo-fixing agent" (75 min)

### Setup (send to candidate 10 min before)
- A tiny repo `shop/` with `cart.py` (a bug: discounts are applied after tax instead of before), and
  `tests/test_cart.py` with 6 tests, 2 failing. Create it yourself or use any small repo with
  a failing test.
- An OpenAI-compatible endpoint and key. The candidate may use the SDK and docs, but **no AI coding
  assistant** (or, if practicing the AI-allowed variant, they must narrate every review).

### Interviewer script

**[0:00-0:05] Framing**
> "In the next 60 minutes, build a command-line agent that takes a task description and a repo
> path, and uses an LLM with tools to make the failing tests pass. I care most that it works end to
> end, then how robust it is. Please think out loud. You can ask me questions anytime. What
> questions do you have before starting?"

*Listen for clarifying questions:* Which tools are allowed? Can it run arbitrary shell? Any safety
constraints? What model? Should it modify tests? (Answers: shell allowed but confined to the repo; no
network needed; must not modify tests; any tool-calling model.)

**[0:05-0:25] Checkpoint 1: loop + tools**
At ~20 minutes, ask:
> "Show me what you have running. What tools did you choose, and why?"

Follow-ups (pick 2):
1. "What happens if the model sends invalid JSON in arguments?"
2. "What stops this from running forever?"
3. "What does the model see if `pytest` prints 5,000 lines?"
4. "Why `run_shell` instead of `read_file`/`write_file`, or vice versa?"
5. "How are you preventing writes outside the repo?"

*Hint if stuck (only if no loop works by 0:25):* "Start with a single `run_shell` tool and a loop
that appends tool results by `tool_call_id`."

**[0:25-0:45] Checkpoint 2: make it fix the bug**
> "Run it on the shop repo with the task 'make the failing tests pass without editing tests'."

Observe the run. Then ask:
> "Walk me through the trajectory. Where was it efficient, where wasteful?"

Follow-ups:
1. "It edited the test file. How do you prevent that, both in prompt and in code?"
   (*Good:* make tests read-only or check the diff; hidden tests; reject edits to `tests/` in the edit tool.)
2. "How would you know it actually fixed the bug rather than special-casing the test?"
   (*Good:* hidden or extra tests, diff review, property checks.)
3. "How does it know it's done?"

**[0:45-1:00] Extension (pick one based on progress)**
- (a) "Add an edit tool that's cheaper than rewriting whole files. Design it and implement the matching."
- (b) "Two tool calls come back in one response. Make them run concurrently where safe."
- (c) "The model API returns 429 intermittently. Make the agent robust."
- (d) "Your context will overflow on big repos. What would you add? Implement the simplest version."

**[1:00-1:10] Evaluation discussion**
> "Suppose this needs to work on 500 repos. How would you evaluate it, and what's the first metric you'd look at?"

Follow-ups:
1. "Your pass rate is 60% with n=1 per repo. A prompt change gives 63%. Ship it?"
2. "What would you log per run?"

**[1:10-1:15] Candidate questions**

### Rubric — Mock A

| Dimension | 1 | 2 | 3 | 4 |
|---|---|---|---|---|
| **Working result** | Nothing runs | Loop runs, doesn't fix bug | Fixes bug with nudges | Fixes bug cleanly; reproducible |
| **Loop correctness** | Crashes on tool errors | Some invariants missing (orphan calls, no budget) | Budget + error-as-observation | Plus interrupt/timeout handling, clean termination |
| **Tool design** | Raw, unbounded | Works but unbounded output, vague descriptions | Truncation, path confinement, good descriptions | Plus thoughtful choice of tool granularity, actionable errors |
| **Verification mindset** | Never runs it | Runs once | Reads trajectory, checks for test edits | Adds guard + mini eval/regression check unprompted |
| **Communication** | Silent | Narrates what, not why | Narrates trade-offs | Proactively flags risks and next steps; time-aware |
| **Extension** | Not attempted | Design only | Working basic version | Working with edge cases and tests |

Hire bar (senior): ≥3 on all, ≥4 on Working result or Loop correctness.

---

## Mock B — System design: "Cloud background coding agent" (50 min)

Note: this question is intentionally *not* one of the five in `03-system-design.md`. It tests
whether you can transfer those patterns to a new setting.

### Interviewer script

**[0:00-0:03] Prompt**
> "Design a cloud service where developers assign GitHub issues to an AI agent. The agent works in
> the background, possibly for an hour, and opens a pull request. Thousands of companies use it,
> with private repos. Go."

**[0:03-0:10] Requirements.** Let the candidate drive. If they don't ask, prompt:
> "Anything you want to know about scale, security, or what 'done' means?"

Facts to supply when asked:
- 5,000 orgs; peak 20,000 concurrent tasks; median task 20 minutes, p95 90 minutes.
- Repos up to 5GB. Each repo may need custom setup (dependencies, services like Postgres).
- Customer code must never leak across tenants. Some customers require no internet egress except package registries.
- "Done" = a PR with description and passing CI, or a clear "couldn't do it" report.

**[0:10-0:25] High-level design.** Expect: API/webhook ingest → task queue → scheduler →
sandbox fleet (microVMs) → agent runtime (loop) → model gateway → git/PR integration →
state store and logs → UI/notifications.

Follow-ups (choose based on gaps):
1. "Where does the agent loop run: inside the sandbox VM or outside? Trade-offs?"
   (*Good:* outside = credentials and model keys never enter the untrusted VM, the loop survives VM
   crashes, and tools run in the VM via an exec API. Inside = simpler and lower latency, but secrets are
   exposed. Strong candidates pick outside, or inside with a scoped proxy for model calls.)
2. "How do you make environment setup fast for a 5GB repo with Postgres?"
   (*Good:* per-repo setup script (like AGENTS.md / environment config), cached images or VM
   snapshots after setup, copy-on-write clones, warm pools, incremental fetch.)
3. "How does the agent get GitHub access without holding a long-lived token?"
   (*Good:* GitHub App installation tokens, short-lived and minted per task by a broker. The push happens
   from the orchestrator, not the VM. Branch protection is respected.)

**[0:25-0:40] Deep dives (interviewer picks 2)**

*Deep dive 1: isolation and egress*
> "Walk me through what stops tenant A's agent from reading tenant B's code, and what stops a
> prompt-injected agent from exfiltrating code."

Listen for: one microVM per task (Firecracker/gVisor), no shared filesystems, network egress through an
allowlisting proxy (registries only), no credentials in the VM, scrubbed logs, and per-tenant encryption.
Bonus: DNS exfiltration, the lethal trifecta.

*Deep dive 2: long-running reliability*
> "The task is 50 minutes in and the host running it dies. What happens?"

Listen for: durable task state (event-sourced rollout in a DB/object store), checkpointing the
workspace (snapshot or git commits to a scratch branch), resuming in a new VM from the checkpoint and
rollout, in-flight tool calls marked interrupted, and idempotent PR creation (key per task).

*Deep dive 3: context and quality for 90-minute tasks*
> "How does the agent stay coherent for 90 minutes and 300 tool calls?"

Listen for: compaction with handoff summaries, plan/todo state persisted outside context, notes
files in the workspace, sub-agents for exploration, verification gates (run tests and CI locally before
opening the PR), budgets.

*Deep dive 4: cost and capacity*
> "Estimate model cost per task and total infra for peak."

Listen for a structured estimate: e.g., 150 model calls × 60k avg prompt = 9M input tokens,
with ~85% cached. Output ~100k tokens. Sandboxes: 20k concurrent × (2 vCPU, 4-8GB), and warm-pool
overhead. They should note that tokens likely dominate, and that cache hit rate and step count are the levers.

**[0:40-0:47] Evaluation and rollout**
> "How do you know a new model or prompt version is better before rolling it out to all customers?"

Listen for: offline suite of real-ish tasks (SWE-style with hidden tests), pass@1/pass^k with paired
comparison, cost and time, a safety/adversarial suite, then staged rollout (internal → % of
tasks → all), online metrics (PR merge rate, CI pass rate on first try, human edits before merge,
"couldn't do it" honesty rate), and rollback.

**[0:47-0:50] Wrap**
> "What's the riskiest part of your design, and what would you build first?"

### Rubric — Mock B

| Dimension | 1 | 2 | 3 | 4 |
|---|---|---|---|---|
| **Requirements** | Jumps to boxes | Asks generic questions | Asks about scale, trust, done-criteria | Also surfaces non-obvious constraints (secrets, egress, setup time) |
| **Architecture** | Vague boxes | Reasonable boxes, unclear data/control flow | Clear loop placement, state, and control plane | Clean separation of trust domains; justified choices |
| **Agent-specific depth** | "LLM figures it out" | Mentions tools/prompt only | Context management, verification, budgets | Plus failure modes of long-horizon agents, plan state, honest failure reports |
| **Security** | Absent | Container per task | VM isolation + egress control + no creds in VM | Plus threat model with injection/exfil analysis |
| **Reliability** | Absent | Retries | Durable state + resume | Plus idempotency of side effects (PRs, pushes), checkpoint strategy |
| **Evals / rollout** | Absent | "A/B test" | Offline suite + staged rollout | Plus statistics, online metrics with guardrails |
| **Quantitative** | None | Hand-wavy | Rough estimates | Estimates that drive decisions |

Hire bar (senior): ≥3 on all, ≥4 on two of: agent-specific depth, security, reliability.

---

## Mock C — LLM and agent fundamentals: rapid-fire with drill-down (45 min)

Format: the interviewer asks a starter question (~2-3 minutes each), then drills down 2-3 levels
on whatever the candidate says. The goal is to find the edge of knowledge. That's expected, so grade
how gracefully the candidate reaches it ("I don't know, but here's how I'd reason/find out").

### Interviewer script (choose 10-12 chains)

**Chain 1: Tokens and cost**
1. "Why might a JSON-heavy tool output cost more than you expect?"
2. → "How would you measure the token cost of each part of your prompt?"
3. → "Your system prompt is 8k tokens. Is that a problem?" (*Good:* only if uncached or diluting
   attention. With caching, cost is low, but every token still competes for attention, so trim what's not used.)

**Chain 2: KV cache and prompt caching**
1. "Explain the KV cache."
2. → "Why does the KV cache lead to provider-side prompt caching discounts?"
3. → "Name three things in an agent harness that silently break the cache."
4. → "How would you detect a cache regression in production?"

**Chain 3: Sampling**
1. "What temperature would you use for a coding agent?"
2. → "Is temperature 0 deterministic?" (*Good:* no. Batching and floating-point non-associativity,
   plus MoE routing, cause variation.)
3. → "How does sampling relate to pass@k evals?"

**Chain 4: Function calling**
1. "How does the model 'call' a function?"
2. → "What guarantees do you have about the arguments?"
3. → "What happens if you send a history where a tool call has no matching output?"

**Chain 5: Reasoning models**
1. "What changes in your harness for a reasoning model?"
2. → "What is the purpose of passing reasoning items back between tool calls?"
3. → "How do you trade off reasoning effort vs number of steps?"

**Chain 6: Context limits**
1. "Your agent hits the context limit mid-task. Options?"
2. → "Design the compaction prompt. What must it preserve?"
3. → "How would you evaluate whether compaction loses important information?"

**Chain 7: Tool design**
1. "Design a `search_code` tool for a coding agent."
2. → "What does it return when there are 10,000 matches?"
3. → "The model keeps calling it with overly broad regexes. Fix it without changing the prompt."
   (*Good:* better error/hint text in results, result caps with counts per file, suggest narrowing.)

**Chain 8: Prompt injection**
1. "What's prompt injection?"
2. → "Your agent reads GitHub issues and can push code. Walk me through an attack."
3. → "Which defenses are deterministic and which are probabilistic?"

**Chain 9: Sandboxing**
1. "How would you sandbox shell commands on a developer's Mac/Linux machine?"
2. → "What's the difference between a container and a microVM for this?"
3. → "A sandboxed `npm install` fails. How does the agent know whether it's the sandbox or the code?"

**Chain 10: Evals**
1. "Define pass@k."
2. → "Why is the naive estimator biased?" (*Good:* using exactly k samples gives high variance.
   The unbiased estimator uses n ≥ k samples and combinatorics.)
3. → "What's pass^k and when do you care?"
4. → "50 tasks, 62% vs 66%. Significant?"

**Chain 11: Multi-agent**
1. "When would you use sub-agents?"
2. → "What does a good sub-agent brief contain?"
3. → "How do you stop the sub-agent tree from blowing your budget?"

**Chain 12: Reliability**
1. "The tool call to `create_invoice` timed out. What do you tell the model?"
2. → "How do idempotency keys work end to end?"
3. → "What's the difference between retrying the model call and retrying the tool call?"

**Chain 13: Fine-tuning**
1. "When would you fine-tune instead of prompting?"
2. → "What data would you collect from your agent to fine-tune it?"
3. → "What's the risk of training on your own agent's successful trajectories?" (*Good:*
   reinforcing grader exploits and reward hacking, distribution narrowing, and benchmark contamination.)

**Chain 14: Latency**
1. "Users say the agent feels slow. Where do you look?"
2. → "Which of those can you fix without changing the model?"

### Rubric — Mock C

Score each chain 0-3: 0 = wrong or no answer at level 1; 1 = level 1 correct; 2 = reached level 2-3 with
mostly correct answers; 3 = reached the last level with precise, practical answers and examples.

| Total (12 chains) | Interpretation |
|---|---|
| 30-36 | Strong for research engineer / senior product |
| 22-29 | Solid for mid/senior product and infra roles |
| 15-21 | Gaps; revisit the question bank sections where you scored ≤1 |
| < 15 | Fundamentals need a week of focused review |

Also grade **epistemic honesty** (1-4): Did the candidate clearly separate what they know from
what they're guessing? Interviewers at frontier labs weigh this heavily.

---

## Mock D — Project deep dive + behavioral (60 min)

### Interviewer script

**[0:00-0:05] Pitch**
> "Tell me about the most interesting project you've worked on related to agents. Two minutes."

Time it. Interrupt at 3:00 if still going (real interviewers do).

**[0:05-0:25] Deep dive: drill down until the edge**
Pick the thread the candidate seems most confident about, and go 4 levels deep. Sample tree:

- "Draw the architecture." →
  - "Why is the core separated from the UI that way?" → "What would break if approvals were synchronous stdin prompts?"
  - "Walk me through a shell tool call end to end." → "What exactly does your sandbox prevent? Show me the flags." → "What can still go wrong with that sandbox?"
  - "How do you manage context?" → "What's your cache hit rate and how did you measure it?" → "What broke it, and how did you find out?"
- "Tell me about your evaluation." →
  - "How many tasks, how many samples?" → "What's the confidence interval on your headline number?" → "Give an example of a change you *didn't* ship because of the eval."
- "What would you do differently from the reference implementation?" → "Why didn't the Codex team do that?" (*Good:* considers constraints they may have, such as cross-platform support, scale, or model behavior.)

Probes from `04-project-deep-dive-and-story-bank.md` §3 can be used verbatim.

**[0:25-0:30] Ownership check**
> "Which part of this was hardest for you personally, and which part would you be least
> comfortable defending in a code review?"

(Tests self-awareness. Good candidates name a real weakness and a plan.)

**[0:30-0:55] Behavioral (pick 4)**
1. "Tell me about a time something you built behaved in a way you didn't expect."
2. "Tell me about a decision you made with incomplete data."
3. "Describe a time you identified a safety or security risk others missed."
4. "Tell me about a time you disagreed with a teammate on a technical approach."
5. "Tell me about a time you had to cut scope."
6. "When have you changed your mind because of evidence?"
7. "Why do you want to work on agents, and why here specifically?"
8. "What's a risk of AI agents you think the industry underrates?"

Follow-ups for any story:
- "What exactly did *you* do vs the team?"
- "What would you do differently?"
- "How did you measure the outcome?"
- "What did the other person think? Were they right about anything?"

**[0:55-1:00] Candidate questions.** Grade quality: specific questions about the team's evals,
safety practices, and roadmap beat generic ones.

### Rubric — Mock D

| Dimension | 1 | 2 | 3 | 4 |
|---|---|---|---|---|
| **Pitch** | > 3 min or unclear | Clear but feature-list style | Clear what/why/how + numbers | Plus a hook story and a menu to steer the deep dive |
| **Technical depth** | Breaks at level 1-2 | Reaches level 2-3 | Reaches level 4 on most threads | Reaches level 4 everywhere; volunteers trade-offs and limits |
| **Measurement** | No numbers | Numbers without method | Numbers with n/method | Numbers + CIs + decisions driven by them |
| **Ownership** | Vague "we" | Some specifics | Clear personal contributions | Plus honest weaknesses and learning |
| **Behavioral (STAR)** | Rambling, no result | Structure but generic | Specific, with results | Specific, quantified, reflective; maps to the company's values |
| **Safety judgment** | Dismissive | Mentions safety when asked | Proactively raises risks | Concrete threat models and layered mitigations from experience |
| **Motivation / questions** | Generic | Somewhat specific | Specific to company | Shows deep familiarity with their product and open problems |

Hire bar (senior): ≥3 everywhere, ≥4 on technical depth or measurement.

---

## Self-grading rubric (use after every mock and every drill)

Fill this in within 30 minutes of finishing, while it's fresh. Keep a log at
`learning/daily/log/` (or wherever you track progress).

### Part 1: Scores (1-4)

| # | Dimension | Score | Evidence (quote yourself) |
|---|---|---|---|
| 1 | Clarified requirements / constraints before solving | | |
| 2 | Stated the loop/architecture clearly (drawn or spoken) | | |
| 3 | Distinguished harness guarantees from model behavior | | |
| 4 | Named failure modes before being asked | | |
| 5 | Quantified (tokens, $, ms, pass rates, n) | | |
| 6 | Brought up evaluation unprompted | | |
| 7 | Brought up safety/security unprompted | | |
| 8 | Cited real systems accurately (Codex paths, other agents) | | |
| 9 | Handled "I don't know" gracefully | | |
| 10 | Time management (finished sections, didn't ramble) | | |
| 11 | Code quality / working result (coding mocks) | | |
| 12 | Communication: concise, structured, checked in with interviewer | | |

**Interpretation:** total ≥ 40 means ready, 32-39 means close (fix the 2 lowest), < 32 means more reps needed.

### Part 2: Reflection prompts
1. What was the single question or moment where I lost the most points?
2. What did I say that I'm not sure is true? (Verify it in the Codex code or docs today.)
3. Which answer was too long? Rewrite it in 3 sentences.
4. What did I forget to mention that I know well?
5. What one drill, question-bank section, or Codex file will I study before the next mock?

### Part 3: Common failure patterns checklist
- [ ] Jumped into solution without requirements.
- [ ] Said "the LLM will figure it out" for something the harness should enforce.
- [ ] Proposed prompt-only defenses for security.
- [ ] Gave a number without n or method.
- [ ] Forgot output truncation / context limits.
- [ ] Forgot idempotency for side effects.
- [ ] Used multi-agent where a single agent was better (or couldn't justify it).
- [ ] Didn't verify the agent's work (no tests, no trajectory reading).
- [ ] Rambled past 3 minutes on one answer.
- [ ] Said "we" without clarifying my role.

### Part 4: Progress tracker

| Date | Mock | Total score | Lowest dimension | Action item | Done? |
|---|---|---|---|---|---|
| | A | | | | |
| | B | | | | |
| | C | | | | |
| | D | | | | |

Repeat until every mock scores ≥ 3 on every dimension twice in a row.
