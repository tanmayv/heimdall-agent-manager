BEGIN IMMEDIATE;

ALTER TABLE tasks ADD COLUMN task_key TEXT NOT NULL DEFAULT '';

-- Preserve legacy IDs and references. Only IDs outside the Hub's task_ namespace
-- become keys. A binary substring comparison treats the underscore literally.
-- Key-only changes do not need to update search. Preserve the search trigger
-- exactly as it was after the metadata-only backfill.
DROP TRIGGER tasks_fts_au;
UPDATE tasks SET task_key = task_id WHERE substr(task_id, 1, 5) <> 'task_';
CREATE TRIGGER tasks_fts_au AFTER UPDATE ON tasks BEGIN
  INSERT INTO tasks_fts(tasks_fts, rowid, title, description) VALUES('delete', old.rowid, old.title, old.description);
  INSERT INTO tasks_fts(rowid, title, description) VALUES (new.rowid, new.title, new.description);
END;

CREATE UNIQUE INDEX idx_tasks_chain_key ON tasks (chain_id, task_key) WHERE task_key <> '';

COMMIT;
