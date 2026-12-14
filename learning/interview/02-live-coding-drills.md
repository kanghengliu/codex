# 02 — Live Coding Drills (12 timed practicals)

These mirror the "LLM-practical" round: build something agent-shaped, end-to-end, in 45-90
minutes, while narrating trade-offs. All reference solutions are Python 3.11+ sketches. They are
deliberately compact and interview-sized, not production code.

## Ground rules

- **Timer on. No AI assistant** on the first attempt (some interviews allow one; practice without
  first, then do a second pass *with* one while narrating your review of its output).
- Use a real **OpenAI-compatible endpoint** for drills that call a model: OpenAI, OpenRouter, or a
  local server (`vllm serve ...` or Ollama's `/v1` endpoint). Set:
  ```bash
  export OPENAI_BASE_URL=https://api.openai.com/v1   # or http://localhost:11434/v1
  export OPENAI_API_KEY=...
  export MODEL=gpt-4.1-mini                           # any tool-calling model
  pip install openai httpx pytest
  ```
- Hints are progressive: read one, try for 5 minutes, then read the next.
- After each drill, write in your log: time taken, what you got stuck on, one thing the reference
  does better, one thing yours does better.
- What interviewers grade (all drills): works end-to-end > correct edge cases > clean structure >
  narration of trade-offs > tests.

| # | Drill | Time | Codex analogue (`codex-rs/`) |
|---|---|---|---|
| 1 | Minimal tool-calling agent loop | 60 | `core/src/session/turn.rs` |
| 2 | Streaming SSE parser with partial JSON tool args | 60 | `codex-api/`, `utils/stream-parser/`, `core/src/tools/registry.rs` (arg diffs) |
| 3 | apply_patch-style edit tool with fuzzy matching | 75 | `apply-patch/src/parser.rs`, `seek_sequence.rs` |
| 4 | Bash tool with timeout + head/tail truncation | 45 | `core/src/unified_exec/`, `utils/head-tail-buffer/` |
| 5 | Conversation compaction | 60 | `core/src/compact.rs`, `prompts/templates/compact/prompt.md` |
| 6 | Parallel tool calls with ordering guarantees | 45 | `core/src/tools/parallel.rs` |
| 7 | Retry with backoff + jitter + idempotency keys | 45 | `core/src/responses_retry.rs` |
| 8 | Minimal MCP stdio server and client | 90 | `codex-mcp/`, `rmcp-client/` |
| 9 | Prompt-cache-aware message builder + LRU prefix cache sim | 45 | `core/src/context_manager/normalize.rs` |
| 10 | Tiny eval harness with pass@k | 60 | (eval infra; see SWE-bench, tau-bench) |
| 11 | Todo/plan tool | 45 | `core/src/tools/handlers/plan.rs` |
| 12 | Sub-agent spawner with context isolation | 75 | `core/src/agent/`, `tools/handlers/multi_agents*.rs` |

---

## Drill 1 — Minimal tool-calling agent loop (60 min)

### Spec
Build a CLI agent `python agent.py "question"` that answers questions about a local directory using
three tools: `list_dir(path)`, `read_file(path, start_line?, end_line?)`, `grep(pattern, path?)`.
Requirements:
1. Uses the Chat Completions API with native tool calling against `$OPENAI_BASE_URL`.
2. Max 15 steps. Stops when the model replies without tool calls.
3. Tool errors are returned to the model as tool results, never crash the loop.
4. Every tool call ID receives exactly one tool result.
5. Paths are confined to a root directory (reject `..` escapes).
6. Tool outputs capped at 8,000 characters.
7. Prints a one-line trace per tool call.

### Starter skeleton
```python
import json, os, sys, pathlib, re
from openai import OpenAI

ROOT = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else ".").resolve()
client = OpenAI()
MODEL = os.environ.get("MODEL", "gpt-4.1-mini")
TOOLS = [...]          # TODO: JSON schemas

def safe_path(p: str) -> pathlib.Path: ...
def list_dir(path: str = ".") -> str: ...
def read_file(path: str, start_line: int = 1, end_line: int | None = None) -> str: ...
def grep(pattern: str, path: str = ".") -> str: ...

def run(question: str) -> str:
    messages = [{"role": "system", "content": "..."}, {"role": "user", "content": question}]
    # TODO loop
```

### Hints
1. The assistant message with `tool_calls` must be appended to history *before* the tool results.
2. `json.loads(call.function.arguments)` can fail, so catch it and return the error as the tool result.
3. `safe_path`: `(ROOT / p).resolve()` then check `ROOT in resolved.parents or resolved == ROOT`.
4. For grep, walk files with `rglob`, skip binaries (try/except `UnicodeDecodeError`), and cap matches.
5. If you hit the step budget, return a message saying so rather than raising.

### Reference solution sketch
```python
import json, os, sys, pathlib, re
from openai import OpenAI

ROOT = pathlib.Path(sys.argv[2] if len(sys.argv) > 2 else ".").resolve()
client = OpenAI()
MODEL = os.environ.get("MODEL", "gpt-4.1-mini")
MAX_STEPS, MAX_OUT = 15, 8000

def fn(name, desc, props, required=()):
    return {"type": "function", "function": {"name": name, "description": desc,
            "parameters": {"type": "object", "properties": props,
                           "required": list(required), "additionalProperties": False}}}

TOOLS = [
    fn("list_dir", "List entries of a directory relative to the repo root. Use first to orient.",
       {"path": {"type": "string", "description": "Relative path, default '.'"}}),
    fn("read_file", "Read a text file (1-indexed inclusive line range). Prefer ranges for big files.",
       {"path": {"type": "string"}, "start_line": {"type": "integer"}, "end_line": {"type": "integer"}},
       ["path"]),
    fn("grep", "Regex search across files under path. Returns path:line:text, max 100 matches.",
       {"pattern": {"type": "string"}, "path": {"type": "string"}}, ["pattern"]),
]

class ToolError(Exception): ...

def safe_path(p: str) -> pathlib.Path:
    r = (ROOT / p).resolve()
    if r != ROOT and ROOT not in r.parents:
        raise ToolError(f"path {p!r} escapes the workspace root")
    return r

def cap(s: str) -> str:
    if len(s) <= MAX_OUT: return s
    h = MAX_OUT // 2
    return s[:h] + f"\n...[{len(s) - MAX_OUT} chars omitted]...\n" + s[-h:]

def list_dir(path="."):
    d = safe_path(path)
    if not d.is_dir(): raise ToolError(f"{path} is not a directory; use read_file for files")
    return "\n".join(sorted(e.name + ("/" if e.is_dir() else "") for e in d.iterdir()))

def read_file(path, start_line=1, end_line=None):
    f = safe_path(path)
    if not f.is_file(): raise ToolError(f"{path} not found; use list_dir or grep to locate it")
    lines = f.read_text(errors="replace").splitlines()
    end = min(end_line or len(lines), len(lines))
    return "\n".join(f"{i}\t{lines[i-1]}" for i in range(max(1, start_line), end + 1))

def grep(pattern, path="."):
    rx = re.compile(pattern)   # re.error propagates as a tool error
    out = []
    for f in sorted(safe_path(path).rglob("*")):
        if not f.is_file() or any(part.startswith(".") for part in f.relative_to(ROOT).parts):
            continue
        try:
            for i, line in enumerate(f.read_text().splitlines(), 1):
                if rx.search(line):
                    out.append(f"{f.relative_to(ROOT)}:{i}:{line.strip()[:200]}")
                    if len(out) >= 100: return "\n".join(out) + "\n[truncated at 100 matches]"
        except (UnicodeDecodeError, PermissionError):
            continue
    return "\n".join(out) or "no matches"

IMPL = {"list_dir": list_dir, "read_file": read_file, "grep": grep}

def execute(call) -> str:
    try:
        args = json.loads(call.function.arguments or "{}")
    except json.JSONDecodeError as e:
        return f"ERROR: arguments were not valid JSON ({e}). Retry with valid JSON."
    f = IMPL.get(call.function.name)
    if f is None:
        return f"ERROR: unknown tool {call.function.name}. Available: {list(IMPL)}"
    try:
        return cap(f(**args))
    except TypeError as e:          # wrong/missing params
        return f"ERROR: bad arguments: {e}"
    except (ToolError, re.error, OSError) as e:
        return f"ERROR: {e}"

def run(question: str) -> str:
    messages = [
        {"role": "system", "content": f"You answer questions about the code in {ROOT}. "
         "Use tools to look before answering. Cite file:line. Be concise."},
        {"role": "user", "content": question},
    ]
    for step in range(MAX_STEPS):
        resp = client.chat.completions.create(model=MODEL, messages=messages, tools=TOOLS)
        msg = resp.choices[0].message
        messages.append(msg.model_dump(exclude_none=True))   # keep tool_calls in history
        if not msg.tool_calls:
            return msg.content or ""
        for call in msg.tool_calls:
            out = execute(call)
            print(f"[{step}] {call.function.name}({call.function.arguments[:80]}) -> {len(out)} chars",
                  file=sys.stderr)
            messages.append({"role": "tool", "tool_call_id": call.id, "content": out})
    return f"Stopped after {MAX_STEPS} steps without a final answer."

if __name__ == "__main__":
    print(run(sys.argv[1]))
```

### Talking points / follow-ups
- *"Why return errors as strings?"* So the model can recover. Crashing loses the session, and
  silent drops break the call-ID invariant (the API will reject the next request).
- *"How would you add streaming?"* See drill 2. *"Parallel calls?"* See drill 6.
- *"What's missing for production?"* Token-budget compaction, cancellation, persistence, a sandbox,
  output truncation by tokens not chars, and retries (drill 7).
- Codex's version of this loop is `core/src/session/turn.rs`, whose doc comment describes exactly
  "sample → function calls → execute → feed outputs back; a message-only response ends the turn."

---

## Drill 2 — Streaming SSE parser with partial JSON tool args (60 min)

### Spec
Write a parser that consumes a raw byte stream of **SSE** events from an OpenAI-style streaming
Chat Completions response (`data: {...}\n\n`, terminated by `data: [DONE]`) and produces:
1. Text deltas as they arrive (yielded for display).
2. Tool calls assembled from fragments: deltas arrive as
   `choices[0].delta.tool_calls[i] = {index, id?, function: {name?, arguments: "<fragment>"}}`.
   Multiple tool calls can be interleaved by `index`.
3. A "best-effort partial parse" of in-progress arguments, so a UI can show e.g. the `path` of an
   edit before the arguments finish streaming.
4. Robustness: chunks may split anywhere (mid-line, mid-UTF-8 character), `\r\n` line endings,
   comment lines starting with `:`, multi-line `data:` fields.

Do it without the SDK; feed it bytes.

### Starter skeleton
```python
from dataclasses import dataclass, field
from typing import Iterator, Iterable

@dataclass
class ToolCallAcc:
    index: int
    id: str | None = None
    name: str = ""
    arguments: str = ""

class SSEDecoder:
    def feed(self, chunk: bytes) -> list[str]: ...   # returns complete event data payloads

def partial_json(s: str): ...                       # best-effort parse of incomplete JSON

def stream_events(chunks: Iterable[bytes]) -> Iterator[tuple[str, object]]: ...
```

### Hints
1. Use `codecs.getincrementaldecoder("utf-8")()` so multi-byte characters split across chunks decode correctly.
2. Buffer text, split on blank lines (`\n\n` after normalizing `\r\n`). Per event, join all
   `data:` lines with `\n`. Ignore lines starting with `:`.
3. Accumulate tool calls in a dict keyed by `index`. `id` and `name` arrive once, and arguments are
   concatenated.
4. Partial JSON: try `json.loads`. If it fails, close open strings, objects, and arrays by scanning
   with a stack, drop a trailing `,` or a dangling key, and retry. Return `None` if still invalid.

### Reference solution sketch
```python
import codecs, json
from dataclasses import dataclass
from typing import Iterable, Iterator

@dataclass
class ToolCallAcc:
    index: int
    id: str | None = None
    name: str = ""
    arguments: str = ""

class SSEDecoder:
    def __init__(self):
        self._dec = codecs.getincrementaldecoder("utf-8")()
        self._buf = ""

    def feed(self, chunk: bytes) -> list[str]:
        self._buf += self._dec.decode(chunk)
        self._buf = self._buf.replace("\r\n", "\n").replace("\r", "\n")
        events = []
        while "\n\n" in self._buf:
            raw, self._buf = self._buf.split("\n\n", 1)
            data_lines = []
            for line in raw.split("\n"):
                if not line or line.startswith(":"):
                    continue
                field, _, value = line.partition(":")
                if value.startswith(" "): value = value[1:]
                if field == "data":
                    data_lines.append(value)
                # 'event', 'id', 'retry' fields ignored for this API
            if data_lines:
                events.append("\n".join(data_lines))
        return events

def partial_json(s: str):
    """Best-effort parse of a JSON prefix. Returns None if hopeless."""
    try:
        return json.loads(s)
    except json.JSONDecodeError:
        pass
    stack, in_str, esc = [], False, False
    for ch in s:
        if in_str:
            if esc: esc = False
            elif ch == "\\": esc = True
            elif ch == '"': in_str = False
        elif ch == '"': in_str = True
        elif ch in "{[": stack.append("}" if ch == "{" else "]")
        elif ch in "}]" and stack: stack.pop()
    fixed = s
    if esc: fixed = fixed[:-1]            # dangling backslash
    if in_str: fixed += '"'
    fixed = fixed.rstrip()
    # drop a trailing comma or a key without a value: {"a": 1, "b"  /  {"a":
    for _ in range(2):
        if fixed.endswith(","): fixed = fixed[:-1]
        elif fixed.endswith(":"):
            fixed = fixed[:fixed.rfind('"', 0, fixed.rfind('"'))].rstrip().rstrip(",")
    candidate = fixed + "".join(reversed(stack))
    try:
        return json.loads(candidate)
    except json.JSONDecodeError:
        return None

def stream_events(chunks: Iterable[bytes]) -> Iterator[tuple[str, object]]:
    """Yields ("text", str), ("tool_progress", (index, name, partial_args)),
    and finally ("done", {"text": ..., "tool_calls": [...], "finish_reason": ...})."""
    dec, calls, text, finish = SSEDecoder(), {}, [], None
    for chunk in chunks:
        for data in dec.feed(chunk):
            if data.strip() == "[DONE]":
                break
            obj = json.loads(data)
            if not obj.get("choices"):       # e.g. usage-only chunk
                continue
            choice = obj["choices"][0]
            delta = choice.get("delta", {})
            finish = choice.get("finish_reason") or finish
            if delta.get("content"):
                text.append(delta["content"])
                yield "text", delta["content"]
            for tc in delta.get("tool_calls") or []:
                acc = calls.setdefault(tc["index"], ToolCallAcc(tc["index"]))
                acc.id = tc.get("id") or acc.id
                fn = tc.get("function") or {}
                acc.name += fn.get("name") or ""
                if fn.get("arguments"):
                    acc.arguments += fn["arguments"]
                    yield "tool_progress", (acc.index, acc.name, partial_json(acc.arguments))
    final = []
    for acc in sorted(calls.values(), key=lambda a: a.index):
        try:
            args = json.loads(acc.arguments or "{}")
            final.append({"id": acc.id, "name": acc.name, "arguments": args})
        except json.JSONDecodeError as e:
            final.append({"id": acc.id, "name": acc.name, "arguments_error": str(e),
                          "raw_arguments": acc.arguments})
    yield "done", {"text": "".join(text), "tool_calls": final, "finish_reason": finish}

# --- tests ---------------------------------------------------------------
def _sse(obj): return f"data: {json.dumps(obj)}\n\n".encode()

def test_split_everywhere():
    events = [
        {"choices": [{"delta": {"content": "héllo "}}]},
        {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1",
            "function": {"name": "read_file", "arguments": '{"pa'}}]}}]},
        {"choices": [{"delta": {"tool_calls": [{"index": 1, "id": "c2",
            "function": {"name": "grep", "arguments": '{"pattern":"x"}'}}]}}]},
        {"choices": [{"delta": {"tool_calls": [{"index": 0,
            "function": {"arguments": 'th": "a.py"}'}}]}}]},
        {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
    ]
    raw = b"".join(_sse(e) for e in events) + b": keepalive\n\ndata: [DONE]\n\n"
    chunks = [raw[i:i+3] for i in range(0, len(raw), 3)]   # splits mid-UTF-8, mid-line
    out = list(stream_events(chunks))
    done = out[-1][1]
    assert done["text"] == "héllo "
    assert [c["name"] for c in done["tool_calls"]] == ["read_file", "grep"]
    assert done["tool_calls"][0]["arguments"] == {"path": "a.py"}
    assert partial_json('{"path": "src/ma') == {"path": "src/ma"}
    assert partial_json('{"a": 1, "b":') == {"a": 1}
```

### Talking points
- Why partial parsing matters: UIs show "Editing src/main.rs..." early, and Codex streams tool
  argument diffs to clients (`registry.rs`: "Creates an optional consumer for streamed tool argument
  diffs"; `apply-patch/src/streaming_parser.rs` parses patches as they stream).
- Mid-stream disconnect: discard incomplete tool calls and retry the request, never execute a tool
  whose arguments didn't finish (`finish_reason` absent means incomplete).
- The Responses API uses typed events (`response.output_item.added`,
  `response.function_call_arguments.delta`, `response.completed`) instead of choice deltas. The
  same accumulator pattern applies, keyed by `item_id`/`output_index`.

---

## Drill 3 — apply_patch-style edit tool with fuzzy context matching (75 min)

### Spec
Implement `apply_patch(patch_text, root) -> str` supporting this format (a simplified Codex
`apply_patch` grammar):
```
*** Begin Patch
*** Add File: path/new.py
+line 1
+line 2
*** Update File: path/existing.py
@@ def foo():
 context line
-old line
+new line
 context line
*** Delete File: path/old.py
*** End Patch
```
Rules:
1. No line numbers. Hunks are located by their context and removed lines (the "old" block = context
   lines + `-` lines, in order). The optional `@@ <anchor>` text narrows the search to after
   the first line matching the anchor.
2. Matching tries, in order: exact, ignoring trailing whitespace, ignoring leading and trailing
   whitespace, then normalizing Unicode dashes and quotes. (This is exactly the strategy in
   `codex-rs/apply-patch/src/seek_sequence.rs`.)
3. Hunks within a file apply top to bottom, each searching after the previous hunk's position.
4. All-or-nothing: validate every hunk of every file first, then write. On failure, return an
   error that shows the hunk that failed and suggests re-reading the file.
5. Return a summary: `A path`, `M path`, `D path`.

### Starter skeleton
```python
from dataclasses import dataclass, field
import pathlib

@dataclass
class Hunk:
    anchor: str | None
    old: list[str] = field(default_factory=list)
    new: list[str] = field(default_factory=list)

@dataclass
class FileOp:
    kind: str           # "add" | "update" | "delete"
    path: str
    hunks: list[Hunk] = field(default_factory=list)
    content: list[str] = field(default_factory=list)

class PatchError(Exception): ...

def parse_patch(text: str) -> list[FileOp]: ...
def seek_sequence(lines, pattern, start) -> int | None: ...
def apply_patch(text: str, root: pathlib.Path) -> str: ...
```

### Hints
1. Parse line by line with a small state machine. Lines inside an update hunk start with
   `' '`, `'-'`, or `'+'`. A blank line inside a hunk is usually a context line whose leading space
   got stripped, so treat `""` as `" "`.
2. `old = [l[1:] for l in hunk if l[0] in " -"]`, `new = [l[1:] for l in hunk if l[0] in " +"]`.
3. Replace `lines[i:i+len(old)]` with `new`, then advance the cursor to `i + len(new)`.
4. For all-or-nothing, compute new contents for every file in memory, then write.
5. A pure-addition hunk (old is empty) with no anchor: append at the end of the file.

### Reference solution sketch
```python
from dataclasses import dataclass, field
import pathlib

class PatchError(Exception): ...

@dataclass
class Hunk:
    anchor: str | None
    old: list[str] = field(default_factory=list)
    new: list[str] = field(default_factory=list)

@dataclass
class FileOp:
    kind: str
    path: str
    hunks: list[Hunk] = field(default_factory=list)
    content: list[str] = field(default_factory=list)

def parse_patch(text: str) -> list[FileOp]:
    lines = text.strip().splitlines()
    if not lines or lines[0].strip() != "*** Begin Patch" or lines[-1].strip() != "*** End Patch":
        raise PatchError("patch must start with '*** Begin Patch' and end with '*** End Patch'")
    ops, cur, hunk = [], None, None
    for ln in lines[1:-1]:
        if ln.startswith("*** Add File: "):
            cur = FileOp("add", ln[14:].strip()); ops.append(cur); hunk = None
        elif ln.startswith("*** Delete File: "):
            cur = FileOp("delete", ln[17:].strip()); ops.append(cur); hunk = None
        elif ln.startswith("*** Update File: "):
            cur = FileOp("update", ln[17:].strip()); ops.append(cur); hunk = None
        elif cur is None:
            raise PatchError(f"unexpected line before any file header: {ln!r}")
        elif cur.kind == "add":
            if not ln.startswith("+"): raise PatchError(f"Add File lines must start with '+': {ln!r}")
            cur.content.append(ln[1:])
        elif cur.kind == "update":
            if ln.startswith("@@"):
                hunk = Hunk(anchor=ln[2:].strip() or None); cur.hunks.append(hunk)
                continue
            if hunk is None:                      # hunk without @@ header
                hunk = Hunk(anchor=None); cur.hunks.append(hunk)
            tag, body = (ln[:1] or " "), ln[1:]
            if tag not in " +-": raise PatchError(f"bad hunk line {ln!r}")
            if tag in " -": hunk.old.append(body)
            if tag in " +": hunk.new.append(body)
        else:
            raise PatchError(f"unexpected content after Delete File: {ln!r}")
    return ops

DASHES = dict.fromkeys(map(ord, "‐‑‒–—―−"), "-")
QUOTES = {**dict.fromkeys(map(ord, "‘’‚‛"), "'"),
          **dict.fromkeys(map(ord, "“”„‟"), '"'),
          **dict.fromkeys(map(ord, "   　"), " ")}
def _norm(s): return s.strip().translate(DASHES).translate(QUOTES)

PASSES = [lambda s: s, str.rstrip, str.strip, _norm]

def seek_sequence(lines: list[str], pattern: list[str], start: int) -> int | None:
    if not pattern: return start
    if len(pattern) > len(lines): return None
    for f in PASSES:                                   # strictest pass first, over the whole range
        pat = [f(p) for p in pattern]
        for i in range(start, len(lines) - len(pattern) + 1):
            if all(f(lines[i + j]) == pat[j] for j in range(len(pattern))):
                return i
    return None

def _apply_hunks(path: str, lines: list[str], hunks: list[Hunk]) -> list[str]:
    cursor = 0
    for n, h in enumerate(hunks, 1):
        if h.anchor:
            a = seek_sequence(lines, [h.anchor], cursor)
            if a is None:
                raise PatchError(f"{path}: hunk {n}: anchor {h.anchor!r} not found. Re-read the file.")
            cursor = a
        if not h.old:                                  # pure insertion
            at = cursor + 1 if h.anchor else len(lines)
            lines[at:at] = h.new; cursor = at + len(h.new); continue
        i = seek_sequence(lines, h.old, cursor)
        if i is None:
            preview = "\n".join(h.old[:6])
            raise PatchError(f"{path}: hunk {n} context not found:\n{preview}\n"
                             "The file may have changed; re-read it and regenerate the patch.")
        lines[i:i + len(h.old)] = h.new
        cursor = i + len(h.new)
    return lines

def apply_patch(text: str, root: pathlib.Path) -> str:
    root = root.resolve()
    def resolve(p):
        r = (root / p).resolve()
        if root not in r.parents: raise PatchError(f"{p}: outside workspace")
        return r
    plan, summary, seen = [], [], set()                # (path, new_text | None)
    for op in parse_patch(text):
        if op.path in seen:
            raise PatchError(f"{op.path}: appears twice; put all hunks under one header")
        seen.add(op.path)
        f = resolve(op.path)
        if op.kind == "add":
            if f.exists(): raise PatchError(f"{op.path}: already exists (use Update File)")
            plan.append((f, "\n".join(op.content) + "\n")); summary.append(f"A {op.path}")
        elif op.kind == "delete":
            if not f.exists(): raise PatchError(f"{op.path}: does not exist")
            plan.append((f, None)); summary.append(f"D {op.path}")
        else:
            if not f.exists(): raise PatchError(f"{op.path}: does not exist (use Add File)")
            original = f.read_text()
            new_lines = _apply_hunks(op.path, original.splitlines(), op.hunks)
            trailing = "\n" if original.endswith("\n") else ""
            plan.append((f, "\n".join(new_lines) + trailing)); summary.append(f"M {op.path}")
    for f, content in plan:                            # commit phase
        if content is None: f.unlink()
        else:
            f.parent.mkdir(parents=True, exist_ok=True); f.write_text(content)
    return "\n".join(summary)
```

### Tests to write (narrate these)
- Exact match; trailing-whitespace mismatch; indentation mismatch; smart quotes in the file vs ASCII in the patch.
- Two identical blocks in a file: the anchor selects the second one.
- Failure in the 2nd file leaves the 1st file untouched (atomicity).
- Path traversal `../../etc/passwd` rejected.

### Talking points
- Why no line numbers: models are bad at counting lines, and line numbers go stale after the first hunk.
- Why fuzzy *in passes*: a lenient match should never win over an exact one elsewhere. (Note the
  real `seek_sequence` scans the whole file at each strictness level before relaxing.)
- Danger of over-fuzzy matching: applying to the wrong place silently is worse than failing.
  Codex's leniency stops at whitespace and punctuation normalization.
- Real commit isn't atomic across files under crashes (you'd write temp files and rename). Mention it.
- Codex also exposes the patch through the sandbox/approval orchestrator, so writes outside the
  workspace require approval (`core/src/tools/runtimes/apply_patch.rs`).

---

## Drill 4 — Bash tool with timeout + head/tail truncation (45 min)

### Spec
Implement `run_bash(cmd, cwd, timeout_s=30, max_bytes=16_000) -> dict` that:
1. Runs `bash -lc cmd` in `cwd` with a clean-ish env (strip variables matching `*KEY*`, `*TOKEN*`, `*SECRET*`).
2. Merges stdout and stderr in arrival order.
3. Enforces a timeout. On timeout, kills the **whole process group** (so `sleep 100 &` children die too).
4. Keeps the first and last `max_bytes/2` bytes, counting omitted bytes, **without buffering the whole
   output in memory** (it might be 2GB).
5. Returns `{exit_code, timed_out, duration_ms, output, omitted_bytes}` and formats a model-facing string.

### Starter skeleton
```python
import os, signal, subprocess, time, re
from collections import deque

class HeadTail:
    def __init__(self, max_bytes): ...
    def write(self, b: bytes): ...
    def render(self) -> str: ...

def run_bash(cmd: str, cwd: str, timeout_s: float = 30, max_bytes: int = 16_000) -> dict: ...
```

### Hints
1. `subprocess.Popen(..., stdout=PIPE, stderr=STDOUT, start_new_session=True)` puts the child in
   a new process group, and then `os.killpg(proc.pid, SIGKILL)` kills the group.
2. Read in a loop with `os.read(fd, 65536)` plus `select` and a deadline, or use a reader thread.
3. HeadTail: fill head until full, then push to a tail `deque` of byte chunks and trim from the left
   while it's over budget, adding the trimmed size to `omitted`.
4. Decode with `errors="replace"` at render time (a split might land mid-character).

### Reference solution sketch
```python
import os, re, select, signal, subprocess, time

class HeadTail:
    """Same idea as codex-rs/utils/head-tail-buffer: stable prefix + most recent suffix."""
    def __init__(self, max_bytes: int):
        self.head_budget = max_bytes // 2
        self.tail_budget = max_bytes - self.head_budget
        self.head = bytearray()
        self.tail = bytearray()
        self.omitted = 0

    def write(self, b: bytes):
        room = self.head_budget - len(self.head)
        if room > 0:
            self.head += b[:room]; b = b[room:]
        if not b: return
        self.tail += b
        overflow = len(self.tail) - self.tail_budget
        if overflow > 0:
            del self.tail[:overflow]; self.omitted += overflow

    def render(self) -> str:
        h = self.head.decode(errors="replace")
        t = self.tail.decode(errors="replace")
        if self.omitted:
            return f"{h}\n\n[... {self.omitted} bytes omitted ...]\n\n{t}"
        return h + t

SECRET_RX = re.compile(r"KEY|TOKEN|SECRET|PASSWORD", re.I)

def run_bash(cmd, cwd, timeout_s=30, max_bytes=16_000):
    env = {k: v for k, v in os.environ.items() if not SECRET_RX.search(k)}
    env.update(PAGER="cat", GIT_PAGER="cat", TERM="dumb")   # avoid interactive pagers
    start = time.monotonic()
    proc = subprocess.Popen(["bash", "-lc", cmd], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            start_new_session=True)
    buf, fd, timed_out = HeadTail(max_bytes), proc.stdout.fileno(), False
    deadline = start + timeout_s
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            try: os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            break
        r, _, _ = select.select([fd], [], [], min(remaining, 0.5))
        if r:
            chunk = os.read(fd, 65536)
            if not chunk: break          # EOF: all writers (incl. grandchildren) closed the pipe
            buf.write(chunk)
    exit_code = proc.wait()
    return {"exit_code": None if timed_out else exit_code, "timed_out": timed_out,
            "duration_ms": int((time.monotonic() - start) * 1000),
            "output": buf.render(), "omitted_bytes": buf.omitted}

def format_for_model(r: dict) -> str:
    status = (f"TIMED OUT after {r['duration_ms']}ms (process group killed)" if r["timed_out"]
              else f"exit code {r['exit_code']}")
    return f"{status}; wall time {r['duration_ms']}ms\n--- output ---\n{r['output']}"
```

### Talking points
- Why the process group: `npm test` spawns children, and killing only the shell leaves orphans holding the pipe open, so your read loop would never see EOF.
- Why head+tail: compilers and test runners print the important part (the error, the summary) last.
  Codex caps unified-exec output at ~10k tokens by default (`DEFAULT_MAX_OUTPUT_TOKENS` in
  `core/src/unified_exec/mod.rs`) using `utils/head-tail-buffer/`.
- Tokens vs bytes: production caps should be in tokens (bytes/4 approximation is fine).
- This is not a sandbox. Real isolation needs namespaces or seccomp (bwrap), Seatbelt, or a VM. The
  env scrubbing is defense in depth, not containment.
- Interactive and long processes: Codex's `exec_command` returns after a yield time with a session
  handle and `write_stdin` continues it. Explain how you'd extend this function into that
  (keep the Popen in a dict keyed by session ID, and return the output produced so far).

---

## Drill 5 — Conversation compaction when > N tokens (60 min)

### Spec
Given a Chat Completions-style `messages` list (system, user, assistant with tool_calls, tool
results), implement `maybe_compact(messages, limit_tokens, summarize_fn) -> messages` that:
1. Estimates tokens (chars/4 is fine). If under 80% of `limit_tokens`, return unchanged.
2. Otherwise produces: `[system] + [summary as a user message prefixed with a handoff note] +
   [recent user messages verbatim, budgeted] + [the last K complete "turn groups"]`.
3. Never splits an assistant `tool_calls` message from its `tool` results (no orphans either way).
4. If one tool result alone is bigger than 25% of the limit, truncate that item (head/tail) instead of
   counting on summarization.
5. Is idempotent-ish: compacting an already compacted history doesn't nest summaries forever (a new
   summary replaces the old one).
