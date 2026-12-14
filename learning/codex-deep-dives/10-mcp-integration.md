# 10 — MCP Integration: Codex as an MCP Client

> Code refs are `path:line` against HEAD `35f04c93ba`. Crate paths are under `codex-rs/`.

---

## TL;DR

- **Codex is an MCP *client/host***. External servers are configured under `[mcp_servers.<name>]` (or via
  `codex mcp add`), connected through `rmcp-client` (a wrapper around the official Rust SDK `rmcp`,
  pinned by git rev), managed by `codex-mcp` (connection set, tool catalog, naming, elicitation,
  auth), and surfaced to the model by `codex-core` (`mcp_tool_exposure.rs`, `tools/handlers/mcp.rs`,
  `mcp_tool_call.rs`).
- **Codex is no longer an MCP server.** `codex mcp-server` was removed (commit `531f3836a1`); programmatic
  control goes through the app-server (file 09). The only MCP *server* code left is
  `message-board-mcp`, which exposes the agent message-board tools over MCP/HTTP.
- **Both transports**: stdio (spawn a process, newline-delimited JSON-RPC) and streamable HTTP (POST +
  optional SSE stream, `Mcp-Session-Id`), with bearer tokens from env vars, static/env headers, a
  dynamic header helper, or full **OAuth** (discovery, DCR/CIMD, PKCE, keyring storage, refresh).
- **Tool names are rewritten** for the model: sanitized to `[A-Za-z0-9_]`, namespaced per server
  (`mcp__<server>__`), deduplicated with SHA-1 suffixes, kept ≤128 bytes, and exposed as Responses API
  *namespaces* — while the raw server/tool names are kept for the actual `tools/call`.
- **Approvals** are driven by MCP tool *annotations* (`readOnlyHint`, `destructiveHint`, `openWorldHint`)
  and per-server/per-tool `approval_mode` (`auto | prompt | writes | approve`); remembered per session or
  persisted. **Elicitation** requests from servers are routed to the user (or auto-declined under
  `approval_policy = never`).

---

## Part A — MCP itself (what an interviewer expects you to know)

### A1. Roles and wire format

- **Host** (the AI app, e.g. Codex) runs one **client** per **server**. Servers expose capabilities.
- **JSON-RPC 2.0** messages: requests (`id`, `method`, `params`), responses (`result`/`error`),
  notifications (no `id`). Both directions can send requests (servers can ask the client for
  `sampling/createMessage`, `elicitation/create`, `roots/list`).
- Protocol revisions are date-stamped; Codex sends `protocolVersion: "2025-06-18"`
  (`codex-mcp/src/rmcp_client.rs:1510`).

### A2. Lifecycle & capability negotiation

```mermaid
sequenceDiagram
  participant C as Client (Codex)
  participant S as MCP Server
  C->>S: initialize {protocolVersion, capabilities:{elicitation, experimental, extensions}, clientInfo}
  S-->>C: result {protocolVersion, capabilities:{tools:{listChanged}, resources:{subscribe,listChanged}, prompts, logging}, serverInfo, instructions}
  C->>S: notifications/initialized
  C->>S: tools/list {cursor?}
  S-->>C: {tools:[{name, title, description, inputSchema, outputSchema?, annotations}], nextCursor?}
  C->>S: tools/call {name, arguments, _meta}
  S->>C: elicitation/create {message, requestedSchema}   (optional, mid-call)
  C-->>S: {action: accept|decline|cancel, content}
  S-->>C: {content:[text|image|resource...], structuredContent?, isError}
  S-->>C: notifications/tools/list_changed
```

Capabilities are **declared, not assumed**: a client that doesn't advertise `elicitation` must not get
elicitation requests; a server that doesn't advertise `resources` shouldn't be asked for them (Codex
still tries listing and treats `MethodNotFound` as empty, see `rmcp-client/src/rmcp_client.rs:882-896`).

### A3. Primitives

| Primitive | Controlled by | Methods | Codex usage |
| --- | --- | --- | --- |
| **Tools** | Model | `tools/list`, `tools/call`, `notifications/tools/list_changed` | Core feature: every tool becomes a model-visible function. |
| **Resources** | Application | `resources/list`, `resources/templates/list`, `resources/read`, subscribe | Exposed as built-in tools `list_mcp_resources`, `list_mcp_resource_templates`, `read_mcp_resource` (`core/src/tools/handlers/mcp_resource_spec.rs:13-15`), now *deferred* for models that opt in (HEAD commit `35f04c93ba`). |
| **Prompts** | User | `prompts/list`, `prompts/get` | Not a first-class Codex surface (skills/plugins fill this role). |
| **Elicitation** (client feature) | Server asks user | `elicitation/create` | Routed to UI as `mcpServer/elicitation/request`. |
| **Sampling**, **Roots** (client features) | Server asks host | `sampling/createMessage`, `roots/list` | Not advertised by Codex's initialize params. |

