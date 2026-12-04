
-- Appended to 311 on fenced schemas. A frozen source cannot record an audit
-- event (or change task state). Refuse the single-row reservation without a
-- fence error so the caller cannot dispatch a Git action without its audit.
CREATE TRIGGER wd_action_skip_owner_legacy_frozen
BEFORE INSERT ON task_owner_actions
WHEN EXISTS (
  SELECT 1 FROM tasks t JOIN owner_legacy_migrations m ON m.chain_id=t.chain_id
  WHERE t.task_id=NEW.task_id AND t.owner_user_id=NEW.owner_user_id
    AND m.state IN ('frozen','imported')
)
BEGIN
  SELECT RAISE(IGNORE);
END;
