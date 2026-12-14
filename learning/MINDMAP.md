# Mindmap: AI agent engineering

Three views: the **knowledge map** (what to know), the **Codex system map** (how one real system arranges it),
and the **interview map** (how it gets tested). GitHub renders these mermaid blocks natively.

## 1. Knowledge map

```mermaid
mindmap
  root((AI Agent<br/>Engineering))
    Agent loop
      ReAct / tool calling
      Session · turn · step
      Interrupts & steering
      Stop conditions & budgets
      Planning / todo tools
      Reflection & self-verification
    Model interface
      Responses / Chat / Messages APIs
      Streaming SSE & partial JSON
      Retries · backoff · idempotency
      Structured outputs & grammars
      Reasoning items
      Provider abstraction & routing
    Tools
      Tool design / ACI
      Shell: processes, PTY, timeouts
      Editing: apply_patch vs diff vs search-replace
      Output truncation
      Parallel calls
      MCP · tool search · code mode
    Context engineering
      Prompt layout for caching
      AGENTS.md / project memory
      Environment context
      Compaction & summarization
      Memory types
      Repo maps & retrieval
    Safety
      Threat model: prompt injection
      Exec policy & canonicalization
      Approvals / HITL
      Sandboxes: Landlock · seccomp · bwrap · Seatbelt
      LLM reviewers / guardian
      Hooks & org policy
    State & durability
      Event sourcing / rollouts
      Resume · fork
      Crash consistency
      Durable execution: Temporal
    Orchestration
      Workflows vs agents
      Orchestrator-worker
      Sub-agents & context isolation
      Handoffs
      A2A · LangGraph · Agents SDK
      Failure modes MAST
    Evaluation
      SWE-bench · Terminal-Bench · τ-bench
      pass@k vs pass^k
      Harness & sandboxes
      LLM-as-judge pitfalls
      Ablations & statistics
      Observability OTel
    Infra
      Prefill vs decode · KV cache
      Prefix caching · RadixAttention
      Continuous batching · vLLM
      Speculative decoding
      Gateways · rate limits
      MicroVMs · Firecracker · gVisor
    Training
      RLHF · DPO
      RLVR · GRPO
      RL environments for agents
      Reward hacking
    Surfaces
      CLI / TUI
      Headless exec JSON
      IDE protocol JSON-RPC
      Cloud async agents
      Browser & computer use
```

## 2. Codex system map (crate level)

```mermaid
mindmap
  root((codex-rs))
    Surfaces
      cli · arg0 dispatch
      tui · ratatui
      exec · headless JSONL
      app-server · JSON-RPC for IDEs
      sdk/python · sdk/typescript
    Protocol
      protocol · Op / EventMsg / items
      app-server-protocol
    Core
      session · turn loop
      tasks · regular / compact / review
      context_manager · history
      compact · local & remote
      client · Responses API streaming
      thread_manager · agent control
    Tools
      tools crate · specs · tool_search
      handlers · exec_command / write_stdin / apply_patch / update_plan / view_image / multi_agents
      apply-patch crate · lark grammar · seek_sequence
      unified_exec · exec-server
      code-mode
    Safety
      execpolicy · rules
      safety.rs · command canonicalization
      approvals
      guardian · LLM reviewer
      linux-sandbox · bwrap · windows-sandbox · seatbelt
      network-proxy
    Extensibility
      AGENTS.md
      skills
      hooks
      plugins
      memories
      rmcp-client · codex-mcp
    State
      rollout · rollout-trace
      thread-store · state
      config · profiles
    Ops
      otel · analytics · feedback
      login · keyring · auth
```

## 3. Interview map

```mermaid
mindmap
  root((Agent eng<br/>interview loop))
    Live coding 45-90m
      ReAct loop from scratch
      Streaming parser
      Edit tool w/ fuzzy match
      Bash tool w/ truncation
      Retry/backoff
      Eval harness pass@k
    System design 45-60m
      Design Codex / Claude Code
      Cloud coding agent at scale
      LLM gateway
      Agent memory
      Eval platform
      Browser agent fleet
    Concepts / fundamentals
      KV cache · caching · cost math
      Tool calling semantics
      Context management
      Prompt injection
      Multi-agent trade-offs
    Project deep dive
      mini-codex architecture
      10 design decisions
      Benchmark numbers & ablations
      What failed and why
    Behavioral
      Debugging a flaky agent
      Safety judgment calls
      Shipping under ambiguity
```

## How the pieces connect: one request through the whole stack

```mermaid
sequenceDiagram
    autonumber
    participant U as User / IDE
    participant S as Surface (TUI/exec/app-server)
    participant C as Core session
    participant M as Model API (inference infra)
    participant T as Tool router
    participant P as Policy + approval
    participant X as Sandbox
    U->>S: "fix the failing test"
    S->>C: Op::UserTurn
    C->>C: build prompt (stable prefix + AGENTS.md + env + history)
    C->>M: streamed request (prefix-cached)
    M-->>C: reasoning + function_call(exec_command "pytest -x")
    C->>T: dispatch
    T->>P: canonicalize + match exec policy
    P-->>S: approval request? (mode-dependent)
    S-->>P: approved
    P->>X: run under Landlock/seccomp/bwrap
    X-->>T: exit 1, truncated head+tail output
    T-->>C: function_call_output
    C->>M: next step (history appended)
    M-->>C: custom_tool_call(apply_patch ...)
    Note over C,X: ... loop until no tool calls ...
    C->>C: maybe compact if near window
    C-->>S: TurnComplete (+ rollout JSONL persisted)
```