6. `summarize_fn(messages) -> str` calls the model with a handoff prompt. Write that prompt.

### Starter skeleton
```python
SUMMARY_PREFIX = "[CONTEXT CHECKPOINT] Summary of earlier work (written by a previous instance):\n"

def est_tokens(m) -> int: ...
def group_turns(msgs) -> list[list[dict]]: ...    # atomic units: user msg | assistant+its tool results
def maybe_compact(messages, limit_tokens, summarize_fn, keep_groups=6) -> list[dict]: ...
```

### Hints
1. Group: an assistant message with `tool_calls` plus all following `tool` messages whose IDs match form one group.
2. Walk groups from the end, accumulating until you hit the "recent budget" (e.g., 30% of the limit).
3. User messages are short and carry intent, so keep the last few verbatim (Codex keeps user messages up
   to a 20k-token cap, `COMPACT_USER_MESSAGE_MAX_TOKENS` in `core/src/compact.rs`).
4. Detect a previous summary by its prefix and feed it into the new summarization.

### Reference solution sketch
```python
import json

SUMMARY_PREFIX = ("[CONTEXT CHECKPOINT] Another instance worked on this task before you and wrote "
                  "this handoff summary. Build on it; do not redo finished work:\n\n")

HANDOFF_PROMPT = """You are performing a context checkpoint. Write a handoff summary for another
model that will resume this task with no other memory. Include:
- The user's goal and all explicit constraints/preferences (quote them exactly).
- Decisions made and why; approaches tried that FAILED and why.
- Current state: files created/modified (paths), commands that work (build/test), key outputs.
- Exact identifiers that matter: paths, function names, error messages, IDs, versions.
- Remaining steps, in order, and the immediate next action.
Be concise and structured. Do not invent details."""
# Compare: codex-rs/prompts/templates/compact/prompt.md

def est_tokens(m: dict) -> int:
    return (len(json.dumps(m, ensure_ascii=False)) + 3) // 4

def head_tail(s: str, max_chars: int) -> str:
    if len(s) <= max_chars: return s
    h = max_chars // 2
    return s[:h] + f"\n[... {len(s) - max_chars} chars truncated during compaction ...]\n" + s[-h:]

def group_turns(msgs):
    groups, i = [], 0
    while i < len(msgs):
        m = msgs[i]
        if m["role"] == "assistant" and m.get("tool_calls"):
            ids = {c["id"] for c in m["tool_calls"]}
            g = [m]; i += 1
            while i < len(msgs) and msgs[i]["role"] == "tool" and msgs[i]["tool_call_id"] in ids:
                g.append(msgs[i]); i += 1
            answered = {t["tool_call_id"] for t in g[1:]}
            for missing in ids - answered:               # repair orphans defensively
                g.append({"role": "tool", "tool_call_id": missing, "content": "[no result recorded]"})
            groups.append(g)
        else:
            groups.append([m]); i += 1
    return groups

def maybe_compact(messages, limit_tokens, summarize_fn, recent_frac=0.3, user_keep_tokens=4000):
    total = sum(map(est_tokens, messages))
    if total < 0.8 * limit_tokens:
        return messages
    # 1) clamp single huge tool outputs first; this may be enough
    big = int(0.25 * limit_tokens) * 4
    clamped = [({**m, "content": head_tail(m["content"], big)}
                if m["role"] == "tool" and len(m.get("content") or "") > big else m)
               for m in messages]
    if sum(map(est_tokens, clamped)) < 0.8 * limit_tokens:
        return clamped
    system = [m for m in clamped if m["role"] == "system"][:1]
    body = [m for m in clamped if m["role"] != "system"]
    groups = group_turns(body)
    # 2) choose a recent tail of whole groups
    budget, tail, used = int(recent_frac * limit_tokens), [], 0
    for g in reversed(groups):
        t = sum(map(est_tokens, g))
        if used + t > budget and tail: break
        tail.insert(0, g); used += t
    older = [m for g in groups[:len(groups) - len(tail)] for m in g]
    if not older:
        return clamped                                       # nothing to summarize; caller must truncate
    # 3) summarize older part (includes any previous summary, which gets superseded)
    summary = summarize_fn([{"role": "system", "content": HANDOFF_PROMPT}] + older)
    # 4) keep recent *real* user messages from the older part verbatim (intent is precious)
    kept_users, ut = [], 0
    for m in reversed(older):
        if m["role"] == "user" and not str(m["content"]).startswith(SUMMARY_PREFIX):
            t = est_tokens(m)
            if ut + t > user_keep_tokens: break
            kept_users.insert(0, m); ut += t
    summary_msg = {"role": "user", "content": SUMMARY_PREFIX + summary}
    return system + kept_users + [summary_msg] + [m for g in tail for m in g]

def openai_summarize(msgs, client, model):
    flat = "\n\n".join(f"{m['role'].upper()}: {m.get('content') or json.dumps(m.get('tool_calls'))}"
                       for m in msgs[1:])
    r = client.chat.completions.create(model=model, messages=[
        {"role": "system", "content": msgs[0]["content"]},
        {"role": "user", "content": flat[-400_000:]}])     # guard the summarizer's own window
    return r.choices[0].message.content
```

