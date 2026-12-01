-- Apps & Scripts, owner-only. Every child repeats owner_user_id and references its parent by
-- (id, owner), so a row can never hang under another owner's app.
CREATE TABLE IF NOT EXISTS apps (
    app_id TEXT PRIMARY KEY CHECK (app_id != ''),
    owner_user_id TEXT NOT NULL CHECK (owner_user_id != ''),
    project_id TEXT NOT NULL REFERENCES projects(project_id),
    slug TEXT NOT NULL CHECK (slug != ''),
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    state TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active', 'archived')),
    manifest_path TEXT NOT NULL,
    release_kind TEXT NOT NULL CHECK (release_kind IN ('branch', 'tag')),
    release_ref TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    UNIQUE (owner_user_id, slug),
    UNIQUE (app_id, owner_user_id)
);
CREATE INDEX IF NOT EXISTS apps_project ON apps(project_id);

CREATE TABLE IF NOT EXISTS app_envs (
    env_id TEXT PRIMARY KEY CHECK (env_id != ''),
    app_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    name TEXT NOT NULL CHECK (name IN ('prod', 'dev')),
    url_label TEXT NOT NULL UNIQUE CHECK (url_label != ''),
    desired_state TEXT NOT NULL CHECK (desired_state IN ('stopped', 'running')),
    desired_changed_by_kind TEXT NOT NULL,
    desired_changed_by_id TEXT NOT NULL CHECK (desired_changed_by_id != ''),
    desired_changed_at TEXT NOT NULL,
    created_at TEXT NOT NULL,
    UNIQUE (app_id, name),
    UNIQUE (env_id, owner_user_id),
    UNIQUE (env_id, app_id, owner_user_id),
    FOREIGN KEY (app_id, owner_user_id) REFERENCES apps(app_id, owner_user_id)
);

CREATE TABLE IF NOT EXISTS app_bindings (
    env_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    role TEXT NOT NULL CHECK (role != ''),
    bridge_id TEXT NOT NULL CHECK (bridge_id != ''),
    updated_at TEXT NOT NULL,
    PRIMARY KEY (env_id, role),
    FOREIGN KEY (env_id, owner_user_id) REFERENCES app_envs(env_id, owner_user_id)
);

CREATE TABLE IF NOT EXISTS app_versions (
    version_id TEXT PRIMARY KEY CHECK (version_id != ''),
    app_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    number INTEGER NOT NULL CHECK (number > 0),
    source_ref TEXT NOT NULL DEFAULT '',
    commit_sha TEXT NOT NULL CHECK (commit_sha != ''),
    manifest_hash TEXT NOT NULL CHECK (manifest_hash != ''),
    created_at TEXT NOT NULL,
    UNIQUE (app_id, number),
    UNIQUE (version_id, app_id),
    FOREIGN KEY (app_id, owner_user_id) REFERENCES apps(app_id, owner_user_id)
);

-- Volumes belong to the environment. No run, process or app removal reaches them: the
-- reference restricts, and only an explicit state change marks one deleted.
CREATE TABLE IF NOT EXISTS app_volumes (
    volume_id TEXT PRIMARY KEY CHECK (volume_id != ''),
    env_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    name TEXT NOT NULL CHECK (name != ''),
    bridge_id TEXT NOT NULL CHECK (bridge_id != ''),
    state TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    FOREIGN KEY (env_id, owner_user_id) REFERENCES app_envs(env_id, owner_user_id) ON DELETE RESTRICT
);
-- A deleted volume is a tombstone, so its name can be used again.
CREATE UNIQUE INDEX IF NOT EXISTS app_volumes_live_name
    ON app_volumes(env_id, name) WHERE state != 'deleted';

-- started_by_* is the acting principal; owner_user_id is who owns the app. script names the script
-- this run is; '' is the app itself.
CREATE TABLE IF NOT EXISTS app_runs (
    run_id TEXT PRIMARY KEY CHECK (run_id != ''),
    app_id TEXT NOT NULL,
    env_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    version_id TEXT,
    script TEXT NOT NULL DEFAULT '',
    source TEXT NOT NULL CHECK (source IN ('published', 'dev')),
    commit_sha TEXT NOT NULL DEFAULT '',
    dirty INTEGER NOT NULL DEFAULT 0 CHECK (dirty IN (0, 1)),
    status TEXT NOT NULL,
    inputs_json TEXT NOT NULL DEFAULT '{}'
        CHECK (CASE WHEN json_valid(inputs_json) THEN json_type(inputs_json) = 'object' ELSE 0 END),
    exit_code INTEGER,
    started_by_kind TEXT NOT NULL,
    started_by_id TEXT NOT NULL CHECK (started_by_id != ''),
    created_at TEXT NOT NULL,
    started_at TEXT NOT NULL DEFAULT '',
    finished_at TEXT NOT NULL DEFAULT '',
    CHECK ((source = 'published' AND version_id IS NOT NULL AND commit_sha != '' AND dirty = 0)
        OR (source = 'dev' AND version_id IS NULL)),
    UNIQUE (run_id, owner_user_id),
    FOREIGN KEY (env_id, app_id, owner_user_id) REFERENCES app_envs(env_id, app_id, owner_user_id),
    FOREIGN KEY (version_id, app_id) REFERENCES app_versions(version_id, app_id)
);
CREATE INDEX IF NOT EXISTS app_runs_env ON app_runs(env_id, created_at);
CREATE INDEX IF NOT EXISTS app_runs_version ON app_runs(version_id);

CREATE TABLE IF NOT EXISTS app_processes (
    process_id TEXT PRIMARY KEY CHECK (process_id != ''),
    run_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    name TEXT NOT NULL CHECK (name != ''),
    role TEXT NOT NULL,
    bridge_id TEXT NOT NULL CHECK (bridge_id != ''),
    session_id TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL,
    restart_count INTEGER NOT NULL DEFAULT 0 CHECK (restart_count >= 0),
    exit_code INTEGER,
    started_at TEXT NOT NULL DEFAULT '',
    finished_at TEXT NOT NULL DEFAULT '',
    UNIQUE (run_id, name),
    UNIQUE (process_id, run_id, name, owner_user_id),
    FOREIGN KEY (run_id, owner_user_id) REFERENCES app_runs(run_id, owner_user_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS app_endpoints (
    process_id TEXT PRIMARY KEY,
    run_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    service TEXT NOT NULL,
    bridge_id TEXT NOT NULL CHECK (bridge_id != ''),
    protocol TEXT NOT NULL CHECK (protocol IN ('http', 'tcp')),
    port INTEGER NOT NULL CHECK (port BETWEEN 1 AND 65535),
    generation INTEGER NOT NULL CHECK (generation > 0),
    updated_at TEXT NOT NULL,
    UNIQUE (run_id, service),
    FOREIGN KEY (process_id, run_id, service, owner_user_id)
        REFERENCES app_processes(process_id, run_id, name, owner_user_id) ON DELETE CASCADE
);
