# Executable Code Actions Elicit Better LLM Agents (CodeAct)

**Citation:** Xingyao Wang, Yangyi Chen, Lifan Yuan, Yizhe Zhang, Yunzhu Li, Hao Peng, Heng Ji. ICML 2024. arXiv [2402.01030](https://arxiv.org/abs/2402.01030).
**Companion (P1):** OpenHands (formerly OpenDevin), ICLR 2025, arXiv [2407.16741](https://arxiv.org/abs/2407.16741), whose default agent is CodeActAgent.
**Tier:** P0 · **Reading time:** about 45 min.

## Problem
Agents usually emit actions as JSON or fixed-format text: one tool call per step, no control flow, and no
way to compose tools or store intermediate values. That limits flexibility and wastes turns.

## Core method
Make **executable Python code the unified action space**:

```
Agent turn:      <thought> ... </thought>
                 <execute>
                 results = [get_price(p) for p in products]
                 best = min(results, key=lambda r: r.cost)
                 print(best)
                 </execute>
Environment:     Python interpreter (Jupyter-like, stateful) → stdout/stderr/tracebacks as observation
```

- Loops, conditionals, and variables enable **multi-tool composition in one action**.
- Existing libraries (pandas, sklearn, …) are free tools.
- Tracebacks give rich error feedback for **self-debugging**.
- **CodeActInstruct**: 7k multi-turn trajectories used to fine-tune **CodeActAgent** (Llama-2, Mistral).

## Key results
- Across **17 LLMs**, on API-Bank and the new **M3ToolEval** (multi-tool composition): CodeAct gets
  **up to 20% absolute higher success** than JSON or text actions, with **up to 30% fewer actions**.
- The gains are larger for stronger models, since code ability carries over from pre-training.
- CodeActAgent improves agent tasks without hurting general benchmarks.

## Limitations
- **Security**: executing model-written code needs a robust sandbox (OpenHands uses Docker), and prompt
  injection becomes arbitrary code execution.
- Harder to apply fine-grained approval policies than to discrete typed tool calls (you approve a
  program, not a call).
- Benefits shrink when tasks need only a single tool call. Weaker models write buggy glue code.

## How this shows up in Codex / Claude Code / opencode
- **Codex "code mode"**: `codex-rs/code-mode*`, `core/src/tools/code_mode/` expose a freeform tool that
  **runs JavaScript in an embedded V8 runtime, which can call the agent's other tools** (execute/wait
  handlers). That is CodeAct: compose tools with control flow in one action instead of N round-trips.
- **The shell tool is CodeAct with bash**: `python -c`, pipelines, and one-off scripts give composition today.
  Codex's `unified_exec` keeps a stateful PTY session, like CodeAct's stateful interpreter.
- Anthropic's "code execution with MCP" and the programmatic tool-calling direction (2025) follow
  the same idea: let the model write code that calls tools, so intermediate data doesn't pass through
  context *(vendor-blog detail from memory)*.
- **Trade-off in Codex**: approvals and sandboxing (`sandboxing/`, `execpolicy/`) exist because code
  actions are powerful. You gate the execution environment rather than each call.

## Interview soundbites
- "CodeAct: code is a better action language than JSON. You get loops, variables, and composition for free."
- "Up to 20% higher success with 30% fewer turns. Fewer round-trips also means less context and latency."
- "The price is security: code actions require sandboxing, and prompt injection turns into code execution."
- "Codex's code mode runs JS in V8 to orchestrate tools, which is CodeAct in production."

## Questions an interviewer might ask
1. **JSON tool calls vs. code actions: when do you prefer each?** JSON for simple, auditable, permissioned
   single operations and weaker models. Code for multi-step data processing, composition, and loops over
   many items, given a strong sandbox.
2. **How do you secure a code-acting agent?** OS-level sandboxing (namespaces, seccomp, Seatbelt), no
   network or an allowlist, read-only mounts outside the workspace, resource limits, approval for escalation,
   and treating all tool outputs as untrusted.
3. **Why do code actions reduce context usage?** Intermediate results stay in interpreter variables, and
   only printed summaries come back.
4. **How does this relate to ReAct?** It is ReAct where the action is a program. The observation is
   execution output, including tracebacks that drive self-debugging.
