# 03 — Sandboxes and Execution Infrastructure for Agents

> Verified as of 2026-12-14. Vendor cold-start numbers are marketing-grade and measure different things (create vs resume vs restore). Benchmark on your own workload.

## TL;DR

- An agent that runs code is running **untrusted code**. It may be prompt-injected, it may make mistakes, or it may be adversarial in RL. Isolation is a spectrum of **kernel attack surface vs startup cost vs compatibility**:
  - plain process (+ seccomp/Landlock/Seatbelt)
  - container (namespaces + cgroups, shared host kernel)
  - **gVisor** (user-space kernel that intercepts syscalls)
  - **Kata / Firecracker / Cloud Hypervisor microVMs** (hardware virtualization, guest kernel)
  - full VM
  - **WASM** (language-level sandbox; no POSIX unless WASI).
- **Agent sandbox platforms:**
  - **E2B**: Firecracker microVMs, open-source infra.
  - **Modal**: gVisor containers, memory snapshots, massive fan-out.
  - **Daytona**: container-based, sub-100 ms creation.
  - **Morph Cloud**: "Infinibranch" snapshot/branch of running VMs.
  - **Vercel Sandbox**: Firecracker.
  - **OpenHands**: Docker runtime containers with an action-execution server.
  - Codex CLI locally: macOS Seatbelt, Linux bubblewrap + seccomp, Windows restricted tokens, plus a network proxy.
- **Snapshot/restore is the key primitive.** Boot once, warm caches and dependencies, snapshot memory and disk, then restore in milliseconds with copy-on-write. That gives you warm pools, forking a trajectory (tree search, best-of-n, RL), and pause/resume across long tool waits.
- **Platform design concerns:** scheduling and bin-packing, warm pools, copy-on-write filesystems (overlayfs, dm-thin, reflinks, block-level CoW), **egress control** (default-deny with an allowlist via a proxy), **secrets** (never in the sandbox; inject via a proxy or short-lived scoped tokens), and observability and quotas per tenant.

---

## 1. Threat model first

