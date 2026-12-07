-- Provider Groups (REQ-PG-5 storage): every place that names a provider/model
-- can name a group instead. provider_group_id '' keeps today's meaning: the
-- row's own provider/provider_profile/model columns are an inline 1-entry
-- group. Those columns stay (on agent_instances they hold the active resolved
-- entry). provider_group_strategy '' means the group's own strategy. Only
-- storage here; the services adopt the columns in a later step.
BEGIN IMMEDIATE;
ALTER TABLE agent_instances ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE agent_instances ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE bridge_fleet_settings ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE bridge_fleet_settings ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE bridge_fleet_agent_overrides ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE bridge_fleet_agent_overrides ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE task_chain_fleets ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE task_chain_fleets ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE task_leases ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE task_leases ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE action_target_rules ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
ALTER TABLE action_target_rules ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
ALTER TABLE bot_placement_candidates ADD COLUMN provider_group_id TEXT NOT NULL DEFAULT '';
-- Last statement: its column proves the migration committed (ledger repair).
ALTER TABLE bot_placement_candidates ADD COLUMN provider_group_strategy TEXT NOT NULL DEFAULT ''
    CHECK (provider_group_strategy IN ('', 'round_robin', 'lru', 'mru', 'ordered'));
COMMIT;