Tool **annotations** are hints (untrusted unless the server is trusted): `readOnlyHint`,
`destructiveHint`, `idempotentHint`, `openWorldHint`.

### A4. Transports

| | stdio | Streamable HTTP |
| --- | --- | --- |
| Setup | Host spawns the server process; JSON-RPC lines on stdin/stdout; stderr for logs. | Single endpoint; client POSTs each JSON-RPC message; server replies with JSON or an SSE stream; optional GET for a server-initiated SSE stream. |
| Session | Process lifetime. | `Mcp-Session-Id` header assigned at initialize; resumable streams via `Last-Event-ID`. |
| Auth | Inherits env (secrets via env vars). | HTTP auth: bearer tokens / OAuth 2.1. |
| Failure | Process crash = dead session; restart. | 404 on session → re-initialize; network retries. |
| Codex config | `command`, `args`, `env`, `env_vars`, `cwd` | `url`, `bearer_token_env_var`, `http_headers`, `env_http_headers`, `http_headers_helper` |

(`config/src/mcp_types.rs:689-724`.) The legacy "HTTP+SSE" two-endpoint transport is superseded by
streamable HTTP.

### A5. Authorization (HTTP transports)

MCP auth is OAuth 2.1 with discovery:
1. Unauthenticated request → `401` with `WWW-Authenticate: Bearer resource_metadata="…"`
   (Codex parses this in `rmcp-client/src/www_authenticate.rs`).
2. Fetch **Protected Resource Metadata** (RFC 9728) → lists authorization servers.
3. Fetch **Authorization Server Metadata** (RFC 8414 `/.well-known/oauth-authorization-server` or OIDC
   discovery) — Codex probes both path-suffixed and root variants
   (`rmcp-client/src/perform_oauth_login.rs:1161-1168` tests).
4. **Client registration**: pre-registered client id, **Dynamic Client Registration** (RFC 7591), or
   **Client ID Metadata Documents** (CIMD) — exposed as `codex mcp add --oauth-client-registration
   <AUTO|CIMD|DCR>`.
5. Authorization code + **PKCE**, with `resource` parameter (RFC 8707 resource indicators;
   `oauth_resource` in config), loopback redirect callback (`rmcp-client/src/oauth_callback.rs`).
6. Store tokens (OS keyring via `keyring-store`, or file fallback), refresh with a cross-process lock
   (`rmcp-client/src/oauth/refresh_lock.rs`).

---

## Part B — Mental model of Codex's MCP stack

```mermaid
flowchart TB
  CFG["config.toml [mcp_servers.*]<br/>plugins' .mcp.json<br/>connectors (codex_apps)"] --> CAT["codex-mcp catalog<br/>(ResolvedMcpCatalog)"]
  CAT --> CM["McpConnectionSet / McpRuntime<br/>(connection_manager.rs)<br/>start all servers in parallel<br/>startup status events"]
  CM --> RC1["RmcpClient (stdio)<br/>local_stdio_transport / executor_process_transport"]
  CM --> RC2["RmcpClient (streamable HTTP)<br/>OAuth, header helper, retry"]
  RC1 & RC2 --> SRV[("MCP servers")]
  CM --> NORM["normalize_tools_for_model_with_prefix<br/>(tools.rs:135)<br/>sanitize / namespace / hash / <=128B"]
  NORM --> EXPO["core/mcp_tool_exposure.rs<br/>McpHandler per tool<br/>Direct vs Deferred (tool_search)"]
  EXPO --> ROUTER["ToolRouter"]
  ROUTER --> CALL["core/mcp_tool_call.rs handle_mcp_tool_call (168)<br/>• parse args • hooks • approval (1943)<br/>• _meta sandbox state • call • sanitize result"]
  CALL --> RC1 & RC2
  SRV -- "elicitation/create" --> ELI["codex-mcp/elicitation.rs<br/>policy: decline / auto-accept / route"]
  ELI --> UI["EventMsg::ElicitationRequest → app-server<br/>mcpServer/elicitation/request"]
  UI --> ELI
```

---

## Code walkthrough

### 1. Configuration — `config/src/mcp_types.rs`

