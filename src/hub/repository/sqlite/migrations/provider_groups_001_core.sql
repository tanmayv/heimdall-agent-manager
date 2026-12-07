-- Provider Groups (REQ-PG-1): owner-scoped, named, ordered sets of
-- (provider, provider_profile, model[, transport]) entries plus the strategy
-- that picks among the entries valid on a bridge. A plain provider/model choice
-- stays an inline 1-entry group and is never stored here (REQ-PG-2).
-- Shapes and validation: src/contracts/provider_group.odin; storage:
-- provider_group_repo_sqlite.odin; selection: src/hub/service/providergroup.
BEGIN IMMEDIATE;
CREATE TABLE provider_groups (
    provider_group_id TEXT PRIMARY KEY CHECK (substr(provider_group_id, 1, 3) = 'pg_' AND length(provider_group_id) > 3),
    owner_user_id     TEXT NOT NULL CHECK (owner_user_id != ''),
    name              TEXT NOT NULL CHECK (trim(name) != ''),
    description       TEXT NOT NULL DEFAULT '',
    strategy          TEXT NOT NULL DEFAULT 'round_robin'
                      CHECK (strategy IN ('round_robin', 'lru', 'mru', 'ordered')),
    revision          INTEGER NOT NULL DEFAULT 1 CHECK (revision >= 1),
    created_at        TEXT NOT NULL,
    updated_at        TEXT NOT NULL,
    UNIQUE (owner_user_id, name)
);
CREATE TRIGGER provider_groups_owner_immutable BEFORE UPDATE OF owner_user_id ON provider_groups
BEGIN SELECT RAISE(ABORT, 'owner_user_id is immutable'); END;

-- model '' is the provider's default model; transport '' means the bridge
-- profile setting / catalog default applies, 'pty' or 'acp' pins it.
CREATE TABLE provider_group_entries (
    provider_group_id TEXT NOT NULL REFERENCES provider_groups(provider_group_id) ON DELETE CASCADE,
    position          INTEGER NOT NULL CHECK (position >= 0),
    provider          TEXT NOT NULL CHECK (provider != ''),
    provider_profile  TEXT NOT NULL DEFAULT '',
    model             TEXT NOT NULL DEFAULT '',
    transport         TEXT NOT NULL DEFAULT '' CHECK (transport IN ('', 'pty', 'acp')),
    PRIMARY KEY (provider_group_id, position),
    UNIQUE (provider_group_id, provider, provider_profile, model, transport)
);

-- Selection state per (group, bridge, entry) so each machine balances across
-- its own valid subset (Open Decision #2). rr_seq is the group's per-bridge
-- sequence value at this entry's last use: the entry with the highest rr_seq
-- is the round-robin cursor. Rows of entries removed from a group are pruned
-- when the entries are replaced.
CREATE TABLE provider_group_usage (
    provider_group_id TEXT NOT NULL REFERENCES provider_groups(provider_group_id) ON DELETE CASCADE,
    bridge_id         TEXT NOT NULL CHECK (bridge_id != ''),
    provider          TEXT NOT NULL,
    provider_profile  TEXT NOT NULL DEFAULT '',
    model             TEXT NOT NULL DEFAULT '',
    transport         TEXT NOT NULL DEFAULT '',
    last_used_at      TEXT NOT NULL DEFAULT '',
    use_count         INTEGER NOT NULL DEFAULT 0,
    rr_seq            INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (provider_group_id, bridge_id, provider, provider_profile, model, transport)
);
CREATE INDEX idx_provider_group_usage_bridge ON provider_group_usage(bridge_id);
COMMIT;
