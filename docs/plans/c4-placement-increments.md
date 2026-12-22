# C4 delivery plan: local-first placement with the remote bridge

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f38e40506743bf` · C4 `task_18f344712f312403` · REQ-CLD-3 (amended by P-cloud3), REQ-CLD-10 · P-cloud3 §3 G7/G8, §4.4 · C1 plan rev 3 scope note on C4 · C7a `ensure_started` · reviewed increments, each verified by Spec Reviewer (Fable).*

## 1. What C4 delivers
- **Default bridge.** New agent work goes to the user's own (local) bridge when one is online and eligible. Otherwise it goes to the user's remote bridge when that is active (sleeping, starting or connected). With no local bridge at all, the remote bridge is the default for agents **and coordinators**.
- **Start, then launch.** Work placed on a sleeping remote bridge starts it through C7a's `ensure_started` and launches when the bridge connects. The bridge's live catalogue is checked again after connect.
- **Sticky.** A running task, or a waiting claim, never moves between bridges.
- **Coordinators** can live on a remote bridge, even while it sleeps.
- **Failures** follow P-cloud3 §4.4: disabled, start failed, limit reached, catalogue mismatch. `needs_reenroll` is unchanged from C1.4.
- **UI.** Create Chain and project launch work for a user whose only bridge is the remote one.

**Not in C4:**
- the limits themselves (C5 fills the limit hook defined here);
- idle sleep of coordinators and agents (C9);
- Settings, onboarding and "No bridge online" (C6);
- MCP routing (C7b).

## 2. Facts from the code
- **Instance launch never picks a bridge.**
  - `prepare_instance` takes `bridge_id` from the input, or from a bridge or instance token (`agent_service.odin:431-434`). With none it fails "bridge_id is required" (:435).
  - It then requires `placement.bridge_eligible`: online, a live WS, and the required features (`placement/eligibility.odin:27-43`; offline maps to `Bridge_Offline`, :68).
  - `start_begin` re-checks a pinned bridge: "pinned bridge is offline" (`start_begin.odin:176-177`).
- **Chain creation with a coordinator** (`taskchain_handlers.odin:1490-1574`) takes `bridge_id` verbatim from the body (:1520). It runs `create_instance_stopped` → `prepare_instance` and then `start_begin(if_live=.Refuse, reason=.Chain_Create)` in one unit of work (:1557-1562).
- **The UI never sends a coordinator bridge.**
  - `CreateChainModal.tsx:119-126` sends no `bridgeId`, so a chain with a coordinator from that modal is refused today.
  - `ProjectLaunchModal.tsx` lists non-revoked bridges, online first (:153-165). It auto-selects the first and posts `bridge_id` (:216-225, :327).
- **Candidate enumeration exists:** `placement.candidates` (`placement/placement.odin:90-140`) walks the owner's bridges, skips ineligible ones, and ranks by `rank_before` (created_at, then id, :142-149). Today it is used only for counting (`agent_service.odin:620-633`).
- **Bridge kind:**
  - `bridges.kind` (migration 395) is read only by `is_remote_bridge`.
  - `domain.Bridge` has no kind, `GET /api/v1/bridges` (`bridge_handlers.odin:130-170`, `write_bridge_json` :3604+) does not emit it, and placement does not read it.
- **taskv2 dispatch:**
  - `resolve_placement` takes the task pin, then the fleet row, then the chain directory's bridge, then the coordinator's bridge (`matcher.odin:361-369`).
  - A new instance is placed only if `placement_problem` returns "" (:669); otherwise the task queues.
  - `placement_problem` (`placement_failures.odin:52-99`) returns `REASON_REMOTE_SLEEPING` in `.Dispatch` mode. **This is C1.4's interim wait, marked "C4 will start it"** (:96-97). `.Choose` accepts the bridge.
  - Placement reasons never write `blocked_on`; they surface as fix cards (`fix_card.odin:167-173`).
- **On hello:** `on_bridge_hello` (`lease.odin:885-952`) re-matches every chain with a Ready or In_Review task, so a task waiting on a starting bridge is dispatched once it connects.
- **Sticky today:**
  - The lease records `bridge_id` at grant (`lease.odin:194`).
  - Claim ownership overrides a new assignee (`matcher.odin:400-404`).
  - A waiting claim is tied to its holder instance and that instance's bridge (:617-637).
  - Inline grants refuse a mismatched pin or fleet row (:829-834).
  - There is no explicit test that a running lease never moves.
- **Catalogue before the first connect:** C1.4 seeds the image-pinned catalogue on enrolment (`bridge_seed_remote_catalog`, Claude only).
- **Limits:** no per-bridge cap on running agents exists. C5 owns the monthly-hours limit, the concurrency cap and "limit reached".
- **C7a:** `ensure_started(svc, owner, worker) -> Start_Status{Off, Reenroll, Not_Configured, Draining, Ready, Starting, Start_Failed}` never waits. A failed start is not retried for 60 s.

## 3. Design

### 3.1 Choosing a bridge: `choose_bridge(owner, agent, provider, model)`
Used when a user's request names **no** bridge: `POST /task-chains` with a coordinator, and `POST /agent-instances`. A request that names a bridge keeps today's behaviour, plus the remote eligibility in §3.2. Bridge and instance tokens are unchanged.

| Situation | Choice |
|---|---|
| At least one local bridge that is online, eligible and `launchable` | the best of them by `rank_before` (C4 does not change ranking) |
| Otherwise, the owner's remote record is sleeping, starting or connected, and the remote bridge is `launchable` by its catalogue (§3.2) | the remote bridge |
| Remote record `draining` | the remote bridge (the launch waits, like sleeping; the Worker start after the drain ends is C7a's) |
| Otherwise | refused with a reason: `no_bridge_enable_remote` (no remote record or disabled), `remote_needs_reenroll`, or `no_eligible_bridge` (local bridges exist but none can run this agent and there is no remote bridge) |

"Local first" therefore applies only when a local bridge is online and able. An offline local bridge does not block the remote one; this is REQ-CLD-3 as amended.

### 3.2 Remote eligibility for launch (sleeping or starting)
- `placement.bridge_eligible` gains a remote branch. For a bridge with `kind = remote` whose record is active, being offline is **not** a refusal. The result says `waits_for_start`.
- Revoked, pending and plan-disabled checks still apply. Disabled and `needs_reenroll` records refuse with their C1.4 reasons.
- `launchable` uses the bridge's recorded catalogue. That is the image-pinned seed before the first connect, and the last reported one after.

### 3.3 Start, then launch
**Instances** (`POST /agent-instances`, and the coordinator of a new chain):
- `create_instance_stopped` is allowed on a waiting remote bridge.
- `start_begin` on a waiting remote bridge does not refuse. It calls `ensure_started` and records a **pending start** on the instance: the existing stopped instance plus a `pending_start_reason` (new column, migration 397 or the next free number; values `remote_start`). The API answers `202` with `{state: "starting_bridge"}`.
- **On hello** of that bridge, pending starts are launched through the normal `start_begin`, against the **live** catalogue. A catalogue mismatch clears the pending start and raises a card with the mismatch.
- **Not started:** the reconcile pass (the reaper, every sweep) clears pending starts whose remote record went back to `sleeping` with `last_error`, or to disabled or `needs_reenroll`, and raises the §3.4 card.

**Tasks** (taskv2 dispatch):
- `placement_problem(.Dispatch)` no longer returns `remote_bridge_sleeping` as a plain wait. Through a new engine seam, `remote_start(ctx, owner) -> Start_Status` (the app wires it to `ensure_started`; taskv2 does not import remote_bridge), it starts the bridge and returns a waiting reason:

  | `Start_Status` | Reason | Waits? | Card |
  |---|---|---|---|
  | Starting, Ready-but-not-connected | `remote_bridge_starting` | yes | none |
  | Draining | `remote_bridge_draining` | yes | none |
  | Start_Failed | `remote_start_failed` | no | "Your cloud bridge could not start" + **Retry** |
  | Off | `remote_bridge_disabled` | no | C1.4's card, plus **Enable remote bridge** |
  | Reenroll | `remote_needs_reenroll` | no | C1.4's card |
  | Not_Configured | `remote_not_configured` | no | "Cloud bridges are not available on this hub" |

- `on_bridge_hello` already re-matches the chain, so the task is dispatched when the bridge connects.
- **Retry** calls `ensure_started` with `force = true`, which skips the 60 s backoff. This is a small C7a extension: a parameter defaulting to `false`.
- Placement reasons still never write `blocked_on` (C1.4's rule). "Blocked" in P-cloud3 §4.4 is shown as the task's placement reason and card.
- `.Choose` is unchanged.

### 3.4 Limit hook (C5 fills it)
- `remote_limit(ctx, owner) -> (ok: bool, reason: string)` is a seam on the engine and on the agent service. It is called before `ensure_started` in both paths. The default is "ok".
- When C5 says no, the result is the reason `remote_limit_reached` and a card "Remote bridge limit reached" with **Raise limit** and **Wait**. The actions are C5's; until C5 lands the card shows Wait only.
- C4 tests the hook with a fake.

### 3.5 Sticky
- No code moves a granted lease or a waiting claim (§2). C4 adds tests that pin this down, and one guard: a fleet or directory change during a running lease must not re-place it.
- If a running task's bridge goes down, the task waits for that bridge (today's `bridge_offline` / `agent_not_running` path). For a remote bridge, the hello path brings it back. It is never moved to another bridge.

### 3.6 Coordinator on a remote bridge
`create_chain_with_prepared_coordinator`:
1. Resolves the bridge with `choose_bridge` when the body has none.
2. Creates the coordinator instance stopped.
3. Calls `start_begin`. On a waiting remote bridge that records a pending start (§3.3) instead of refusing.

The chain is created at once, and its coordinator starts when the bridge connects (about 25 s cold). The coordinator's bridge then feeds `resolve_placement` for the chain's tasks, as today.

### 3.7 UI
- **`GET /api/v1/bridges`** adds `kind` and, for remote bridges, `remote_state`. Remote bridges are listed even when offline.
- **Project launch** lists the remote bridge as "Cloud bridge" with its state (connected, sleeping "starts on launch", starting, turned off, needs set-up). Turned off and needs set-up are disabled options. It keeps online-first sorting; a sleeping remote bridge sorts after online local bridges.
- **Create Chain** still sends no bridge (the hub chooses). It shows a one-line "Runs on:" preview from a new `GET /api/v1/placement/preview?agent_id=` that runs `choose_bridge` without side effects.
- **On `202 starting_bridge`** both show "Starting your cloud bridge…" and follow the instance state.

## 4. Increments
| # | Task | Scope (files) | Tests (named) | Depends · stop |
|---|---|---|---|---|
| **4.1** | **Choose and accept the remote bridge** | `domain.Bridge.kind`; `bridge_list` JSON `kind`/`remote_state`; `placement/eligibility.odin` remote branch (`waits_for_start`, recorded catalogue); `service/agent` `choose_bridge` and its use in `prepare_instance` for user callers with no bridge; refusal reasons; `GET /placement/preview` | `own online eligible bridge is chosen even when the remote is connected` · `own bridge offline → remote chosen` · `own bridge online but cannot run the agent (provider/model/disabled) → remote chosen` · `no local bridge → remote chosen while sleeping, starting or connected` · `no remote and no local → no_bridge_enable_remote` · `remote disabled / needs_reenroll → their reasons` · `a named bridge keeps today's checks; a named sleeping remote bridge is accepted` · `bridge and instance tokens unchanged` · `revoked or plan-disabled remote bridge refused` · `remote launchable by the image-pinned catalogue before first connect` · `preview has no side effects (no transition, no Worker call)` | C1.4, C7a. Stop and ask if `bridge_eligible`'s callers that must keep requiring a live connection (reconfiguration, sandbox start) cannot be kept apart cleanly. |
| **4.2** | **Start, then launch; tasks and coordinators** | pending start column + migration; `start_begin` remote branch (`ensure_started`, 202); hello launches pending starts against the live catalogue; reaper clears dead pending starts; taskv2 `remote_start` seam replaces the interim sleeping wait; reasons and cards in §3.3 with Retry (`ensure_started(force)`); `create_chain_with_prepared_coordinator` uses `choose_bridge`; app wiring | `instance on a sleeping remote bridge: start kicked once, 202 starting_bridge, launched on hello` · `pending start re-checks the live catalogue; a mismatch raises the card and does not launch` · `start failure clears the pending start and raises remote_start_failed with Retry` · `Retry skips the backoff and kicks again` · `task on a sleeping remote bridge: dispatch starts it and the task is granted after hello` · `start_failed / off / reenroll / not_configured → their reason and card, never blocked_on` · `draining waits and dispatches after the next start` · `a chain with a coordinator is created and run by a user whose only bridge is the remote one` (fake Worker + fake bridge hello, end to end in the hub) · `concurrent dispatches and launches kick one Worker start` | 4.1. Stop and ask if a pending start cannot live on the instance row without changing instance state semantics other code relies on. |
| **4.3** | **Sticky tasks and the limit hook** | `remote_limit` seam (engine + agent service, default ok); `remote_limit_reached` reason and card; the re-placement guard | `a running task stays on the remote bridge when the local bridge comes online` · `a running task stays on the local bridge when it goes offline (waits; never moves to the remote)` · `a waiting claim keeps its bridge across a directory or fleet change` · `limit hook says no → remote_limit_reached card, no Worker start` · `limit hook says ok → unchanged` | 4.2. Stop and ask if stickiness needs a change to lease ownership rules rather than tests and the one guard. |
| **4.4** | **UI: project launch and Create Chain** | `ProjectLaunchModal.tsx` (remote option, states, 202 handling); `CreateChainModal.tsx` ("Runs on:" preview, 202 handling); `bridgeSupport.ts` types; screenshots | `launch modal lists the cloud bridge with its state; turned-off and needs-set-up are disabled` · `local online bridge is preselected over a sleeping cloud bridge` · `Create Chain shows the preview and creates a chain with no bridge chosen` · `starting_bridge shows the starting state` · screenshots of each state | 4.2. Stop and ask if the preview route is not wanted (alternative: the modal reads `GET /bridges` and mirrors §3.1 in the client). |

