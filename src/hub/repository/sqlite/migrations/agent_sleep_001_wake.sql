-- C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep`. An instance
-- that asked to sleep records what wakes it, then stops (stop_reason agent_sleep).
--   sleep_wake_on: JSON array of catalog event types that wake it ('' = not asleep).
--   sleep_until:   RFC 3339 UTC time the reaper wakes it at ('' = no time wake).
-- Written only by agent_set_sleep (and its compare-and-clear); instance saves never
-- write them. Both are cleared by every start that launches (run_count increases)
-- and by a user stop (stopped_by set), so a wake never outlives its sleep and a
-- user stop stays sticky.
BEGIN;
ALTER TABLE agent_instances ADD COLUMN sleep_wake_on TEXT NOT NULL DEFAULT '';
ALTER TABLE agent_instances ADD COLUMN sleep_until TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_agent_instances_sleep_until ON agent_instances(sleep_until) WHERE sleep_until != '';
CREATE TRIGGER agent_instances_new_run_clears_sleep
AFTER UPDATE OF run_count ON agent_instances
WHEN NEW.run_count > OLD.run_count AND (NEW.sleep_wake_on <> '' OR NEW.sleep_until <> '')
BEGIN
  UPDATE agent_instances SET sleep_wake_on = '', sleep_until = '' WHERE agent_instance_id = NEW.agent_instance_id;
END;
CREATE TRIGGER agent_instances_user_stop_clears_sleep
AFTER UPDATE OF stopped_by ON agent_instances
WHEN NEW.stopped_by <> '' AND (NEW.sleep_wake_on <> '' OR NEW.sleep_until <> '')
BEGIN
  UPDATE agent_instances SET sleep_wake_on = '', sleep_until = '' WHERE agent_instance_id = NEW.agent_instance_id;
END;
-- The event inbox's cached targets carry sleep_wake_on (a sleeping instance is
-- never nudged as running), so a change to it refreshes them like a status change.
CREATE TRIGGER event_inbox_target_sleep_update AFTER UPDATE OF sleep_wake_on ON agent_instances
WHEN OLD.sleep_wake_on != NEW.sleep_wake_on
BEGIN
 UPDATE event_inbox_clock SET revision=revision+1 WHERE singleton=1;
 INSERT INTO event_inbox_changes SELECT DISTINCT s.owner_user_id,s.chain_id,(SELECT revision FROM event_inbox_clock WHERE singleton=1)
 FROM event_subscriptions s WHERE s.owner_user_id=NEW.owner_user_id AND s.subscriber_instance_id=NEW.agent_instance_id
 ON CONFLICT(owner_user_id,chain_id) DO UPDATE SET revision=excluded.revision;
END;
COMMIT;