### Talking points
- Codex's replacement-history assembly places the initial context "immediately before the last real
  user message" so the summary and recent content stay last (`core/src/compact.rs`,
  `insert_initial_context` placement doc comment). Explain why ordering matters (recency, cache).
- Trigger timing: compact *between* turns, or before a sampling request, never mid-tool-batch.
- The summary message role: a user-role message with a clear prefix is common, because some APIs
  restrict system messages to the start. Codex uses a `SUMMARY_PREFIX` text
  (`prompts/templates/compact/summary_prefix.md`).
- Remote compaction: OpenAI's Responses API can compact server-side and return an opaque compaction
  item (Codex `compact_remote*.rs`). Trade-off: less control, but the model provider can preserve
  latent state better than a text summary.
- How to evaluate: see Q73 in the question bank.

---

## Drill 6 — Parallel tool calls with asyncio and ordering guarantees (45 min)

### Spec
The model returns N tool calls in one response. Implement `execute_batch(calls, registry) -> list[result]` where:
1. Each tool declares `parallel_safe: bool`. Parallel-safe tools run concurrently. A non-parallel-safe
   tool runs **exclusively**: it waits for in-flight calls to finish, and no others start until it's done.
2. Calls are *started* in model order (a mutating call must not overtake an earlier call), but parallel-safe
   calls may *finish* in any order.
