# C0 spike: `ham-bridge` as an on-demand Remote bridge in a Cloudflare Container

Task `task_18f3055078229687` (requirements revision 2), approved plan P-cloud2 rev 3 (`task_18f342c759a4c248` §10). Date: 2026-12-21. Account: the user's Cloudflare account on Workers Paid (upgraded by the user, verified on the checkout confirmation page). Spend guard: a Cloudflare budget alert at $10 (Billing → Billable usage → Budget alerts).

Spike code only. Nothing here is a product path.

| Path | What |
|---|---|
| `worker/` | Worker plus the `RemoteBridge` Durable Object/Container class: `/b/<id>/{start,stop,destroy,pin,status}` (hub-only `x-spike-key`), `/beat/<id>` and `/state/<id>` (per-start token) |
| `image-beat/` | Probe 2: outbound-only heartbeat container |
| `image-bridge/` | Probes 1, 3, 4: release `ham-bridge` bundle, Claude Code and the Claude ACP adapter, entrypoint `remote-bridge.sh` |
| `deploy-image.sh` | Build with podman via wrangler, then pin the pushed registry tag (see "Tooling findings") |
| `teardown.sh` | Deletes every Cloudflare resource the spike created |


## Verdict: **GO**, with three required changes

The unchanged `ham-bridge` runs as an on-demand remote bridge in a Cloudflare Container, controlled by a small Worker and Durable Object. It enrolled against a hub through the public internet, ran a Claude agent over both PTY and ACP on the user's subscription, survived stop/start with the same identity, and cost $0 beyond the Workers Paid base.

Three things must change in C1–C10 (details under "Changes for C1–C10"):
1. **The vault must unlock after a restart without a device online.** Today it comes back `locked`.
2. **Provider homes must be bootstrapped on every boot.** Otherwise Claude Code stops on a first-run screen.
3. **The bridge must drain on SIGTERM.** Cloudflare restarts containers on every rollout.

## Environment

| Item | Value |
|---|---|
| Test hub | `scripts/local-hub.sh --name c0` (binaries from the A4 build of `feat/sandboxed-agents`) on the Mac mini, exposed with a Cloudflare quick tunnel (`cloudflared 2026.12.2`, `*.trycloudflare.com`), `--public-origin` set to the tunnel |
| Remote bridge | Release bundle `heimdall-local-linux-amd64-v0.5.163` (`ham-bridge 0.5.163 protocol 1 bridge 1 ws 2`), Claude Code 2.1.353, Node 22, `node:22-bookworm-slim` |
| Container | `standard-1` (½ vCPU, 4 GiB, 8 GB), `max_instances: 2`, `enableInternet: true` |
| Worker | `ham-c0-spike` (wrangler 4.176.1, `@cloudflare/containers` 0.3.7) |
| Claude auth | Option A: the user's `claude setup-token` token, entered through a Heimdall secure form, stored AES-GCM-wrapped in the DO, exported as `CLAUDE_CODE_OAUTH_TOKEN` at boot (never on disk) |

## Probe results

Times are milliseconds from the Worker `/start` request unless stated. Raw DO event logs (beats, lifecycle callbacks, timings; no secrets) are in `evidence/`. The `events-r2.json` log is capped at the last 400 events.

### 1. Image and cold start

- Image size: **877 MB** (podman, linux/amd64).
- Container start → `onStart`: 125–665 ms. First outbound request from the box: +245 ms (tiny image).
- **Bridge image, restart from saved state** (10 runs: 6 in a cycle, 4 in probe-4 runs):

| Step | p50 | p95 | Samples |
|---|---|---|---|
| Container boot (entrypoint first beat) | 2.5 s | 3.6 s | 637, 3205, 3738, 1647, 2590, 2360 ms |
| Encrypted state restored | +0.3 s after boot | | |
| **`bridge hub runtime ready`** | **18.5 s** | **23.7 s** | 16318, 16904, 17341, 18286, 18400, 18584, 18931, 19386, 21112, 25752 ms |
| Graceful stop (SIGTERM → bridge exit → state PUT → `onStop`) | 1.1 s | 2.5 s | 1101, 1117, 908, 1052, 2720 ms |

- First enrollment (new identity): pairing code printed at +4.3 s, seed approval and `enroll SUCCESS (vault unlocked)` at +7 s, bridge ready at +25.5 s.
- **Finding:** about 15 s of the ready time is the bridge's own startup after its process starts, not Cloudflare. That is worth profiling in C3 (for example `bridge bootstrap` and provider discovery).

### 2. Keep-alive and stop semantics

