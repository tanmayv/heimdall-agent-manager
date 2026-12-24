# C4 delivery plan: local-first placement with the remote bridge

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 3** · plan task `task_18f38e40506743bf` · C4 `task_18f344712f312403` · REQ-CLD-3 (amended by P-cloud3), REQ-CLD-10 · P-cloud3 §3 G7/G8, §4.4 · C1 plan rev 3 scope note on C4 · C7a `ensure_started` · **shared rules: `docs/plans/cloud-shared-rules.md`** (tables, stops and holds, admission, start retries) · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 3** answers round 2:
- the catalogue report is **requested** by the hub on each remote connect, and the task-side gate is a pure placement reason with a bound (§3.3, §3.4);
- a draining remote bridge is not eligible for new launches (§3.3);
- holds: C4.1 ships a no-op `clear_hold`, the owner's UI launch is defined by principal, and the order is clear-then-admit (§3.1).

**Rev 2** answered round 1:
- `placement_problem` stays free of side effects; one named start site (§3.4);
- a failed start is never retried automatically, and Retry is defined (§3.5);
- launch waits for the bridge's first catalogue report, not the hello (§3.3);
- restart after a drain has a named owner and trigger (shared rules §2, §3.6);
- tasks with no resolvable placement use `choose_bridge` and the Enable card (§3.2);
- the pending-start lifecycle is complete, with the 202 callers listed (§3.3);
- admission covers every remote placement (§3.1);
- 4.2 is split into 4.2a and 4.2b, and it needs C7a merged.

## 1. What C4 delivers
- **Default bridge.** New agent work goes to the user's own (local) bridge when one is online, eligible and able to run it. Otherwise it goes to the user's remote bridge when that is active and admitted. With no local bridge at all, the remote bridge is the default for agents **and coordinators**.
- **Start, then launch.** Work placed on a sleeping remote bridge starts it through `ensure_started`. It launches once the bridge has connected **and reported its catalogue**, checked against that live catalogue.
- **Sticky.** A running task, or a waiting claim, never moves between bridges.
- **Coordinators** can live on a remote bridge, even while it sleeps.
- **Failures** follow P-cloud3 §4.4 (disabled, start failed, limit, catalogue mismatch); `needs_reenroll` is unchanged from C1.4.
- **UI.** Create Chain and project launch work for a user whose only bridge is the remote one.

**Not in C4:**
- the limit, pause and hold logic behind `admission` (C5 fills it; C4 ships the hook allowing everything);
- the stop paths (C5's `drain`, C6's Stop now);
- idle sleep of coordinators and agents (C9);
- Settings and onboarding (C6);
- MCP routing (C7b).

## 2. Facts from the code
- **Instance launch never picks a bridge.**
  - `prepare_instance` takes `bridge_id` from the input or from a bridge or instance token (`agent_service.odin:431-434`). With none it fails "bridge_id is required" (:435).
  - It then requires `placement.bridge_eligible`: online, a live WS, features (`placement/eligibility.odin:27-43`).
  - `start_begin` re-checks a pinned bridge (`start_begin.odin:176-177`).
- **Chain creation with a coordinator** (`taskchain_handlers.odin:1490-1574`) takes `bridge_id` from the body (:1520). It runs `create_instance_stopped` → `prepare_instance`, then `start_begin(if_live=.Refuse, reason=.Chain_Create)` (:1557-1562).
- **Callers of those routes:**
  - the UI (`CreateChainModal.tsx`, which sends no bridge, so a coordinator chain is refused today; `ProjectLaunchModal.tsx`, which posts `bridge_id`);
  - the bridge's agent API, used by ham-ctl (`src/bridge/agent_api.odin:97-112`: create, start, restart, stop) and `src/ctl/hub_mode.odin`;
  - the MCP tools `instances.create` and `chains.create` (`transport/http/mcp_runtime.odin`, `mcp_control_handlers.odin`).
