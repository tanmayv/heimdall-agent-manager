# C7 delivery plan: MCP device jobs local-first, then the remote bridge with start on demand

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 2** · plan task `task_18f38ae8dfd9b30e` · C7a `task_18f34472022d7ce3` (C7 narrowed) · C7b `task_18f38ae9002e3e5b` · REQ-CLD-7 · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 2** answers round 1:
- no wait inside the transform, so the browser fallback keeps its full window (§3.2);
- a defined path and precedence for hints (§3.3);
- a "connected but not ready" answer;
- a start deadline longer than any Worker call, with compare-and-set (CAS) failure transitions;
- a failed-start backoff with its own hint;
- a start that races disable or re-enrolment;
- a fixed set of hint phrases;
- restart and shutdown rules;
- the real-read acceptance item moved to C7.2.

## 1. What C7 delivers
- An MCP device-mode job (vault decrypt/seal for an agent's tool call) goes to the owner's **own (local) bridge when it is online**, else to the owner's **remote bridge** when it can transform. A sleeping remote bridge is **started on demand**.
- When nothing can serve the job, the client gets `decryption_unavailable` **with a hint**.
- **Unchanged:** result verification (`mcp_bridge_result`, `mcp_verify_reply`, `control_result_ok`, `control_sealed_ok`), the hosted path (`view.mode == "hosted"`; C8 stays deferred), the bridge side, the browser and other-device fallback with its full window, and the `cancelled` / 401 answers.
- **Not in C7:**
  - **the real MCP device read through a Cloudflare remote bridge.** This was recorded as part of C7's acceptance in `docs/spikes/cloud-c0/README.md:107,144` (since removed from the tree; see git history at `0b3302289`) (C0 requirements rev 2). It now belongs to **C7.2**, which depends on C7b, C2.4 and C3.
  - the bridge's unlock at boot (C3);
  - start-and-wait for task leases (C4, which reuses C7a).

## 2. Facts from the code
- **Selection:** `app/mcp_bridge.odin:15-60` `mcp_bridge_transform` tries the first eligible bridge from `list_bridges`, with **one candidate only** and no local-first order. Eligible means:
  - Online, not plan-disabled and not pending;
  - advertising `mcp_transform_v1`;
  - with a live generation and an unseal identity;
  - approved in the job's directory snapshot with a bridge kind, `remote_bridge` included.

  Its bridge wait is 1.5 s, leaving "the rest for an unlocked browser" (:50-51, :59).
- **Fallback:** `mcp_worker_handlers.odin:92-124` `mcp_device_transform` gives a 4 s device window (bundles up to 20 s). After a bridge failure it publishes `mcp_worker_hint` and polls for a browser or other-device result until `job.deadline_ms`. It then returns the bare `{error = "decryption_unavailable"}` (:111).
- **Signature:** `bridge_transform :: proc(ctx, job) -> (string, bool)` (`mcp_control_handlers.odin:42`), with no hint channel. `cancelled` and the 401 path are at `mcp_control_handlers.odin:400-403`.
- **Timing:** a cold remote start takes 22.7–27.9 s. One `worker_start` can run 3 × 60 s plus backoff, about **181.5 s** (`worker_client.odin:55-63, 239-275`).
- **Lifecycle:** `sleeping→starting→connected` exist. `transition()` writes `last_error` on every move, so any transition clears it unless one is passed. `updated_at` is set on every transition. Nothing calls `worker_start` yet. `disable()` calls `worker_destroy` and then moves the record to `disabled`.

## 3. Design

### 3.1 Shared start helper (C7a): `ensure_started(svc, owner, worker, now) -> Start_Status`
| Record | Result | Side effect |
|---|---|---|
| none, `disabled` | `.Off` | none |
| `needs_reenroll` | `.Reenroll` | none |
| Worker not configured | `.Not_Configured` | none |
| `draining` | `.Draining` | none |
| `connected` | `.Ready` | none |
| `starting` | `.Starting` | none (no second kick) |
| `sleeping` with `last_error` and `now - updated_at < START_BACKOFF` (60 s) | `.Start_Failed(kind)` | none (no kick) |
| `sleeping` otherwise | `.Starting` | CAS `sleeping→starting` (actor hub, reason `start_on_demand`, clears `last_error`), then **kick** |

- **The kick** runs `worker_start` on a background thread, at most **one per owner** (a mutex-guarded in-flight set, holding the `state_version` the kick wrote).
- **When the start thread finishes:**
  - **Worker error:** CAS `starting→sleeping` **against the version its own kick wrote**, with `last_error` set to a fixed kind (`unavailable` | `refused` | `rejected`). If the record moved meanwhile (hello, reaper, disable), it does nothing.
  - **Success:** read the record.
    - If it is no longer this start's (`disabled`, or `needs_reenroll`, or the version moved to a state other than `starting`/`connected`), **undo the start**: `worker_destroy` when disabled, `worker_stop` when needing re-enrolment.
    - Otherwise nothing: the hello moves the record to `connected`, and that transition clears `last_error`.
- **Start deadline:** `reconcile_all` moves `starting` to `sleeping` (`last_error = start_timeout`, CAS) when **no start is in flight for the owner** and `now - updated_at > REMOTE_START_TIMEOUT` (**240 s**, longer than the 181.5 s worst-case Worker call) with no live connection. Age is `updated_at`, which is the time of the move to `starting`, since nothing else updates a `starting` record.
- **Hub shutdown / restart:** start threads are not awaited at shutdown. After a restart the in-flight set is empty, so a record left `starting` is moved back by `reconcile_all` once 240 s have passed (or earlier by `sync_with_liveness` if the bridge connects). Nothing is lost: the Worker start is idempotent.

### 3.2 Routing (C7b): no waiting in the transform
`mcp_bridge_transform`:
1. **Order:** eligible **local** bridges first (`bridges.kind = local`), then the remote one. The first eligible candidate is the only one tried, with verification unchanged.
2. **No eligible bridge, and the owner has a remote bridge:** call `ensure_started`, record a hint (§3.3), and **return at once as failed**. There is no wait. `mcp_device_transform` then runs today's browser/other-device fallback with its **full window**.
3. **A connected remote bridge that is not eligible** (`.Ready` but no unseal identity, no `mcp_transform_v1`, or not approved in the job's snapshot) gets the hint **not_ready**, with no wait. C3 makes a booted bridge eligible: it unlocks, gets its identity and advertises the feature.
4. **No remote bridge and no local one:** today's behaviour, with no hint.

> **Amended by P-cloud4 M0 (REQ-CLD-20, 2026-12-23).** The transform still never waits. After it returns a hint, `mcp_device_transform` keeps the browser's window and also asks `mcp_bridge_wait` every 250 ms whether a bridge is eligible.
> - **Still starting or not ready:** it keeps waiting until 24 s into the request.
> - **Eligible:** it sends a **fresh** job (new request id, generation, deadline and digest) through the transform.
> - **Start failed, a hold, or turned off:** it stops waiting.
> - **Not eligible by 24 s:** it answers with the hint, now "your cloud bridge is starting; retry in a few seconds".

> **Amended by REQ-NMU-4 (incident U2, 2026-12-28).** Rule 1's single candidate is per job, not per request.
> - **The owner's own bridge was sent the job and did not answer in time, and a remote record exists:** the transform calls `ensure_started` and returns its hint, as in rule 2. Admission comes first, so a `user_stop` hold is refused and nothing wakes. The wait above then sends a **fresh** job. The failed job is never re-sent.
> - **Each request keeps a bounded record of the bridges it sent a job to** (`mcp.Bridge_Route`, at most 8). The transform and `mcp_bridge_wait` skip those bridges, so the fresh job goes to the cloud bridge. Each bridge gets at most one job per request.
> - **A slow own bridge that hands over to a registered browser at 1.5 s has not failed:** nothing falls through.
> - **New work for a connected cloud bridge also needs admission** (shared rules §3). A held bridge is not eligible.
> - **A connected cloud bridge that has reported its features but lacks the job's feature** (`mcp_recall_v1` for recall, `mcp_transform_v1` otherwise): the hint is "your cloud bridge needs an update before it can do this", and the job stops waiting. A bridge with no features reported yet still gets rule 3's not_ready wait.
> - **Every device job logs one line:** `mcp device_job route=local|remote|none|early reason=<fixed> start=<status|error|-> bridge=<id|-> tried=<n>`. It, the late-reply drop and the cloud bridge start/wait check failures go through `mcp.diag_line` (`src/hub/service/mcp/diag_log.odin`): the standalone hub has Odin's no-op logger, so they are written to stderr (the journal) with a journald priority prefix, like `db_slow_request`, one write per line. The route line is info, one per device read, so its volume follows MCP request volume. The late-reply warning can be triggered by any online bridge before a signature check, so it is limited to 20 lines a minute for the whole hub; the next line after a full window is preceded by `mcp: late bridge reply lines suppressed count=<n>`.
>
> The signed deadline bound (5 s) and the 30 s request cap are unchanged.

### 3.3 Hints: path, precedence, fixed phrases
- **Path:** `bridge_transform` becomes `proc(ctx, job) -> (result: string, ok: bool, hint: string)`. `mcp_device_transform` keeps the hint. It returns `decryption_unavailable: <phrase>` **only after the device fallback also failed**. A hint never replaces `cancelled`, `result_too_large` or the 401 path (`mcp_control_handlers.odin:400-403`). Without a hint, the bare `decryption_unavailable` is unchanged.
- **Phrases** (fixed; never `last_error` text, never "pairing"):

| Hint | Text after `decryption_unavailable: ` |
|---|---|
| `starting` | `your cloud bridge is starting; retry in about 30 seconds` |
| `not_ready` | `your cloud bridge is connected but not ready to decrypt yet; retry shortly` |
| `draining` | `your cloud bridge is stopping; retry in about a minute` |
| `off` | `your cloud bridge is turned off; turn it on in Settings` |
| `reenroll` | `your cloud bridge must be set up again in Settings` |
| `not_configured` | `cloud bridges are not available on this hub` |
| `start_failed` | `your cloud bridge could not start; retry in a minute` (the same phrase for every kind) |

- **Files in scope (C7b):** `app/mcp_bridge.odin`, `app/mcp_delegation.odin` (wiring), `transport/http/mcp_worker_handlers.odin` (`mcp_device_transform`), `transport/http/mcp_control_handlers.odin` (the field type), and the test fakes using `bridge_transform` (`mcp_control_handlers_test.odin`, `app/mcp_chain_messages_test.odin`, `app/mcp_chain_update_test.odin`).

## 4. Increments
| # | Task | Scope (files) | Tests (named) | Out of scope · stop |
|---|---|---|---|---|
| **a** | **C7a Remote bridge start on demand** (C7 narrowed) | `service/remote_bridge/start.odin` (`ensure_started`, in-flight set, kick thread, CAS outcomes, undo on a lost race); `lifecycle.odin` (`reconcile_all` deadline skipping in-flight owners); app wiring (graph Worker client) | `sleeping record starts once and moves to starting (audited)` · `concurrent calls kick one Worker start` · `starting is not re-kicked` · `worker error moves back to sleeping with a fixed last_error kind` · `a recent failure returns start_failed without a kick; after the backoff it kicks again` · `a successful start then hello clears last_error` · `not configured / disabled / needs_reenroll / no record / draining / connected give their status without a transition` · `a late Worker failure after the deadline does not touch a newer starting record` · `a start that succeeds after disable destroys the container; after needs_reenroll it stops it` · `reconcile moves starting older than 240 s back to sleeping only when no start is in flight` · `after a restart (empty in-flight set) a stale starting is moved back by reconcile` | Routing (C7b). Stop and ask if a background thread per start is not acceptable in the hub's thread model. |
| **b** | **C7b MCP routing and hints** | Files in §3.3 | `own bridge online → own bridge (even if the remote is connected)` · `own offline, remote eligible → remote` · `remote sleeping, browser answers within the window → served, start kicked once` · `remote sleeping, no browser → decryption_unavailable 'starting' within the window` · `remote connected but not eligible → 'not_ready'` · `off / reenroll / not_configured / draining / start_failed → their fixed phrase` · `cancelled and 401 unchanged with a hint pending` · `no remote and no local → bare decryption_unavailable` · `hosted mode unchanged` · `tampered remote reply refused (verification unchanged)` · `no hint mentions pairing or internal error text` | The real Cloudflare read (C7.2). Stop and ask if a remote bridge's eligibility needs a signal C3 does not plan to give. |

**Dependencies:** C7a → C7b. C7.2 and C10 depend on C7b; C4 reuses C7a.

## 5. Risks
- **The first call while the bridge sleeps** is served only by an unlocked browser; otherwise it is retryable after about 30 s. C5/C6 may warm the bridge later.
- **Start threads:** at most one per owner, each bounded (about 181.5 s). Their outcomes are CAS-guarded, so a late result cannot overwrite newer state.
