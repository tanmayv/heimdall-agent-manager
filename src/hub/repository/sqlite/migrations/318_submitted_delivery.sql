-- Immutable submit evidence lives with its event-keyed checkpoint. The
-- working ref carries only the currently accepted event and latest scan tip.
ALTER TABLE task_work_checkpoints ADD COLUMN submitted_commits TEXT
  CHECK(submitted_commits IS NULL OR json_valid(submitted_commits));
ALTER TABLE task_work_checkpoints ADD COLUMN creation_id TEXT NOT NULL DEFAULT '';
ALTER TABLE task_work_refs ADD COLUMN submitted_event_id INTEGER NOT NULL DEFAULT 0;
ALTER TABLE task_work_refs ADD COLUMN submitted_dest_sha TEXT NOT NULL DEFAULT '';

-- Reuse the existing inventory clock and live key. This also covers manual
-- registrations backed by synthetic path scopes.
CREATE TRIGGER wd_submitted_inventory AFTER UPDATE OF submitted_event_id ON task_work_refs
WHEN NEW.submitted_event_id<>OLD.submitted_event_id BEGIN
  INSERT INTO wd_inventory_clock
  SELECT DISTINCT k.owner,k.bridge,1 FROM wd_inventory_keys k
  WHERE k.directory=coalesce(NEW.directory_id,'wdpath:'||NEW.clone_id||':'||(SELECT chain_id FROM tasks WHERE task_id=NEW.task_id))
    AND k.task=NEW.task_id AND k.clone=NEW.clone_id AND k.branch=NEW.branch AND k.removed=0
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  UPDATE wd_inventory_keys
  SET revision=(SELECT c.revision FROM wd_inventory_clock c WHERE c.owner=wd_inventory_keys.owner AND c.bridge=wd_inventory_keys.bridge)
  WHERE directory=coalesce(NEW.directory_id,'wdpath:'||NEW.clone_id||':'||(SELECT chain_id FROM tasks WHERE task_id=NEW.task_id))
    AND task=NEW.task_id AND clone=NEW.clone_id AND branch=NEW.branch AND removed=0;
END;

-- A new lifecycle cannot inherit an accepted submission from an older one.
CREATE TRIGGER wd_submitted_reopen AFTER UPDATE OF state ON tasks
WHEN OLD.state='done' AND NEW.state<>'done'
 AND EXISTS (SELECT 1 FROM task_work_refs WHERE task_id=NEW.task_id AND submitted_event_id>0)
BEGIN
  UPDATE task_work_refs SET submitted_event_id=0,submitted_dest_sha='',bucket=2,cause=0,flags=0,reported_at=0
  WHERE task_id=NEW.task_id AND submitted_event_id>0;
  UPDATE task_work_state SET bucket=(SELECT effective_bucket FROM task_work_refs
    WHERE task_id=NEW.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE task_id=NEW.task_id;
END;

CREATE TRIGGER wd_submitted_destination_changed AFTER UPDATE OF destination_ref,path,bridge_id ON task_chain_directories
WHEN OLD.destination_ref<>NEW.destination_ref OR OLD.path<>NEW.path OR OLD.bridge_id<>NEW.bridge_id
BEGIN
  UPDATE task_work_refs SET submitted_dest_sha='',bucket=2,cause=0,flags=0,reported_at=0
  WHERE directory_id=NEW.directory_id AND submitted_event_id>0;
  UPDATE task_work_state SET bucket=(SELECT effective_bucket FROM task_work_refs
    WHERE task_id=task_work_state.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE task_id IN (SELECT task_id FROM task_work_refs WHERE directory_id=NEW.directory_id AND submitted_event_id>0);
END;
