# C5 delivery plan: idle stop, limits, usage metering and the kill switch

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · plan task `task_18f38eb839955335` · C5 `task_18f3447151a9ac09` · REQ-CLD-4/5 · P-cloud2 rev 3 §5 and §7, P-cloud3 §4.4 · C1 lifecycle, C7a `ensure_started`, C4 plan `remote_limit` hook, C6 plan `remote_bridge_settings` and `GET /remote-bridge/usage` · reviewed increments, each verified by Spec Reviewer (Fable).*

## 1. What C5 delivers
- **Idle stop:** a connected remote bridge with no work for `idle_stop_minutes` (default 5) is drained and stopped by the hub. Idle costs $0.
- **Max-uptime backstop:** no start runs longer than 12 h without a stop.
- **Usage metering** from the lifecycle audit: hours per owner per calendar month (UTC), counted from the move to `starting` until the move back to `sleeping`, `disabled` or `needs_reenroll`.
- **Monthly hour limit** (default 10 h): enforced before every start and every remote placement. A bridge that reaches it while running is drained; its tasks wait with "Remote bridge limit reached" and the options **Raise limit** and **Wait**.
- **Concurrency cap** (default 2 agents) on the remote bridge.
- **80% alert:** once per owner per month.
- **Kill switch:** an operator switch that refuses every new remote start on this hub and drains the running remote bridges. **Assumption, for the reviewer and the user:** "account-wide" is read as the hub operator's switch across all accounts. A user's own off switch already exists as Disable and Stop now (C6).

**Not in C5:**
- the settings UI and the usage display (C6.5);
- MCP routing (C7b; C5 exposes the idle hook it will feed);
- coordinator and agent sleep (C9). Until C9, a running coordinator keeps its bridge busy.

## 2. Facts from the code
- **Lifecycle** (`service/remote_bridge`):
  - `transition` writes one audit row per move with `at` (`service.odin:98-120`).
  - `remote_bridge_list_transitions(repo, owner, limit)` reads them (`iface/remote_bridge_repo.odin:74-77`).
  - `reconcile_all` runs from the reaper at startup and every sweep (`app/remote_bridge_lifecycle.odin:48`; default interval 20 s, `app/reaper.odin:33`).
  - Worker `stop` signals the container; the bridge drains on SIGTERM (C3 §3.7), disconnects, and `sync_with_liveness` moves the record to `sleeping`.
  - `connected → draining` is an allowed transition (actor hub or user).
- **C7a:** `ensure_started` is the single start path (kick per owner, 60 s backoff, 240 s start deadline).
- **C4 plan:** `remote_limit(ctx, owner) -> (ok, reason)` is called before `ensure_started` on both the launch and dispatch paths, and its result shows as `remote_limit_reached` with a card.
- **C6 plan:**
  - `remote_bridge_settings (idle_stop_minutes, monthly_hour_limit, concurrency_cap, alert_percent)` is written by `PUT /remote-bridge/settings`.
  - C5 serves `GET /remote-bridge/usage`.
- **Busy signals available:**
  - `active_instance_count_for_bridge` counts instances whose runtime is expected active (`agent_service.odin:603-610`);
  - taskv2 leases record `bridge_id` at grant (`lease.odin:194`).
- **Budgets** (`service/budgets`) are operator quotas with the hub's refusal shape. The monthly limit here is a user's own setting, so C5 does not use them.
- **The Worker backstop** stops a container whose hub has been silent for `HUB_SILENCE_LIMIT_MS` (6 h).

## 3. Design

### 3.1 Idle stop (reaper pass)
- A new `idle_sweep(svc, deps, now)` runs after `reconcile_all` on every reaper sweep. For each `connected` record:
  - **busy** = any instance on the bridge expected active, or any taskv2 work lease with that `bridge_id` in an active phase, or `last_mcp_at` within the window (a hook C7b sets; unset today).
  - When busy, the record's `last_busy_at` is set to now. This is a new column (migration: next free number), and it is also set on the move to `connected`.
  - When not busy and `now - last_busy_at ≥ idle_stop_minutes`: CAS `connected → draining` (actor hub, reason `idle`), then `worker_stop`. The bridge drains (C3) and its disconnect moves the record to `sleeping`.
  - A `worker_stop` failure is logged with a fixed kind. The next sweep retries while the record is still `draining` and the bridge still live. The Worker's silence backstop remains.
- **Max uptime:** a record `connected` or `draining` since its move to `starting` more than 12 h ago is drained the same way, with reason `max_uptime`.
- New work arriving while `draining` waits (C4: `remote_bridge_draining`) and starts the bridge again after it sleeps.

### 3.2 Usage metering
- `usage_hours(owner, month)` is computed from the audit rows: open intervals at each move into `starting`, closed at each move into `sleeping`, `disabled` or `needs_reenroll`.
  - An interval still open counts up to now.
  - Intervals are split at month boundaries (UTC).
- `remote_bridge_usage (owner_user_id, month, seconds, alerted_80, updated_at)` caches the total. It is recomputed on every transition and every sweep for active records, so `GET /remote-bridge/usage` is a single row read.
- **Answer of `GET /remote-bridge/usage`:** `{month, hours, limit_hours, percent, running_agents, concurrency_cap, alerted}`.

