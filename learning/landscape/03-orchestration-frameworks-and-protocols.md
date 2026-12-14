# 03 — Orchestration Frameworks, Protocols, and Multi-Agent Patterns

> Snapshot: 2026-12-14. Framework APIs move quickly. Where a detail comes from docs or press rather than code read
> today, it says so. Version facts verified this session:
> - MCP spec **2026-07-28** is the latest stable revision;
> - A2A **v1.0** shipped in Mar 2026 under the Linux Foundation;
> - **Microsoft Agent Framework 1.0** went GA in Apr 2026, and AutoGen is in maintenance mode;
> - the **Temporal + OpenAI Agents SDK** integration went GA in Mar 2026;
> - the OpenAI Agents SDK added **sandbox agents** in Apr 2026;
> - **LangGraph 1.0** (Oct 2025) and `create_react_agent` is deprecated in favor of LangChain `create_agent`.

---

## TL;DR

- **Frameworks answer four questions differently:**
  1. *Who owns control flow*: code (graph/workflow) or the model (agent loop)?
  2. *Where does state live and how is it persisted*: in memory, checkpoints, or an event history?
  3. *How do agents hand work to each other*: tool call, handoff, or message passing?
  4. *How do you observe and evaluate it*: traces, spans, evals?
- **Rough positioning:**
  - **LangGraph**: explicit state machines with checkpointed durability and `interrupt()` for HITL.
  - **OpenAI Agents SDK**: minimal loop with handoffs, guardrails, tracing, and now sandboxes.
  - **Claude Agent SDK**: Claude Code's full harness as a library.
  - **Pydantic AI**: typed agents with durable backends.
  - **DSPy**: *programs* whose prompts are compiled and optimized.
  - **CrewAI**: role-based crews plus event-driven Flows.
  - **AutoGen → Microsoft Agent Framework**: conversational multi-agent → enterprise agents + workflows. AG2 is the
    community fork.
  - **Temporal**: durable execution for *anything*, including agent loops.
- **Protocols are layered:**
  - **MCP** connects agent↔tools/context. 2026-07-28 made it **stateless**: no initialize handshake, no sessions,
    multi-round-trip requests instead of server→client calls, and Sampling/Roots/Logging deprecated.
  - **A2A** connects agent↔agent across org boundaries through Agent Cards and Tasks.
  - **AG-UI** connects agent↔frontend through an event stream.
  - **ACP** (Agent Client Protocol) connects editor/canvas↔coding agent.
- **Multi-agent helps** for breadth-first, parallelizable, read-heavy work. Anthropic's research system was +90.2%
  over single-agent on their internal eval, at about 15× chat tokens.
- **Multi-agent hurts** when subtasks share implicit decisions, especially parallel *writers*. Cognition (2025): "Share
  context… Actions carry implicit decisions". Their 2026 follow-up says what works is **single-threaded writes with
  extra agents contributing intelligence**: clean-context reviewers, "smart friend" escalation, and
  map-reduce-and-manage.
- **Cost and latency math decides most architecture debates.** Token usage alone explained about 80% of BrowseComp
  performance variance in Anthropic's analysis. Parallelism buys wall-clock time, not tokens.

---

## 1. The design space

```mermaid
quadrantChart
  title Control flow vs. abstraction level
  x-axis "Code owns control flow" --> "Model owns control flow"
  y-axis "Low-level primitives" --> "High-level / batteries included"
  quadrant-1 "Agent harness products"
  quadrant-2 "Declarative workflows"
  quadrant-3 "Durable workflow engines"
  quadrant-4 "Minimal agent loops"
  "Temporal": [0.15, 0.2]
  "LangGraph": [0.3, 0.45]
  "MS Agent Framework workflows": [0.25, 0.6]
  "CrewAI Flows": [0.3, 0.7]
  "DSPy": [0.35, 0.55]
  "Pydantic AI": [0.6, 0.4]
  "OpenAI Agents SDK": [0.7, 0.45]
  "CrewAI Crews": [0.7, 0.75]
  "Claude Agent SDK": [0.85, 0.85]
  "AutoGen/AG2 group chat": [0.8, 0.6]
```

**Anthropic's distinction ("Building effective agents", Dec 2024):**
- **Workflows**: LLMs and tools orchestrated through predefined code paths.
- **Agents**: LLMs dynamically direct their own processes and tool usage.

**Start with the simplest thing that works:**
1. a single augmented LLM;
2. then a workflow;
3. then an agent.

---

## 2. Frameworks

### 2.1 LangGraph

**Core model.** A `StateGraph(State)` has nodes (functions `state → partial update`), edges (static or conditional),
and **reducers** per state key that say how updates merge, e.g. `Annotated[list, add_messages]`.

- `Send` handles dynamic fan-out (map-reduce).
- `Command(goto=..., update=...)` lets a node both route and update.
- Subgraphs nest graphs.

**Persistence.** Compile with a **checkpointer** (`InMemorySaver`, `SqliteSaver`, `PostgresSaver`/`AsyncPostgresSaver`)
and call with `config={"configurable": {"thread_id": ...}}`.
- A checkpoint is written at every **super-step**.
- This enables conversation memory, HITL, **time travel** (replay or fork from any checkpoint), and fault-tolerant
  resume.
- A **Store** holds cross-thread long-term memory.

**Durable execution.**
- Durability modes: `exit`, `async`, `sync`. The trade-off is how eagerly checkpoints are written vs performance.
  Detail from memory of the docs; check the durable-execution page.
- Wrap non-deterministic or side-effecting work in `@task` so it isn't re-run on resume.

**Interrupts (HITL).**

```python
from langgraph.types import interrupt, Command

def approve_tool(state):
    decision = interrupt({"tool_call": state["pending_call"]})   # pauses, persists, surfaces payload
    if decision["type"] == "approve":
        return {"approved": True}
    return {"approved": False, "feedback": decision.get("feedback")}

# caller
graph.invoke(inputs, config)                                   # returns with __interrupt__
graph.invoke(Command(resume={"type": "approve"}), config)      # resumes same thread_id
```