```toml
# ~/.codex/config.toml
[mcp_servers.github]
url = "https://api.githubcopilot.com/mcp/"
bearer_token_env_var = "GITHUB_PAT"
tool_timeout_sec = 120
enabled_tools = ["search_issues", "get_issue"]
default_tools_approval_mode = "writes"

[mcp_servers.fs]
command = "npx"
args = ["-y", "@modelcontextprotocol/server-filesystem", "."]
required = true          # `codex exec` fails if this server can't start
```

Key fields of `McpServerConfig` (`config/src/mcp_types.rs:232-310`): `transport`, `auth`,
`environment_id` (which executor to start it in — MCP servers can run in remote environments!), `enabled`,
`required`, `startup_readiness` (`catalog` = allow a valid cached catalog), `supports_parallel_tool_calls`,
`tool_input_schema_max_bytes` (default 5,000 B schema compaction), `omit_tools_from`,
`startup_timeout_sec`, `tool_timeout_sec`, `default_tools_approval_mode`, `enabled_tools`,
`disabled_tools`, `scopes`, `oauth`, `oauth_resource`, `tools.<name>` per-tool overrides.

Defaults: startup 30 s, tool call 300 s (`codex-mcp/src/rmcp_client.rs:127-128`); tool catalog cache
TTL 30 min (`codex-mcp/src/tool_catalog_cache.rs:35`).

Managed `requirements.toml` can disable servers (`disable_by_requirements`, `mcp_requirements.rs`) —
enterprise allow-listing.

### 2. Connecting and the initialize handshake — `rmcp-client`, `codex-mcp`

Constructors (`rmcp-client/src/rmcp_client.rs`): `new_stdio_client` (636), `new_streamable_http_client`
(713), plus `new_in_process_client` (594) and `new_parent_socket_client` (605) for in-tree servers and
parent-owned sockets. The client is a small state machine:

```rust
// rmcp-client/src/rmcp_client.rs:833-856 (abridged)
let pending_transport = {
    let mut guard = self.state.lock().await;
    match &mut *guard {
        ClientState::Connecting { transport } => match transport.take() {
            Some(transport) => transport,
            None => return Err(anyhow!("client already initializing")),
        },
        ClientState::Ready(_) => return Err(anyhow!("client already initialized")),
        ClientState::Closed => return Err(anyhow!("MCP client is shut down")),
    }
};
let session = self
    .connect_pending_transport_with_initialize_retries(pending_transport, &context, InitializeMode::Normal)
    .await?;
```

What Codex advertises:

```rust
// codex-mcp/src/rmcp_client.rs:1481-1511 (abridged)
pub(crate) fn mcp_initialize_request_params(
    client_elicitation_capability: ElicitationCapability,
    client_mcp_extensions: ClientMcpExtensions,
) -> InitializeRequestParams {
    let mut capabilities = ClientCapabilities::default();
    capabilities.elicitation = Some(client_elicitation_capability);
    if client_mcp_extensions.contains(MCP_NETWORK_POLICY_META_CAPABILITY) {
        capabilities.experimental = Some(BTreeMap::from([(MCP_NETWORK_POLICY_META_CAPABILITY.to_string(), serde_json::Map::new())]));
    }
    let extensions = client_mcp_extensions.iter()
        // Only Core can open and release leases on a pooled connection.
        .filter(|(id, _)| !matches!(*id, MCP_NETWORK_POLICY_META_CAPABILITY | LEASE_CAPABILITY))
        ...
    InitializeRequestParams::new(capabilities,
        Implementation::new("codex-mcp-client", env!("CARGO_PKG_VERSION")).with_title("Codex"))
    .with_protocol_version(ProtocolVersion::V_2025_06_18)
}
```

Why it matters: **privileged extensions are projected only to trusted recipients.**
`server_mcp_extensions` (`codex-mcp/src/client_capabilities.rs:14-50`) strips `userVerification` from the
`openai/elicitation` extension unless the server is the host-owned apps server, and only advertises the
network-policy capability to a trusted ChatGPT origin: "Server names and caller-supplied capabilities do
not grant either privilege." App-server clients' declared MCP extensions are filtered to known
namespaces (`client_mcp_extensions`, `:52`).

Startup is parallel across servers, emitting `EventMsg::McpStartupUpdate`/`McpStartupComplete`
(app-server: `mcpServer/startupStatus/updated`). Failures don't kill the session unless the server is
`required`. `rmcp-client/src/streamable_http_retry.rs` retries transient HTTP startup failures; HEAD~1
(`bded5200dd`) made transient startup failures retry on later turns.