3. Results are returned in the original call order, one per call ID, including errors and timeouts.
4. Per-call timeout. Global cancellation (`asyncio.Event`) cancels in-flight calls and yields
   "cancelled" results for them and for not-yet-started calls.
5. Max concurrency of 8.

### Starter skeleton
```python
import asyncio
from dataclasses import dataclass
from typing import Awaitable, Callable

@dataclass
class Tool:
    fn: Callable[..., Awaitable[str]]
    parallel_safe: bool
    timeout_s: float = 30

class RWLock: ...   # implement: many readers or one writer, writer-preferring and FIFO-fair

async def execute_batch(calls: list[dict], registry: dict[str, Tool],
                        cancel: asyncio.Event) -> list[dict]: ...
```

### Hints
1. Model this exactly like Codex's `core/src/tools/parallel.rs`: an `RwLock` where parallel tools take
   a *read* guard and the rest take the *write* guard.
2. Ordering of starts: acquire locks sequentially in model order *before* spawning each task. Acquiring a
   write lock blocks until earlier readers release, and later calls queue behind it.
3. Python has no stdlib RWLock, so build one from an `asyncio.Condition` with a writer-waiting flag.
4. Cancellation: `asyncio.wait({task, cancel_wait}, return_when=FIRST_COMPLETED)`.