- **taskv2:**
  - `resolve_placement` takes the task pin, then the fleet row, then the chain directory's bridge, then the coordinator's bridge, else `placement_missing` (`matcher.odin:361-369`).
  - New instances are placed in `pick_instance` only if `placement_problem` returns "" (:622, :669).
  - **`placement_problem` (`.Dispatch` is the default mode) is called by non-dispatch paths too:**
    - `bridge_reuse_problem` (`capacity.odin:206`);
    - `collect_placement_failures` (`placement_failures.odin:206/222/244`), run by `reconcile_placement_in_uow` for unpublished or inactive chains (`matcher.odin:31`) and for every published chain on `on_bridge_placement_changed` (`placement_failures.odin:380-392`);
    - `recheck.odin:134`, `placement_recovery.odin:79`;
    - workspace mapping (`workspace_mapping.odin:54/95`).
  - C1.4's interim wait is `REASON_REMOTE_SLEEPING` in `.Dispatch` (:96-97).
- **The catalogue does not arrive at hello.**
  - `on_bridge_hello` runs in the WS upgrade (`bridge_handlers.odin:1999`), and no catalogue data is applied there.
  - The bridge reports its providers in a later `provider_discovery_report` frame, applied through `provider_service.apply_discovery_report` (`provider_extension_handlers.odin:465-493`).
  - Before that, a remote bridge has the image seed from `bridge_seed_remote_catalog` (`bridge_handlers.odin:2126-2137`).
- **On a lifecycle transition,** `on_changed` → `on_bridge_placement_changed` re-runs placement for every published active chain (`app/remote_bridge_lifecycle.odin:67`). This includes `draining → sleeping`.
- **Sticky today:**
  - the lease records `bridge_id` at grant (`lease.odin:194`);
  - claim ownership overrides a new assignee (`matcher.odin:400-404`);
  - a waiting claim is tied to its holder's bridge (:617-637);
  - inline grants refuse a mismatched pin or fleet row (:829-834).
- **C7a** (in review, approved by Spec Reviewer; not yet merged): `ensure_started(svc, owner, worker)` takes no `now`. It answers `Off`, `Reenroll`, `Not_Configured`, `Draining`, `Ready`, `Starting` or `Start_Failed`. A failed start is retried after 60 s by default (`test_start_worker_error_backs_off_then_kicks_again`).

## 3. Design

### 3.1 Admission and start retries
Per the shared rules §3:
- **`remote_bridge.admission(owner)`** is consulted for **every new placement on a remote bridge, whatever its state**: in `choose_bridge`, the preview, `start_begin` and the matcher grant path. A refusal is the placement reason `remote_<reason>` (`remote_limit_reached`, `remote_paused`, `remote_user_stop`) with its card. Running work is never touched.
- **`ensure_started`** gains `retry: Start_Retry` (`.After_Backoff`, `.Never_After_Failure`, `.Now`). It calls `admission` first and answers `Refused(reason)` with no side effect.
- **Holds (shared rules §2):** C4.1 ships `clear_hold(owner, kind)` as a no-op beside the allow-all `admission`. C5.1 adds the `hold_reason` column; C5.2 makes `clear_hold` and the hold check in `admission` real.
- **Owner UI action:** a request authenticated by the **owner's browser session**, never by a bridge, instance or MCP token, and never ham-ctl through a bridge. Only such requests clear `user_stop`.
- **Order is clear-then-admit:** for an owner UI action (an instance start or create from the UI, chain creation from the UI, Retry, the Start button), the route calls `clear_hold(.User_Stop)` **first**, then `choose_bridge` / `start_begin` / `ensure_started(.Now)`, which call `admission`. Every other principal gets `admission` as is, so `remote_user_stop` refuses it.
- **The preview** never clears. It reports `remote_user_stop` with the hint "Launching from here will start it".
- C4 ships `admission` allowing everything (C5 fills it), plus the `retry` parameter, as a small change to C7a's file. **C7a's test `test_start_worker_error_backs_off_then_kicks_again` pins the default.**

### 3.2 Choosing a bridge: `choose_bridge(owner, agent, provider, model)`
Used when nothing names a bridge:
- `POST /task-chains` with a coordinator and no `bridge_id`;
- `POST /agent-instances` with none;
- **task dispatch when `resolve_placement` finds nothing** (pin, fleet, directory and coordinator all empty). Before, this was `placement_missing`.