`tools/list_changed` notifications are recorded *in transport order before a later tool response can let
inference continue* (`rmcp-client/src/tool_list_changes.rs:1-2`) and refresh the catalog with a 5 s
cooldown (`codex-mcp/src/client_tool_catalog.rs:38`).

### 3. Naming tools for the model — `codex-mcp/src/tools.rs`

```rust
// codex-mcp/src/tools.rs:127-134
/// Returns MCP tools with model-visible names normalized.
///
/// Raw MCP server/tool names are kept on each [`ToolInfo`] for protocol calls, while
/// `callable_namespace` / `callable_name` are sanitized and, when necessary, hashed so
/// every model-visible name is unique and <= 128 bytes.
///
/// When `prefix_mcp_tool_names` is true, the historical `mcp__` namespace
/// prefix is added except for tools from `non_prefixed_mcp_tool_servers`.
```

Algorithm (`:135-260`):
1. Build a raw identity `server\0namespace\0connector\0callable\0tool`; drop exact duplicates.
2. If the server lives in a non-default environment, prefix the namespace with a 12-hex SHA-1 of the
   environment id ("Adding another executor must not rename existing tools").
3. Sanitize to `[A-Za-z0-9_]` (`codex-mcp/src/mcp/mod.rs:663`) and add `mcp__` prefix.
4. If two *different* raw namespaces collide after sanitization, append `_<sha1[:12]>` to the namespace;
   same for colliding tool names.
5. Sort by raw identity (determinism → prompt-cache stability), then `unique_callable_parts` enforces the
   128-byte limit and global uniqueness.

Then `create_tool_spec` (`core/src/tools/handlers/mcp.rs:713-744`) emits a Responses API
**namespace** (`ToolSpec::Namespace{name: callable_namespace, description, tools:[function]}`) with the
server's description, truncated, and the input schema compacted to the byte budget. Hook matchers see a
flattened `mcp__server__tool` name (`hook_tool_name_for`, `:162-185`) so hooks written for Claude
Code-style names keep working.

**Exposure** (`core/src/mcp_tool_exposure.rs`): tools become `McpHandler`s; definitions are shared
across sessions via weak refs (`SharedMcpDefinitions`, `:36-80`) to avoid re-normalizing big schemas;
with many tools, they're registered `ToolExposure::Deferred` and discovered through `tool_search`
instead of bloating the prompt (`tools/src/tool_executor.rs:51-66`).

### 4. Executing a call — `core/src/mcp_tool_call.rs`

`handle_mcp_tool_call` (`:168`) steps:
1. Parse arguments JSON (on failure, return an error *result* to the model rather than failing the turn,
   `:186-194`).
2. Re-check the advertised tool against the current binding — "Only the connection that advertised the
   context may receive it after a catalog refresh" (`:206-213`): defends against a catalog refresh
   swapping the server under an in-flight call.
3. `PreToolUse` hooks; approval (below); `McpToolCallBegin` event.
4. Build request `_meta`: tool call ids, confirmation policies, and — for servers that advertise
   `codex/sandbox-state` — the **sandbox policy and a verified `codex` launcher path** so a local stdio
   server can run its own subprocesses under the same sandbox (`augment_mcp_tool_request_meta_with_sandbox_state`,
   `:1108`; contract documented in `codex-mcp/README.md`). "Tool arguments supplied by the model are not
   authority."
5. Call with timeout; sanitize result for the model (`sanitize_mcp_tool_result_for_model`, `:1190`),
   truncate for events, `PostToolUse` hooks (which may replace MCP output via `updatedMCPToolOutput`),
   `McpToolCallEnd`.
6. Mark thread memory mode "polluted" when external content entered (`:1171`) — memories avoid learning
   from untrusted tool output.

### 5. Approval policy for MCP tools

```rust
// core/src/mcp_tool_call.rs:3102-3129
fn requires_mcp_tool_approval(annotations: Option<&ToolAnnotations>) -> bool {
    let read_only_hint = annotations.and_then(|a| a.read_only_hint).unwrap_or(false);
    if read_only_hint {
        return false;
    }
    let destructive_hint = annotations.and_then(|a| a.destructive_hint);
    destructive_hint.unwrap_or(true)
        || annotations.and_then(|a| a.open_world_hint).unwrap_or(true)
}

fn requires_mcp_tool_approval_for_mode(annotations: Option<&ToolAnnotations>, approval_mode: AppToolApproval) -> bool {
    match approval_mode {
        AppToolApproval::Auto => requires_mcp_tool_approval(annotations),
        AppToolApproval::Prompt => true,
        AppToolApproval::Writes => !annotations.and_then(|a| a.read_only_hint).unwrap_or(false),
        AppToolApproval::Approve => false,
    }
}
```

