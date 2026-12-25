-- C5.4 (plan docs/plans/c5-idle-limits-increments.md §3.7): the hub operator's kill
-- switch for cloud bridges. One row (id 1). paused = 1 refuses every owner's new work
-- (admission 'paused'), and the monitor drains connected and stops sleeping running
-- containers. Written only by `ham-hub remote-bridges pause|resume` on the hub host
-- (no HTTP route); the hub reads it every sweep. version moves on every operator
-- write, the per-account pause and resume included, so a running hub sees a change
-- made by the CLI process and re-runs placement. HEIMDALL_REMOTE_BRIDGES_PAUSED=1
-- forces paused whatever the row says; the hub records whether it runs forced in
-- env_forced (written by its sweep), so the CLI, another process with its own
-- environment, refuses resume and reports the force.
--
-- remote_bridge_paused_owners is the per-account pause (`--owner`): a row per paused
-- account, whatever its record's state (or none yet). It is separate from
-- remote_bridges.hold_reason, so pausing never overwrites the owner's own Stop or the
-- limit hold, and resume never lifts them.
BEGIN IMMEDIATE;

CREATE TABLE hub_remote_bridge_switch (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  paused INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0, 1)),
  version INTEGER NOT NULL DEFAULT 1,
  env_forced INTEGER NOT NULL DEFAULT 0 CHECK (env_forced IN (0, 1)),
  actor TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL DEFAULT ''
);
INSERT INTO hub_remote_bridge_switch (id) VALUES (1);

CREATE TABLE remote_bridge_paused_owners (
  owner_user_id TEXT PRIMARY KEY,
  actor TEXT NOT NULL DEFAULT '',
  paused_at TEXT NOT NULL
);

COMMIT;