### 3.3 Monthly limit
- `remote_limit(owner)` answers no when `usage_hours(current month) ≥ monthly_hour_limit`. It is wired into C4's hook (launch and dispatch) and called by `POST /remote-bridge/start` (C6) before `ensure_started`.
- **Reached while running:** the sweep drains the bridge (reason `limit_reached`), and every task waiting on it shows `remote_limit_reached` with **Raise limit** (opens Settings) and **Wait** (dismisses until the next month or until the limit is raised).
  - Running agents are stopped by the drain. Their work is pushed or reported by C3.6, so the tasks are not lost.
- **Raising the limit** (`PUT /remote-bridge/settings`) re-runs placement (`on_bridge_placement_changed`), so waiting tasks dispatch.

### 3.4 Concurrency cap
- Placement on the remote bridge (C4's launch and dispatch paths) refuses a new instance when `active_instance_count_for_bridge ≥ concurrency_cap`. The reason is `remote_concurrency_cap`: the task waits, with no card; it is a normal queue.
- Existing instances are never stopped for the cap.
- The cap counts on the remote bridge only; local bridges are unchanged.

### 3.5 80% alert
- When usage first crosses `alert_percent` (default 80) in a month, the hub raises one attention card for the owner ("Your cloud bridge has used 8 of 10 hours this month") and sets `alerted_80`.
- No second card that month. Raising the limit re-arms it if usage is below the new threshold.

### 3.6 Kill switch (operator)
- `HEIMDALL_REMOTE_BRIDGES_PAUSED` (config, read at start) and an admin route `POST /api/v1/admin/remote-bridges/pause {paused}` (admin session only, audited). The value is stored in a hub settings row, so a restart keeps it.
- When paused:
  - `ensure_started` answers `Not_Configured` with failure kind `paused`. C4 shows "Cloud bridges are paused on this hub".
  - The sweep drains every connected remote bridge (reason `paused`).
- Unpausing re-runs placement.

## 4. Increments
| # | Task | Scope | Tests (named, timer tests use the fixture clock) | Depends · stop |
|---|---|---|---|---|
| **5.1** | **Usage metering and the usage route** | `service/remote_bridge/usage.odin` (intervals from the audit, month split, cache table); migration; `GET /remote-bridge/usage`; recompute on transition and sweep | `usage matches start/stop timestamps (one start, two starts, an open interval)` · `an interval across a month boundary is split` · `disabled and needs_reenroll close the interval` · `a start that failed (starting → sleeping) counts its starting time` · `usage route returns the cached row for the owner only` | C1, C7a, C6.1 (settings table; if not merged, 5.1 creates it from the C6 plan's schema and C6.1 reuses it). |
| **5.2** | **Idle stop and max uptime** | `idle_sweep` after `reconcile_all`; `last_busy_at` column; busy signals (instances, leases, MCP hook); `connected → draining` + `worker_stop`; retry on stop failure | `idle for 5 min (no instance, no lease) → draining and one Worker stop` · `an active instance or lease keeps it connected and refreshes last_busy_at` · `idle_stop_minutes from settings is honoured` · `stop failure is retried on the next sweep, not looped` · `max uptime drains after 12 h even when busy` · `draining → sleeping on disconnect (existing sync)` · `the MCP hook keeps it busy when set` | 5.1. Stop and ask if a running coordinator (until C9) makes idle stop never fire in the C10 scenario. |
| **5.3** | **Monthly limit, concurrency cap and the 80% alert** | `remote_limit` wired into C4's hook and `POST /remote-bridge/start`; drain on reaching the limit; `remote_limit_reached` card actions; `remote_concurrency_cap` reason; alert card; re-placement on a settings change | `limit reached refuses the next start (no Worker call) with the card` · `limit reached while running drains the bridge and tasks show Raise limit / Wait` · `raising the limit dispatches waiting tasks` · `concurrency cap queues the third agent and launches it when one ends` · `the cap never stops a running instance` · `80% alert raised once per month; re-armed by a raise` | 5.2, C4.2 (the hook's call sites). Stop and ask if C4.2 has not landed the hook (5.3 would then add the call sites itself). |
| **5.4** | **Kill switch** | config + admin route + settings row; `ensure_started` paused branch; sweep drains | `paused refuses every new start (no Worker call), for every owner` · `paused drains connected remote bridges` · `pause survives a hub restart` · `only an admin session can pause; the change is audited` · `unpause re-runs placement` | 5.2. |

**Dependencies:** 5.1 → 5.2 → 5.3, and 5.2 → 5.4. C6.5 depends on 5.1 (the usage route) and 5.3 (the limit card actions).

**C5's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| idle and limit behaviour covered by timer tests | 5.2, 5.3 |
| usage metering matches start/stop timestamps | 5.1 |
| kill switch refuses new starts | 5.4 |

## 5. Risks
- **Coordinators before C9** keep a remote bridge busy, so idle stop may not fire for a chain with a running coordinator. 5.2 states it; C9 fixes it.
- **The kill switch meaning** is assumed to be operator-wide (§1). If the user meant a per-account switch, 5.4 becomes a per-owner flag with the same tests.
- **Usage from audit rows** depends on every lifecycle move being audited, which C1's trigger guarantees.
