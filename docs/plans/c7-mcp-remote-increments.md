# C7 delivery plan: MCP device jobs local-first, then the remote bridge with start on demand

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f38ae8dfd9b30e` · C7a `task_18f34472022d7ce3` (C7 narrowed) · C7b `task_18f38ae9002e3e5b` · REQ-CLD-7 (the user moved it into this milestone, 2026-12-22) · reviewed increments, each verified by Spec Reviewer (Fable).*

## 1. What C7 delivers
- An MCP device-mode job (vault decrypt/seal for a cloud agent's tool call) goes to the owner's **own (local) bridge when it is online**. If not, it goes to the owner's **remote bridge**. A sleeping remote bridge is **started on demand**.
- A request that cannot be served gets `decryption_unavailable` **with a hint**. That covers a remote bridge that is disabled, needs re-enrolment, is not configured, is still starting, or failed to start.
- **Unchanged:** result verification (`mcp_bridge_result`, `mcp_verify_reply`, `control_result_ok`, `control_sealed_ok`), the hosted path (`view.mode == "hosted"`; C8 stays deferred), and the bridge side (`src/bridge/mcp_transform.odin`).
- **Not in C7:**
  - the real read through a Cloudflare bridge (**C7.2**);
  - the bridge unlocking at boot (**C3**);
  - start-and-wait for task leases (**C4**, which reuses C7a's helper).

## 2. Facts from the code
- **Selection today:** `app/mcp_bridge.odin:15-60` `mcp_bridge_transform` takes the **first** bridge from `list_bridges` that is all of:
  - Online, not plan-disabled and not pending;
  - advertising `mcp_transform_v1`;
  - holding a live registry generation and an unseal identity;
  - approved in the job's directory snapshot with a bridge kind (since C11.3 this includes `remote_bridge`).

  It tries **one candidate only**. There is no local-first preference.
- **Budget:** the device window is 4 s (bundle jobs up to 20 s); hard request caps are 29/30 s (`mcp_worker_handlers.odin:92-116`, `mcp_control_handlers.odin:405`). The bridge wait is 1.5 s or the job deadline.
- **A cold remote start takes 22.7–27.9 s** (C0). Waiting inside one request therefore rarely fits. The design must not block the request thread for the Worker call: `worker_start` runs up to 60 s with retries.
- **Errors:** the error text is the hint carrier, `"<code>: <explanation>"`, as in `MCP_BUNDLE_BUSY`. The text must not mention "pairing" (`mcp_control_handlers_test.odin:275`).
- **Lifecycle:** `sleeping→starting→connected` transitions exist. `sync_with_liveness` moves `starting→connected` on hello. **Nothing moves a stuck `starting` back, and nothing calls `worker_start` yet.**
- **No wait-for-hello mechanism exists.** The job needs "live registry generation + unseal identity" (set after the hello commit, `bridge_handlers.odin:1957`), so the wait polls that, in the existing 20 ms style.

## 3. Design
1. **Shared start helper (C7a)**, `remote_bridge.ensure_started(svc, owner, worker) -> Start_Status`, also for C4:
   - **States:**
     - `disabled`, `needs_reenroll`, or no record → `.Unavailable(reason)`;
     - `draining` → `.Draining`;
     - `connected` → `.Ready`;
     - `sleeping` → transition to `starting` (compare-and-set, actor hub, reason `start_on_demand`) and kick the Worker start, → `.Starting`;
     - `starting` → `.Starting` (no second kick).
   - **Async start:** the Worker call runs on a background thread, **at most one in flight per owner** (a mutex-guarded set). On a Worker error it moves `starting → sleeping` with `last_error` (audited), and the next request sees the error and may retry.
   - **A Worker that is not configured** is `.Unavailable("remote bridges are not configured")`. Nothing transitions.
   - **Start deadline:** a record in `starting` for longer than `REMOTE_START_TIMEOUT` (120 s) with no live connection is moved to `sleeping` with `last_error = start_timeout` by `reconcile_all` (reaper sweep). It is never stuck.
2. **Routing (C7b)** in `mcp_bridge_transform`:
   - **Candidate order:** eligible **local** bridges first (`bridges.kind = local`), then the remote one. The first eligible candidate is still the only one tried, so verification is unchanged.
   - **No eligible bridge and the owner has a remote bridge:** call `ensure_started`.
     - `.Starting`: wait (20 ms polls) for the remote bridge to become eligible, for at most the job's remaining deadline. If it gets there, dispatch as usual; if not, return `decryption_unavailable: your cloud bridge is starting; retry in about 30 seconds`.
     - `.Unavailable`, `.Draining` or a start error give their own hint, for example `decryption_unavailable: your cloud bridge is turned off; turn it on in Settings`, `…: your cloud bridge must be set up again in Settings`, `…: your cloud bridge could not start (<reason>); retry shortly`.
   - **No remote bridge and no local one online:** today's behaviour (the browser/other-device fallback and the existing `decryption_unavailable`) is unchanged.
   - The device-hint fallback (`publish_mcp_worker_hint`) still runs after a bridge failure, as today.

## 4. Increments
| # | Task | Scope (files) | Tests (named) | Out of scope · stop |
|---|---|---|---|---|
| **a** | **C7a Remote bridge start on demand (shared helper)** (C7 narrowed) | `service/remote_bridge/start.odin`: `ensure_started`, the per-owner in-flight set, the background Worker start, failure → `sleeping` + `last_error`; `reconcile_all` applies the start deadline; `app` wiring (graph Worker client, thread lifetime) | `sleeping record starts once and moves to starting (audited)` · `concurrent calls kick one Worker start` · `worker error moves back to sleeping with last_error` · `worker not configured is unavailable without a transition` · `disabled / needs_reenroll / no record are unavailable with their reason` · `draining reports draining` · `connected is ready` · `starting past the deadline without a connection goes back to sleeping` · `start is not re-kicked while starting` (fake Worker via the C1.2 send seam) | Routing (C7b). Stop and ask if a background thread per start is not acceptable in the hub's thread model (the alternative is a reaper-driven start). |
| **b** | **C7b MCP routing: local first, then remote with start on demand** | `app/mcp_bridge.odin` (candidate order, `ensure_started`, bounded wait, hints); tests at app/transport level calling the **real** `mcp_bridge_transform` with fake bridges in the registry | `own bridge online → own bridge (even if the remote is connected)` · `own offline, remote connected → remote` · `remote sleeping → started once; becomes eligible within the window → dispatched` · `remote does not connect in the window → decryption_unavailable 'starting; retry' within the request budget` · `disabled / needs_reenroll / not configured / start failed → decryption_unavailable with its hint` · `no remote bridge and no local → today's error unchanged` · `hosted mode unchanged` · `verification unchanged: a tampered remote reply is refused` (existing fixture) · `hint texts never mention pairing` | The real Cloudflare read (C7.2). Stop and ask if eligibility of a just-started remote bridge needs C3's unlock signal (then C7b waits for it and C3 provides it). |

**Dependencies:** C7a → C7b. C7.2 and C10 depend on C7b; C4 reuses C7a.

## 5. Risks
- **Cold start vs MCP budget.** The first call usually gets a retryable `starting` answer. The next call after about 30 s is served. This is accepted by C7's brief ("a clear retryable error"). C5/C6 may later warm the bridge.
- **Two writers of `starting`** (C7a now, C4 later): both go through `ensure_started`, and the per-owner in-flight set makes the start idempotent.
- **Hub thread use:** the starts are bounded, one per owner at most.