Read: in `auto` mode a tool is free **only if** it claims read-only, or explicitly claims both
non-destructive *and* closed-world. Missing annotations default to "dangerous" — fail closed.

`maybe_request_mcp_tool_approval` (`:1943-2032`) then:
- returns `None` (not required) / `Remembered` (session cache `ApprovedForSession`,
  `mcp_tool_approval_is_remembered`, `:2885`) / `Required{grant, action, strict_auto_review}`;
- runs `PermissionRequest` hooks and the configured reviewer (user or Guardian auto-reviewer) via
  `sess.request_approval_with_user_prompt`;
- the user prompt itself is an **elicitation-style question** with options "Allow" / "Allow for this
  session" / persistent "always allow" (`MCP_TOOL_APPROVAL_*` consts, `:1755-1760`);
- `Prompt`/`Writes` modes downgrade "for session" to one-shot approval
  (`normalize_approval_decision_for_mode`, `:2868`) — a server configured as "always prompt" can't be
  silently whitelisted.
- `allows_mcp_elicitation(policy)` (`:2323`): `never` → no prompts at all (calls requiring approval are
  denied).

### 6. Elicitation — `codex-mcp/src/elicitation.rs`

Module doc (`:1-7`): "RMCP clients call into this module when a server asks Codex to elicit data from the
user. It decides whether the request can be automatically accepted, must be declined by policy, or should
be surfaced as a Codex protocol event and later resolved through the stored responder."

```rust
// codex-mcp/src/elicitation.rs:766-773
pub(crate) fn elicitation_is_rejected_by_policy(approval_policy: AskForApproval) -> bool {
    match approval_policy {
        AskForApproval::Never => true,
        AskForApproval::OnRequest => false,
        AskForApproval::UnlessTrusted => false,
        AskForApproval::Granular(granular_config) => !granular_config.allows_mcp_elicitations(),
    }
}
```

Flow: `make_sender` (`:480`) builds the callback rmcp invokes. User-verification elicitations are
cancelled unless the trusted host enabled that route; tool-suggestion approvals are declined; with no
authority (no session), decline. Otherwise it registers a responder keyed by `(server, request_id)`,
emits `EventMsg::ElicitationRequest`, and waits for `Op::ResolveElicitation`. Dropping the pending
entry emits `ElicitationAbandoned` (`:221`). Elicitations **pause tool-call timeouts**
(`core/src/elicitation.rs:1-3`) — otherwise a human filling a form would trip the 300 s timeout.

In `codex exec`, elicitations are auto-cancelled (`exec/src/lib.rs:2696-2712`).

### 7. CLI management — `cli/src/mcp_cmd.rs`

`codex mcp list [--json] | get <name> [--json] | add <name> (--url URL | -- CMD...) [--env K=V]
[--bearer-token-env-var VAR] [--oauth-client-id …] [--oauth-client-registration AUTO|CIMD|DCR] | remove |
login <name> | logout <name>`. `add` writes to `config.toml` via `config/src/mcp_edit.rs` (format-preserving).

### 8. Where MCP servers come from besides config

- **Plugins**: `.mcp.json` inside a plugin (`core-plugins/src/loader.rs:76`).
- **Apps/connectors**: a host-owned `codex_apps` server (`CODEX_APPS_MCP_SERVER_NAME`,
  `codex-mcp/src/mcp/mod.rs:71`) proxies ChatGPT connectors with per-app policies (`app_tool_policy`).
- **Skills dependencies**: `core/src/mcp_skill_dependencies.rs` — skills can require MCP servers.
- **Hooks**: hooks can call MCP tools as handlers (`hooks/src/engine/mcp_runner.rs`,
  `core/src/hook_mcp_executor.rs`).
- **Message board**: `message-board-mcp` exposes board tools as an MCP server (in-memory or HTTP) so
  external agents can participate.

---

## Design decisions & trade-offs

