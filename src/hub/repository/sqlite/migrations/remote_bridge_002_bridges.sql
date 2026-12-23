-- Remote bridges (C1.1, REQ-CLD-1/2, P-cloud3): one per user, the ham-bridge in a
-- per-user cloud container that the hub starts and stops on demand. Its LIFECYCLE
-- lives here, never in bridges.status, which is liveness and is overwritten by every
-- hello and heartbeat (the same reasoning as migration 088).
--
-- Every change is ONE statement (the hub never BEGINs on its shared connection): an
-- INSERT creates the row as 'disabled', an UPDATE that compares state and
-- state_version changes it. Triggers refuse any transition that is not in
-- remote_bridge_allowed_transitions and write the audit row from the reason/actor
-- columns the same UPDATE set, so a state change and its audit cannot come apart.
BEGIN IMMEDIATE;

CREATE TABLE remote_bridge_allowed_transitions (
  from_state TEXT NOT NULL,
  to_state TEXT NOT NULL,
  PRIMARY KEY (from_state, to_state)
);
-- Mirrored by service/remote_bridge ALLOWED_TRANSITIONS (a test keeps them equal).
INSERT INTO remote_bridge_allowed_transitions (from_state, to_state) VALUES
  ('disabled', 'sleeping'),
  ('sleeping', 'starting'), ('sleeping', 'connected'), ('sleeping', 'needs_reenroll'), ('sleeping', 'disabled'),
  ('starting', 'connected'), ('starting', 'sleeping'), ('starting', 'needs_reenroll'), ('starting', 'disabled'),
  ('connected', 'draining'), ('connected', 'sleeping'), ('connected', 'needs_reenroll'), ('connected', 'disabled'),
  ('draining', 'sleeping'), ('draining', 'connected'), ('draining', 'needs_reenroll'), ('draining', 'disabled'),
  ('needs_reenroll', 'sleeping'), ('needs_reenroll', 'disabled');

CREATE TABLE remote_bridges (
  owner_user_id TEXT PRIMARY KEY,
  bridge_id TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL DEFAULT 'disabled' CHECK (state IN ('disabled', 'sleeping', 'starting', 'connected', 'draining', 'needs_reenroll')),
  state_version INTEGER NOT NULL DEFAULT 1,
  last_error TEXT NOT NULL DEFAULT '',
  -- Why the last transition happened and who asked: copied into the audit row.
  last_reason TEXT NOT NULL DEFAULT '',
  last_actor_kind TEXT NOT NULL DEFAULT 'system' CHECK (last_actor_kind IN ('system', 'user', 'hub', 'bridge')),
  last_actor_id TEXT NOT NULL DEFAULT '',
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE remote_bridge_transitions (
  id INTEGER PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL DEFAULT '',
  from_state TEXT NOT NULL,
  to_state TEXT NOT NULL,
  state_version INTEGER NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  actor_kind TEXT NOT NULL,
  actor_id TEXT NOT NULL DEFAULT '',
  at TEXT NOT NULL
);
CREATE INDEX remote_bridge_transitions_owner ON remote_bridge_transitions(owner_user_id, id);

CREATE TRIGGER remote_bridges_created AFTER INSERT ON remote_bridges
BEGIN
  INSERT INTO remote_bridge_transitions (owner_user_id, bridge_id, from_state, to_state, state_version, reason, actor_kind, actor_id, at)
  VALUES (NEW.owner_user_id, NEW.bridge_id, '', NEW.state, NEW.state_version, NEW.last_reason, NEW.last_actor_kind, NEW.last_actor_id, NEW.updated_at);
END;

CREATE TRIGGER remote_bridges_transition_guard BEFORE UPDATE OF state ON remote_bridges
WHEN NEW.state != OLD.state AND NOT EXISTS (SELECT 1 FROM remote_bridge_allowed_transitions WHERE from_state = OLD.state AND to_state = NEW.state)
BEGIN
  SELECT RAISE(ABORT, 'remote bridge transition not allowed');
END;

CREATE TRIGGER remote_bridges_transition_audit AFTER UPDATE OF state ON remote_bridges
WHEN NEW.state != OLD.state
BEGIN
  INSERT INTO remote_bridge_transitions (owner_user_id, bridge_id, from_state, to_state, state_version, reason, actor_kind, actor_id, at)
  VALUES (NEW.owner_user_id, NEW.bridge_id, OLD.state, NEW.state, NEW.state_version, NEW.last_reason, NEW.last_actor_kind, NEW.last_actor_id, NEW.updated_at);
END;

-- A remote bridge's bridges row is told apart from a local one (C1.3 sets it).
ALTER TABLE bridges ADD COLUMN kind TEXT NOT NULL DEFAULT 'local' CHECK (kind IN ('local', 'remote'));

COMMIT;