**Gotchas interviewers love:**
- On resume, the **node re-executes from its beginning**. Code before `interrupt()` runs again, so it must be
  idempotent.
- Multiple interrupts in one node are matched **by order**.
- You **need a checkpointer**; LangGraph.js fails fast without one.

**LangChain 1.0 `create_agent`:**
- a prebuilt ReAct-style agent on LangGraph;
- **middleware** hooks such as `HumanInTheLoopMiddleware`, summarization, and PII handling;
- it replaces `langgraph.prebuilt.create_react_agent`.
- **Deployment:** LangGraph Platform / Agent Server provides persistence, task queues and streaming.

```mermaid
stateDiagram-v2
  [*] --> agent
  agent --> tools: tool_calls
  tools --> human_review: risky
  human_review --> tools: Command(resume=approve)
  human_review --> agent: Command(resume=reject+feedback)
  tools --> agent
  agent --> [*]: no tool_calls
  note right of human_review: interrupt() persists checkpoint;\nnode re-runs from top on resume
```

### 2.2 OpenAI Agents SDK

- **Primitives:**
  - `Agent(name, instructions, tools, handoffs, output_type, model, guardrails)`;
  - `Runner.run / run_sync / run_streamed`;
  - **handoffs**, which transfer control to another agent; they are exposed to the model as tools like
    `transfer_to_<agent>`, with optional `input_filter` to trim history;
  - **agents-as-tools**, where the callee returns to the caller;
  - **guardrails**: input, output and tool guardrails; tripwires raise and halt;
  - **sessions** for persistent memory;
  - **tracing**, on by default, with spans for LLM calls, tools, handoffs and guardrails, exportable to other
    backends;
  - **human-in-the-loop** with interruptions and resume state;
  - MCP servers;
  - realtime and voice agents.
- **April 2026 "next evolution":** **sandbox agents**, specialists in isolated workspaces with sandbox clients and
  resumable sessions, plus a harness for file and command work.
  - Python first; Code Mode and subagents were announced as planned.
  - Partner sandboxes include E2B and Modal; the full partner list is unverified.
- **Durability via Temporal** (GA Mar 2026):
  - the agent loop, tool selection and handoffs run inside a **Workflow**;
  - model calls and MCP operations run as **Activities**;
  - the `OpenAIAgentsPlugin` is attached to the Temporal client;
  - a TypeScript `TemporalOpenAIRunner` exists;
  - an April 2026 extension wraps sandbox operations as activities.
- **Handoff vs agents-as-tools.**
  - A **handoff** changes who's talking. The new agent owns the conversation, like swarm-style triage.
  - **Agent-as-tool** keeps the orchestrator in charge and gets back a result. This is orchestrator-worker.

```mermaid
sequenceDiagram
  participant U as User
  participant T as Triage Agent
  participant B as Billing Agent
  participant R as Refund tool
  U->>T: "I was double charged"
  Note over T: input guardrail (e.g., jailbreak/PII check)
  T->>B: handoff (transfer_to_billing) + filtered history
  B->>R: refund(order_id)
  R-->>B: ok
  Note over B: output guardrail (policy check)
  B-->>U: "Refunded $42"
  Note over U,B: all spans captured in one trace
```

### 2.3 Claude Agent SDK

- **What it is:** Claude Code's harness as a library: `claude-agent-sdk` and `@anthropic-ai/claude-agent-sdk`.
- **What you get:**
  - built-in file, shell and web tools;
  - permissions (`allowedTools`, modes, `canUseTool`);
  - 35 hook events;
  - sub-agents (`agents=`), sessions (resume and fork, `sessionStore`);
  - skills, CLAUDE.md and plugins via `settingSources`;
  - in-process MCP servers;
  - `maxTurns` and `maxBudgetUsd`;
  - structured outputs with retry limits.
- **Contrast** with the OpenAI Agents SDK: Claude's SDK is **batteries-included**, with an opinionated loop that
  already knows how to code. OpenAI's is a **minimal kernel** you compose, with sandboxes now catching up.
- Anthropic also offers **Managed Agents**, a hosted loop with a cloud or self-hosted sandbox.
- See `01-coding-agents.md` §2 for details.

### 2.4 AutoGen → Microsoft Agent Framework; AG2

- **AutoGen v0.4** (late 2024) was rebuilt on an **actor model**: `autogen-core` for async message passing between
  agents, and `AgentChat` for high-level teams (`RoundRobinGroupChat`, `SelectorGroupChat`, `Swarm`,
  `MagenticOneGroupChat`).
- **The group chat pattern:** a selector, either an LLM or a function, picks the next speaker from a shared
  transcript. That is the **blackboard** pattern.
- **Status:** AutoGen is in **maintenance mode** (bug and security fixes only). **Microsoft Agent Framework 1.0** (GA
  April 2026) merges AutoGen and Semantic Kernel:
  - agents;
  - graph-based **workflows** with checkpointing and HITL;
  - MCP, A2A and AG-UI integrations;
  - .NET and Python.
- **AG2** is the community continuation of the AutoGen 0.2-style API by its original creators. It is a separate
  project and governance; its 2026 status is not verified this session.
