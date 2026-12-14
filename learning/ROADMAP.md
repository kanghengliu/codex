# Roadmap: from "uses agents" to "builds agents" in 8 weeks

## North-star goal

> Walk into an AI-agent engineering interview and (1) whiteboard a production coding agent down to the
> sandbox syscalls, (2) live-code a working tool-calling loop in under an hour, (3) defend design decisions
> with **numbers from your own benchmark**, and (4) discuss the field (papers, competing systems, infra) fluently.

## Phases, goals and exit criteria

| Phase | Weeks | Goal | Exit criteria (you can…) | Milestones |
|---|---|---|---|---|
| **1. Foundations** | 1–2 | Understand and build the core loop and model I/O | …draw Codex's SQ/EQ architecture from memory; explain session/turn/step; write an SSE parser and retrying client from scratch; run your agent against a real model with a shell tool | M0–M3 |
| **2. Safety & editing** | 3–4 | Make the agent *trustworthy* on a real machine | …explain apply_patch vs other edit formats with evidence; explain Landlock/seccomp/namespaces; answer the "malicious README" question layer by layer; show a passing injection-trap test | M4–M6 |
| **3. Scale & rigor** | 5–6 | Long sessions and *measured* quality | …explain compaction design and its failure modes; resume after kill -9; present a benchmark table with pass@k/pass^k, tokens, cost, and 2 ablations | M7–M9 |
| **4. Platform & polish** | 7–8 | Extensibility, orchestration, interview readiness | …implement MCP by hand; argue the multi-agent trade-off with your own data; deliver a 2-minute pitch, a 10-minute architecture talk, and 2 system designs at a senior bar | M10–M12 |

## Competency matrix (self-assess every Sunday, 0–3)

0 = never heard of it · 1 = can define it · 2 = can implement or explain trade-offs · 3 = can teach it and defend it under follow-ups

| Area | Week 0 | Week 2 | Week 4 | Week 6 | Week 8 | Target |
|---|---|---|---|---|---|---|
| Agent loop & protocol design | | | | | | 3 |
| Tool calling wire formats & streaming | | | | | | 3 |
| Tool/ACI design (shell, edit, truncation) | | | | | | 3 |
| Sandboxing & OS isolation | | | | | | 2–3 |
| Prompt injection & safety layering | | | | | | 3 |
| Context engineering & caching | | | | | | 3 |
| Compaction & memory | | | | | | 3 |
| Persistence / durability | | | | | | 2 |
| Evals & statistics | | | | | | 3 |
| Observability & cost | | | | | | 2 |
| MCP & extensibility | | | | | | 3 |
| Multi-agent orchestration | | | | | | 2–3 |
| Inference infra (KV, batching, caching) | | | | | | 2 |
| Training (RLHF/RLVR, environments) | | | | | | 1–2 |
| Browser/computer-use agents | | | | | | 2 |
| System design delivery | | | | | | 3 |

## Folder guide

| Folder | What's in it | When to use it |
|---|---|---|
| `daily/` | The daily loop, 40-day syllabus, progress tracker, flashcards, logs | **Every day: start here** |
| `replication/` | mini-codex spec: milestones, acceptance tests, Codex mapping | The Build block |
| `codex-deep-dives/` | 13 component analyses of this repo with path:line walkthroughs, trade-offs, interview Q&A, exercises | The Read & trace block |
| `landscape/` | opencode, Claude Code, Aider, OpenHands, SWE-agent…; browser agents; orchestration frameworks & protocols; patterns cheat sheet | Weeks 6–8, plus breadth |
| `papers/` | Tiered reading list, P0 paper summaries, PDF fetch script | Saturdays and the referenced days |
| `infra/` | Inference serving, API layer, sandboxes, evals and RL envs, system design scenarios | Days 6, 13, 17, 26–28, 37–38 |
| `interview/` | Role taxonomy, 120+ Q&A, 12 live-coding drills, system design, project pitch and story bank, mock scripts | Drill block, Sundays, week 8 |
| `MINDMAP.md` | Knowledge, Codex and interview mindmaps | Orientation, weekly review |

## Beyond the syllabus: things that get you hired

1. **Publish mini-codex publicly** with a strong README: an architecture diagram, a benchmark table and a demo GIF. Link it on your resume, and pin it on GitHub.
2. **Write 3 blog posts** from your logs. Suggested titles: *"What I learned re-implementing Codex's apply_patch"*, *"Measuring prompt-cache hit rate in a coding agent"*, *"Sandboxing an agent with bubblewrap: a threat-model walkthrough"*. Posts show you can communicate, and they get shared.
3. **Contribute upstream.** A merged PR to `openai/codex`, `anomalyco/opencode`, `browser-use`, or an MCP server is a strong signal. Read `docs/contributing.md` first (Codex has a CLA and is selective about external PRs). Docs fixes and bug reproductions with tests are realistic first contributions. This fork (`kanghengliu/codex`) is where you'd branch from.
4. **Budget.** Expect about $30–100 of API spend over 8 weeks if you use mid-tier models for development and run the bench sparingly. Use the `ScriptedModel` for all tests. Local models (Ollama/vLLM with a Qwen-coder-class model) work for the loop and tooling milestones, but tool-calling quality varies, so use a frontier model for bench numbers.
5. **Target list.** Keep a spreadsheet of companies (labs, coding-agent startups, agent-platform/infra startups, big-tech AI teams). For each, record which role type it hires (`interview/README.md` taxonomy), which of your projects maps to it, and one technical question you'd ask *them*.
6. **Tailor per role.** Agent product roles weigh the project deep dive and product sense. Infra roles weigh `infra/` and system design. Research-engineer roles weigh evals, RL and papers. Reorder weeks 6–8 accordingly.
7. **Keep current.** The field moves monthly. The "PR of the day" habit and the weekly paper in maintenance mode exist for exactly this.
