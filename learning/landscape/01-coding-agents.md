# 01 — Coding Agents: A Comparative Teardown

> Snapshot: 2026-12-14. Repos were shallow-cloned and read at the commits listed in
> [Verification log](#verification-log). Where a claim comes from docs or press rather than source, it says so.
> Closed-source products (Claude Code, Cursor, Windsurf/Devin) are described from official docs and engineering
> posts only. Nothing here is guessed from a minified bundle.

---

## TL;DR

- **Every coding agent runs the same loop:** `model → tool calls → observations → model`, until the model
  answers with no tool call or a budget runs out. They differ in **six design choices**: (1) where the loop runs
  (in-process, client/server, or remote sandbox), (2) the **action space** (bash only, typed tools, or code-as-action),
  (3) the **edit format** (whole file, search/replace, unified diff, `apply_patch` envelope, or LLM-repaired edits),
  (4) the **context strategy** (repo map, grep-on-demand, embeddings, sub-agent isolation, compaction),
  (5) **safety** (permission rules, OS sandbox, container, classifier/LLM reviewer), and
  (6) **extensibility** (MCP, hooks, skills, plugins, custom agents).
- **Things that changed in 2026 and that interviewers will probe:**
  - **opencode v2** is a long-lived background service in TypeScript/Effect. It has its own `@opencode/ai` provider
    layer, OpenTUI/Solid TUI clients, an experimental Rust native client, and "Code Mode". The repo is now
    `anomalyco/opencode`. The old Go/Bubble Tea TUI is gone.
  - **Roo Code shut down on 2026-05-15.** Its README says so.
  - **OpenHands** split in two. `OpenHands/OpenHands` is now the "Agent Canvas" frontend, which can also drive
    Claude Code, Codex, Gemini and others over ACP. The agent itself lives in `OpenHands/software-agent-sdk`.
  - **Cline** was rebuilt as a layered SDK (`@cline/shared → llms → agents → core`) with a hub daemon.
  - **goose** moved to the Linux Foundation's Agentic AI Foundation (`aaif-goose/goose`).
- **The convergences matter more than the differences:**
  - `apply_patch`-style edits for GPT-family models. opencode hides `edit`/`write` for GPT-5+ and exposes `patch`,
    and Cline ships `apply_patch`.
  - `AGENTS.md` as the cross-tool instruction file. opencode falls back to `CLAUDE.md`.
  - Read-only "explore"/"plan" sub-agents for context isolation.
  - Git-backed checkpoints: Cline and Gemini CLI use a shadow index/repo, and opencode has snapshots.
  - Allow/ask/deny permission rules with path wildcards.
  - **Code-as-action**: Codex code-mode, opencode Code Mode, browser-use 1.0's REPL, Anthropic's "code execution with
    MCP", and OpenAI's computer-use docs that now recommend code execution.
- **Codex's distinguishing bets** (study anchor in `codex-rs/`):
  - OS-level sandboxing as the *primary* safety boundary: Seatbelt on macOS, bubblewrap + seccomp on Linux, and a
    Windows sandbox.
  - An LLM "guardian" reviewer for approvals.
  - A Rust core with an app-server JSON-RPC protocol shared by the TUI, the IDE and the cloud.
  - Server-side ("remote") compaction.
  - A first-class `apply_patch` grammar that the models are trained on.

---

## 0. The shared mental model

```mermaid
flowchart LR
    U[User / CI / IDE] -->|prompt| H[Harness]
    subgraph H[Harness]
      direction TB
      CB[Context builder<br/>system + AGENTS.md + env + history] --> M[Model call<br/>streaming]
      M -->|text only| Done[Final answer]
      M -->|tool_calls| P{Permission /<br/>policy gate}
      P -->|deny| Obs
      P -->|ask| HU[Human approval]
      HU --> X
      P -->|allow| X[Executor<br/>sandbox / container]
      X --> Obs[Observation<br/>truncated, formatted]
      Obs --> CM[Context manager<br/>compaction, pruning]
      CM --> CB
    end
```

**Axes used throughout this doc:**

| Axis | Spectrum |
|---|---|
| Process topology | single process (Aider, mini-swe-agent) → client/server (opencode, Codex app-server, Cline hub) → remote runtime (OpenHands agent-server, Devin, Cursor background agents) |
| Action space | bash-only (mini-swe-agent) → small typed toolset (Claude Code, Codex) → large typed toolset + MCP (Cline, Gemini CLI) → code-as-action (Code Mode, browser-use REPL) |
| Edit format | whole file → SEARCH/REPLACE → unified diff → `apply_patch` envelope → str_replace with fuzzy/LLM repair |
| Context | user-curated files (Aider `/add`) → repo map (Aider) → agentic grep/glob (Claude Code, Codex) → embeddings index (Cursor) → sub-agent isolation + compaction (everyone in 2026) |
| Safety | prompt-the-user → rules (allow/ask/deny) → OS sandbox (Codex, Claude Code, Gemini CLI) → container/VM (OpenHands, SWE-agent, cloud agents) → model-based reviewer (Codex guardian, Claude Code auto mode, goose SmartApprove, OpenHands LLM security analyzer) |

---

## 1. opencode (anomalyco/opencode, formerly sst/opencode)

### 1.1 History (important for "tell me about opencode" questions)

- **2025 (v0.x):** a TypeScript server running on Bun (Hono HTTP + SSE), with a separate **Go TUI** built on Bubble
  Tea that talked to it over HTTP. Providers came through the Vercel AI SDK plus the `models.dev` catalog. There was an
  LSP client to feed diagnostics back after edits. Kujtim Hoxha's original Go "opencode" project is a different
  codebase, which became Charm's `crush`. Interviewers sometimes confuse the two.
- **Late 2025 (v1.x):** the Go TUI was replaced by **OpenTUI** (a Zig core with TS bindings) and SolidJS.
- **2026 (v2.x):** a large refactor onto **Effect**, landed as many narrow Schema-migration commits rather than one
  big rewrite. opencode now runs as a **background service** that the TUI, web, desktop ("Rune", Rust/WebGPU) and
  native Rust CLI all attach to, so sessions are shared across them. The current monorepo is at v2.5.1.
- **Verification:** the history is from press and the changelog. The v2 structure is from source.

### 1.2 Architecture (v2, verified in source)

```mermaid
flowchart TB
  subgraph Clients
    TUI["packages/tui<br/>OpenTUI + Solid"]
    RS["packages/cli-rs<br/>Rust native client (not shipped)"]
    DESK["packages/desktop<br/>Rune desktop/web"]
    SDK["packages/sdk / client<br/>JS + Effect clients"]
  end
  subgraph Service["Background service (opencode service)"]
    SRV["packages/server<br/>HttpApi, event-feed, auth, pairing"]
    CORE["packages/core<br/>Session runner, Tool, Agent, Permission,<br/>Provider, MCP, Skill, Snapshot, CodeMode"]
    AI["packages/ai (+ ai-rs mirror)<br/>schema-first provider layer"]
  end
  TUI & RS & DESK & SDK -->|HTTP + event stream| SRV --> CORE --> AI --> LLM[(Providers via models.dev)]
  CORE --> FS[(Workspace / shell / PTY)]
  CORE --> DB[(SQLite via drizzle)]
```

- **Layering is explicit in `AGENTS.md`:** "Schema → Core and Protocol → Server; Client may depend on Schema and
  Protocol but never Core or Server."
- **Provider abstraction:**
  - `packages/ai` (`@opencode/ai`) is their own Effect-based, schema-first API covering text, images, embeddings,
    speech and more. A Rust mirror, `packages/ai-rs`, "must be kept in sync".
  - `core/src/aisdk*.ts` still bridges to the Vercel AI SDK provider packages, and `provider-packages.generated.ts`
    lists them.
  - The model catalog comes from `models.dev` (`core/src/models-dev*`).

### 1.3 The loop

- `core/src/session/runner/index.ts` defines a **drain**: "Drains eligible durable work". Each drain picks up from a
  `Position` (`Fresh | Continue{step} | BetweenTurns`).
- An **inbox** distinguishes three kinds of input:
  - *steer*: a mid-turn user nudge, absorbed at the next step boundary;
  - *control*;
  - *queued prompts* for the next turn.
- History is **durably recorded** before execution, so a client crash or a reconnecting client does not lose the turn.
  This is the "agent as a service" design that Codex's app-server also moves toward.
- Steps run in `runner/step.ts`; `runner/retry.ts` and `model-retry.ts` handle provider retries.
- `session/compaction.ts` starts a **background summary as the context nears the threshold**, so automatic
  compaction can swap it in without blocking. It also handles `overflow`, which fires when the provider rejects the
  prompt as too long.

### 1.4 Tools and edit strategy

- **Built-ins** live in `core/src/tool/plugin/`: `read, write, edit, patch, glob, grep, shell, webfetch, websearch,
  todo, question, subagent, skill, wait, cancel, cd, session-search, image-generate, …`.
- **Per-model edit tool selection** (`core/src/tool/model-policy.ts`, verified): *"GPT-5+ edits with patch; every
  other model edits with edit and write."* `patch.txt` is the same `*** Begin Patch / *** Update File:` envelope that
  Codex uses. This is a concrete example of **tool format following model training**.
- **The `edit` tool** takes `oldString` / `newString` / `replaceAll`. When `replaceAll` is false, `oldString` must
  match exactly once.
- **LSP diagnostics after edit:** v0/v1 had them. In v2 there is a `// TODO: Add LSP notification and diagnostics
  after LSP runtime exists` in `tool/plugin/edit.ts`, so **LSP is not yet ported to the v2 core**. This is a good
  "what did you notice reading the source?" detail.
- **Code Mode** (`core/src/codemode/`, flag `full_codemode`): tools can be exposed to a JS runtime instead of the
  native tool list. Tool registrations carry `codemode: true` by default. In full Code Mode, `glob`, `grep` and
  `webfetch` are hidden because "Code Mode programs search and fetch through shell and their `fetch` global".

### 1.5 Agents, permissions, sandbox

- **Built-in agents** are defined in `core/src/plugin/agent.ts` and `plugin/plan.ts`:
  - `build` (default, primary)
  - `plan` (primary; edits denied except under `~/.opencode/plan/*`)
  - `general` (subagent)
  - `explore` (subagent with a **deny-all-then-allowlist** permission set; `.env` reads are `ask`, and nested
    `subagent` calls are denied)
  - hidden `compaction`, `title` and `summary` agents
- **Permissions are rules** `{action, resource(glob), effect: allow|ask|deny}`, evaluated in
  `core/src/permission/policy.ts`. Path-case sensitivity is handled per OS. Tool **visibility** is separate from
  execution **authorization**: `tool/AGENTS.md` says *"Tool filtering is catalog visibility, not execution
  authorization."*
- **No OS sandbox by default.** Safety comes from permission rules and approval prompts. Remote "workspaces" and
  machines provide isolation when configured.

### 1.6 Extensibility, what's clever, key files

- **Extensibility:**
  - plugins (`packages/plugin`, scoped Effect layers that transform registries);
  - MCP (`core/src/mcp`), with one stable transform so that refreshing MCP tools keeps plugin override precedence;
  - skills;
  - custom agents and commands;
  - `AGENTS.md` / `CLAUDE.md` instruction discovery (`core/src/instruction-discovery.ts`).
- **What's clever:**
  - (1) A **registry rebuilt by replaying transforms**. Disposing a plugin reveals the definition it overrode.
  - (2) **Per-request tool snapshots**: "Each model request captures the effective definitions and executors it
    advertises".
  - (3) **Steering vs queuing semantics** for mid-turn user input.
  - (4) Edit-tool choice driven by model family.
- **Key files:**
  - `packages/core/src/session/runner/{index,step,llm,retry}.ts`
  - `packages/core/src/session/compaction.ts`
  - `packages/core/src/tool/model-policy.ts`
  - `packages/core/src/tool/patch.txt`
  - `packages/core/src/tool/plugin/edit.ts`
  - `packages/core/src/plugin/agent.ts`
  - `packages/core/src/permission/policy.ts`
  - `packages/core/src/codemode/`
  - `packages/server/src/`
  - `packages/ai/README.md`

---

## 2. Claude Code (Anthropic) and the Claude Agent SDK

> Closed source. Everything below is from the docs at `code.claude.com` as of 2026-12-14.

### 2.1 Architecture

```mermaid
flowchart TB
  subgraph Surfaces
    CLI[Terminal CLI]
    IDE[VS Code / JetBrains ext]
    DESK[Desktop app]
    SDKpy[Agent SDK Python] & SDKts[Agent SDK TypeScript]
  end
  Surfaces --> BIN["Claude Code binary<br/>(SDKs bundle and spawn it)"]
  BIN --> LOOP[Agentic loop]
  LOOP --> TOOLS["Built-ins: Read Edit Write Glob Grep Bash<br/>WebSearch WebFetch ToolSearch Agent Skill<br/>AskUserQuestion TaskCreate/TaskUpdate Monitor"]
  LOOP --> HOOKS[Hooks: 35 events<br/>command/http/mcp_tool/prompt/agent]
  LOOP --> PERM["Permissions: deny→ask→allow rules<br/>+ modes + sandbox + auto-mode classifier"]
  LOOP --> SUB["Subagents (fresh context) / forks / agent teams"]
  LOOP --> MCP[MCP servers<br/>tool search defers schemas]
  LOOP --> MEM["CLAUDE.md, .claude/rules, auto memory,<br/>skills (progressive disclosure), plugins"]
```

### 2.2 The loop (documented in "How the agent loop works")

The documented flow has five steps:

1. Receive the prompt. The SDK emits `SystemMessage{subtype:"init"}`.
2. The model responds, emitting one `AssistantMessage` per content block.
3. Tools execute, and results come back as `UserMessage`.
4. Steps 2–3 repeat until a response contains no tool calls.
5. A `ResultMessage` reports the outcome. Its subtype is one of `success | error_max_turns | error_max_budget_usd |
   error_during_execution | error_max_structured_output_retries`, and it carries cost, usage and `session_id`.

Other documented behaviour:

- **Parallelism:** read-only tools (`Read`, `Glob`, `Grep`, and MCP tools with `readOnlyHint`) run **concurrently**.
  Mutating tools (`Edit`, `Write`, `Bash`) run sequentially. Custom tools are sequential unless they are annotated
  `readOnlyHint`.
- **Budgets:** `maxTurns` and `maxBudgetUsd`. Subagent spend counts toward the budget.
- **Compaction:** auto-compaction near the window emits `compact_boundary`. The docs recommend putting persistent
  rules in CLAUDE.md, "because CLAUDE.md content is re-injected on every request".
- **Prompt caching:** static content (system prompt, tool defs, CLAUDE.md) is cached automatically. MCP tool schemas
  are **deferred behind `ToolSearch`** by default to save context.

### 2.3 Tools and edit strategy

- **Edit** is exact-string replacement (`old_string`, `new_string`, `replace_all`). The match must be unique unless
  `replace_all` is set. The harness requires that the file was `Read` first in the session, which prevents blind
  edits and stale-content races.
- **Write** creates a whole file. **Bash** is a persistent shell.
- **`Agent`** (formerly `Task`) spawns sub-agents.
- **`TaskCreate` / `TaskUpdate`** replaced the older `TodoWrite`. The todo list acts as a planning scaffold that stays
  visible to the user.

### 2.4 Sub-agents, skills, hooks, permissions

- **Sub-agents:** Markdown files with YAML frontmatter in `.claude/agents/` or `~/.claude/agents/`, plus plugin,
  managed and `--agents` sources.
  - Fields: `name, description, tools, disallowedTools, model, permissionMode, maxTurns, skills, mcpServers, hooks,
    memory, background, isolation: worktree, effort, …`.
  - Each sub-agent gets a **fresh context window**. Only its final message returns to the parent.
  - Built-ins are `Explore` and `Plan` (read-only, skip CLAUDE.md and git status), `general-purpose`, and others.
  - Nesting is allowed up to 3 levels (`CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`).
  - A **fork** inherits the parent conversation instead of starting fresh.
  - **Agent teams** coordinate multiple sessions.
- **Skills:** folders containing `SKILL.md`. Only the name and description sit in context; the body loads when the
  skill is invoked (**progressive disclosure**). Skills can bundle scripts.
- **Hooks:** 35 events, including `SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse,
  PostToolBatch, SubagentStart/Stop, Stop, PreCompact/PostCompact, InstructionsLoaded, FileChanged, WorktreeCreate,
  Elicitation, SessionEnd`.
  - Handler types: `command | http | mcp_tool | prompt | agent`.
  - Exit code `2` = block, with stderr fed back as the reason. Exit `0` plus JSON allows structured decisions such as
    `permissionDecision: deny` or `updatedInput`.
  - **Hooks cannot override deny/ask rules.**
- **Permissions:**
  - Rules are evaluated **deny → ask → allow**, first match wins. Specificity does not change that order, so
    `Bash(aws *)` deny beats `Bash(aws s3 ls)` allow.
  - Modes: `default (Manual) | acceptEdits | plan | auto | dontAsk | bypassPermissions`.
  - `auto` uses a **background classifier** that reviews shell and network actions against the user's request.
  - **Sandboxing** (bubblewrap on Linux, Seatbelt on macOS) covers Bash and its children. The docs explicitly say it
    "isn't a security boundary".
  - `sandbox.autoAllowBashIfSandboxed` replaces the prompt with the sandbox.
  - Managed settings sit on top and cannot be overridden.

### 2.5 Agent SDK

- **Packages:** `claude-agent-sdk` (Python) and `@anthropic-ai/claude-agent-sdk` (TS). This was formerly the "Claude
  Code SDK".
- The SDK **bundles and spawns the Claude Code binary**: "Build production AI agents with Claude Code as a library".
- **Entry points:** `query()` (single-shot or streaming input) and `ClaudeSDKClient` (Python, multi-turn).
- **Options:** `allowedTools`, `disallowedTools`, `permissionMode`, `canUseTool` callback, `settingSources` (to load
  `.claude/`), `hooks`, `agents`, `mcpServers` (including in-process SDK MCP servers), `maxTurns`, `maxBudgetUsd`,
  `effort`, and a `sessionStore` for resuming across hosts.
- **Positioning vs alternatives:** the Client SDK is "you write the loop". **Managed Agents** is Anthropic-hosted:
  the loop and sandbox run in Anthropic's cloud or in a self-hosted sandbox.

### 2.6 What's clever

- (1) **Deferred tool schemas.** `ToolSearch` keeps MCP-heavy setups from blowing the context and the cache.
- (2) **Read-before-edit invariant.**
- (3) **Hook-as-policy-engine:**
  - anything can become a deterministic guardrail, e.g. "run the formatter after every Edit" or "block `rm -rf`";
  - `prompt` and `agent` hooks let a small model judge, e.g. a Stop hook that verifies tests ran.
- (4) **Sub-agent context isolation as the default way to scale.** Explore returns conclusions, not file dumps.
- (5) The **deny-first** permission algebra is easy to reason about.

---

## 3. Aider (Aider-AI/aider)

> Last commit in the clone: 2026-05-22. Development has slowed, but the ideas are canonical.

### 3.1 Architecture

```mermaid
flowchart LR
  IO[InputOutput<br/>prompt_toolkit] --> C[Coder<br/>base_coder.py]
  C --> RM[RepoMap<br/>tree-sitter tags + PageRank]
  C --> LLM[litellm]
  LLM --> PARSE[edit-format parser<br/>editblock / udiff / whole / patch]
  PARSE --> APPLY[apply + fuzzy match]
  APPLY --> GIT[auto-commit<br/>repo.py]
  APPLY --> LINT[linter.py / test cmd]
  LINT -->|errors| C
```

### 3.2 The loop

- It is a **chat loop, not a tool loop**. The model returns prose plus edit blocks, which Aider parses and applies.
  There are no function calls in the classic formats.
- After applying, Aider optionally runs **auto-lint** and **auto-test** and feeds failures back as the next user
  message, up to a reflection limit.
- Every applied edit is **auto-committed** to git, so `/undo` is just `git reset`.

### 3.3 Repo map (the famous part). Verified in `aider/repomap.py`

1. **Extract tags** per file with tree-sitter queries (`aider/queries/`). A tag is either a definition (`def`) or a
   reference (`ref`) to an identifier.
2. **Build a directed graph.** There is an edge `referencer_file → definer_file` for each identifier. The weight is
   `mul * sqrt(num_refs)`, where `mul` is computed like this:
   - `×10` if the identifier is mentioned in the chat;
   - `×10` if it is a long (≥8 chars) snake, kebab or camel name, i.e. a specific identifier;
   - `×0.1` if it starts with `_` (private);
   - `×0.1` if it is defined in more than 5 files (generic names);
   - `×50` if the referencer is a file already in the chat.
3. **Personalized PageRank** (`nx.pagerank(G, personalization=…)`). Personalization mass goes to chat files and to
   files mentioned by name.
4. **Distribute** each node's rank across its out-edges to rank `(file, ident)` definitions.
5. **Binary-search** how many ranked tags fit in `--map-tokens` (default 1k). When no files are in the chat, the
   budget is multiplied by `map_mul_no_files=8`. The output is the elided signatures of the top definitions.
6. **Cache** tags by mtime and the map by a key built from (chat files, other files, budget, mentions).

The interview point: the repo map is a **cheap, deterministic, query-conditioned summary of the codebase's call
graph**. It gives the model "where things are" without embeddings and without spending tool calls.

### 3.4 Edit formats (`aider/coders/`)

| Format | Shape | Notes |
|---|---|---|
| `whole` | full file in a fence | robust, token-expensive; for weak models and small files |
| `diff` (editblock) | `<<<<<<< SEARCH … ======= … >>>>>>> REPLACE` | default for strong models |
| `diff-fenced` | same, filename inside fence | for models (Gemini) that mangle the filename line |
| `udiff` | unified diff without line numbers | introduced to cure GPT-4 Turbo "lazy coding" |
| `patch` | `apply_patch`-like envelope (`patch_coder.py`) | for OpenAI models trained on it |
| `editor-diff` / `editor-whole` | simplified prompts for the editor model | used by architect mode |

**Fuzzy application** (`editblock_coder.py`, `search_replace.py`) tries these in order:

- an exact match;
- a whitespace-insensitive match;
- `...` elision handling (`try_dotdotdots`);
- a **SequenceMatcher similarity ≥ 0.8** chunk replace;
- `diff_match_patch` with tuned thresholds.

On failure, Aider sends the model a precise error showing the closest matching lines. That error message is part of
the ACI.

### 3.5 Architect / editor split (`architect_coder.py`, verified)

- The **architect** model (a reasoning model) describes the change in prose.
- An **editor** coder is then created with `main_model = editor_model`, `edit_format = editor_edit_format`,
  `map_tokens = 0`, and empty history. It receives the architect's text and emits the edit blocks.
- The point is to **separate reasoning from formatting**. Reasoning models are often bad at strict edit syntax, and
  cheap models are good at it.

### 3.6 Safety, extensibility, clever, files

- **Safety:** no sandbox. Shell commands the model suggests need confirmation, and git is the undo mechanism.
- **Extensibility:** model settings YAML, `--read` conventions files, and watch mode (`watch.py`: `# AI!` comments in
  your editor trigger edits).
- **Clever:**
  - the repo map;
  - publishing an **edit-format leaderboard per model**, which treats the format as a tunable hyperparameter;
  - architect/editor;
  - commit-per-edit.
- **Files:**
  - `aider/repomap.py`
  - `aider/coders/base_coder.py`
  - `aider/coders/editblock_coder.py`
  - `aider/coders/search_replace.py`
  - `aider/coders/architect_coder.py`
  - `aider/coders/udiff_coder.py`
  - `aider/coders/patch_coder.py`
  - `aider/queries/`

---

## 4. OpenHands (OpenHands/software-agent-sdk + OpenHands/OpenHands "Agent Canvas")

### 4.1 Architecture (2026)

```mermaid
flowchart TB
  CANVAS["OpenHands/OpenHands<br/>Agent Canvas (React) — UI, backends, automations"] -->|REST/WS via @openhands/typescript-client| AS
  CANVAS -.ACP.-> OTHER[Claude Code / Codex / Gemini CLI / opencode]
  subgraph SDK["OpenHands/software-agent-sdk"]
    AS["openhands-agent-server<br/>REST + WebSocket"]
    SDKCORE["openhands-sdk<br/>Agent, Conversation, Event, LLM,<br/>Condenser, Security, Skills, MCP"]
    TOOLS["openhands-tools<br/>terminal, file_editor, apply_patch,<br/>browser_use, task_tracker, delegate, grep, glob"]
    WS["openhands-workspace<br/>docker / apptainer / remote_api / cloud"]
  end
  AS --> SDKCORE --> TOOLS --> WS
```

### 4.2 Event-sourced loop

- A `Conversation` owns a **state containing an append-only event log**. Event types include actions,
  observations, messages, condensation, `hook_execution`, security, and errors.
- `Agent.step()` (`openhands-sdk/openhands/sdk/agent/agent.py`) does the following:
  1. builds a `View` of events, which the condenser may have shortened;
  2. calls the LLM;
  3. turns tool calls into `ActionEvent`s;
  4. runs the security analyzer and confirmation policy;
  5. executes, possibly through `parallel_executor.py`;
  6. appends `ObservationEvent`s.
- Because state is an event log, **resume, replay, remote execution and UI streaming all come from the same
  design**. It is the same idea as Temporal or LangGraph checkpoints, applied to an agent trajectory.

### 4.3 CodeAct heritage

- The original OpenHands (OpenDevin) agent was **CodeActAgent** (Wang et al., 2024, "Executable Code Actions Elicit
  Better LLM Agents").
- Instead of N JSON tools, the model writes **bash or Python code as its action**, run in a Jupyter/IPython kernel and
  shell inside a Docker "runtime".
- Today's SDK uses typed tools for the main loop, but the CodeAct idea survives in the terminal tool and in the
  broader industry move to code-as-action.

### 4.4 Runtime / sandbox

- **Workspaces** come in several kinds: `LocalWorkspace`, Docker, Apptainer, remote API, and cloud. The agent-server
  runs **inside** the sandbox, and the client talks to it over HTTP/WS.
- Isolation is **container-level** rather than syscall-level. This is the opposite trade-off from Codex.
- **Security** (`openhands-sdk/openhands/sdk/security/`) works in layers:
  - an `LLMSecurityAnalyzer` labels each action's risk (LOW/MEDIUM/HIGH);
  - `confirmation_policy.py` decides whether to pause for the user;
  - a `shell_parser.py` / `_shell_ast.py` provides deterministic checks;
  - ensemble and defense-in-depth analyzers combine the signals.

### 4.5 Context, robustness, clever, files

- **Condensers:** `LLMSummarizingCondenser`, `PipelineCondenser` and `NoOpCondenser`. The agent can also *request*
  condensation itself.
- **Stuck detector** (`conversation/stuck_detector.py`) detects:
  - repeated identical action→observation pairs;
  - repeated action→error pairs;
  - agent monologue;
  - alternating A/B patterns.
- **Clever:**
  - the event-sourced state;
  - the server-in-sandbox topology;
  - a stuck detector as a first-class component;
  - Canvas being **agent-agnostic via ACP**, which signals that the harness is becoming a commodity and that the
    "control plane" is the product.
- **Files:**
  - `openhands-sdk/openhands/sdk/agent/agent.py`
  - `openhands-sdk/openhands/sdk/conversation/{state,event_store,stuck_detector}.py`
  - `openhands-sdk/openhands/sdk/context/condenser/`
  - `openhands-sdk/openhands/sdk/security/`
  - `openhands-tools/openhands/tools/`
  - `openhands-workspace/openhands/workspace/`
  - Tech report: arXiv 2511.03690.

---

## 5. SWE-agent and mini-swe-agent (Princeton/Stanford)

### 5.1 SWE-agent: the Agent-Computer Interface (ACI)

The paper (Yang et al., NeurIPS 2024) argues that **LM agents are a new kind of end user and need interfaces
designed for them**, the way humans need IDEs. Its concrete ACI decisions, visible in `tools/`:

- **A windowed file viewer** (`tools/windowed`): `open`, `goto`, `scroll_up` and `scroll_down` show about 100 lines
  with line numbers. Showing the whole file overwhelms the model; showing too little causes thrashing.
- **Search tools** with summarized output: `find_file`, `search_dir` and `search_file` return a list of matching
  files, not every match, and cap the number of results.
- **Edit with a lint guardrail** (`tools/windowed_edit_linting`): an edit that introduces a syntax error is
  **rejected**, and the model sees the error plus before/after. This was one of the biggest single gains in the
  paper's ablations.
- **Explicit empty-output messages**, such as "Your command ran successfully and did not produce any output", so
  the model does not misread silence.
- **`edit_anthropic`**: a `str_replace_editor` tool compatible with Anthropic's text-editor tool.
- **History processors** (`sweagent/agent/history_processors.py`):
  - `LastNObservations` collapses old observations to "Old output omitted";
  - `CacheControlHistoryProcessor` places Anthropic cache breakpoints.
  - This is context engineering done as code.
- **Execution** happens inside Docker through SWE-ReX.

### 5.2 mini-swe-agent: the minimal baseline

- `src/minisweagent/agents/default.py` is about 190 lines (verified). It is the best "write an agent in an
  interview" reference.
- **The action space is bash only.** It uses no tool-calling API in its text-based configs and supports both
  text-based and tool-call variants.
- **Each action runs in a fresh `subprocess`.** `environments/local.py` uses Popen with process-group kill on timeout.
  There is no persistent shell session, which makes swapping local, docker or singularity environments trivial and
  removes a whole class of state bugs.
- **The history is linear**: messages are appended and never rewritten. That is great for **fine-tuning data** and
  for **prompt caching**.
- **Limits:** `step_limit`, `cost_limit`, `wall_time_limit_seconds`, and `max_consecutive_format_errors`.
- **Termination:** the model prints `echo COMPLETE_TASK_AND_SUBMIT_FINAL_OUTPUT`.
- **The README claim** is ">74% on SWE-bench Verified" with a strong model. That is self-reported. Note that OpenAI
  stopped reporting SWE-bench Verified in Feb 2026, citing contamination.

```mermaid
sequenceDiagram
  participant A as DefaultAgent.run
  participant M as Model
  participant E as Environment (subprocess/docker)
  A->>M: [system, instance]
  loop until role=="exit"
    A->>A: check step/cost/time limits
    M-->>A: message with actions (bash)
    A->>E: execute(action) (fresh process)
    E-->>A: {output, returncode}
    A->>A: append observation (FormatError → retry msg)
  end
```

**Clever:** it shows how much of the "harness magic" is unnecessary with a strong model. That makes it the right
control condition in an ablation.

---

## 6. Cline (and Roo Code, RIP)

### 6.1 Status

- **Cline** (`cline/cline`) is now a Bun monorepo with these parts:
  - `apps/vscode` (the extension, package `claude-dev`);
  - `apps/cli`;
  - `apps/cline-hub`;
  - `sdk/packages/{shared,llms,agents,core,sdk}`.
- **Roo Code** started as a Cline fork and added custom modes such as Architect, Code, Ask and Debug, plus an
  orchestrator ("Boomerang") mode. **The Roo Code extension, Cloud and Router were shut down on 2026-05-15.** The
  company pivoted to a cloud agent called "Roomote". The community continues as **Zoo Code**, and **Kilo Code** is
  another fork.

### 6.2 Architecture (from `sdk/ARCHITECTURE.md`)

```mermaid
flowchart LR
  shared["@cline/shared<br/>types, hooks contracts, prompts"] 
  llms["@cline/llms<br/>providers, model catalogs (AI SDK)"] --> shared
  agents["@cline/agents<br/>stateless loop, tool orchestration,<br/>hooks/extension execution"] --> llms
  core["@cline/core<br/>sessions, storage, plugins, compaction,<br/>hub daemon, cloud sessions"] --> agents
  apps["VS Code ext / CLI / desktop (Tauri)"] --> core
```

- The agent loop in `@cline/agents` is **stateless**. Persistence, config and host lifecycle sit in `@cline/core`.
  This is the same separation Codex has between `core` and `app-server`.
- **The hub daemon** is a detached process that owns sessions. The CLI auto-spawns it. Multiple UIs can attach,
  which is the opencode-v2 shape again.

### 6.3 Tools and edits

- **Historically**, Cline used XML-tagged tool calls in plain text, e.g. `<replace_in_file>` with SEARCH/REPLACE
  blocks, `<write_to_file>`, `<execute_command requires_approval=…>`. That worked with any model, even without
  native function calling.
- **Today** the default definitions (`sdk/packages/core/src/extensions/tools/definitions.ts`) are `read_files,
  search_codebase, run_commands, fetch_web_content, apply_patch, editor, skills, ask_question, submit_and_exit`.
- `model-tool-routing.ts` picks variants per model. Same idea as opencode.

### 6.4 Plan/Act, approvals, checkpoints

- **Plan vs Act modes:**
  - `presets.ts` has a `plan` preset, enforced by a **plan-mode command-guard hook**;
  - `command-guard.ts` parses shell commands to block mutations while planning.
- **Approvals:** per-tool auto-approve settings, with commands flagged by the model as `requires_approval`. There is
  no OS sandbox.
- **Checkpoints** (`sdk/packages/core/src/hooks/checkpoint-hooks.ts`, verified):
  - Each turn is snapshotted with git into a stash whose message is prefixed `cline checkpoint session=`.
  - A **per-session persistent `GIT_INDEX_FILE`** in the Cline data dir lets git's stat cache skip re-hashing
    unchanged untracked files.
  - The result is cheap per-turn snapshots that **never touch the user's branch or index**.
- **Hooks:** `TaskStart, PreToolUse, PostToolUse, …` in `sdk/packages/shared/src/hooks/events.ts`. They run as
  subprocesses, the Claude Code pattern.

**Clever:**

- checkpoint/restore UX ("restore workspace and/or task to this point");
- Plan/Act as a *product* affordance rather than just a prompt;
- the human-in-the-loop diff view inside VS Code.

---

## 7. goose (aaif-goose/goose, originally Block)

### 7.1 Architecture

```mermaid
flowchart TB
  UI["goose CLI / Desktop (Electron) / ACP"] --> AG[crates/goose agents::Agent<br/>state_machine, reply loop]
  AG --> PM[ProviderManager<br/>oi-kit-providers]
  AG --> EM["ExtensionManager<br/>everything is an MCP server"]
  EM --> DEV["platform_extensions/developer<br/>shell, edit, tree"]
  EM --> BUILTIN["goose-mcp: computercontroller,<br/>memory, autovisualiser, peekaboo"]
  EM --> EXT[any external MCP server]
  AG --> PERM["permission/: inspector, judge, store<br/>modes: auto | approve | smart_approve"]
  AG --> RECIPE[recipes, scheduler, subagents, skills]
```

- **"Everything is MCP"** has been the founding design since 2024. Even built-in capabilities are MCP servers
  (`crates/goose-mcp`) or "platform extensions". The agent core is an MCP *client* host.
- **Modes** (`oi-kit-provider-types/src/goose_mode.rs`, verified):
  - `Auto` (default) auto-approves tool calls;
  - `Approve` (formerly `chat`) asks before every call;
  - `SmartApprove` asks only for **sensitive** calls, as judged by `permission_judge.rs`, an LLM-based read-only vs
    write classifier.
- **MOIM, "Turn Context"** (`agents/moim.rs`): before each request goose injects a `<turn-context>` block with the
  time, cwd, a **turn budget**, and extension-provided context. The system prompt tells the model: *"As the budget
  gets low, become more direct: reduce exploration, batch necessary tool calls…"*. This is a neat, explicit
  budget-awareness signal.
- **Other features:**
  - **Recipes**: shareable YAML of prompt, extensions, parameters and sub-recipes;
  - a scheduler;
  - sub-agents (`subagent_execution_tool`);
  - `large_response_handler.rs`, which spills big tool outputs to files;
  - `tool_monitor.rs`, which catches repeated identical calls.
- **Governance:** goose is now an AAIF / Linux Foundation project. Its peers there include MCP and AGENTS.md.
- **Files:**
  - `crates/goose/src/agents/{services.rs,moim.rs,extension_manager/,tool_execution.rs}`
  - `crates/goose/src/permission/`
  - `crates/goose/src/recipe/`
  - `crates/goose-mcp/src/`

---

## 8. Gemini CLI (google-gemini/gemini-cli)

### 8.1 Architecture

```mermaid
flowchart TB
  CLI["packages/cli (Ink/React TUI)"] --> CORE["packages/core"]
  A2A["packages/a2a-server"] --> CORE
  VSC["vscode-ide-companion"] -.IDE context.-> CORE
  CORE --> CHAT[core/geminiChat.ts + turn.ts]
  CORE --> ROUTE["routing/: classifier, numerical classifier,<br/>Gemma classifier, fallback, override"]
  CORE --> SCHED[scheduler + confirmation-bus]
  CORE --> POL["policy/: TOML policy engine<br/>(plan, read-only, write, yolo, sandbox-default)"]
  CORE --> SBX["sandbox/: macOS seatbelt, Linux bwrap"]
  CORE --> TOOLS["tools/: read-file, edit, write, shell, grep, glob,<br/>web-fetch, memoryTool, enter/exit-plan-mode, MCP"]
  CORE --> SVC["services/: loopDetection, gitService (shadow repo),<br/>chatRecording, sessionSummary, worktree"]
  CORE --> AG["agents/: codebase-investigator, generalist,<br/>remote (A2A) subagents"]
```

### 8.2 Notable mechanisms (all verified in `packages/core/src/`)

- **Self-correcting edit** (`tools/edit.ts` → `utils/llm-edit-fixer.ts`): when `old_string` fails to match,
  `FixLLMEditWithInstruction` makes a **secondary LLM call** to repair the edit against the current file content. If
  the file changed externally in the meantime, the repair prompt says so.
  - The trade-off is extra latency and cost per failed edit, in exchange for fewer wasted turns. Compare Aider's
    deterministic fuzzy matching.
- **Model routing** (`routing/strategies/`): a classifier, which can be a small local Gemma, decides per request
  between a Flash-class and a Pro-class model, with fallback and override strategies. This is cost-aware routing
  built into the harness.
- **Loop detection** (`services/loopDetectionService.ts`) uses three detectors:
  - **5** identical consecutive tool calls;
  - **10** repeated content chunks of 50 chars;
  - an **LLM-based loop check** after 30 turns, re-run every 5–10 turns. The interval adapts to the checker's
    confidence, and the check looks at the last 20 turns.
- **Policy engine:** TOML policies (`policy/policies/*.toml`) plus shell-safety parsing (`shell-safety`,
  `shell-substitution`, `git-safety` tests). Plan mode is a policy.
- **Checkpointing** (`services/gitService.ts`): a **shadow git repo** with its own `GIT_CONFIG_SYSTEM`, snapshotted
  before file-modifying tools; `/restore` rolls back.
- **Sandbox:** `sandbox/macos/seatbeltArgsBuilder.ts` and `sandbox/linux/bwrapArgsBuilder.ts`.
- **Memory:** hierarchical `GEMINI.md` files plus `memoryTool`, which writes "facts" to the global GEMINI.md.
- **A2A:** `packages/a2a-server` exposes Gemini CLI as an A2A agent. `agents/remote-*` can call remote A2A agents as
  sub-agents.

---

## 9. IDE agents: Cursor and Windsurf (architecture level)

> Closed source. Sources: Cursor's engineering blog (secure indexing, semantic search) and the Composer 2 tech report
> (arXiv 2603.24477); Cognition posts. Treat specifics as vendor claims.

```mermaid
flowchart LR
  subgraph IDE["VS Code fork (client)"]
    ED[Editor + diff UI] --> CTX[Context gatherer<br/>open files, cursor, lints, @-mentions, rules]
    MT[Merkle tree of file hashes] -->|diff sync| IDX
    TAB[Tab / next-edit model<br/>low latency]
  end
  subgraph Cloud
    IDX[Chunk + embed<br/>cache by chunk hash<br/>vector DB] 
    AGENT[Agent loop<br/>frontier or in-house model]
    APPLY[Apply model<br/>rewrites file from sketch]
    BG[Background/cloud agents<br/>in remote VMs]
  end
  CTX --> AGENT
  AGENT -->|semantic search| IDX
  AGENT -->|grep/read/edit/terminal via client| IDE
  AGENT --> APPLY --> ED
```

- **Two-model editing.** The agent emits a *sketch* edit, with `// ... existing code ...` style elisions, and a fast
  **apply model** (speculative-decoding friendly) produces the full rewritten file or region. This removes
  edit-format fragility. Cursor, Windsurf and Morph's "fast apply" API all use this pattern.
- **Indexing** (Cursor, Jan 2026 post):
  - A **Merkle tree** of file hashes syncs only the changed subtrees.
  - Chunks are syntactic, and embeddings are **cached by chunk content hash**.
  - A team index can be reused via a **simhash** of the Merkle tree, which cut time-to-first-query on large repos
    "from hours to seconds".
  - A custom embedding model is trained for code retrieval. Their A/B test shows semantic search beats grep-only,
    with a modest effect because many requests don't need search.
- **In-house agent models:**
  - Cursor's **Composer** is RL-trained in the harness with the same tools. Composer 2's tech report says it was
    built on Kimi K2.5 as the base.
  - Cognition/Windsurf's **SWE-1.5/1.6** are fast models: about 950 tok/s on Cerebras for SWE-1.5.
  - The lesson is **co-design of model and harness**.
- **Tab / next-edit prediction** is a separate, latency-critical model. It is not agentic, but it is where much of
  the usage is.
- **Background/cloud agents** run in remote VMs and produce PRs. Cognition's 2026 product line merges Windsurf with
  Devin (command center, Devin Desktop). The exact naming is from secondary sources and is unverified.
- **Rules:** `.cursor/rules/*.mdc` with glob-scoped activation, the same idea as Claude Code's `.claude/rules` and
  AGENTS.md.

---

## 10. Cross-cutting comparisons

### 10.1 Edit strategies

```mermaid
flowchart TD
  Q{Model reliably emits<br/>exact text?} -->|yes, trained on format| AP[apply_patch envelope<br/>Codex, opencode GPT, Cline, Aider patch]
  Q -->|yes, general| SR[str_replace / SEARCH-REPLACE<br/>Claude Code, opencode edit, Aider diff]
  Q -->|no / weak model| WF[whole file<br/>Aider whole]
  SR -->|mismatch| FIX{Repair}
  FIX --> FZ[deterministic fuzzy<br/>Aider SequenceMatcher ≥0.8, dmp]
  FIX --> LF[LLM fixer<br/>Gemini CLI FixLLMEdit]
  FIX --> ERR[error back to model<br/>with closest lines]
  Q -->|IDE product| SK[sketch + apply model<br/>Cursor, Windsurf, Morph]
```

| Strategy | Token cost | Failure mode | Mitigation |
|---|---|---|---|
| Whole file | O(file) output | laziness (`# rest unchanged`), slow | small files only; detect elision placeholders (Gemini CLI `omissionPlaceholderDetector.ts`) |
| SEARCH/REPLACE / str_replace | O(change) | non-unique or stale `old` text | require prior Read; uniqueness check; fuzzy or LLM repair |
| Unified diff | O(change) | wrong line numbers and hunk headers | drop line numbers (Aider udiff); flexible hunk matching |
| apply_patch | O(change) + context lines | malformed envelope | train the model on it; strict grammar (`codex-rs/apply-patch`) |
| Sketch + apply model | 2 model calls | apply model hallucination | speculative decoding; diff review UI |

### 10.2 Context strategies

| System | Primary | Secondary | Compaction |
|---|---|---|---|
| Codex | agentic `rg`/read via shell; AGENTS.md | sub-agents; skills; memories | local + **remote (server-side) compaction** (`codex-rs/core/src/compact*.rs`) |
| Claude Code | Glob/Grep/Read | Explore sub-agents; skills; deferred MCP schemas | auto-compact (`compact_boundary`), PreCompact hook |
| opencode | grep/glob/read | explore/general sub-agents; Code Mode | background pre-summarization + overflow recovery |
| Aider | user-curated `/add` + **repo map** | — | chat history summarization |
| OpenHands | terminal + file_editor | delegate sub-agents | condensers (LLM summarizing, pipeline) |
| SWE-agent | windowed viewer + search tools | — | `LastNObservations` |
| Gemini CLI | read-many-files, grep, glob; 1M-token window | codebase-investigator sub-agent | chat compression; session summary |
| Cursor | embeddings index + grep | rules, @-mentions | summarization (closed) |

### 10.3 Safety models

| System | OS sandbox | Rules | Human gate | Model-based reviewer |
|---|---|---|---|---|
| **Codex** | **Seatbelt / bwrap+seccomp / Windows sandbox; network proxy** | execpolicy rules (`codex-rs/execpolicy`) | approval policies | **guardian** reviewer (`codex-rs/core/src/guardian/`) |
| Claude Code | bwrap / Seatbelt for Bash (not a security boundary per docs) | deny→ask→allow | modes | **auto-mode classifier**; `prompt`/`agent` hooks |
| Gemini CLI | Seatbelt / bwrap | TOML policy engine | confirmation bus | loop-check LLM (not safety) |
| opencode | none by default | allow/ask/deny globs | ask | — |
| Cline | none | auto-approve toggles; command guard | per-action approval | — |
| goose | none | permission store | Approve mode | **SmartApprove judge** |
| OpenHands | **container** | shell AST checks | confirmation policy | **LLM security analyzer** (risk levels) |
| SWE-agent / mini | **container** (SWE-ReX / docker) | — | — | — |

---

## 11. The big table: everything vs Codex

| Dimension | **Codex (codex-rs)** | opencode v2 | Claude Code | Aider | OpenHands SDK | mini-swe-agent | Cline | goose | Gemini CLI | Cursor |
|---|---|---|---|---|---|---|---|---|---|---|
| Language | Rust (+TS SDK) | TS/Effect (+Rust client WIP) | closed (TS bundle) | Python | Python | Python | TS (Bun) | Rust (+Electron) | TS (Node) | closed (VS Code fork) |
| Topology | core + **app-server JSON-RPC** for TUI, IDE, cloud; exec-server | **background service** + many clients | binary; SDK spawns it; Managed Agents hosted | single process | agent-server in sandbox + clients | single process | **hub daemon** + clients | CLI/desktop/ACP | single process + A2A server | client + cloud |
| Loop style | streaming Responses API turn loop, parallel tool calls | durable drain with steer/queue inbox | turn loop; parallel read-only tools | chat + parse edits | event-sourced `step()` | ~190-line linear loop | stateless runtime loop | state machine reply loop | turn + scheduler | closed |
| Action space | shell (`unified_exec`), apply_patch, MCP, **code-mode** | typed tools + **Code Mode** | typed tools + MCP (deferred) | edit blocks | typed tools (CodeAct heritage) | **bash only** | typed tools | MCP everywhere | typed tools + MCP | typed tools |
| Edit | **apply_patch** (trained) | patch for GPT-5+, edit/write otherwise | str_replace (Read-first) | whole/diff/udiff/patch + architect | file_editor / apply_patch | sed/heredoc via bash | apply_patch / editor | developer `edit` | edit + **LLM fixer** | sketch + apply model |
| Context | rg/read, AGENTS.md, skills, memories, **remote compaction** | grep/glob, bg compaction | Explore subagents, skills, ToolSearch | **repo map (PageRank)** | condensers | none (linear) | search_codebase, compaction | MOIM turn context, large-response spill | 1M window, compression | **embeddings + Merkle sync** |
| Sub-agents | yes (agent roles, multi-agent, message board) | general, explore | many + forks + teams | architect/editor (2 models) | delegate, child conversations | no | team primitives | subagents, summon | codebase-investigator, A2A remote | background agents |
| Safety core | **OS sandbox + network proxy + execpolicy + guardian** | rules | rules + modes + bwrap/Seatbelt + classifier | git undo | container + LLM risk | container | approvals + command guard | modes + judge | policy + Seatbelt/bwrap | VM for bg agents |
| Undo | git/turn diff tracker | snapshots + revert | checkpoints (rewind) | **auto-commit** | event log | — | **shadow-index stash** checkpoints | — | **shadow git repo** | checkpoints |
| Extensibility | MCP, hooks, skills, plugins, AGENTS.md | plugins, MCP, skills, agents | MCP, hooks(35), skills, plugins, mods, subagents | model configs | MCP, skills, plugins, hooks | config YAML | MCP, hooks, rules, skills | MCP extensions, recipes | MCP, extensions, policies, GEMINI.md | rules, MCP |
| Unique bet | **sandbox-first, trained patch format, Rust, guardian** | agent-as-service, model-specific tools | **hooks + subagents + permission algebra** | repo map, edit-format science | event sourcing, agent-agnostic Canvas | minimalism as baseline | checkpoints UX, Plan/Act | MCP-native, budget-aware turns | routing + loop detection + LLM edit repair | model/harness co-design, index |

---

## Interview questions

**Q1. Walk me through the core loop of a coding agent and where it fails in production.**
The loop is `build context → call model → if tool calls: gate → execute → observe → append → repeat; else return`.
Production failure points:
- **(a) Context overflow.** Fix with truncation of tool outputs, compaction, and sub-agents.
- **(b) Infinite loops.** Repeated identical calls; Gemini CLI uses a threshold of 5, plus an LLM loop check, and
  OpenHands has a stuck detector.
- **(c) Edit misapplication.** Non-unique `old_string`; fix with read-before-edit and fuzzy or LLM repair.
- **(d) Unsafe actions.** Use a sandbox plus rules and a reviewer.
- **(e) Premature termination.** The model claims success without verifying; fix with a Stop hook running tests, or
  explicit verification in the prompt.
- **(f) Provider errors.** Retries with backoff, while keeping the transcript consistent: every tool_use needs a
  tool_result.
- **(g) Cost blowups.** Turn and budget caps, like `maxBudgetUsd` and mini-swe-agent's `cost_limit`.

**Q2. Compare Aider's repo map with Cursor's embeddings index. When would you choose each?**
- **Repo map:** a deterministic, local, zero-infrastructure structural summary from tree-sitter def/ref tags and
  personalized PageRank. It is conditioned on the files in the chat, so it answers "what's related to what I'm
  editing". It is great for navigation in typed code and costs nothing. It is weak for semantic queries like "where
  do we handle retries?" when the names don't match.
- **Embeddings:** they handle semantic, natural-language queries across huge repos. They need indexing infra, a
  sync protocol (Merkle), and privacy design (hash and path obfuscation), and they can go stale.
- **In 2026 most agents default to agentic grep**, because strong models iterate on searches cheaply. Embeddings add
  a modest measured lift (Cursor's own A/B).
- **My choice:** grep plus a structural map for a CLI agent, and add embeddings for monorepos or natural-language
  queries.

**Q3. Why did opencode choose `patch` for GPT-5+ and `edit` for everything else?**
Tool formats are part of the model's training distribution. OpenAI models are trained on the `apply_patch`
envelope, so they produce it reliably and can express multi-file adds, deletes and renames in one call. Other models
are better at exact `old_string`/`new_string` replacement. A harness that serves many providers should **select the
action space per model** rather than force one format. Aider's per-model edit-format leaderboard is the empirical
version of this.

**Q4. What is an ACI and give three concrete design decisions from SWE-agent.**
ACI means Agent-Computer Interface: tools designed for LM ergonomics. Three decisions from SWE-agent:
1. A 100-line windowed file viewer with line numbers, not `cat`.
2. Search commands that summarize, listing files and capping results.
3. An edit command with a lint gate that rejects syntax-breaking edits and shows the error.

Plus explicit "no output" messages. The meta-point is that **tool design moved benchmark numbers more than prompt
tweaks**. Anthropic's SWE-bench work says the same thing: "we spent more time optimizing tools than the overall
prompt", e.g. requiring absolute paths.

**Q5. How does Claude Code's permission evaluation work, and how do hooks interact with it?**
- Rules are checked **deny → ask → allow**, first match wins, regardless of specificity, so a broad deny cannot be
  carved out by a narrow allow.
- Modes change the default for unmatched calls. `auto` routes unmatched risky actions to a background classifier.
- A PreToolUse hook can deny, ask, allow, or rewrite input, **but cannot bypass deny/ask rules**.
- An exit-2 hook blocks even when an allow rule would permit the call.
- Sandboxing is orthogonal OS enforcement for Bash.
- I'd contrast this with Codex, where the **sandbox is the primary boundary** and approvals are about escalating
  *out* of it.

**Q6. Event-sourced agent state (OpenHands). What does it buy you and what does it cost?**
- **Benefits:**
  - resume after crash by replaying the log;
  - remote execution, because the client streams events;
  - UI and trajectory export for free;
  - deterministic replays for debugging and evals;
  - condensation as a *view*, so the raw log is preserved.
- **Costs:**
  - log growth;
  - schema versioning of events;
  - views must stay consistent with what the model saw, which matters for cache keys and for reproducing a
    failure;
  - side effects are not replayable, so tools must be idempotent or recorded.
- **Same idea elsewhere:** Temporal's event history and LangGraph checkpoints.

**Q7. Design checkpoints/undo for a coding agent without touching the user's git state.**
- Use a **separate git index or repo**:
  - Cline uses `git stash` objects with a custom `GIT_INDEX_FILE` per session, persisted so the stat cache avoids
    re-hashing;
  - Gemini CLI uses a shadow repo with an isolated git config.
- Snapshot before each mutating tool, or once per turn. Store the mapping turn→tree-hash, and restore by
  checking the tree out into the worktree.
- **Edge cases:**
  - huge untracked files (size caps, ignore rules);
  - binary files;
  - concurrent user edits (detect a dirty tree and ask);
  - cleanup (reap old scratch dirs; Cline uses 14 days).

**Q8. A user says "the agent keeps rewriting the whole file and breaking code". Diagnose.**
- **Likely causes:**
  - a whole-file edit format with a lazy model emitting `// ... existing code ...` placeholders;
  - or str_replace failures leading the model to fall back to Write.
- **Fixes:**
  - switch to a search/replace or patch format;
  - add a **placeholder detector** that rejects outputs with elision comments (Gemini CLI has
    `omissionPlaceholderDetector.ts`);
  - require Read-before-Write on existing files;
  - post-edit lint/test gates;
  - for IDE products, use an apply model.
- Also check output token limits, because truncation produces partial files.

**Q9. When is mini-swe-agent's bash-only, stateless-subprocess design better than a rich toolset?**
- **Better for:**
  - research baselines and RL/fine-tuning, because of the uniform action space and linear trajectories;
  - portability across sandboxes;
  - very strong models that already know Unix;
  - avoiding persistent-shell state bugs, like a stuck `cd` or zombie processes.
- **Worse for:**
  - interactive programs and long-running servers;
  - environment state across steps, which needs `cd x && ...` every time;
  - token efficiency of file views;
  - safety granularity, since you can only gate whole commands;
  - UX, because there are no structured diffs to show.

**Q10. How would you route between models inside a coding agent?**
- **Options:**
  - (a) A **static role split**: architect/editor (Aider), `model:` per sub-agent (Claude Code), Explore on a cheap
    model.
  - (b) A **per-request classifier**: Gemini CLI's classifier, Gemma, and numerical strategies route Flash vs Pro.
  - (c) **"Smart friend" escalation**: a small model calls a large one when stuck. Cognition reported in Apr 2026
    that this works only when the primary is strong.
- **Watch out for:**
  - prompt-cache invalidation when switching models mid-conversation;
  - tool-format compatibility (patch vs edit);
  - evaluation, which should measure end-to-end task success, not per-call accuracy.

**Q11. What's the security difference between Codex's sandbox approach and a container approach (OpenHands)?**
- **Codex** keeps the agent on the host but confines each *command* with OS primitives: Seatbelt profiles, bubblewrap
  namespaces plus seccomp, and the Windows sandbox, with writable roots and network proxy rules.
  - Pros: low latency, native toolchains, real files.
  - Cons: per-OS complexity, and escape hatches like approvals for out-of-sandbox commands.
- **OpenHands** puts the whole agent server inside a container or VM.
  - Pros: strong isolation by default, reproducible environments, and easy horizontal scaling in the cloud.
  - Cons: environment drift from the developer's machine, image build times, and file-sync friction.
- **Both still need:** network egress control, secret scoping, and defense against prompt injection, which a sandbox
  doesn't stop if the agent has credentials.

**Q12. Why are several harnesses (opencode v2, Cline hub, Codex app-server, OpenHands agent-server) moving to a
client/server split?**
- Multiple surfaces (TUI, IDE, desktop, web, mobile) want to share **one** live session.
- Long-running agents must survive UI restarts.
- Remote execution becomes a transport change, not a rewrite.
- It enables protocols like ACP and A2A.
- **The cost:** protocol versioning, auth on localhost (opencode pairing and credentials), and event-ordering and
  reconnection semantics.

**Q13. Explain "Code Mode" and why it's spreading.**
- **What it is:** instead of exposing N tools as function schemas, expose them as an API inside a sandboxed code
  runtime and let the model write a program.
- **Why it's spreading:**
  - (1) tool schemas don't consume context;
  - (2) intermediate results stay in the runtime instead of round-tripping through the model;
  - (3) loops, filters and joins happen in code;
  - (4) one model call can do many actions.
- **Evidence:** Anthropic's "code execution with MCP" reported a 150k→2k token reduction on one workflow, and
  Cloudflare called the pattern "Code Mode".
- **Who does it:** opencode Code Mode, Codex code-mode crates, browser-use 1.0, and OpenAI's computer-use docs.
- **Risks:** sandbox strength, auditability of generated code, and permission enforcement *inside* the runtime.
  opencode routes Code Mode fetches through the same permission policy.

---

## Hands-on

1. **Reproduce the repo map (3–4 h).**
   - Use `tree-sitter-languages` (or py-tree-sitter) to extract def/ref tags for a Python repo.
   - Build the graph with Aider's weights: ×10 mentioned, ×10 long-identifier, ×0.1 private, ×0.1 if >5 definers,
     ×50 for chat files, and `sqrt(refs)`.
   - Run `networkx.pagerank` with personalization.
   - Render the top-K signatures within N tokens using a binary search.
   - **Evaluate:** for 20 real commits in the repo, does the map rank the files the commit touched in the top 10,
     given the commit message as the "mentioned idents"?
2. **Edit-format bake-off (half day).**
   - Pick 30 small refactor tasks.
   - Implement three edit tools: whole-file, str_replace (unique match plus closest-lines error), and an
     `apply_patch` parser. You can reuse `codex-rs/apply-patch` semantics from this repo.
   - Measure success rate, output tokens and retries for two different model families. Reproduce the
     "format follows training" result.
3. **mini-agent in ~150 lines.**
   - Clone mini-swe-agent's `DefaultAgent` design: bash-only, subprocess per action, limits, linear history,
     trajectory JSON.
   - Add one feature at a time and measure each on 10 tasks:
     - (a) `LastNObservations` elision;
     - (b) a stuck detector (same action ×3);
     - (c) a lint gate on `.py` writes.
4. **Shadow checkpoints.** Implement per-turn snapshots using a private `GIT_INDEX_FILE` and `git write-tree` /
   `git commit-tree` into a ref namespace like `refs/agent/<session>/<turn>`. Implement `restore(turn)`. Test with
   untracked files, deletions and renames.
5. **Policy engine.**
   - Write a deny→ask→allow rule evaluator with `Tool(glob)` specifiers like Claude Code's.
   - Add a PreToolUse hook protocol over stdin/stdout JSON with exit-code semantics (0, 2, other).
   - Then add a tiny LLM judge as a `prompt` hook for "is this command destructive?" and measure its precision on
     100 labeled commands.
6. **Read-the-source drill.** For each of opencode, Cline, Gemini CLI and goose, find in under 15 minutes where (a)
   the model is called, (b) tools execute, and (c) permissions are checked. Write the paths down. This is what "I've
   read real harnesses" sounds like in an interview.

---

## Verification log

| Repo | Commit | Date | Notes |
|---|---|---|---|
| anomalyco/opencode (cloned as sst/opencode) | 6e77b790 | 2026-12-15 | v2.5.1 packages |
| Aider-AI/aider | 5dc9490 | 2026-05-22 | |
| OpenHands/OpenHands | ac6aaa0 | 2026-12-14 | Agent Canvas frontend, v1.54.0 |
| OpenHands/software-agent-sdk | 52a3aed | 2026-12-14 | |
| SWE-agent/SWE-agent | 3ea751c | 2026-07-16 | |
| SWE-agent/mini-swe-agent | 04d809c | 2026-09-03 | |
| cline/cline | df56020 | 2026-12-13 | |
| RooCodeInc/Roo-Code | b867ec9 | 2026-05-15 | archived; README shutdown notice |
| block/goose → aaif-goose/goose | b87aff2 | 2026-12-11 | |
| google-gemini/gemini-cli | 1ae374f | 2026-12-13 | |

**Unverified or soft claims:**
- the opencode v0/v1 history (press and changelog);
- Cursor and Windsurf internals (vendor blogs);
- Composer 2's base model (from the arXiv tech report as summarized by search, not read in full);
- Devin Desktop naming;
- mini-swe-agent's >74% (self-reported).

---

## Sources

- opencode repo and AGENTS.md: https://github.com/anomalyco/opencode
- opencode 2.0 coverage: https://thenewstack.io/opencode-2-shared-service/ ; changelog https://opencode.ai/changelog/v2.2.0
- Claude Code docs:
  - hooks https://code.claude.com/docs/en/hooks
  - permissions https://code.claude.com/docs/en/permissions
  - sub-agents https://code.claude.com/docs/en/sub-agents
  - Agent SDK https://code.claude.com/docs/en/agent-sdk/overview
  - agent loop https://code.claude.com/docs/en/agent-sdk/agent-loop
- Aider: https://github.com/Aider-AI/aider ; repo map blog https://aider.chat/2023/10/22/repomap.html ; edit formats https://aider.chat/docs/more/edit-formats.html ; architect https://aider.chat/2024/09/26/architect.html
- OpenHands SDK: https://github.com/OpenHands/software-agent-sdk ; paper https://arxiv.org/abs/2511.03690 ; CodeAct https://arxiv.org/abs/2402.01030
- SWE-agent paper (ACI): https://arxiv.org/abs/2405.15793 ; mini-swe-agent https://github.com/SWE-agent/mini-swe-agent
- Cline: https://github.com/cline/cline (see `sdk/ARCHITECTURE.md`)
- Roo Code sunset: https://roocode.com/blog/sunsetting-roo-code-extension-cloud-and-router
- goose: https://github.com/aaif-goose/goose
- Gemini CLI: https://github.com/google-gemini/gemini-cli
- Cursor: https://cursor.com/blog/secure-codebase-indexing ; https://cursor.com/blog/semsearch ; Composer 2 report https://arxiv.org/html/2603.24477
- Cognition:
  - https://cognition.com/blog/dont-build-multi-agents
  - https://cognition.com/blog/multi-agents-working
  - https://cognition.ai/blog/swe-1-5
- Anthropic: "Building effective agents" https://www.anthropic.com/engineering/building-effective-agents ; "Code execution with MCP" https://www.anthropic.com/engineering/code-execution-with-mcp
- OpenAI on SWE-bench Verified: https://openai.com/index/why-we-no-longer-evaluate-swe-bench-verified/
