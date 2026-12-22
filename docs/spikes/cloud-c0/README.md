# C0 spike: `ham-bridge` as an on-demand Remote bridge in a Cloudflare Container

Task `task_18f3055078229687` (requirements revision 3), approved plan P-cloud2 rev 3 (`task_18f342c759a4c248` §10). Date: 2026-12-21. Account: the user's Cloudflare account on Workers Paid (upgraded by the user, verified on the checkout confirmation page). Spend guard: a Cloudflare budget alert at $10 (Billing → Billable usage → Budget alerts).

Spike code only. Nothing here is a product path.

| Path | What |
|---|---|
| `worker/` | Worker plus the `RemoteBridge` Durable Object/Container class: `/b/<id>/{start,stop,destroy,pin,status}` (hub-only `x-spike-key`), `/beat/<id>` and `/state/<id>` (per-start token) |
| `image-beat/` | Probe 2: outbound-only heartbeat container |
| `image-bridge/` | Probes 1, 3, 4: release `ham-bridge` bundle, Claude Code and the Claude ACP adapter, entrypoint `remote-bridge.sh` |
| `deploy-image.sh` | Build with podman via wrangler, then pin the pushed registry tag (see "Tooling findings") |
| `teardown.sh` | Deletes every Cloudflare resource the spike created |


## Verdict: **GO**, with four required changes (MCP device read deferred to C7)

> **Scope update, 2026-12-22.** By user decision (chat `msg_18f37d048217bc5b`), the MCP device read through the remote bridge moves to **C7** acceptance (requirements revision 3). The same message sets a new product goal: a user can set up a remote bridge and run Claude agents **without ever installing a local bridge**. That makes change 1 below (unlock with no device online) the critical path, and with no local bridge, option (b)'s epoch wraps must come from the browser device. The C1–C10 replan for that goal is a separate planning task.

The unchanged `ham-bridge` runs as an on-demand remote bridge in a Cloudflare Container, controlled by a small Worker and Durable Object. It enrolled against a hub through the public internet, ran a Claude agent over both PTY and ACP on the user's subscription, survived stop/start with the same identity, and cost $0 beyond the Workers Paid base.

Four things must change in C1–C10 (details under "Changes for C1–C10"):
1. **The vault must unlock after a restart without a device online.** Today it comes back `locked`.
2. **Provider homes must be bootstrapped on every boot.** Otherwise Claude Code stops on a first-run screen.
3. **The bridge must drain on SIGTERM within a measured ~3.5 s budget.** Cloudflare restarts containers on every rollout.
4. **The saved state must be bounded.** It grew about 85 KB per restart.

## Environment

| Item | Value |
|---|---|
| Test hub | `scripts/local-hub.sh --name c0` (binaries from the A4 build of `feat/sandboxed-agents`) on the Mac mini, exposed with a Cloudflare quick tunnel (`cloudflared 2026.12.2`, `*.trycloudflare.com`), `--public-origin` set to the tunnel |
| Remote bridge | Release bundle `heimdall-local-linux-amd64-v0.5.163` (`ham-bridge 0.5.163 protocol 1 bridge 1 ws 2`), Claude Code 2.1.353, Node 22, `node:22-bookworm-slim` |
| Container | `standard-1` (½ vCPU, 4 GiB, 8 GB), `max_instances: 2`, `enableInternet: true` |
| Worker | `ham-c0-spike` (wrangler 4.176.1, `@cloudflare/containers` 0.3.7) |
| Claude auth | Option A: the user's `claude setup-token` token, entered through a Heimdall secure form, stored AES-GCM-wrapped in the DO, exported as `CLAUDE_CODE_OAUTH_TOKEN` at boot (never on disk) |

## Probe results

Times are milliseconds from the DO `startRequested` event (Worker `/start`) unless stated.

**Evidence and sample rule.**
- `evidence/events-r1.json` and `evidence/events-r2.json` hold the full DO event logs of the two bridges. `events-r2.json` is capped at its last 400 events, so the earliest r2 runs are not in it and are not used.
- `evidence/shell-runs/` holds every spike command with its raw output: deploys, enrollments, cycles, probe-4 runs and teardown. Account id, workers subdomain, tunnel host and pairing codes are redacted. Commands that ran in the agent session rather than via `ham-ctl shell` are reproduced in the text below, with their output where it was kept.
- **Every run present in those logs is used.** Runs are excluded only from the "restart from saved state" statistic when they were a first enrollment (no state to restore).

