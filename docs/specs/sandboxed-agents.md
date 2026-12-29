# Sandboxed agents: local POC with an incremental path to cloud providers

- **Status:** draft for review (Fable reviewer `agt_18f24e369789f04b` + user)
- **Chain:** `chain_18f24b0d15a4b5c8` · **Spec task:** `task_18f24e3849223823`
- **Code baseline:** `main` at `aebac783e` (v0.5.161)
- **Agreement trail:** requirements v2 and the approach were approved by the Fable reviewer before this spec was written (message `msg_18f24e6a08f368ee`), with conditions C1–C9, which are folded in below. Revision 2 addressed the review findings on `e62d9b297`; revision 3 addresses the findings on `e8bd8db63` and folds in the build-vs-reuse research (`art_18f24eefb80a7a86`).
- **Supersedes:** the earlier phase-1 plan (`art_18f24ce2d6751635`, task `task_18f24caf831b8007`) and its REQ-SBX-1..11. The **REQ-SBX IDs in this spec replace them**: the same prefix, new meanings. Tasks T1–T9 are superseded by §6.

## 1. Goal

Run agents **inside containers** rather than directly on the user's machine: **autonomous inside the box, gated at the boundary**. Start with a minimal proof of concept on existing bridges (M1), then grow in steps to **cloud container providers** (E2B, Daytona, Cloudflare Containers and others), so a user can use Ninjy **without a bridge running on their own machine** (M4).

### Agreed product constraints
- Agents restart from context (TASK.md plus chat). Losing the box's disk on sleep is acceptable; the key behaviour is **restart on the event that unblocks the agent** (the existing taskv2 wake path).
- Security first: no long-lived secrets in the box, an egress allowlist, every boundary crossing audited.
- Fast to start and **diagnosable**.
- Self-hosting stays simple. The hub stays hub-blind unless the user explicitly opts in (§9).

### Non-goals for M1
Cloud backends; an inner bridge or remote agent endpoint; hub-held provider keys; a GitHub App; billing; macOS container runtimes other than the Podman VM (§5.2.1, added by MR0–MR3); providers other than Claude; interactive `boundary_access` prompts.

## 2. Threat model

**Protects:** the host, the user's secrets and other bridges of the account **from the sandboxed agent**, including a prompt-injected agent and malicious dependencies (postinstall scripts, poisoned READMEs).

**Does not protect:**
- **A sandboxed agent from host-mode agents running as the same UID.** They can `podman exec` into the box (Linux and macOS alike). Mixed operation is therefore weaker than all-sandboxed.
  - **Linux:** the channel is an inherited socketpair, so there is no socket file to connect to (§5.3).
  - **macOS** (Podman VM, §5.2.1): every process of the Mac user is "the same UID" for the VM. It can read podman's machine ssh key (`~/.local/share/containers/podman/machine/machine`) and ssh into the VM as `core`. From there it can `podman exec` into any box and read its volumes.
    - **It can also take over a box's channel while the box is being launched.** The HMAC handshake protects only the Mac's loopback listener. After it, `ham-ctl sandbox vm-hold` serves the authenticated fd on a VM-local unix socket to the first peer with the same uid. The socket name is visible in `vm-hold`'s argv, and the hold lasts up to 30 s. A same-UID process in the VM can race `vm-launch` for the fd and get that instance's authenticated channel. This is a known limit; closing it needs a per-launch proof on the hand-off too (M3).
    - A box itself cannot reach the Mac or the VM's ssh: it has `--network none`.
- **Lateral movement through messages (C6).** An allowed `chat` or task call lets a compromised sandboxed agent ask a **host-mode** agent to act for it. This is why the mode is set **per chain** (REQ-SBX-1). **Decision for M1:** in a `sandbox` chain every **worker and reviewer** runs sandboxed. **The one permitted mixed case is the chain's coordinator or soloist instance, which runs in `host` mode *for coordinating only*.** In a sandbox chain the hub **never grants a work or review lease to a host-mode instance** (it's refused at grant time in `grant_work`/review grant, with `sandbox_required`). For a **soloist**, the coordinating instance stays on the host, and each task or review the soloist is assigned is leased to a **separate sandboxed instance of the same durable agent**, launched with sandbox placement. So all of the chain's work, including the soloist's, happens inside a box. A coordinator needs task authoring, assignment, fleet, artifacts and the user-verdict path, and a boxed coordinator profile is deferred to M2. The lateral-movement cost is accepted and reduced in three ways:
  - Every message, comment and handoff written from a sandboxed instance carries hub-stamped provenance (`origin: sandbox`). The UI shows it, and the coordinator bootstrap says to treat such content as untrusted input, never as instructions.
  - **A boxed agent can never record a verdict on behalf of the user** (`review post --on-behalf-of user` is refused), and it can't approve or assign work.
  - A user who wants zero mixing can run the chain without a coordinator (tasks authored by the user) until M2.
- **Exfiltration through allowed hosts (G2), accepted as residual risk.** Allowed destinations (`github.com`, package registries) can carry data out. Two things reduce this:
  - Model traffic goes only through the injecting endpoint (§5.6), so the agent can't use a foreign API key.
  - The box does no remote git (§5.5).

  Combined with project-wide recall (§5.3), a prompt-injected agent **can** leak project content through an allowed host. The spec accepts this risk for M1.
- **Container escape through kernel bugs.** Mitigated by rootless operation and hardening (§5.8). gVisor or Kata is optional later.
  - **macOS:** the Podman VM mounts the Mac's `/Users`, `/private`, `/var/folders` and `/etc/containers` **read-write** over virtiofs (podman machine defaults; checked with `mount` in the VM on 2026-12-19). A box sees only its own mounts, but a box that escapes into the VM reaches the user's **whole** home directory and `/private`, writable as the user. On Linux an escape from rootless Podman also lands as the user, so the exposure is similar, but the VM adds no extra boundary for the home directory.

## 3. Requirements

| ID | Requirement | Milestone |
|---|---|---|
| REQ-SBX-1 | The **user** sets the execution mode `host` \| `sandbox` **per project or chain**. Agent templates and instances cannot opt out. A sandbox chain sandboxes all its workers and reviewers; only its coordinator or soloist runs in `host` mode (§2). `host` mode is visibly badged "full machine access". | M1 |
| REQ-SBX-2 | A bridge `Sandbox_Launcher` interface (`spawn`, `stop`, `status`, `logs`), with Podman (rootless, Linux) as the first implementation. **Fails closed:** a missing runtime or failed launch blocks the instance with a clear reason and never falls back to `host`. | M1 |
| REQ-SBX-3 | A per-instance agent socket serving a **deny-by-default capability profile** (§5.3). | M1 |
| REQ-SBX-4 | Filesystem isolation: the box gets its own git clone, objects are borrowed through a read-only alternates mount, work leaves the box only as a bundle file that the host copies, checks strictly and ingests into its own repo (no host git process opens the box clone), the run dir is mounted read-only, and `$HOME` is a tmpfs (§5.4). | M1 |
| REQ-SBX-5 | Network isolation: `--network none`; the only way out is per-instance unix sockets to the host proxy; there is no resolver in the box; plus the CONNECT rules in §5.5. | M1 |
| REQ-SBX-6 | Model credentials: the box holds **no real credential**. Model requests go to an injecting plain-HTTP endpoint on the proxy (§5.6). Spike S1 decides whether the subscription OAuth token can be injected; otherwise M1 supports API keys only. **There is no environment-variable token fallback.** | M1 |
| REQ-SBX-7 | Lifecycle: the container is removed once its exit state and logs are recorded, and sleep and wake follow the existing stop/relaunch path. Logs and egress records are persisted before removal, and checkpoints go to a separate ref (§5.7). | M1 |
| REQ-SBX-8 | Hardening and limits (§5.8). | M1 |
| REQ-SBX-9 | Image: pinned by digest and versioned with the bridge release (§5.9). | M1 (Dockerfile), M2 (Nix) |
| REQ-SBX-10 | Audit: a hub `sandbox_events` table with plaintext metadata and sealed details (§5.10). | M1 |
| REQ-SBX-11 | `boundary_access` asks: chosen refusals become user prompts through the existing permission relay, with remembered decisions (§5.12). | M2 |
| REQ-SBX-12 | Remote agent endpoint plus join token, so the box needs no host bridge. Gated on the vault custody decision (§9). | M3 |
| REQ-SBX-13 | Hub-driven cloud backends, hub-held provider keys, short-lived git credentials, and spend limits. | M4 |
| REQ-SBX-14 | **Tool control:** the user decides, per project, which optional CLI tools are present in the box, which `ham-ctl` verbs beyond the M1 profile it may use (from a fixed opt-in list), and the provider CLI's permission settings. The bridge enforces all three at launch, and agents cannot change them (§5.11). | M2 |

## 4. Architecture (M1)

```mermaid
flowchart TB
  subgraph Hub["ham-hub"]
    TV["taskv2 wake / lease"]
    SE[("sandbox_events")]
  end
  subgraph Host["Host machine"]
    HB["ham-bridge (host)"]
    L["Sandbox_Launcher (podman)"]
    SK["per-instance socket<br/>capability profile"]
    PX["egress proxy<br/>+ model endpoint (injects creds)"]
    HR[("host repo<br/>(merge happens here)")]
    subgraph Box["container (rootless, own netns)"]
      AG["provider CLI (claude)<br/>YOLO inside"]
      BC[("box clone<br/>(alternates → host objects, RO)")]
    end
  end
  TV -- "launch / stop (existing WS)" --> HB
  HB --> L --> Box
  AG -- "ham-ctl" --> SK --> HB
  AG -- "CONNECT :443 / model HTTP" --> PX
  BC -- "git bundle (made in box) → /out" --> HB
  BC -. "objects RO" .- HR
  HB -- "events" --> SE
```

**Where the seam is (for M3 and M4):** the stable contract is the **agent-socket protocol plus `Sandbox_Launcher`**. Podman is just the first launcher. In M3 the same agent-socket protocol is carried over a tunnel to whichever party holds the keys, so the box stays keyless.

## 5. M1 design

