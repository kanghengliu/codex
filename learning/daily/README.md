# The daily loop

The same ~2.5 hour routine every study day. The **syllabus** (`syllabus.md`) tells you *what* goes into each block.
The loop tells you *how*. Consistency beats intensity, and a 90-minute "minimum day" is listed below.

```mermaid
flowchart LR
  A[1 · Recall<br/>15 min] --> B[2 · Read & trace<br/>40 min]
  B --> C[3 · Build<br/>60 min]
  C --> D[4 · Interview drill<br/>20 min]
  D --> E[5 · Log<br/>10 min]
  E -.next day.-> A
```

| Block | What you do | Rules |
|---|---|---|
| **1. Recall (15m)** | Without notes: answer yesterday's *Self-check* questions out loud, then 5 random questions from `../interview/01-question-bank.md`. | Mark each as ✅ / ⚠️ / ❌ in your log. Anything ❌ goes into `flashcards.md` and comes back in 3 days and again in 7. |
| **2. Read & trace (40m)** | Do the day's **Read** items. For Codex code, *trace*: open the file, follow one call path, and write the path:line chain in your log. | Never read code passively. Answer the question "what happens if this fails?" for at least one spot. |
| **3. Build (60m)** | Work on the day's **Build** deliverable in your `mini-codex` repo. | Write the test first when you can. Commit at the end, even if it's WIP, with a meaningful message. |
| **4. Interview drill (20m)** | Do the day's **Drill**: explain a concept on a whiteboard or in a voice memo, answer listed questions, or (Fridays) a timed live-coding drill. | Speak out loud. A 2-minute recorded explanation is worth 20 minutes of rereading. |
| **5. Log (10m)** | Fill in today's entry (template below) in `mini-codex/LOG.md` or `learning/daily/log/`. | Write the *one sentence you'd say in an interview* about today's topic. |

**Weekly rhythm**
- **Mon–Fri:** syllabus days (5 per week, 8 weeks = 40 days).
- **Saturday (optional, 3–4h):** catch up the build, plus one paper from the P0 list.
- **Sunday (1.5h):** weekly review. Re-answer the week's self-check questions, run one mock-interview script from `../interview/05-mock-interview-scripts.md`, and update `progress.md`.

**Minimum day (when life happens, 90 min):** Recall 10m → Read 30m → Build 40m → Log 10m. Skip the drill. Never skip the log.

## Spaced repetition

Keep `flashcards.md` with one line per card: `Q :: A :: due-date`. Add every ❌ from Recall, and every "huh, interesting" from Read.
Review the due cards in the Recall block. If you prefer Anki, export the question bank. Each `### Q` heading in the interview files is one card.

## Daily log template

Copy this for each day:

```markdown
## Day NN — <title> — YYYY-MM-DD
**Recall:** ✅ 4 ⚠️ 2 ❌ 1 (→ flashcards: ...)
**Trace:** <file:line> → <file:line> → <file:line>  (what I learned: ...)
**Built:** <commit sha> — <what works now> / <what's broken>
**Tests:** <n passing> / <n total>
**Drill:** <question> — <self-grade 1-5> — <what I'd say better>
**Interview sentence:** "<one crisp sentence>"
**Tomorrow's blocker / question:** ...
```

## Using Claude Code as a study partner

This fork includes a project skill at `.claude/skills/study-day/`. In Claude Code, run **`/study-day`** from the repo root. It reads `learning/daily/progress.md`, finds your next day, quizzes you on the Recall block, points you at the files to trace, reviews your build at the end, and updates progress. You can also ask it for "a mock interview on Day 14's topics".