### Reference solution sketch
```python
import asyncio, json
from dataclasses import dataclass
from typing import Awaitable, Callable

@dataclass
class Tool:
    fn: Callable[..., Awaitable[str]]
    parallel_safe: bool
    timeout_s: float = 30

class RWLock:
    def __init__(self):
        self._cond = asyncio.Condition()
        self._readers = 0
        self._writer = False
        self._writers_waiting = 0

    async def acquire_read(self):
        async with self._cond:
            await self._cond.wait_for(lambda: not self._writer and self._writers_waiting == 0)
            self._readers += 1

    async def release_read(self):
        async with self._cond:
            self._readers -= 1
            self._cond.notify_all()

    async def acquire_write(self):
        async with self._cond:
            self._writers_waiting += 1
            await self._cond.wait_for(lambda: not self._writer and self._readers == 0)
            self._writers_waiting -= 1
            self._writer = True

    async def release_write(self):
        async with self._cond:
            self._writer = False
            self._cond.notify_all()

async def execute_batch(calls, registry, cancel: asyncio.Event, max_concurrency=8):
    lock, sem = RWLock(), asyncio.Semaphore(max_concurrency)
    results: list[dict | None] = [None] * len(calls)
    tasks = []

    async def run_one(i, call, tool, is_reader):
        try:
            args = json.loads(call["arguments"] or "{}")
            out = await asyncio.wait_for(tool.fn(**args), tool.timeout_s)
            results[i] = {"id": call["id"], "ok": True, "output": out}
        except asyncio.TimeoutError:
            results[i] = {"id": call["id"], "ok": False, "output": f"timed out after {tool.timeout_s}s"}
        except asyncio.CancelledError:
            results[i] = {"id": call["id"], "ok": False, "output": "cancelled by user"}
            raise
        except Exception as e:                     # tool errors are observations
            results[i] = {"id": call["id"], "ok": False, "output": f"error: {type(e).__name__}: {e}"}
        finally:
            sem.release()
            await (lock.release_read() if is_reader else lock.release_write())

    for i, call in enumerate(calls):
        if cancel.is_set(): break
        tool = registry.get(call["name"])
        if tool is None:
            results[i] = {"id": call["id"], "ok": False, "output": f"unknown tool {call['name']}"}
            continue
        # Acquire in model order -> starts are ordered; writers act as barriers.
        await (lock.acquire_read() if tool.parallel_safe else lock.acquire_write())
        await sem.acquire()
        tasks.append(asyncio.create_task(run_one(i, call, tool, tool.parallel_safe)))

    if tasks:
        cancel_wait = asyncio.create_task(cancel.wait())
        all_done = asyncio.gather(*tasks, return_exceptions=True)
        done, _ = await asyncio.wait({all_done, cancel_wait}, return_when=asyncio.FIRST_COMPLETED)
        if cancel_wait in done:
            for t in tasks: t.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
        cancel_wait.cancel()
    return [r or {"id": c["id"], "ok": False, "output": "cancelled before start"}
            for r, c in zip(results, calls)]

# demo
async def _demo():
    log = []
    async def read(path):  log.append(f"start read {path}"); await asyncio.sleep(0.1); log.append(f"end read {path}"); return path
    async def write(path): log.append(f"start write {path}"); await asyncio.sleep(0.05); log.append(f"end write {path}"); return "ok"
    reg = {"read": Tool(read, True), "write": Tool(write, False)}
    calls = [{"id": "1", "name": "read", "arguments": '{"path":"a"}'},
             {"id": "2", "name": "read", "arguments": '{"path":"b"}'},
             {"id": "3", "name": "write", "arguments": '{"path":"a"}'},
             {"id": "4", "name": "read", "arguments": '{"path":"c"}'}]
    res = await execute_batch(calls, reg, asyncio.Event())
    assert [r["id"] for r in res] == ["1", "2", "3", "4"]
    assert log.index("start write a") > log.index("end read b")   # write waited for readers
    assert log.index("start read c") > log.index("end write a")   # later read waited for write
```

### Talking points
- Why not just `gather` everything? A write racing a read of the same file returns inconsistent state,
  and the model reasons as if calls ran in order.
- Fine-grained alternative: per-resource locks (per file path), which give more parallelism but need the
  tool to declare its resources up front, which is hard for shell commands.
- The model's view: results are always returned in call order, so history is deterministic and
  cache-stable regardless of completion order.
- One subtle bug in naive versions: acquiring the semaphore *before* the lock can deadlock when
  the writer waits for readers that are waiting on the semaphore. Talk through acquisition order.

---

## Drill 7 — Retry with exponential backoff, jitter, and idempotency keys (45 min)

### Spec
1. `call_model_with_retry(request_fn, max_attempts=6)` that retries on 429/5xx/connection errors with
   capped exponential backoff and **full jitter**, honors `Retry-After` (seconds or HTTP date), never
   retries 400/401/403/404/422, and on a "context length exceeded" error raises a distinct
   `ContextOverflow` so the caller can compact.
2. `ToolCallLedger`: a side-effecting tool wrapper where each call gets an idempotency key
   `sha256(session_id, call_id)`. On retry after an ambiguous failure (timeout), it first checks the
   ledger or remote status, and it never performs the side effect twice.
3. A test with a fake clock that shows the delays are bounded and jittered, and a test showing a timed-out
   "charge" isn't double-charged.

### Starter skeleton
```python
import random, time, hashlib
from email.utils import parsedate_to_datetime

class RetryableError(Exception):
    def __init__(self, status, retry_after=None): ...
class FatalError(Exception): ...
class ContextOverflow(Exception): ...

def backoff_delay(attempt, base=0.5, cap=30.0, rng=random.random) -> float: ...
def call_model_with_retry(request_fn, max_attempts=6, sleep=time.sleep): ...
```

### Hints
1. Full jitter: `delay = rng() * min(cap, base * 2**attempt)`. It decorrelates clients better than "equal jitter."
2. A `Retry-After` header overrides backoff but should still be capped. Codex treats server advice as
   controlling timing "without extending configured retry limits" (`core/src/responses_retry.rs`).
3. For the ledger: store `key -> {"status": "pending" | "done", "result"}`. Write "pending" *before*
   performing the side effect (write-ahead).

### Reference solution sketch
```python
import hashlib, random, time
from email.utils import parsedate_to_datetime
from datetime import datetime, timezone

class RetryableError(Exception):
    def __init__(self, status: int | None, retry_after: str | None = None, msg=""):
        super().__init__(msg or f"retryable status={status}")
        self.status, self.retry_after = status, retry_after
class FatalError(Exception): ...
class ContextOverflow(Exception): ...

RETRYABLE = {408, 409, 429, 500, 502, 503, 504}

def classify(status: int | None, body: str) -> type[Exception]:
    if status is None: return RetryableError                     # connection reset, DNS, etc.
    if status == 400 and "context_length" in body: return ContextOverflow
    return RetryableError if status in RETRYABLE else FatalError

def backoff_delay(attempt: int, base=0.5, cap=30.0, rng=random.random) -> float:
    return rng() * min(cap, base * (2 ** attempt))                # full jitter

def parse_retry_after(v: str | None) -> float | None:
    if not v: return None
    try: return max(0.0, float(v))
    except ValueError:
        try: return max(0.0, (parsedate_to_datetime(v) - datetime.now(timezone.utc)).total_seconds())
        except (TypeError, ValueError): return None

def call_model_with_retry(request_fn, max_attempts=6, sleep=time.sleep, cap=30.0,
                          on_retry=lambda attempt, delay, err: None):
    for attempt in range(max_attempts):
        try:
            return request_fn()
        except RetryableError as e:
            if attempt == max_attempts - 1: raise
            advised = parse_retry_after(e.retry_after)
            delay = min(cap, advised) if advised is not None else backoff_delay(attempt, cap=cap)
            on_retry(attempt, delay, e)                            # surface "retrying in 4s" to UI
            sleep(delay)
        # FatalError / ContextOverflow propagate immediately

class ToolCallLedger:
    """Write-ahead ledger making side-effecting tools safe to retry."""
    def __init__(self, store: dict, check_remote):
        self.store, self.check_remote = store, check_remote       # check_remote(key) -> result|None

    @staticmethod
    def key(session_id: str, call_id: str) -> str:
        return hashlib.sha256(f"{session_id}:{call_id}".encode()).hexdigest()[:32]

    def run(self, session_id, call_id, effect):                    # effect(idempotency_key) -> result
        k = self.key(session_id, call_id)
        entry = self.store.get(k)
        if entry and entry["status"] == "done":
            return {"replayed": True, **entry["result"]}
        if entry and entry["status"] == "pending":                 # prior attempt outcome unknown
            remote = self.check_remote(k)
            if remote is not None:
                self.store[k] = {"status": "done", "result": remote}
                return {"reconciled": True, **remote}
            # remote says it never happened -> safe to perform (server also dedupes on key)
        self.store[k] = {"status": "pending"}
        result = effect(k)                                         # pass key to the API!
        self.store[k] = {"status": "done", "result": result}
        return result

# tests
def test_backoff_bounded():
    delays = []
    calls = iter([RetryableError(503)] * 4 + ["ok"])
    def req():
        x = next(calls)
        if isinstance(x, Exception): raise x
        return x
    assert call_model_with_retry(req, sleep=delays.append) == "ok"
    assert len(delays) == 4 and all(0 <= d <= min(30, 0.5 * 2**i) for i, d in enumerate(delays))

def test_no_double_charge():
    charges, store = {}, {}
    def charge(key):
        charges.setdefault(key, {"charge_id": f"ch_{len(charges)}"})   # server dedupes by key
        raise TimeoutError                                              # but client times out
    ledger = ToolCallLedger(store, check_remote=lambda k: charges.get(k))
    try: ledger.run("s1", "call_9", charge)
    except TimeoutError: pass
    r = ledger.run("s1", "call_9", charge)                              # model/harness retries
    assert r["reconciled"] and len(charges) == 1
```

### Talking points
- Retrying the *model* is safe. Retrying *tools* requires idempotency, which is the senior insight.
- Use a retry budget per turn as well, so slow 429 storms don't stall users for minutes. Show
  "reconnecting... (attempt 3/6)" in the UI.
- Streaming retries: if the stream dies after partial output, discard incomplete items. Codex
  preserves some terminal outcomes across retries (see `ResponsesStreamRetryState` doc comment in
  `core/src/responses_retry.rs`).
- Thundering herd: full jitter plus client-side concurrency limits (AIMD) for batch eval runners.

---

## Drill 8 — Minimal MCP stdio server and client (90 min)

### Spec
Implement, without an MCP SDK, a minimal MCP-over-stdio pair using JSON-RPC 2.0 with
newline-delimited JSON messages:
- **Server** (`server.py`) exposing two tools: `add(a, b)` and `read_note(name)` (reads from a dict).
  It handles `initialize` (returns `protocolVersion`, `capabilities: {tools: {}}`, `serverInfo`), the
  `notifications/initialized` notification, `tools/list`, `tools/call` (returning
  `{content: [{type: "text", text: ...}], isError: bool}`), and errors for unknown methods (`-32601`).
  It must log to **stderr only** (stdout is the protocol channel).
