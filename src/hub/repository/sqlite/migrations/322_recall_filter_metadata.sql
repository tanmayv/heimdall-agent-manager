BEGIN;

-- The original recall triggers invalidate prose. Metadata-only writes also
-- change indexed filtering/ranking. Do not duplicate a prose or status event.
CREATE TRIGGER IF NOT EXISTS recall_search_task_metadata_au
AFTER UPDATE OF chain_id, state, updated_at, description ON tasks
WHEN old.title IS new.title AND old.brief_json IS new.brief_json
  AND (old.chain_id IS NOT new.chain_id OR old.state IS NOT new.state OR old.updated_at IS NOT new.updated_at OR old.description IS NOT new.description)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_metadata_au
AFTER UPDATE OF agent_ids, project_ids, updated_at ON memories
WHEN old.title IS new.title AND old.description IS new.description AND old.body IS new.body
  AND old.status IS new.status AND new.status = 'active'
  AND (old.agent_ids IS NOT new.agent_ids OR old.project_ids IS NOT new.project_ids OR old.updated_at IS NOT new.updated_at)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

-- A chain's work project is the fallback when the chain index has no
-- directory-derived project. Refresh the fallback on dependent records.
CREATE TRIGGER IF NOT EXISTS recall_search_chain_project_au
AFTER UPDATE OF work_project_id ON task_chains
WHEN old.work_project_id IS NOT new.work_project_id
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  SELECT owner_user_id, 'task', task_id, 0, 'upsert'
    FROM tasks WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id
  UNION ALL
  SELECT owner_user_id, 'handoff', task_id, attempt_no, 'upsert'
    FROM task_attempt_facets WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id AND kind = 'handoff'
  UNION ALL
  SELECT owner_user_id, 'comment', comment_id, 0, 'upsert'
    FROM task_comments WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id;
END;

COMMIT;
