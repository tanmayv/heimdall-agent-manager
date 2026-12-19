-- Sandboxed agents (REQ-SBX-RES-1, R2): launch_failed gains the decision
-- 'unavailable' (the bridge cannot sandbox right now: the Podman VM is down or
-- its helper is missing), distinct from 'refused' (credential, policy, mounts).
-- The hub's recovery waits for the bridge on 'unavailable' and goes to the user
-- on 'refused'. SQLite cannot alter a CHECK, so the table is rebuilt with the
-- same columns and indexes and every row is copied. One transaction.
BEGIN IMMEDIATE;

CREATE TABLE sandbox_events_v393 (
  id INTEGER PRIMARY KEY,
  bridge_id TEXT NOT NULL,
  agent_instance_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  project_id TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL CHECK(kind IN ('spawn','ready','stop','checkpoint','egress_allow','egress_deny','capability_refused','search','limit_hit','launch_failed','boundary_access')),
  decision TEXT NOT NULL DEFAULT '' CHECK(decision IN ('', 'allow', 'deny', 'refused', 'unavailable', 'ok', 'failed', 'killed', 'timeout', 'asked', 'revoked')),
  detail_sealed TEXT NOT NULL DEFAULT '' CHECK(detail_sealed = '' OR substr(detail_sealed, 1, 9) = 'vault:v2:'),
  count INTEGER NOT NULL DEFAULT 1,
  ts_ms INTEGER NOT NULL,
  received_at INTEGER NOT NULL
);
INSERT INTO sandbox_events_v393 (id, bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at)
  SELECT id, bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at FROM sandbox_events;
DROP TABLE sandbox_events;
ALTER TABLE sandbox_events_v393 RENAME TO sandbox_events;
CREATE INDEX IF NOT EXISTS sandbox_events_instance ON sandbox_events(agent_instance_id, id DESC);
CREATE INDEX IF NOT EXISTS sandbox_events_received ON sandbox_events(received_at);

COMMIT;
