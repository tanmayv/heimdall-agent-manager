-- Secret links: whoever has one may open one published environment, without an identity. Only the
-- token's SHA-256 is kept. '' in expires_at means until revoked. A link is never deleted.
CREATE TABLE IF NOT EXISTS app_links (
    link_id TEXT PRIMARY KEY CHECK (link_id != ''),
    app_id TEXT NOT NULL,
    env_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    token_hash TEXT NOT NULL UNIQUE CHECK (length(token_hash) = 64),
    created_by_kind TEXT NOT NULL,
    created_by_id TEXT NOT NULL CHECK (created_by_id != ''),
    created_at TEXT NOT NULL CHECK (created_at != ''),
    expires_at TEXT NOT NULL DEFAULT '',
    revoked_at TEXT NOT NULL DEFAULT '',
    last_opened_at TEXT NOT NULL DEFAULT '',
    UNIQUE (link_id, owner_user_id),
    FOREIGN KEY (env_id, app_id, owner_user_id) REFERENCES app_envs(env_id, app_id, owner_user_id)
);
CREATE INDEX IF NOT EXISTS app_links_env ON app_links(env_id, created_at);
CREATE INDEX IF NOT EXISTS app_links_owner ON app_links(owner_user_id) WHERE revoked_at = '';

-- What happened to a link. actor_kind 'visitor' is whoever had it.
CREATE TABLE IF NOT EXISTS app_link_events (
    event_id INTEGER PRIMARY KEY AUTOINCREMENT,
    link_id TEXT NOT NULL,
    owner_user_id TEXT NOT NULL,
    action TEXT NOT NULL CHECK (action IN ('created', 'revoked', 'opened', 'refused')),
    actor_kind TEXT NOT NULL,
    actor_id TEXT NOT NULL DEFAULT '',
    client_ip TEXT NOT NULL DEFAULT '',
    at TEXT NOT NULL,
    FOREIGN KEY (link_id, owner_user_id) REFERENCES app_links(link_id, owner_user_id)
);
CREATE INDEX IF NOT EXISTS app_link_events_link ON app_link_events(link_id, event_id);
