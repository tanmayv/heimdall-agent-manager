-- boundary_access approvals (docs/specs/sandboxed-agents.md §5.12, REQ-SBX-11).
--
-- 1. sandbox_access_decisions: remembered allow/deny answers, owner-scoped.
--    The hub never sees the plaintext target: target_key is the bridge's keyed
--    tag (64 lowercase hex) and target_sealed is vault text (or empty).
--    chain_id is '' for a project-scoped decision; revoked_at '' = live.
--    grant_mac is the bridge's MAC over the grant (64 lowercase hex): the bridge
--    mints and verifies remembered grants, so an allow row always carries one
--    and a deny may carry ''.
--    A newer decision for the same (owner, project, chain, resource, target_key)
--    revokes the older one in the same statement (BEFORE INSERT trigger), and the
--    partial unique index keeps at most one live decision per key.
-- 2. sandbox_events CHECKs gain kind 'boundary_access' and decisions 'asked'
--    and 'revoked'. SQLite cannot alter a CHECK, so the table is rebuilt with
--    the same columns and indexes and every row is copied.
--
-- Every statement is idempotent and the whole file is one transaction, so a
-- crash before the ledger row re-runs cleanly.
BEGIN IMMEDIATE;

CREATE TABLE IF NOT EXISTS sandbox_access_decisions (
  decision_id TEXT PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  project_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  resource TEXT NOT NULL CHECK(resource IN ('host','service','browser')),
  target_key TEXT NOT NULL CHECK(length(target_key) = 64 AND target_key NOT GLOB '*[^0-9a-f]*'),
  target_sealed TEXT NOT NULL DEFAULT '' CHECK(target_sealed = '' OR substr(target_sealed, 1, 9) = 'vault:v2:'),
  decision TEXT NOT NULL CHECK(decision IN ('allow','deny')),
  grant_mac TEXT NOT NULL DEFAULT '' CHECK(grant_mac = '' OR (length(grant_mac) = 64 AND grant_mac NOT GLOB '*[^0-9a-f]*')),
  created_at TEXT NOT NULL,
  revoked_at TEXT NOT NULL DEFAULT '',
  CHECK(decision <> 'allow' OR grant_mac <> '')
);
CREATE INDEX IF NOT EXISTS sandbox_access_decisions_project ON sandbox_access_decisions(owner_user_id, project_id, created_at DESC);
CREATE TRIGGER IF NOT EXISTS sandbox_access_decisions_supersede BEFORE INSERT ON sandbox_access_decisions BEGIN
  UPDATE sandbox_access_decisions SET revoked_at = NEW.created_at
   WHERE owner_user_id = NEW.owner_user_id AND project_id = NEW.project_id AND chain_id = NEW.chain_id
     AND resource = NEW.resource AND target_key = NEW.target_key AND revoked_at = '';
END;
CREATE UNIQUE INDEX IF NOT EXISTS sandbox_access_decisions_live ON sandbox_access_decisions(owner_user_id, project_id, chain_id, resource, target_key) WHERE revoked_at = '';

CREATE TABLE sandbox_events_v392 (
  id INTEGER PRIMARY KEY,
  bridge_id TEXT NOT NULL,
  agent_instance_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  project_id TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL CHECK(kind IN ('spawn','ready','stop','checkpoint','egress_allow','egress_deny','capability_refused','search','limit_hit','launch_failed','boundary_access')),
  decision TEXT NOT NULL DEFAULT '' CHECK(decision IN ('', 'allow', 'deny', 'refused', 'ok', 'failed', 'killed', 'timeout', 'asked', 'revoked')),
  detail_sealed TEXT NOT NULL DEFAULT '' CHECK(detail_sealed = '' OR substr(detail_sealed, 1, 9) = 'vault:v2:'),
  count INTEGER NOT NULL DEFAULT 1,
  ts_ms INTEGER NOT NULL,
  received_at INTEGER NOT NULL
);
INSERT INTO sandbox_events_v392 (id, bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at)
  SELECT id, bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at FROM sandbox_events;
DROP TABLE sandbox_events;
ALTER TABLE sandbox_events_v392 RENAME TO sandbox_events;
CREATE INDEX IF NOT EXISTS sandbox_events_instance ON sandbox_events(agent_instance_id, id DESC);
CREATE INDEX IF NOT EXISTS sandbox_events_received ON sandbox_events(received_at);

COMMIT;
