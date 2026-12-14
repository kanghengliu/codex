# Research-paper curriculum for AI-agent engineering interviews

This list goes with a code-level study of the OpenAI Codex CLI repo. Every paper here was chosen
because it explains a design decision you can point to in `codex-rs/` (or in Claude Code or opencode),
or because interviewers treat it as shared vocabulary.

- **P0**: read before interviews. A one-page summary for each is in [`summaries/`](summaries/).
- **P1**: read the abstract, intro, main figure, and results table, and know the one-line takeaway.
- **P2**: know that the paper exists and what it showed. Skim it only if it comes up.

**Verification (2026-12-14).** Every arXiv ID in this file was checked against the arXiv API
(`export.arxiv.org/api/query`) for title, first author, and first-submission date. Items marked
**[non-arXiv]** are blogs, conference-only papers, or repos. Their URLs came from web search or
memory and are flagged where unchecked. Numbers in the P0 summaries were pulled from the PDFs with
`pdftotext`. Anything taken from memory is marked *(unverified)*.

Download PDFs with `bash learning/papers/fetch_papers.sh`. It fetches every P0 and P1 arXiv paper
into `learning/papers/pdfs/`, which git ignores.

---

## Suggested order (about 6 focused days for P0)

| Day | Theme | Papers (P0 in **bold**) | Est. time |
|---|---|---|---|
| 1 | The agent loop | **Chain-of-Thought** → **ReAct** → **Reflexion** → Toolformer (P1) | 3.5 h |
| 2 | Coding agents I | **SWE-bench** → **SWE-agent (ACI)** → **Agentless** | 4 h |
| 3 | Coding agents II and evals | **CodeAct** → **Terminal-Bench** → **τ-bench** → **METR time horizons** | 4.5 h |
| 4 | Context and memory | **Lost in the Middle** → **MemGPT** → ACE / Context-as-a-Tool (P1) | 3 h |
| 5 | Safety and security | **Greshake indirect PI** → **CaMeL** → Design Patterns (P1) → SandboxEscapeBench (P1) | 4 h |
| 6 | Training and serving | **InstructGPT** → **DeepSeek-R1 / GRPO** → **PagedAttention** → **MAST** | 5 h |
| 7+ | P1 by track, as interviews come up | — | ~1 h each |

The P0 total is 18 papers, roughly 24 hours with notes. To skim only: read each P0 summary
(about 10 minutes each) and then the paper's Figure 1 and main results table.

---

