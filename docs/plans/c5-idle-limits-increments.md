# C5 delivery plan: idle stop, limits, usage metering and the kill switch

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 2** · plan task `task_18f38eb839955335` · C5 `task_18f3447151a9ac09` · REQ-CLD-4/5 · P-cloud2 rev 3 §5 and §7, P-cloud3 §4.4 · C1 and C2 rev 3 plans · **shared rules: `docs/plans/cloud-shared-rules.md`** (tables, `drain` and holds, admission, start retries, Worker status reads) · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 2** answers round 1:
- metering follows what runs, read from Worker status, not only hub transitions (§3.1);
- a Worker status monitor keeps the bridge inside the Worker's silence limit and handles `state_lost` (§3.2);
- the limit and the pause live in `admission`, inside `ensure_started`, and on every remote placement (shared rules §3);
- complete idle signals and an atomic idle decision (§3.3);
- a concurrency cap that counts leases, not instances (§3.5);
- one owner for stops and holds (shared rules §2);
- kill switch details;
- the minor points.

## 1. What C5 delivers
- **Idle stop:** a connected remote bridge with no work for `idle_stop_minutes` (default 5) is drained and stopped. Idle costs $0.
- **Metering** of the hours a container actually runs, per owner per calendar month (UTC).
- **Monthly hour limit** (default 10 h), **pause** and **holds**, all enforced through `admission`, so no start path and no remote placement can bypass them.
- **Concurrency cap** (default 3) on agents holding active leases on the remote bridge.
- **80% alert:** once per owner per month.
- **Kill switch:** the hub operator's pause of all cloud bridges. *Asked of the user; a per-account switch would be a per-owner `paused` hold with the same mechanics.*
- **Worker status monitor:** keepalive, `state_lost`, and containers the hub did not start.
- **`remote_bridge.drain`:** the single stop path (shared rules §2), also used by C6's Stop now.

**Not in C5:** the settings and usage UI (C6.5); MCP routing (C7b feeds the MCP busy hook); coordinator sleep (C9).

## 2. Facts from the code
- **Lifecycle:**
  - `transition` writes one audit row per move (`service.odin:98-120`).
  - `remote_bridge_list_transitions(repo, owner, limit)` has **no time range** (`iface/remote_bridge_repo.odin:74-77`).
  - `reconcile_all` runs from the reaper every 20 s (`app/reaper.odin:33`).
- **"Sleeping" means no connection, not a stopped container** (C1 plan rev 3: "the Worker status owns that"). Containers also start without a hub start: the Worker's `/v1/enrol` (C2 rev 3 §2.4, C6 Enable), and a Cloudflare rollout restart ("hello without our start", C1 plan §3).
- **Worker:**
  - it stops a container whose hub has been silent for `HUB_SILENCE_LIMIT_MS` (6 h); `status` counts as hub activity (C2 rev 3 §2.2, test `activity expiry renews while the hub is active`);
  - `status` returns `state`, `start_id`, `boot_verifier`, `enrolled`, `state_lost`, `last_restore` and `generation`;
  - **no hub code calls `worker_status` today** (`worker_client.odin`).
- **Busy signals available:**
  - taskv2 leases record `bridge_id` at grant (`lease.odin:194`);
  - `active_instance_count_for_bridge` counts every instance expected active, coordinators included (`agent_service.odin:603-610`);
  - shell sessions stream per bridge (`/shells/*/stream`);
  - C4's pending starts (`pending_start_reason`);
  - C6.3's login in progress (one per owner).
- **No admin-session mechanism exists** in `transport/http`.

## 3. Design

### 3.1 Metering: container runs
- **Table:** `remote_bridge_runs (owner_user_id, run_id, started_at, ended_at NULL, start_kind, end_kind)`, indexed `(owner_user_id, started_at)`. It is migration 400 (shared rules §1).
- **A run opens** when the hub first sees the container running with no open run:
  - a move into `starting`;
  - a move into `connected` from `sleeping`, `disabled` or `needs_reenroll` (this covers an enrol-started container and a rollout restart);
  - a status read answering `running`.
- **A run closes only** when a status read answers not running, or a `destroy` succeeds.

  A disconnect (`sleeping`) does **not** close it: a container that is still running after a network drop keeps counting until status says it stopped. The monitor (§3.2) also stops it.
