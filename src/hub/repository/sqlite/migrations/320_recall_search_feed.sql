-- Revisions record invalidations only. Searchable fields stay in their
-- canonical tables and are filtered for vault envelopes at delivery time.
BEGIN;

CREATE TABLE IF NOT EXISTS recall_search_changes (
  revision INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_user_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('task', 'handoff', 'comment', 'memory')),
  entity_id TEXT NOT NULL,
  attempt_no INTEGER NOT NULL DEFAULT 0,
  operation TEXT NOT NULL CHECK (operation IN ('upsert', 'delete'))
);
CREATE INDEX IF NOT EXISTS idx_recall_search_changes_owner_revision
  ON recall_search_changes(owner_user_id, revision);

-- On upgrade, seed all existing entities. The guard also handles retry
-- after the transaction committed but before the migration ledger write.
INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
SELECT owner_user_id, kind, entity_id, attempt_no, 'upsert' FROM (
  SELECT owner_user_id, 'task' AS kind, task_id AS entity_id, 0 AS attempt_no FROM tasks
  UNION ALL SELECT owner_user_id, 'handoff', task_id, attempt_no FROM task_attempt_facets WHERE kind = 'handoff'
  UNION ALL SELECT owner_user_id, 'comment', comment_id, 0 FROM task_comments
  UNION ALL SELECT owner_user_id, 'memory', memory_id, 0 FROM memories
) WHERE NOT EXISTS (SELECT 1 FROM recall_search_changes);

CREATE TRIGGER IF NOT EXISTS recall_search_task_ai
AFTER INSERT ON tasks BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_au
AFTER UPDATE OF title, brief_json ON tasks
WHEN (old.title IS NOT new.title OR old.brief_json IS NOT new.brief_json) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_ad
AFTER DELETE ON tasks BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'task', old.task_id, 0, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_ai
AFTER INSERT ON task_attempt_facets
WHEN new.kind = 'handoff' BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'handoff', new.task_id, new.attempt_no, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_au
AFTER UPDATE OF body_json ON task_attempt_facets
WHEN new.kind = 'handoff' AND (old.body_json IS NOT new.body_json) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'handoff', new.task_id, new.attempt_no, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_ad
AFTER DELETE ON task_attempt_facets
WHEN old.kind = 'handoff' BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'handoff', old.task_id, old.attempt_no, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_ai
AFTER INSERT ON task_comments BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'comment', new.comment_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_au
AFTER UPDATE OF body ON task_comments
WHEN (old.body IS NOT new.body) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'comment', new.comment_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_ad
AFTER DELETE ON task_comments BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'comment', old.comment_id, 0, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_ai
AFTER INSERT ON memories BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_au
AFTER UPDATE OF title, description, body ON memories
WHEN (old.title IS NOT new.title OR old.description IS NOT new.description OR old.body IS NOT new.body) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_ad
AFTER DELETE ON memories BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'memory', old.memory_id, 0, 'delete');
END;

COMMIT;