- **Client** (`client.py`) that spawns the server, performs the handshake, lists tools, converts them to
  OpenAI tool schemas with **namespaced names** (`notes__read_note`), and routes calls. It handles request
  IDs, timeouts, and the server dying.
- Bonus: plug the client into your Drill 1 agent.

### Starter skeleton
```python
# server.py
import sys, json
TOOLS = [...]
def handle(req: dict) -> dict | None: ...
for line in sys.stdin: ...

# client.py
import asyncio, json, itertools
class MCPClient:
    async def start(self, cmd: list[str]): ...
    async def request(self, method: str, params: dict | None = None, timeout=30): ...
    async def notify(self, method: str, params: dict | None = None): ...
    async def list_tools(self) -> list[dict]: ...
    async def call_tool(self, name: str, arguments: dict) -> str: ...
```

### Hints
1. Notifications have no `id` and must not get a response.
2. The client needs a background reader task that resolves `asyncio.Future`s in a `pending[id]` dict.
3. Distinguish protocol errors (JSON-RPC `error`) from tool errors (`result.isError: true`). The latter go
   back to the model as observations.
4. When the server process exits, fail all pending futures.

### Reference solution sketch
```python
# ---------------- server.py ----------------
import json, sys

NOTES = {"todo": "buy milk", "idea": "agent eval dashboard"}
PROTOCOL_VERSION = "2025-06-18"
TOOLS = [
    {"name": "add", "description": "Add two numbers.",
     "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
                     "required": ["a", "b"]}},
    {"name": "read_note", "description": "Read a note by name. Use list of names: " + ", ".join(NOTES),
     "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
]

def log(*a): print(*a, file=sys.stderr, flush=True)

def ok(id_, result): return {"jsonrpc": "2.0", "id": id_, "result": result}
def err(id_, code, msg): return {"jsonrpc": "2.0", "id": id_, "error": {"code": code, "message": msg}}
def text(t, is_error=False): return {"content": [{"type": "text", "text": t}], "isError": is_error}

def call_tool(name, args):
    if name == "add":
        return text(str(args["a"] + args["b"]))
    if name == "read_note":
        if args["name"] not in NOTES:
            return text(f"no note {args['name']!r}; available: {list(NOTES)}", is_error=True)
        return text(NOTES[args["name"]])
    raise KeyError(name)

def handle(req):
    method, id_ = req.get("method"), req.get("id")
    if id_ is None:                                   # notification
        log("notification", method); return None
    if method == "initialize":
        return ok(id_, {"protocolVersion": PROTOCOL_VERSION, "capabilities": {"tools": {}},
                        "serverInfo": {"name": "notes", "version": "0.1"}})
    if method == "tools/list":
        return ok(id_, {"tools": TOOLS})
    if method == "tools/call":
        p = req.get("params", {})
        try:
            return ok(id_, call_tool(p["name"], p.get("arguments", {})))
        except KeyError as e:
            return err(id_, -32602, f"unknown tool or missing argument: {e}")
        except Exception as e:                        # tool failure -> isError result
            return ok(id_, text(f"{type(e).__name__}: {e}", is_error=True))
    if method == "ping":
        return ok(id_, {})
    return err(id_, -32601, f"method not found: {method}")

if __name__ == "__main__":
    for line in sys.stdin:
        line = line.strip()
        if not line: continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            print(json.dumps(err(None, -32700, "parse error")), flush=True); continue
        resp = handle(req)
        if resp is not None:
            print(json.dumps(resp), flush=True)

# ---------------- client.py ----------------
import asyncio, itertools, json, sys

class MCPError(Exception): ...

class MCPClient:
    def __init__(self, server_name: str):
        self.server_name, self._ids, self._pending = server_name, itertools.count(1), {}

    async def start(self, cmd):
        self.proc = await asyncio.create_subprocess_exec(
            *cmd, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=sys.stderr)                         # let server logs pass through
        self._reader = asyncio.create_task(self._read_loop())
        init = await self.request("initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "mini-agent", "version": "0.1"}})
        self.server_info = init
        await self.notify("notifications/initialized")

    async def _read_loop(self):
        try:
            async for line in self.proc.stdout:
                msg = json.loads(line)
                fut = self._pending.pop(msg.get("id"), None)
                if fut and not fut.done():
                    if "error" in msg: fut.set_exception(MCPError(msg["error"]["message"]))
                    else: fut.set_result(msg["result"])
        finally:                                          # server died: fail everyone waiting
            for fut in self._pending.values():
                if not fut.done(): fut.set_exception(MCPError("server exited"))
            self._pending.clear()

    async def _send(self, msg):
        self.proc.stdin.write((json.dumps(msg) + "\n").encode())
        await self.proc.stdin.drain()

    async def request(self, method, params=None, timeout=30):
        id_ = next(self._ids)
        fut = asyncio.get_running_loop().create_future()
        self._pending[id_] = fut
        await self._send({"jsonrpc": "2.0", "id": id_, "method": method, "params": params or {}})
        try:
            return await asyncio.wait_for(fut, timeout)
        finally:
            self._pending.pop(id_, None)

    async def notify(self, method, params=None):
        await self._send({"jsonrpc": "2.0", "method": method, "params": params or {}})

    async def list_tools(self):
        return (await self.request("tools/list"))["tools"]

    async def openai_tools(self):
        return [{"type": "function", "function": {
                    "name": f"{self.server_name}__{t['name']}",       # namespacing avoids collisions
                    "description": t.get("description", ""),
                    "parameters": t.get("inputSchema", {"type": "object", "properties": {}})}}
                for t in await self.list_tools()]

    async def call_tool(self, name, arguments):
        res = await self.request("tools/call", {"name": name, "arguments": arguments})
        txt = "\n".join(c.get("text", f"[{c['type']} content]") for c in res.get("content", []))
        return ("ERROR: " if res.get("isError") else "") + txt

    async def close(self):
        self.proc.stdin.close()
        try: await asyncio.wait_for(self.proc.wait(), 2)
        except asyncio.TimeoutError: self.proc.kill()

async def main():
    c = MCPClient("notes")
    await c.start([sys.executable, "server.py"])
    print(await c.openai_tools())
    print(await c.call_tool("add", {"a": 2, "b": 3}))
    print(await c.call_tool("read_note", {"name": "nope"}))
    await c.close()

if __name__ == "__main__":
    asyncio.run(main())
```

### Talking points
- Transports: stdio (local, the server is a child process) vs streamable HTTP (remote, with OAuth and
  session IDs). Mention that the server can also send requests to the client (sampling, elicitation,
  roots), so a real client's read loop must handle incoming *requests* too. Codex handles elicitation in
  `core/src/elicitation.rs`.
- Security: tool descriptions from servers are untrusted prompt text (tool poisoning). Pin and hash
  them, and namespace names. Codex namespaces MCP tools and supports deferring them behind
  `tool_search` when there are many (`core/src/tools/router.rs`, `tools/handlers/tool_search.rs`).
- Startup latency: spawn and initialize servers concurrently at session start, and prewarm (Codex
  `core/src/session/mcp_prewarm.rs`). Retry transient startup failures later rather than failing the
  session.

---

## Drill 9 — Prompt-cache-aware message builder + LRU prefix cache simulator (45 min)

### Spec
Part A: Write `PromptBuilder` that renders a request (`system`, `tools`, `messages`) to a canonical byte
string such that:
1. Tools are sorted deterministically, and JSON is serialized with sorted keys and fixed separators.
2. Volatile context (current time, git status, remaining budget) is **never** put in the system prompt.
   It's appended as a small message at the end of each turn.
3. History is append-only. The builder refuses (raises) if a caller mutates an already-sent message.

Part B: Write `PrefixCacheSim`, a simulator of a provider-side prefix cache: split the rendered request into
fixed 256-byte blocks, hash each block chained with its predecessor's hash (like vLLM's automatic prefix
caching), keep an **LRU** of block hashes with a capacity, and report for each request how many leading
blocks hit. Then show the hit rate for (a) a good builder over a 20-turn session, and (b) a bad builder that
puts `datetime.now()` in the system prompt.

### Hints
1. Chained hashing: `h_i = sha256(h_{i-1} || block_i)`. A hit on block i implies all earlier blocks match.
2. `OrderedDict` with `move_to_end` gives you an LRU.
3. Only count *leading* consecutive hits. The first miss ends reuse.
4. Track a fingerprint (hash) of each sent message to detect mutation.

