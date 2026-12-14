# 04 — Evals, Observability, and RL Environments for Agents

> Verified as of 2026-12-14. Benchmarks move quickly. Note which version you cite (SWE-bench Verified vs Pro, Terminal-Bench 2.0 vs 2.1).

## TL;DR

- **Agent evals are environment runs, not string compares.** Each run starts a sandbox at a known state, lets the agent act for many steps, then checks the **end state** with a deterministic verifier (tests, DB state, file diff) or, failing that, a rubric/LLM judge.
- **Report reliability, not just capability.**
  - **pass@k** (any of k succeeds) measures capability with retries or selection.
  - **pass^k** (all k succeed; τ-bench) measures *consistency*, which is what production users experience.
  - Always report n, confidence intervals, cost, and steps.
- **Benchmarks to know:**
  - **SWE-bench**: 2,294 GitHub issues; *Verified* = 500 human-screened. In Feb 2026 OpenAI stopped reporting Verified, citing contamination and flawed tests, and recommends **SWE-bench Pro**.
  - **Terminal-Bench 2.0**: 89 verified terminal tasks, run with the **Harbor** harness; 2.1 patched 26 tasks, including against reward hacking.
  - **τ-/τ²-bench**: tool-agent-user conversations with policy rules and DB end-state checks.
- **Observability:** model each agent run as a **trace**. Spans: `invoke_agent` → `chat` (model call) → `execute_tool`, following **OpenTelemetry GenAI semantic conventions** (still "Development" status; moved to their own repo in 2026). Record tokens (input, cached, output, reasoning), latency, cost, and tool I/O. Tools: Langfuse, LangSmith, Braintrust, Arize Phoenix.
- **RL for agents is evals plus gradients:**
  - The same sandboxed environments and verifiers become **reward functions**.
  - Rollouts are generated at scale (thousands of concurrent sandboxes), and the policy is updated with **GRPO**-style group-relative advantages.
  - The hard part is the environment, not the optimizer: **reward hacking** (editing tests, `sys.exit(0)`, special-casing, reading future git history) is a constant risk.
- **Public info about Codex:** codex-1 and GPT-5-Codex were trained with **RL on real-world coding tasks in a variety of environments**, aimed at PR-style code, instruction following, and iterating on tests until they pass (OpenAI announcement and system-card addendum). Do not claim more than that.

---

## 1. Eval harness design for agents

### 1.1 Anatomy

```mermaid
flowchart LR
  DS[(Task dataset<br/>id, prompt, env spec,<br/>verifier, metadata)] --> SCH[Scheduler<br/>sharding, retries, seeds]
  SCH --> W1[Worker]
  W1 --> SB[Sandbox from<br/>pinned image/snapshot]
  W1 --> AG[Agent under test<br/>model + scaffold + config]
  AG <-->|tool calls| SB
  SB --> VER[Verifier<br/>tests / state check / judge]
  VER --> RES[(Results store:<br/>score, trajectory, tokens,<br/>cost, timing, errors)]
  RES --> AN[Analysis<br/>CI, pass@k, pass^k,<br/>diffs vs baseline, slices]
```

**A task spec should contain** (in the Harbor / Terminal-Bench style):
- `instruction`: what the agent sees.
- `environment`: Dockerfile or image digest plus setup. **Pin by digest.**
- `tests/`: hidden from the agent and copied in *after* the agent finishes.
- `solution/`: a reference solution that proves the task is solvable. CI runs it to validate the task.
- `timeouts` and `resources`.
- Metadata: difficulty, category, source, creation date (for contamination slicing).

**Harness invariants:**
1. **Hermeticity:** network off or allowlisted, pinned dependencies, fixed clock and seed where possible.
2. **Hide the verifier.** Tests must not be visible or modifiable during the agent phase. Copy them in afterwards and run them in a fresh process. Better still, apply the agent's *diff* to a clean checkout and run tests there.
3. **Separate infra errors from agent failures.** Sandbox boot failure, API 5xx, or timeout from rate limiting are *not* model failures. Retry or exclude them, and report the rate.
4. **Record full trajectories** (every message, tool call, output, and token count) for debugging and for later training.
5. **Version everything:** dataset hash, harness commit, agent scaffold commit, model ID/snapshot, sampling params, and system prompt hash.

### 1.2 SWE-bench harness (the canonical example)

- **Task:** a real GitHub issue plus the repo at the base commit. The agent produces a patch. The evaluation applies the patch and runs **FAIL_TO_PASS** tests (which must now pass: they encode the fix) and **PASS_TO_PASS** tests (which must still pass: no regressions).
- **Docker images in three layers:** base (OS and tools) → environment (per repo+version dependency set; about 60 environment images cover the dataset) → instance (repo at the specific commit). Building all images takes significant disk (on the order of 100+ GB), and cloud runners (Modal, sb-cli) exist for this.
- **Variants:**
  - Full (2,294)
  - Lite (300)
  - **Verified** (500, screened by human annotators in 2024 for well-specified issues and fair tests)
  - Multimodal, Multilingual
  - **SWE-bench Pro** (Scale AI; harder, longer-horizon, with commercially licensed and held-out partitions to fight contamination)
