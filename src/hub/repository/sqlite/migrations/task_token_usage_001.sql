-- task_token_usage_001: per-task token usage (chain "Task-level token usage",
-- REQ-TTU-2; plan sections 4-5). Written only by agent_apply_token_frame in
-- one transaction with the lifetime totals of migrations 197/353.
--
-- task_token_usage: one holder's usage on one (task, attempt, role). chain_id
--   is the INSTANCE's chain, the key of the chain total. task_id is always a
--   real task: usage on no task is not stored, the reader derives Chain (no
--   task) as lifetime - buckets + reset excess.
-- agent_token_readings: the last cumulative reading of an uncounted run, its
--   tail state and the bucket of its last delta. Deleted in the transaction
--   that counts its run. reset_* is the per-channel reading attributed before a
--   ledger reset that the lifetime figure no longer contains.
-- agent_instances.token_reset_excess_*: reset excess of counted runs, moved
--   here from the reading row before it is deleted. Per channel (not one
--   scalar) so the derived Chain (no task) figure stays exact for cost too.
--
-- Seeding: every uncounted stored snapshot becomes its run's reading, so a run
-- in flight at upgrade adds only its later increase to the task held then, and
-- usage before the upgrade stays in Chain (no task). No backfill.
BEGIN;
CREATE TABLE IF NOT EXISTS task_token_usage (
  owner_user_id TEXT NOT NULL,
  chain_id TEXT NOT NULL,
  task_id TEXT NOT NULL CHECK (task_id <> ''),
  attempt_no INTEGER NOT NULL,
  role TEXT NOT NULL CHECK (role IN ('work','review')),
  agent_instance_id TEXT NOT NULL,
  agent_id TEXT NOT NULL DEFAULT '',
  input_uncached INTEGER NOT NULL DEFAULT 0,
  cache_read INTEGER NOT NULL DEFAULT 0,
  cache_write INTEGER NOT NULL DEFAULT 0,
  consumed_output INTEGER NOT NULL DEFAULT 0,
  reasoning INTEGER NOT NULL DEFAULT 0,
  cost_usd_micros INTEGER NOT NULL DEFAULT 0,
  cost_flags INTEGER NOT NULL DEFAULT 0,
  legacy_tokens INTEGER NOT NULL DEFAULT 0,
  tool_calls INTEGER NOT NULL DEFAULT 0,
  first_at TEXT NOT NULL,
  last_at TEXT NOT NULL,
  PRIMARY KEY (task_id, attempt_no, role, agent_instance_id)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_task_token_usage_chain ON task_token_usage(chain_id);
CREATE TRIGGER IF NOT EXISTS task_token_usage_owner_immutable BEFORE UPDATE OF owner_user_id ON task_token_usage BEGIN SELECT RAISE(ABORT, 'owner_user_id is immutable'); END;

CREATE TABLE IF NOT EXISTS agent_token_readings (
  agent_instance_id TEXT NOT NULL,
  run_count INTEGER NOT NULL,
  epoch TEXT NOT NULL DEFAULT '',
  input_uncached INTEGER NOT NULL DEFAULT 0,
  cache_read INTEGER NOT NULL DEFAULT 0,
  cache_write INTEGER NOT NULL DEFAULT 0,
  consumed_output INTEGER NOT NULL DEFAULT 0,
  reasoning INTEGER NOT NULL DEFAULT 0,
  cost_usd_micros INTEGER NOT NULL DEFAULT 0,
  tool_calls INTEGER NOT NULL DEFAULT 0,
  tail_open INTEGER NOT NULL DEFAULT 0,
  reset_input_uncached INTEGER NOT NULL DEFAULT 0,
  reset_cache_read INTEGER NOT NULL DEFAULT 0,
  reset_cache_write INTEGER NOT NULL DEFAULT 0,
  reset_consumed_output INTEGER NOT NULL DEFAULT 0,
  reset_reasoning INTEGER NOT NULL DEFAULT 0,
  reset_cost_usd_micros INTEGER NOT NULL DEFAULT 0,
  reset_tool_calls INTEGER NOT NULL DEFAULT 0,
  last_chain_id TEXT NOT NULL DEFAULT '',
  last_task_id TEXT NOT NULL DEFAULT '',
  last_attempt_no INTEGER NOT NULL DEFAULT 0,
  last_role TEXT NOT NULL DEFAULT '',
  updated_at TEXT NOT NULL,
  PRIMARY KEY (agent_instance_id, run_count)
) WITHOUT ROWID;

-- The stored snapshot is canonical (agent_token_usage_json): consumption is an
-- object only when it parsed, with every counter present. Legacy snapshots
-- seed a zero meter, like the readings agent_apply_token_frame writes for them.
INSERT OR IGNORE INTO agent_token_readings (agent_instance_id, run_count, epoch, input_uncached, cache_read, cache_write, consumed_output, reasoning, cost_usd_micros, tool_calls, updated_at)
SELECT agent_instance_id, run, epoch,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.consumption.input'), 0), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.consumption.cache_read'), 0), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.consumption.cache_write'), 0), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.consumption.output'), 0), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(min(COALESCE(json_extract(token_usage_json, '$.consumption.reasoning'), 0), COALESCE(json_extract(token_usage_json, '$.consumption.output'), 0)), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.consumption.cost_usd_micros'), 0), 0) ELSE 0 END,
  CASE WHEN has_c THEN max(COALESCE(json_extract(token_usage_json, '$.tool_calls'), 0), 0) ELSE 0 END,
  COALESCE(NULLIF(token_usage_updated_at, ''), strftime('%Y-%m-%dT%H:%M:%SZ', 'now'))
FROM (
  SELECT agent_instance_id, token_usage_json, token_usage_updated_at,
    CAST(COALESCE(json_extract(token_usage_json, '$.run_count'), 0) AS INTEGER) AS run,
    COALESCE(json_extract(token_usage_json, '$.consumption.epoch'), '') AS epoch,
    json_type(token_usage_json, '$.consumption') = 'object' AS has_c,
    token_totals_last_run AS last_run
  FROM agent_instances
  WHERE kind = 'agent' AND COALESCE(token_usage_json, '') <> '' AND json_valid(token_usage_json)
)
WHERE run = 0 OR last_run IS NULL OR run > last_run;

ALTER TABLE agent_instances ADD COLUMN token_reset_excess_input_uncached INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_cache_read INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_cache_write INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_consumed_output INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_reasoning INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_cost_usd_micros INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agent_instances ADD COLUMN token_reset_excess_tool_calls INTEGER NOT NULL DEFAULT 0;
COMMIT;
