BEGIN IMMEDIATE;

ALTER TABLE tasks ADD COLUMN task_key TEXT NOT NULL DEFAULT '';

-- Preserve legacy IDs and references. Only IDs outside the Hub's task_ namespace
-- become keys. A binary substring comparison treats the underscore literally.
-- Frozen/imported sources keep the empty default: their canonical IDs and rows
-- are already sealed and must not be written.
-- Key-only changes do not need to update search. Preserve the search trigger
-- exactly as it was after the metadata-only backfill.
DROP TRIGGER tasks_fts_au;
UPDATE tasks SET task_key = task_id
WHERE substr(task_id, 1, 5) <> 'task_'
  AND chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains);
CREATE TRIGGER tasks_fts_au AFTER UPDATE ON tasks BEGIN
  INSERT INTO tasks_fts(tasks_fts, rowid, title, description) VALUES('delete', old.rowid, old.title, old.description);
  INSERT INTO tasks_fts(rowid, title, description) VALUES (new.rowid, new.title, new.description);
END;

-- Every creator shares this namespace. In particular, an ordinary insert
-- must not generate an ID that would steal a previously assigned key.
-- Exclude self so the BEFORE INSERT arm of an upsert permits legacy edits.
CREATE TRIGGER tasks_reference_names_reserved BEFORE INSERT ON tasks
WHEN EXISTS (
  SELECT 1 FROM tasks
  WHERE chain_id = NEW.chain_id AND owner_user_id = NEW.owner_user_id
    AND task_key = NEW.task_id AND task_key <> '' AND task_id <> NEW.task_id
) OR (
  NEW.task_key <> '' AND EXISTS (
    SELECT 1 FROM tasks WHERE task_id = NEW.task_key AND chain_id = NEW.chain_id
      AND owner_user_id = NEW.owner_user_id AND task_id <> NEW.task_id
  )
)
BEGIN
  SELECT RAISE(ABORT, 'task reference name already reserved');
END;

CREATE UNIQUE INDEX idx_tasks_chain_key ON tasks (chain_id, task_key) WHERE task_key <> '';

COMMIT;