- **Magentic-One** is an Orchestrator agent keeping a **task ledger** (facts, guesses, plan) and a **progress
  ledger** (is the task done, are we looping, who's next), with WebSurfer, FileSurfer, Coder and Terminal agents.
  It is a good reference for **explicit progress tracking** in orchestrators.

### 2.5 CrewAI

- **Crews:** `Agent(role, goal, backstory, tools)`, `Task(description, expected_output, agent)`, and
  `Crew(process=sequential|hierarchical)`. In hierarchical mode a manager LLM delegates.
- **Flows:** event-driven Python workflows (`@start`, `@listen`, `@router`) with typed state. Crews are embedded as
  steps. This is CrewAI's answer to "role-play agents are unpredictable": use deterministic flows for control, and
  crews for fuzzy steps.
- **Strengths:** fast prototyping, readable role metaphors.
- **Critiques:** the persona/backstory prompt scaffolding adds tokens, and the hierarchical manager can loop. For
  production, use Flows.

### 2.6 Pydantic AI

- **Typed agents:** `Agent(model, deps_type=..., output_type=PydanticModel)`.
  - Tools are functions taking `RunContext[Deps]`.
  - Validation errors become **`ModelRetry`** feedback to the model.
  - Model-agnostic.
- **`pydantic-graph`** handles explicit state machines.
- **Durable execution** integrations exist (Temporal, DBOS, Prefect, per docs; not re-verified today).
- Logfire / OpenTelemetry is used for tracing.
- **Real usage:** browser-use 1.0's agent loop is built on Pydantic AI. `browser_use/agent/loop.py` imports
  `pydantic_ai.Agent`, `ModelRetry`, `CompactionPart`, and `capabilities`.
- **Interview soundbite:** "Pydantic AI is what you pick when you want FastAPI-style type safety for the agent's
  inputs and outputs, and to swap providers freely."

### 2.7 DSPy

- **Programming, not prompting.**
  - **Signatures** declare I/O, e.g. `"question, context -> answer"`.
  - **Modules** (`Predict`, `ChainOfThought`, `ReAct`, `ProgramOfThought`) compose.
  - **Optimizers / "teleprompters"** compile the program against a metric and a train set. They tune instructions and
    few-shot demos, and some can fine-tune weights.
- **Optimizers to know:**
  - `BootstrapFewShot` (+RandomSearch);
  - **MIPROv2**: Bayesian search over instructions and demos;
  - **GEPA**: reflective prompt evolution with Pareto selection. GEPA was an ICLR 2026 oral; the paper reports
    beating RL (GRPO) with far fewer rollouts.
- **Use when:** you have a **metric and data**, and the pipeline has several LLM calls whose prompts are hard to
  hand-tune.
- **Agent relevance:** optimize tool descriptions, planner prompts, and judge prompts. Anthropic's research post
  reports a 40% task-time reduction from an agent rewriting tool descriptions, which is the same idea done by hand.

### 2.8 Temporal and durable execution for agents

- **The model:**
  - **Workflows** are deterministic code whose every step is recorded in an **event history**.
  - **Activities** are non-deterministic side effects (LLM calls, tools, HTTP) with retries and timeouts.
  - On crash, a worker **replays** the history to rebuild state and continues from where it stopped.
- **Why agents need it:**
  - runs take minutes to days;
  - they wait on humans (signals);
  - they call flaky APIs;
  - you can't afford to redo LLM calls or tool side effects after a deploy or crash.
- **Agent mapping:**
  - the loop goes in the Workflow;
  - each LLM call is an Activity, so its result is recorded and **not** re-sampled on replay;
  - each tool call is an Activity with a retry policy and an **idempotency key**;
  - HITL approvals are **Signals/Updates**;
  - long waits are durable timers.
- **Alternatives:** LangGraph checkpointers (node granularity), DBOS (Postgres-backed durable functions), Restate,
  Inngest, AWS Step Functions.
- **Determinism pitfalls:**
  - no wall-clock time, randomness or direct I/O inside workflow code;
  - versioning workflow code while runs are in flight (patching APIs);
  - large payloads in history (store blobs externally and pass references).

```mermaid
sequenceDiagram
  participant W as Workflow (deterministic agent loop)
  participant A1 as Activity: LLM call
  participant A2 as Activity: tool
  participant H as Human (Signal)
  W->>A1: model(messages)  [recorded]
  A1-->>W: tool_call: deploy(prod)
  W->>H: await approval (durable wait, could be days)
  H-->>W: Signal approve
  W->>A2: deploy(prod, idempotency_key)  [retry policy]
  A2-->>W: ok
  Note over W: worker crash here → replay history,<br/>LLM result reused, no duplicate deploy
```

---

## 3. Protocols

### 3.1 MCP (Model Context Protocol)

- **Roles:** host (the app) → client (one per server) → server.
- **Server primitives:**
  - **tools** (model-controlled);
  - **resources** (app-controlled context);
  - **prompts** (user-controlled templates).
- **Client features:** elicitation, plus the now-deprecated sampling and roots.
- **Transports:** stdio and Streamable HTTP.
- **Governance:** MCP is part of the Linux Foundation's **Agentic AI Foundation (AAIF)**.

**2026-07-28 revision: the stateless redesign** (verified from the changelog):

| Change | Before (2025-11-25) | After (2026-07-28) |
|---|---|---|
| Handshake | `initialize` / `notifications/initialized` | **removed**; every request carries `_meta` protocol version + client capabilities |
| Sessions | `Mcp-Session-Id` header | **removed**; cross-call state via server-minted handles passed as tool args |
| Discovery | from initialize result | **`server/discover`** RPC (MUST implement) |
| Server→client requests (sampling, elicitation, roots) | server-initiated requests | **Multi Round-Trip Requests**: server returns `resultType:"input_required"` with `inputRequests`; client retries with `inputResponses` |
| Notifications | GET SSE endpoint, `resources/subscribe` | **`subscriptions/listen`** long-lived POST stream, opt-in types |
| Resumability | SSE `Last-Event-ID` | **removed**; broken stream ⇒ re-issue request |
| Tasks | experimental core | **extension** `io.modelcontextprotocol/tasks` (poll `tasks/get`, `tasks/update`) |
| Deprecated | — | **Roots, Sampling, Logging**; HTTP+SSE transport; Dynamic Client Registration (→ Client ID Metadata Documents) |
| Caching | — | `ttlMs` + `cacheScope` on list/read results; **deterministic `tools/list` order** "to improve LLM prompt cache hit rates" |
| Tracing | — | OpenTelemetry `traceparent`/`tracestate`/`baggage` in `_meta` |

**Why it matters:**
- Stateless servers scale horizontally behind ordinary load balancers and serverless.
- Removing server-initiated requests simplifies proxies and gateways.
- The prompt-cache note shows protocol designers now optimize for **LLM cache economics**.

**MCP pain points to discuss:**
- **Tool-schema bloat** in context. Mitigations: tool search and deferral (Claude Code `ToolSearch`), and "code
  execution with MCP" (Anthropic: 150k→2k tokens on one workflow).
- **Security:** tool poisoning (malicious descriptions), rug pulls (tools that change after approval), confused-deputy
  OAuth, and prompt injection via tool results.
- **Too many servers** slow startup. Codex has MCP prewarm and refresh in `codex-rs/core/src/session/mcp_*.rs`.

### 3.2 A2A (Agent2Agent)

- **Origin and status:** Google donated A2A to the Linux Foundation in 2025, and **v1.0** (the first stable spec)
  shipped in March 2026.
- **Purpose:** agent-to-agent interop across vendors and orgs, between **opaque** agents that don't share memory or
  tools.
- **Core objects:**
  - **Agent Card** at `/.well-known/agent-card.json`: identity, skills, auth schemes, and supported interfaces.
    In v1.0 `url`/`preferred_transport` were replaced by `supported_interfaces`, per a third-party SDK changelog.
  - **Task**, a stateful unit of work with lifecycle states (`submitted → working → input-required → completed |
    failed | canceled | rejected | auth-required`);
  - **Message** with **Parts** (text, file, data);
  - **Artifact** (outputs).
- **Transport:** JSON-RPC over HTTP, gRPC, and HTTP+JSON bindings. Streaming via SSE, and **push notifications**
  (webhooks) for long tasks.
- **MCP vs A2A:**
  - MCP: "my agent uses your **tool**". It is stateless, the caller is in control, and the server exposes functions.
  - A2A: "my agent delegates to your **agent**". The callee has autonomy and its own state, the work may be long and
    ask for input, and the callee is opaque.

```mermaid
flowchart LR
  subgraph OrgA
    CA[Client agent] -->|tools via MCP| MCPS[(MCP servers)]
  end
  subgraph OrgB
    RA[Remote agent] --> MCPB[(its own MCP tools)]
  end
  CA -->|GET /.well-known/agent-card.json| RA
  CA -->|message/send → Task| RA
  RA -->|status: input-required| CA
  CA -->|"message/send (taskId)"| RA
  RA -->|"artifact + completed (SSE / push)"| CA
  UI[Web/mobile UI] <-->|AG-UI events| CA
```

### 3.3 AG-UI (Agent–User Interaction protocol)

- **What it is:** an open, event-based protocol from CopilotKit and partners, connecting an agent backend to a
  frontend over SSE or WebSocket.
- **Event families:**
  - lifecycle (`RUN_STARTED/FINISHED/ERROR`, steps);
  - text messages (`TEXT_MESSAGE_START/CONTENT/END`);
  - tool calls (`TOOL_CALL_START/ARGS/END`), including **frontend-executed tools**;
  - **state** (`STATE_SNAPSHOT`, `STATE_DELTA` as JSON Patch), which enables shared state and generative UI;
  - custom and raw events.
- **Why it exists:** every framework had its own streaming format. AG-UI standardizes what MCP and A2A don't cover:
  the **human-facing** loop (streaming, interrupts and approvals, shared state).
- **Integrations** (per its README and press): LangGraph, CrewAI, Mastra, Pydantic AI, Microsoft Agent Framework, and
  others. The exact list is unverified.
- **Gaps** per commentary: reconnection, ordering and auth are left to implementers.

### 3.4 ACP (Agent Client Protocol), the editor↔agent layer

- **What it is:** a JSON-RPC protocol originated by Zed that lets editors and "canvases" drive coding agents
  generically, the LSP analogy for agents.
- **Adoption:** goose ships ACP crates. OpenHands Agent Canvas drives Claude Code, Codex, Gemini CLI and opencode via
  ACP. Codex's own app-server protocol is the analogous first-party design.
- **Name clash:** don't confuse it with IBM's older "Agent Communication Protocol", which merged into A2A.

```mermaid
flowchart TB
  USER((User)) <-->|AG-UI| APP[Agent app / UI]
  EDITOR[Editor / Canvas] <-->|ACP| CODER[Coding agent]
  APP --> AGENT[Agent runtime]
  AGENT <-->|A2A| PEER[Peer agent, other org]
  AGENT -->|MCP| TOOLS[(Tools / data)]
  CODER -->|MCP| TOOLS
```

---

## 4. Multi-agent patterns

| Pattern | Shape | Use when | Example |
|---|---|---|---|
| **Prompt chaining** | A → B → C fixed | task decomposes into fixed steps; gates between steps | outline → draft → edit |
| **Router** | classify → specialist | distinct input categories, accurate classifier | support triage; Gemini CLI model router |
| **Parallelization (sectioning/voting)** | fan-out → aggregate | independent subtasks, or confidence via votes | guardrail check in parallel with answer; N-sample voting |
| **Orchestrator–worker** | lead plans, spawns workers, synthesizes | subtasks not known in advance; breadth-first | Anthropic Research; Claude Code Agent tool; Cognition "map-reduce-and-manage" |
| **Planner–executor** | plan once (or re-plan), executor runs steps | long tasks; want inspectable plan; cheaper executor | Plan-and-Execute, Skyvern planner/actor, Codex/Claude plan mode |
| **Evaluator–optimizer** | generate → critique → revise loop | clear criteria; iteration helps | Skyvern validator; Devin + Devin Review; code + tests |
| **Handoff / swarm** | control passes between peers | conversational specialization (triage → billing) | OpenAI Agents SDK handoffs, AutoGen Swarm |
| **Blackboard / group chat** | shared transcript/state; selector picks next | brainstorming, debate; loosely coupled experts | AutoGen SelectorGroupChat, Magentic-One ledgers |
| **Smart-friend escalation** | small primary calls big model when stuck | cost control with strong primary | Cognition 2026 (works only when both models strong) |
| **Clean-context reviewer** | independent agent reviews output without author's context | catch errors the author is blind to | Devin Review (~2 bugs/PR avg, ~58% severe, per Cognition) |

```mermaid
flowchart TB
  subgraph OW[Orchestrator–worker]
    L[Lead] -->|task spec: objective, format, tools, boundaries| W1[Worker 1]
    L --> W2[Worker 2]
    L --> W3[Worker 3]
    W1 & W2 & W3 -->|condensed findings| L
  end
  subgraph EO[Evaluator–optimizer]
    G[Generator] --> E[Evaluator]
    E -->|feedback| G
    E -->|pass| OUT[Output]
  end
  subgraph HS[Handoff / swarm]
    T[Triage] -->|handoff| S1[Billing]
    T -->|handoff| S2[Tech]
    S2 -->|handoff back| T
  end
  subgraph BB[Blackboard]
    BOARD[(Shared state / ledger)] <--> A1[Expert A]
    BOARD <--> A2[Expert B]
    SEL[Selector] -->|next speaker| A1 & A2
  end
```

### 4.1 When multi-agent helps vs hurts

**Evidence for (Anthropic, "How we built our multi-agent research system", Jun 2025):**
- Opus 4 lead plus Sonnet 4 subagents beat single-agent Opus 4 by **90.2%** on an internal research eval.
- On BrowseComp, **token usage explained ~80% of variance**, and tokens + tool calls + model choice explained ~95%.
  Multi-agent works partly *because it spends more tokens in parallel*, in separate context windows.
- Parallelism (3–5 subagents, each making 3+ parallel tool calls) cut research time by **up to 90%**.
- Cost: agents use about **4×** the tokens of chat, and multi-agent systems about **15×**.
- They state it is a poor fit for domains where agents must share context or have many dependencies, and that "most
  coding tasks involve fewer truly parallelizable tasks than research".

**Evidence against (Cognition, "Don't Build Multi-Agents", Jun 2025):**
- Principle 1: **"Share context, and share full agent traces, not just individual messages."**
- Principle 2: **"Actions carry implicit decisions, and conflicting decisions carry bad results."**
- The Flappy Bird example: one subagent builds a Mario-style background, another a mismatched bird, and the merge
  fails.
- Recommendation: a single-threaded linear agent plus a context-compression model for long tasks.

**Synthesis (Cognition, "Multi-Agents: What's Actually Working", Apr 2026):**
- What works:
  - **writes stay single-threaded, and extra agents contribute intelligence rather than actions**;
  - clean-context review loops;
  - smart-friend escalation, when the primary is strong;
  - manager→child delegation, after fixing over-prescriptive managers and children that didn't report back.
- What still fails: parallel-writer swarms.
- "The open problems are all communication problems."

**My decision rule:**
1. Is the work **parallelizable and read-heavy** (search, research, review, test triage)? → Orchestrator–worker with
   isolated contexts.
2. Does it involve **coupled writes** (one codebase, one document style)? → A single writer, plus optional read-only
   helpers (explore sub-agents, reviewers).
3. Is the per-task value high enough to pay **~4–15× tokens**? If not, use a single agent.
4. Can you **verify** results independently? If yes, add an evaluator. That is usually the highest-ROI "second agent".

### 4.2 Failure modes (and mitigations)

Cemri et al., "Why Do Multi-Agent LLM Systems Fail?" (MAST taxonomy, 2025) groups 14 failure modes into
**specification/system design**, **inter-agent misalignment**, and **task verification/termination**.

| Failure | Symptom | Mitigation |
|---|---|---|
| Vague delegation | duplicate work, gaps, wrong scope | task spec with objective, output format, tools, boundaries (Anthropic) |
| Context loss at boundary | subagent re-derives or contradicts | pass full relevant trace or a structured brief; reviewer with clean context *by design* only |
| Conflicting implicit decisions | incompatible outputs | single writer; shared design doc; sequential integration |
| Over-spawning | 50 subagents for a simple query | effort-scaling rules in the prompt (1 agent/3–10 calls for simple; 2–4 subagents for comparisons; >10 for complex) |
| Infinite delegation / ping-pong | handoff loops | max depth (Claude Code: 3 levels), max handoffs, progress ledger (Magentic-One) |
| Premature termination | "done" without verification | evaluator / validator; tests; Stop hooks |
| Never terminating | keeps searching | budgets, "results sufficient?" checks, stop conditions |
| Error compounding | one bad subresult poisons synthesis | cite sources per claim; lead verifies key claims; voting |
| Observability gaps | can't debug emergent behavior | full tracing of every agent; trace IDs propagated (OTel `traceparent` in MCP `_meta`) |
| Stateful restarts | crash mid-run redoes work or side effects | durable execution (checkpoints / Temporal); idempotent tools |
| Rainbow deploys | long-running agents break on code updates | version workflows; drain; Anthropic used rainbow deployments for research agents |

---

## 5. Cost and latency math

### 5.1 Single-agent loop

Notation:
- `S`: static prefix tokens (system + tools + instructions);
- `n`: number of steps;
- `t`: average tokens added per step (assistant + tool result);
- `o`: output tokens per step;
- `p_in`, `p_out`, `p_cache`: input, output and cache-read prices per token.

Without caching, step `i` sends `S + i·t` input tokens:

```
input_total  = Σ_{i=0}^{n-1} (S + i·t) = n·S + t·n(n−1)/2        ← quadratic in n
cost_nocache = p_in·input_total + p_out·n·o
```

With prefix caching, everything already seen is a cache read and only the new `t` is fresh:

```
cost_cache ≈ p_cache·input_total + p_in·(n·t) + p_out·n·o (+ cache-write premium)
```

**Worked example:**
- Inputs: `S=20k`, `t=2k`, `n=40`, `o=300`.
- `input_total = 40·20k + 2k·(40·39/2) = 800k + 1,560k = 2.36M tokens`.
- With `p_in = $3/M`, `p_out = $15/M` and **no caching**: `2.36M·3 + 12k·15 = $7.08 + $0.18 ≈ $7.26`.
- With **caching** (`p_cache = 0.1·p_in = $0.30/M`; Anthropic cache reads are 0.1× base input and 5-minute cache
  writes are 1.25×): `2.36M·0.30 + 80k·3 + 0.18 ≈ $0.71 + $0.24 + $0.18 ≈ $1.13`, plus a few cents of write
  premium. **That is about 6× cheaper.**
- **Lesson:** keep the prefix byte-stable and append-only. Codex and Claude Code both treat this as a core
  invariant; MCP 2026-07-28 even asks for deterministic `tools/list` order for this reason.

**Compaction** caps `S + i·t` at some window `C`. It breaks the quadratic term but **invalidates the cache** at each
compaction. Compact rarely and at natural boundaries.

### 5.2 Orchestrator–worker

- With `k` workers each running `n_w` steps from a fresh small prefix `S_w`, plus a lead running `n_L` steps:

  ```
  tokens ≈ lead(n_L) + k · worker(n_w)                ← each worker's quadratic is small (short contexts)
  latency ≈ lead_plan + max_j(worker_j) + lead_synth   ← parallel; vs Σ_j worker_j sequential
  ```

- **Example:** a single agent doing 5 research threads sequentially takes 5×60 = 300 steps in one context. Under the
  quadratic formula with S = 20k and t = 2k that is `300·20k + 2k·300·299/2 ≈ 6M + 89.7M ≈ 96M` input tokens, which
  is infeasible and would require compaction.
- The same work as **5 workers × 60 steps** gives each worker `60·20k + 2k·60·59/2 ≈ 1.2M + 3.5M ≈ 4.7M` input
  tokens, so about **24M** in total plus a small lead. That is 4× fewer tokens than the uncompacted single agent, and
  **wall clock** is about 1× worker time instead of 5×.
- **Why multi-agent "uses more tokens" yet can be cheaper:**
  - it uses more tokens than a *compacted* single agent, because of duplicate exploration and per-worker prefixes;
  - it uses fewer than an *uncompacted* one;
  - it is much faster in wall clock.
- **Caching is per-context.** Workers sharing an identical prefix (same system and tools) can share cache entries if
  the provider caches across requests with identical prefixes. Design worker prompts with the **same static prefix**
  and put the task-specific brief last.

### 5.3 Latency model per step

```
step_latency ≈ TTFT(prefix_len, cache_hit) + o / decode_tps + tool_time + harness_overhead
```

- TTFT grows with uncached prefix length; a cache hit cuts it substantially.
- `o / decode_tps` dominates for reasoning models. Effort and reasoning settings matter here.
- Parallel tool calls overlap `tool_time`, which is why Claude Code runs read-only tools concurrently.
- A planner–executor split with a fast executor model (SWE-1.5 at ~950 tok/s, per Cognition) reduces `o / decode_tps`
  on the many cheap steps.

### 5.4 Back-of-envelope checklist for an interview

1. Tokens per step and steps per task, and therefore cost per task with and without caching.
2. Success rate, and therefore **cost per successful task**: cost / success, including retries.
3. p50 and p95 latency, and where the time goes (TTFT, decode, tools).
4. Throughput limits: rate limits (tokens per minute) × concurrency.
5. Which pattern changes which term: caching changes `p_in→p_cache`, compaction caps `S+i·t`, sub-agents split the
   quadratic and parallelize, routing lowers `p` on easy steps, and code-as-action reduces `n`.

---

## 6. Choosing a framework

```mermaid
flowchart TD
  A{Need a coding / file / shell agent<br/>with batteries?} -->|yes| CSDK[Claude Agent SDK / Codex SDK / OpenHands SDK]
  A -->|no| B{Control flow known in advance?}
  B -->|mostly| C{Long-running, must survive crashes,<br/>human waits of hours/days?}
  C -->|yes| TMP[Temporal / DBOS + any agent loop<br/>or LangGraph + Postgres checkpointer]
  C -->|no| LG[LangGraph / MS Agent Framework workflows / CrewAI Flows]
  B -->|no, model-driven| D{Multi-agent conversational handoffs?}
  D -->|yes| OAI[OpenAI Agents SDK handoffs / AutoGen-style teams]
  D -->|no| E{Typed IO + provider freedom?}
  E -->|yes| PAI[Pydantic AI]
  E -->|have metric + data, many LLM calls| DSPY[DSPy to optimize prompts]
  E -->|simplest| RAW[~150 lines of your own loop]
```

**Interview soundbite:** "Frameworks are cheap to adopt and expensive to debug. I start with a hand-written loop to
learn the failure modes. Then I adopt a framework for the thing I can't afford to build: durable state, HITL
plumbing, tracing, or protocol support."

---

## Interview questions

**Q1. Workflow vs agent: when do you pick each?**
- **Workflow** (code-owned control flow) when:
  - the steps are known;
  - you need predictability, auditability and cost bounds;
  - failures must be localized.
- **Agent** (model-owned) when:
  - the number and order of steps can't be predicted;
  - the environment gives feedback (tests, pages, tool errors);
  - you trust the model, ideally with a sandbox.
- **Hybrid is the norm:** a workflow skeleton (intake → plan → approve → execute → verify) with agentic nodes.
  Anthropic's guidance is to start simple and add autonomy only when it measurably helps.

**Q2. Explain LangGraph interrupts and the re-execution gotcha.**
- `interrupt(payload)` raises inside a node. The runtime checkpoints and returns the payload to the caller.
- The caller resumes with `Command(resume=value)` on the same `thread_id`, and the node **re-runs from its start**,
  with `interrupt()` now returning `value`.
- Anything before the interrupt runs twice, so make it idempotent, or put side effects after the interrupt or in
  separate nodes or `@task`s.
- Multiple interrupts in one node match by position, so don't reorder them conditionally.

**Q3. Handoffs vs agents-as-tools (OpenAI Agents SDK).**
- **Handoff** transfers conversation ownership. The receiving agent talks to the user and the triage agent is out of
  the loop unless handed back. Good for specialized conversational domains. Risk: context fragmentation; use
  `input_filter` to control which history moves.
- **Agent-as-tool** keeps an orchestrator in control. The sub-agent returns a result, the orchestrator synthesizes,
  and it is easier to bound and evaluate.
- **Rule:** handoff for "who should talk to the user", tool for "who should do this subtask".

**Q4. How would you make an agent durable across crashes and deploys?**
- Put the loop in a durable runtime: Temporal workflow or LangGraph with a Postgres checkpointer.
- Record every LLM call result, so replay **reuses** it rather than re-sampling.
- Make every tool an activity with retries and an **idempotency key** derived from `(run_id, step, call_id)`.
- Model HITL as durable waits (signals or interrupts).
- Version the workflow code.
- Keep payloads small (blob store references).
- Handle compaction as a recorded step, so replay doesn't re-summarize differently.

**Q5. MCP vs A2A vs AG-UI vs ACP. Draw the stack.**
- **MCP:** agent→tools/context. Stateless (2026), caller-controlled.
- **A2A:** agent→agent across trust boundaries. Opaque peers, long-running Tasks with `input-required`, Agent Cards
  for discovery.
- **AG-UI:** agent→human UI. A streaming event protocol for messages, tool calls and shared state.
- **ACP:** editor/canvas→coding agent.
- **Layering:** a user talks to an app (AG-UI). The app's agent uses tools (MCP) and delegates to a partner's agent
  (A2A). An IDE drives a coding agent (ACP).

**Q6. What changed in MCP 2026-07-28 and why?**
- **Stateless:**
  - no `initialize` and no `Mcp-Session-Id`;
  - every request carries its version and capabilities in `_meta`;
  - `server/discover` for capability discovery;
  - server→client requests replaced by **multi-round-trip** `input_required` results that the client satisfies on
    retry.
- **Also:**
  - a single opt-in `subscriptions/listen` stream;
  - tasks moved to an extension;
  - Roots, Sampling and Logging deprecated;
  - SSE resumability removed;
  - cacheable list results (`ttlMs`, `cacheScope`);
  - deterministic tool ordering for prompt-cache hits;
  - OTel trace propagation.
- **Why:** horizontal scalability (any replica can serve any request), simpler gateways and proxies, and fewer
  stateful edge cases.

**Q7. Anthropic says multi-agent was +90% better; Cognition says don't build multi-agents. Reconcile.**
- They're about different task shapes.
- **Research** is breadth-first, read-only and parallelizable. Separate context windows let you spend more tokens
  productively, and the synthesis step tolerates heterogeneity.
- **Coding** involves coupled writes with implicit decisions, so parallel writers conflict.
- Cognition's 2026 update converges with this: keep writes single-threaded, and use extra agents for intelligence
  (review, escalation, scoped child tasks with good reporting).
- Both stress **context engineering at the boundary** and **cost**: 15× tokens only pays for high-value tasks.

**Q8. Do the cost math: 40-step agent, 20k prefix, 2k tokens per step.**
- About 2.36M input tokens, quadratic in steps.
- At $3/M input that is ≈ $7 uncached vs ≈ $1.1 with 0.1× cache reads.
- So prefix stability is a 6× lever.
- **Compaction** caps growth but costs cache misses.
- **Sub-agents** split the quadratic and parallelize wall clock.
- **Code-as-action** reduces `n`.
- Report **cost per successful task**, not per run.

**Q9. Design an orchestrator–worker research agent. What goes in the delegation message?**
- **The brief:** objective; *why*, i.e. how the result will be used; output format (structured findings with
  sources); tools allowed; boundaries (what not to cover, to avoid overlap with siblings); effort budget (tool-call
  cap); stop conditions.
- **Workers:** return condensed findings, not transcripts.
- **The lead:** tracks coverage in a ledger, decides follow-ups, verifies key claims, and saves its plan to memory
  before the context fills (Anthropic truncates around 200k).
- **Eval:** an LLM judge with a rubric (factual accuracy, citation accuracy, completeness, source quality, tool
  efficiency) plus human spot checks.

**Q10. How do guardrails differ from permissions, and where do you put each?**
- **Permissions** decide *whether an action may execute*: rules, sandbox, approvals. They are enforced in the tool
  layer, deterministically when possible.
- **Guardrails** *validate content*: input checks (jailbreak, PII, off-topic), output checks (policy, schema, safety),
  and tool-argument checks. They run in parallel or as tripwires.
- **Placement:**
  - cheap deterministic checks inline;
  - model-based guardrails in parallel with the main call, aborting on trip (OpenAI SDK pattern);
  - irreversible actions behind both a permission gate *and* a human.

**Q11. What's DSPy's value proposition and when is it overkill?**
- **The value:** you treat prompts as learnable parameters of a program. Given a metric and examples, optimizers
  (MIPROv2, GEPA) search over instructions and demos, so you can swap models and recompile instead of re-prompting.
- **It's great for:** multi-stage pipelines (retrieve→reason→answer), classifiers, and judges.
- **It's overkill for:** a single prompt with no metric; open-ended agents whose quality is hard to score per call;
  early prototyping.
- **Use GEPA** when rollouts are expensive. It is reflective and sample-efficient.

**Q12. How do you observe a multi-agent system in production?**
- **Distributed tracing:** one trace per user request, spans per agent, LLM call, tool and handoff, with trace context
  propagated across process and protocol boundaries (OTel; MCP `_meta.traceparent`; A2A headers).
- **Log** prompts and responses with redaction, token and cost per span, cache hit rates, and decisions (routing,
  guardrail trips).
- **Sample full trajectories** for offline evals.
- **Dashboards:** success rate, cost per success, p95 latency, loop/stuck rate, HITL rate, guardrail trip rate.
- Monitor **patterns**, not contents, where privacy requires (Anthropic's research system did this).

---

## Hands-on

1. **Same agent, four frameworks (2 days).** Implement "triage → specialist → tool → answer" with:
   - (a) a raw loop;
   - (b) the OpenAI Agents SDK with handoffs and an input guardrail;
   - (c) LangGraph with a checkpointer and an `interrupt()` before the tool;
   - (d) Pydantic AI with a typed `output_type`.

   Compare lines of code, trace quality, and how HITL feels.
2. **Durability drill (1 day).**
   - Wrap a 10-step tool-using loop in Temporal: LLM calls and tools as activities, approval as a signal.
   - Kill the worker mid-run, restart, and confirm no duplicate tool side effects and no re-sampled LLM calls.
   - Repeat with LangGraph + `SqliteSaver` and note where idempotency must be manual.
3. **MCP 2026 server (half day).**
   - Write a stateless MCP server (`server/discover`; tools with a server-minted handle argument for "session" state).
   - Implement an `input_required` multi-round-trip for a confirmation.
   - Deploy two replicas behind a load balancer and verify any replica can serve.
4. **A2A pair (half day).** Two agents in separate processes: a "planner" that discovers a "researcher" via its Agent
   Card, sends a Task, handles `input-required`, and receives an artifact via SSE. Add a push-notification webhook
   for long tasks.
5. **AG-UI frontend (half day).** Stream `TEXT_MESSAGE_*`, `TOOL_CALL_*` and `STATE_DELTA` events from your LangGraph
   agent to a minimal web page that renders a live todo list (shared state) and an approve/reject button
   (interrupt).
6. **Multi-agent ablation (1 day).**
   - Take 15 research questions. Compare a single agent with budget B; a single agent with budget 3B; and a lead + 3
     workers with total budget 3B.
   - Measure rubric score, cost and wall time.
   - Check whether "more tokens" explains most of the gain, as Anthropic found.
7. **DSPy/GEPA on a judge (half day).** Build an LLM-as-judge for "did the agent's final answer cite evidence
   correctly?". Hand-label 60 examples, optimize with GEPA, and report judge–human agreement before and after.

---

## Sources

- Anthropic:
  - "Building effective agents" (Dec 2024) https://www.anthropic.com/engineering/building-effective-agents
  - "How we built our multi-agent research system" (Jun 2025) https://www.anthropic.com/engineering/multi-agent-research-system
  - "Effective context engineering for AI agents" https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents
  - "Code execution with MCP" https://www.anthropic.com/engineering/code-execution-with-mcp
- Cognition:
  - "Don't Build Multi-Agents" (Jun 2025) https://cognition.com/blog/dont-build-multi-agents
  - "Multi-Agents: What's Actually Working" (Apr 2026) https://cognition.com/blog/multi-agents-working
- LangGraph:
  - v1 release notes https://docs.langchain.com/oss/python/releases/langgraph-v1
  - persistence https://docs.langchain.com/oss/python/langgraph/persistence
  - durable execution https://docs.langchain.com/oss/python/langgraph/durable-execution
  - LangChain v1 / create_agent https://docs.langchain.com/oss/python/releases/langchain-v1
- OpenAI Agents SDK: https://openai.github.io/openai-agents-python/ ; "The next evolution of the Agents SDK" (Apr 2026) https://openai.com/index/the-next-evolution-of-the-agents-sdk/
- Temporal × OpenAI Agents SDK: https://docs.temporal.io/develop/python/integrations/openai-agents ; https://temporal.io/blog/announcing-openai-agents-sdk-integration
- Claude Agent SDK: https://code.claude.com/docs/en/agent-sdk/overview
- Microsoft Agent Framework 1.0: https://devblogs.microsoft.com/agent-framework/microsoft-agent-framework-version-1-0/ ; AutoGen repo (maintenance notice) https://github.com/microsoft/autogen ; Magentic-One https://arxiv.org/abs/2411.04468
- AG2: https://github.com/ag2ai/ag2
- CrewAI: https://docs.crewai.com
- Pydantic AI: https://ai.pydantic.dev
- DSPy: https://dspy.ai ; GEPA https://arxiv.org/abs/2507.19457 ; MIPRO https://arxiv.org/abs/2406.11695
- MCP:
  - 2026-07-28 changelog https://modelcontextprotocol.io/specification/2026-07-28/changelog
  - MCP blog https://blog.modelcontextprotocol.io/posts/2026-07-28/
- A2A: Linux Foundation press (1-year / v1.0) https://www.linuxfoundation.org/press/a2a-protocol-surpasses-150-organizations-lands-in-major-cloud-platforms-and-sees-enterprise-production-use-in-first-year ; Google OSS blog https://opensource.googleblog.com/2026/04/a-year-of-open-collaboration-celebrating-the-anniversary-of-a2a.html ; spec https://a2a-protocol.org
- AG-UI: https://github.com/ag-ui-protocol/ag-ui ; docs https://docs.ag-ui.com
- ACP: https://agentclientprotocol.com
- MAST failure taxonomy: Cemri et al. 2025 https://arxiv.org/abs/2503.13657
- Prompt caching pricing (Anthropic): https://platform.claude.com/docs/en/build-with-claude/prompt-caching

**Unverified or soft claims:**
- the LangGraph durability-mode names (from memory of the docs; the fetched page didn't show them);
- the OpenAI sandbox partner list;
- the AG-UI integration list;
- AG2's 2026 status;
- the A2A v1.0 Agent Card field changes (from a third-party SDK changelog);
- the Pydantic AI durable backends (not re-verified today).
