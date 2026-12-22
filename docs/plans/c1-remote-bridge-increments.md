# C1 delivery plan: the hub's remote bridge, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 2** (Spec Reviewer round 1) · task C1 · REQ-CLD-1/2, P-cloud3 G8 and §4.3–§4.4 · each increment is verified by Spec Reviewer (Fable), following the user's approach (2026-12-22).*

**rev 2 changes:**
- Sleeping-remote eligibility is **opt-in**. The shared predicate stays strict.
- Until C4, a defined interim **waiting reason**.
- A **startup reconcile** and a stale-disconnect guard, so lifecycle cannot drift from liveness.
- The full **transition table** with triggers and first users.
- **needs_reenroll** entry and exit, and the **active** set for vault-wrap.
- **disable** calls the Worker.
- The §4.4 owner map, `draining` placement, and per-increment stop conditions.

## 1. What C1 delivers
- **Per-user record.** One remote-bridge record per user: `disabled | sleeping | starting | connected | draining | needs_reenroll`. Every transition goes through one state machine and is **audited**.
- **Bridge kind.** `bridges.kind = local | remote`.
- **Worker client.** It calls the Worker's `start`, `stop`, `status` and `destroy` **only**.
- **Configuration-time acceptance.** A *sleeping* remote bridge is accepted where a user or the hub **chooses** a bridge (fleet, task pin, coordinator), using its recorded or image-pinned catalogue.
- **Dispatch.** While the bridge sleeps, dispatch reports a clear waiting reason and does nothing else. C4 makes dispatch start it.
- **needs_reenroll.** Entered and left by defined events, with a user notice and blocked tasks.

**Not in C1:**
- starting the bridge for a lease and waiting for it (**C4**);
- idle drain, limits and the kill switch (**C5**);
- the Settings UI and its cards' wording (**C6**);
- the Worker itself (**C2**).

