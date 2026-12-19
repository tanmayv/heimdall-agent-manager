-- External agents, phase 1 (docs/plans/external-agents.md section 4).
-- An external instance is an agent_instances row with bridge_id = '' and
-- runtime_status = 'external' for its whole life, plus exactly one
-- agent_instance_external side row. The triggers are the last line of
-- defence behind the service checks (invariants X1, X3, X5).
-- run_migrations skips this file when agent_instance_external_detach_final
-- (the LAST statement below) already exists.
BEGIN;

CREATE TABLE agent_instance_external (
  agent_instance_id TEXT PRIMARY KEY REFERENCES agent_instances(agent_instance_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  agent_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  external_kind TEXT NOT NULL CHECK (external_kind IN ('claude_cloud', 'mcp_client')),
  -- label and conversation_url are vault envelopes (sealed by the caller's
  -- device or hosted keyring) or, from older callers and tests, plain text the
  -- service validated before storing.
  label TEXT NOT NULL CHECK (length(trim(label)) > 0 AND length(CAST(label AS BLOB)) <= 16384),
  conversation_url TEXT NOT NULL CHECK ((substr(conversation_url, 1, 8) = 'https://' OR substr(conversation_url, 1, 9) = 'vault:v2:') AND length(CAST(conversation_url AS BLOB)) <= 16384),
  mcp_connection_id TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL DEFAULT 'attached' CHECK (state IN ('attached', 'detached')),
  detached_reason TEXT NOT NULL DEFAULT '' CHECK (detached_reason IN ('', 'user', 'takeover', 'connection_revoked', 'client')),
  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision >= 1),
  last_seen_at TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  detached_at TEXT NOT NULL DEFAULT '',
  CHECK ((state = 'attached' AND detached_reason = '' AND detached_at = '') OR (state = 'detached' AND detached_reason != '' AND detached_at != ''))
);

-- X4: one attached external instance per (owner, agent, chain).
CREATE UNIQUE INDEX agent_instance_external_one_attached
  ON agent_instance_external(owner_user_id, agent_id, chain_id) WHERE state = 'attached';
CREATE INDEX agent_instance_external_by_chain
  ON agent_instance_external(owner_user_id, chain_id, state);
CREATE INDEX agent_instance_external_by_connection
  ON agent_instance_external(mcp_connection_id) WHERE mcp_connection_id != '' AND state = 'attached';

-- X6: every conversation link the instance has had.
CREATE TABLE agent_instance_external_links (
  link_id INTEGER PRIMARY KEY AUTOINCREMENT,
  agent_instance_id TEXT NOT NULL REFERENCES agent_instance_external(agent_instance_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  conversation_url TEXT NOT NULL,
  label TEXT NOT NULL,
  changed_by TEXT NOT NULL,
  changed_at TEXT NOT NULL
);
CREATE INDEX agent_instance_external_links_by_instance
  ON agent_instance_external_links(agent_instance_id, link_id);

-- X1: an external row never names a bridge, and never changes kind.
CREATE TRIGGER agent_instance_external_insert_guard
BEFORE INSERT ON agent_instances
WHEN NEW.runtime_status = 'external' AND NEW.bridge_id != ''
BEGIN
  SELECT RAISE(ABORT, 'external instance must not name a bridge');
END;

CREATE TRIGGER agent_instance_external_update_guard
BEFORE UPDATE OF runtime_status, bridge_id ON agent_instances
WHEN (OLD.runtime_status = 'external' AND (NEW.runtime_status != 'external' OR NEW.bridge_id != ''))
  OR (OLD.runtime_status != 'external' AND NEW.runtime_status = 'external')
BEGIN
  SELECT RAISE(ABORT, 'external instance runtime is not managed by Heimdall');
END;

-- X3: a side row belongs to an external instance of the same owner, agent and chain.
CREATE TRIGGER agent_instance_external_side_guard
BEFORE INSERT ON agent_instance_external
WHEN NOT EXISTS (
  SELECT 1 FROM agent_instances i
  WHERE i.agent_instance_id = NEW.agent_instance_id
    AND i.runtime_status = 'external' AND i.bridge_id = ''
    AND i.owner_user_id = NEW.owner_user_id
    AND i.agent_id = NEW.agent_id
    AND i.chain_id = NEW.chain_id
)
BEGIN
  SELECT RAISE(ABORT, 'external side row needs its external instance');
END;

-- X5: detach is final.
CREATE TRIGGER agent_instance_external_detach_final
BEFORE UPDATE OF state ON agent_instance_external
WHEN OLD.state = 'detached' AND NEW.state != 'detached'
BEGIN
  SELECT RAISE(ABORT, 'a detached external instance cannot be reattached');
END;

COMMIT;
