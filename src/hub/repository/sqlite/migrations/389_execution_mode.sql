-- Sandboxed agents (docs/specs/sandboxed-agents.md REQ-SBX-1): the user-set
-- execution mode. Projects default to host; a chain's empty value inherits the
-- project's, otherwise it overrides it.
ALTER TABLE projects ADD COLUMN execution_mode TEXT NOT NULL DEFAULT 'host' CHECK(execution_mode IN ('host', 'sandbox'));
ALTER TABLE task_chains ADD COLUMN execution_mode TEXT NOT NULL DEFAULT '' CHECK(execution_mode IN ('', 'host', 'sandbox'));
-- The mode each instance generation was actually launched in (spec §2): a host
-- process started before a chain switched to sandbox must never hold its work.
CREATE TABLE agent_instance_launch_modes (
  agent_instance_id TEXT PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  execution_mode TEXT NOT NULL CHECK(execution_mode IN ('host', 'sandbox')),
  -- the instance generation (agent_instances.run_count) launched in this mode;
  -- any other generation reads as host
  run_count INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL DEFAULT ''
);
