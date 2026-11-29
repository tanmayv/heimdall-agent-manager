-- agent_instances.stop_reason describes the stop of ONE run. The instance upsert
-- already clears it when run_count increases, but the reconfiguration commit
-- trigger relaunches (run_count + 1) without it, so a Hub idle stop survived a
-- restart or runtime switch and fenced every later delivery. Enforce the rule
-- for every path that starts a new run.
DROP TRIGGER IF EXISTS agent_instances_new_run_clears_stop_reason;
CREATE TRIGGER agent_instances_new_run_clears_stop_reason
AFTER UPDATE OF run_count ON agent_instances
WHEN NEW.run_count > OLD.run_count AND NEW.stop_reason <> ''
BEGIN
  UPDATE agent_instances SET stop_reason = '' WHERE agent_instance_id = NEW.agent_instance_id;
END;

-- Repair canonical bot runtimes a relaunch already left with a previous run's
-- idle stop: ready, running, no stop recorded and no user stop. Task-scheduler
-- stop intents on other instances (recorded before dispatch) are untouched.
UPDATE agent_instances SET stop_reason = ''
WHERE stop_reason = 'idle_ttl' AND runtime_status = 'running' AND startup_status = 'ready'
  AND COALESCE(stopped_at, '') = '' AND COALESCE(stopped_by, '') = ''
  AND agent_instance_id IN (SELECT agent_instance_id FROM bot_web_activations WHERE enabled = 1);
