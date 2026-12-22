# C1 delivery plan: the hub's remote bridge, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · task C1 (`task_18f34470b737bac5`) · REQ-CLD-1/2, P-cloud3 G8 and §4.3–§4.4 · same approach as the C11 plan (user, 2026-12-22): each increment is verified by Spec Reviewer (Fable).*

## 1. What C1 delivers
- A per-user **remote bridge record**: `disabled | sleeping | starting | connected | draining | needs_reenroll`. Every transition goes through one state machine and is **audited**.
- `bridges.kind = local | remote`, so a remote bridge's `bridges` row is told apart from a local one.
- An authenticated **Worker client**: the hub-only secret comes from config, with timeouts and retries. The client can call **only** `start`, `stop`, `status` and `destroy` (P-cloud3 §4.1 item 6).
- **Placement:** a *sleeping* remote bridge passes eligibility using its **recorded** provider/model catalogue, or the **image-pinned** one (Claude only) before any discovery. The live catalogue is re-checked when it connects.
- `needs_reenroll` raises a user notice and blocks the tasks placed on that bridge.
- **Not in C1:**
  - actually starting a bridge for a lease and waiting for it (**C4**);
  - idle drain, limits and the kill switch (**C5**);
  - the Settings UI (**C6**);
  - the Worker itself (**C2**).

## 2. Design facts from the code (they shape the increments)
- **Liveness is not lifecycle.** `bridges.status` is liveness and is overwritten on every hello or heartbeat (`088_bridge_enrollment_pending.sql` precedent). The remote state therefore lives in its **own table**, never in `Bridge_Status`.
- **The catalogue survives offline.** It is in `bridge_provider_status`, `bridge_provider_models` and the related tables, and those rows persist while the bridge is offline. For a sleeping bridge, only the status gates block placement: `bridge_eligible` steps `offline` and `no_live_connection` (`service/placement/eligibility.odin:27`), and `placement_problem` `bridge_offline` (`taskv2/placement_failures.odin:33`).
- **HTTP.** All outbound HTTP goes through `src/lib/httpc`, which has no built-in retries. Tests inject the send proc, as in `bridge_log/log_push.odin:28` and `billing/billing_service.odin:39`.
- **Secrets.** They follow the `HEIMDALL_<NAME>` / `HEIMDALL_<NAME>_FILE` convention (`main.odin:518`) and are never logged.

## 3. Increments

| # | Task | Scope (files) | Out of scope | Verified by (tests) |
|---|---|---|---|---|
| **1** | **C1.1 Record and state machine** (`task_18f34470b737bac5`, narrowed) | Migration 395: `remote_bridges` (one row per user: `bridge_id`, `state` CHECK, `state_version` for CAS, `last_error`, `updated_at`) and `remote_bridge_transitions` (audit: `from`, `to`, `reason`, `actor_kind`, `actor_id`, `at`). Migration 396: `bridges.kind` (`local` default, CHECK `local\|remote`). Domain, iface and sqlite repo. `service/remote_bridge`: an allowed-transitions table, `transition(owner, to, reason, actor)` with a compare-and-set on `state_version` that writes the audit row in the same transaction, and `resource_changed` publish | Any wiring into connect, placement or HTTP | Every allowed transition succeeds and writes exactly one audit row. A disallowed one is refused and writes nothing. A stale `state_version` is refused. `local` is the default kind, and existing bridge repo tests pass |
| 2 | **C1.2 Worker client** (`task_18f3822c552ae0db`) | `service/remote_bridge/worker_client.odin` over `httpc`. `Remote_Worker_Op` is an enum of exactly start, stop, status and destroy, so no other path can be built. Bearer hub key and per-op timeouts. Retries 5xx and timeouts (bounded attempts with backoff); 4xx is permanent. `may_have_sent` is respected: `start` is idempotent by design. Config: `--remote-worker-url` / `HEIMDALL_REMOTE_WORKER_URL` and `HEIMDALL_REMOTE_WORKER_KEY(_FILE)`, never logged | Starting a bridge for placement (C4) | A scripted fake send covers: auth header, URL and op; retry on 503 and timeout; no retry on 4xx; the attempt cap; timeouts; secret absent from errors and logs; a missing config means the client is disabled with a clear error |
| 3 | **C1.3 Lifecycle wiring** (`task_18f3822c775c37f2`) | The enrolment of a `remote_bridge` vault device sets `bridges.kind = remote` and the record to `sleeping` (C11.3 path). Bridge hello moves `starting/sleeping → connected` and disconnect moves `connected/draining → sleeping`, as audited system transitions. `disable(owner)` revokes the vault device, retires the bridge and moves to `disabled`. The C11.4 follow-up: `GET /api/v1/bridge/self/vault-wrap` also refuses when the record is not active | Idle stop (C5), UI (C6) | HTTP enrolment of a remote bridge produces kind `remote` and state `sleeping`. Connect and disconnect transitions are audited. Disable revokes, deletes the hub half and refuses unlock. A local bridge's hello and disconnect paths are unchanged |
| 4 | **C1.4 Placement and needs_reenroll** (`task_18f3822c9d2bc89b`) | `bridge_eligible` and `placement_problem`: a remote bridge in `sleeping` or `starting` (not `needs_reenroll` or `disabled`) is **placeable** while offline, using its recorded catalogue. At remote enrolment the hub seeds the **image-pinned** catalogue (Claude only, from a manifest constant) when no discovery exists. The next connect's discovery re-checks it. `needs_reenroll`: a new placement reason `remote_needs_reenroll`, a placement attention card (*Set up again*), and tasks on that bridge blocked with that reason. Lease grant still refuses an offline bridge: starting it for the lease is C4 | Start-and-wait for leases (C4), Settings UI (C6) | A sleeping remote bridge passes `bridge_eligible` and `placement_problem` with the recorded catalogue, and with the seeded catalogue before any discovery. A disabled or `needs_reenroll` one does not. After a connect whose discovery drops a model, placement re-checks and refuses it. `needs_reenroll` produces the card and the block. The full local-bridge placement suites are unchanged |

**Dependencies:** 1 → 2 → 3 → 4. C7 depends on **C1.4**: it needs a placeable remote bridge and the Worker client. C4 and C5 depend on C1.4.

## 4. Review and approval
- C1.2–C1.4 are reviewed by Spec Reviewer (Fable). C1.1 keeps its existing reviewers (you and Spec Reviewer).
- Each submission names its commits and the exact commands and results.
- If an increment shows the design is unsound, for example liveness and lifecycle cannot be kept apart, I stop and ask you.

## 5. Risks
- **Placement touches many callers** (§2 of the code map lists them). C1.4 changes only the eligibility predicate for `kind = remote` and adds a reason. Local-bridge suites are the guard.
- **Two sources of truth for "online"** (the stored status and the registry). C1.3 drives `connected` only from the same hello and disconnect hooks that set liveness, so they cannot drift.