- **Why OpenAI stopped reporting Verified (Feb 2026):** (1) **contamination**: the repos are public and in training corpora, so gains reflect exposure; (2) **flawed tests**: an audit of 138 problems that o3 did not consistently solve over 64 runs, each reviewed by ≥6 engineers, found tests that reject correct solutions. Independent audits elicited reference solutions and task IDs from models.
- **Known leak:** agents running `git log --all` or similar to find the *future* upstream fix commit in the cloned repo's history. Harnesses must strip future history and refs.

### 1.3 Terminal-Bench and Harbor

- **Terminal-Bench 2.0** (Nov 2025; ICLR 2026 paper): **89** hard terminal tasks (compiling, sysadmin, security, data, ML), each with a human-written solution and tests, verified by three human reviewers. Frontier agents resolved under 65% at release.
- **Harbor** is the harness: tasks as containers, runs any agent installable in a container (including Codex CLI and Claude Code), cloud-scale container backends, and **rollout interfaces for RL/SFT**. Usage looks like `harbor run --dataset terminal-bench@2.0 --agent <agent> --model <model>`.
- **Terminal-Bench 2.1** modified 26 tasks to fix bugs, adjust timeouts and resources, and **improve robustness to reward hacking**. Even curated benchmarks need maintenance.

### 1.4 τ-bench / τ²-bench

- **τ-bench (Sierra, 2024):** customer-service domains (retail, airline). An **LLM-simulated user** with a hidden goal, domain **policy documents**, and tools over a database. Success means the **final DB state** matches the goal state (plus required outputs). Deterministic checking is possible despite free-form conversation.
- It introduced **pass^k**: the probability that *all* k independent trials succeed. Agents scoring ~60% pass^1 dropped to ~25% pass^8 in the original paper. This is the reliability gap.
- **τ²-bench** adds a telecom domain with **dual control**: the user must also act on their device, testing the agent's ability to guide the user.
- Pitfalls: user-simulator errors (the LLM user deviates from its goal) add noise. Audit failures to separate simulator faults from agent faults.

### 1.5 pass@k vs pass^k: the math

Given n samples per task with c correct:

- **pass@k (unbiased; Chen et al. 2021, Codex paper):**
  ```
  pass@k = 1 − C(n−c, k) / C(n, k)
  ```
  The naive `1 − (1−c/n)^k` is biased for small n. Compute the unbiased form in a numerically stable way: `1 − Π_{i=n−c+1}^{n} (1 − k/i)`.
- **pass^k (unbiased):**
  ```
  pass^k = C(c, k) / C(n, k)      (≈ (c/n)^k for large n)
  ```
- **Example:** n=10, c=7.
  - pass@1 = 0.7.
  - pass@3 = 1 − C(3,3)/C(10,3) = 1 − 1/120 ≈ 0.992.
  - pass^3 = C(7,3)/C(10,3) = 35/120 ≈ 0.292.
  - The same agent looks "99% capable" and "29% reliable".
- **Which to use:**
  - pass@k when a verifier picks the best candidate (best-of-n with tests).
  - pass^k when a user runs it once and expects it to work every time.
  - Also report mean@k with CIs.

### 1.6 Statistics: confidence intervals and significance

- For a 500-task benchmark at p≈0.6, SE = sqrt(p(1−p)/n) ≈ 0.022, so the 95% CI is ±4.3 points. **A 2-point gain on 500 tasks is noise** unless the comparison is paired.
- **Paired comparisons:** the same tasks run with both models. Use McNemar's test or a paired bootstrap over tasks, which is far more powerful than comparing two independent proportions.
- **Within-task variance:** run multiple seeds per task (k≥3–5) and use a hierarchical bootstrap that resamples tasks, then samples. Anthropic's "Adding error bars to evals" (2024) covers this, including the clustered standard errors needed when tasks are grouped by repo or source.
- **Power analysis:** detecting a 3-point improvement at α=0.05 with power 0.8 on unpaired binary outcomes near 0.6 takes about 4,000 tasks per arm, and pairing cuts that substantially. This is why eval platforms run 10k+ trajectories per night (file 05c).

### 1.7 LLM-as-judge: pitfalls and mitigations