Assume the following:
1. The model executes arbitrary shell. It can be prompt-injected by repo content, web pages, or issue text.
2. The code may try to **escape** (kernel exploit), **exfiltrate** (secrets, other tenants' data, source code) over the network, **abuse resources** (crypto-mining, fork bombs, disk fill), or **attack the network** (SSRF to the cloud metadata service `169.254.169.254`, internal services, lateral movement).
3. In RL training, the policy *optimizes against your environment*. It will find reward hacks and sometimes sandbox weaknesses (see file 04).

Defence-in-depth layers:

| Layer | Controls |
|---|---|
| Compute isolation | container / gVisor / microVM |
| Syscall filtering | seccomp-bpf allowlists; drop capabilities; no-new-privs |
| Filesystem | read-only base image; writable scratch only; no host mounts; quotas |
| Network | default-deny; egress via allowlisting proxy; block metadata IPs and RFC1918; DNS control |
| Identity and secrets | no long-lived secrets inside; scoped short-TTL tokens; credential-injecting proxy |
| Resources | cgroups v2 CPU/mem/pids/io limits; wall-clock timeout; disk quota |
| Audit | log every exec, file write, network connection |

---

## 2. Isolation technologies

### 2.1 Containers (runc)

- **Mechanism:** Linux **namespaces** (pid, mount, net, uts, ipc, user, cgroup) give each container its own view, and **cgroups** limit resources. Add seccomp (Docker's default profile blocks about 44 syscalls), AppArmor/SELinux, and capability dropping.
- **Shared host kernel.** The attack surface is the whole Linux syscall interface, about 350+ syscalls. Kernel CVEs such as Dirty Pipe (CVE-2022-0847) and various io_uring bugs allow container escape.
- **Startup:** about 100 ms–1 s, dominated by image pull and unpack, which caching or lazy pulling (stargz, SOCI, Nydus) mitigates.
- **Verdict:** fine for *your own* code. Not sufficient as the sole boundary for multi-tenant untrusted code. Rootless containers and user namespaces help.

### 2.2 gVisor (runsc)

- A **user-space kernel ("Sentry")** written in Go implements the Linux syscall ABI. Application syscalls are intercepted (via the **systrap** platform using seccomp traps, or KVM) and serviced by the Sentry. The Sentry itself uses only about 70 host syscalls under a tight seccomp filter. File I/O goes through a separate **Gofer** process or directfs.
- **Security:** a guest exploit must first compromise the Sentry (memory-safe Go), then escape a minimal seccomp sandbox.
- **Costs:**
  - Syscall-heavy workloads are slower (2–10× on some microbenchmarks; less with systrap and directfs).
  - Some syscalls and `/proc` features are missing.
  - GPU support exists via the `nvproxy` ioctl passthrough.
- **Used by:** Google Cloud Run (gen1), GKE Sandbox, **Modal**, which now co-maintains gVisor.
- **Checkpoint/restore:** `runsc checkpoint/restore` serializes the whole sandbox state. Modal uses it for memory snapshots.

### 2.3 Firecracker microVMs

- AWS's minimal **VMM** in Rust on KVM, built for Lambda and Fargate.
  - Device model limited to virtio-net, virtio-block, vsock, a serial console, and a minimal keyboard controller. No PCI (historically), no USB, no BIOS.
  - Each VMM runs inside the **jailer** (chroot, namespaces, seccomp, cgroups).
- **Numbers from the paper (NSDI 2020):** about **125 ms** boot to user space, **< 5 MiB** VMM memory overhead, and up to **150 microVMs/s per host** creation rate.
- **Snapshots:** full guest memory plus device state to a file. Restore `mmap`s the memory file with `MAP_PRIVATE`, so pages load lazily on page fault and are copy-on-write. Restore takes single-digit to tens of ms. Uffd (userfaultfd) handlers can prefetch from remote storage.
- **Gotchas with snapshot cloning:**
  - **Identical RNG state and identical entropy** across clones are a security bug. Reseed with vmgenid or `virtio-rng` after restore.
  - Duplicated TCP connections, MAC/IP addresses, and machine IDs.
  - Clocks jump.
- **Costs:** no GPU passthrough in mainline (Cloud Hypervisor or QEMU are used for GPU microVMs). Nested virtualization is needed on cloud VMs (bare metal, or `.metal` instances).
- **Used by:** AWS Lambda/Fargate, **E2B**, Fly.io Machines, Vercel Sandbox, and many RL sandbox farms.

### 2.4 Kata Containers

- **An OCI runtime that runs each pod inside a lightweight VM** (QEMU, Cloud Hypervisor, or Firecracker backends), so Kubernetes sees ordinary pods. A guest agent inside the VM runs the containers.
- VM-level isolation with k8s ergonomics. Overhead: 100–500 ms extra start and tens of MiB of memory per pod.
- Used for multi-tenant k8s (e.g. Azure confidential containers, some CI providers).

### 2.5 WASM / WASI

- Bytecode in a memory-safe linear-memory sandbox. No syscalls except imported host functions (WASI capabilities: preopened directories, sockets if granted).
- **Microsecond-scale startup** (Wasmtime instance creation is about 5 µs with pooling).
- **Problem for coding agents:** agents need `git`, `pip`, compilers, and arbitrary binaries, i.e. a real POSIX userland. WASM fits **narrow tools** (a Python interpreter via Pyodide for data analysis, JS isolates such as Cloudflare Workers or V8 isolates for function calls), not "run the repo's test suite".
- **V8 isolates** are a related option: millisecond startup, a JS-only sandbox, used by Cloudflare Workers and Deno. Codex has `code-mode` and `v8-poc` crates exploring JS-based tool orchestration.

### 2.6 Local agent sandboxes (Codex CLI)

| OS | Mechanism | Notes |
|---|---|---|
| macOS | **Seatbelt** (`sandbox-exec` with a generated SBPL profile) | Write access limited to workspace and temp dirs. Network denied unless enabled. |
| Linux | **bubblewrap** (`bwrap`: user + mount namespaces, read-only bind of `/`, writable workspace binds) + **seccomp** (block network syscalls) | `codex-rs/linux-sandbox`, `codex-rs/bwrap`. Older versions used Landlock. |
| Windows | Restricted tokens / AppContainer-style sandbox service | `codex-rs/windows-sandbox-rs` |
| All | **network proxy** (`codex-rs/network-proxy`) for allowlisted egress; `execpolicy` rules to classify commands; approval policy (`untrusted`, `on-request`, `never`) | Permission escalations require user approval. |

These are *same-kernel, policy-level* sandboxes. They are fine for a developer's own machine where the main risk is the agent's mistakes, but not a multi-tenant boundary. Codex **cloud** runs tasks in isolated cloud containers with internet access off by default during the agent phase (configurable allowlists), and runs setup scripts with network access before that.

### 2.7 Comparison table

| | Container | gVisor | Kata | Firecracker | WASM |
|---|---|---|---|---|---|
| Boundary | host kernel | user-space kernel + host seccomp | HW virt + guest kernel | HW virt + jailer | language VM |
| Attack surface | ~350 syscalls | ~70 host syscalls from Sentry | VMM + virtio | tiny VMM + virtio | host imports only |
| Cold start | 100 ms–1 s | ~+50–200 ms | +100–500 ms | ~125 ms boot; ~5–30 ms restore | µs–ms |
| Mem overhead | ~MBs | ~10s MB | ~10s–100 MB | <5 MiB VMM + guest | KBs–MBs |
| Compatibility | full | high (some syscalls missing) | full | full (custom kernel) | low (no POSIX) |
| I/O perf | native | slower for syscall-heavy | near-native (virtio) | near-native | n/a |
| GPU | yes | nvproxy | passthrough possible | no (mainline) | no |
| Snapshot | CRIU (fragile) | runsc checkpoint | VM snapshot | first-class | trivial |

---

## 3. Platform landscape (2026)

| Platform | Isolation | Notable mechanics | Positioning |
|---|---|---|---|
| **E2B** | Firecracker microVMs | Templates built from a Dockerfile and snapshotted, so sandboxes start from a snapshot (~150–200 ms reported create). Pause/resume persists memory and filesystem. Open-source infra (Nomad + Firecracker orchestrator). SDKs for code interpreter, commands, and filesystem. | General agent sandboxes. Many AI app builders. |
| **Modal** | gVisor | Sandboxes created programmatically at large fan-out (Modal claims 1M+ sandboxes in under a minute). Memory snapshots via gVisor checkpoint/restore (restoring creates a *new* clone). Filesystem snapshots. GPUs. Default 5-min timeout, 24 h max. | RL rollouts, evals, code-RL at scale, GPU tasks |
| **Daytona** | containers (Docker; Kata/Sysbox options) | Advertises sub-90 ms creation. Persistent workspaces. Archive/restore. | Dev environments and agent workspaces |
| **Morph Cloud** | VMs with **Infinibranch** | Snapshot a *running* VM and **branch** it into N copies quickly (copy-on-write memory and disk). Pitched for tree search, parallel agent exploration, and RL. | Branching / search over environment states |
| **Vercel Sandbox** | Firecracker | Ephemeral Linux VMs for AI-generated code | App builders |
| **Fly.io Machines / Sprites** | Firecracker | Fast start/stop of persistent VMs. Sprites add checkpoint/restore for agent workspaces. | Per-user persistent VMs |
| **OpenHands runtime** | Docker container per session (also remote and Modal/E2B runtimes) | An **action execution server** inside the container receives actions (cmd, ipython, browse, file edit) over HTTP. The runtime image is built on the user's base image. | Open-source coding agent |
| **SWE-bench harness** | Docker images per repo/instance (base → env → instance layers) | See file 04 | Evals |

**How OpenHands works** (a good pattern to describe in interviews):
- The agent controller runs outside the sandbox and talks to a server inside the container.
- The container image is built as `base image + OpenHands runtime layer` (a Python env and the action server), tagged by hash for reuse.
- Actions go in and Observations come back as events. **The LLM never has credentials to the host**, because the controller mediates everything.

---

## 4. Core mechanisms in depth

### 4.1 Cold start anatomy and how to kill it

```
cold start = schedule (pick host) + fetch image/rootfs + create isolation (VM boot / netns) +
             start runtime (init, agent server) + app warmup (pip install, git clone, build cache)
```

Typical budget for a coding task without optimization: schedule 50 ms + image pull 5–60 s (cold) + boot 150 ms + `git clone` 2–30 s + `npm ci` / `pip install` 10–120 s. **Dependency setup dominates.** The fixes:

1. **Pre-baked images per repo** (like the SWE-bench instance images): dependencies installed at build time and rebuilt on lockfile change.
2. **Lazy image loading** (eStargz, SOCI, Nydus): start before the full image is pulled and fetch blocks on demand.
3. **Snapshot after setup:** run the setup script once, snapshot memory and disk, then restore per task. Codex cloud caches containers after setup scripts, invalidated when settings change.
4. **Warm pools:** keep N pre-booted sandboxes per popular template, with N sized by Little's law (§6).
5. **Copy-on-write clones** of a golden disk (dm-thin snapshots, qcow2 backing files, btrfs/xfs reflinks, ZFS clones), so creating a 20 GB rootfs is O(1).

### 4.2 Snapshot/restore

- **Memory snapshot:** dump guest RAM and vCPU/device state. A 2 GiB guest produces a file of up to 2 GiB, which can be sparse or compressed.
- **Restore strategies:**
  - *Eager:* read the whole file. Slow for large guests.
  - *Lazy mmap (MAP_PRIVATE):* page-fault on demand. Fast start, but a page-fault storm on first touch.
  - *Userfaultfd + prefetch working set:* record which pages were touched during a previous restore and prefetch those first. This is the approach of AWS Lambda SnapStart and the "REAP"/FaaSnap research.
- **Disk snapshot:** a CoW layer over a base image, so a snapshot is just the delta.
- **Branching (Morph-style):** fork a running VM into N children that share memory pages CoW, like `fork()` at VM granularity. This enables **best-of-N from an identical mid-trajectory state** (tree search, MCTS, RL with branching). Children must have their identity fixed: new MAC/IP, reseeded RNG, adjusted clocks.
- **Pause/resume for long waits:** if an agent waits for human approval for an hour, snapshot to disk and release the RAM.

### 4.3 Filesystem diffs and results extraction

Getting results out of a sandbox:
- **git-based:** `git diff` / `git format-patch` against the base commit. This is the cleanest for code agents: reviewable, appliable, and Codex cloud produces exactly this kind of diff and PR.
- **overlayfs upper dir:** the upper layer *is* the diff (watch out for whiteouts and opaque dirs).
- **Block-level diff** of the CoW disk: fast but opaque.
- **Artifacts:** test logs, screenshots, and coverage, uploaded to object storage with signed URLs.

### 4.4 Network egress control

**Default-deny**, then allow selectively:
1. Run the sandbox in its own network namespace (or VM tap device) with **no route except to an egress proxy**.
2. Use an **HTTP(S) CONNECT proxy** that enforces a domain allowlist (e.g. `pypi.org`, `files.pythonhosted.org`, `registry.npmjs.org`, `github.com`). Domain checks rely on SNI or CONNECT host. Use DNS resolution at the proxy to avoid DNS-rebinding bypasses.
3. **Block link-local and private ranges** (169.254.169.254 metadata, 10/8, 172.16/12, 192.168/16, IPv6 ULA and link-local) at the host firewall (nftables) *as well as* at the proxy.
4. **Rate- and size-limit** egress to make bulk exfiltration costly, and log every connection.
5. **Method restrictions:** allowing only GET to package registries reduces the risk of exfiltration by POST.
6. **TLS interception (MITM)** with an injected CA allows path-level policy and credential injection, but breaks certificate pinning and raises trust questions.

Codex's own approach: the cloud agent phase runs offline by default, with optional domain allowlists and HTTP-method restrictions. The CLI has a `network-proxy` crate and seccomp network blocking under the Linux sandbox.

**Why allowlists are not enough:** an allowed `github.com` can still exfiltrate data via a gist or an issue comment. Prompt injection plus any write-capable egress equals an exfiltration channel. Pair egress policy with **no secrets inside** and **human review of outbound writes**.

### 4.5 Secrets handling

- **Never put long-lived secrets in the sandbox.** Assume everything in the sandbox is readable by the model and therefore by an attacker who controls its inputs.
- Patterns:
  1. **Credential-injecting proxy:** the sandbox calls `https://api.github.com` through the proxy, and the proxy attaches the token *outside* the sandbox, scoped per task. The model never sees the token.
  2. **Short-lived, least-privilege tokens:** a GitHub App installation token scoped to one repo with ~1 h TTL, or cloud STS credentials with a session policy.
  3. **Setup-phase-only secrets:** available while running the setup script (installing private packages) and **removed before the agent phase**. Codex cloud documents this: secrets are available only to setup scripts.
  4. **Workload identity:** the sandbox gets an OIDC identity and exchanges it for scoped credentials (Codex has `workload-identity` and `agent-identity` crates).
- **Output scanning:** scan diffs and logs for leaked secret patterns (gitleaks/trufflehog-style) before they leave the platform.

### 4.6 Resource limits

- cgroups v2: `cpu.max`, `memory.max` + `memory.swap.max=0`, `pids.max` (fork bombs), `io.max`.
- Disk: per-sandbox quota (XFS project quotas, or a fixed-size block device).
- Wall-clock: hard kill at deadline. Idle kill when no activity occurs for X minutes.
- Abuse detection: CPU at 100% for a long time, or connections to mining-pool domains.

---

## 5. System design: multi-tenant agent execution platform

### 5.1 Requirements

**Functional:**
- Create a sandbox from a template (image plus setup), exec commands (streaming stdout/stderr), read and write files, snapshot/fork/pause/resume, extract a diff or artifacts, and destroy.
- Per-tenant network policy and secrets bindings.
- SDK and API (REST plus WebSocket for streams).

**Non-functional:**
- Strong isolation between tenants (untrusted code).
- P50 create < 300 ms and P99 < 2 s from a warm template.
- Scale: **50k concurrent sandboxes**, peak creation **2,000/s** (RL bursts).
- Durability of snapshots. 99.9% control-plane availability.
- Cost efficiency through bin-packing and overcommit.

### 5.2 Capacity estimates

- Sandbox shape: 2 vCPU, 4 GiB RAM, 10 GiB disk (CoW over a template).
- Average utilization: agent sandboxes are idle most of the time while waiting for the LLM, typically 10–20% CPU. **Overcommit CPU 4×** and **memory 1.5×** (with balloon and free-page reporting, KSM or page dedup across identical guests).
- Host: 96 vCPU / 768 GiB / 7.6 TB NVMe bare metal (needed for KVM).
  - CPU bound: 96 × 4 / 2 = 192 sandboxes.
  - Memory bound: 768 × 1.5 / 4 = 288.
  - Disk: deltas average 1–2 GiB, so 3,800+.
  - → **~190 sandboxes per host** (CPU-bound).
- 50k concurrent / 190 ≈ **265 hosts**, plus 20% headroom for failures and bursts, ≈ **320 hosts**.
- Creation rate: 2,000/s across 320 hosts ≈ 6.3/s per host, well under Firecracker's ~150/s per host. The bottleneck is the **control plane and template distribution**, not the VMM.
- Template storage: 500 templates × 5 GiB = 2.5 TB in object storage. A host-local cache of the hottest 50 is 250 GiB of NVMe.
- Snapshot storage: 20% of sandboxes paused × 50k × (4 GiB mem + 1.5 GiB disk delta) ≈ 55 TB. Compress about 2–3× and tier to object storage after 1 h.
- Network: agent tasks are mostly small. Package downloads at bursts are large, so put a **pull-through cache** (PyPI, npm, apt, crates mirrors) inside the region. That cuts egress and speeds setup.

### 5.3 Architecture

```mermaid
flowchart TB
  subgraph Clients
    SDK[SDK / API clients<br/>agents, RL trainers, eval harness]
  end
  SDK --> GW[API Gateway<br/>authN, tenant quotas, rate limit]
  GW --> CP[Control plane<br/>Sandbox API svc]
  CP --> DB[(Metadata DB<br/>Postgres/Spanner:<br/>sandboxes, templates, snapshots)]
  CP --> SCH[Scheduler<br/>bin-pack + template locality]
  SCH --> H1[Host agent 1]
  SCH --> H2[Host agent N]
  subgraph Host["Bare-metal host"]
    H1 --> POOL[Warm pool<br/>restored-but-idle VMs]
    H1 --> VM1[microVM<br/>jailer+Firecracker]
    H1 --> VM2[microVM]
    VM1 -. vsock .-> EXA[In-guest exec agent<br/>PTY, files, streams]
    H1 --> TC[(Template/snapshot cache<br/>NVMe)]
  end
  TC <--> OBJ[(Object store<br/>templates, snapshots, artifacts)]
  VM1 --> NET[Per-VM tap → host nftables]
  NET --> EGP[Egress proxy fleet<br/>allowlist, cred injection, logging]
  EGP --> MIR[Package mirrors<br/>pull-through cache]
  EGP --> INET[(Internet)]
  CP --> BUS[[Event bus: lifecycle, usage]]
  BUS --> BILL[Metering/billing]
  BUS --> OBS[Logs/metrics/audit]
  SDK <-. WebSocket exec streams .-> EDGE[Stream router] <-.-> H1
```

### 5.4 Deep dives

**Scheduling:**
- Score hosts by (has template cached) > (has a warm pool slot for the template) > (load, spread across AZs).
- **Template locality** saves pulling 5 GiB. Use consistent hashing of template ID onto a host subset to keep caches hot without replicating everything everywhere.
- Admission control per tenant (concurrent-sandbox quota) and global, with backpressure via 429s rather than queueing forever.

**Warm pools:**
- Pool size per template from Little's law: `N = λ × T_refill`. With λ = 20 creates/s for a hot template and T_refill (restore + health check) = 0.5 s, N ≈ 10 per region, plus a burst buffer.
- For RL bursts, the trainer **pre-declares** demand ("I'll need 5,000 of template X at 14:00") so the pool can pre-scale.

**Exec path:**
- Client WebSocket → stream router → host agent → vsock → in-guest agent → PTY.
- Multiplex stdout/stderr with sequence numbers so clients can resume after reconnecting. Buffer the last N KB on the host.
- Back-pressure: cap output rate and truncate huge outputs, because the LLM cannot read 50 MB of logs anyway.

**Snapshots and forking:**
- Snapshot = pause vCPUs → dump memory (diff snapshot against the restore base if supported) → flush the disk delta → upload asynchronously.
- Fork = restore N times from the same snapshot on hosts that have it cached, then **re-identify** each clone: new netns/IP/MAC, RNG reseed via vmgenid, clock sync, new hostname.

**Isolation choice:** Firecracker for untrusted multi-tenant work. gVisor is acceptable for lower cost and higher density when you also need GPUs (nvproxy) and fast fan-out. Plain containers only for single-tenant or internal trusted workloads.

**Security layering:** jailer + seccomp around the VMM, a minimal guest kernel config, no host filesystem passthrough (virtio-blk only, no virtiofs to host paths), a per-tenant egress policy compiled to proxy config, and the metadata IP blocked at nftables.

### 5.5 Bottlenecks and scaling

| Bottleneck | Symptom | Fix |
|---|---|---|
| Template distribution | First create on a host takes 30 s+ | P2P distribution (Dragonfly/Kraken), lazy block fetch, pre-seeding hot templates |
| Restore page-fault storms | P99 exec latency spikes after restore | Working-set prefetch (uffd), huge pages |
| Control-plane DB | Write contention at 2k creates/s | Shard by tenant; state machine in DB with idempotent transitions; host agents own runtime state and report via heartbeats |
| Egress proxy | Package-install bursts | Horizontal scaling; mirrors; per-tenant rate limits |
| Noisy neighbours | CPU steal, IO latency | cgroup weights, `io.max`, CPU pinning for premium tiers, migrating hot sandboxes |
| Memory overcommit | OOM on host | Balloon devices, free-page reporting, swap to NVMe for paused VMs, eviction (snapshot and stop the idle ones) |

### 5.6 Failure modes

- **Host crash:** sandboxes are lost unless snapshotted. Agents should treat sandboxes as cattle. The orchestrator recreates from the last snapshot or replays the trajectory (tool calls are idempotent and logged).
- **Snapshot corruption or incompatibility** (kernel or VMM version skew): version snapshots by `(vmm_version, kernel, template_hash)` and invalidate on upgrade.
- **Stuck exec / zombie VMs:** heartbeat plus lease. The host agent kills VMs whose lease expired. GC reconciles DB state against host state, Kubernetes-style.
- **Escape attempt:** detection via seccomp violations and anomalous syscalls. Quarantine the host, kill the tenant's sandboxes, and rotate secrets.
- **Egress proxy down:** fail closed (no network), not open.

### 5.7 Trade-offs to articulate

- **Firecracker vs gVisor:** stronger boundary and full compatibility vs higher density and GPU support. Firecracker needs bare metal or nested virtualization, which costs more.
- **Snapshot everything vs rebuild:** snapshots cost storage and version brittleness. Rebuilding costs latency and compute.
- **Persistent workspaces vs ephemeral:** persistence makes UX nicer (resume the next day) but adds data-retention and security burden.
- **Network on vs off:** off is safer and reproducible but breaks `pip install` mid-task. Compromise: network during setup, then off or allowlisted for the agent phase (the Codex cloud model).

---

## 6. Useful formulas

- **Little's law:** `L = λ · W`. Concurrent sandboxes = creation rate × mean lifetime. E.g. 200 tasks/s × 4 min = 48,000 concurrent.
- **Warm pool for P99 no-wait:** model the pool as a queue. Size it so P(demand in refill window > N) < 1%. With Poisson λ·T = 10, N ≈ 18 (the 99th percentile of Poisson(10)).
- **Restore memory:** if only a working set of W pages is touched, restore cost ≈ W × page-fault latency (~2–10 µs local NVMe, 50–200 µs remote) rather than full-RAM copy time.

## 6.5 Cheat sheet: choosing an isolation stack

| Situation | Recommended stack | Why |
|---|---|---|
| Developer laptop, agent edits own repo | Seatbelt / bwrap + seccomp + approval prompts (Codex CLI model) | Low overhead, full toolchain, main risk is mistakes not adversaries |
| Single-tenant CI-like agent jobs | Containers (rootless) + network policy | Trusted code owner; simplicity |
| Multi-tenant SaaS code execution | Firecracker/Kata microVM + egress proxy + no secrets inside | Kernel-exploit resistance; per-tenant blast radius |
| GPU notebooks / ML agents, multi-tenant | gVisor (nvproxy) or Kata with GPU passthrough | Firecracker lacks GPU |
| Tiny pure functions (math, JSON transform) | WASM / V8 isolates | µs startup, minimal surface |
| RL rollouts with branching | microVM snapshots with CoW fork (Morph/E2B-style) or gVisor checkpoint | Cheap mid-trajectory forks |
| Browser agents | Chromium in gVisor/microVM, per-task context | Browsers are huge attack surfaces themselves |

### Lifecycle state machine (what your control plane stores)

```
REQUESTED → SCHEDULED → BOOTING → READY ⇄ RUNNING(exec)
                                   ↓ pause        ↑ resume
                                 PAUSED(snapshot in object store)
READY/RUNNING/PAUSED → TERMINATING → TERMINATED
any → FAILED (with reason: boot_error | host_lost | oom | timeout | policy_violation)
```
Transitions are idempotent and keyed by `(sandbox_id, generation)`; host agents report observed state, the control plane reconciles desired vs observed (Kubernetes-style), and a GC sweeps leases that expired.

---

## 7. Interview questions (with model answers)

**Q1. Why are containers not enough for multi-tenant agent code execution?**
Containers share the host kernel. Isolation relies on namespaces, cgroups, seccomp, and LSMs, and every kernel bug reachable from ~350 syscalls is a potential escape (Dirty Pipe, io_uring CVEs). For untrusted, adversarially-steered code you want a second boundary: gVisor's user-space kernel (~70 host syscalls) or a microVM's hardware virtualization with a tiny VMM.

**Q2. Explain how Firecracker restores a VM in milliseconds.**
A snapshot stores guest memory as a file plus vCPU and device state. On restore the VMM `mmap`s the memory file `MAP_PRIVATE`, so nothing is copied up front. Pages fault in lazily, and writes are copy-on-write so many clones share one file. Device state is reloaded and vCPUs resume. Costs move to first-touch page faults, which you mitigate with working-set prefetch through userfaultfd. Clones need re-identification (RNG, network, clock).

**Q3. How would you let an agent `pip install` without letting it exfiltrate data?**
- Default-deny networking, with egress only through a proxy.
- Allowlist package domains, ideally pointed at an internal pull-through mirror. Restrict methods (GET only to registries).
- Block metadata and private IPs and log everything.
- Keep no secrets in the sandbox.
- Better still, install dependencies during a setup phase, snapshot, and run the agent phase offline.

A residual risk remains: encoding data in GET request paths to an allowed domain. That is why mirrors (whose upstream is fetched by the mirror, not the sandbox) and no-secrets-inside matter.

**Q4. Where do secrets go if the agent needs to push to GitHub?**
They stay outside the sandbox. The orchestrator, not the model, performs `git push` and PR creation using a GitHub App installation token scoped to one repo with a short TTL. Alternatively a credential-injecting proxy attaches auth to allowed requests. Secrets needed for setup (private registries) exist only during setup and are scrubbed before the agent phase. Scan outbound diffs for secrets.

**Q5. gVisor vs Firecracker: pick one for an RL rollout farm that needs 100k sandboxes/hour, some with GPUs.**
gVisor (the Modal model) suits GPU tasks (nvproxy), high density, and container-image compatibility, and runs on ordinary VMs without nested virtualization. Firecracker gives the strongest isolation and first-class snapshot branching but has no GPU and needs bare metal. A pragmatic answer: Firecracker for CPU-only code tasks where reward hacking and escape attempts are a concern, gVisor or Kata for GPU tasks. Either way, add egress lockdown and resource caps.

**Q6. How do you get the agent's work out of the sandbox?**
For code, `git diff` against the base commit (or `format-patch` with commit messages), stored as an artifact and applied in a trusted environment that runs CI before any merge. Also collect test logs, screenshots, and structured results. Never trust sandbox-produced metadata such as "tests passed": re-run verification in a clean environment.

**Q7. Size a fleet for 30k concurrent sandboxes at 2 vCPU / 4 GiB.**
With 4× CPU overcommit on 96-vCPU hosts you get about 190 per host (CPU-bound; memory at 1.5× allows 288). 30k / 190 ≈ 158 hosts, plus 20–25% headroom ≈ 200 hosts. Check creation rate against per-host VMM limits and control-plane QPS, template cache size, and snapshot storage.

**Q8. What breaks when you clone a running VM N times?**
Identical RNG state (crypto keys, UUIDs collide), the same MAC/IP, duplicated TCP connections that the peer sees as confused state, identical machine-id and hostname, clock drift, and licence or lease tokens. Fix with vmgenid-triggered reseed, network re-config through the guest agent, dropping connections, and clock sync.

**Q9. A tenant's agent runs `while true; do :(){ :|:& };: ; done`. What protects other tenants?**
`pids.max` in cgroups (fork bomb), CPU quota (`cpu.max`), the VM's own vCPU limits, and a wall-clock timeout. Also host-level per-VM CPU accounting and kill policies, plus abuse detection that flags tenants repeatedly hitting limits.

**Q10. Design the exec streaming API.**
A WebSocket (or gRPC bidi stream) per exec session, with messages `{stdin}` up and `{seq, stream: stdout|stderr, data}` down, then `{exit_code, signal, duration, truncated}`. Sequence numbers allow resume after reconnect. A host-side ring buffer holds recent output. Rate-limit and cap total output (head+tail retention for LLM consumption). Support timeouts and kill. Use PTY mode for interactive tools.

**Q11. How does OpenHands structure its runtime, and why?**
The agent controller (LLM loop) runs outside the sandbox, and a Docker container runs an action-execution server. Actions (bash, IPython, file edit, browse) are sent over HTTP and observations come back. Benefits: the LLM process and credentials are never inside the sandbox, any base image can be wrapped by layering the runtime, and the runtime is pluggable (local Docker, remote, Modal, E2B).

**Q12. Why snapshot after setup instead of building a fatter image?**
Images capture the filesystem but not process state: warmed language servers, compiled build caches in memory, started databases, JIT caches. Memory snapshots capture everything and restore in milliseconds. Images are simpler, portable, and diffable. Use both: an image for reproducibility and a snapshot as a cache keyed by (image hash, setup script hash).

---

## 8. Hands-on mini-projects

### H1. Firecracker hello-world with snapshot timing

```bash
# On bare-metal Linux or a VM with nested virt (check /dev/kvm)
# 1) Download firecracker release + a quickstart kernel and rootfs (see firecracker getting-started docs)
# 2) Boot, then snapshot via API socket:
curl --unix-socket /tmp/fc.sock -X PATCH http://localhost/vm -d '{"state":"Paused"}'
curl --unix-socket /tmp/fc.sock -X PUT http://localhost/snapshot/create \
  -d '{"snapshot_type":"Full","snapshot_path":"./snap","mem_file_path":"./mem"}'
# 3) Start a fresh firecracker process and time restore:
time curl --unix-socket /tmp/fc2.sock -X PUT http://localhost/snapshot/load \
  -d '{"snapshot_path":"./snap","mem_backend":{"backend_type":"File","backend_path":"./mem"},"resume_vm":true}'
```

Measure cold boot vs restore. Then touch 1 GiB of memory in the guest before snapshotting and measure first-access latency after restore. That latency is the page-fault storm.

### H2. Compare isolation overhead

Run `sysbench cpu`, `sysbench fileio`, and a `git status` loop on a big repo under `runc`, `runsc` (gVisor; `docker run --runtime=runsc`), and a Firecracker VM. Plot the overheads. Syscall-heavy `git status` shows gVisor's cost.

### H3. Egress proxy with allowlist

Create a network namespace with `ip netns`, give it a veth pair to the host, and route only to a local `tinyproxy` or `mitmproxy` with an allowlist script. Try `curl https://pypi.org` (allowed), `curl https://example.com` (denied), and `curl http://169.254.169.254` (blocked by nftables). Write the nftables rules yourself.

### H4. Mini sandbox service

Build a FastAPI service with `POST /sandboxes` (docker run with `--network none --pids-limit 256 --memory 1g --cpus 1 --read-only --tmpfs /tmp`), `POST /sandboxes/{id}/exec` (WebSocket stream), `GET /sandboxes/{id}/diff` (`git diff` inside), and `DELETE`. Add a warm pool of 5 and measure create latency with and without the pool.

### H5. Read Codex sandboxing

Read `codex-rs/linux-sandbox` (bwrap argument construction), `codex-rs/sandboxing`, and `codex-rs/network-proxy`. List which paths are writable, how network is blocked, and how escalation requests reach the user.

---

## 9. Sources

- Firecracker paper (NSDI 2020): https://www.usenix.org/conference/nsdi20/presentation/agache
- Firecracker snapshot docs: https://github.com/firecracker-microvm/firecracker/blob/main/docs/snapshotting/snapshot-support.md
- gVisor architecture: https://gvisor.dev/docs/architecture_guide/
- gVisor systrap platform: https://gvisor.dev/blog/2023/04/28/systrap-release/
- Modal gVisor maintainer post: https://modal.com/blog/modal-gvisor-maintainer
- Modal sandbox security and isolation: https://modal.com/docs/guide/sandbox-security-and-isolation
- Kata Containers architecture: https://github.com/kata-containers/kata-containers/tree/main/docs/design/architecture
- E2B infra (open source): https://github.com/e2b-dev/infra
- E2B docs: https://e2b.dev/docs
- Daytona docs: https://daytona.io/docs/en/sandboxes
- Morph Cloud Infinibranch: https://cloud.morph.so/docs
- Fly.io vs Modal comparison: https://fly.io/learn/fly-vs-modal/
- Comparison: E2B / Modal / Daytona (LogRocket): https://blog.logrocket.com/comparing-ai-agent-sandbox-platforms-e2b-modal-daytona-and-more/
- OpenHands runtime architecture: https://docs.all-hands.dev/usage/architecture/runtime
- OpenHands paper: https://arxiv.org/abs/2407.16741
- Codex cloud environments (setup scripts, internet access): https://developers.openai.com/codex/cloud/environments
- Codex sandboxing and approvals: https://developers.openai.com/codex/security
- Wasmtime: https://docs.wasmtime.dev/
- Dirty Pipe (CVE-2022-0847): https://dirtypipe.cm4all.com/
- AWS Lambda SnapStart: https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html
- eStargz / lazy pulling: https://github.com/containerd/stargz-snapshotter
- Codex source: `codex-rs/linux-sandbox`, `codex-rs/bwrap`, `codex-rs/sandboxing`, `codex-rs/network-proxy`, `codex-rs/windows-sandbox-rs`, `codex-rs/execpolicy`