### 1. Image and cold start

- **Image size: 877 MB**, from `podman image ls ham-c0-bridge:local --format "{{.Size}}"` in the agent session: `877 MB`. The image was deleted at teardown.
- **Container start → `onStart`**, all 18 starts in the two logs: p50 0.83 s, p95 6.1 s, range 97–6981 ms. The 6.98 s is r1's enrollment start at 12:56:08; 5.90 s and 2.69 s are r2 runs on the final image.
- **Restart from saved state → `bridge hub runtime ready`**, all 15 restarts (r1: 6, r2: 9):

| Sample | p50 | p95 | Range | Runs (ms) |
|---|---|---|---|---|
| All 15 restarts | **18.7 s** | **25.7 s** | 16.0–27.9 s | r1: 15965, 18435, 18607, 17015, 16774, 17920; r2: 16321, 18715, 23641, 19512, 20002, 22658, 27879, 24783, 23748 |
| **Final image only** (rev 8: diagnostics, self-test, ~1.5 MB state) | **24.3 s** | n/a (4 runs) | **22.7–27.9 s** | 22658, 27879, 24783, 23748 |

- Entrypoint boot to state restored: +0.2–0.4 s with 7 KB of state, but **+1.5–2.7 s with 1.5 MB** (final image).
- First enrollment (new identity, r1 at 12:56): `onStart` +6.98 s, pairing code printed, seed approval, `enroll SUCCESS (vault unlocked)`, then bridge ready at **+32.5 s** (`events-r1.json`).
- The `cycles-r1.json` file measures from the driver's own clock, so its values are 0.3–0.5 s higher than the DO-based r1 numbers above. The DO numbers are used throughout.
- **Finding:** about 15 s of every ready time is the bridge's own startup after its process starts (the boot beat comes at 0.3–6.6 s). The final image added 4–7 s more, from state size and the extra startup work. Profile and trim in C3.

### 2. Keep-alive and stop semantics

| Run | Setup | Observation |
|---|---|---|
| 1 | `sleepAfter=1m`, unpinned, heartbeat every 5 s outbound | `onActivityExpired` at +60.15 s and +120.25 s; **outbound traffic does not renew activity**. `stop()` (SIGTERM) was ignored by a PID-1 shell without a trap, and the box kept running. `destroy()` (SIGKILL): exit 137 in ~100 ms |
| 2 | Same, after `storage.deleteAll()` before start | No `onActivityExpired` for 306 s; **deleting all DO storage breaks the container library's own timer** (dead end) |
| 3 | Unpinned, trap SIGTERM | Expired at +60.04 s, SIGTERM, `onStop exit 0` at +60.12 s |
| 4 | Pinned (`onActivityExpired` → `renewActivityTimeout()`) | Expired at +60 s and +120 s with `pinned:true`, kept running until `destroy` at 150 s |

- **Conclusion:** the DO, and so the hub, fully controls lifetime. Expiry is a hook, not a kill. Override `onActivityExpired` and stop only on the hub's idle decision.
- **Rollouts:** each `wrangler deploy` restarted running containers ("Runtime signalled the container to exit due to a new version rollout", `onError` in both logs) 2–6 minutes after deploy. The entrypoint's SIGTERM drain saved state each time.
- **Graceful stop** (`stopRequested` → `onStop`):

| State | Runs (ms) |
|---|---|
| r1, 7 KB state, no agents | 594, 516, 512, 586, 2571, 713, 549 |
| r2, 1.1–1.3 MB state, idle | 838, 908, 938 |
| **r2 final image, 1.5–1.6 MB state, after agent runs** | **3318, 3036, 3419** |

  The stop time grows with state size and with running agent processes, so **the drain budget is ~3.5 s at 1.6 MB** and has to be re-measured if state grows.

### 3. Keystore and state restore