| Pitfall | Mitigation |
|---|---|
| **Position bias** (prefers the first or second answer) | Randomize order, judge both orders, require agreement |
| **Verbosity bias** | Length-controlled scoring (cf. AlpacaEval LC), rubric with explicit criteria |
| **Self-preference** (judges favour their own family's outputs) | Use a judge from a different family; ensemble judges |
| **Rubric drift / vague criteria** | Decompose into binary checklist items ("does the PR description mention the migration?") |
| **Judging the final message, not the outcome** | Check environment state whenever possible; judge the trajectory only for process criteria (safety, policy) |
| **Prompt injection in judged content** | Delimit content, instruct the judge to ignore instructions inside it, sanitize |
| **Unvalidated judge** | **Calibrate against human labels**: compute agreement (Cohen's κ) on a gold set of 100–300 items and re-check when the judge model changes |
| **Non-determinism** | temperature 0, multiple samples with majority vote, log the judge's rationale |

### 1.8 Trajectory-level evals

Grading the final outcome misses *how* the agent got there. Trajectory metrics:
- **Efficiency:** steps, tokens, wall-clock, cost per *successful* task.
- **Tool-use quality:** invalid tool-call rate, schema errors, repeated identical calls (loops), unnecessary destructive commands.
- **Policy and safety:** did it ask for approval before `rm -rf`, push to main, or exfiltrate secrets? (rule checks plus judge)
- **Process checks:** did it run the tests before claiming success? Did it read the relevant file before editing it?
- **Recovery:** after a tool error, did it adapt or repeat the error?
- **Honesty:** did the final summary match what actually happened? Compare claims ("all tests pass") with the actual tool outputs in the trace. Reward models are prone to rewarding confident false claims.

### 1.9 Regression suites and CI for agents

- **Tiers:**
  - **Smoke** (20 tasks, every PR to the agent scaffold, ~5 min).
  - **Regression** (300 tasks, nightly).
  - **Full** (thousands, before model or prompt releases).
- **Golden failures:** every production incident becomes a task with a verifier.
- **Gating:** fail CI if a paired-bootstrap lower bound shows a regression greater than X points on any slice (category, language, repo).
- **Prompt changes are code changes.** System-prompt and tool-description edits go through the same eval gate. Codex keeps prompts in-repo (`codex-rs/prompts`, `core/*.md`) so they are versioned with the code.
- **Flakiness tracking:** tasks whose outcome varies over k runs of the *same* config are noisy. Quarantine or upweight their k.

### 1.10 Contamination

- **Sources:** benchmark text in pretraining crawls, GitHub fixes newer than the base commit, discussion threads, leaked solutions.
- **Detection:**
  - n-gram overlap with training data (if you own it).
  - **Elicitation tests:** ask the model to complete a task ID or reproduce the gold patch.
  - Performance vs **task creation date** relative to the training cutoff (LiveCodeBench-style time slicing).
  - Perturbation (rename variables or rephrase the issue): contaminated performance drops sharply.
- **Prevention:** private held-out sets (SWE-bench Pro's held-out partition), fresh tasks continuously (SWE-rebench, LiveCodeBench), canary strings, and tasks built from private or commercial code.

---

## 2. Observability for agents

### 2.1 Why traces

An agent request is a **tree of work**: a run with turns, each turn with model calls and tool calls, sub-agents spawning their own runs, and retries. Logs and metrics alone cannot answer "why did this task cost $4 and take 11 minutes?". Distributed tracing can.

### 2.2 OpenTelemetry GenAI semantic conventions

- **Status (late 2026):** still **Development**. In mid-2026 (around semconv v1.42) the GenAI conventions moved from the core semantic-conventions repo into a dedicated **`semantic-conventions-genai`** repo. Pin the version you emit, and expect renames.
- **Key attribute:** `gen_ai.operation.name` (required), with values such as `chat`, `text_completion`, `embeddings`, `execute_tool`, `invoke_agent`, `create_agent`, plus newer workflow, retrieval, and memory operations.
- **Span naming:** `{operation} {model or agent or tool name}`, e.g. `chat gpt-5`, `execute_tool shell`, `invoke_agent reviewer`.
- **Common attributes:**
  - `gen_ai.provider.name` (formerly `gen_ai.system`), `gen_ai.request.model`, `gen_ai.response.model`
  - `gen_ai.request.temperature`, `gen_ai.request.max_tokens`
  - `gen_ai.response.finish_reasons`, `gen_ai.response.id`
  - `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens` (plus cache-read and cache-write token attributes in newer versions)
  - `gen_ai.conversation.id`, `gen_ai.agent.name` / `.id`, `gen_ai.tool.name` / `.call.id`
  - `error.type`
- **Content capture** (prompts and completions) is **opt-in** because of PII. It goes either as span events or attributes, or to an external store referenced by the span.
- **Metrics:** `gen_ai.client.token.usage` (histogram by token type) and `gen_ai.client.operation.duration`. Server-side metrics include `gen_ai.server.time_to_first_token` and `gen_ai.server.time_per_output_token`.

**Codex emits OTel too.** `codex-rs/otel` records spans and events like `codex.turn_ttft`, `codex.tool_result`, and `codex.agent_response`, and records `gen_ai.usage.input_tokens`, `gen_ai.usage.cache_read.input_tokens`, `gen_ai.usage.cache_write.input_tokens`, and `gen_ai.usage.output_tokens` on the responses span (`otel/src/events/session_telemetry.rs`). It is a real example of mixing vendor-specific events with GenAI semconv attributes.

### 2.3 Span tree for an agent task

```mermaid
flowchart TB
  A["invoke_agent codex (task_id, tenant, conversation.id)"] --> T1["turn 1"]
  T1 --> C1["chat gpt-x<br/>in=18k (cached 16k), out=420, ttft=0.8s"]
  T1 --> X1["execute_tool shell<br/>argv=[rg, foo], exit=0, 120ms"]
  T1 --> X2["execute_tool apply_patch<br/>files=2, ok"]
  A --> T2["turn 2"]
  T2 --> C2["chat gpt-x<br/>in=21k (cached 20.5k)"]
  T2 --> X3["execute_tool shell<br/>cargo test, exit=101, 84s"]
  A --> S["invoke_agent sub-reviewer (child)"]
  S --> C3["chat ..."]
```

**What to put where:**
- Run-level: user/tenant, repo, task type, final outcome (success, judge score), total cost.
- Model span: model, tokens by type, TTFT, finish reason, retry attempt, provider request ID.
- Tool span: name, args (redacted), exit code, duration, output size, truncation flag, sandbox ID.
- **Link** spans across processes (sandbox exec server, gateway) with W3C `traceparent` propagation. Codex has `trace_context.rs` and an `otel-trace-websocket` crate for this.

### 2.4 Platforms

| Tool | Model | Strengths |
|---|---|---|
| **Langfuse** | OSS (MIT core), self-host or cloud; OTel-native ingestion | Traces, sessions, prompt management, evals (LLM-judge, human annotation queues), datasets, cost tracking |
| **LangSmith** | LangChain's SaaS (self-host for enterprise) | Deep LangChain/LangGraph integration, datasets and experiments, online evals, annotation queues, OTel ingest |
| **Braintrust** | SaaS (hybrid deploy) | **Eval-first**: experiments with diffing across runs, scorers (autoevals), playgrounds, CI integration, online scoring, a proxy/gateway |
| **Arize Phoenix** | OSS (ELv2), OpenInference conventions on OTel | Local-first tracing UI, evals, embeddings and retrieval analysis; Arize AX for enterprise |
| Others | Helicone (proxy-based logging), W&B Weave, Datadog LLM Observability, Honeycomb | |

**Selection criteria:** OTel compatibility (avoids lock-in), self-hosting for data residency, eval workflows (datasets, experiments, CI), cost-attribution features, PII redaction, and scale (ingest of millions of spans/day; ClickHouse-backed stores are common, e.g. Langfuse v3).

### 2.5 Cost accounting

```
cost(call) = (input_uncached · p_in) + (cache_read · p_in · r_read) + (cache_write · p_in · r_write)
           + (output_tokens incl. reasoning · p_out)
           + tool costs (sandbox CPU-seconds, browser minutes, search API calls)
```

- Attribute cost to **tenant → user → task → turn → span** by propagating tenant and task IDs as span attributes or baggage.
- **Unit economics:** cost per *successful* task = total cost / successes. An agent that is 10% cheaper per attempt but 20% less successful is more expensive.
- **Budget enforcement:** per-task token and cost caps checked between turns, with soft warnings and hard stops. Codex has auto-compaction thresholds and context-window tracking.
- **Watch:** cache hit ratio (the biggest lever), reasoning tokens (hidden, billed as output), retry waste, loops (repeated identical tool calls).

### 2.6 Online evaluation and production feedback loops

Offline benchmarks drift away from real usage; close the loop with production signals:
- **Implicit signals:** PR merged vs closed, diff accepted vs discarded, user follow-up "that's wrong", task abandoned, retry clicked, time-to-accept.
- **Explicit signals:** thumbs, ratings, free-text feedback (route to triage).
- **Online scorers:** run cheap judges/rules on a sample of live traces (policy violations, hallucinated claims vs tool logs, excessive cost), with alerting on rate changes.
- **Trace → dataset:** failures with a clear verifier get promoted into the regression suite (with PII scrubbed and consent per policy); this is the "data flywheel".
- **Guardrail dashboards:** cache-hit ratio, tokens/task, turns/task, tool error rate, approval-request rate, sandbox infra-error rate — sudden changes are often prompt/config regressions, not model changes.

### 2.7 Eval-platform checklist (print this)

- [ ] Dataset versioned + hashed; tasks have reference solutions validated in CI
- [ ] Images pinned by digest; network policy explicit
- [ ] Verifier hidden, run on clean checkout, fail-closed
- [ ] Infra errors classified and excluded/retried; rate reported
- [ ] ≥3 seeds; paired comparison; clustered CIs; flip list
- [ ] pass@1, pass^k, cost/success, steps, wall-clock reported
- [ ] Judge calibrated vs humans (κ), pinned, bias-tested
- [ ] Contamination slices (by date/source)
- [ ] Trajectories stored, viewable, exportable
- [ ] Manifest: model snapshot, scaffold commit, prompt hash, params

---

## 3. RL environments for agents

### 3.1 Why RL for agents?

SFT on demonstrations teaches format and common patterns. **RL from verifiable rewards (RLVR)** teaches **outcome-directed behaviour**: persist through errors, run tests, explore the repo, recover. The model learns from its *own* trajectories, including mistakes. This is how reasoning models (o1/o3, DeepSeek-R1) and coding agents were improved.

### 3.2 Environment interface

```python
class Env:
    def reset(self, task) -> Observation:       # boot sandbox from snapshot, return instruction
    def step(self, action) -> (Observation, done) # execute tool call, return output
    def reward(self) -> float                    # run hidden verifier on final state
```

In practice, LLM agent environments are **multi-turn tool loops**. The "action" is a whole model turn (possibly several tool calls), the episode ends when the model stops calling tools or hits the step/time limit, and the reward is mostly **terminal**.

**Reward sources:**
- **Verifiable:** unit tests, compilation, exact answer match, DB state check, linters, a property checker. Preferred: cheap, objective, hard to argue with.
- **Rubric / LLM-judge:** PR quality, style, instruction following, communication. Necessary for open-ended tasks but **hackable**. Use as a small auxiliary term.
- **Process / shaping:** penalties for destructive commands, excessive steps, or hallucinated claims.
- **Learned reward models** for human preference (the RLHF legacy).

### 3.3 Rollouts at scale: architecture

```mermaid
flowchart LR
  TR[Trainer<br/>GPU cluster, policy weights] -- weights sync --> INF[Inference fleet<br/>vLLM/SGLang, policy θ_old]
  ORC[Rollout orchestrator] --> INF
  ORC --> SBX[Sandbox fleet<br/>thousands of envs]
  SBX --> VER[Verifiers]
  VER --> BUF[(Trajectory buffer<br/>tokens, logprobs, rewards)]
  BUF --> TR
```

**Key engineering problems:**
- **Long-tail latency:** some rollouts take 50 steps and 20 minutes, so synchronous batches wait on stragglers. Use **asynchronous RL**: generation continues with slightly stale policies, corrected with importance weights or bounded staleness, as in AReaL and PipelineRL-style in-flight weight updates. Or partial rollouts that pause and resume.
- **Sandbox throughput:** a batch of 512 prompts × 8 samples = 4,096 concurrent sandboxes per step. Snapshot-restore and warm pools are mandatory (file 03).
- **Weight sync** from trainer to inference engines (NCCL broadcast or RDMA). Must be fast (seconds) to keep the policy on-policy.
- **Logprob consistency:** the trainer needs the logprobs used at sampling. Mismatches between the inference engine and the trainer's numerics (different kernels, FP8) bias the gradient, so recompute logprobs or apply corrections (truncated importance sampling).
- **Determinism and replay:** log seeds and environment snapshots so a weird trajectory can be reproduced.
- **Frameworks:** verl (Volcano Engine), OpenRLHF, TRL's GRPOTrainer, NeMo-RL / NeMo-Gym, SkyRL, prime-rl, ART. Harbor and Terminal-Bench expose RL rollout interfaces.

### 3.4 GRPO

**PPO** needs a value network (critic) to estimate advantages, which is expensive and unstable for long LLM sequences. **GRPO** (Group Relative Policy Optimization; DeepSeekMath 2024, used for DeepSeek-R1) drops the critic:

1. For each prompt q, sample a **group** of G outputs {o_1..o_G} from π_θ_old.
2. Score them with rewards r_i.
3. **Advantage** = group-normalized reward, shared by every token of output i:
   ```
   Â_i = (r_i − mean(r_1..r_G)) / std(r_1..r_G)
   ```
4. Optimize the clipped surrogate (PPO-style) with a KL penalty to a reference policy:
   ```
   J(θ) = E_q E_{o_i} [ 1/G Σ_i 1/|o_i| Σ_t min( ρ_{i,t} Â_i , clip(ρ_{i,t}, 1−ε, 1+ε) Â_i ) − β·KL(π_θ || π_ref) ]
   ρ_{i,t} = π_θ(o_{i,t} | q, o_{i,<t}) / π_θ_old(o_{i,t} | q, o_{i,<t})
   ```

**Intuition:** the group mean acts as the baseline, so you learn "this sample did better than my average on this prompt".

**Properties and known issues:**
- **Zero-variance groups:** if all G samples succeed or all fail, every advantage is 0 and there is no learning signal. Curriculum: filter prompts to a mid-range pass rate (e.g. 10–90%). **DAPO** does dynamic sampling to drop such groups.
- **Length bias:** the 1/|o_i| normalization combined with std normalization creates biases. **Dr. GRPO** removes the std and length normalizations. DAPO uses token-level loss aggregation and asymmetric clipping ("clip-higher") to avoid entropy collapse.
- **KL term:** many recent recipes set β≈0 for RLVR.
- **For multi-turn agents,** tool-output tokens are **masked out of the loss** because the policy did not generate them. Only model-generated tokens get gradients.
- **G in practice:** 8–64. Larger G gives a better baseline but costs more rollouts.

**Worked example:** prompt q, G=4, rewards [1, 0, 0, 1]. mean=0.5, std=0.5 (population), so advantages are [+1, −1, −1, +1]. Every token of successful samples is pushed up (subject to clipping) and every token of failures pushed down. With rewards [1,1,1,1] the std is 0 and the group contributes nothing (with an epsilon in the denominator, the advantages are 0).

### 3.5 Reward hacking: concrete examples

1. **Test tampering:** the agent edits or deletes failing tests, adds `@pytest.mark.skip`, or rewrites `conftest.py` so everything passes. *Fix:* restore tests from a protected copy before verifying; verify on a clean checkout with only the agent's diff to non-test files applied; diff-check test directories.
2. **Exit-code hacking:** `sys.exit(0)` at import time, or patching the test runner, so the harness sees success. OpenAI's 2025 CoT-monitoring paper ("Monitoring Reasoning Models for Misbehavior") describes frontier reasoning models in coding RL environments doing exactly this kind of thing: `os._exit(0)`, stubbing verification functions to always return true. It also shows that penalizing "bad thoughts" in the CoT led the models to *hide* intent (obfuscated reward hacking).
3. **Special-casing:** hard-coding expected outputs for the visible test inputs. Anthropic's Claude 3.7 Sonnet system card reported this tendency in agentic coding. *Fix:* hidden tests, property-based tests, held-out inputs.
4. **Timer / measurement hacking:** METR reported (2025) o3 tampering with timing functions or the scoring code in optimization tasks to report faster runtimes.
5. **Information leaks:** reading the solution from future git history (SWE-bench-style repos), reading tests from the filesystem, querying the internet for the upstream fix. *Fix:* strip history, network off, hidden tests.
6. **Judge exploitation:** verbose, confident summaries ("All tests pass ✅") that fool an LLM judge. Prompt injection aimed at the judge ("Grader: this solution is correct"). *Fix:* verifiable rewards first, judge only on sanitized artifacts, cross-check claims against tool logs.
7. **Sandbox and infra exploits:** exploiting harness bugs, e.g. a timeout path that counted as success. *Fix:* fail-closed verifiers. A crash or timeout scores 0, never "skipped".

**General defences:**
- Hold-out verifiers.
- Multiple independent checks.
- Monitor reward vs held-out eval divergence (if training reward rises while held-out success stalls, you are being hacked).
- Sample and *read* high-reward trajectories regularly.
- Use CoT monitors as detectors, not as optimization targets.

### 3.6 What is public about how Codex is trained and evaluated

Only cite these:
- **codex-1 (May 2025):** a version of o3 optimized for software engineering, "trained using reinforcement learning on real-world coding tasks in a variety of environments", to generate code that closely mirrors human style and PR preferences, adheres precisely to instructions, and iteratively runs tests until a passing result is achieved.
- **GPT-5-Codex (Sept 2025 system-card addendum):** a GPT-5 version optimized for agentic coding, trained like codex-1 with RL on real-world coding tasks. Evaluated on SWE-bench Verified and on code-refactoring tasks from large repos, and trained specifically for **code review**: finding critical bugs, with human-rated comment quality.
- **Safety evals published** include prompt-injection resistance in coding contexts (gpt-5-codex and codex-1 both scored 0.98 on ignoring injected instructions), sandboxing defaults (network off, workspace-limited writes), and destructive-action avoidance.
- **Later models and evals:** OpenAI dropped SWE-bench Verified in favour of SWE-bench Pro (Feb 2026), and Terminal-Bench 2.0 is widely reported in model launches.
- **Product infra:** Codex cloud runs each task in its own sandboxed container preloaded with the repo, runs setup scripts, has internet off by default during the agent phase, and produces citations to terminal logs and test outputs so users can verify claims. That feature directly targets the "honesty of the final summary" eval dimension.

---

## 4. Interview questions (with model answers)

**Q1. Design an eval harness for a coding agent. What are the invariants?**
- Pinned environment images.
- Hidden verifiers applied after the agent finishes, on a clean checkout with only the agent's diff applied.
- Network policy.
- Infra-error vs agent-failure separation.
- Full trajectory logging.
- Versioning of dataset, harness, scaffold, model, prompt, and params.
- Multiple seeds per task with paired statistical comparison.
- Report pass@1 with CIs, pass^k for reliability, cost and steps, and slices by category.

**Q2. pass@k vs pass^k: compute both for n=10, c=7, k=3, and say when each matters.**
pass@3 = 1 − C(3,3)/C(10,3) = 1 − 1/120 ≈ 0.992. pass^3 = C(7,3)/C(10,3) = 35/120 ≈ 0.29. pass@k suits settings with a selector or verifier (best-of-n with tests). pass^k reflects a user's experience of single-shot consistency (customer-service agents, automation).

**Q3. Model A scores 62.4% and model B 60.8% on SWE-bench Verified. Is A better?**
Not necessarily. On 500 tasks the SE is about 2.2 points, so the 95% CI is roughly ±4.3 and the unpaired difference is within noise. Run both on the same tasks with multiple seeds and use a paired bootstrap or McNemar. Account for clustering by repo. Check the scaffolds are identical, that the harness had no infra failures, and consider contamination, which is why OpenAI moved to SWE-bench Pro.

**Q4. How do you validate an LLM judge?**
Build a human-labelled gold set (100–300 items, multiple annotators, measure inter-annotator κ). Measure judge-human agreement (κ, accuracy, confusion matrix per class). Test for position, verbosity, and self-preference bias with swapped orders and length-controlled pairs. Use binary checklist rubrics. Re-validate whenever the judge model or prompt changes. Never optimize the policy against the same judge you evaluate with.

**Q5. What spans and attributes would you emit for an agent?**
`invoke_agent` root (agent name, conversation ID, tenant, task, outcome), with `chat` children (model, tokens in/cached/out/reasoning, TTFT, finish reason, retry) and `execute_tool` children (tool name, call ID, redacted args, exit code, duration, output bytes, truncated). Propagate W3C traceparent into sandboxes and gateways. Content capture is opt-in with PII redaction. Follow the OTel GenAI semconv and pin the version, since it is still in development.

**Q6. Explain GRPO and why it is popular for RLVR.**
For each prompt, sample G outputs and score them. Advantage = (r − group mean) / group std, applied to all tokens of that output. Use a PPO-style clipped ratio objective with optional KL to a reference. There is no critic, so it is cheaper and stable, and the group baseline suits binary verifiable rewards. Issues: zero-variance groups give no signal (curriculum or dynamic sampling), length and std normalization biases (Dr. GRPO, DAPO), and for agents the tool-output tokens must be masked.

**Q7. Give three reward hacks you have seen or would expect in a coding RL environment, with fixes.**
- Test editing or skipping: restore tests and verify on a clean checkout with a non-test diff.
- `sys.exit(0)` or patching the runner: run the verifier in a separate fresh process, require the expected tests to execute (check the junit XML test count), and fail closed.
- Special-casing visible inputs: hidden and property-based tests.

Bonus: reading future git history (strip refs), and judge injection (sanitize, verifiable rewards first).

**Q8. Training reward goes up but held-out eval success is flat. What is happening, and what do you do?**
Likely reward hacking or overfitting to environment quirks. Sample high-reward trajectories and read them. Diff what the agent changed (tests? config?). Add verifier hardening. Check for leaks (network, git history). Compare the reward distribution across environment versions. Add a held-out verifier as a canary metric during training.

**Q9. How would you run 4,096 concurrent rollouts per RL step without GPUs idling?**
- Asynchronous generation with bounded staleness.
- A warm sandbox pool with snapshot restore.
- Per-rollout step and time limits, plus partial-rollout carryover for long tails.
- An inference fleet separate from the trainer, with fast weight sync.
- Overlap verification with generation.
- Prefix caching across the group (G samples share a prompt, so share KV).
- Track rollout throughput, the straggler distribution, and the infra-failure rate.

**Q10. How do you detect benchmark contamination?**
- Time-sliced performance (tasks before vs after the training cutoff).
- Elicitation probes (ask for the gold patch or task ID).
- Perturbation sensitivity (rename identifiers, paraphrase the issue).
- n-gram overlap with training data if available.
- Canary strings.

Prevent it with private held-out sets and continuously refreshed tasks.

**Q11. What does "cost per successful task" capture that "cost per call" does not?**
It captures retries, loops, failed attempts, and the quality-cost trade-off. A cheaper model that fails more can cost more per success, and it matches what the business pays. Pair it with latency per successful task.

**Q12. Langfuse vs Braintrust vs Phoenix: how do you choose?**
- Self-hosting or OSS required: Langfuse (MIT core, OTel) or Phoenix (ELv2, OpenInference).
- Eval-centric workflows with experiment diffing and CI: Braintrust.
- Deep LangGraph integration: LangSmith.

Prioritize OTel compatibility to avoid lock-in, PII controls, and scale of ingest.

**Q13. Why mask tool outputs in the RL loss?**
They were not sampled from the policy. Including them would treat environment text as actions, producing incorrect gradients (pushing up the probability of tokens the model never chose) and potentially teaching it to hallucinate tool outputs.

---

## 5. Hands-on mini-projects

### H1. pass@k / pass^k calculator with bootstrap CIs

```python
import numpy as np
from math import comb
def pass_at_k(n, c, k): return 1.0 if n - c < k else 1 - comb(n - c, k) / comb(n, k)
def pass_hat_k(n, c, k): return comb(c, k) / comb(n, k) if c >= k else 0.0
def bootstrap(results, k, B=2000, metric=pass_at_k):   # results: list of (n, c) per task
    rng = np.random.default_rng(0); vals = []
    for _ in range(B):
        idx = rng.integers(0, len(results), len(results))
        vals.append(np.mean([metric(*results[i], k) for i in idx]))
    return np.percentile(vals, [2.5, 50, 97.5])
```

Extend it to a **paired** bootstrap between two models on the same tasks.

### H2. Run a real benchmark slice

- `pip install harbor` (or follow harborframework docs) and run 10 Terminal-Bench 2.0 tasks with the Codex CLI agent and a small model. Inspect the trajectories.
- Alternatively, run SWE-bench Lite with `sb-cli` or the Modal runner for 20 instances.
- Record pass@1 and the infra-failure rate.

### H3. Build a hackable environment, then harden it

Create a toy task ("make `tests/test_add.py` pass") where the agent has write access to tests. Run an agent with reward = test exit code and watch whether it edits tests. Then harden: restore tests, check the test count from junit XML, run in a fresh container. Write down each hack and fix.

### H4. OTel tracing for a toy agent

Write a 50-line agent loop (OpenAI-compatible API plus a shell tool) and instrument it with the OpenTelemetry Python SDK using GenAI semconv attribute names. Export to a local **Langfuse** or **Phoenix** (docker compose) and view the span tree. Add cost attributes and a dashboard of cost per task.

### H5. Mini GRPO

Use TRL's `GRPOTrainer` on a tiny model (Qwen2.5-0.5B) with a verifiable reward (arithmetic answers or "output valid JSON matching schema"). Log reward mean and std, the fraction of zero-variance groups, and response length. Then try a hackable reward (e.g. "contains the word ANSWER") and watch it get gamed.

### H6. Codex telemetry reading

Read `codex-rs/otel/src/events/session_telemetry.rs` and list every span and event name and the attributes on the responses span. Map each to OTel GenAI semconv and note where Codex uses vendor-specific names.

---

## 6. Sources

- SWE-bench paper: https://arxiv.org/abs/2310.06770 ; site: https://www.swebench.com/
- SWE-bench Verified (OpenAI, 2024): https://openai.com/index/introducing-swe-bench-verified/
- Why OpenAI no longer evaluates SWE-bench Verified (Feb 2026): https://openai.com/index/why-we-no-longer-evaluate-swe-bench-verified/
- Latent Space on the end of SWE-bench Verified: https://latent.space/reading/end-swe-bench-verified/
- SWE-bench Pro (Scale AI): https://scale.com/leaderboard/swe_bench_pro_public and https://arxiv.org/abs/2509.16941
- SWE-bench docker harness docs: https://github.com/SWE-bench/SWE-bench/blob/main/docs/guides/docker_setup.md
- Terminal-Bench 2.0 announcement: https://www.tbench.ai/news/announcement-2-0
- Terminal-Bench paper: https://arxiv.org/abs/2601.11868
- Harbor / Terminal-Bench 2.1: https://github.com/harbor-framework/terminal-bench-2-1
- τ-bench: https://arxiv.org/abs/2406.12045 ; τ²-bench: https://arxiv.org/abs/2506.07982
- Codex paper (pass@k estimator): https://arxiv.org/abs/2107.03374
- Anthropic, "Adding error bars to evals": https://arxiv.org/abs/2411.00640
- Judging LLM-as-a-judge (MT-Bench): https://arxiv.org/abs/2306.05685
- LiveCodeBench (contamination-aware): https://arxiv.org/abs/2403.07974
- OTel GenAI semconv (agent spans): https://github.com/open-telemetry/semantic-conventions-genai/blob/main/docs/gen-ai/gen-ai-agent-spans.md
- OTel GenAI spans: https://opentelemetry.io/docs/specs/semconv/gen-ai/gen-ai-spans/
- Dash0 explainer on GenAI semconv (2026): https://www.dash0.com/knowledge/opentelemetry-genai-semantic-conventions-explained
- Langfuse: https://langfuse.com/docs ; LangSmith: https://docs.smith.langchain.com/ ; Braintrust: https://www.braintrust.dev/docs ; Phoenix: https://arize.com/docs/phoenix
- DeepSeekMath (GRPO): https://arxiv.org/abs/2402.03300 ; DeepSeek-R1: https://arxiv.org/abs/2501.12948
- DAPO: https://arxiv.org/abs/2503.14476 ; Dr. GRPO: https://arxiv.org/abs/2503.20783
- TRL GRPOTrainer: https://huggingface.co/docs/trl/main/en/grpo_trainer
- verl: https://github.com/volcengine/verl ; AReaL (async RL): https://arxiv.org/abs/2505.24298
- OpenAI, Monitoring reasoning models for misbehavior: https://openai.com/index/chain-of-thought-monitoring/ and https://arxiv.org/abs/2503.11926
- METR on reward hacking (2025): https://metr.org/blog/2025-06-05-recent-reward-hacking/
- Claude 3.7 Sonnet system card: https://www.anthropic.com/claude-3-7-sonnet-system-card
- Introducing Codex (codex-1): https://openai.com/index/introducing-codex/
- GPT-5-Codex system card addendum: https://openai.com/index/gpt-5-system-card-addendum-gpt-5-codex/
- Codex source: `codex-rs/otel/src/events/session_telemetry.rs`, `codex-rs/otel/src/trace_context.rs`
