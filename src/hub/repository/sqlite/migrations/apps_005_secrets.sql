-- App secrets as vault ciphertext, which the Hub cannot open. One row per environment and name for
-- ever: every change is the next version, and only the current ciphertext is kept. sealed = '' means
-- it was removed. With source_secret_id the row is a reference to another app's secret of the same
-- owner, and sealed is the owner's sealed reference.
CREATE TABLE IF NOT EXISTS app_secrets (
    secret_id TEXT PRIMARY KEY CHECK (secret_id != ''),
    env_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    name TEXT NOT NULL CHECK (name != ''),
    source_secret_id TEXT,
    version INTEGER NOT NULL CHECK (version > 0),
    sealed TEXT NOT NULL CHECK (sealed = '' OR sealed LIKE 'vault:v2:%'),
    changed_by_kind TEXT NOT NULL,
    changed_by_id TEXT NOT NULL CHECK (changed_by_id != ''),
    created_at TEXT NOT NULL,
    changed_at TEXT NOT NULL,
    UNIQUE (env_id, name),
    UNIQUE (secret_id, owner_user_id),
    CHECK (source_secret_id IS NULL OR source_secret_id != secret_id),
    FOREIGN KEY (env_id, owner_user_id) REFERENCES app_envs(env_id, owner_user_id),
    FOREIGN KEY (source_secret_id, owner_user_id) REFERENCES app_secrets(secret_id, owner_user_id)
);

-- Which version of which secret a run was sent, recorded before it is sent. Never a value.
CREATE TABLE IF NOT EXISTS app_run_secrets (
    run_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    name TEXT NOT NULL CHECK (name != ''),
    secret_id TEXT NOT NULL,
    version INTEGER NOT NULL CHECK (version > 0),
    used_at TEXT NOT NULL,
    PRIMARY KEY (run_id, name, secret_id, version),
    FOREIGN KEY (run_id, owner_user_id) REFERENCES app_runs(run_id, owner_user_id) ON DELETE CASCADE,
    FOREIGN KEY (secret_id, owner_user_id) REFERENCES app_secrets(secret_id, owner_user_id)
);
