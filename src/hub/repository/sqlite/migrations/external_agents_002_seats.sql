-- External agent seats (docs/plans/external-agents.md section 11.2). A seat
-- lets an agent with no Bridge hold an external instance: the owner issues a
-- one-time join code, the agent exchanges it once for a seat token. Only
-- SHA-256 digests of the two secrets are stored. At most one live (pending or
-- active) seat per instance; a detached instance has none.
-- run_migrations skips this file when agent_instance_seats_live_needs_attached
-- (the LAST statement below) already exists.
BEGIN;

CREATE TABLE agent_instance_seats (
  seat_id TEXT PRIMARY KEY,
  agent_instance_id TEXT NOT NULL REFERENCES agent_instance_external(agent_instance_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  join_code_hash TEXT NOT NULL CHECK (length(join_code_hash) = 64),
  join_expires_at TEXT NOT NULL,
  token_hash TEXT NOT NULL DEFAULT '' CHECK (token_hash = '' OR length(token_hash) = 64),
  state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'active', 'revoked')),
  created_by TEXT NOT NULL,
  created_at TEXT NOT NULL,
  joined_at TEXT NOT NULL DEFAULT '',
  revoked_at TEXT NOT NULL DEFAULT '',
  revoked_reason TEXT NOT NULL DEFAULT '',
  CHECK ((state = 'pending' AND token_hash = '' AND joined_at = '' AND revoked_at = '')
      OR (state = 'active' AND token_hash != '' AND joined_at != '' AND revoked_at = '')
      OR (state = 'revoked' AND revoked_at != '' AND revoked_reason != ''))
);

CREATE UNIQUE INDEX agent_instance_seats_one_live
  ON agent_instance_seats(agent_instance_id) WHERE state IN ('pending', 'active');

-- Revoked is final.
CREATE TRIGGER agent_instance_seats_revoked_final
BEFORE UPDATE OF state ON agent_instance_seats
WHEN OLD.state = 'revoked' AND NEW.state != 'revoked'
BEGIN
  SELECT RAISE(ABORT, 'a revoked seat cannot be reused');
END;

-- A live seat belongs to an attached external instance.
CREATE TRIGGER agent_instance_seats_live_needs_attached
BEFORE INSERT ON agent_instance_seats
WHEN NEW.state != 'revoked' AND NOT EXISTS (
  SELECT 1 FROM agent_instance_external x
  WHERE x.agent_instance_id = NEW.agent_instance_id
    AND x.owner_user_id = NEW.owner_user_id
    AND x.state = 'attached'
)
BEGIN
  SELECT RAISE(ABORT, 'a seat needs an attached external instance');
END;

COMMIT;
