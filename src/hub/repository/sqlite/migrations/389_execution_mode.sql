-- Sandboxed agents (docs/specs/sandboxed-agents.md REQ-SBX-1): the user-set
-- execution mode. Projects default to host; a chain's empty value inherits the
-- project's, otherwise it overrides it.
ALTER TABLE projects ADD COLUMN execution_mode TEXT NOT NULL DEFAULT 'host' CHECK(execution_mode IN ('host', 'sandbox'));
ALTER TABLE task_chains ADD COLUMN execution_mode TEXT NOT NULL DEFAULT '' CHECK(execution_mode IN ('', 'host', 'sandbox'));