- **A failed start** (`starting → sleeping` with `last_error`) closes its run at the time of the failure **only if** status confirms nothing runs. Then it counts its starting seconds (up to 240 s). This is a decision: it is billed, and it is bounded because automatic paths never retry a failure (shared rules §3).
- **Usage:** `usage_seconds(owner, month)` sums the overlap of runs with the month, using a **time-ranged read** (`started_at < month_end AND (ended_at IS NULL OR ended_at > month_start)`), never the transition list.
- **`GET /remote-bridge/usage`:** `{month, hours, limit_hours, percent, active_leases, concurrency_cap, alerted}` for C6.5.

### 3.2 Worker status monitor
- **When:** every sweep, for each owner whose record is `starting`, `connected` or `draining`, or who has an open run.
- **Rate:** through the shared reader (shared rules §4), at most once per 5 minutes per owner. That is far inside the 6 h silence limit, and the reads are the keepalive.

| Status answer | Action |
|---|---|
| `state_lost: true` | `mark_needs_reenroll(bridge, "state_lost")` (audited; C1.4's card) |
| not running, open run | close the run |
| running, record `sleeping` for more than 10 min (connection lost, container alive) | `drain(owner, .Orphan)`; the run keeps counting until status says stopped |
| running while `paused`, or the owner's hold or limit says no | `drain` with that reason |

### 3.3 Idle stop
**Busy** means any of:
- a taskv2 lease with this `bridge_id` in an **active work or review phase** (waiting claims do not count);
- a C4 pending start or a grant being sent to this bridge;
- an open shell stream on it;
- a Claude login in progress (C6.3);
- an MCP request within the window (the hook C7b sets).

**Instances alone do not count**, so an idle coordinator does not keep the bridge up. That is the answer for C10 now, not after C9:
- the drain stops idle instances (the coordinator included);
- the coordinator is woken on its next notice by the existing wake path; `on_bridge_hello` re-sends unconfirmed wake grants after the bridge restarts;
- C9 later makes that sleep deliberate.

**Atomic decision:**
1. When not busy for `idle_stop_minutes` (from `last_busy_at`), `drain` does CAS `connected → draining`. From then, placement refuses the bridge (C4: `remote_bridge_draining`).
2. It **re-checks busy**. If a lease or pending start landed between the check and the CAS, it moves `draining → connected` (C1 gives this to C5) and does not stop.
3. Only then does it call `worker_stop`.

**Max uptime:** 12 h from the run's start, even when busy. It drains with reason `max_uptime`, and C3.6 pushes the WIP.

**Stop failure:** `worker_stop` is retried on each sweep for up to 10 min. Then the record keeps `last_error = stop_failed`, an owner card says so, and the monitor **stops polling** that owner. The Worker's 6 h silence limit then stops the container: the final backstop.

### 3.4 Limit, pause, holds: `admission` (shared rules §3)
C5 fills `admission(owner)`:
- `paused` (the operator switch);
- the owner's `hold_reason` (`user_stop`, `limit`, `paused`);
- `usage ≥ monthly_hour_limit` → `limit_reached`.

**Where it applies:**
- Every `ensure_started` caller is covered by the call inside it: C4, C6's start route and Claude login, C7b, Retry.
- Every new remote placement is covered whatever the record's state, because C4 calls `admission` in `choose_bridge`, the preview, `start_begin` and the grant path.
- **C6's `POST /remote-bridge/enable` calls `admission`** (ignoring `user_stop`) and refuses while paused or over the limit. An enrol start is not exempt.

**Reaching the limit while running:**
1. `drain(owner, .Limit_Reached)` sets hold `limit`.
2. The drain's WIP push (C3.6) is the checkpoint.
3. Tasks show C4's `remote_limit_reached` card with **Raise limit** and **Wait**.

If C3.6 is not merged when 5.3 lands, the limit refuses new work only and does not drain running agents (stop condition).

**Ending the limit hold** (shared rules §2): `clear_hold(.Limit)` when the limit is raised above usage or at the month rollover, then placement re-runs.

**Wait** is the card service's existing dismissal of that card. It returns on the next limit event or the next month.

### 3.5 Concurrency cap
- **Counted:** agents holding an active work or review lease on the remote bridge. Coordinators and waiting claims are excluded.
- **Default 3:** a worker, a reviewer and one more.
- **Atomic:** the check runs inside the grant's write unit of work (SQLite serialises writers), so two dispatches at cap − 1 cannot both pass.
- A queued task shows the reason `remote_concurrency_cap` with an informational card ("Waiting for a free slot on your cloud bridge: 3 of 3 in use").
- Existing leases are never stopped for the cap.

### 3.6 80% alert
- When usage first crosses `alert_percent` in a month, the hub raises one attention card and sets `alerted_at` on the month's settings state.
- Raising the limit re-arms it.

### 3.7 Kill switch (operator)
- **Setting it:** a hub CLI command on the hub host, `ham-hub remote-bridges pause|resume`, writes the `hub_remote_bridge_switch` row (migration 401). There is no HTTP admin route; the hub has no admin-session mechanism, and none is added.
- `HEIMDALL_REMOTE_BRIDGES_PAUSED=1` **forces** paused: the CLI cannot resume while it is set, and says so. Otherwise the row decides, read on every sweep.
- **When paused:**
  - `admission` refuses every owner (`paused`, a distinct `Refused` reason, not `Not_Configured`);
  - C6's Enable is refused;
  - the sweep drains every connected remote bridge, including one that connects later: a `starting` record whose container connects, or a hello from a container the hub did not start.

  Every action is audited.
- **Resume** clears `paused` holds and re-runs placement.

## 4. Increments
| # | Task | Scope | Tests (named; timer tests use the fixture clock) | Depends · stop |
|---|---|---|---|---|
| **5.1** | **Runs, metering, usage route, settings table** | migration 400 (runs, settings, `last_busy_at`, `hold_reason`); run open and close rules; time-ranged usage; `GET /remote-bridge/usage` | `usage matches start/stop timestamps` · `an enrol-started container is metered from its hello` · `a reconnect without a hub start is metered` · `a disconnect does not close the run while the container runs` · `a run across a month boundary is split` · `a failed start counts its starting seconds only when status confirms nothing runs` · `usage is right with more transitions than one page` · `usage route returns the owner's month only` | C1, C7a, C3.2 (status reader). |
| **5.2** | **Status monitor, idle stop, `drain`, max uptime** | monitor (§3.2); `drain` with holds and `clear_hold`; idle busy signals; atomic CAS then re-check; max uptime; stop retry bound | `a connected bridge is polled within the silence limit` · `state_lost moves the record to needs_reenroll` · `a container running after a disconnect is drained after 10 min` · `idle 5 min (no active lease, shell, login, pending start) → draining then one Worker stop` · `an idle coordinator does not keep the bridge up` · `an open terminal or a login in progress keeps the bridge up` · `a lease granted during the idle decision is not drained (draining → connected)` · `drain sets the hold for user_stop, limit and paused, not for idle` · `max uptime drains after 12 h even when busy` · `stop failure is retried for 10 min, then a card and polling stops` · `a drained coordinator is woken by its next notice after the restart` | 5.1, C4.2a (pending start), C6.3 or a stub for the login signal. Stop and ask if a drained coordinator is not woken by its next notice. |
| **5.3** | **Admission: limit and holds; cap; alert** | `admission` implementation; limit drain and hold; `clear_hold` on raise and month rollover; cap in the grant unit of work; cap card; alert | `no caller of ensure_started starts over the limit` (C4, C6 start, login, Retry, C7b stub) · `placement on a connected bridge over the limit is refused` · `a running task is not stopped by the limit until the drain` · `limit reached while running drains, holds, and tasks show Raise limit / Wait` · `raising the limit clears the hold and dispatches waiting tasks` · `coordinator, worker and reviewer on the remote bridge complete a task at the default cap` · `two concurrent dispatches at cap − 1 launch one` · `80% alert once per month; re-armed by a raise` | 5.2, C4.2b. Stop and ask if C3.6 is not merged (then the limit refuses new work only). |
| **5.4** | **Kill switch** | migration 401 row; CLI command; env force; admission `paused`; sweep drain of all, including later hellos; enable refusal | `paused refuses every start, for every owner` · `enable is refused while paused` · `paused: a hello from a container the hub did not start is drained` · `pause during starting stops the container when it connects` · `env-forced pause cannot be resumed by the CLI` · `pause survives a restart` · `resume clears paused holds and re-runs placement` | 5.2. Stop if the user chooses a per-account switch (then a per-owner hold with the same tests). |

**Dependencies:** 5.1 → 5.2 → 5.3, and 5.2 → 5.4. C6.1 depends on 5.1 (tables) and 5.2 (`drain`); C6.5 on 5.3.

**C5's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| idle and limit behaviour covered by timer tests | 5.2, 5.3 |
| usage metering matches start/stop timestamps | 5.1 |
| kill switch refuses new starts | 5.4 |

## 5. Risks
- **The coordinator wake after a drain** relies on the existing wake path before C9; 5.2 has a stop condition.
- **Status reads cost Worker calls:** 1 per 5 min per active owner, inside the shared limiter.
- **The kill-switch meaning** is with the user.
