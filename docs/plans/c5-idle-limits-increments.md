# C5 delivery plan: idle stop, limits, usage metering and the kill switch

*Chain `chain_18f24b0d15a4b5c8` · 2026-12-22 · **rev 6** · plan task `task_18f38eb839955335` · C5 `task_18f3447151a9ac09` · REQ-CLD-4/5 · P-cloud2 rev 3 §5 and §7, P-cloud3 §4.4 · C1 and C2 rev 3 plans · **shared rules: `docs/plans/cloud-shared-rules.md`** (this branch carries the C6 plan branch's version of it plus this round's edits) · reviewed increments, each verified by Spec Reviewer (Fable).*

**Rev 6** answers round 5:
- 5.2 reads the enrolment marker through a seam (`enrol_marker(owner)`) that answers "no marker" until C6.1's migration 402 exists. Its marker tests use a stub, and the increment that lands second wires the real columns. There is a stop condition (§4).
- An expired marker is no exemption, for any state. A `disabled` record's container is C6.1's to destroy; a `needs_reenroll` record's container gets `stop_unconnected(.Reenroll)` from the monitor (both idempotent). The 5.2 tests are split accordingly.
- The 10-minute bound for a `disabled` record starts at the latest of the move to `disabled`, the marker's expiry and the run's `started_at`, and `ended_at` is never before `started_at`.

**Rev 5** answered round 4:
- **An enrolment marker exempts the container from every stop and destroy by the monitor.** While an Enable or Set up again ceremony has an unexpired marker (C6.1), the record is `disabled` or `needs_reenroll`, and its container is metered only. C6.1's cancel, takeover and expiry pass own that container (§3.2).
- **One owner for the destroy retry: C6.1's expiry pass** (C6 §3.3), which also clears `destroy_pending`. C5 drops its `disabled` row: for a `disabled` record it only meters and closes the run (§3.2; shared rules §2).
- The acceptance mapping gives metering to 5.1 and 5.2.