| Decision | Rationale | Trade-off |
| --- | --- | --- |
| Wrap the official `rmcp` SDK instead of hand-rolling | Spec compliance, shared maintenance. | Must pin a git rev and patch around SDK defaults (e.g. listing `MethodNotFound` handling). |
| Rename tools for the model, keep raw names for calls | Responses API name constraints (charset, 128 B), collisions across servers, prompt-cache stability. | Model sees names different from docs; hashing makes names ugly in rare collisions. |
| Namespaces per server | Groups tools and gives the model the server description once. | Depends on model support for namespaces (OpenAI Responses feature). |
| Annotation-driven approvals defaulting to dangerous | Annotations are optional and untrusted; fail closed. | Chatty prompts for poorly annotated servers → per-server `approval_mode` and `enabled_tools`. |
| Deferred tools + tool search | Hundreds of MCP tools would blow the context budget and hurt tool selection. | Extra round-trip for the model; search quality matters. Claude Code made the same move ("tool search" for MCP). |
| Pass sandbox state via `_meta` | Lets a trusted local MCP server enforce Codex's sandbox on its own subprocesses. | Opt-in capability; HTTP/remote servers can't share filesystem semantics, so no launcher is sent. |
| Elicitation routed through approvals UI | Single human-in-the-loop channel, policy-aware. | `never` policy silently declines → servers must handle decline gracefully. |
| Removed `codex mcp-server` | One integration surface (app-server) with richer semantics (threads, approvals, items). | Tools that only speak MCP can't drive Codex directly anymore. |

Comparisons:
- **Claude Code**: also an MCP host with stdio/HTTP, OAuth, `mcp__server__tool` naming (Codex's hook
  names deliberately match), per-tool permissions, and can *also* run as an MCP server (`claude mcp
  serve`) — Codex dropped that mode.
- **OpenAI Agents SDK**: `MCPServerStdio` / `MCPServerStreamableHttp` with `cache_tools_list` and tool
  filters — analogous to Codex's catalog cache and `enabled_tools`/`disabled_tools`.
- **LSP analogy**: one client per server, capability negotiation at initialize, dynamic registration
  (`list_changed`) ↔ LSP `client/registerCapability`.

---

## Failure modes & edge cases

1. **Server hangs at startup** → `startup_timeout_sec` (30 s default); session continues without it
   unless `required = true` (exec exits non-zero). With `startup_readiness = "catalog"`, a cached catalog
   lets the turn start and errors surface on first call.
2. **Server crashes mid-session** → `is_closed()`/`shutdown_before_retry()`; transient HTTP failures retry
   on later turns; `RefreshMcpServers` op / `config/mcpServer/reload` request rebuilds.
3. **Tool list changes mid-turn** → recorded in transport order, catalog refreshed; in-flight calls are
   pinned to the binding that advertised them (prevents tool-swap TOCTOU).
4. **Name collisions** (`a.b` vs `a_b`) → hash suffixes; duplicates dropped with a warning.
5. **Huge schemas** → compacted to `tool_input_schema_max_bytes`; namespace descriptions truncated.
6. **Missing annotations** → approval required in `auto` mode.
7. **Malformed arguments from the model** → error returned as tool *result* (`err: …`) so the model can
   self-correct.
8. **Human slow to answer elicitation** → timeouts paused; abandonment emits `ElicitationAbandoned`.
9. **OAuth token expiry / concurrent refresh by two Codex processes** → refresh lock + transactional store
   (`oauth/refresh_lock.rs`, `refresh_transaction.rs`); 401 with `WWW-Authenticate` triggers re-auth.
10. **Prompt injection via tool output** → output sanitized/truncated; memory mode marked polluted; network
    policy and approvals still gate side effects; MCP server stderr filtered in exec (`exec/src/mcp_log_filter.rs`).
11. **Secrets in config** → use `bearer_token_env_var` / `env_vars` (names only), never literal tokens; the
    header helper's command line is visible to process inspection, so no credentials in its args.

---

## Replicate it (mini-codex MCP client)

### Design (Python, using the official `mcp` SDK or raw JSON-RPC)

