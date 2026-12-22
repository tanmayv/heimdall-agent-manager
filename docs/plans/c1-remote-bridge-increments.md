# C1 delivery plan: the hub's remote bridge, in reviewed increments

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 3** (Spec Reviewer rounds 1–2) · task C1 · REQ-CLD-1/2, P-cloud3 G8 and §4.3–§4.4 · each increment is verified by Spec Reviewer (Fable), following the user's approach (2026-12-22).*

**rev 3 changes (round 2):**
- `bridge_eligible` is **not changed at all**. Acceptance at choice time is a mode on `placement_problem`, applied at the two named call sites; the fleet path needs no change.
- A coordinator on a sleeping bridge moves to **C4**.
- The *state undecryptable* endpoint moves to **C3**; C1.3 keeps only the service transition.
- Re-enrolment follows P-cloud3 §4.3: the old device is revoked (C6 signs it), the attach revokes the old token family, and **disable keeps the bridges row**, so fleet rows and pins stay valid.
- The no-bridge-yet case goes to **C4**.
- Code facts corrected.
- C1.1's brief wording is reconciled in §5.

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
- **Choice-time acceptance.** A *sleeping* remote bridge is accepted where a user **chooses** a bridge (task pin, fleet bridge), using its recorded or image-pinned catalogue. A coordinator on a sleeping bridge is C4, because creating one launches an instance.
- **Dispatch.** While the bridge sleeps, dispatch reports a clear waiting reason and does nothing else. C4 makes dispatch start it.
- **needs_reenroll.** Entered and left by defined events, with a user notice and blocked tasks.

**Not in C1:**
- starting the bridge for a lease and waiting for it (**C4**);
- idle drain, limits and the kill switch (**C5**);
- the Settings UI and its cards' wording (**C6**);
- the Worker itself (**C2**).