- **Saved state** contents: the bridge directory (config, credential, file-keystore dir), `~/.local/share/heimdall`, `~/.config/heimdall` and `~/.claude*`. It is tar.gz'd and AES-GCM-wrapped by the Worker, with `STATE_KEY` (a per-deployment Worker secret) as the key and the DO id as additional authenticated data.
- **State sizes** (DO `statePut`):
  - r1: 3,412 bytes after enrollment, then about 7,000 bytes on every later save.
  - r2: **1,055,110 → 1,141,874 → 1,227,240 → 1,312,203 → 1,397,263 → 1,480,011 → 1,519,538 → 1,605,216 bytes**, about **+85 KB per restart** with only a self-test or trivial turn per run. The growth comes from `~/.claude` (sessions and caches) and the ACP adapter install under the bridge data dir.
  - Cloudflare limit for SQLite-backed DOs: "Key and value combined cannot exceed 8 MB" (developers.cloudflare.com/durable-objects/platform/limits/, page modified 2026-11-13). At this rate a single-value snapshot hits the cap after about 75 more restarts, and real work grows it faster. **The snapshot must be bounded** (change 10).
- **Same device identity across stop/start:** ✅ `brg_18f34620b57582f8` (r1, 6 restarts) and `brg_18f346b72e3c2160` (r2, 9 restarts in the log) reconnected with the same bridge id and credential every time. The hub's `bridges` row for each shows one id, with `last_seen_at` advancing (query below).
- **Vault after restart: `locked`.** On Linux the unlocked vault keyring lives in the kernel user keyring `@u` (`src/bridge/keystore_linux.odin:3-10`), which does not survive a new container. Only the identity and epoch floor are files. Raw outputs:
  - Agent session, after the r1 cycles: `sqlite3 -readonly ~/.local/state/heimdall-local/hubs/c0/hub.db "select bridge_id,status,vault_status,version,last_seen_at from bridges"` → `brg_18f34620b57582f8|offline|locked|0.5.163|2026-12-21T13:02:11Z`.
  - Probe-4 runs (`evidence/shell-runs/*98a0a0fb8b0a.log`, `*5c1b6a379f80.log`, `*5bc90f20e81c.log`, `*7a80f431bbdf.log`): `vault_status: locked` after each restart.
  - The bridge's own `vault` beat arrays are empty: the bridge log has no vault lines, so that probe found nothing.
- **Device unseal of a locked remote bridge** (what an approved browser does: `GET /bridges/<id>/public-key`, `deliverKeyringToBridge`, `POST /bridges/<id>/unseal`, driven by a throwaway `c0-unseal.tmp.mjs` built on `scripts/local-runtime/approver.mjs`): `delivered in 285 ms`, `288 ms`, `273 ms`, `383 ms`, each followed by `vault_status after unseal: unlocked` (same four shell-run logs).

### 4. Agents through the remote bridge

| Check | Result |
|---|---|
| Hub provider discovery on the remote bridge | Claude Code `2.1.353` **present, enabled**; `acp_runtime_supported: true` |
| `claude -p "Reply with exactly: ok" --model claude-sonnet-5-5` in the box with the subscription token | **`ok`** |
| **PTY agent** (`claude-sonnet-5-5`) launched by the hub | The first three attempts stalled at `starting`: Claude Code first-run screens, because a restored `~/.claude.json` skipped the bootstrap. After merging onboarding and trust keys on every boot (final image), in `*7a80f431bbdf.log`: hub `agent_instances` polled every 3 s from just before `POST /api/v1/agent-instances` gave `+3043 starting/starting` then **`+6056 running/ready`**, then a turn (`active` → `idle`). The in-box diagnostics only sample every ~16 s, so they bracket the same transition between 13:57:29 and 13:57:46. The +6 s figure comes from the hub poll |
| **ACP agent** | `409 acp_unavailable … "state":"missing"` until the bridge-managed adapter was installed (`POST /api/v1/bridges/<id>/providers/claude/acp-adapter {"action":"install"}`, `claude-agent-acp` 0.108.0 under the bridge data dir). Then `POST …/reconfigurations {runtime_transport:"acp", …}` gave `202`, and the hub poll showed `+3373 acp starting`, **`+6516 acp running/ready`**, then `+15981 idle` (`*7dd73d2ea9d5.log`) |
| Second agent (ACP, worker) | Hub poll `+3028 starting`, `+9056 running/ready` (agent-session run, output quoted) |
| **MCP device read** | **Deferred to C7 by user decision (2026-12-22).** Not run here, and not a design failure. The test hub was started without `--mcp-oauth-key-file`, so MCP OAuth grants are unavailable on it, and the existing acceptance harness (`tests/helpers/nativeMcpAcceptance.ts`) builds its own hub. The remote bridge did open its keyring for agent work and sealed pane captures after unseal, which is the path `bridge_mcp_transform` uses (`src/bridge/mcp_transform.odin:10-30`). A real MCP device read stays open for **C7** acceptance |

