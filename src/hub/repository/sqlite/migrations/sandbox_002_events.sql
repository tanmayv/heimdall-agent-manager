-- Sandboxed agents audit (docs/specs/sandboxed-agents.md §5.10, REQ-SBX-10).
-- Plaintext metadata only; human content (hostnames, commands, paths) lives in
-- detail_sealed as a vault:v2 envelope sealed by the bridge, or is absent.
-- No owner column: ownership is a join on bridges (as bridge_log_events).
CREATE TABLE IF NOT EXISTS sandbox_events (
  id INTEGER PRIMARY KEY,
  bridge_id TEXT NOT NULL,
  agent_instance_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  project_id TEXT NOT NULL DEFAULT '',
  kind TEXT NOT NULL CHECK(kind IN ('spawn','ready','stop','checkpoint','egress_allow','egress_deny','capability_refused','search','limit_hit','launch_failed')),
  decision TEXT NOT NULL DEFAULT '' CHECK(decision IN ('', 'allow', 'deny', 'refused', 'ok', 'failed', 'killed', 'timeout')),
  detail_sealed TEXT NOT NULL DEFAULT '' CHECK(detail_sealed = '' OR substr(detail_sealed, 1, 9) = 'vault:v2:'),
  count INTEGER NOT NULL DEFAULT 1,
  ts_ms INTEGER NOT NULL,
  received_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sandbox_events_instance ON sandbox_events(agent_instance_id, id DESC);
CREATE INDEX IF NOT EXISTS sandbox_events_received ON sandbox_events(received_at);
