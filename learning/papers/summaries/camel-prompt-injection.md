# Defeating Prompt Injections by Design (CaMeL)

**Citation:** Edoardo Debenedetti, Ilia Shumailov, Tianqi Fan, Jamie Hayes, Nicholas Carlini, Daniel Fabian, Christoph Kern, Chongyang Shi, Andreas Terzis, Florian Tramèr (Google, Google DeepMind, ETH Zurich). 2025. arXiv [2503.18813](https://arxiv.org/abs/2503.18813). Code: github.com/google-research/camel-prompt-injection.
**Tier:** P0 · **Reading time:** about 75 min (sections 1–5 and the side-channel section. The paper is long. Skip the appendix examples.)

## Problem
Model-level defenses (fine-tuning, delimiters, detectors) reduce prompt-injection success but give no
guarantees. Can we build an agent that is secure **by construction** even if the LLM is fully fooled?

## Core method
Builds on Simon Willison's **Dual LLM pattern** and adds **control-flow and data-flow integrity plus capabilities**:

```
User query (trusted)
   │
   ▼
P-LLM (Privileged): sees ONLY the user query (never untrusted data)
   │ writes a program in a restricted Python subset = the plan (control flow fixed here)
   ▼
CaMeL interpreter ──── tracks data-flow graph; every value carries CAPABILITIES
   │                   (sources: where it came from; readers: who may see it)
   ├─ tool calls (read email, fetch doc...)  → values tagged with provenance
   ├─ Q-LLM (Quarantined): parses untrusted data into structured outputs,
   │     has NO tool access; can only return values (can't change control flow)
   └─ before each tool call: SECURITY POLICY checks args' capabilities
         e.g., send_email(to=x, body=y) allowed only if y's readers include x
         otherwise → block or ask user
```

- **Control-flow integrity**: untrusted data can never change *which* tools are called, because the plan
  comes from the P-LLM, which sees only the trusted query.
- **Data-flow integrity**: untrusted data can affect *arguments*, but policies on capabilities stop
  exfiltration (for example, private doc content going to an attacker-supplied address).
- The interpreter re-prompts the P-LLM (up to 10 times) on code errors.

## Key results
- **AgentDojo: 77% of tasks solved with provable security, vs. 84% for the undefended system.**
  A modest utility cost buys security guarantees against the benchmark's injections.
- No changes to the underlying LLM are required.

## Limitations
- **Side channels**: the paper shows attackers can still infer information via control dependencies
  (for example, loop counts or whether an action happened). A "STRICT" mode adds dependencies to reduce this.
- **Policy authoring burden**: someone must write security policies per tool. Too strict means user fatigue
  from approvals.
- Utility drops for tasks that need the plan to depend on untrusted data (for example, "do what the email
  says"), which is inherently unsafe.
- Not designed for fully open-ended agents like coding assistants, where the plan evolves with observations.

## How this shows up in Codex / Claude Code / opencode
- Coding agents are **ReAct-style**: the plan depends on observations, so the CaMeL guarantee (untrusted
  data can't change control flow) does not hold. Instead they apply CaMeL's *spirit* at the boundary:
  - **Capability-like policies on actions**: Codex's sandbox policy (read-only, workspace-write,
    danger-full-access), network policy (`network-proxy/`, `core/src/network_policy_decision.rs`),
    and `execpolicy` rules decide what a command may touch regardless of why the model wants it.
  - **Approvals as a policy fallback**: like CaMeL's "ask user when the policy fails"
    (`core/src/tools/approvals.rs`, guardian review in `core/src/guardian/`).
  - **Quarantined sub-agents**: delegating untrusted-content processing (web fetch, summarization) to a
    sub-agent with fewer tools and returning only a summary is a soft Q-LLM. (Claude Code's WebFetch uses a
    small model to answer a question about the page, which is a similar idea.)
- Good interview angle: "How would you add CaMeL-like guarantees to Codex?" Taint-track data from untrusted
  sources (web, MCP outputs, files outside the repo), and require approval when tainted data flows into
  network-capable commands.

## Interview soundbites
- "CaMeL: the privileged LLM plans from the trusted query only, the quarantined LLM reads untrusted data
  but can't call tools, and an interpreter enforces capability policies on every tool call."
- "Security by design, not by model robustness: 77% utility with provable guarantees vs. 84% undefended
  on AgentDojo."
- "It's classic software security (CFI, information-flow control, capabilities) applied to LLM agents."
- "The residual risk is side channels and policy design."

## Questions an interviewer might ask
1. **Why does the Dual LLM pattern alone fall short?** The quarantined output can still flow into
   privileged actions as arguments (for example, the attacker's email address as a recipient). CaMeL adds
   data-flow tracking and per-value capabilities so policies can block such flows.
2. **What is a capability here?** Metadata on each value: its sources (provenance) and allowed readers.
   Policies check capabilities when values are passed to tools.
3. **Can this be applied to a coding agent?** Partially. The plan is observation-dependent, so use
   boundary policies instead: sandbox, network egress control, approval when untrusted-derived data reaches
   sensitive sinks, and least-privilege credentials.
4. **What's the cost?** A utility drop (84% to 77% on AgentDojo), more tokens from code generation and
   retries, policy engineering, and possible user fatigue from approval prompts.