```python
import asyncio, hashlib, json, re
from dataclasses import dataclass

@dataclass
class ToolInfo:
    server: str; raw_name: str; schema: dict; annotations: dict; description: str
    model_name: str = ""

def sanitize(s: str) -> str: return re.sub(r"[^A-Za-z0-9_]", "_", s) or "_"
def h12(s: str) -> str: return hashlib.sha1(s.encode()).hexdigest()[:12]

def normalize(tools: list[ToolInfo], max_len=128) -> list[ToolInfo]:
    seen, by_name = set(), {}
    for t in sorted(tools, key=lambda t: (t.server, t.raw_name)):        # determinism
        ident = f"{t.server}\0{t.raw_name}"
        if ident in seen: continue
        seen.add(ident)
        base = f"mcp__{sanitize(t.server)}__{sanitize(t.raw_name)}"
        by_name.setdefault(base, []).append((ident, t))
    out = []
    for base, group in by_name.items():
        for ident, t in group:
            name = base if len(group) == 1 else f"{base}_{h12(ident)}"
            if len(name) > max_len: name = name[: max_len - 13] + "_" + h12(ident)
            t.model_name = name; out.append(t)
    return out

def needs_approval(t: ToolInfo, mode="auto") -> bool:
    a = t.annotations or {}
    if mode == "approve": return False
    if mode == "prompt":  return True
    if mode == "writes":  return not a.get("readOnlyHint", False)
    if a.get("readOnlyHint"): return False
    return a.get("destructiveHint", True) or a.get("openWorldHint", True)

class StdioClient:
    async def start(self, cmd, args, env, timeout=30):
        self.p = await asyncio.create_subprocess_exec(cmd, *args, env=env,
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        self.pending, self.ids = {}, 0
        asyncio.create_task(self._reader())
        res = await asyncio.wait_for(self.request("initialize", {
            "protocolVersion": "2025-06-18", "clientInfo": {"name": "mini-codex", "version": "0"},
            "capabilities": {"elicitation": {}}}), timeout)
        await self.notify("notifications/initialized", {})
        return res
    async def _reader(self):
        async for line in self.p.stdout:
            msg = json.loads(line)
            if "id" in msg and "method" in msg:          # server -> client request (elicitation)
                await self.on_server_request(msg)
            elif "id" in msg: self.pending.pop(msg["id"]).set_result(msg)
            else: await self.on_notification(msg)          # tools/list_changed -> refresh
```

Also implement: paginated `tools/list` (follow `nextCursor`), per-call timeout that pauses while an
elicitation is pending, a `HttpClient` variant (POST, accept `application/json` and
`text/event-stream`, carry `Mcp-Session-Id`, re-initialize on 404), and an OAuth helper (PRM → AS
metadata → DCR → PKCE loopback → keyring).

### Acceptance tests

1. Two servers each exposing `search` → model sees `mcp__a__search` and `mcp__b__search`; calling either
   hits the right server with raw name `search`.
2. Server names `my.server` and `my_server` → distinct model names (hash suffix), stable across restarts.
3. A 200-char tool name → model name ≤128 bytes and unique.
4. Tool with `readOnlyHint: true` runs without prompt in `auto`; tool with no annotations prompts;
   `approval_mode = "approve"` never prompts; `prompt` always prompts and "allow for session" doesn't stick.
5. Server sleeps 60 s on startup with `startup_timeout=1` → session starts, status reports failure; with
   `required=true` headless run exits non-zero.
6. Server sends `elicitation/create` during a call under `approval_policy=never` → client answers
   `decline` immediately; under `on-request` the UI receives a request and the tool timeout doesn't fire
   while waiting.
7. `notifications/tools/list_changed` → next model request contains the new tool; an in-flight call to a
   removed tool returns a clear error, not a call to a different server.
8. Malformed JSON arguments → tool result error text, turn continues.

---

## Interview questions (with model answers)

**Q1. Explain MCP in two minutes.**
A: An open JSON-RPC 2.0 protocol between an AI host (client) and capability servers. Lifecycle:
`initialize` (protocol version + capabilities both ways) → `initialized` → operations. Servers offer
tools (model-invoked), resources (app-attached context), prompts (user-invoked templates); clients may
offer sampling, roots and elicitation. Transports: stdio for local processes, streamable HTTP for remote
(POST + SSE, session id header). Remote auth is OAuth 2.1 with protected-resource and AS metadata
discovery, dynamic or metadata-document client registration, PKCE and resource indicators.

**Q2. How does Codex map MCP tools into the model's tool list, and why not pass names through?**
A: Responses API tool names must match a restricted charset and length; different servers can expose the
same name; a renamed tool invalidates prompt caches. Codex sanitizes, prefixes `mcp__server__`,
hash-suffixes collisions, enforces ≤128 bytes, sorts deterministically, groups into namespaces, keeps raw
names for `tools/call` (`codex-mcp/src/tools.rs:135`).

**Q3. When does an MCP tool call require approval in Codex?**
A: Depends on per-server/per-tool `approval_mode`. In `auto`, read-only tools pass; otherwise required
unless the tool explicitly says non-destructive *and* closed-world; missing annotations ⇒ approval. Then
remembered session approvals, PermissionRequest hooks and Guardian/user reviewers apply. `never` policy
disables prompts (denies). `prompt`/`writes` modes downgrade "allow for session" to single approval.

**Q4. Annotations are server-provided. Isn't trusting `readOnlyHint` dangerous?**
A: Yes — they're hints. Mitigations: per-server approval modes, allow/deny lists, enterprise
requirements, sandboxing of local servers, network policy, and running untrusted servers only with
`prompt`. A malicious server can lie; the protection is at the trust boundary (which servers you install),
not in annotations.

