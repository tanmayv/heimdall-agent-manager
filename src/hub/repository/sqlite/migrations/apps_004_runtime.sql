-- What the reconciler needs to converge a run. desired is the durable intent: 'stopped' stays until
-- the run is finished, whatever is offline. A run is open while finished_at is ''; a failed run stays
-- open until none of its processes is left. reason says why a run is blocked, degraded or failed.
ALTER TABLE app_runs ADD COLUMN desired TEXT NOT NULL DEFAULT 'running' CHECK (desired IN ('running', 'stopped'));
ALTER TABLE app_runs ADD COLUMN stopped_by_kind TEXT NOT NULL DEFAULT '';
ALTER TABLE app_runs ADD COLUMN stopped_by_id TEXT NOT NULL DEFAULT '';
ALTER TABLE app_runs ADD COLUMN bridge_id TEXT NOT NULL DEFAULT '';
ALTER TABLE app_runs ADD COLUMN reason TEXT NOT NULL DEFAULT '';
ALTER TABLE app_runs ADD COLUMN reason_detail TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS app_runs_open ON app_runs(created_at) WHERE finished_at = '';
-- One app run per environment is meant to be running. Script runs are not limited.
CREATE UNIQUE INDEX IF NOT EXISTS app_runs_one_app
    ON app_runs(env_id) WHERE script = '' AND desired = 'running' AND status != 'failed' AND finished_at = '';

-- generation counts the starts of a process. It is stored before each start is sent.
ALTER TABLE app_processes ADD COLUMN generation INTEGER NOT NULL DEFAULT 0 CHECK (generation >= 0);
ALTER TABLE app_processes ADD COLUMN unhealthy_since TEXT NOT NULL DEFAULT '';

-- What a bridge reported about a prepared commit: names, needs, inputs. Never a command.
CREATE TABLE IF NOT EXISTS app_packages (
    app_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    commit_sha TEXT NOT NULL CHECK (commit_sha != ''),
    manifest_hash TEXT NOT NULL,
    package_json TEXT NOT NULL CHECK (json_valid(package_json)),
    updated_at TEXT NOT NULL,
    PRIMARY KEY (app_id, commit_sha),
    FOREIGN KEY (app_id, owner_user_id) REFERENCES apps(app_id, owner_user_id)
);