| Run | Setup | Observation |
|---|---|---|
| 1 | `sleepAfter=1m`, unpinned, heartbeat every 5 s outbound | `onActivityExpired` at +60.15 s and +120.25 s; **outbound traffic does not renew activity**. `stop()` (SIGTERM) was ignored by a PID-1 shell without a trap, and the box kept running. `destroy()` (SIGKILL): exit 137 in ~100 ms |
| 2 | Same, after `storage.deleteAll()` before start | No `onActivityExpired` for 306 s; **deleting all DO storage breaks the container library's own timer** (dead end) |
| 3 | Unpinned, trap SIGTERM | Expired at +60.04 s, SIGTERM, `onStop exit 0` at +60.12 s |
| 4 | Pinned (`onActivityExpired` → `renewActivityTimeout()`) | Expired at +60 s and +120 s with `pinned:true`, kept running until `destroy` at 150 s |

- **Conclusion:** the DO, and so the hub, fully controls lifetime. Expiry is a hook, not a kill. Override `onActivityExpired` and stop only on the hub's idle decision.
- **Rollouts:** each `wrangler deploy` restarted running containers ("Runtime signalled the container to exit due to a new version rollout") 2–6 minutes after deploy. The entrypoint's SIGTERM drain saved state each time (up to 862 KB).

### 3. Keystore and state restore

- Saved state: the bridge directory (config, credential, file-keystore dir), `~/.local/share/heimdall`, `~/.config/heimdall` and `~/.claude*`. It is tar.gz'd and AES-GCM-wrapped by the Worker with a per-deployment secret, using the DO id as additional authenticated data. Size: 3.4 KB after enrollment, 7 KB after a first run, 862 KB after Claude/ACP runs.
- **Same device identity across stop/start:** ✅ `brg_18f346b72e3c2160` and `brg_18f34620b57582f8` reconnected with the same id and credential after every restart (10 restarts).
- **Vault after restart: `locked`** (hub `bridges.vault_status`). On Linux the unlocked vault keyring lives in the kernel user keyring `@u` (`src/bridge/keystore_linux.odin:3-10`), which does not survive a new container. Only the identity and epoch floor are files.
- **Device unseal of a locked remote bridge** (what an approved browser does: `GET /bridges/<id>/public-key`, `deliverKeyringToBridge`, `POST /bridges/<id>/unseal`): **285, 288, 273, 383 ms**, then `unlocked`.

### 4. Agents through the remote bridge

| Check | Result |
|---|---|
| Hub provider discovery on the remote bridge | Claude Code `2.1.353` **present, enabled**; `acp_runtime_supported: true` |
| `claude -p "Reply with exactly: ok" --model claude-sonnet-5-5` in the box with the subscription token | **`ok`** |
| **PTY agent** (`claude-sonnet-5-5`) launched by the hub | First attempts stalled at `starting` (Claude Code first-run screens). After merging onboarding and trust keys into `~/.claude.json` on every boot: **running/ready at +6 s**, then a turn (active → idle) |
| **ACP agent** | `acp_unavailable (missing)` until the bridge-managed adapter was installed (`POST /bridges/<id>/providers/claude/acp-adapter {"action":"install"}`, `claude-agent-acp` 0.108.0). Then a reconfiguration to `runtime_transport: acp` reached **running/ready at +6.5 s** and ran a turn |
| Second agent (ACP) | running/ready at +9 s |
| **MCP device read** | **Not run.** The test hub was started without `--mcp-oauth-key-file`, so MCP OAuth grants are unavailable on it, and the existing acceptance harness (`tests/helpers/nativeMcpAcceptance.ts`) builds its own hub. The remote bridge did open its keyring for agent work and sealed pane captures after unseal, which is the path `bridge_mcp_transform` uses (`src/bridge/mcp_transform.odin:10-30`). A real MCP device read stays open for **C7** acceptance |

### 5. Memory (`standard-1`, 4 GiB)

| Load | Total RSS in box | MemAvailable |
|---|---|---|
| Bridge idle | ~35 MB | 4.04 GB |
| 1 Claude PTY agent | ~170 MB | 3.92 GB |
| 2 Claude ACP agents | **~606 MB** (Claude Code ~170 MB + `claude-agent-acp` ~100–120 MB each) | 3.75 GB |

`standard-1` has room for roughly 8 concurrent agents; `basic` (1 GiB) would hold about 2.

### 6. Cost