| Situation | Choice |
|---|---|
| A local bridge that is online, eligible and `launchable` | the best by `rank_before` |
| Else the remote record is sleeping, starting, connected or draining, the remote bridge is `launchable` by its recorded catalogue, and `admission` says ok | the remote bridge |
| Remote active but `admission` says no | refused with `remote_<reason>` and its card |
| No remote record, or disabled | refused with `no_bridge_enable_remote`; card "No bridge can run this. **Enable remote bridge**" (opens Settings) |
| Remote `needs_reenroll` | refused with `remote_needs_reenroll` (C1.4's card) |
| Local bridges exist but none can run it, and no remote bridge | `no_eligible_bridge` (today's text) |

- **Decision, made visible: a resolved placement is honoured.** A task whose chain resolves to a bridge (task pin, fleet row, directory, or coordinator) waits for **that** bridge when it is offline. It is not sent to the remote bridge. The chain's directory and worktrees live on that bridge, and moving it would split the chain's work across bridges. `choose_bridge` applies only when nothing resolves. This narrows the brief's "own bridge when online, else the remote" to new work without a resolved placement. It is listed for the user under §6.
- A request that names a bridge keeps today's checks, plus the remote branch in §3.3. Bridge and instance tokens are unchanged.

### 3.3 Instances and coordinators: pending start (4.2a)
**Remote eligibility.** `placement.bridge_eligible` gains an **explicit option** `allow_remote_waiting`. With it, an offline `kind = remote` bridge with an active record is eligible and marked `waits_for_start`. Only `prepare_instance` for user callers and `start_begin` (reasons `User` and `Chain_Create`) pass it. Reconfiguration, sandbox start, restart, provider failover and matcher launches keep requiring a live connection.

**Draining is never eligible.** For any `kind = remote` bridge, with or without the option, a `draining` record makes it ineligible for a new launch, even though it is still connected: `bridge_eligible` refuses with `remote_bridge_draining`. With the option, a launch the owner makes then records a pending start; the restart after the drain launches it.

**Pending start** (column `pending_start_reason`, migration 399 per the shared rules):

| Event | Behaviour |
|---|---|
| `start_begin` (User or Chain_Create) on a waiting remote bridge | `ensure_started(retry = .Now)` for a launch the owner made in the UI; `.Never_After_Failure` for chain creation by MCP or ham-ctl. Records `pending_start_reason = remote_start`. **Retry mode by principal:** an owner UI action → `.Now` (after clearing `user_stop`); every other principal (an instance start or create by ham-ctl or MCP, chain creation by MCP or ham-ctl) → `.Never_After_Failure`. Answers **202** `{instance, pending_start: "remote_start"}` |
| `ensure_started` answers Start_Failed (a `.Never_After_Failure` caller with `last_error` set), Refused, Off, Reenroll or Not_Configured | **synchronous refusal**: no pending start, the HTTP status of today's start refusal with `reason` (`remote_start_failed`, `remote_<admission reason>`, `remote_bridge_disabled`, `remote_needs_reenroll`, `remote_not_configured`) and the same card text in the body |
| `ensure_started` answers Draining | pending start recorded, 202; the restart after the drain launches it |
| A second start request while pending | idempotent: the same 202, no second kick |
| Stop, archive or delete of the instance, or archive or delete of its chain | clears the pending start in the same unit of work. The launcher's CAS (below) then finds nothing |
| The bridge has connected **and** its first `provider_discovery_report` of this connection has been applied | the hub launches every pending start on that bridge through `start_begin`. It takes each with a CAS that clears `pending_start_reason` only if still set and the instance is still stopped and not archived, so a cleared one is never launched |
| Catalogue report but the agent is not `launchable` against it | pending start cleared; instance card "Your cloud bridge cannot run this agent: <provider/model> not available" |
| Launch fails for another reason (vault locked, no Claude login, spawn error) | pending start cleared; instance card with that start error (today's start-error text) |
| No catalogue report within 60 s of the hello | treated as a launch failure ("Your cloud bridge did not report its agents") |
| Record back to sleeping with `last_error`, or disabled, needs_reenroll, or admission refused | **pending-start sweep** (reaper, every pass): pending start cleared; card with the reason (start failed + Retry, disabled + Enable, …) |
| Record `draining`, then `sleeping` with no `last_error` and no hold | the sweep (and the `on_changed` hook) calls `ensure_started(.Never_After_Failure)` for pending starts. **This is the restart after a drain for instances** (shared rules §2) |

- **The catalogue report is requested.** The bridge sends `provider_discovery_report` only in reply to a hub `provider_discover` (`src/bridge/provider_path_store.odin:397-427`); on connect it sends only `provider_profiles_report`. So, **for a `kind = remote` bridge, the hello path sends `provider_discover`** (built with the existing `provider_discover_command_json`, `provider_handlers.odin:374`, request id `rb-connect-<connection id>`), once per connection.
  - If the bridge answers "not ready" (`bridge_provider_discover_refuse_not_ready`, :450), the hub asks again every 5 s until the 60 s bound.
  - Local bridges are unchanged.
- **Hook name:** `on_bridge_catalogue_reported(bridge_id)` is a new hook in the `provider_discovery_report` handler. It sets `catalogue_seen` on the bridge's **runtime-registry connection entry** (reset by each new connection), then launches pending starts and re-runs placement for the owner's chains.
- **Where cards show:** instance cards are attention cards on the instance. For a coordinator they appear on the chain's page and in the attention list, the same place today's coordinator start errors appear.
- **202 callers:** each is changed and tested in 4.2a.
  - The UI follows the pending state (4.4).
  - The bridge agent API and ham-ctl print "starting your cloud bridge" and exit 0 with the instance id.
  - MCP `instances.create` and `chains.create` return the instance with `pending_start`.

### 3.4 Task dispatch: one start site (4.2b)
- **`placement_problem` stays a predicate with no side effects.** For a remote bridge record that is sleeping or starting, it returns `REASON_REMOTE_SLEEPING` in every mode, as C1.4 does today (`.Choose` still accepts).
- **The single start site is the matcher grant path** (`pick_instance`, `matcher.odin:622/669`). When the placement problem for a ready task of a **published, active** chain is `remote_bridge_sleeping`, the matcher calls the engine seam `remote_start(owner, retry = .Never_After_Failure)` (wired to `ensure_started`) once per pass per owner. It then queues the task with the reason the answer maps to:

  | Answer | Task reason | Card |
  |---|---|---|
  | Starting / Ready but not yet reported | `remote_bridge_starting` | none |
  | Draining | `remote_bridge_draining` | none |
  | Start_Failed | `remote_start_failed` | "Your cloud bridge could not start" + **Retry** |
  | Refused(reason) | `remote_<reason>` | per the shared rules |
  | Off | `remote_bridge_disabled` | C1.4's card + **Enable remote bridge** |
  | Reenroll | `remote_needs_reenroll` | C1.4's card |
  | Not_Configured | `remote_not_configured` | "Cloud bridges are not available on this hub" |

- **Task-side catalogue gate, in the predicate:** `placement_problem` (still free of side effects) returns, for a `kind = remote` bridge that is Online:
  - `remote_catalogue_pending` (a wait) while the connection entry has no `catalogue_seen` and less than 60 s have passed since the hello;
  - `remote_catalogue_missing` (card "Your cloud bridge did not report its agents" + Retry) after 60 s;
  - "" only once `catalogue_seen` is set.

  The matcher therefore cannot grant at hello. The report hook re-runs placement, which grants against the live catalogue; a mismatch shows `remote_catalogue_mismatch` with its card. The 60 s bound is read from the connection entry's hello time, so the next matcher or reconcile pass after it shows the card, with no timer of its own.
- **Reconcile, recheck, recovery, reuse and workspace-mapping calls never start a bridge.** They only read the reason.
- **Restart after a drain for tasks:** `draining → sleeping` runs `on_changed` → `on_bridge_placement_changed`, and the next matcher pass reaches the start site (shared rules §2).

### 3.5 Retry
- **Card action** `POST /api/v1/remote-bridge/retry-start`: owner session only, any owner of a failed task or instance card. It runs:
  1. `clear_hold(.User_Stop)` if set;
  2. `ensure_started(retry = .Now)`;
  3. `on_bridge_placement_changed` (re-match).
- **Tasks:** the grant path picks them up after the bridge reports (§3.4).
- **Instances whose pending start was already cleared:** the card offers **Start again**, which is the normal instance start route; as an owner UI action it uses `.Now`.
- **Automatic paths never retry a failure:** dispatch and the sweep use `.Never_After_Failure`. A failed start stays failed, with its card, until the owner retries.

### 3.6 Sticky
- No code moves a granted lease or a waiting claim (§2). C4 adds tests and one guard: a fleet or directory change during a running lease must not re-place it.
- A running task whose bridge goes down waits for that bridge.
- **Admission never affects running work** (shared rules §3).

### 3.7 UI (4.4)
- `GET /api/v1/bridges` adds `kind` and `remote_state`.
- **Project launch** lists the cloud bridge with its state. Turned off and needs-set-up are disabled options; a sleeping one is labelled "starts on launch".
- **Create Chain** sends no bridge. It shows "Runs on: …" from `GET /api/v1/placement/preview?agent_id=`, which runs `choose_bridge` and `admission` with no side effects.
- On 202, both show "Starting your cloud bridge…" and follow the pending state and its card.

## 4. Increments
| # | Task | Scope | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **4.1** | **Choose and admit the remote bridge** | `admission` hook (allows everything) and `ensure_started(retry)` in `service/remote_bridge/start.odin`; `domain.Bridge.kind`; `kind`/`remote_state` in `GET /bridges`; `allow_remote_waiting` option in `bridge_eligible`; `choose_bridge` (instances, chains, and the empty `resolve_placement` fallback); refusal reasons and the Enable card; `GET /placement/preview` | `own online eligible bridge is chosen even when the remote is connected` · `own bridge offline → remote chosen for new work with no resolved placement` · `a chain that resolves to an offline local bridge waits for it and is not sent to the remote` · `own bridge online but cannot run the agent → remote chosen` · `no local bridge → remote chosen while sleeping, starting, connected or draining` · `no remote and no local → no_bridge_enable_remote with the Enable card (tasks and instances)` · `connected remote bridge and admission says no → remote_limit_reached, nothing placed` · `a running task is not affected by admission` · `remote disabled / needs_reenroll → their reasons` · `bridge_eligible without the option still requires a live connection (reconfiguration, sandbox, restart)` · `a named sleeping remote bridge is accepted; bridge and instance tokens unchanged` · `remote launchable by the image seed before the first connect` · `preview has no side effects` · `clear_hold is a no-op until C5.2` · `ensure_started default retry is unchanged (C7a test passes)` and `Never_After_Failure does not kick after the backoff; Now kicks at once` | C1.4, **C7a merged**. Stop and ask if keeping `bridge_eligible`'s other callers on the live-connection rule needs more than the explicit option. |
| **4.2a** | **Instances and coordinators: pending start** | migration 399; `start_begin` remote branch (User, Chain_Create only), 202; `on_bridge_catalogue_reported` hook and the launcher with CAS; pending-start sweep (clearing and restart after drain); instance cards; `create_chain_with_prepared_coordinator` via `choose_bridge`; 202 handling in the bridge agent API, ham-ctl and the MCP `instances.create` / `chains.create` tools | `instance on a sleeping remote bridge: one kick, 202, launched after the catalogue report (not at hello)` · `hello before the report: nothing launches until the report` · `the hub sends provider_discover on a remote connect (not on a local one) and retries a not-ready answer` · `a draining connected remote bridge is not eligible for a new launch; the owner's launch becomes a pending start` · `an owner UI launch clears user_stop then starts; an MCP, ham-ctl or bridge-token launch does not clear it and is refused` · `catalogue mismatch clears the pending start and raises the card` · `launch failure for another reason (no Claude login) raises the start-error card` · `no report within 60 s raises the card` · `stop, archive or delete while pending: cleared, and a later report does not launch it` · `a second start while pending is the same 202` · `restart, failover, reconfiguration and matcher launches still refuse an offline remote bridge` · `start failure: the sweep clears it and raises Retry; no automatic re-kick` · `draining then sleeping: the sweep starts the bridge again and the instance launches` · `a hold (user_stop) blocks the sweep's restart` · `coordinator card shows on the chain` · `a chain with a coordinator is created and run by a user whose only bridge is the remote one` (fake Worker, fake hello and report) · `ham-ctl and both MCP tools handle 202` | 4.1. Stop and ask if sending `provider_discover` at hello for remote bridges conflicts with the bridge's catalogue sync, or if a pending start cannot live on the instance row without changing state semantics other code relies on. |
| **4.2b** | **Task dispatch: start site, reasons, cards, Retry** | matcher start site (published active chains only) via the engine seam `remote_start`; reason/card table; grant after the catalogue report; Retry route and card actions | `a placement snapshot reconcile does not start the bridge` · `an unpublished or inactive chain does not start the bridge` · `recheck, recovery, reuse and workspace mapping never start it` · `task on a sleeping remote bridge: dispatch starts it once; granted after the catalogue report against the live catalogue` · `at hello (Online, no report) placement_problem returns remote_catalogue_pending and the matcher does not grant` · `no report within 60 s → remote_catalogue_missing card on the next pass` · `Retry clears user_stop before admission` · `a failed start is not kicked again by later matcher passes until Retry` · `Retry kicks at once and re-matches` · `off / reenroll / not_configured / refused → their reason and card, never blocked_on` · `draining waits; on draining → sleeping the next matcher pass starts it` · `a hold (user_stop) blocks the restart until the owner starts it` · `concurrent dispatches kick one Worker start` | 4.2a. Stop and ask if the grant cannot wait for the catalogue report without a new lease state. |
| **4.3** | **Sticky tasks** | the re-placement guard; tests | `a running task stays on the remote bridge when the local bridge comes online` · `a running task stays on the local bridge when it goes offline (waits; never moves)` · `a waiting claim keeps its bridge across a directory or fleet change` | 4.2b. Stop and ask if stickiness needs a change to lease ownership rules. |
| **4.4** | **UI: project launch and Create Chain** | `ProjectLaunchModal.tsx`, `CreateChainModal.tsx`, `bridgeSupport.ts`, 202 handling, Retry and Enable card actions; screenshots | `launch modal lists the cloud bridge with its state; turned-off and needs-set-up are disabled` · `local online bridge is preselected over a sleeping cloud bridge` · `Create Chain shows the preview and creates a chain with no bridge chosen` · `202 shows the starting state, then the card on failure` · screenshots | 4.2a, 4.2b. Stop and ask if the preview route is not wanted. |

**Dependencies:** 4.1 → 4.2a → 4.2b → 4.3, and 4.2a + 4.2b → 4.4. C4 needs C7a merged. C5 fills `admission` and adds `drain` and the holds.

**C4's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| decision table (online/offline/ineligible/limit) | 4.1 |
| started on demand, launches on connect | 4.2a, 4.2b |
| running tasks never move | 4.3 |
| remote-only user creates and runs a chain with a coordinator | 4.2a, 4.4 |
| §4.4 failures produce their reasons and cards | 4.1, 4.2a, 4.2b |

The C1 plan rev 3 scope note on C4 is covered: (a) coordinator on a sleeping remote bridge, 4.2a; (b) the remote bridge when the user has no bridge, with the Enable card, 4.1; (c) the interim sleeping wait replaced by start-and-wait, 4.2b.

## 5. Risks
- **`bridge_eligible` is shared:** an explicit option, with a test that the other callers keep the live-connection rule.
- **Catalogue report timing:** a bridge that never reports is bounded by the 60 s fallback.
- **First-call latency** is about 25 s cold (C0); nothing blocks a request thread.

## 6. For the user (via the coordinator)
- **A resolved placement is honoured.** A chain tied to your own bridge waits for it while it is offline; it does not move to the cloud bridge. The cloud bridge takes work that is not tied to a bridge, and all work when you have no bridge of your own.