## 2. Code facts this plan relies on
- **Liveness is not lifecycle.** `bridges.status` is liveness (migration 088's precedent). It goes offline only through `delivery.on_bridge_offline` (`service/delivery/offline.odin:86`), and the stored value survives a hub restart (`taskv2/lease.odin:1267-1270`).
- **`bridge_eligible` means "can take an RPC now"** (`service/placement/eligibility.odin:27`). Its callers:
  - placement: `placement/placement.odin:90` (`candidates`);
  - agent launch: `agent/agent_service.odin:440, 532`, `agent/start_begin.odin:177`;
  - reconfiguration: `agent/instance_reconfiguration.odin:233, 327, 913`;
  - bots: `transport/http/bot_handlers.odin:128-129`, `service/bots/channel_vault_authority.odin:29, 62`, `whatsapp_restart_options.odin:50`;
  - `providergroup/service.odin:493`.
- **`placement_problem` is shared** (`taskv2/placement_failures.odin:33`) by the placement snapshot (diagnosis) and the matcher (dispatch). The matcher's new-instance path is at `matcher.odin:669`. The grant refuses an offline bridge at `lease.odin:182`.
- **The catalogue rows survive offline** (`bridge_provider_status`, `bridge_provider_models`).
- **Writes.** Production never BEGINs on the shared connection, so a C1 write is one statement, with triggers for guard and audit.

## 3. Transitions (C1.1 tables; who triggers each, and who first uses it)

| From → To | Triggered by | First used in |
|---|---|---|
| (none) → `disabled` | row creation, lazily on the first read (`ensure`) | C1.1 |
| `disabled` → `sleeping` | remote enrolment commits (sets `bridge_id`) | C1.3 |
| `sleeping` → `starting` | the hub asks the Worker to start | **C4** (C1.2 client) |
| `sleeping` → `connected` | bridge hello without our start (for example a Worker rollout restart) | C1.3 |
| `starting` → `connected` | bridge hello | C1.3 |
| `starting` → `sleeping` | start failed or timed out | **C4** |
| `connected` → `draining` | idle decision or Stop now | **C5** |
| `connected` → `sleeping` | disconnect, or the startup reconcile finds no live connection | C1.3 |
| `draining` → `sleeping` | stopped, disconnected, or reconcile | C1.3 (disconnect/reconcile), C5 |
| `draining` → `connected` | new work before the stop completes | **C5** |
| `starting` → `sleeping` (reconcile) | startup reconcile: no live connection | C1.3 |
| any active → `needs_reenroll` | see §4 | C1.3, C4/C5 |
| `needs_reenroll` → `sleeping` | re-enrolment commits | C1.3 |
| any → `disabled` | the user disables it | C1.3 |

- **"sleeping" means the hub has no connection**, not that the container stopped. A network drop leaves the container running; the Worker status (read in C4/C5) owns that.
- **`bridge_id` on re-enrolment:** re-enrolment is an **attach to the same `bridge_id`** (the existing device-grant `target_bridge_id` path). The record keeps one `bridge_id`. Tasks blocked on it resume when the record returns to `sleeping`, because placement reconciles on the transition.

## 4. needs_reenroll: entry and exit
| Detection (P-cloud3 §4.3) | Moves to `needs_reenroll` | Owner |
|---|---|---|
| A remote bridge's refresh presents a **revoked token family** | the hub, in the refresh handler | **C1.3** |
| The bridge's state **fails to decrypt** (it reports this at boot) | the hub, on the bridge's report | **C3** (bridge side) + C1.3 (hub endpoint exists) |
| The Worker `status` says **state_lost** | the hub, on reading status | **C4** (start path) / **C5** (monitoring) |

**Exit:** the user re-enables from the browser (C6), which runs the C11.5 pairing as an attach to the same `bridge_id`. The commit moves the record `needs_reenroll → sleeping`, and blocked tasks resume through the placement reconcile.

## 5. Increments

### C1.1: record and state machine (`task_18f34470b737bac5`, in review)
- **Scope:**
  - migration 395, as one file: `remote_bridges`, `remote_bridge_transitions`, and `remote_bridge_allowed_transitions` with guard and audit triggers, plus `bridges.kind`;
  - domain, iface and sqlite repo;
  - `service/remote_bridge` with `ALLOWED_TRANSITIONS` (§3), kept equal to the SQL table by a test;
  - wiring into App_Graph.
- **Out of scope:** any caller.
- **Tests:** every one of the 30 from→to pairs is either allowed and audited once, or refused by both the service and the SQL guard; a stale version or raced compare-and-set is refused without audit; parity; `bridges.kind` default.
- **Stop:** when approved. If triggers cannot guard and audit in one statement, stop and ask.

### C1.2: Worker client (`task_18f3822c552ae0db`)
- **Scope:**
  - `service/remote_bridge/worker_client.odin` over `httpc`, with an op enum of exactly start, stop, status and destroy;
  - bearer hub key and per-op timeouts;
  - bounded retries with backoff on 5xx and timeouts, none on 4xx, `may_have_sent` respected (start is idempotent; destroy is safe to repeat);
  - config `--remote-worker-url` / `HEIMDALL_REMOTE_WORKER_URL` and `HEIMDALL_REMOTE_WORKER_KEY(_FILE)`;
  - an injectable send.
- **Consumers inside C1:** `disable` (C1.3). Then C4 and C5.
- **Tests:** a scripted fake covers headers, URL and op; retry on 503 and timeout; no retry on 4xx; the cap; timeouts; the key never appears in errors or logs; missing config means a disabled client with a clear error; only the four ops are buildable.
- **Stop:** when approved. If the Worker's auth can't be a static bearer, stop and ask (C2 must agree).

### C1.3: lifecycle wiring (`task_18f3822c775c37f2`)
- **Scope:**
  - Remote enrolment (C11.3 grant path, vault kind `remote_bridge`) sets `bridges.kind = remote`, ensures the record and moves it to `sleeping` with the `bridge_id`. A re-enrolment attach moves `needs_reenroll → sleeping`.
  - Hello moves `sleeping/starting → connected`. Disconnect moves `connected/draining → sleeping`, guarded by the registry's connection generation, so a stale disconnect after a newer hello is ignored.
  - **Startup reconcile** (hub start and the reaper's stale-bridge heal): records in `starting/connected/draining` with no live connection move to `sleeping`, audited as `system`.
  - `disable(owner)`: Worker `destroy` (best effort, outcome audited in `last_error`), revoke the vault device (deletes the hub half), retire the bridge, and move to `disabled`.
  - A revoked-family refresh for a remote bridge moves it to `needs_reenroll`. A hub endpoint lets the bridge report "state undecryptable" (the bridge side is C3).
  - `GET /api/v1/bridge/self/vault-wrap` releases only when the record is in **`sleeping`, `starting`, `connected` or `draining`**. It refuses `disabled` and `needs_reenroll`.
- **Out of scope:** idle stop (C5) and the UI (C6).
- **Tests:**
  - HTTP enrolment of a remote bridge gives kind `remote` and state `sleeping`;
  - hello and disconnect are audited, and a stale disconnect is ignored;
  - the startup reconcile moves a `connected` record with no connection to `sleeping`;
  - disable calls `destroy` (fake Worker), revokes, deletes the half and refuses unlock;
  - vault-wrap allows the four active states and refuses `disabled` and `needs_reenroll`;
  - a revoked-family refresh gives `needs_reenroll`;
  - a local bridge's hello and disconnect paths are unchanged.
- **Stop:** when approved. If the connection-generation guard isn't reachable from the disconnect path, stop and ask.

### C1.4: placement, interim dispatch, needs_reenroll (`task_18f3822c9d2bc89b`)
- **Scope:**
  - **Opt-in acceptance.** `placement.Requirements.allow_sleeping_remote`, default **false**. With it, `bridge_eligible` accepts a remote bridge in `sleeping/starting` while offline, using its recorded catalogue. Only configuration-time validators opt in: fleet bridge, task pin, coordinator bridge, and `placement_recovery.odin:100, 121`. **Every live-RPC caller in §2 keeps the default and still gets `offline`.**
  - **Seeded catalogue.** At remote enrolment, seed the image-pinned catalogue (Claude only, a manifest constant) when no discovery exists. The next connect's discovery re-checks it.
  - **Interim dispatch (until C4).** `placement_problem` returns a distinct waiting reason, **`remote_bridge_sleeping`**, for a remote bridge in `sleeping/starting`. The matcher treats it as waiting: **no instance is created and no grant is attempted**, and the snapshot shows the reason. C4 replaces this with start-and-wait.
  - **`draining`:** `placement_problem` returns `remote_bridge_draining` (wait; C5 decides whether to abort the drain).
  - **`disabled`:** `remote_bridge_disabled` (a card offers *Enable remote bridge*; its wording is C6).
  - **`needs_reenroll`:** `remote_needs_reenroll`, with a placement attention card (*Set up again*) and the tasks on that bridge blocked with that reason.
- **Out of scope:** start-and-wait (C4), limits (C5), the UI (C6).
- **Tests:**
  - a live-RPC caller (agent launch) refuses a sleeping remote bridge with `offline`;
  - configuration-time validation accepts it with the recorded catalogue, and with the seeded one before discovery;
  - a ready task on a sleeping remote bridge shows `remote_bridge_sleeping`, with no instance created and no grant attempted across match passes;
  - a draining, a disabled and a needs_reenroll bridge give their reasons, and needs_reenroll also gives the card and the block;
  - a connect whose discovery drops a model makes placement refuse it;
  - the full local-bridge placement suites are unchanged.
- **Stop:** when approved. If the matcher cannot wait without creating an instance, stop and ask.

**Dependencies:** 1 → 2 → 3 → 4. C4, C5, C6 and C7 depend on C1.4.

## 6. P-cloud3 §4.4: who owns each row
| Situation | Reason / effect | Owner |
|---|---|---|
| Remote bridge disabled | `remote_bridge_disabled`, card *Enable remote bridge* | C1.4 (reason, card), C6 (wording) |
| Start fails or times out | blocked `remote_start_failed`, *Retry* | C4 |
| Monthly limit reached | blocked "limit reached", *Raise limit* / *Wait* | C5 |
| Live catalogue lacks the provider or model | refused after connect | C1.4 (test) |
| `needs_reenroll` | `remote_needs_reenroll`, card, block | C1.4 (+ entry in C1.3, C3, C4/C5) |

## 7. Review, approval and risks
- **Review:** C1.2–C1.4 are reviewed by Spec Reviewer (Fable); C1.1 also lists you. Each submission names its commits, commands and results. If an increment shows the design is unsound, I stop and ask you.
- **Risk: shared predicates.** Mitigated by opt-in acceptance and by named tests for a live-RPC caller and for dispatch.
- **Risk: lifecycle drifting from liveness.** Mitigated by the startup reconcile and the connection-generation guard. `sleeping` is defined as "no hub connection".