- Cloudflare dashboard (Billing → Billable usage, 2026-12-21): **$0.00** usage cost. The spike stayed inside the Workers Paid included allowance.
- Estimated use: about 1.5–2 container-hours on `standard-1`, so roughly 7 GiB-h of memory (25 included) and roughly 14 GB-h of disk (200 included). CPU was mostly idle.
- At list price that is about $0.10, consistent with the plan's ~$0.056 per active hour (`art_18f342ae647927db`).
- Spend guard: a $10 budget alert was created ("Usage alert 10 USD (cloud bridge spike)").

## Changes for C1–C10

| # | Change | Task |
|---|---|---|
| 1 | **Unlock without a device online after restart.** Either (a) a file-keystore build (`HAM_KEYSTORE_FILE`) whose keyring rides in the encrypted state, or (b) a standing epoch wrap to the remote bridge's identity key, delivered by devices on rotation (like MCP hosted wraps, `docs/mcp-hosted-vault.md`). **Recommend (b)**: it follows rotation and revocation and keeps the key out of Cloudflare at rest. (a) is acceptable for a first cut. Now mandatory because REQ-CLD-9 decrypts the Claude credential at launch | C3 (and C2 for storage) |
| 2 | Bootstrap provider homes on **every** boot: merge Claude onboarding and trust keys, as `scripts/local-runtime/provider-home.mjs` does | C3 |
| 3 | Entrypoint must trap SIGTERM, drain the bridge and save state; budget ~2.5 s. Cloudflare rollouts restart containers | C2/C3 |
| 4 | Keep-alive: override `onActivityExpired`; the hub's idle decision triggers `stop()` | C2, C5 |
| 5 | Never `storage.deleteAll()` on a live Container DO; delete our own keys only | C2 |
| 6 | Pre-install or auto-install the Claude ACP adapter at image build (the bridge's pinned `claude-agent-acp`), so the first ACP launch is not `acp_unavailable` | C3 |
| 7 | The bridge passes every non-`HEIMDALL_`/`HAM_`/`NINJY_` env var to agents (`src/bridge/agent_env.odin`), so bootstrap secrets must use the `HEIMDALL_` prefix (the spike's `SPIKE_TOKEN` was agent-visible) | C2/C3 |
| 8 | Profile the ~15 s bridge startup; target under 8 s ready for MCP wakes | C3 |
| 9 | MCP device read through a remote bridge must be part of C7 acceptance (not covered here) | C7 |
| 10 | Wrangler plus podman needs a shim (strip `--provenance`/`--load`), and the image must be referenced by its pushed registry tag (local podman digest ≠ pushed digest). Prefer a docker/buildx builder in CI | C2 (deploy) |

## Tooling findings and dead ends

- A stray `~/.wrangler` directory (created by wrangler 4.176.0 via `npx`) makes 4.176.1 use the legacy config directory and report "not logged in". Removing the stray directory fixes it.
- `wrangler containers list` printed "No API token found" until that fix. `whoami` alone does not prove the containers API works.
- The quick tunnel resolved on public DNS (1.1.1.1/8.8.8.8) before the Mac's resolver, so `curl` from the Mac failed with exit 6 for a few minutes. Cloudflare containers resolved it immediately.
- Seed approval needs `HEIMDALL_LOCAL_UI_ORIGIN` (otherwise `csrf_rejected`). A hub restart drops pending pairing codes.
- `scripts/local-runtime/bridge-chain.mjs` fails against current hubs (`task_prose_unsealed`). Agents were launched with `POST /api/v1/agent-instances` instead.
- Decrypting `/pane` captures with the seed approver keyring failed (`bad decrypt`). This was not root-caused (out of scope); the agent state came from hub `agent_instances` and in-box diagnostics instead.

## Teardown

Teardown record (2026-12-21, about 14:12 UTC):

- Every spike DO was destroyed and wiped (`destroy` + `wipe`, which also deletes the stored provider token), then `wrangler delete --name ham-c0-spike`. The Worker URL now returns 404.
- The container application `ham-c0-spike-remotebridge` was deleted (`wrangler containers delete`), and `wrangler containers list` prints "No containers found".
- All 9 pushed images were deleted, and `wrangler containers images list` is empty.
- The quick tunnel session was killed. The test hub `c0` was stopped and its state directory removed. Local spike secrets (`~/c0-secrets`), the secure-form script, downloads and helpers were deleted, and local podman images were removed.
- **Kept on purpose:** the Workers Paid subscription (the user's) and the $10 budget alert ("Usage alert 10 USD (cloud bridge spike)"), which is useful for C1–C10. The user can delete the alert under Billing → Billable usage → Budget alerts.
- **The user's Claude token** from `claude setup-token` is no longer stored anywhere we control, but it stays valid at Anthropic until the user revokes it.

