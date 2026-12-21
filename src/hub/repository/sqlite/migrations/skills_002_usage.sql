-- skills_002_usage: skill load events, daily rollups and per-instance delivery
-- state (docs/plans/skills-catalog-and-usage.md §2.3, §5). Events hold ids,
-- provider, signal kind and a timestamp only: never tool input, paths,
-- command text, prompts or skill content.
BEGIN;
CREATE TABLE IF NOT EXISTS skill_usage_events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  event_id TEXT NOT NULL UNIQUE, -- bridge-generated; makes retries idempotent
  owner_user_id TEXT NOT NULL,
  skill_kind TEXT NOT NULL CHECK (skill_kind IN ('builtin','memory','catalog')),
  skill_ref TEXT NOT NULL,
  skill_revision INTEGER NOT NULL DEFAULT 0, -- 0 for builtin and memory
  agent_id TEXT NOT NULL DEFAULT '',
  instance_id TEXT NOT NULL,
  chain_id TEXT NOT NULL DEFAULT '',
  task_id TEXT NOT NULL DEFAULT '',
  project_id TEXT NOT NULL DEFAULT '',
  bridge_id TEXT NOT NULL,
  provider TEXT NOT NULL,
  signal TEXT NOT NULL CHECK (signal IN ('skill_tool','file_read','command_read','self_report')),
  occurred_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_skill_usage_owner_skill ON skill_usage_events(owner_user_id, skill_kind, skill_ref, occurred_at);
CREATE INDEX IF NOT EXISTS idx_skill_usage_owner_agent ON skill_usage_events(owner_user_id, agent_id, occurred_at);
CREATE TABLE IF NOT EXISTS skill_usage_daily (
  owner_user_id TEXT NOT NULL,
  day TEXT NOT NULL, -- UTC YYYY-MM-DD
  skill_kind TEXT NOT NULL,
  skill_ref TEXT NOT NULL,
  agent_id TEXT NOT NULL DEFAULT '',
  provider TEXT NOT NULL DEFAULT '',
  loads INTEGER NOT NULL DEFAULT 0,
  delivered INTEGER NOT NULL DEFAULT 0, -- times materialized into a run directory
  PRIMARY KEY (owner_user_id, day, skill_kind, skill_ref, agent_id, provider)
) WITHOUT ROWID;
-- Current delivery state: what each instance's run directory holds right now.
CREATE TABLE IF NOT EXISTS skill_deliveries (
  instance_id TEXT NOT NULL,
  skill_kind TEXT NOT NULL CHECK (skill_kind IN ('builtin','memory','catalog')),
  skill_ref TEXT NOT NULL,
  owner_user_id TEXT NOT NULL,
  agent_id TEXT NOT NULL DEFAULT '',
  bridge_id TEXT NOT NULL,
  run_count INTEGER NOT NULL DEFAULT 0,
  skill_revision INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL CHECK (status IN ('delivered','skipped')),
  reason TEXT NOT NULL DEFAULT '' CHECK (reason IN ('','vault_locked','not_sealed','invalid','limit')),
  reported_at TEXT NOT NULL,
  PRIMARY KEY (instance_id, skill_kind, skill_ref)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_skill_deliveries_owner_skill ON skill_deliveries(owner_user_id, skill_kind, skill_ref, bridge_id);
COMMIT;
