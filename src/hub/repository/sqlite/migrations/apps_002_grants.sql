-- Which environments the owner granted on which bridge. A flag for display only: the grant itself
-- is stored on the bridge, and the bridge alone decides.
CREATE TABLE IF NOT EXISTS app_grants (
    env_id TEXT NOT NULL,
    bridge_id TEXT NOT NULL CHECK (bridge_id != ''),
    owner_user_id TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY (env_id, bridge_id),
    FOREIGN KEY (env_id, owner_user_id) REFERENCES app_envs(env_id, owner_user_id)
);