### Reference solution sketch
```python
import hashlib, json
from collections import OrderedDict
from datetime import datetime

def canon(obj) -> str:
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)

class PromptBuilder:
    def __init__(self, system: str, tools: list[dict]):
        self.system = system
        self.tools = sorted(tools, key=lambda t: t["function"]["name"])
        self.history: list[dict] = []
        self._sent_fingerprints: list[str] = []

    def append(self, msg: dict):
        self.history.append(msg)

    def render(self, volatile: dict | None = None) -> tuple[str, list[dict]]:
        for i, fp in enumerate(self._sent_fingerprints):              # append-only invariant
            if hashlib.sha256(canon(self.history[i]).encode()).hexdigest() != fp:
                raise RuntimeError(f"history[{i}] mutated after being sent; this breaks prefix caching")
        msgs = [{"role": "system", "content": self.system}] + self.history
        if volatile:                                                  # ephemeral tail, not stored
            msgs = msgs + [{"role": "user", "content": "<env>" + canon(volatile) + "</env>"}]
        self._sent_fingerprints = [hashlib.sha256(canon(m).encode()).hexdigest() for m in self.history]
        return canon({"tools": self.tools, "messages": msgs}), msgs

class PrefixCacheSim:
    def __init__(self, capacity_blocks=4096, block=256):
        self.cap, self.block, self.lru = capacity_blocks, block, OrderedDict()
        self.hit_blocks = self.total_blocks = 0

    def request(self, rendered: str) -> float:
        data = rendered.encode()
        h, hits, leading = b"", 0, True
        n = len(data) // self.block                                   # partial last block never cached
        for i in range(n):
            h = hashlib.sha256(h + data[i*self.block:(i+1)*self.block]).digest()
            if leading and h in self.lru:
                hits += 1; self.lru.move_to_end(h)
            else:
                leading = False
                self.lru[h] = True; self.lru.move_to_end(h)
                if len(self.lru) > self.cap: self.lru.popitem(last=False)
        self.hit_blocks += hits; self.total_blocks += n
        return hits / max(n, 1)

def simulate(bad: bool, turns=20):
    tools = [{"type": "function", "function": {"name": f"t{i}", "description": "x" * 300,
              "parameters": {"type": "object", "properties": {}}}} for i in range(8)]
    sim = PrefixCacheSim()
    system = "You are a coding agent. " + "Rules... " * 200
    pb = PromptBuilder(system, tools)
    for t in range(turns):
        if bad:
            pb.system = system + f"\nCurrent time: {datetime.now().isoformat()}"   # the classic mistake
        pb.append({"role": "user", "content": f"step {t}: " + "context " * 100})
        rendered, _ = pb.render(volatile={"turn": t, "time": datetime.now().isoformat()})
        sim.request(rendered)
        pb.append({"role": "assistant", "content": f"did step {t}"})
    return sim.hit_blocks / sim.total_blocks

if __name__ == "__main__":
    print("good builder hit rate:", round(simulate(bad=False), 3))   # ~0.70 (each turn's new tail can't hit)
    print("bad builder hit rate: ", round(simulate(bad=True), 3))    # ~0.12 (only the tools block hits)
```
Note: the good builder's ceiling is below 1.0 because every turn appends new, never-seen
content (and here each turn adds ~800 bytes to a short prefix; in real sessions with 20k+ token
prefixes, hit rates of 85-95% are typical). In the bad case, only the tools block hits, because in
this rendering tools come before messages. Discuss: providers order tools before the system prompt too, so a volatile system
prompt still invalidates everything after it.

### Talking points
- Real providers: OpenAI caches automatically for prompts ≥ 1024 tokens in 128-token increments.
  Anthropic uses explicit `cache_control` breakpoints with TTLs. Both are prefix-exact. Check current docs
  for exact numbers, since they change.
- Codex keeps synthetic IDs stable across retries and resumes specifically "to preserve prompt-cache
  reuse" (`core/src/context_manager/normalize.rs`), and injects time and environment context as separate
  items instead of rewriting the prefix.
- Metrics: log `usage.prompt_tokens_details.cached_tokens` per request, and alert when the hit rate drops after a deploy.
- Why LRU (and TTL) matters: concurrency and eviction mean even a perfect prefix can miss, and a
  "sticky routing" key (OpenAI `prompt_cache_key`, session affinity) increases hit rates.

---

## Drill 10 — Tiny eval harness with pass@k (60 min)

### Spec
Build `evalh.py` that:
1. Loads tasks from a JSONL: `{"id", "prompt", "setup_files": {path: content}, "check_cmd"}`.
   Example: a buggy `calc.py` plus a hidden `test_calc.py`. The check passes if `pytest -q test_calc.py` exits 0.
