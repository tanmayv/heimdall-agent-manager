-- C5.1 (plan docs/plans/c5-idle-limits-increments.md §3.1, §3.4; shared rules
-- docs/plans/cloud-shared-rules.md §1, reserved there as 400): metering, settings and
-- the columns C5.2-C5.4 drive.
--
-- remote_bridge_runs: one row per metered container run. A run is open (ended_at NULL)
-- while the Worker reports the owner's container starting, running or draining. The
-- unix-second columns carry the same instants as the RFC 3339 ones and serve the
-- time-ranged usage read; usage never comes from remote_bridge_transitions.
--   start_kind  starting | reconnect | status_running
--   end_kind    stopped | stop_failed | status_unknown ('' while open)
-- At most one open run per owner: a unique partial index, so a second open is a no-op.
--
-- remote_bridge_settings: the owner's limits (C6.5's routes call settings_put; no
-- limit lives only in the UI). No row means the defaults: idle stop 5 min, 10 h a
-- month, 2 concurrent leased agents, alert at 80 %. alerted_month is the UTC month
-- ('YYYY-MM') whose alert was raised, '' when none (C5.3).
--
-- remote_bridges gains:
--   last_busy_at       RFC 3339, the idle clock (C5.2)
--   hold_reason        '' | user_stop | limit | paused (set by drain, read only
--                      through admission; C5.2)
--   stop_requested_at  RFC 3339, set by stop_unconnected until the container stops
--   stop_failed_at     RFC 3339, the stop kept failing for 10 min (never last_error)
BEGIN IMMEDIATE;

CREATE TABLE remote_bridge_runs (
  run_id INTEGER PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  started_at TEXT NOT NULL,
  started_unix INTEGER NOT NULL,
  ended_at TEXT,
  ended_unix INTEGER,
  start_kind TEXT NOT NULL CHECK (start_kind IN ('starting', 'reconnect', 'status_running')),
  end_kind TEXT NOT NULL DEFAULT '' CHECK (end_kind IN ('', 'stopped', 'stop_failed', 'status_unknown')),
  CHECK ((ended_at IS NULL) = (ended_unix IS NULL)),
  CHECK (ended_unix IS NULL OR ended_unix >= started_unix)
);
CREATE INDEX remote_bridge_runs_owner_started ON remote_bridge_runs(owner_user_id, started_unix);
CREATE UNIQUE INDEX remote_bridge_runs_one_open ON remote_bridge_runs(owner_user_id) WHERE ended_at IS NULL;

CREATE TABLE remote_bridge_settings (
  owner_user_id TEXT PRIMARY KEY,
  idle_stop_minutes INTEGER NOT NULL DEFAULT 5,
  monthly_hour_limit INTEGER NOT NULL DEFAULT 10,
  concurrency_cap INTEGER NOT NULL DEFAULT 2,
  alert_percent INTEGER NOT NULL DEFAULT 80,
  alerted_month TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL
);

ALTER TABLE remote_bridges ADD COLUMN last_busy_at TEXT NOT NULL DEFAULT '';
ALTER TABLE remote_bridges ADD COLUMN hold_reason TEXT NOT NULL DEFAULT '' CHECK (hold_reason IN ('', 'user_stop', 'limit', 'paused'));
ALTER TABLE remote_bridges ADD COLUMN stop_requested_at TEXT NOT NULL DEFAULT '';
ALTER TABLE remote_bridges ADD COLUMN stop_failed_at TEXT NOT NULL DEFAULT '';

COMMIT;
