-- C4.2a (plan docs/plans/c4-placement-increments.md rev 3 §3.3; shared rules §1):
-- a start the owner asked for on a remote bridge that is not live yet. The instance
-- row keeps its stopped state; this column only records that a launch waits for the
-- bridge to connect and report its catalogue ('' = none; 'remote_start').
--   set:     by start_begin's remote branch (User and Chain_Create starts).
--   cleared: by the launcher's compare-and-set (only while still set, the instance
--            still stopped and its chain not closed), by stop, by chain close, and by
--            the pending-start sweep when the start cannot happen.
-- Instance saves never write it (it is not in the save statement's column list).
ALTER TABLE agent_instances ADD COLUMN pending_start_reason TEXT NOT NULL DEFAULT '';
-- When the pending start was recorded (hub clock, RFC 3339; '' when none). The sweep
-- leaves a just-recorded one alone for a short grace, so a reaper pass between the
-- record (inside start_begin) and its kick (after the commit) never clears it.
ALTER TABLE agent_instances ADD COLUMN pending_start_at TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_agent_instances_pending_start ON agent_instances(bridge_id) WHERE pending_start_reason != '';