**Rev 4** answered round 3:
- a container still running under a `needs_reenroll` record is stopped (`stop_unconnected(.Reenroll)`), and a `disabled` one is destroyed (rev 5: the `disabled` case moved to C6.1's destroy retry). Their runs close, and polling ends, so the monitor never keeps a container alive (§3.2);
- a failed start switches the monitor to prompt reads, so its run closes within 10 s (§3.1);
- shared rules §2: `drain`'s callers are back under `drain`, and `stop_unconnected` names its only caller;
- the C4 plan says C5.2 (not C5.1) makes holds real;
- 5.1's tests drive `runs.odin` through a fixture. The pace tests moved to 5.2, and 5.1 has a stop condition.

**Rev 3** answered round 2:
- holds are real in the same increment that sets them (5.2), and the pause lives in 5.4 (§3.4);
- a second, legal stop path for a container with no connection (shared rules §2, §3.2);
- run end times with a stated bound (§3.1);
- stop and status failures close runs (§3.1);
- activity signals for lease-less work (§3.3);
- files per increment;
- `enrolled: false` is handled;
- the minor points.

**Rev 2** answered round 1: metering from container runs, the Worker status monitor, admission inside `ensure_started`, the idle race, the cap counting leases, ownership, and kill switch details.

## 1. What C5 delivers
- **Idle stop:** a connected remote bridge with nothing active for `idle_stop_minutes` (default 5) is drained and stopped. Idle costs $0.
- **Metering** of the hours a container runs, per owner per calendar month (UTC), within a stated bound of the real start and stop.
- **Holds** (`user_stop`, `limit`, `paused`), the **monthly hour limit** (default 10 h) and the **operator pause**, all enforced through `admission`, so no start path and no remote placement bypasses them.
- **Concurrency cap** (default **2**, as approved in P-cloud2 §7) on agents holding active leases on the remote bridge.
- **80% alert**, once per owner per month.
- **Worker status monitor:** keepalive, `state_lost`, `enrolled: false`, containers the hub did not start, and stops for containers with no connection.
- **Kill switch:** the hub operator's pause of all cloud bridges. *Asked of the user; a per-account switch would be a per-owner `paused` hold with the same mechanics.*

**Not in C5:** the settings and usage UI (C6.5); MCP routing (C7b feeds the MCP busy hook); coordinator sleep (C9).

## 2. Facts from the code
- **Lifecycle:**
  - `ALLOWED_TRANSITIONS` (`service/remote_bridge/service.odin:25-32`): `sleeping → draining` is **not** allowed; `connected → draining` and `draining → connected` are.
  - `transition` writes one audit row per move.
  - `remote_bridge_list_transitions(repo, owner, limit)` has no time range (`repository/iface/remote_bridge_repo.odin:74-77`).
  - `reconcile_all` runs from the reaper every 20 s (`app/reaper.odin:33`, `app/remote_bridge_lifecycle.odin:48`).
- **"Sleeping" means no connection, not a stopped container** (C1 plan). Containers also start without a hub start: Worker enrol (C2 §2.4, C6 Enable) and a rollout restart.
- **Worker:**
  - it stops a container after `HUB_SILENCE_LIMIT_MS` (6 h) of hub silence; `status` counts as activity;
  - `status` returns `state` (`stopped`, `starting`, `running`, `draining`), `start_id`, `boot_verifier`, `enrolled`, `state_lost`, `last_restore` and `generation` (C2 rev 3 §2.1);
  - the drain deadline is 30 s.
- **Busy signals:**
  - taskv2 leases record `bridge_id` at grant (`taskv2/lease.odin:194`);
  - `active_instance_count_for_bridge` counts instances expected active, coordinators included (`agent_service.odin:603-610`);
  - shell streams (`/shells/*/stream`) and agent pane streams;
  - chat delivery to instances;
  - the bridge's agent REST relay (`agent.rest.request`);
  - agent runtime activity events.
- **No admin-session mechanism exists** in `transport/http`.

## 3. Design

### 3.1 Metering: container runs
**Table:** `remote_bridge_runs (owner_user_id, run_id, started_at, ended_at NULL, start_kind, end_kind)`, migration 400, with an index on `(owner_user_id, started_at)` and a **unique partial index allowing one open run per owner**.

**Running** means a Worker `state` of `starting`, `running` or `draining`; `stopped` is not running.

**A run opens** at the first of:
- a move into `starting`;
- a move into `connected` from `sleeping`, `disabled` or `needs_reenroll` (an enrol-started container or a rollout restart);
- a status read answering running.

The monitor also polls owners with an unexpired **enrol marker** (C6.1's columns, once they exist), so an enrol-started container is metered from its first read, not only from its hello. Before C6.1 lands, the gap is bounded by the 10-minute pairing code.

**When a run ends** (`ended_at`):

| How it stops | `ended_at` | `end_kind` | Bound |
|---|---|---|---|
| Hub stop (`drain`, `stop_unconnected`, `destroy`) | time of the first status read answering `stopped`. After a hub stop the monitor reads every 10 s (the shared limiter's floor) until stopped | `stopped` | ≤ stop + drain time + 10 s |
| A disconnect (no hub stop) | the monitor switches to prompt reads (every 10 s for 2 min, then the normal pace); the read answering `stopped` ends it | `stopped` | ≤ 10 s while prompt, ≤ 5 min after |
| `destroy` (C1's disable, or C6.1's Enable, cancel, takeover, expiry pass or destroy retry: none of them C5's) | the first status read answering `stopped`. The monitor reads a `disabled` or `needs_reenroll` owner with an open run at the prompt pace, so no destroy needs to tell C5 | `stopped` | ≤ destroy + 10 s |
| `worker_stop` keeps failing for 10 min | `stop_requested_at` | `stop_failed` | the user is not charged for a hub-side stop failure; an operator log line and the owner card (§3.2, `stop_unconnected`) |
| Status reads failing or rate-limited for 30 min | last confirmed running + 5 min | `status_unknown` | a later read answering running opens a new run |

**Usage:** `usage_seconds(owner, month)` sums the overlap of runs with the month, using a time-ranged read on the runs table; it never uses the transition list.

**A failed start** (`starting → sleeping` with `last_error`, a Worker failure or C7a's start deadline) switches the monitor to **prompt reads**, like a disconnect. Its run then closes at the first read answering `stopped`, **within 10 s**. Only its real starting seconds count. An owner's Retry (`.Now`) or C7b's `.After_Backoff` against a failing Worker adds at most about 10 s per attempt, not 5 min.

**Usage route:** `GET /api/v1/remote-bridge/usage` → `{month, hours, limit_hours, percent, active_leases, concurrency_cap, alerted}`.

### 3.2 Worker status monitor (5.2)
- **When:** every reaper sweep, for each owner whose record is `starting`, `connected` or `draining`, or has an open run, or a pending enrol marker, or `stop_requested_at` set. **A record that is `needs_reenroll` or `disabled` is polled only while it has an unexpired enrol marker (metering only: the ceremony's container, §3.1), an open run, or `stop_requested_at`.** Once the container is stopped (or `stop_failed_at` is set), polling for it ends. The Worker's 6 h silence limit then applies again, and the monitor's own reads never keep an unwanted container alive. A `disabled` record with no unexpired marker whose container still runs (C1's `worker_destroy` failed, or an expired ceremony whose destroy failed) is polled at the prompt pace for at most 10 min. The 10 min start at the **latest** of: the record's move to `disabled`, the marker's `enrol_expires_at`, and the open run's `started_at`. If the container is still running then, its run closes at that same time (`end_kind = stop_failed`; `ended_at` is never before `started_at`), so the user is not charged, and polling ends. C6.1's expiry pass keeps retrying the destroy.
- **Pace:** at most once per 5 min per owner normally; every 10 s while prompt (§3.1). All reads go through the shared limiter (shared rules §4), and they are the keepalive.

| Answer | Action |
|---|---|
| `state_lost: true` | `mark_needs_reenroll(bridge, "state_lost")` (audited) |
| `enrolled: false` while the record is active and names a bridge | `mark_needs_reenroll(bridge, "state_wiped")` (audited; a wiped Durable Object, C2 §2.3) |
| not running | close the open run (§3.1); clear `stop_requested_at` |
| running, record `sleeping` for more than 10 min | `stop_unconnected(owner, .Orphan)` |
| running, record `disabled` or `needs_reenroll` **with an unexpired enrol marker** (an Enable or Set up again ceremony, C6 §3.2) | **meter only**: open the run at the first running read; never stop or destroy. C6.1's cancel, takeover and expiry pass own this container: the expiry pass CAS-clears the marker and destroys it, never the monitor |
| running, record `needs_reenroll` with **no** unexpired marker (`mark_needs_reenroll` makes no Worker call, C1) | `stop_unconnected(owner, .Reenroll)` at once, then prompt reads until `stopped` |
| running, record `disabled` with **no** unexpired marker (C1's `worker_destroy` failed) | **no Worker call from C5**. The destroy retry belongs to C6.1's expiry pass (shared rules §2). Prompt reads close the run at the first `stopped` answer, or at the disable time after 10 min (above) |
| running while held, paused or over the limit, record `connected` | `drain(owner, <reason>)` |
| running while held, paused or over the limit, record `sleeping` | `stop_unconnected(owner, <reason>)` |
| running while held, record `starting` | nothing yet: it is drained when it connects, or stopped by `stop_unconnected` after C7a's start deadline moves it to `sleeping` |

**`stop_unconnected`** (shared rules §2): `worker_stop`, no transition, an audit row `stop:<reason>`, and `stop_requested_at`. Reasons: `orphan`, `held`, `paused`, `limit_reached`, `reenroll`. It is retried each sweep while the container still runs, for up to 10 min; then `stop_failed_at` is set. That is a separate field, never `last_error`, so C4's `.Never_After_Failure` and its start-failure card are not triggered. An owner card says "Your cloud bridge could not be stopped", and polling stops; the Worker's 6 h silence limit is the backstop.

### 3.3 Idle stop (5.2)
**Busy** means any of:
- a taskv2 lease with this `bridge_id` in an active work or review phase;
- a C4 pending start, or a grant being sent;
- an open shell stream **or agent pane stream** on the bridge;
- a Claude login in progress (C6.3);
- an MCP request in the window (C7b's hook);
- **activity from an instance on this bridge**: a chat message delivered to or sent by it, an agent REST relay call from it, or an agent runtime activity event. These call `note_remote_bridge_activity(bridge_id)`, which bumps `last_busy_at`.

So an active coordinator answering the user, or a user-launched instance mid-turn, keeps the bridge up. An **idle** coordinator or instance (no activity for the window) does not: the drain stops it, and the existing wake path (`on_bridge_hello` re-sends wake grants) restarts it on its next notice.

**`last_busy_at` starts at now** on every move into `starting` or `connected` (hello), so a bridge that just connected gets the full idle window.

**Atomic decision:**
1. When not busy for `idle_stop_minutes`, `drain` does CAS `connected → draining`.
2. It re-checks busy. If busy, it moves `draining → connected` and does not stop.
3. Then it calls `worker_stop`.

**The grant side:** C4's grant path re-reads the record **inside its write unit of work** (next to the cap check) and refuses unless the record is `connected` (or the C4 waiting states). A grant that read `connected` before the CAS but commits after it is therefore refused and requeued.

**Max uptime:** 12 h from the run's start, even when busy. It drains with reason `max_uptime`, and C3.6 pushes the WIP.

### 3.4 Holds, admission and the limit
- **5.2: holds.** `drain(owner, reason)` (shared rules §2) sets `hold_reason` for `user_stop`, `limit_reached` and `paused`. `set_hold` / `clear_hold` write the column and an audit row. **`admission` reads holds in the same increment.** So after 5.2 a held bridge is never restarted by `on_changed`, and C6.5's Stop now test can pass on 5.2.
- **5.3: the usage limit.** `admission` adds `usage ≥ monthly_hour_limit → limit_reached`. Reaching it while running means `drain(.Limit_Reached)` (or `stop_unconnected`), and the drain's WIP push (C3.6) is the checkpoint. If C3.6 is not merged, 5.3 refuses new work only (stop condition). Tasks show C4's `remote_limit_reached` card; **Raise limit** opens C6.5's settings form, and **Wait** dismisses the card.
- **Settings writes** go through `remote_bridge.settings_put(owner, settings)` (5.1: validate and store). 5.3 extends it: a raise above usage runs `clear_hold(.Limit)`, re-arms the alert and re-runs placement. C6.5's `PUT /remote-bridge/settings` calls it and never writes the table directly.
- **Month rollover:** the sweep clears `limit` holds at the first sweep of a new month.
- **Every caller of `ensure_started`** is covered by `admission` inside it, and every new remote placement by C4's calls (shared rules §3). C6's Enable calls `admission` too.

### 3.5 Concurrency cap (5.3)
- **Counted:** agents holding an active work or review lease on the remote bridge, including a coordinator if it holds one. Waiting claims are excluded, and a waiting claim that returns to active passes the same check on its re-grant.
- **Default 2** (P-cloud2 §7): a worker plus its reviewer fits.
- **Not counted, by intent:** instances without a lease (for example a user's conversation). They are bounded by the hour limit, not the cap.
- **Atomic:** the check runs in the grant's write unit of work, beside the record re-read (§3.3).
- A queued task shows `remote_concurrency_cap` with an informational card.

### 3.6 80% alert (5.3)
One attention card when usage first crosses `alert_percent` in a month (`alerted` on the month's row); a raise re-arms it.

### 3.7 Kill switch (5.4)
- **Setting it:** `ham-hub remote-bridges pause|resume`, a hub CLI command on the hub host, writes the `hub_remote_bridge_switch` row (migration 401). There is no HTTP route.
- **Env force:** `HEIMDALL_REMOTE_BRIDGES_PAUSED=1` forces paused, and the CLI cannot resume while it is set.
- **The row** is read every sweep.
- **When paused:**
  - `admission` refuses every owner (`paused`);
  - C6's Enable is refused;
  - the monitor drains every connected remote bridge (including later hellos), and stops sleeping ones with a running container (`stop_unconnected(.Paused)`).
- **Resume** re-runs placement.

## 4. Increments
| # | Task | Scope (files) | Tests (named; timer tests use the fixture clock) | Depends · stop |
|---|---|---|---|---|
| **5.1** | **Runs, metering, usage route, settings** | migration `400_remote_bridge_runs_settings.sql` (runs + unique open-run index, settings, `last_busy_at`, `hold_reason`, `stop_requested_at`, `stop_failed_at`); `repository/iface/remote_bridge_repo.odin` + `repository/sqlite/remote_bridge_repo_sqlite.odin` (runs, time-ranged usage, settings); `service/remote_bridge/runs.odin` (open/close rules, usage); `service/remote_bridge/settings.odin` (`settings_put`, validation); `transport/http/remote_bridge_handlers.odin` (`GET /api/v1/remote-bridge/usage`) + `app/wiring.odin` | Tests drive `runs.odin` through a fixture that feeds it transitions, status answers and stop events directly (no monitor yet): `a run opens on starting and closes at the first stopped answer` · `an enrol-started container is metered from its first running answer` · `a reconnect without a hub start is metered` · `a running answer after a disconnect keeps the run open` · `a run across a month boundary is split` · `usage is right with more transitions than one page` · `only one open run per owner` · `settings_put validates ranges` · `usage route returns the owner's month only`. **Until 5.2 lands, nothing closes a run in a real hub** (feat only; nothing ships). | C1, C7a, C3.2 (status reader). Stop and ask if C3.2's `read_status` is not merged, or if the open-run index cannot be a unique partial index on the hub's SQLite. |
| **5.2** | **Monitor, `stop_unconnected`, idle stop, `drain`, holds in admission, max uptime** | `service/remote_bridge/monitor.odin` (status table, prompt reads, run closing, `enrolled: false`), `service/remote_bridge/drain.odin` (`drain`, `stop_unconnected`, `set_hold`, `clear_hold`, admission holds), `service/remote_bridge/idle.odin` (busy signals, `note_remote_bridge_activity`, atomic decision); activity call sites (chat delivery, agent REST relay, stream handlers, runtime activity); `app/reaper.odin` hook after `reconcile_all`; C4's grant-path record re-read in `service/taskv2/lease.odin` | `a connected bridge is polled within the silence limit` · `usage matches start/stop timestamps within 10 s for a hub stop` · `a disconnect does not close the run while the container runs, and closes it within 10 s of the stop` · `a failed start closes its run within 10 s` · `a container running under needs_reenroll (no marker) is stopped, its run closes and polling ends` · `a container running under an unexpired enrol marker (disabled or needs_reenroll) is metered and is not stopped or destroyed by the monitor` · `disabled, marker expired: the monitor makes no Worker call; C6.1's expiry pass destroys it (fake), and the run closes at the stopped read` · `needs_reenroll, marker expired: the monitor calls stop_unconnected(.Reenroll) once; a concurrent destroy by C6.1's expiry pass (fake) is harmless; the run closes at the stopped read` · `a disabled record with a running container gets no Worker call from the monitor; its run closes at the stopped read, or at the disable time after 10 min with polling ended` · `state_lost moves the record to needs_reenroll` · `enrolled:false for an active record moves it to needs_reenroll` · `a sleeping record with a running container is stopped by stop_unconnected (no transition, audited)` · `a starting held record is drained when it connects` · `stop failure for 10 min sets stop_failed_at (not last_error), closes the run at stop_requested_at, raises the card and stops polling` · `status reads failing for 30 min close the run at last running + 5 min` · `idle 5 min → draining then one Worker stop` · `a bridge that just connected gets the full idle window` · `an active coordinator (chat activity) keeps the bridge up; an idle one does not` · `an open terminal, an open agent pane or a login in progress keeps it up` · `a lease granted during the idle decision is not drained, including a grant that commits after the re-check` · `drain sets user_stop / limit / paused holds and admission refuses while held` · `a held bridge is not restarted by on_changed after draining → sleeping` · `max uptime drains after 12 h even when busy` · `a drained coordinator is woken by its next notice after the restart` | 5.1, C4.2a (pending start, grant path), C6.3 or a stub for the login signal, **C6.1's enrolment marker (migration 402) or the seam below**. The monitor reads the marker only through `remote_bridge.enrol_marker(owner) -> (set, expires_at)`, which answers "no marker" until 402 exists. The two marker tests use a stub for it. **Whichever of 5.2 and C6.1 lands second wires the seam to `remote_bridges.enrol_nonce` / `enrol_expires_at`**, with a test that a real marker exempts the container. Stop and ask if a drained coordinator is not woken by its next notice, or if C6.1 changes what the marker means (anything beyond a nonce plus an expiry). |
| **5.3** | **Usage limit, cap, alert** | `service/remote_bridge/admission.odin` (limit), `settings.odin` (raise → `clear_hold`, re-arm), month rollover in the sweep; the cap in `service/taskv2/lease.odin` (grant write UoW); `remote_concurrency_cap` reason and card | `no caller of ensure_started starts over the limit` (C4, C6 start, login, Retry, C7b stub) · `placement on a connected bridge over the limit is refused` · `a running task is not stopped by the limit until the drain` · `limit reached while running drains, holds, and tasks show Raise limit / Wait` · `raising the limit clears the hold and dispatches waiting tasks` · `a new month clears the limit hold` · `a worker and its reviewer complete a task at the default cap of 2` · `a waiting claim returning to active passes the cap check` · `two concurrent dispatches at cap − 1 launch one` · `80% alert once per month; re-armed by a raise` | 5.2, C4.2b. Stop and ask if C3.6 is not merged (then the limit refuses new work only). |
| **5.4** | **Kill switch** | migration `401_hub_remote_bridge_switch.sql`; `service/remote_bridge/pause.odin`; `src/hub/main.odin` (`remote-bridges pause|resume` subcommand); admission `paused`; monitor drain and stop of all | `paused refuses every start, for every owner` · `enable is refused while paused` · `paused: a hello from a container the hub did not start is drained` · `paused: a sleeping record with a running container is stopped` · `pause during starting stops the container when it connects` · `env-forced pause cannot be resumed by the CLI` · `pause survives a restart` · `resume re-runs placement` | 5.2 (holds and admission). Stop if the user chooses a per-account switch (then a per-owner hold with the same tests). |

**Dependencies:** 5.1 → 5.2 → 5.3, and 5.2 → 5.4. C6.1 needs nothing from C5 (its marker is 402). 5.2 reads that marker through a seam, and the later of 5.2 and C6.1 wires it to the real columns. C6.5 needs 5.2 (holds, `drain`) and 5.3 (limit, settings).

**C5's acceptance mapping:**

| Acceptance item | Increments |
|---|---|
| idle and limit behaviour covered by timer tests | 5.2, 5.3 |
| usage metering matches start/stop timestamps | 5.1 (run rules, fixture-fed), 5.2 (real monitor reads; bounded as in §3.1) |
| kill switch refuses new starts | 5.4 |

## 5. For the user (via the coordinator)
- **The concurrency cap stays at the approved default of 2.** It counts only agents doing task work (holding a lease), so a worker and its reviewer fit; conversations you start are bounded by the hour limit instead.
- **A hub-side stop failure is not charged** to your hours; the run is closed at the time the hub asked it to stop.
- **The kill-switch meaning** is still open (asked).

## 6. Risks
- **The coordinator wake after a drain** relies on the existing wake path before C9; 5.2 has a stop condition.
- **Status reads cost Worker calls:** once per 5 min per active owner, every 10 s only briefly after a stop, all inside the shared limiter.
- **The monitor must not be a keepalive for a container nobody wants.** Reads count as hub activity for the Worker's 6 h silence limit. So polling a `needs_reenroll`, `disabled` or `stop_failed` owner ends once its container is stopped or the stop has failed (§3.2).