## 2. Code facts this plan relies on
- **Liveness is not lifecycle.** `bridges.status` is liveness (migration 088's precedent).
  - It goes offline through the **disconnect cascade**: `bridge_ws_disconnect` → `bridge_offline_persist`, shared with the reaper's heal (`transport/http/bridge_stale_heal.odin:8-13`). `delivery.on_bridge_offline` is one consumer of it.
  - The stored value survives a hub restart (`taskv2/lease.odin:1267-1270`).
  - C1.3 hooks `connected/draining → sleeping` on that shared cascade, so disconnect and heal are one path.
- **`bridge_eligible` means "can take an RPC now"** (`service/placement/eligibility.odin:27`). **C1 does not change it.** Its callers:
  - placement: `placement/placement.odin:104` (`candidates`), `transport/http/placement_handlers.odin:68`;
  - actions: `service/actions/router.odin:213, 566` (`:213` branches on `REASON_OFFLINE`);
  - agent launch: `agent/agent_service.odin:440, 532`, `agent/start_begin.odin:177`;
  - reconfiguration: `agent/instance_reconfiguration.odin:233, 327, 913`;
  - bots: `transport/http/bot_handlers.odin:128-129`, `service/bots/channel_vault_authority.odin:29, 62`, `whatsapp_restart_options.odin:50`;
  - `providergroup/service.odin:493`.
- **Other online gates stay unchanged in C1:** `app/mcp_runtime.odin:74, 89` and `taskv2/recovery.odin:218` (an offline bridge is a recovery problem).
- **Choice-time validators:**
  - `taskv2/placement_recovery.odin` `change_bridge` (task pin at :100, fleet bridge for a reviewer) and `change_assignee/change_reviewer` (:121). Both call `placement_problem`, and any reason becomes `Validation_Failed`.
  - Fleet settings use `placement.launchable` (`fleet_settings.odin:98, 193`), which has **no online gate**, so it already accepts a sleeping bridge with a catalogue.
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
| any → `disabled` | the user disables it (the bridges row is **kept**; see §4) | C1.3 |
| `disabled` → `sleeping` (re-enable) | the re-enable attach to the same `bridge_id` commits | C1.3 (C6 drives it) |

- **"sleeping" means the hub has no connection**, not that the container stopped. A network drop leaves the container running; the Worker status (read in C4/C5) owns that.
- **`bridge_id` on re-enrolment:** re-enrolment is an **attach to the same `bridge_id`** (the existing device-grant `target_bridge_id` path). The record keeps one `bridge_id`. Tasks blocked on it resume when the record returns to `sleeping`, because placement reconciles on the transition.

## 4. needs_reenroll: entry and exit
| Detection (P-cloud3 §4.3) | Moves to `needs_reenroll` | Owner |
|---|---|---|
| A remote bridge's refresh presents a **revoked token family** | the hub, in the refresh handler | **C1.3** |
| The bridge's state **fails to decrypt** (it reports this at boot) | the hub, on an authenticated report from that bridge | **C3**: the endpoint and its authentication. The container presents its per-start bootstrap token (DO-minted, bound to this bridge id), not the possibly unusable bridge token. Tests in C3: another bridge, a local bridge and an unauthenticated caller are refused, and the transition is audited. C1.3 only provides the service transition. |
| The Worker `status` says **state_lost** | the hub, on reading status | **C4** (start path) / **C5** (monitoring) |

**Exit (P-cloud3 §4.3), as one browser flow in C6:**
1. The browser signs a **revoke of the old `remote_bridge` device**, which rotates the epoch (hub `revoke`, C11.3 coverage) and deletes its hub half (C11.4).
2. The browser runs the C11.5 pairing as an **attach to the same `bridge_id`**. The attach commit revokes the old identity's **token family** (the existing attach behaviour) and moves the record `needs_reenroll → sleeping`.
3. Blocked tasks resume through the placement reconcile.

C1.3 owns the commit-side transition and its test (an attach while in `needs_reenroll` gives `sleeping` with the same `bridge_id`, and the old token is dead). C6 owns the signed revoke and the flow.

**Disable and enable keep the bridge id.** Disable revokes the bridge's token families (`bridge_service.revoke_token_family`), destroys the container (C1.2) and revokes the vault device. It **keeps the bridges row**, so re-enable is the same attach to the same `bridge_id`, and fleet rows and task pins stay valid. C1.3 tests that after disable the token is dead, vault-wrap is refused and the row is kept; and that re-enable gives `sleeping` with the same `bridge_id`.

## 5. Increments

### C1.1: record and state machine (`task_18f34470b737bac5`, approved by Spec Reviewer, awaiting the user)

> **Brief vs implementation:** the C1.1 brief text says migrations 395 *and 396*, and a CAS plus audit insert "in one transaction". As implemented, both are in **one migration (395)**, and atomicity comes from **one statement with triggers**, because the hub never BEGINs on its shared connection. This is recorded as a decision in the C1.1 submission. The brief is not edited, so its review stays valid.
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
  - `disable(owner)`:
    - Worker `destroy` (best effort, outcome audited in `last_error`);
    - revoke the bridge's token families;
    - retire the vault identity (deletes the hub half; the browser's signed revoke follows in C6);
    - **keep the bridges row**;
    - move to `disabled`.
  - A revoked-family refresh for a remote bridge moves it to `needs_reenroll`. The *state undecryptable* report endpoint is **C3**; C1.3 provides only the service transition.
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
  - **`bridge_eligible` is unchanged**, so every live-RPC caller in §2 still gets `offline` for a sleeping remote bridge.
  - **`placement_problem(…, mode)`** with `mode = .Dispatch | .Choose`:
    - `.Dispatch` (matcher, snapshot) returns `remote_bridge_sleeping` for a remote bridge in `sleeping/starting` with a usable catalogue;
    - `.Choose` treats that one reason as acceptable.
    - Only `taskv2/placement_recovery.odin` `change_bridge` (:100) and `change_assignee/change_reviewer` (:121) pass `.Choose`. Every other caller passes `.Dispatch`.
  - **Fleet settings** (`fleet_settings.odin:98, 193`, `placement.launchable`) need no change; a test pins that they accept a sleeping remote bridge with a catalogue.
  - **A coordinator on a sleeping remote bridge is C4** (`agent_service.odin:440` creates and launches, and must stay strict in C1).
  - **Seeded catalogue.** At remote enrolment, seed the image-pinned catalogue (Claude only, a manifest constant) when no discovery exists. The next connect's discovery re-checks it.
  - **Interim dispatch (until C4).** `placement_problem` returns a distinct waiting reason, **`remote_bridge_sleeping`**, for a remote bridge in `sleeping/starting`. The matcher treats it as waiting: **no instance is created and no grant is attempted**, and the snapshot shows the reason. C4 replaces this with start-and-wait.
  - **`draining`:** `placement_problem` returns `remote_bridge_draining` (wait; C5 decides whether to abort the drain).
  - **`disabled`:** `remote_bridge_disabled` (a card offers *Enable remote bridge*; its wording is C6).
  - **`needs_reenroll`:** `remote_needs_reenroll`, with a placement attention card (*Set up again*) and the tasks on that bridge blocked with that reason.
    - *As built (C1.4):* "blocked" means the matcher grants nothing and the task's placement snapshot carries `remote_needs_reenroll` with the card; no `blocked_on` is written, because a placement failure never writes one (an invariant of `taskv2`, `placement_failures_test.odin`). The reason is also never turned into a recovery task. C4/C6 should key on the placement reason, not a block cause.
- **Out of scope:** start-and-wait (C4), limits (C5), the UI (C6).
- **Tests:**
  - a live-RPC caller (agent launch) refuses a sleeping remote bridge with `offline`;
  - `change_bridge` (task pin) and `change_assignee` accept a sleeping remote bridge (`.Choose`), with the recorded catalogue and with the seeded one before discovery;
  - fleet settings accept it;
  - coordinator creation on it is still refused;
  - a ready task on a sleeping remote bridge shows `remote_bridge_sleeping`, with no instance created and no grant attempted across match passes;
  - a draining, a disabled and a needs_reenroll bridge give their reasons, and needs_reenroll also gives the card and the block;
  - a connect whose discovery drops a model makes placement refuse it;
  - the full local-bridge placement suites are unchanged.
- **Stop:** when approved. If the matcher cannot wait without creating an instance, stop and ask.

**Dependencies:** 1 → 2 → 3 → 4. C4, C5, C6 and C7 depend on C1.4.

## 6. P-cloud3 §4.4: who owns each row
| Situation | Reason / effect | Owner |
|---|---|---|
| Remote bridge disabled (a bridges row exists) | `remote_bridge_disabled`, card *Enable remote bridge* | C1.4 (reason, card), C6 (wording) |
| The user never enabled one (no bridge at all) | today's `placement_missing` / `bridge_missing`; choosing the remote bridge when no local one exists, and its card, belong to the placement change | **C4** |
| Start fails or times out | blocked `remote_start_failed`, *Retry* | C4 |
| Monthly limit reached | blocked "limit reached", *Raise limit* / *Wait* | C5 |
| Live catalogue lacks the provider or model | refused after connect | C1.4 (test) |
| `needs_reenroll` | `remote_needs_reenroll`, card, block | C1.4 (+ entry in C1.3, C3, C4/C5) |

## 7. Review, approval and risks
- **Review:** C1.2–C1.4 are reviewed by Spec Reviewer (Fable); C1.1 also lists you. Each submission names its commits, commands and results. If an increment shows the design is unsound, I stop and ask you.
- **Risk: shared predicates.** Mitigated by opt-in acceptance and by named tests for a live-RPC caller and for dispatch.
- **Risk: lifecycle drifting from liveness.** Mitigated by the startup reconcile and the connection-generation guard. `sleeping` is defined as "no hub connection".