2. For each task, runs `n` independent attempts of an `agent_fn(prompt, workdir) -> None` (your Drill 1/4
   agent with read/write/bash tools), each in a fresh temp dir. Hidden test files are copied in **after** the
   agent finishes (so it can't see or edit them).
3. Runs attempts concurrently with a limit. Records per attempt: success, wall time, tokens, cost, steps, error.
4. Computes per-task unbiased **pass@k** for k ∈ {1, 3} (n ≥ k), plus aggregate pass@k, **pass^k** (all k
   succeed), mean cost per task, and cost per success.
5. Writes `results.jsonl` (one line per attempt, with the trajectory path) and a summary table.
6. Bonus: a paired comparison of two agent configs with a bootstrap CI over tasks.

### Hints
1. Unbiased pass@k: `1 - comb(n - c, k) / comb(n, k)` (and 1.0 if `n - c < k`).
2. Unbiased pass^k estimate: `comb(c, k) / comb(n, k)`.
3. Use `asyncio.to_thread` or a `ThreadPoolExecutor` for agent runs. Use `subprocess.run(timeout=...)` for checks.
4. Separate "agent error" (exception, budget exceeded) from "check failed" from "infra error" (check timed out).

### Reference solution sketch
```python
import json, random, shutil, subprocess, tempfile, time, pathlib, statistics
from concurrent.futures import ThreadPoolExecutor
from math import comb
from dataclasses import dataclass, asdict

@dataclass
class Attempt:
    task_id: str; attempt: int; success: bool; status: str
    seconds: float; tokens: int = 0; cost: float = 0.0; steps: int = 0; error: str = ""

def pass_at_k(n: int, c: int, k: int) -> float:
    if n - c < k: return 1.0
    return 1.0 - comb(n - c, k) / comb(n, k)

def pass_hat_k(n: int, c: int, k: int) -> float:
    return comb(c, k) / comb(n, k) if n >= k else float("nan")

def run_attempt(task, i, agent_fn, check_timeout=120) -> Attempt:
    wd = pathlib.Path(tempfile.mkdtemp(prefix=f"{task['id']}-{i}-"))
    t0 = time.monotonic()
    try:
        for p, content in task["setup_files"].items():
            (wd / p).parent.mkdir(parents=True, exist_ok=True); (wd / p).write_text(content)
        try:
            stats = agent_fn(task["prompt"], str(wd)) or {}
        except Exception as e:
            return Attempt(task["id"], i, False, "agent_error", time.monotonic() - t0, error=repr(e)[:500])
        for p, content in task.get("hidden_files", {}).items():   # copied AFTER the agent ran
            (wd / p).write_text(content)
        try:
            r = subprocess.run(task["check_cmd"], shell=True, cwd=wd, capture_output=True,
                               timeout=check_timeout, text=True)
            ok, status = r.returncode == 0, ("pass" if r.returncode == 0 else "fail")
        except subprocess.TimeoutExpired:
            ok, status = False, "check_timeout"
        return Attempt(task["id"], i, ok, status, time.monotonic() - t0,
                       tokens=stats.get("tokens", 0), cost=stats.get("cost", 0.0),
                       steps=stats.get("steps", 0))
    finally:
        shutil.rmtree(wd, ignore_errors=True)

def evaluate(tasks, agent_fn, n=5, ks=(1, 3), workers=8, out="results.jsonl"):
    jobs = [(t, i) for t in tasks for i in range(n)]
    with ThreadPoolExecutor(workers) as ex:
        attempts = list(ex.map(lambda ti: run_attempt(ti[0], ti[1], agent_fn), jobs))
    with open(out, "w") as f:
        for a in attempts: f.write(json.dumps(asdict(a)) + "\n")
    by_task = {}
    for a in attempts: by_task.setdefault(a.task_id, []).append(a)
    rows = []
    for tid, atts in by_task.items():
        c = sum(a.success for a in atts)
        rows.append({"task": tid, "n": len(atts), "c": c,
                     **{f"pass@{k}": pass_at_k(len(atts), c, k) for k in ks},
                     **{f"pass^{k}": pass_hat_k(len(atts), c, k) for k in ks},
                     "statuses": sorted({a.status for a in atts})})
    total_cost = sum(a.cost for a in attempts); succ = sum(a.success for a in attempts)
    summary = {**{f"pass@{k}": statistics.mean(r[f"pass@{k}"] for r in rows) for k in ks},
               **{f"pass^{k}": statistics.mean(r[f"pass^{k}"] for r in rows) for k in ks},
               "cost_per_attempt": total_cost / len(attempts),
               "cost_per_success": total_cost / succ if succ else float("inf"),
               "infra_error_rate": sum(a.status in ("check_timeout",) for a in attempts) / len(attempts)}
    return rows, summary

def paired_bootstrap(rows_a, rows_b, metric="pass@1", iters=10_000, seed=0):
    """CI for mean(B - A) resampling *tasks* (paired)."""
    a = {r["task"]: r[metric] for r in rows_a}; b = {r["task"]: r[metric] for r in rows_b}
    tasks = sorted(a.keys() & b.keys()); rng = random.Random(seed)
    diffs = [b[t] - a[t] for t in tasks]
    boots = sorted(statistics.mean(rng.choice(diffs) for _ in diffs) for _ in range(iters))
    return statistics.mean(diffs), (boots[int(0.025 * iters)], boots[int(0.975 * iters)])
```

### Talking points
- Why hidden tests copied after: prevents reward hacking (editing or deleting tests). Also check the diff
  for test-file edits as a separate metric.
- Why both pass@k and pass^k: capability vs reliability (Q65).
- Why paired bootstrap over tasks: tasks vary hugely in difficulty, so pairing removes that variance (Q66).
- Infra errors must be excluded or reported separately, otherwise you "measure" Docker flakiness.
- Store full trajectories, because aggregate numbers tell you *that*, trajectories tell you *why*.

---

## Drill 11 — Todo/plan tool (45 min)

### Spec
Add an `update_plan` tool to your agent:
- Schema: `{explanation?: string, plan: [{step: string, status: "pending"|"in_progress"|"completed"}]}`.
  The model sends the **full** plan each time (replace semantics, simpler than diff ops for models).
- Validation: at most one `in_progress`; step text non-empty and ≤ 200 chars; ≤ 15 steps; reject plans
  that mark everything completed while a previous step was never started?
  (Decide and justify; the reference warns rather than rejects.)
- Rendering: the tool returns a short ack ("Plan updated"), not the plan (the model just wrote it, so echoing
  wastes tokens). The UI receives a structured event.
- State survives compaction: after compaction, the current plan is re-injected.
- A **completion guard**: when the model tries to finish (no tool calls) while plan items are not
  `completed`, the harness injects one reminder ("You have 2 unfinished plan items: ... Finish them or
  explain why not.") and continues the loop, at most once per turn.

### Hints
1. Codex's `core/src/tools/handlers/plan.rs` returns the constant `"Plan updated"` and emits a plan event
   for clients. The plan isn't "executed" by anything.
2. Keep the plan in session state, not only in history, so compaction can re-inject it.
3. Guard against infinite nagging: a flag per turn.

### Reference solution sketch
```python
import json
from dataclasses import dataclass, field

PLAN_TOOL = {"type": "function", "function": {
    "name": "update_plan",
    "description": ("Create or update your task plan. Send the FULL list each time. Use for tasks with "
                    "3+ steps. Keep exactly one step in_progress while working; mark steps completed "
                    "as soon as they are done. Do not use for trivial single-step tasks."),
    "parameters": {"type": "object", "additionalProperties": False, "required": ["plan"],
        "properties": {
            "explanation": {"type": "string"},
            "plan": {"type": "array", "maxItems": 15, "items": {
                "type": "object", "additionalProperties": False, "required": ["step", "status"],
                "properties": {"step": {"type": "string"},
                               "status": {"type": "string",
                                          "enum": ["pending", "in_progress", "completed"]}}}}}}}}

@dataclass
class PlanState:
    items: list[dict] = field(default_factory=list)
    nagged_this_turn: bool = False

    def update(self, args: dict, emit) -> str:
        plan = args.get("plan")
        if not isinstance(plan, list) or not plan:
            return "ERROR: plan must be a non-empty list"
        if len(plan) > 15:
            return "ERROR: at most 15 steps; merge fine-grained steps"
        for p in plan:
            if not p.get("step", "").strip() or len(p["step"]) > 200:
                return "ERROR: each step needs 1-200 chars of text"
        if sum(p["status"] == "in_progress" for p in plan) > 1:
            return "ERROR: at most one step may be in_progress"
        warn = ""
        prev = {p["step"]: p["status"] for p in self.items}
        jumped = [p["step"] for p in plan if p["status"] == "completed" and prev.get(p["step"]) == "pending"]
        if len(jumped) > 2:
            warn = f" (note: {len(jumped)} steps went pending->completed at once; make sure they were done)"
        self.items = [{"step": p["step"].strip(), "status": p["status"]} for p in plan]
        emit({"type": "plan_update", "explanation": args.get("explanation"), "plan": self.items})
        return "Plan updated" + warn

    def unfinished(self) -> list[str]:
        return [p["step"] for p in self.items if p["status"] != "completed"]

    def render_for_context(self) -> str:
        marks = {"pending": "[ ]", "in_progress": "[~]", "completed": "[x]"}
        return "Current plan:\n" + "\n".join(f"{marks[p['status']]} {p['step']}" for p in self.items)

def on_model_final(plan: PlanState, messages: list[dict]) -> bool:
    """Return True if the loop should continue (we injected a reminder)."""
    todo = plan.unfinished()
    if todo and not plan.nagged_this_turn:
        plan.nagged_this_turn = True
        messages.append({"role": "user", "content":
            "Your plan still has unfinished items:\n- " + "\n- ".join(todo) +
            "\nComplete them, or update the plan and explain why they are no longer needed."})
        return True
    return False

def after_compaction(plan: PlanState, compacted: list[dict]) -> list[dict]:
    return compacted + ([{"role": "user", "content": plan.render_for_context()}] if plan.items else [])
```

### Talking points
- Why replace semantics: diff ops (`add/remove/update index 3`) are error-prone for models, and full
  lists are short.
- Why the nag is bounded: unbounded nags produce loops where the model "completes" items dishonestly.
- Eval signal: the fraction of sessions ending with unfinished plan items, which correlates with failures.
- Codex surfaces plan updates as protocol events the TUI renders as a checklist; the model-facing
  output is just the ack string.

---

## Drill 12 — Sub-agent spawner with context isolation and result summarization (75 min)

### Spec
Add a `spawn_agent` tool to your Drill 1 agent:
- Args: `{task: string, role: "explorer"|"worker", max_steps?: int}`.
- The child runs your agent loop with a **fresh** message history (system prompt for its role + the task
  brief only). The parent's history is not shared.
- **Capability reduction:** `explorer` gets read-only tools only, and `worker` gets read + write, but
  never more than the parent has. Children cannot spawn grandchildren (depth limit 1).
- Children run concurrently when the parent spawns several in one step (use Drill 6), with a max of 3 concurrent.
- Budget: each child has `max_steps` (default 20) and a token budget. Its usage is added to the parent's totals.
- The parent receives a **summary**, not the transcript: the child's final message, forced into a format
  (`## Findings`, `## Evidence (file:line)`, `## Open questions`) and capped at 1,500 tokens. If the child
  hit its budget, the harness asks it once for a summary of partial progress.
- The full child transcript is saved to `runs/<child_id>.jsonl`, and its path is included in the result for debugging.

### Hints
1. Refactor Drill 1's `run()` into `run_agent(system, user, tools, max_steps) -> (final_text, transcript, usage)`.
2. Role config = `(system_prompt_suffix, allowed_tool_names)`. Intersect with the parent's allowed tools.
   Codex: roles "may customize the child or reduce its capabilities, but never replace the parent session's
   authority" (`core/src/agent/role.rs`).
3. Write the child's system prompt to tell it that its final message is the only thing the parent sees.

### Reference solution sketch
```python
import asyncio, json, pathlib, uuid

ROLES = {
    "explorer": ("You are a read-only research sub-agent. Investigate and report; never modify files.",
                 {"list_dir", "read_file", "grep"}),
    "worker":   ("You are an implementation sub-agent. Make the requested change, minimal and verified.",
                 {"list_dir", "read_file", "grep", "apply_patch", "run_bash"}),
}
REPORT_FORMAT = ("Your final message is the ONLY thing the parent agent will see. Format:\n"
                 "## Findings\n## Evidence (file:line)\n## Open questions\nMax ~400 words.")

SPAWN_TOOL = {"type": "function", "function": {
    "name": "spawn_agent",
    "description": ("Delegate a self-contained sub-task to a fresh sub-agent that has NONE of your context. "
                    "Write a complete brief: goal, what you already know/ruled out, scope limits, and the "
                    "expected output. Use 'explorer' for read-only investigation (preferred), 'worker' only "
                    "for isolated edits that won't conflict with yours. Several spawns in one step run in "
                    "parallel."),
    "parameters": {"type": "object", "required": ["task", "role"], "additionalProperties": False,
                   "properties": {"task": {"type": "string"},
                                  "role": {"type": "string", "enum": list(ROLES)},
                                  "max_steps": {"type": "integer", "minimum": 1, "maximum": 40}}}}}

class Spawner:
    def __init__(self, run_agent_async, all_tools: dict, parent_allowed: set[str], depth: int,
                 usage_sink: dict, max_concurrency=3, max_depth=1):
        self.run_agent = run_agent_async            # async (system, user, tool_specs, max_steps) -> (text, transcript, usage, hit_budget)
        self.all_tools, self.parent_allowed = all_tools, parent_allowed
        self.depth, self.max_depth, self.usage = depth, max_depth, usage_sink
        self.sem = asyncio.Semaphore(max_concurrency)

    async def spawn(self, task: str, role: str, max_steps: int = 20) -> str:
        if self.depth >= self.max_depth:
            return "ERROR: sub-agents cannot spawn further sub-agents; do the work yourself."
        if role not in ROLES:
            return f"ERROR: unknown role {role}; use one of {list(ROLES)}"
        prompt, role_tools = ROLES[role]
        allowed = (role_tools & self.parent_allowed) - {"spawn_agent"}   # never escalate, no recursion
        child_id = f"agent-{uuid.uuid4().hex[:8]}"
        specs = [self.all_tools[n] for n in sorted(allowed)]
        async with self.sem:
            text, transcript, usage, hit_budget = await self.run_agent(
                system=f"{prompt}\n\n{REPORT_FORMAT}", user=task, tool_specs=specs, max_steps=max_steps)
            if hit_budget:                                   # salvage partial progress
                text, t2, u2, _ = await self.run_agent(
                    system=f"{prompt}\n\n{REPORT_FORMAT}",
                    user=("You ran out of steps. Based ONLY on this transcript, report partial findings:\n"
                          + json.dumps(transcript)[-60_000:]),
                    tool_specs=[], max_steps=1)
                usage = {k: usage.get(k, 0) + u2.get(k, 0) for k in set(usage) | set(u2)}
        for k, v in usage.items():
            self.usage[k] = self.usage.get(k, 0) + v                          # roll up cost to parent
        path = pathlib.Path("runs") / f"{child_id}.jsonl"
        path.parent.mkdir(exist_ok=True)
        path.write_text("\n".join(json.dumps(m, default=str) for m in transcript))
        summary = text if len(text) < 6000 else text[:6000] + "\n[summary truncated]"
        status = "partial (budget exhausted)" if hit_budget else "completed"
        return f"[sub-agent {child_id} {status}; transcript: {path}]\n{summary}"
```
In the parent loop, route `spawn_agent` calls through Drill 6's executor with `parallel_safe=True` for
`explorer`. For `worker`, mark it exclusive, or give each worker its own git worktree.

### Talking points
- The value is **context isolation**: the child may read 40 files, and the parent pays ~1k tokens for the
  summary. Measure parent context size with and without sub-agents on the same task.
- Failure modes: under-specified briefs (fix the tool description to demand a full brief), confident
  but wrong summaries (require evidence with file:line so the parent can spot-check), and conflicting edits
  (prefer read-only explorers, or worktrees).
- Codex's real design: children are full threads managed via `spawn_agent` / `send_input` / `wait_agent` /
  `close_agent` / `resume_agent` (`core/src/tools/handlers/multi_agents*.rs`), and the agent controller
  (`core/src/agent/control.rs`) watches children and notifies the parent on completion, so the parent can
  keep working asynchronously instead of blocking. Discuss sync (block until done) vs async (spawn, continue,
  `wait` later) trade-offs.

---

## Drill scoring rubric (self-grade each attempt)

| Score | Meaning |
|---|---|
| 4 | Working within time, handles the listed edge cases, clean code, you narrated 3+ trade-offs unprompted, wrote at least 2 tests |
| 3 | Working within time, most edge cases, some narration |
| 2 | Working only after the time limit, or missing important invariants (orphan tool calls, no timeout, no ordering) |
| 1 | Not working; correct design ideas |
| 0 | Not working; wrong approach |

Target: 3+ on every drill, 4 on drills 1, 4, 5, 6 (most commonly asked).