**Q5. stdio vs streamable HTTP — when each, and operational differences?**
A: stdio: local tools, process isolation, inherits env secrets, lifetime tied to host, can be sandboxed
and run in the user's executor environment. HTTP: shared/remote services, multi-tenant, needs auth and
session management, network failures/retries, can't share filesystem with the host (Codex therefore
doesn't send the sandbox launcher to HTTP servers).

**Q6. What is elicitation and how should an agent host handle it?**
A: A server-initiated request for structured user input (message + restricted JSON Schema) during an
operation. Host must: respect policy (decline in non-interactive mode), show provenance (which server),
validate the response against the schema, support accept/decline/cancel, pause timeouts, and handle
abandonment. Never use it to collect secrets silently.

**Q7. How do you keep hundreds of MCP tools from destroying model performance?**
A: Allow/deny lists; schema compaction; defer loading and expose a search tool (Codex's
`ToolExposure::Deferred` + `tool_search`); namespace descriptions; per-turn exposure based on relevance;
caching catalogs to avoid startup latency.

**Q8. Why did Codex remove `codex mcp-server`, and what would you lose/gain?**
A: MCP's tool-call model is a poor fit for a long-running, interactive agent (streaming items,
approvals, thread resume/fork). The app-server protocol models threads/turns/items and server→client
approvals natively. Loss: generic MCP hosts can't embed Codex as a tool without a shim. Gain: one API to
maintain.

**Q9 (system design). Design an enterprise MCP gateway for 5,000 developers using Codex.**
A: Central streamable-HTTP gateway fronting approved servers; SSO-backed OAuth (Codex supports
enterprise OAuth/EMA token exchange — `rmcp-client/src/ema_*`); `requirements.toml` pins allowed servers
and approval modes; per-tool policy (`writes` for SaaS mutation tools); audit logs of `tools/call` with
user identity and W3C trace context; rate limiting per user; schema caching; tool-list versioning to avoid
cache churn; data-loss prevention on tool outputs; health checks and `required` servers for CI agents.

**Q10 (system design). A local MCP server needs to run shell commands. How do you keep Codex's sandbox
guarantees?**
A: Don't let the server run arbitrary unsandboxed processes. Codex's answer: advertise
`codex/sandbox-state` capability → Codex passes the issuing call's sandbox policy and a verified `codex`
launcher path in `_meta`; the server runs `codex sandbox --sandbox-state-json <state> -- cmd`; fail closed
when the launcher is absent; bind cached authority to the issuing call; never trust model-supplied
arguments as authority.

**Q11. How would you test an MCP client implementation?**
A: In-process fake servers (Codex has `new_in_process_client`), golden tests for name normalization,
property tests for uniqueness/length, timeouts with paused clocks, transport fault injection (drop
connection, 404 session, 401 with WWW-Authenticate), concurrent list_changed during calls, and elicitation
under each approval policy.

---

## Exercises in this repo

1. **Inspect configured servers**:
   ```bash
   codex mcp list --json | jq .
   codex mcp add everything -- npx -y @modelcontextprotocol/server-everything   # stdio demo server
   codex mcp get everything --json
   ```
   Then run `codex exec --json "list the tools you have from the everything server"` and look for
   `mcp_tool_call` items. Remove with `codex mcp remove everything`.
2. **See the names the model sees** (verified: prompt-input includes an `additional_tools` item with
   namespaces and functions):
   ```bash
   codex debug prompt-input "hi" | jq -r '.. | objects | select(.type=="namespace" or .type=="function") | .name'
   ```
   With an MCP server configured you should see `mcp__<server>__` namespaces; compare with raw names
   from `codex mcp get <server> --json`.
3. **Read the normalization tests**: `cd codex-rs && cargo test -p codex-mcp tools -- --nocapture`, then
   read `codex-mcp/src/tools.rs:135-260` and write down which branch each test exercises.
4. **Approval matrix**: read `core/src/mcp_tool_call.rs:3102-3129` and fill a table of
   (`readOnlyHint`, `destructiveHint`, `openWorldHint`, mode) → prompt?; verify with
   `cargo test -p codex-core mcp_tool_call`.
5. **Trace an elicitation**: with a server that calls `elicitation/create` (recent versions of the
   "everything" reference server include an elicitation demo tool; otherwise write a 20-line server with
   the Python `mcp` SDK's `ctx.elicit(...)`), run the TUI, trigger it, and follow `codex-mcp/src/elicitation.rs:480` → `EventMsg::ElicitationRequest` →
   `app-server/src/bespoke_event_handling.rs:926` (`mcpServer/elicitation/request`).
