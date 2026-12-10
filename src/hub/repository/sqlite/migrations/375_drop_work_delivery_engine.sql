-- Remove the old work-delivery engine (migrations 308-318). Delivery is now
-- tracked by task_delivery, repos and machine_repos (366-372); 372 already
-- moved the old per-task rows into task_delivery.
--
-- Kept: task_owner_actions (owner Send for review / Complete replay), the
-- chain list attributes on task_chains and their wd_group_* triggers (project
-- and live-agent grouping). The work_pending column stays but is no longer
-- maintained (the pending group is read from task_delivery), so frozen legacy
-- chains are never written here.

-- Triggers that live on tables we keep.
DROP TRIGGER IF EXISTS wd_bridge_offline;
DROP TRIGGER IF EXISTS wd_inventory_directory_insert;
DROP TRIGGER IF EXISTS wd_inventory_directory_update;
DROP TRIGGER IF EXISTS wd_inventory_directory_delete;
DROP TRIGGER IF EXISTS wd_submitted_reopen;
DROP TRIGGER IF EXISTS wd_submitted_destination_changed;
DROP TRIGGER IF EXISTS task_owner_git_action_audit;

DROP VIEW IF EXISTS wd_path_ref_bindings;

-- Children before parents.
DROP TABLE IF EXISTS work_integration_links;
DROP TABLE IF EXISTS work_integration_events;
DROP TABLE IF EXISTS task_work_checkpoints;
DROP TABLE IF EXISTS task_work_refs;
DROP TABLE IF EXISTS task_work_state;
DROP TABLE IF EXISTS chain_work_rollup;
DROP TABLE IF EXISTS wd_inventory_keys;
DROP TABLE IF EXISTS wd_inventory_clock;
DROP TABLE IF EXISTS vcs_origin_tips;
DROP TABLE IF EXISTS vcs_clones;
DROP TABLE IF EXISTS vcs_repos;

DROP INDEX IF EXISTS idx_work_chain_group_pending;