**Dependencies:** 4.1 → 4.2 → 4.3, and 4.2 → 4.4. C4.2 extends C7a with `force` and reuses its single start path.

**C4's acceptance mapping:**

| Acceptance item | Increment |
|---|---|
| decision table (online/offline/ineligible/limit) | 4.1, 4.3 |
| started on demand, launches on connect | 4.2 |
| running tasks never move | 4.3 |
| remote-only user creates and runs a chain with a coordinator | 4.2 (hub), 4.4 (UI) |
| §4.4 failures produce their blocks and cards | 4.2, 4.3 |

The C1 plan rev 3 scope note on C4 is covered: (a) coordinator on a sleeping remote bridge, 4.2; (b) the remote bridge when the user has no bridge, with the Enable card, 4.1/4.2; (c) the interim sleeping wait replaced by start-and-wait, 4.2.

## 5. Risks
- **`bridge_eligible` is shared:** reconfiguration and sandbox start must keep requiring a live connection. 4.1 adds the remote branch behind an explicit option, not by default, and has a stop condition.
- **Pending start vs. instance states:** 4.2 adds a column rather than a new state, to avoid touching state consumers. It has a stop condition.
- **First call latency:** a cold start is about 25 s (C0). The UI shows "Starting your cloud bridge…"; nothing blocks a request thread.