### 5. Memory (`standard-1`, 4 GiB)

Total RSS of all processes in the box and MemAvailable, sampled every ~16 s (`tick` beats in `events-r2.json`):

| Load (r2, final image) | Window (UTC) | Total RSS | MemAvailable |
|---|---|---|---|
| Bridge idle, unlocked | 13:57:11–13:57:28 | 79–98 MB | 4.05 GB |
| **1 Claude PTY agent (working run)** | 13:57:45–13:59:56 | **234–239 MB** (Claude Code ≈ 197–202 MB) | 4.00 GB |
| ACP adapter install (npm) | 14:00:13–14:01:06 | up to **589 MB** (transient) | 3.68 GB |
| 1 Claude ACP agent | 14:05:30–14:07:40 | 312–336 MB | 3.83–3.88 GB |
| **2 Claude ACP agents** | 14:07:57–14:08:13 | **606–609 MB** (Claude Code ~170 MB + `claude-agent-acp` ~100–120 MB each, from `diag`) | 3.75 GB |
| After stopping both | 14:08:29– | 42 MB | 3.96 GB |

- The earlier "~170 MB for 1 PTY agent" was from a stalled first-run attempt; it is replaced by the working-run row.
- These are **idle-agent figures**: one trivial turn each. As an idle estimate `standard-1` fits about 8 agents. Real tool use (builds, language servers) will need its own measurement in C10.

### 6. Cost