## (a) Foundations of LLM agents

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Wei et al., *Chain-of-Thought Prompting Elicits Reasoning in LLMs* (NeurIPS 2022) | [2201.11903](https://arxiv.org/abs/2201.11903) · [summary](summaries/chain-of-thought.md) | 45 min | The root of "think before you act". Reasoning models internalize it. |
| **P0** | Yao et al., *ReAct: Synergizing Reasoning and Acting* (ICLR 2023) | [2210.03629](https://arxiv.org/abs/2210.03629) · [summary](summaries/react.md) | 60 min | Thought → Action → Observation is the Codex turn loop. |
| **P0** | Shinn et al., *Reflexion: Language Agents with Verbal RL* (NeurIPS 2023) | [2303.11366](https://arxiv.org/abs/2303.11366) · [summary](summaries/reflexion.md) | 45 min | Retry-with-feedback loops, test-driven self-correction. |
| **P0** | Packer et al., *MemGPT: Towards LLMs as Operating Systems* (2023) | [2310.08560](https://arxiv.org/abs/2310.08560) · [summary](summaries/memgpt.md) | 45 min | Context as virtual memory. Explains compaction and memory tools. |
| P1 | Schick et al., *Toolformer* (NeurIPS 2023) | [2302.04761](https://arxiv.org/abs/2302.04761) | 45 min | Self-supervised learning of when to call tools. |
| P1 | Karpas et al., *MRKL Systems* (AI21, 2022) | [2205.00445](https://arxiv.org/abs/2205.00445) | 30 min | Router plus expert modules. The conceptual ancestor of tool routing. |
| P1 | Wang et al., *Self-Consistency Improves CoT* (ICLR 2023) | [2203.11171](https://arxiv.org/abs/2203.11171) | 30 min | Sample-and-vote, the basis of best-of-N and majority-vote test-time scaling. |
| P1 | Yao et al., *Tree of Thoughts* (NeurIPS 2023) | [2305.10601](https://arxiv.org/abs/2305.10601) | 45 min | Search over reasoning states. Contrast with linear agent loops. |
| P1 | Madaan et al., *Self-Refine* (NeurIPS 2023) | [2303.17651](https://arxiv.org/abs/2303.17651) | 30 min | Generate → critique → refine with no external signal. |
| P1 | Patil et al., *Gorilla: LLM Connected with Massive APIs* (2023) | [2305.15334](https://arxiv.org/abs/2305.15334) | 30 min | Retrieval-aware tool calling, API hallucination. Precursor to BFCL. |
| P1 | Qin et al., *ToolLLM: 16000+ Real-world APIs* (ICLR 2024) | [2307.16789](https://arxiv.org/abs/2307.16789) | 40 min | Synthetic tool-use data at scale. DFS-based decision tree. |
| P2 | Wang et al., *Voyager* (2023) | [2305.16291](https://arxiv.org/abs/2305.16291) | 30 min | Skill library of code, an analogue of Codex/Claude "skills". |
| P2 | Park et al., *Generative Agents* (UIST 2023) | [2304.03442](https://arxiv.org/abs/2304.03442) | 40 min | Memory stream with retrieval scored on recency, importance, and relevance. |
| P2 | Anthropic, *Building Effective Agents* (blog, Dec 2024) **[non-arXiv]** | https://www.anthropic.com/research/building-effective-agents *(URL from memory)* | 20 min | Workflows vs. agents. A common interview framing. |

## (b) Coding agents

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Jimenez et al., *SWE-bench* (ICLR 2024) | [2310.06770](https://arxiv.org/abs/2310.06770) · [summary](summaries/swe-bench.md) | 60 min | The canonical coding-agent eval. Know its construction and flaws. |
| **P0** | Yang et al., *SWE-agent: Agent-Computer Interfaces* (NeurIPS 2024) | [2405.15793](https://arxiv.org/abs/2405.15793) · [summary](summaries/swe-agent.md) | 75 min | ACI design is tool design: Codex's `apply_patch` and shell tools. |
| **P0** | Xia et al., *Agentless* (2024; FSE 2025) | [2407.01489](https://arxiv.org/abs/2407.01489) · [summary](summaries/agentless.md) | 45 min | The "do you even need an agent?" baseline: localize → repair → validate. |
| **P0** | Wang et al., *CodeAct: Executable Code Actions* (ICML 2024) | [2402.01030](https://arxiv.org/abs/2402.01030) · [summary](summaries/codeact.md) | 45 min | Code as the action space. Codex "code mode", OpenHands. |
| **P0** | Merrill et al., *Terminal-Bench* (ICLR 2026) | [2601.11868](https://arxiv.org/abs/2601.11868) · [summary](summaries/terminal-bench.md) | 60 min | The benchmark for CLI agents. Codex CLI + GPT-5.2 led at 63%. |
| P1 | OpenAI, *Introducing SWE-bench Verified* (Aug 2024) **[non-arXiv]** | https://openai.com/index/introducing-swe-bench-verified/ *(URL from memory)* | 15 min | 500 human-validated tasks. Why the original split under-reports. |
| P1 | Yang et al., *SWE-bench Multimodal* (ICLR 2025) | [2410.03859](https://arxiv.org/abs/2410.03859) | 30 min | Visual and JS tasks, where Python-tuned agents fail to generalize. |
| P1 | Zhang et al., *SWE-bench Goes Live!* (2025) | [2505.23419](https://arxiv.org/abs/2505.23419) | 30 min | Continuously refreshed tasks (initially 1,319 tasks from 93 repos, issues since 2024) to fight contamination. |
| P1 | Deng et al., *SWE-Bench Pro* (Scale AI, 2025) | [2509.16941](https://arxiv.org/abs/2509.16941) | 30 min | Long-horizon, enterprise-style, contamination-resistant tasks. |
| P1 | Wang et al., *OpenHands* (ICLR 2025) | [2407.16741](https://arxiv.org/abs/2407.16741) | 45 min | The open-source agent platform: event stream, sandbox runtime, CodeAct agent. |
| P1 | Zhang et al., *AutoCodeRover* (ISSTA 2024) | [2404.05427](https://arxiv.org/abs/2404.05427) | 30 min | AST-aware code search APIs plus spectrum-based fault localization. |
| P1 | Pan et al., *SWE-Gym* (ICML 2025) | [2412.21139](https://arxiv.org/abs/2412.21139) | 30 min | Executable training environments plus verifiers for SWE agents. |
| P1 | Yang et al., *SWE-smith* (2025) | [2504.21798](https://arxiv.org/abs/2504.21798) | 30 min | 50k task instances from 128 repos, made by synthesizing changes that break existing tests. |
| P1 | Jain et al., *LiveCodeBench* (2024) | [2403.07974](https://arxiv.org/abs/2403.07974) | 30 min | Contamination-free, time-windowed code eval. |
| P1 | Miserendino et al., *SWE-Lancer* (OpenAI, 2025) | [2502.12115](https://arxiv.org/abs/2502.12115) | 30 min | Tasks priced in real freelance dollars. Includes manager-style tasks. |
| P2 | Zhang et al., *RepoCoder* (EMNLP 2023) | [2303.12570](https://arxiv.org/abs/2303.12570) | 30 min | Iterative retrieve-generate for repo-level context. |
| P2 | Jain et al., *R2E-Gym* (2025) | [2504.07164](https://arxiv.org/abs/2504.07164) | 30 min | Procedural SWE environments and hybrid verifiers. DeepSWE trained on it. |
| P2 | Le et al., *SWE-EVO* (Dec 2025) | [2512.18470](https://arxiv.org/abs/2512.18470) | 20 min | Long-horizon software-evolution benchmark. |
| P2 | Moatless Tools (repo) **[non-arXiv]** | https://github.com/aorwall/moatless-tools *(URL from memory)* | 15 min | Cheap, structured context retrieval in place of free exploration. |
| P2 | Aider LLM leaderboards and "unified diff" writeups **[non-arXiv]** | https://aider.chat/docs/leaderboards/ *(URL from memory)* | 20 min | Edit formats (whole/diff/udiff) strongly affect success. Relevant to `apply_patch`. |

## (c) Web and computer-use agents

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| P1 | Zhou et al., *WebArena* (ICLR 2024) | [2307.13854](https://arxiv.org/abs/2307.13854) | 45 min | Self-hosted, reproducible web environments with functional-correctness evals. |
| P1 | Xie et al., *OSWorld* (NeurIPS 2024) | [2404.07972](https://arxiv.org/abs/2404.07972) | 45 min | Real-OS computer-use benchmark with execution-based checkers. |
| P1 | Deng et al., *Mind2Web* (NeurIPS 2023) | [2306.06070](https://arxiv.org/abs/2306.06070) | 30 min | Large offline web-action dataset. Candidate-element ranking. |
| P1 | Zheng et al., *SeeAct: GPT-4V is a Generalist Web Agent, if Grounded* (ICML 2024) | [2401.01614](https://arxiv.org/abs/2401.01614) | 30 min | Grounding, not planning, is the bottleneck. |
| P1 | Yang et al., *Set-of-Mark Prompting* (2023) | [2310.11441](https://arxiv.org/abs/2310.11441) | 20 min | Overlay numbered marks so a VLM can "click #7". |
| P1 | Qin et al., *UI-TARS* (ByteDance, 2025) | [2501.12326](https://arxiv.org/abs/2501.12326) | 40 min | End-to-end native GUI agent model (perception, grounding, reflection). |
| P2 | Koh et al., *VisualWebArena* (ACL 2024) | [2401.13649](https://arxiv.org/abs/2401.13649) | 30 min | Visually grounded web tasks. |
| P2 | He et al., *WebVoyager* (ACL 2024) | [2401.13919](https://arxiv.org/abs/2401.13919) | 20 min | End-to-end LMM agent on live websites. |
| P2 | Abuelsaad et al., *Agent-E* (2024) | [2407.13032](https://arxiv.org/abs/2407.13032) | 20 min | Hierarchical planner/navigator, DOM distillation, change observation. |

## (d) Tool-use evaluation and reliability

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Yao et al., *τ-bench* (2024; ICLR 2025) | [2406.12045](https://arxiv.org/abs/2406.12045) · [summary](summaries/tau-bench.md) | 45 min | The pass^k reliability metric, policy following, and a simulated user. |
| **P0** | Kwa et al. (METR), *Measuring AI Ability to Complete Long Software Tasks* (2025) | [2503.14499](https://arxiv.org/abs/2503.14499) · [summary](summaries/metr-time-horizons.md) | 60 min | The 50% time horizon doubles about every 7 months. The framing of every 2026 roadmap debate. |
| P1 | Barres et al., *τ²-bench: Dual-Control Environment* (2025) | [2506.07982](https://arxiv.org/abs/2506.07982) | 30 min | The user can also act on shared state. Tests guidance and coordination. |
| P1 | Patil et al., *The Berkeley Function Calling Leaderboard (BFCL)* (ICML 2025, PMLR 267) **[non-arXiv]** | https://proceedings.mlr.press/v267/patil25a.html (verified via search) | 30 min | AST-based function-call eval: parallel calls, abstention, multi-turn (v3), agentic (v4). |
| P1 | Mialon et al., *GAIA* (ICLR 2024) | [2311.12983](https://arxiv.org/abs/2311.12983) | 30 min | Easy for humans, hard for agents. Multi-tool general-assistant tasks. |
| P1 | Liu et al., *AgentBench* (ICLR 2024) | [2308.03688](https://arxiv.org/abs/2308.03688) | 30 min | Eight environments (OS, DB, KG, web…). An early broad agent eval. |
| P2 | Sinha et al., *The Illusion of Diminishing Returns: Long Horizon Execution* (2025) | [2509.09677](https://arxiv.org/abs/2509.09677) | 30 min | Small per-step accuracy gains compound into large horizon gains. Self-conditioning on past errors. |

## (e) Multi-agent and orchestration

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Cemri et al., *Why Do Multi-Agent LLM Systems Fail?* (MAST; NeurIPS 2025 D&B) | [2503.13657](https://arxiv.org/abs/2503.13657) · [summary](summaries/mast.md) | 45 min | 14 failure modes. The evidence base for "keep it single-agent unless…". |
| P1 | Wu et al., *AutoGen* (2023) | [2308.08155](https://arxiv.org/abs/2308.08155) | 30 min | Conversable agents, the group-chat orchestration pattern. |
| P1 | Hong et al., *MetaGPT* (ICLR 2024) | [2308.00352](https://arxiv.org/abs/2308.00352) | 30 min | SOP-driven roles that exchange structured artifacts, not chat. |
| P2 | Qian et al., *ChatDev* (ACL 2024) | [2307.07924](https://arxiv.org/abs/2307.07924) | 30 min | Waterfall-style role-play for software. |
| P2 | Li et al., *CAMEL* (NeurIPS 2023) | [2303.17760](https://arxiv.org/abs/2303.17760) | 30 min | Inception prompting. Role-playing agent pairs. |

## (f) RL for agents and reasoning

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Ouyang et al., *InstructGPT: Training LMs to Follow Instructions with Human Feedback* (NeurIPS 2022) | [2203.02155](https://arxiv.org/abs/2203.02155) · [summary](summaries/instructgpt-rlhf.md) | 60 min | SFT → RM → PPO. The vocabulary for all post-training discussion. |
| **P0** | DeepSeek-AI, *DeepSeek-R1* (2025; Nature 2025) | [2501.12948](https://arxiv.org/abs/2501.12948) · [summary](summaries/deepseek-r1-grpo.md) | 75 min | RL with verifiable rewards plus GRPO produces long CoT. The recipe behind agentic RL. |
| P1 | Rafailov et al., *DPO* (NeurIPS 2023) | [2305.18290](https://arxiv.org/abs/2305.18290) | 45 min | Preference optimization with no RM and no PPO. |
| P1 | Shao et al., *DeepSeekMath* (2024), which introduced GRPO | [2402.03300](https://arxiv.org/abs/2402.03300) | 40 min | Original GRPO derivation. |
| P1 | Lightman et al., *Let's Verify Step by Step* (2023) | [2305.20050](https://arxiv.org/abs/2305.20050) | 40 min | Process reward models (PRM800K). Process vs. outcome supervision. |
| P1 | Wei et al., *SWE-RL* (Meta, 2025) | [2502.18449](https://arxiv.org/abs/2502.18449) | 40 min | RL on GitHub PR history with a patch-similarity reward. |
| P1 | Agentica / Together AI, *DeepSWE* (blog, Jul 2025) **[non-arXiv]** | https://together.ai/blog/deepswe (verified via search) | 20 min | Pure-RL Qwen3-32B agent: 42.2% Pass@1 and 59% with hybrid TTS on SWE-bench Verified (self-reported). Trained on R2E-Gym with GRPO variants. |
| P2 | Agrawal et al., *GEPA: Reflective Prompt Evolution Can Outperform RL* (2025) | [2507.19457](https://arxiv.org/abs/2507.19457) | 30 min | Prompt optimization by reflection as a cheap alternative to RL. |
| P2 | Zhang et al., *Agentic Context Engineering (ACE)* (2025) | [2510.04618](https://arxiv.org/abs/2510.04618) | 30 min | Evolving "playbook" contexts. Avoids context collapse from repeated rewriting. |

## (g) Safety and security

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Greshake et al., *Not What You've Signed Up For: Indirect Prompt Injection* (AISec 2023) | [2302.12173](https://arxiv.org/abs/2302.12173) · [summary](summaries/indirect-prompt-injection.md) | 45 min | Data becomes instructions. The core threat model for any tool-using agent. |
| **P0** | Debenedetti et al., *Defeating Prompt Injections by Design (CaMeL)* (2025) | [2503.18813](https://arxiv.org/abs/2503.18813) · [summary](summaries/camel-prompt-injection.md) | 75 min | Control/data-flow separation plus capabilities. System-level defense, not model hardening. |
| P1 | Debenedetti et al., *AgentDojo* (NeurIPS 2024 D&B) | [2406.13352](https://arxiv.org/abs/2406.13352) | 30 min | Dynamic PI benchmark measuring utility vs. attack success. |
| P1 | Zhan et al., *InjecAgent* (ACL Findings 2024) | [2403.02691](https://arxiv.org/abs/2403.02691) | 30 min | Indirect-PI benchmark: direct harm vs. data exfiltration. |
| P1 | Beurer-Kellner et al., *Design Patterns for Securing LLM Agents against Prompt Injections* (2025) | [2506.08837](https://arxiv.org/abs/2506.08837) | 40 min | Design patterns such as action-selector, plan-then-execute, LLM map-reduce, dual LLM, code-then-execute, and context-minimization *(the list is from memory; check §3)*. Very interview-friendly. |
| P1 | Marchand et al., *Quantifying Frontier LLM Capabilities for Container Sandbox Escape* (SandboxEscapeBench; ICML 2026) | [2603.02277](https://arxiv.org/abs/2603.02277) | 30 min | Can an agent with shell access break out of a container? Directly relevant to Codex sandboxing. |
| P1 | Korbak et al., *Chain of Thought Monitorability* (2025) | [2507.11473](https://arxiv.org/abs/2507.11473) | 30 min | CoT as a fragile safety signal. Context for "monitor the agent's reasoning". |
| P2 | Yan, *Fault-Tolerant Sandboxing for AI Coding Agents* (Dec 2025) | [2512.12806](https://arxiv.org/abs/2512.12806) | 20 min | Transactional rollback for agent side effects. |
| P2 | Rabin et al., *SandboxEval* (2025) | [2504.00018](https://arxiv.org/abs/2504.00018) | 20 min | Securing test environments for untrusted code. |

## (h) Systems and inference infrastructure

| Tier | Paper | Link | Time | Why it matters |
|---|---|---|---|---|
| **P0** | Kwon et al., *PagedAttention / vLLM* (SOSP 2023) | [2309.06180](https://arxiv.org/abs/2309.06180) · [summary](summaries/pagedattention-vllm.md) | 60 min | KV-cache paging. Explains serving cost, prefix sharing, and why prompt caching exists. |
| **P0** | Liu et al., *Lost in the Middle* (TACL 2024) | [2307.03172](https://arxiv.org/abs/2307.03172) · [summary](summaries/lost-in-the-middle.md) | 40 min | U-shaped context use. Justifies where harnesses put instructions and tool output. |
| P1 | Zheng et al., *SGLang / RadixAttention* (NeurIPS 2024) | [2312.07104](https://arxiv.org/abs/2312.07104) | 45 min | Radix-tree prefix cache, the reason agent loops with stable prefixes are cheap. |
| P1 | Dao et al., *FlashAttention* (NeurIPS 2022) | [2205.14135](https://arxiv.org/abs/2205.14135) | 45 min | IO-aware exact attention through tiling. |
| P1 | Leviathan et al., *Fast Inference via Speculative Decoding* (ICML 2023) | [2211.17192](https://arxiv.org/abs/2211.17192) | 30 min | Draft-then-verify, lossless speedup. |
| P1 | Yu et al., *Orca: Continuous (iteration-level) batching* (OSDI 2022) **[non-arXiv]** | https://www.usenix.org/conference/osdi22/presentation/yu (verified via search) | 40 min | Iteration-level scheduling plus selective batching. Reported 36.9× throughput vs. FasterTransformer on GPT-3 175B. |
| P1 | Liu et al., *Context as a Tool: Context Management for Long-Horizon SWE-Agents* (Dec 2025) | [2512.22087](https://arxiv.org/abs/2512.22087) | 30 min | Context compression as an agent-callable tool (see Codex's `new_context_window` / `get_context_remaining` tools). |
| P2 | Dao, *FlashAttention-2* (2023) | [2307.08691](https://arxiv.org/abs/2307.08691) | 30 min | Better parallelism and work partitioning. |
| P2 | Chen et al., *Speculative Sampling* (DeepMind, 2023) | [2302.01318](https://arxiv.org/abs/2302.01318) | 20 min | Concurrent derivation of speculative decoding. |
| P2 | Jiang et al., *LLMLingua* (EMNLP 2023) | [2310.05736](https://arxiv.org/abs/2310.05736) | 30 min | Token-level prompt compression with a small LM. |

---

## Mapping to the Codex repo (where to look while reading)

| Concept | Paper(s) | Codex location (paths relative to `codex-rs/`) |
|---|---|---|
| Sample → tool call → observe → repeat | ReAct | `core/src/session/turn.rs` (`run_turn`), `core/src/tasks/regular.rs` |
| Agent-computer interface, edit format | SWE-agent, Aider | `apply-patch/`, `core/src/tools/handlers/apply_patch*.rs`, `core/gpt_5_2_prompt.md` |
| Stateful shell / PTY sessions | SWE-agent, Terminal-Bench | `core/src/unified_exec/`, `core/src/tools/handlers/unified_exec.rs` |
| Code as action | CodeAct | `code-mode*/`, `core/src/tools/code_mode/` (JS executed in V8, can call tools) |
| Context compaction / memory | MemGPT, Lost in the Middle, Context-as-a-Tool | `core/src/compact*.rs`, `prompts/templates/compact/prompt.md`, `core/src/tools/handlers/new_context_window.rs`, `memories/` |
| Repo instructions | (practice) | `core/src/agents_md.rs` (AGENTS.md scoping rules in the model prompt) |
| Planning | ReAct, Plan-and-Execute | `core/src/tools/handlers/plan.rs` (`update_plan`) |
| Sandbox / approvals | CaMeL, Greshake, SandboxEscapeBench | `sandboxing/` (Seatbelt, bwrap), `linux-sandbox/` (seccomp), `execpolicy/`, `core/src/tools/approvals.rs`, `core/src/guardian/` |
| Multi-agent | MAST, AutoGen | `core/src/tools/handlers/multi_agents*.rs`, `agent-roles/`, `message-board*/` |
| Deferred/searchable tools | Gorilla, ToolLLM, BFCL | `core/src/tools/handlers/tool_search.rs` |
| Retry on transient errors | (systems) | `core/src/responses_retry.rs` |