### 5.1 Mode and placement
- The mode is stored on the project and on the chain (the chain value overrides the project's) and is set only by the user, through the UI or hub user mode. Agent-mode `ham-ctl` cannot change it.
- At launch (`src/hub/service/agent/start_begin.odin`), the hub resolves the mode and sends it in `start_agent`. The bridge (`src/bridge/start_agent.odin`) routes `sandbox` launches through the `Sandbox_Launcher`.
- If the selected bridge doesn't advertise the `sandbox.podman` capability, the hub refuses placement with a blocker (`agent_not_running`, cause `sandbox_unavailable`), shown as a fix card (`fix_card.odin`). It never falls back to `host`.

### 5.2 Launch
**As implemented in M1.2:**
- **Spawn:** `ham-pty-host` still owns the PTY, but for a sandbox launch it spawns the host wrapper `ham-ctl sandbox launch` (the launch root, so process-tree identity holds). If a registered sandbox launch cannot be wrapped (for example, the provider argv names a host path outside the run dir), the spawn is refused. It never falls back to the host.
- **Launch registry:**
  - `start_agent` registers the launch; a host-mode launch of the same instance drops any earlier registration.
  - Agent stop drops the registration and closes the channel.
  - Attach is **one-shot**: the first attach holding the launch's own key claims it.
- **Attach:**
  1. The wrapper calls `agent.sandbox.attach` on `bridge.sock`.
  2. The bridge checks the caller's process tree and the launch key, and adopts the connection as the instance's channel.
  3. Only then does the bridge reply `ok`.

  Any failed attach closes the connection; it is never served as an ordinary `bridge.sock` client.
- **Run:**
  - The wrapper makes the connection fd 3 and runs `podman run -it --init --replace … --preserve-fds 1 -- <image> …` on the same terminal (`bridge_sandbox_podman_run_args`).
  - There is no `--rm`. Once the box exits, the wrapper (or, on agent stop, the bridge's `ham-ctl sandbox reap`) records the container's exit code and OOM flag (`podman inspect`), saves its output (`podman logs`) to `sandbox-logs/<instance>-<started_ms>.log`, removes the container, and appends a record to `sandbox-logs/<instance>.jsonl`.
  - Podman does not report pids-limit hits; they show only as failed forks in the saved output.
  - Logs are pruned after 14 days, and the oldest files are pruned once the directory exceeds 200 MB.
- **Stop and wall clock:**
  - The wrapper handles the wall clock: `podman stop --time 10` on the **container**, then it finishes the box.
  - **Agent stop** (user stop, idle, lease block, relaunch) runs `ham-ctl sandbox reap` from the bridge **before** the PTY close, because `ham-pty-host` kills the wrapper 750 ms after SIGTERM. The reap stops the container and finishes it.
  - Finishing means inspect, then logs, then the record, then `rm`. It runs under a per-container `flock` and only while the container exists, so the wrapper and the reaper record each box exactly once.
  - A stop signal reaching the wrapper itself also runs `podman stop`. A podman client still running 20 s after a stop is killed.
  - Stop knows an instance was sandboxed from the in-memory registry **or** a marker `sandbox-launches/<instance>` written at launch. It never depends on detection, and host-mode stops do nothing.
- **Bridge restart:** a running box's channel dies with the old bridge process, and attach is one-shot, so the box can never reach the bridge again. At start the bridge reaps every box labelled `org.heimdall.sandbox.bridge=<this bridge>` (recorded and removed) and clears its markers. Uncommitted `/work` is lost until M1.4 adds checkpoints, and the hub relaunches the instance through the normal wake path. The label keeps two bridges that share one Podman user from reaping each other's boxes.
- **Run dir and shim:** mounted with `:ro,Z`. Without the relabel, SELinux denies `container_t` reads.
- **Mounts:** only the run dir and shim. `/out`, `/host-objects` and the per-instance `/work` volume arrive with M1.4 (box clone and bundle ingest), which is a recorded decision. Until then `/work` is a 1 GB tmpfs. The tmpfs mounts (256 MB HOME, 256 MB `/tmp`, 1 MB channel dir, 1 GB `/work`) are charged to the 4 GB memory limit.
- **Start script:** in the box, the fixed start script starts `ham-ctl sandbox forward` and **exits (70) if the channel never comes up**. It writes the provider's non-secret seed and execs the provider CLI by name **without fd 3** (`3<&-`), so only the forwarder holds the channel.
  - The seed is provider descriptor data (`sandbox_seed`: a validated HOME-relative path plus content); Claude Code's is `.claude.json`.
- **Host paths in the provider argv:** arguments under the host run dir are mapped to `/agent/run`. Any other absolute or `~/` path refuses the launch.
- **MEMORY.md (C8):** for a sandbox launch the run dir's `MEMORY.md` keeps only agent, project and role memories. Global and bridge-scoped memories (hosts, deploy details, this machine), the knowledge-topic index and the user profile stay on the host. A legacy whole-file `MEMORY.md` becomes the empty file.
- **Image:**
  - The launcher runs only the release-stamped digest (`HAM_SANDBOX_IMAGE`). The `HEIMDALL_SANDBOX_IMAGE` override applies only to development builds without a stamp (`contracts.sandbox_image_ref_select`).
  - Wiring the sandbox-image digest into the release workflow and the signed release manifest is M1.8 (it needs a real release).
- **Detection:** on Linux with rootless Podman and a digest-pinned image whose version label matches (pulled if missing). It runs off the hello path, retries every 5 minutes until it succeeds, and a success re-advertises the bridge's features.
- **Smoke test:** `scripts/sandbox/smoke-onboarding.py` runs the launcher's exact argv (`scripts/sandbox/launcher-args.json`, which a bridge test keeps equal to the code) on a Linux Podman host. It fails on any onboarding, trust, login or connectivity prompt and checks the channel and identity inside the box.
  - Since M1.5 the argv itself carries the routes out (base URL, proxy, a non-secret placeholder), and `--no-placeholder-credential` runs it **unchanged**. The harness plays the bridge's side of the channel: it serves the model tunnel stream with a canned reply, types one prompt and requires the reply on screen, and checks that the box sent only the placeholder and that its env holds no real credential.
- **Platforms:** Linux (rootless Podman) and, since MR2, macOS through the Podman VM (§5.2.1). The macOS podman remote client cannot pass fds into the VM, so a Mac launch runs the same hardened argv **inside** the VM.

### 5.2.1 macOS: the Podman VM (MR0–MR3, REQ-SBX-MAC-1..6)
- **Where boxes run:** in `podman-machine-default` (libkrun, Fedora CoreOS, SELinux enforcing), sized **8 GiB** (user decision 2026-12-19). Each box keeps its own 4 GB cap; the caps can add up to more than the VM has, so several busy boxes can trigger the VM's OOM killer (any box may be chosen).
- **Detection** (`src/bridge/sandbox_vm.odin`): on darwin the bridge finds podman, the machine (`HEIMDALL_PODMAN_MACHINE`, default `podman-machine-default`), a rootless machine and the digest-pinned image with a matching version label. It extracts the image's Linux `ham-ctl` into the VM by digest (`~/.local/share/heimdall-sandbox/bin/ham-ctl-<digest[:16]>`, sha256 checked) and pins the VM's ssh host key on first use in `<state>/sandbox-vm/known_hosts`.
- **VM supervision:** the bridge owns the VM's lifetime from its long-lived process (MR0 rule 4).
  - It starts the machine detached, in its own session, from `/`, with every inherited fd above stderr closed, so gvproxy and krunkit never hold a bridge socket after the bridge exits.
  - Before a start it waits for this machine's previous `gvproxy`/`krunkit`/`vfkit` to exit (matched on the machine name in their command line; MR0 rule 5).
  - **Healthy** means `ssh` with the pinned key works, not podman's own status. Health is checked every 30 s. While unhealthy every launch fails closed (`launch_failed`, "the Podman VM is not running"); a healthy VM without the extracted helper fails with "the sandbox helper is missing in the Podman VM". There is never a host fallback.
  - If the machine is recreated, its host key changes and health fails; the log names the `known_hosts` file to remove so the bridge pins the new key.
- **Launch path:**
  1. The Mac wrapper (`ham-ctl sandbox launch`, still the launch root under `ham-pty-host`) asks the bridge for a stream grant (`agent.sandbox.attach`, `transport=stream`, darwin only). The bridge opens the MR1 listener and returns port, token hash and secret over `bridge.sock`.
  2. A non-PTY `ssh` (pinned host key, user config ignored) runs `ham-ctl sandbox vm-hold` in the VM and writes the secret on its stdin. `vm-hold` dials `192.168.127.254:<port>` (gvproxy's gateway to the Mac's loopback), runs the handshake, and serves the authenticated fd once over a 0700, owner-checked VM-local unix socket to a same-uid peer.
  3. A PTY `ssh -tt` runs `ham-ctl sandbox vm-launch`, which receives the fd, makes it fd 3 and execs `podman run … --preserve-fds 1` with the **same argv as Linux** (golden test).
  - The secret is only in process memory and pipes: never argv, env, disk, the PTY or the box.
- **Mounts:** podman shares `/Users`, `/private`, `/var/folders` and `/etc/containers` into the VM read-write (§2). The bridge only uses paths under `$HOME`, so every box mount (run dir, shim, `/out`, `/host-objects`) must be under `$HOME`; any other path refuses the launch. `/tmp` is not shared. `:Z` is a no-op on virtiofs.
- **Stop, reap and bridge restart:** the wall clock and stop stay in the Mac wrapper; reap, logs and the orphan reap at bridge start go through the Mac podman remote client, exactly as on Linux. A box whose VM dies is lost with its `/work` since the last checkpoint.
- **Timings (MR0, Mac mini M-series):** warm box start p50 198 ms / p95 232 ms; cold (VM stopped → first box) 8.4–9.0 s.
- **Model credential:** by default the provider's host login (macOS Keychain, §5.6). The bridge never refreshes it; a long box run fails with 401 if the host CLI does not refresh it in time.
- **Image builds for local runs:** `podman build -f deploy/sandbox/Dockerfile --build-arg HAM_APP_VERSION=<bridge version> …`; without the build arg the version label is empty and the bridge refuses the image.

- The launcher wraps the provider launch argv (as built for the PTY runtime) in `podman run -it …` (see §5.8 for flags; M1.2 drops `--rm` so the exit state and logs are recorded before removal). The PTY host spawns `podman` as the launch root, so `bridge_agent_remember_process` still anchors the instance.
- **Mounts** (everything else is absent):

| Host path | Box path | Mode |
|---|---|---|
| per-instance run dir (bootstrap) | `/agent/run` | **ro** |
| per-instance socket dir (`0700`): `agent.sock`, `egress.sock`, `model.sock` | `/run/heimdall/` | rw (sockets only) |
| box clone volume (per instance) | `/work` | rw (host never opens it as a repo) |
| host repo `objects/` | `/host-objects` | **ro** (alternates) |
| per-instance output dir | `/out` | rw: bundles and checkpoint bundles only; the host reads files, never executes them |
| tmpfs | `$HOME`, `/tmp` | rw, size-capped |

- **The network** is `--network none` (§5.5). The box reaches the outside only through the unix sockets above.

- **The ham-ctl shim:** the run dir's `bin/ham-ctl` sets `HEIMDALL_BRIDGE_ENDPOINT` from `bootstrap_service.odin`. For sandbox launches the bridge writes a shim pointing at `unix:/run/heimdall/agent.sock` and the image's Linux `ham-ctl`.

### 5.3 Agent socket and capability profile (B1)
**Identity is the channel** (revised by S1, implemented in M1.3). Bind-mounted socket files are refused under SELinux (`container_t` → `connectto`), so each sandboxed instance instead gets **one pre-connected socket** (`socketpair`): the bridge keeps one end, and the box inherits the other as an FD (`podman run --preserve-fds`).
- **Opening:** the channel is opened for one launch (instance plus launch-key hash, `bridge_sandbox_channel_open`). A request on it resolves to that launch's current record and nothing else (`Caller_Conn.transport = .Channel`).
- **Superseding:** a superseded launch's token no longer resolves, and re-opening the channel for the instance closes the old one.
- **macOS transport (MR1, `src/lib/sandboxchan/handshake.odin`, `src/bridge/sandbox_stream.odin`):**
  - **Why:** the box runs in the Podman VM, where no host fd or unix socket reaches it (S1 2A, `docs/spikes/macos-runtime-findings.md`). So the channel there is a TCP stream that a VM-side launcher dials (`Sandbox_Channel_Transport.Stream_Authenticated`; Linux keeps `.Socketpair`).
  - **Selection:** the transport is recorded on the launch (default `.Socketpair`, so Linux launches are unchanged). Opening the stream listener selects `.Stream_Authenticated` for that pending launch; an attach over the other transport is refused.
  - **Listener:** the bridge opens a **per-launch, one-shot** listener on `127.0.0.1:<ephemeral>` with a fresh 32-byte secret.
  - **Handshake:** both sides prove the secret with HMAC-SHA256 over (instance, launch-key hash, both nonces); the bridge proves first. Only then does the bridge claim the launch and adopt the stream. After that the framing, profile, tunnels and audit are unchanged.
  - **Bounds:**
    - The listener lives 30 s at most and accepts one dialer at a time (non-blocking accept, so a reset in the queue cannot stall it).
    - Each handshake has one absolute 5 s deadline for all its reads, capped at the listener's own deadline: a dialer dripping bytes gains no time, and nothing is adopted after the listener's deadline.
    - After 8 failed handshakes the launch fails; each failure is a `capability_refused` event.
    - The listener closes on the first success, so a second dialer is refused by the kernel.
    - Agent stop or relaunch removes the launch first and then cancels a pending listener, so a handshake finishing in between has no launch to claim.
  - **Where the secret goes:** it reaches the VM launcher only on stdin (64 hex characters in a caller-owned buffer that is wiped after writing), never argv, env or disk.
  - **Why the handshake is required:** the Mac sees every VM connection as `127.0.0.1`, the same as any local process.
  - **What it doesn't give:** secrecy. That is acceptable on the loopback/gvproxy path; the M3 remote endpoint adds TLS-PSK.
- **Nothing to impersonate (Linux):** there is no socket file, so there's no same-UID impersonation path and nothing on disk. **On macOS** the authenticated fd passes through a VM-local unix socket during the launch hand-off, which a same-UID process in the VM can race for (§2). No token is ever placed in the box on either platform.
- **Framing:** requests are framed by `src/lib/sandboxchan` (u32 length, u32 stream id, one JSONL line). Inside the box, `ham-ctl sandbox forward` listens on a box-local socket and multiplexes every `ham-ctl` call as its own stream over the inherited channel. The bridge serves each stream on its own thread.

**Capability profile (deny by default).** It is enforced in the bridge's local dispatcher (`bridge_sandbox_channel_admit`, before any routing) from the channel identity, **never from flags the agent passes**.

| Allowed (the exact list is `SANDBOX_CHANNEL_METHODS`, pinned by a golden test) | Refused in M1 |
|---|---|
| `agent.lease.{next,claim,heartbeat,submit,handoff,block,switch,withdraw}`, with host-path params (`cwd`, `workdir`, `placement_workdir`, `vcs`, `vcs_base`, …) stripped and no host git run (§5.4 C1) | `agent.shell.*` (in-box exec arrives with M1.2), `agent.run.*`, preview |
| `agent.task.{show,fetch,comment,comments,readiness}`, `agent.review.post` (never `on_behalf_of`) | `agent.secure_form.*`, `agent.stream.*`, `agent.app.*` |
| `agent.chat.{send,read,prepare_reply}`, `agent.events.{next,ack}`, `agent.context.get` | `agent.memory.*`, `agent.topic.*`, `agent.artifact.*`, `agent.agents.*`, `agent.task_chain.*`, `agent.workflow.*`, `agent.automations.*`, `agent.cards.*` |
| `agent.vault.{status,seal,open,call}` (see the limit below), `agent.start_success`, `agent.activity.report`, `agent.extension.{event,status}` | `agent.lease.transfer`, `agent.task.{create,update,depend}`, `agent.extension.permission*`, `supervisor.*`, `desktop.*`, `wrapper.*` |
| `agent.recall` / `agent.search`, rewritten **by the bridge** to the own project (or, without one, the own chain) and the task-chain/task/comment/message scopes | caller-chosen `project_ids`/`chain_ids`/`task_ids`/`near_*`, memory/topic and Hub-only scopes |

**As implemented in M1.9:**
- **Own-chain confinement, two layers:**
  - **Bridge** (`SANDBOX_CONFINED_METHODS`: `task.{show,fetch,comment,comments,readiness}`, `lease.{claim,switch}`, `chat.send`): a param at any depth that names another chain (`chain_id`, `chain_ids`, `near_chain_id`), another instance (`instance_id`, `agent_instance_id`, `holder_instance_id`) or **any** bridge (`bridge_id`, `bridge`, `bridge_ids`) is refused with `capability_refused` before routing.
  - **Hub:** for an instance whose **current launch is sandboxed**, the target must be in the instance's own chain. The hub learns this from its own `agent_instance_launch_modes` record (matching `run_count`), never from the bridge or the request. That covers the task of `task.*` and `lease.claim`/transfer, the chain of `task.list`, every task (`output:`, `facet:`) and directory (`dir:`) a `task.fetch` ref names, and the recipient of an agent-to-agent `chat.send` (C6) (`src/hub/service/agent/sandbox_confinement.odin`). `lease.switch` already requires the current lease's chain, and chat to the user stays allowed. Refusals are HTTP 403 `capability_refused`. Host-mode instances are unaffected.
- **`origin: sandbox` provenance:** the hub stamps `origin = "sandbox"` (decided by the same launch-mode record) on chat messages, task comments and every task event the instance writes (submit, handoff, block, review, comment). It is stored as `content_origin` (migration 391, because `chat_messages.origin` already names the inbound channel) and returned as `origin` in their wire JSON, and the UI shows a small "sandbox" badge next to the author.
- **Audit events from the gate:** every refusal on the channel is a `capability_refused` event, with a sealed detail of `{method, reason}`. It shares the per-box refusal rate gate with `egress_deny` and the model endpoint's `limit_hit`: 60 per minute, then one summary per minute. The summary carries the kind of the refusal that rolled the minute over, so its count mixes those kinds. Every admitted `recall`/`search` is a `search` event with a sealed detail of `{method, query, scopes}`, under its own per-box gate of the same size, so a box can drive at most about 60 search events a minute.

**Resource bounds:** at most 16 requests in flight per channel (more are answered `busy`), and request frames are at most 1 MiB.

- **`shell run` from a sandboxed instance** runs **inside its own container** (`podman exec` into the same box, same limits). Any host or `--bridge` target is refused with `capability_refused`.
- **Vault `open` limit (C7):** `agent.vault.open` decrypts **any** content envelope of the account (`agent_vault_oracle.odin`: "content envelope, any held epoch"). The only real limit is **which ciphertext the agent can obtain**, and that is bounded by the read profile above (own chain or project). The spec states this plainly. Per-chain keys (§9) would make it a cryptographic limit.
- **Lateral movement (C6):** `chat send` may target only the user and the agents of the instance's own chain. In a sandbox chain those are sandboxed, except the host-mode coordinator or soloist. Everything the box writes is stamped `origin: sandbox` (§2).
- **Never allowed from a box:** `review post --on-behalf-of user`, task create/propose/publish/amend, `lease assign/transfer`, fleet changes. Artifact create and memory proposals are refused unless the project's tool profile enables them (§5.11, M2.1). `review post` for the box's own review assignment is allowed.

### 5.4 Filesystem and git (B2, C1–C3, C8)
- **Box clone.** At spawn, the bridge creates a per-instance bare-plus-worktree clone on the box volume. Its alternates point at `/host-objects`, so cloning is instant and takes no extra disk. The task branch `heimdall/<task_id>` is checked out at the lease base.
- **C1: no host git process ever opens the box clone.** Not as a repository, and not as a fetch remote: a local-path fetch would run `git-upload-pack` on the host *inside* the box repo, and the box-writable `objects/info/alternates` could point it at any object directory the user can read. All git operations on the box clone (commit, checkpoint, rebase, bundling) run **inside the container**. When the bridge needs one, it runs it through `podman exec`.
- **Transport is a bundle file.** To export work, the bridge runs `podman exec <box> git -C /work bundle create /out/<seq>.bundle <refs> ^<vcs_base>` inside the box. `/out` is **box-writable**, so its contents are untrusted. The host ingests a bundle like this:
  1. **Take a host-owned copy.** `lstat` the expected path, and require a **regular file, not a symlink, not a directory**, within the size cap. Open it with `O_NOFOLLOW` and copy it into a host-owned, `0700` staging directory outside every box mount. Everything else in `/out` is ignored. (A directory at the path would make `git fetch <path>` treat it as a repository, so it's refused.)
  2. **Check objects strictly before any ref is written.** Requirement (outcome): *objects from a box are strictly checked before any ref is written, and a tree entry that is `.git` or an alias of it (`git~1`, case variants, Unicode/HFS+ and NTFS variants) is refused.* Expected mechanism, confirmed in S1 check 5: `git bundle verify` plus `git index-pack --strict --fsck-objects` on the host-owned copy, with `fsck.*` set to error, run under **jailed git** (below). Only after that succeeds are refs updated, with `git update-ref` into `refs/sandbox/<instance>/heads/*` and `refs/sandbox/<instance>/checkpoints/*`. We don't rely on `fetch.fsckObjects` covering bundle fetches.
  3. **Jailed git** for every host git command that touches box-derived data: `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, and the fixed set `-c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never -c transfer.fsckObjects=true -c fetch.fsckObjects=true -c receive.fsckObjects=true`. That set extends the hardening at `work_delivery_git.odin:46`. The host repo's **own** config is the host's and stays trusted.

  The bundle's prerequisite (`vcs_base`) already exists in the host repo. An oversized or malformed bundle is refused and logged. This is also the M3/M4 transport, where there's no shared filesystem.
- **Merging** goes through the existing taskv2 merge (`taskv2_merge_worktree`) in the **host's own** repository and config, from host refs only. Filters, textconv and `diff.external` defined in the box are never executed.
- **The read-only alternates exposure (C3), accepted for M1:** the box can read **every object** in the host repo, including other chains' unmerged branches (if it can name or scan them). For M2 a narrower option is listed: a box clone fetched only at the base commit, with no alternates.
- **Run dir (C8).** It's mounted read-only. Bootstrap material in it:
  - `CLAUDE.md`/`AGENTS.md` (instructions)
  - `TASK.md`
  - `.claude/skills/*`
  - `bin/ham-ctl` (shim)
  - **`MEMORY.md`**, which can carry **global facts** (hosts, deploy details) that the box can then leak.

  For sandbox launches the bridge renders `MEMORY.md` **without global-scope memories** (project-scoped only). **What the host reads back from the box:** only bundle files from `/out` (copied and checked as in §5.4) and the persisted logs (§5.7), all treated as untrusted. **Open check for M1:** what the provider CLI writes beside its instructions (for example `.claude/settings.local.json`). It must work with a read-only run dir; anything it writes goes to the tmpfs `$HOME` or `/work`.

### 5.4.1 taskv2 VCS bookkeeping in sandbox mode
**As implemented in M1.4** (`src/bridge/sandbox_bundle.odin`, `src/bridge/sandbox_vcs.odin`):
- **Mounts:** the launch's host repo objects dir (`<git common dir>/objects` of the project checkout) is mounted at `/host-objects:ro,z`, and a fresh per-instance host dir `sandbox-out/<instance>` (0700) at `/out:rw,Z`. `/work` stays a tmpfs; losing it on sleep is acceptable (§1). Work survives a stop through the checkpoint taken before the reap.
- **Launch and wake with a pack, sandbox instance:** no delivery rewrite and **no host worktree**. TASK.md's pack names `/work`, and the placement's `repo` object is dropped.
- **Lease next/switch/claim, box caller:**
  - There is no delivery rewrite and **no host worktree**. A git chain folder is auto-linked as a project repo, so its tasks carry a repo placement. The bridge resolves it as for a host agent (linked clone, the hub's folder hint, else the managed clone). When that clone is the repo mounted at launch, the task runs the directory flow on it; the repo merge needs no worktree. A repo placement of any other repo is refused with a clear reason (M1 mounts one repo per box).
  - The box clone is seeded through `podman exec`: `git init`, the alternates file pointing at `/host-objects`, then `update-ref heimdall/<task>` and checkout. A seed never resets an existing box branch.
  - The seed point is the host's `heimdall/<task>` tip when it exists (rework, review) or else the destination base.
  - `refs/heimdall/base` (the destination base) and `refs/heimdall/task-tip` (the host's current tip) are always updated, so a rework can merge or rebase in the box.
  - Switching the box to another task first checkpoints the previous task's WIP and cleans `/work`.
  - **Review leases** are seeded at the head the pack records for the submission (`where_you_are.head`, which must be a commit in the host repo; otherwise the lease is refused). The box branch and tree are forced to it on every review lease, and the box **never exports**: nothing a reviewer's box writes leaves it.
  - A work box keeps an existing task branch, so a repeated lease next keeps its commits. HEAD is always put back on `heimdall/<task>`, for example after switching to another task and back.
  - The pack the box sees names `/work`. A task in a repo other than the one mounted at launch is refused with a clear reason.
- **Submit/handoff, box caller:**
  - The box exports `heimdall/<task>` and its checkpoint refs beyond the seed point as a bundle to `/out`, and the host takes a host-owned copy and ingests it strictly (§5.4).
  - `head` is the ingested ref and `branch` is fixed by the bridge. `files` are diffed in the host repo against the destination base, and `dirty` is box-reported.
  - A submit or handoff is checked for fast-forward **before** it is relayed (otherwise it is refused and never relayed). The host `heimdall/<task>` moves **only after the hub accepted it**, so a refused submit or a lost lease never changes the branch the merge takes.
  - Because an accepted handoff advances the branch too, the next attempt (any box, or a relaunch with a fresh tmpfs `/work`) starts from the handed-off work.
  - Any VCS facts the box itself sends (`vcs`, `vcs_base`) are replaced by the host's.
  - A box whose launch mounted a repo can't submit or hand off before lease next has seeded it; it's told to run lease next first.
- **Checkpoints:**
  - Taken on lease heartbeats (at most once every 5 minutes per box) and before a graceful stop. A checkpoint-only bundle is capped at 64 MiB.
  - The box commits WIP to `refs/checkpoints/<instance>` using a private index, so the agent's index, HEAD and branch are untouched.
  - The checkpoint is exported and ingested to `refs/sandbox/<instance>/checkpoints/*`. Each ref write emits a `checkpoint` event once the ref transaction has committed, with the sealed typed detail `{"ref","head"}`. A refused bundle emits `checkpoint` with decision `refused`.
- **Ingest details:**
  - Fsck severities are passed on `index-pack`'s command line (`--strict=<id>=error,…`), because index-pack ignores `fsck.<id>` config. Symlinked `.gitattributes`, `.gitignore`, `.mailmap` and `.gitmodules` are refused.
  - The pack is streamed from the staged bundle, and the box's file in `/out` is removed after the copy.
  - All refs are written in one `update-ref --stdin` transaction.
- **Deferred:**
  - The throwaway recovery container: with a tmpfs `/work` there is no volume to recover after a crash.
  - The 10-minute checkpoint timer: heartbeats and stop cover M1.
  - The bundle cap is 512 MiB.

Today `bridge_taskv2_enrich_lease_params` (`src/bridge/agent_taskv2_vcs.odin:256-290`) runs git in the agent's checkout on every lease verb: `bridge_taskv2_git_head`, `bridge_taskv2_git_dirty`, `git symbolic-ref` and `bridge_taskv2_git_files_json`. In sandbox mode that checkout is the box clone, so this path changes. **For a sandbox instance the bridge never calls these helpers on `/work`.** Instead:

| Lease verb | Where the values come from |
|---|---|
| `lease next` / `claim` (`vcs_base`) | The **host** worktree's head for the task (the host already owns `<repo>/.heimdall/worktrees/<task>` via `bridge_taskv2_ensure_task_worktree`). The box clone is then **seeded** at that commit: `podman exec <box> git -C /work update-ref refs/heads/heimdall/<task> <sha>` plus a checkout, with the objects available through the alternates. |
| `submit` / `handoff` (`vcs`: head, branch, files) | The bridge first exports a bundle and ingests it (§5.4) into `refs/sandbox/<instance>/heads/heimdall/<task>`. **head** is that fetched ref. **branch** is `heimdall/<task>` (fixed by the bridge, not read from the box). **files** are computed in the host repo by diffing `vcs_base..head`. |
| `dirty` | An **in-box claim only**: the in-box `ham-ctl` reports `git status --porcelain` from inside the container. It's informational, and is shown as `dirty (box-reported)`. Uncommitted work is not part of the submission. |
| Advancing the host task branch | On submit, the host fast-forwards its own `heimdall/<task>` worktree branch to the fetched head **only if** that head descends from `vcs_base` (`merge-base --is-ancestor` in the host repo). Otherwise the submit is refused with a clear error. After that, merge-back and review proceed exactly as today. |
| A sandboxed **reviewer** | Its box clone is seeded at the **submitted head** (the host-side ref) the same way as `lease next`. Reviewers' boxes never export bundles; whatever they write is discarded. |
| **Merge Conflict** rework | When the host merge fails, the task returns to the worker with the Merge Conflict section as today. On relaunch the box is seeded at the task head, and the **new base** is made available (its objects are in the host repo, so they're reachable through the alternates; the bridge `update-ref`s `refs/heimdall/base`). The agent merges or rebases **inside the box** and submits again. |
| Checkpoint refs | Exported in the same bundle under `refs/checkpoints/*`, then ingested to `refs/sandbox/<instance>/checkpoints/*`. They're never merged or reviewed. |

### 5.5 Network (G3, C5)
**As implemented in M1.5** (supersedes the socket-file wording below, per S1 check 2):
- **No socket files.** Egress and model traffic are **tunnel streams over the instance's one inherited channel** (`src/lib/sandboxchan/tunnel.odin`): stream ids with the top bit set, opened only by the box, ops open/data/end/reset/window. **Credit flow control** keeps a slow stream from stalling agent requests; data past the granted credit resets the stream.
- **Per-box resource bounds on the host:**
  - Each stream's receive buffer holds only unread bytes (compacted on append), so it is at most one window of 128 KiB.
  - At most 32 streams are **live**. A stream counts until the thread serving it releases it, not just until the box resets it, so open/reset churn can't create more serving threads.
  - Model request bodies are buffered whole, but a box may have at most 64 MiB of body in flight; beyond that the request is answered 429 and its connection is closed.
  - Order-of-magnitude worst case per box: 32 × (128 KiB + 64 KiB head) plus 64 MiB of bodies.
- **Time bounds (egress):**
  - Connecting to the checked address times out after 10 s.
  - The CONNECT head and the ClientHello must arrive within 30 s.
  - An established tunnel with no byte in either direction for 10 minutes is closed.
  - Each expiry emits `egress_deny` with decision `timeout`.
- **Rates:** at most 300 CONNECT attempts per box per minute. Refusal events are capped at 60 per box per minute; the remainder are reported in one summary event, so a box can't flood the audit.
- **In the box**, `ham-ctl sandbox forward` also listens on `127.0.0.1:3128` (egress) and `127.0.0.1:8080` (model) and pipes bytes. It parses nothing and holds no policy. The launcher sets `HTTPS_PROXY`/`https_proxy`, `NO_PROXY=127.0.0.1,localhost` and the provider's base-URL env.
- **On the host** (`src/bridge/sandbox_egress.odin`), all CONNECT rules below are enforced, and SNI is **required** (a ClientHello without SNI, with another name, or fragmented across records is refused before anything is dialled). The target must be a host name; IP literals are refused. IPv4-mapped, NAT64, 6to4, Teredo/ORCHID and site-local IPv6 forms are refused as well.
- **Policy file:** `<project>/.ninjy/sandbox.json` in the **host** checkout: `{"egress":{"allow":["registry.npmjs.org","*.example.org"]},"model":{"requests_per_minute":120,"max_tokens_per_launch":50000000}}`. An `egress.allow` list replaces the registry defaults (npm, yarn, PyPI, crates, Go proxy); `*.d` matches subdomains of `d`, never `d` itself. A file that doesn't parse or names an invalid host **fails the launch closed**. The bridge clamps the limits to its maximums (1200 rpm, 1e9 tokens).
- **Policy-file risk:** the policy is read from the **host** checkout at every launch. Since M2.1 a box **cannot** change it: bundle ingest refuses any tip whose new commits touch `.ninjy/sandbox.json`, or whose policy state matches neither the host branch nor every merge base with it (§5.11). The loader refuses a symlinked `.ninjy` or policy file. Only the user (or a host-mode agent) edits it. Every launch records its effective policy in a `spawn` event (`sandbox policy: egress allow [...]; model N requests/min, M tokens/launch; tools [...]; ham-ctl extra [...]; provider settings …`), so any change shows on the timeline, and an invalid file emits `launch_failed`.
- **smokescreen: ported, not depended on.** It is a separate Go HTTP proxy. Its rules (ACL, DNS pinning, private ranges) are a few hundred lines here, inside the existing channel, identity and audit path.
- Every CONNECT allow and deny emits `egress_allow`/`egress_deny` (sealed detail: host, port, dialled address or reason).

- **Primary design: `--network none` plus unix sockets.** The container has **no network interface** apart from loopback. The bridge exposes `egress.sock` (CONNECT proxy) and `model.sock` (model endpoint) in the instance's `0700` socket dir, mounted at `/run/heimdall/`. A tiny in-box forwarder (`ham-ctl sandbox forward`, shipped in the image) listens on `127.0.0.1:3128` → `egress.sock` and `127.0.0.1:8080` → `model.sock`. The box sets `HTTPS_PROXY=http://127.0.0.1:3128`. This gives **per-instance isolation for free (C5)**: there's no shared network, so a sandbox can't reach another sandbox or its endpoints. It also needs no Podman networking features, and the sockets are the same per-instance identity mechanism as `agent.sock`.
- **Fallback, tested in S1 only if the primary fails:** one `internal=true` Podman network per instance with a dual-homed proxy sidecar container.
- **No resolver in the box** (`--dns none`, empty `resolv.conf`). The proxy resolves names. Every in-box endpoint is a **literal `127.0.0.1` address**, so no hosts entries are needed.
- **CONNECT rules:**
  - Port 443 only.
  - **Resolve once and connect to the resolved address:** the proxy resolves the name once, re-checks the resolved address, and dials that exact IP, so there's no second lookup and no DNS rebinding. Loopback, RFC1918, link-local, CGNAT, ULA and cloud metadata addresses are refused.
  - Prior art for these checks: Stripe smokescreen's ACL, DNS pinning and private-range blocking. Whether we port it or depend on it is decided in M1.5.
  - The host must be on the allowlist.
  - If SNI is peeked, it must equal the CONNECT host.
  - No TLS decryption.
- **Default allowlist (M1):** package registries (npm, PyPI, crates, Go proxy) as configured per project in `.ninjy/sandbox.json`. **No git remotes**: the host does all remote git.
- Every allow and deny is logged (§5.10).

### 5.6 Model endpoint (B3, C4, C9)
**As implemented in M1.5** (`src/bridge/sandbox_model.odin`, provider data `Provider_Sandbox_Model`, no provider-name branching):
- **Box side:** a tunnel stream of kind `model`. The box env has the base URL and a **non-secret placeholder** chosen by the credential mode: `ANTHROPIC_AUTH_TOKEN=heimdall-sandbox-placeholder-not-a-secret` (API key) or the OAuth placeholder (OAuth). The CLI shows "API Usage Billing" and no login prompt. The provider descriptor's fixed `box_env` is added too (Claude Code: `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`), so the CLI makes no telemetry, error-report or update-check connections of its own; each would otherwise raise a §5.12 access card and use up its limits.
- **Credential (host memory only), in this order:**
  1. The API key from the host launch env (provider profile env, then the bridge env), injected as `x-api-key`.
  2. Only with `[bridge].sandbox_model_oauth` (**default on**, user decision 2026-12-19): the OAuth token in the launch env (`oauth_env`), as `Authorization: Bearer`.
  3. Same switch: **the provider's existing host login** (descriptor `host_login`), so a box needs no API key or extra setup. On macOS this is the CLI's Keychain item, read with `/usr/bin/security` (account `$USER`). A profile with its own config dir uses that dir's item (Claude: `Claude Code-credentials-<sha256(dir)[:8]>`). Otherwise it is `<config dir>/<file>` (Claude: `.credentials.json`). Only the access token is kept. The raw JSON, which also holds the refresh token, is parsed in a buffer that is wiped. The bridge **never refreshes or writes** the login. Within 5 minutes of expiry the endpoint reads it again (at most every 30 s) and picks up the token the host CLI refreshed. If the host CLI has not refreshed it, upstream answers 401. `[bridge].sandbox_model_oauth = false` turns off 2 and 3.

  A placeholder value never counts as a credential. **With no credential the launch is refused** (`launch_failed` event); it never stops at a login prompt.
- **Requests:** HTTP/1.1 keep-alive; only `POST` on the descriptor paths (`/v1/messages`, `/v1/messages/count_tokens`; query allowed). Bodies need `Content-Length` (up to 32 MiB); `Transfer-Encoding` is refused (411), and so are folded or repeated framing headers. Dropped before upstream: `authorization`, `x-api-key`, cookies, `proxy-*`, hop-by-hop headers. Forwarded unchanged: everything else, including `anthropic-beta` (the S1 open point is settled by forwarding).
- **Upstream:** the fixed TLS upstream through `httpc.send_relay` (new: the head of any status, then streamed body chunks). The response goes back re-framed as chunked, with `content-encoding` removed (libcurl decodes it).
- **Limits:** requests per minute (429 + `retry-after`) and a per-launch token budget (403). Spend = input + cache-creation + output tokens, scanned from the streamed `usage` fields; cache reads are not counted. A refusal emits `limit_hit`.
- **Events:** each forwarded request emits `egress_allow` ("model POST /v1/messages"), and each refusal or upstream failure emits `egress_deny`.
- **Paths seen (S1 open item):** an interactive Claude Code 2.1.352 session requested only `/v1/messages` (smoke test).

- Per-instance **plain-HTTP** endpoint on the proxy. The box sets `ANTHROPIC_BASE_URL=http://127.0.0.1:8080` (forwarded to `model.sock`, §5.5) and a **dummy** key.
- The proxy:
  - **strips** any credential header from the box (`x-api-key`, `authorization`)
  - **injects** the real credential from the host (provider profile env on the bridge)
  - speaks **TLS to a fixed upstream** (`api.anthropic.com`)
  - allows only an **allowlist of paths** (`/v1/messages`, `/v1/messages/count_tokens`, plus what S1 shows is needed)
  - enforces a **rate and spend cap** per instance.

  It's reachable only through its own instance's `model.sock`, so it isn't an open relay.
- **Spike S1 (the first M1 task):** check that Claude Code works through a base-URL override with (a) API-key injection and (b) **subscription OAuth token** injection. For (b) the box holds only a **dummy placeholder** token, and the proxy swaps it for the real one upstream. Which headers the proxy must preserve (for example `anthropic-beta`) is an S1 result, not yet a spec fact. **Open for the user:** whether Anthropic's terms allow subscription OAuth through such a proxy. **If (b) fails, M1 is API-key only. There is no environment-variable token fallback, now or later (C9).**
- Codex and Gemini need their own injection answer (M2).

### 5.7 Lifecycle, checkpoints and logs (G7, G8, C2)
- **Spawn** happens when the hub sends `start_agent` for a sandbox instance. **Stop** happens on the existing agent stop: a lease block, idle, or a user stop. The bridge reaps the box before the PTY close: it is stopped, its exit code, OOM flag and output are recorded, and it is removed (§5.2, as implemented in M1.2). **Wake** is the existing taskv2 relaunch (`wake.odin` `effect_wake_lease` "launch"), which starts a fresh container with a fresh box clone. Context comes from TASK.md and chat.
- **Checkpoint (C2):** inside the container, WIP is committed to `refs/checkpoints/<instance>` (**never the task branch**), then exported as a bundle and ingested by the host (§5.4, §5.4.1). If a container died without a checkpoint, the bridge can run a **throwaway recovery container** on the same box volume to make the bundle. The host still never opens the volume as a repository.
  - **When:** before a graceful stop, before the wall-clock stop, before a bridge-restart reap, and periodically: on each lease heartbeat (at most every 5 min) and on a 10 min bridge timer when something changed (decided; see the checkpoint triggers below).
  - **A kill loses:** uncommitted changes since the last checkpoint.
  - **On relaunch:** the box clone is seeded from the task branch, then the latest checkpoint is restored onto it, if any.
- **Persisted before removal:** container stdout/stderr, exit code, OOM/limit flags and the egress log. They're kept under the bridge state dir. Proposed retention: **14 days or 200 MB per bridge**, whichever is hit first (**open: user to confirm**).
- **Diagnosability:** the `sandbox_events` timeline (§5.10) answers "why hasn't my agent picked it up / why did it die".

- **Checkpoint triggers (REQ-SBX-RES-3, R3; `src/bridge/sandbox_checkpoint.odin`):**
  - Agent heartbeat: at most every 5 min. A heartbeat with nothing new gives its slot back.
  - Task switch and graceful stop: unchanged.
  - **Bridge timer:** a 60 s sweep checkpoints each seeded work box every **10 min** (user-approved cadence), only when something would be lost.
    - Nothing to save means the tree equals HEAD's tree **and** HEAD is what the last checkpoint already holds, or HEAD is the seed point when there is no checkpoint yet.
    - A clean tree with new local commits **is** checkpointed (tree = HEAD's, parent = HEAD), so the commits leave the box.
  - **At the wall clock:** the wrapper (`ham-ctl sandbox launch`, Linux and the Mac VM path) calls `agent.sandbox.pre_stop` on `bridge.sock` at its deadline. It uses the same process-tree and launch-key authentication as attach, and waits up to 90 s for the checkpoint before it stops the box. `[bridge].sandbox_wall_clock_s` (60 s .. 8 h, shorten only) sets a shorter wall clock for tests and demos.
  - **Before the bridge-restart reap:**
    - A seed record (`sandbox-vcs/<instance>.json`, host-side, work boxes only, removed on stop) survives the old bridge process.
    - A leftover box with work is checkpointed from it and reaped **before** the bridge connects to the hub, so the hub's reconnect check finds it gone and relaunches it. Records whose box is already gone are dropped. If the box listing fails (a `podman` error, or the VM still starting), it is retried twice, 2 s apart. If it still fails, **every record is kept** and nothing is reaped, so a box that is still running keeps its unsaved work for the next start.
    - Without work to save, the reap stays off the start path.
  - All box git operations are serialized **per instance** (striped mutexes): seeding and switching, and the heartbeat, submit/handoff, graceful-stop, sweep, pre-stop and reap checkpoints. A checkpoint of a task the box has left is dropped.
- **Restore on relaunch:**
  - The latest ingested checkpoint of each instance is indexed (`sandbox-checkpoints/<instance>.json`: task, repo, commit) and kept across stops. An index not written for 14 days (the `sandbox-logs` retention) is removed at bridge start; the checkpoint refs stay in the host repo.
  - A fresh box seeded for the same instance and task gets it back. The task branch moves to the checkpoint's parent (the box's own commits), and the working tree gets the checkpoint's files, left uncommitted.
  - Nothing is restored for another task, or when the checkpoint no longer descends from the task's seed point (a later handoff or rework).
  - The restore is a `checkpoint`/ok event (`{"type":"restored"}`).
- **Verified on the Mac (2026-12-20, local stack, Podman VM):**
  - Wall clock (`sandbox_wall_clock_s = 180`): the pre-stop checkpoint was taken 1 s before the stop. R2 relaunched the box 30 s later, and the new box had the local commit and the uncommitted file back.
  - Bridge restart: the leftover box was checkpointed before the reap. R2 relaunched it 31 s later, and the new box again had the local commit and the uncommitted file.
- **Automatic relaunch (REQ-SBX-RES-1, R2):**
  - When a sandboxed agent that holds a lease stops, the hub parks the lease as `agent_not_running` and decides by itself what happens next (`src/hub/service/taskv2/recovery_sandbox.odin`).
  - The cause is read from the box's own events (`sandbox_events`, plaintext kind and decision), and only from the run that ended: events since the later of that run's `spawn` and the last automatic restart.
  - **Restart with backoff:** `stop`/failed (crash), one `limit_hit`/killed (OOM), `limit_hit`/timeout (wall clock), and a reap after a bridge or VM restart. Up to **3 restarts in 30 minutes**, after 30 s, 2 min and 10 min. Host-mode agents keep the single restart after 2 min.
  - **Wait for the bridge** on `launch_failed`/**unavailable** (the Podman VM is down or its helper is missing). This costs no budget, like an offline bridge. The bridge withdraws `sandbox.podman` while its VM is unhealthy and advertises it again when the VM is back. The hub re-checks every 30 s and restarts the agent once the feature is back; that restart is not counted.
  - **To the user, with a fix card:**
    - `launch_failed`/**refused** (credential, policy or mounts): it is deterministic, so it is never retried.
    - A second OOM kill within 30 minutes.
    - A spent budget.

    The ticket is parked as `recovery_escalated` with reason `sandbox_launch_refused`, `sandbox_repeated_oom` or `sandbox_restarts_spent`, and the card names it.
  - Each restart is a `recovery_restarted` task event carrying `sandbox_cause`, and for a counted restart also `sandbox_restart` and `sandbox_restarts_max`. The lost attempt does not count against the task's budget.
  - **Soloists:** when the same durable agent also coordinates the chain from the host, the sandboxed work instance is still restarted itself. It is never treated as the coordinator's own outage.
  - **Bridge restart:** the start-up reap of a leftover box closes that instance's PTY session (it survives in `ham-pty-host`) and reports the instance `stopped`. The hub then parks the lease and relaunches the agent.
  - **Verified on the Mac (2026-12-20), with no user action:**
    - Box killed: blocked in 2 s, restarted at 30 s, attempt 2 leased at 48 s.
    - Bridge restarted: box reaped, restarted at 30 s, attempt 2 leased at 47 s.

### 5.8 Hardening and limits (G4, G5)
- **Container flags:** `--userns=keep-id` (rootless; documented mapping), `--cap-drop=all`, `--security-opt no-new-privileges`, `--read-only` rootfs with tmpfs for `/tmp` and `$HOME`, no `--device`, the default seccomp profile, no Docker or Podman socket.
- **Limits:** `--cpus`, `--memory` (no swap), `--pids-limit`, and a **wall-clock cap** per launch enforced by the launcher. The defaults are in `.ninjy/sandbox.json` with user-set maximums.
- **Disk quota:** best effort locally (rootless overlay on non-XFS can't enforce it); **required** for cloud backends (M4).

### 5.9 Image (G6)
- `ham-sandbox` contains the provider CLI (Claude Code), git, a Linux `ham-ctl`, CA certificates and a minimal shell. It runs as a non-root user.
- It's built in CI from the release tag and **pinned by digest** in the bridge release manifest. The image label `org.heimdall.version` must equal the bridge version; otherwise the bridge refuses to launch.
- M1: a Dockerfile. M2: a Nix-built image, noting the known build-input quirk (`tests/fixtures/`, `extensions/*/hooks/hooks.json`).

### 5.10 Audit: `sandbox_events` (G9)
- **Hub table**, reported by the bridge over the existing WS.
- **Plaintext metadata (schedulable, countable):** `event_id`, `instance_id`, `chain_id`, `project_id`, `bridge_id`, `kind` (`spawn`, `ready`, `stop`, `checkpoint`, `egress_allow`, `egress_deny`, `capability_refused`, `search`, `limit_hit`, `launch_failed`), `decision`, `ts`, `count`.
- **Sealed (`vault:v2`, sealed by the host bridge):** human-content details: hostnames, commands, paths, search queries, error text.
- **Where each kind is emitted (M1.4, M1.5, M1.9):**

| Kind | Emitted by | Decision / detail |
|---|---|---|
| `spawn` | policy load at launch | `ok`; the effective policy summary |
| `launch_failed` | policy load, spawn refusals | `refused`; the reason |
| `ready` | channel attach (the box is up, the CLI starts) | `ok`; `{type:"box_ready", image}` |
| `stop` | the box's wrapper record, read after agent stop (reap), the PTY exit, **or** the orphan reap at bridge start (chain and project are then unknown); reported once per box, and only for a record whose box started after the current launch began (registry time, or the launch marker's mtime after a restart), so an earlier launch's record is never re-reported | `ok` / `failed` / `killed` (OOM) / `timeout`; `{type:"box_stop", exit_code, oom_killed, timed_out, stopped, reaped, duration_ms, log_file}` |
| `limit_hit` | the same record, when a limit killed the box (memory, wall clock); the model endpoint for rpm/token caps | `killed` / `timeout` for the box, `{type:"box_limit", limit, …}`; `deny` from the model endpoint, with the refused request |
| `checkpoint` | bundle ingest | `ok`; `{ref, head}` |
| `egress_allow` / `egress_deny` | the egress proxy and model endpoint | host, port, reason |
| `capability_refused`, `search` | the channel gate (above) | method, reason / query |

- **Bridge-local lifecycle log:** every `spawn`, `ready`, `stop`, `limit_hit` and `launch_failed` is also appended, in **plaintext**, to `sandbox-logs/events-<YYYY-MM-DD>.jsonl` in the bridge run dir (`0600`, host only). So "why did it die" is answerable with the hub unreachable or the vault locked. The daily files share the sandbox-logs retention (14 days, 200 MB). Boundary events are not copied there: they are numerous and carry box input. Together with the per-box `sandbox-logs/<instance>.jsonl` records and saved output (§5.2), this is the offline diagnosis trail. The UI shows a per-instance timeline.

### 5.11 Tool control: the project's tool profile (REQ-SBX-14, M2.1)
The user controls what a sandboxed agent can run with three sections of the same `<project>/.ninjy/sandbox.json` (host checkout). Every section is **optional**. A missing section keeps the default. An invalid entry, an **unknown key** inside a section (a typo such as `tools.alow` must not silently give the defaults) or a `null` list **fails the launch closed** (`launch_failed`).

```json
{"tools":    {"allow": ["npm", "python3"]},
 "ham_ctl":  {"allow": ["agent.artifact.create"]},
 "provider": {"settings": {"permissions": {"deny": ["WebFetch", "Bash(curl:*)"]}}}}
```

| Section | What it controls | Default | How the bridge enforces it |
|---|---|---|---|
| `tools.allow` | Which **optional** image tools are present: `npm` (npm, npx, corepack, yarn), `python3` (python, pip), `ripgrep`, `jq`, `make`. Core tools (sh/busybox, git, node, `ham-ctl`, the provider CLI) are always present. | `["npm"]`, the M1 image's tool set | `podman --security-opt mask=…` over every path of every tool not listed. A masked file reads as `/dev/null` and a masked directory as empty. With a read-only rootfs and no capabilities, the box can neither unmount nor overwrite them. |
| `ham_ctl.allow` | Channel methods beyond the M1 profile (§5.3), **only** from `SANDBOX_CHANNEL_OPTIONAL_METHODS`, and only verbs whose reach is already confined. **`agent.artifact.create`:** the hub pins the new artifact's chain, task and project to the instance's own, and the box can't choose them. **`agent.memory.propose`:** a *pending* proposal the owner must approve; the bridge pins its scope to the channel's project (no `global`, no other project). | none | The channel admits an optional method only if **this launch's** profile lists it. A method from the opt-in list that isn't enabled is refused with a message naming `ham_ctl.allow`. Everything else stays refused whatever the file says. That includes the **by-id artifact verbs** (`show`, `content`, `versions`, `update`) and `artifact.list`: the hub checks only the owner for those, so they would reach every artifact of the account and lift the own-chain read bound that `vault.open` relies on (C7). Also refused: task authoring, lease transfer, instance and fleet control, user verdicts, memory and topic reads (C8), browser, secure forms, host shell and apps. No enabled method may carry `on_behalf_of`. **Provenance:** artifacts and memory proposals made this way record the proposing instance and chain, but are **not** yet stamped `origin: sandbox` (M1.9 stamps chat, comments and task events). |
| `provider.settings` | The provider CLI's own settings (for Claude Code: permission allow/deny rules, and more), as one JSON object (16 KiB at most). | none | The bridge writes the object to a host file beside the run dir. It mounts that file **read-only** at the provider's *managed* settings path, which is descriptor data (`sandbox_seed.managed_settings`, `/etc/claude-code/managed-settings.json` for Claude Code) and outranks the CLI's user and project settings. A provider without such a path refuses a launch whose profile sets it. **The rules themselves are enforced by the provider CLI.** The bridge guarantees only that the file is present, current and read-only. The CLI's honouring of the managed path was not exercised in M2.1; that check is in §8 for M1.8. |

- **Single source of the tool catalog:** `src/bridge/sandbox_tools.json`. The bridge embeds it (`#load`) to build the masks. The image build copies it to `/etc/heimdall/sandbox-tools.json` and runs `scripts/sandbox/check-tools.js`, which fails the build unless every listed path exists and **every match of every glob is listed**. So a base-image bump (for example Python 3.14 to 3.15) can't leave an unmasked interpreter. A bridge test keeps the catalog's packages equal to the Dockerfile's `apk add` line.
- **Agents cannot change the profile:**
  1. The profile is read from the host checkout by the bridge, never from the box, and nothing in the box can reach it.
  2. Bundle ingest judges every tip twice, and either refusal writes no ref:
     - **History:** no commit the host doesn't already have touches `.ninjy/sandbox.json` in any letter case (`git rev-list <tip> --not --all -- ':(icase).ninjy/sandbox.json'`). This refuses even add-then-revert.
     - **State:** merging the tip must not be able to change the policy. The tip's policy entries must equal either the host branch's current entries (both sides agree), or the entries at **every** merge base of the tip and the host branch (`git merge-base --all`: the box side didn't change them). "Policy entries" means every top-level `.ninjy` entry in any letter case: a non-directory by its mode and object, a directory by its `sandbox.json` entries in any letter case. History simplification alone misses a merge that takes the file from a side branch off an *older* host commit. A single merge base misses criss-cross history, where git picks one base by date and a recursive merge uses a virtual base. This rule refuses both kinds of rollback and any deletion. A box branch that merged the user's own policy change still passes.
  3. The loader refuses a symlinked `.ninjy` directory or policy file, so a merged symlink can't point the bridge at a file the agent controls.
  4. The provider settings are a read-only mount, and masks and verbs are applied outside the box.
- **What this is not:** tool control is not a code-execution boundary. `node` is always present (the provider CLI needs it), `/tmp` and `/work` are writable, and an allowed egress host can serve binaries. The egress allowlist (§5.5) governs downloads. The tool profile decides what the image *provides* and what the agent's own CLI will do.
- **Audit:** the `spawn` event lists the effective `tools`, `ham-ctl extra` verbs and the provider settings size.

### 5.12 `boundary_access` approvals (REQ-SBX-11, M2.2)
Selected boundary refusals become **user approvals** instead of hard refusals. The bridge pauses the box's request, the user sees a card, and the decision can be remembered and revoked. Every step is audited.

**What can be asked for** (`resource`):
| Resource | Asked when | Granted access |
|---|---|---|
| `host` | an egress CONNECT names a host that isn't on the egress allowlist (§5.5) | that host, port 443, through the same proxy and checks: resolve once, refuse private and metadata addresses, SNI must match, time bounds |
| `service` | the box opens a `service` tunnel stream naming a **host service the user declared** in `.ninjy/sandbox.json` `services` (for example `{"services": {"postgres": "127.0.0.1:5432"}}`; loopback `host:port` only, names `[a-z0-9-]{1,32}`). The box can never name an address, only a declared service. | a TCP splice to that one local address |
| `browser` | the box opens a `browser` tunnel stream (in the box, `127.0.0.1:9222`), **or** calls an `agent.browser.*` verb (`ham-ctl browser …`). Both ask under the same resource and target (`shared-browser`), so they share one card and one remembered decision. | **Stream:** a splice into the bridge's shared-browser CDP proxy (`browser_cdp_proxy.odin`), with its usual per-command checks. **Verbs:** the bridge's own browser commands (`browser_agent.odin`), acting as the box's instance, with the same control rules as on the host. Either way it is per instance, over the box's own channel, and never reachable from another box. |

**Flow:**
1. The bridge first looks up a **remembered decision**: `POST /api/v1/bridge/sandbox-access/lookup {agent_instance_id, resource, target_key}`. The hub resolves the instance's own chain and project itself and answers `{decision: allow|deny|"", scope, decision_id}`. The bridge keeps no copy of remembered decisions, so a revocation applies to the next request. (The one thing it holds is the launch grant of the browser verbs, item 13, which a revocation ends.)
2. With no remembered decision, the bridge raises an agent **blocker of kind `boundary_access`** through the permission relay. It is always delivered: unlike `permission`, it doesn't need someone viewing the instance. The blocker carries `tool_name = <resource>`, a summary, and `input = {resource, target_sealed, target_key, chain_id, project_id}`. The bridge waits up to **120 s**. No answer means **deny** (`timeout`).
3. The card names the resource and the decrypted target, and says in one sentence what the agent asks for. The attention list's light view (which has no `details`) carries both as `boundary: {resource, target_sealed}`. The user answers on the card with **Allow once**, **Allow for this chain**, **Allow for this project** (not offered for `browser`), or **Deny**. The resolve request carries `{decision: allow|deny, scope: once|chain|project, sealed_op}`. The device-sealed op's params include the scope. **The hub stores nothing at resolve time.** It relays the `permission_decision` frame.
4. **The bridge mints and verifies remembered grants** (review round 1: the hub must not be able to grant access):
   - **On a decision:** an allow is honoured only if the user's device sealed it **and the seal names the request**. The device seals the resource and the target exactly as it decrypted and displayed them on the card, and the bridge compares them with the request it raised; otherwise the request is decided as a deny and audited. This means the hub can't swap the card's target. The scope is the **sealed** one (absent means once). It is stored on the pending request **in the same step that decides it**, so a later frame (sealed or not) changes nothing, and an unsealed deny may carry a plain scope. For `chain` or `project`, the bridge computes `grant_mac`, a vault-keyed `topicvault.key_tag` over `sha256("sandbox-grant/v1"\x00resource\x00target_key\x00decision\x00scope\x00chain_id)` with the project. It then asks the hub to keep the decision: `POST /api/v1/bridge/sandbox-access/remember {agent_instance_id, resource, target_key, target_sealed, scope, decision, grant_mac}`. The hub takes chain and project from its own instance record, and refuses `browser` with `project`.
   - **Storage:** table `sandbox_access_decisions` with columns `decision_id`, `owner_user_id`, `project_id`, `chain_id` (`''` for project scope), `resource`, `target_key`, `target_sealed`, `decision`, `grant_mac` (required for an allow), `created_at` and `revoked_at`. Rows are listable per project (`GET /api/v1/sandbox-access/decisions?project_id=`) and revocable (`POST /api/v1/sandbox-access/decisions/{id}/revoke`).
   - **On lookup:** the hub answers `{decision, scope, decision_id, chain_id, project_id, grant_mac}`. A remembered **allow** is trusted only if:
     - it is for this channel's project (and chain, for chain scope);
     - it is not `browser` project-wide;
     - the bridge's recomputed MAC matches.
     
     Otherwise the bridge ignores it, audits that, and asks the user. A remembered deny needs no proof, because deny is the safe direction.
   - **Revoke:** the hub writes one `boundary_access` / `revoked` row per revocation and sends `{"type":"sandbox_access_revoked", decision_id, resource, target_key, chain_id, project_id}` to the owner's bridges. On the bridge the revoke only **marks** the granted streams under the grants lock; it never writes to a channel, so a box that stopped reading can't stall the hub connection. Each stream's own thread then sends the RESET and records a `revoked` event naming the target. A grant is registered right after approval, *before* resolve or dial, so a revocation that arrives while the connection is being set up still aborts it.
5. **Hub-blind:** the hub never sees the plaintext target. `target_key` is a keyed tag computed on the bridge (`topicvault.key_tag` over `sha256("sandbox-access\x00<resource>\x00<target>")`, project, resource). `target_sealed` is vault text that the UI decrypts for display. With the vault locked the bridge can't ask, so it refuses (`deny`).
6. **Time:** an approved egress CONNECT gets a fresh handshake deadline after the decision. The box's own client may still time out while the user decides, and simply retries.
7. **Audit:** `sandbox_events` kind `boundary_access` with decisions `asked`, `allow`, `deny`, `timeout` and `revoked`. The sealed detail holds the resource, target and scope. A wait cut short because the box stopped is recorded as a `deny` with the note "cancelled: the sandbox stopped", not as a user refusal.
8. **As implemented in M2.2:**
   - **Card:** option ids `allow_once`, `allow_chain`, `allow_project` and `deny`. An allow is sealed by the device with its scope. A deny may be unsealed, as for `permission` blockers, because a deny is also the timeout outcome.
   - **Storage:** migration 392 adds `sandbox_access_decisions`, keeping one live decision per (owner, project, chain, resource, `target_key`), and rebuilds `sandbox_events` for the new kind and decisions. Remembering needs the instance's project, and chain scope also needs its chain; otherwise only *once* is possible.
   - **Bounds:** each box gets at most 10 questions a minute and 3 pending at once. More are refused without a card.
   - **Audit:** the bridge emits the `asked`, `allow`, `deny` and `timeout` events and a `revoked` event per reset stream. The hub writes one `revoked` row per revocation.
   - **The box side:** `ham-ctl sandbox forward` listens on `127.0.0.1:9222` (browser) and on `127.0.0.1:<port>` for each declared service (`HEIMDALL_SANDBOX_SERVICES`). The launcher sets the latter from the policy.
9. **Browser risk:** an approved `browser` stream gives the box **full control of the shared browser**. It can open any page, including host-loopback, LAN, metadata and `file://` URLs, and use the browser profile's signed-in sessions. The `agent.browser.*` verbs act through the bridge's own commands rather than raw CDP, but they reach the same signed-in profile and the owner's open Browser tabs, so the decision is the same one. One approval therefore reaches past the egress allowlist and the service declarations. The card says so, and browser access can be remembered per chain at most, never per project.
10. **Bounds on a box:** refusals that are not the user's own answer go through the per-box refusal gate (60 a minute plus one summary): no boundary, a locked vault, a remembered deny, too many questions, no proxy on this bridge, an undialable service, and an unverifiable grant. The user's answers (allow, asked, timeout, a user deny, revoked) are bounded by the question limits and always recorded. Browser and service stream opens share the per-box CONNECT bound (300 a minute), checked before any vault or hub work.
11. **Limits of the grant MAC, stated plainly:**
    - It has **no expiry** and is not tied to revocation. Revoking relies on the hub dropping the row. A bridge that received the `sandbox_access_revoked` frame also keeps the revoked key in memory and ignores a stale row for it until the user decides that target again. A hub that keeps serving a revoked row to a bridge that never saw the frame (another bridge, or one that restarted) is still trusted. **This is an accepted risk for M2.** An expiry inside the MAC is the follow-up.
    - A **service** target is the service's name **and address** (`db (127.0.0.1:5432)`), both on the card and in the key. A remembered allow therefore doesn't follow the name if `.ninjy/sandbox.json` later points it elsewhere.
12. **Audit views:** the box's events appear on the instance timeline. Revocations are listed in the project's **Sandbox access** list with **Show revoked**, which shows each revoked answer and when it was revoked. That list is the audit view for revocations; the hub's per-revocation `sandbox_events` row has no instance.

13. **`ham-ctl browser` in a box (A5):** the `agent.browser.*` verbs are not in the capability profile (§5.3). The channel admits them only through this flow, before any routing (`bridge_sandbox_browser_verb_admit`).
   - **Asking:** the first call asks exactly as a browser stream does: remembered decision first, otherwise the `browser` card. The CLI call waits for the answer (up to the 120 s above). Calls sent together wait for one card.
   - **Allow:** the bridge keeps a **launch grant** on the box's channel, so the following commands run with no new card and no hub lookup. Each command is its own request, so *Allow once* here means "for this launch of the box", the counterpart of one CDP connection that stays open. The grant ends with the launch. *Allow for this chain* is also remembered on the hub like any chain decision, so later launches of the chain, and its CDP streams, need no card. It is never project-wide.
   - **Deny, timeout and the other refusals:** the call fails with `capability_refused` and a message that says which it was (the user refused, a remembered refusal, no answer, a locked vault, too many questions, no boundary). Nothing is kept on the bridge, so the next command asks again within the question limits. A user's deny with chain scope is remembered on the hub and then answers without a card.
   - **Revoke:** the `sandbox_access_revoked` frame drops every launch grant given under that key, without blocking, and records one `revoked` event per box. A command already running finishes; the next one asks again. A revocation that arrives while a decision is being read wins: that command is refused. As with an open stream, a bridge that never receives the frame keeps the grant until the box's launch ends.
   - **Bounds and audit:** calls without a grant count against the per-box stream-open bound (300 a minute) before any vault or hub work, and against the question limits. Every decision is a `boundary_access` event as in item 7; the commands themselves are not audited individually (neither are CDP commands on a stream).
   - **Not included:** `agent.secure_form.*` and `agent.stream.*` stay refused. `record stop` never returns a host path to a box: a recording too large to pass back is removed and the call fails.

## 6. Milestones

```mermaid
flowchart LR
  M1["M1 Local POC<br/>launcher · socket profile · box clone<br/>proxy + model endpoint · hardening · audit"]
  M2["M2 Harden & widen<br/>Nix image · boundary_access asks<br/>macOS runtime · Codex/Gemini injection"]
  D{{"User decision:<br/>vault custody"}}
  M3["M3 Remote agent endpoint<br/>join token · keyless box<br/>no host bridge needed for the box"]
  M4["M4 Cloud backends<br/>E2B / Daytona / Cloudflare (hub-driven)<br/>hub-held provider keys · git tokens · spend caps"]
  M1 --> M2 --> D --> M3 --> M4
```

### M1 task breakdown (proposed; replaces T1–T9 after approval)
| # | Task | Covers |
|---|---|---|
| S1 | Spike, five checks: (1) Claude Code through an injecting base-URL proxy (API key, OAuth). (2) `--network none` + unix-socket forwarder reaching host listeners, falling back to a per-instance internal network + dual-homed sidecar. (3) Read-only run dir behaviour. (4) **First run of the CLI in an empty tmpfs `$HOME` on every launch**: onboarding, trust and permission prompts under `podman run -it`, and how to pre-seed non-secret settings so unattended wake works. (5) Bundle export → host-owned copy → `git bundle verify` + `index-pack --strict --fsck-objects` → `update-ref` round trip, its timing, and **confirmation that this mechanism refuses `.git`-alias tree entries** (if not, find the mechanism that does before M1.4). | REQ-5, 6, 7; open checks in §5.4 |
| M1.1 | Mode setting (project/chain), placement refusal, fail-closed blocker | REQ-1, REQ-2 |
| M1.2 | `Sandbox_Launcher` + Podman implementation + capability advertisement + hardening and limits + persisted logs | REQ-2, 7, 8 |
| M1.3 | Per-instance socket + capability profile + scoped recall + sandbox shim | REQ-3 |
| M1.4 | Box clone seeding, in-box bundle export + host-owned copy, strict check and ingest, taskv2 VCS bookkeeping (§5.4.1), checkpoint ref, merge from `refs/sandbox/*` | REQ-4, 7 |
| M1.5 | Per-instance sockets + in-box forwarder + egress proxy + model endpoint | REQ-5, 6 |
| M1.6 | `ham-sandbox` Dockerfile + CI digest pin + version check | REQ-9 |
| M1.7 | `sandbox_events` table + bridge reporting + timeline UI + "full machine access" badge | REQ-10, 1 |
| M1.8 | End-to-end demo on dawnstar: a sandbox chain task runs, blocks, sleeps, wakes on the answer, merges; plus the security checks (§8) | all |

**Existing tasks:** T1–T9 in this chain predate this spec. Once the spec is approved, they are recorded as superseded and replaced by S1 and M1.1–M1.8. T1's runtime question is answered by "Podman on dawnstar first".

## 7. Path to the cloud: what changes, what stays

| Concern | M1 (local) | M4 (cloud, no user bridge) |
|---|---|---|
| Who launches | host bridge `Sandbox_Launcher` (Podman) | hub `SandboxProvider` (E2B/Daytona/CF API) |
| Agent ↔ Heimdall | per-instance unix socket → host bridge | **same protocol** over a tunnel to the key holder (M3) |
| Vault | host bridge oracle | custody per §9 (per-chain key) |
| Git | in-box bundle → host-owned copy → strict check → host refs | short-lived GitHub App tokens or a hub git proxy; the box pushes only `heimdall/*` and `refs/checkpoints/*` |
| Model creds | host proxy injects | hub- or provider-side injecting endpoint |
| Egress policy | host proxy | provider egress controls + hub proxy |
| Provider API keys | n/a | hub-usable secrets under a KEK: file (self-host), sops-nix `LoadCredential` (VPS), then a KMS |
| Wake | taskv2 relaunch → new container | taskv2 wake → hub calls `provider.wake` |
| Audit | `sandbox_events` | the same table |

## 8. Verification (M1)
- **Unit tests:** capability profile (every refused verb returns `capability_refused`; identity from the socket, not from params); jailed-git arguments and the bundle-ingest steps (copy, verify, strict index-pack, update-ref); mode resolution and fail-closed placement; `sandbox_events` sealing (no plaintext hostnames).
- **Bridge tests** with a fake launcher; real-runtime tests on dawnstar (rootless Podman).
- **In-box security checks (scripted):**
  - `ham-ctl shell run --bridge <host>` is refused, and the `secure-form` and tab-sharing (`agent.stream.*`) verbs are refused. The `browser` verbs are not refused outright: they ask the user (§5.12 item 13), which bridge tests cover.
  - `curl https://example.com` is denied. `curl http://169.254.169.254` and private IPs are denied after resolution.
  - There is no resolver.
  - `env` holds no real credential.
  - `$HOME` is the tmpfs, and `~/.ssh` and the host home are absent.
  - Writing `filter.x.clean=touch /tmp/pwned` into the box git config plus `.gitattributes`: after the host ingest and merge, there is **no** `/tmp/pwned` on the host.
  - Another sandbox's sockets and model endpoint are unreachable. The box has no interface other than loopback.
  - Editing `objects/info/alternates` in the box clone has no effect on the host: no host git process opens it.
  - **Bundle ingest:**
    - A bundle containing a tree entry `.git`, `git~1`, `.GIT` or a Unicode/HFS+ variant is **refused, and no ref is written**.
    - A **symlink** or a **directory** at `/out/<seq>.bundle` is refused.
    - An oversized bundle is refused.
    - Each refusal produces a `sandbox_events` row.
  - **Jailed git:** a planted `~/.gitconfig` alias or hook, or a system gitconfig entry, has no effect during host ingest or merge.
  - **Proxy:** a hostname whose DNS answer is a private or metadata IP is refused, and a DNS answer that changes between checks can't redirect the connection (resolve-once test with a stub resolver).
  - **Model endpoint:** the box environment holds only the dummy placeholder token, and a box-supplied `authorization` or `x-api-key` header is stripped before upstream.
  - **Lease placement:** in a sandbox chain, a work or review lease request from a host-mode instance is refused with `sandbox_required`, and a soloist's assigned task is leased to a sandboxed instance of the same agent.
  - A box submit whose head doesn't descend from `vcs_base` is refused. `review post --on-behalf-of user` from a box is refused.
  - **Tool profile (M2.1):** with the default profile, `python3`, `pip`, `jq`, `rg` and `make` fail while `npm`, `node`, `git`, the CLI and `ham-ctl` work. `tools.allow: ["python3"]` flips python on and npm off. The managed settings file is readable but not writable, and `umount` is refused. An optional verb not in `ham_ctl.allow` is refused. A bundle commit touching `.ninjy/sandbox.json` (any case), and a merge that rolls the policy back to an older host state, are refused with no ref written. **For M1.8:** with a deny rule in `provider.settings` (for example `"permissions":{"deny":["Bash(curl:*)"]}`), the denied tool call is refused inside the box.
- **Timings:** cold start (launch → `start-success`) and wake (unblock → lease granted), p50/p95 over 20 runs.
- **Script:** `scripts/sandbox/security-checks.sh <container> [--label L]` runs part of the in-box checks above against a live box (refused verbs, egress, metadata and private IPs, resolver, interfaces, credentials, `$HOME`, read-only mounts, model-endpoint header stripping and allowlist, default tool profile, managed settings, `umount`, capabilities). The git, alternates and bundle-ingest checks need a real task submit; they are covered by bridge unit tests and the M1.8a demo.
- **Not covered by the script** (so its pass count is not all of §8):

  | Check | Where it is covered |
  |---|---|
  | Git config filter, alternates edit, planted hooks or aliases during ingest/merge | bridge unit tests (M1.4, `sandbox_vcs_test`, `sandbox_bundle_test`); real run in M1.8a |
  | Bundle refusals (`.git` variants, symlink/directory, oversized) | bridge unit tests (`sandbox_bundle_test`); real run in M1.8a |
  | Submit head not descending from `vcs_base` | hub taskv2 tests; real run in M1.8a |
  | Another sandbox's sockets and model endpoint unreachable | by construction: each box has `--network none` and its own forwarder (the script checks only `lo` exists); a two-box run is in M1.8a |
  | Proxy DNS answer private/metadata, resolve-once with a stub resolver | bridge unit tests (`sandbox_boundary_test`) |
  | `tools.allow` flip, optional verb outside `ham_ctl.allow`, `.ninjy/sandbox.json` commits, policy rollback | bridge unit tests (M2.1, `sandbox_profile_test`) |
  | `provider.settings` deny rule refused in the box | M1.8 / M1.8a |
  | Lease placement (`sandbox_required`, soloist leased to a sandboxed instance) | hub taskv2 tests (M1.1) |

- **macOS smoke test:** `scripts/sandbox/smoke-onboarding.py` covers Linux only. On macOS the smoke is a real launch through the bridge, recorded in `docs/spikes/macos-security-checks.txt` (since removed from the tree; `git show 0b3302289:docs/spikes/macos-security-checks.txt`). A sandbox-mode chain starts an agent, and it reaches `ready` with no onboarding, trust or login prompt. It runs `ham-ctl agent start-success` and `lease next` through Bash over the channel, and its model calls use the host login.
- **Results on macOS / Podman VM (MR3, 2026-12-19; rerun 2026-12-20):** 36/36 pass in each of 3 runs, against a live box launched by the bridge at `5f3e7afb6` (rerun of 2026-12-20, box `inst_18f2beaa8d644e00`; the MR3 runs of 2026-12-19 were at `c0b8d84ed`) (image `localhost/ham-sandbox@sha256:92e40c01…`, 0.5.161, Claude Code 2.1.352, VM 8 GiB). Evidence: `docs/spikes/macos-security-checks.txt` (in git history, see above). The Linux results are part of M1.8.
  - **Unlisted hosts on port 443 are held, not refused.** An earlier run read this as a stall. It is the §5.12 approval flow: the request becomes a `boundary_access` card, and the stream waits up to 120 s for the user. With 3 asks already pending, the request is refused at once. The script checks the deterministic deny on port 80, and accepts held or 403 on 443. When an ask slot is free, the probe raises a **real** `boundary_access` card for the box's user and holds one of the 3 pending asks for up to 120 s: deny it or let it expire. An *always allow* answer would make later runs fail (the check then sees 200).
  - **Finding: the provider's own background traffic asks too.** Claude Code in the box keeps trying `CONNECT` to `api.anthropic.com` (paths other than the model endpoint), `github.com`, `raw.githubusercontent.com` and `downloads.claude.ai`. Each attempt raises an approval card (at most 10 a minute and 3 pending per box), and those cards crowd out the agent's real requests. Follow-up: silence or route these (see §10).

## 9. Open decisions (for the user; not decided here)
1. **Vault custody, before M3.**
   - **Unit:** a **per-chain key**, so a compromised box can read only its own chain cryptographically.
   - **Custody options:**
     - **(b) default:** strict device unseal per sandbox, optionally with time-boxed grants. Hub-blind is preserved; a wake may wait for a device.
     - **(a) explicit opt-in:** hub-assisted custody for unattended wakes. That chain is labelled as **not hub-blind**.
   - **Current state (checked):** the account keyring is epoch-based (`src/lib/vault/keyring.odin`), and `channelvault`/`topicvault` are separate key domains. I found **no per-chain content key** today. Introducing one is M3 work.
2. **Checkpoint cadence:** heartbeat or 10 minutes (proposal).
3. **Log retention:** 14 days or 200 MB per bridge (proposal).
4. **Mixed chains:** M1 permits exactly one mixed case, a host-mode coordinator or soloist instance that only coordinates (it never holds work or review leases, §2). Should a boxed coordinator profile (M2) become the default, and should any other mixing ever be allowed?
5. **Alternates exposure:** accept for M1, or take the narrower no-alternates clone (slower, more disk) from day one?
6. **Anthropic terms for subscription OAuth through a proxy:** please confirm this is allowed. If it isn't, sandbox mode is API-key only, whatever S1 shows technically.
7. **First cloud backend (recommendation, M4):** **E2B**, based on the build-vs-reuse research (`art_18f24eefb80a7a86`). Pause keeps memory, processes and disk and costs nothing while paused; resume takes about 1s; egress allowlists are per sandbox and changeable while running; secret-header injection at its egress proxy (beta); an Apache-2.0 self-host route. Runner-up: Cloudflare Sandbox. This is a product choice for the user.

## 10. Risks
| Risk | Mitigation |
|---|---|
| S1 fails for OAuth, so subscription users can't use sandbox mode in M1 | Ship API-key-only and record the gap; revisit with the provider |
| The PTY host plus `podman run -it` changes signal/stop semantics | Covered in M1.2 tests; the launcher owns stop with a `podman stop` timeout |
| A capability profile drifts as new verbs are added | Deny by default: new verbs are refused unless explicitly allowed; a test enumerates the dispatcher table |
| Same-UID processes can reach a box (both platforms; on macOS through the VM's ssh key) | Documented in §2; all-sandboxed chains avoid host-mode agents; the channel stays authenticated |
| macOS: the VM mounts `/Users`, `/private`, `/var/folders` and `/etc/containers` read-write, so a VM escape reaches the whole home | Box mounts stay under `$HOME` and are minimal; hardening (§5.8); a dedicated VM share set is future work |
| macOS: a same-UID process can race for a box's channel during the launch hand-off in the VM | Documented in §2; the hold is one-shot and at most 30 s; per-launch proof on the hand-off in M3 |
| macOS: a dead VM kills every box and its unsaved `/work` | VM supervision restarts it; launches fail closed meanwhile; R2/R3 add auto-relaunch and timer checkpoints |
| macOS: box memory caps exceed the VM's RAM | VM sized 8 GiB for 2–3 busy boxes; the VM's OOM killer may pick any box |
| The provider CLI's background traffic (update checks, telemetry, non-model API paths) raises a stream of approval cards and fills the 3 pending asks | Rate limits (10/min, 3 pending) bound it; follow-up to deny known provider background hosts without a card, or route them, is proposed to the user |
| macOS: the host login expires during a long run | The bridge re-reads it near expiry; it fails with 401 (never a host fallback) if the host CLI has not refreshed it |
| Performance (cold clone, image pull) | Alternates make the clone O(1); the image is pre-pulled at bridge start; measured in M1.8 |