- Cloudflare dashboard (Billing → Billable usage, read in the shared browser on 2026-12-21 at about 14:10 UTC; screenshot kept locally, not committed): **TOTAL COST $0.00**, "Usage observed Dec 21 - Dec 21, 2026", "No usage data available to display". Usage reporting may lag, so this is a lower bound. The spike stayed inside the Workers Paid included allowance.
- Estimated use (from the DO logs; r2's early runs are outside its 400-event log): about 1.5–2 container-hours on `standard-1`, so roughly 7 GiB-h of memory (25 included) and roughly 14 GB-h of disk (200 included). CPU was mostly idle.
- At list price that is about $0.10, consistent with the plan's ~$0.056 per active hour (`art_18f342ae647927db`).
- Spend guard: a $10 budget alert was created ("Usage alert 10 USD (cloud bridge spike)").

## Changes for C1–C10

| # | Change | Task |
|---|---|---|
| 1 | **Unlock without a device online after restart.** Either (a) a file-keystore build (`HAM_KEYSTORE_FILE`) whose keyring rides in the encrypted state blob, or (b) a standing epoch wrap to the remote bridge's identity key, delivered by devices on rotation (like MCP hosted wraps, `docs/mcp-hosted-vault.md`). **Recommend (b)**: it follows rotation and revocation and keeps the key out of Cloudflare at rest. **(a) is not equivalent:** in this spike the blob is wrapped with `STATE_KEY`, a Worker secret in the same Cloudflare account as the ciphertext. Anyone who controls that account or the Worker deploy gets both and so gets the vault keyring. (a) is acceptable only as an explicitly accepted first cut. Now mandatory because REQ-CLD-9 decrypts the Claude credential at launch | C3 (and C2 for storage) |
| 2 | Bootstrap provider homes on **every** boot: merge Claude onboarding and trust keys, as `scripts/local-runtime/provider-home.mjs` does | C3 |
| 3 | Entrypoint must trap SIGTERM, drain the bridge and save state. Measured 3.0–3.4 s at 1.6 MB of state after agent runs, and it scales with state size and running agents. Cloudflare rollouts restart containers | C2/C3 |
| 4 | Keep-alive: override `onActivityExpired`; the hub's idle decision triggers `stop()` | C2, C5 |
| 5 | Never `storage.deleteAll()` on a live Container DO; delete our own keys only | C2 |
| 6 | Pre-install or auto-install the Claude ACP adapter at image build (the bridge's pinned `claude-agent-acp`), so the first ACP launch is not `acp_unavailable` | C3 |
| 7 | The bridge passes every non-`HEIMDALL_`/`HAM_`/`NINJY_` env var to agents (`src/bridge/agent_env.odin`), so bootstrap secrets must use the `HEIMDALL_` prefix (the spike's `SPIKE_TOKEN` was agent-visible) | C2/C3 |
| 8 | Profile the bridge startup (~15 s idle, 22.7–27.9 s on the final image with 1.5 MB state); target under 8 s ready for MCP wakes | C3 |
| 9 | MCP device read through a remote bridge is part of C7 acceptance (added to C7 on 2026-12-22, requirements revision 2) | C7 |
| 10 | **Bound the saved state.** Exclude `~/.claude` caches, logs and old sessions plus the ACP runtime install (re-install or bake it into the image), cap the size, and store it chunked or in R2 rather than as one DO value (8 MB cap; grew +85 KB per restart) | C2/C3 |
| 11 | Wrangler plus podman needs a shim (strip `--provenance`/`--load`), and the image must be referenced by its pushed registry tag (local podman digest ≠ pushed digest). Prefer a docker/buildx builder in CI | C2 (deploy) |

## Tooling findings and dead ends

- A stray `~/.wrangler` directory (created by wrangler 4.176.0 via `npx`) makes 4.176.1 use the legacy config directory and report "not logged in". Removing the stray directory fixes it.
- `wrangler containers list` printed "No API token found" until that fix. `whoami` alone does not prove the containers API works.
- The quick tunnel resolved on public DNS (1.1.1.1/8.8.8.8) before the Mac's resolver, so `curl` from the Mac failed with exit 6 for a few minutes. Cloudflare containers resolved it immediately.
- Seed approval needs `HEIMDALL_LOCAL_UI_ORIGIN` (otherwise `csrf_rejected`). A hub restart drops pending pairing codes.
- `scripts/local-runtime/bridge-chain.mjs` fails against current hubs (`task_prose_unsealed`). Agents were launched with `POST /api/v1/agent-instances` instead.
- Decrypting `/pane` captures with the seed approver keyring failed (`bad decrypt`). This was not root-caused (out of scope); the agent state came from hub `agent_instances` and in-box diagnostics instead.

## Teardown

Teardown record (2026-12-21, about 14:12 UTC). Raw outputs are in `evidence/shell-runs/` (the teardown, container-delete and hub-stop runs):

- Every spike DO was destroyed and wiped (`destroy` + `wipe`, which also deletes the stored provider token), then `wrangler delete --name ham-c0-spike`. Check: `curl …workers.dev/b/r2/status` → `worker http 404`. A live Worker answers 403 without the key.
- `wrangler containers delete <app-id>` → "Your container has been deleted". `wrangler containers list` → "No containers found."
- `wrangler containers images list` (in `teardown.sh`) printed `Deleted ham-c0-spike-remotebridge:<tag>` nine times, then an empty `REPOSITORY TAG` listing.
- The quick-tunnel session was killed (`ham-ctl shell kill` → `delivered`). `scripts/local-hub.sh stop --name c0` → "hub 'c0' stopped", then its state dir was removed.
- Local `~/c0-secrets`, `~/c0-form`, `~/c0-dl`, `~/c0-pkg` and `~/c0-bin` were removed (agent session `rm -rf`, which printed `removed`). The podman images were removed (`podman rmi`).
- **Cloudflare login removed after review** (2026-12-21 ~14:18 UTC): `npx wrangler@4.176.1 logout` → "Successfully logged out."; `~/Library/Preferences/.wrangler/config/` is empty; `wrangler whoami` → "You are not authenticated." That OAuth login was created for this spike (C0 attempt 2), so the brief requires its removal. C2 needs a fresh `wrangler login` by the user.
- **Kept on purpose:** the Workers Paid subscription (the user's) and the $10 budget alert ("Usage alert 10 USD (cloud bridge spike)"). Cloudflare's "Default budget alert (auto-created)" also exists and is Cloudflare's own.
- **The user's Claude token** from `claude setup-token` is no longer stored anywhere we control, but it stays valid at Anthropic until the user revokes it. The user was told.
