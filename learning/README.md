# AI Agent Engineering: an interview-oriented study kit

A self-contained curriculum built on top of this fork of [openai/codex](https://github.com/openai/codex),
extended to the wider agent ecosystem (opencode, Claude Code, Aider, OpenHands, browser and computer-use agents,
orchestration frameworks, inference and sandbox infra, evals, and papers).

**How to use it:** 2–2.5 hours a day, 5 days a week, for 8 weeks. Each day you read real code, build one
piece of your own agent (`mini-codex`), and practice saying it out loud the way an interviewer will ask.

```
learning/
├── README.md               ← you are here
├── ROADMAP.md              ← phases, goals, exit criteria, competency matrix, career extras
├── MINDMAP.md              ← knowledge / Codex / interview mindmaps (mermaid)
├── daily/
│   ├── README.md           ← the repeatable daily loop + log template
│   ├── syllabus.md         ← 40 days: learning points, reads, build, drill, self-check
│   ├── progress.md         ← tracker (also updated by /study-day)
│   ├── flashcards.md       ← spaced repetition
│   └── log/                ← one file per day
├── replication/README.md   ← mini-codex: 13 milestones with acceptance tests + Codex mapping
├── codex-deep-dives/       ← 00 architecture map + 12 component teardowns (path:line, trade-offs, Q&A)
├── landscape/              ← coding agents, browser agents, orchestration & protocols, patterns cheat sheet
├── papers/                 ← tiered reading list, P0 summaries, fetch_papers.sh
├── infra/                  ← inference, API layer, sandboxes, evals/RL, system design scenarios
└── interview/              ← question bank, live-coding drills, system design, story bank, mock scripts
```

## Start today (Day 1)

1. Read `ROADMAP.md` (10 min) and fill in the "Week 0" column of the competency matrix.
2. Open `daily/syllabus.md` → **Day 1**.
3. Or let Claude Code coach you. From the repo root, run `claude` and type **`/study-day`**.

## Keep the fork current

```bash
git fetch origin                       # upstream openai/codex
git checkout main && git merge --ff-only origin/main && git push fork main
git checkout learning-path && git rebase main   # learning/ never conflicts with upstream code
```

The `path:line` references in `codex-deep-dives/` were taken from upstream commit `35f04c93ba` (Dec 2026).
Codex moves fast, so if a line has moved, search for the symbol name. Spotting *what* changed and *why* is a useful exercise in itself.
