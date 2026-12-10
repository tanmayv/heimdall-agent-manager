-- The task search index covers title and description only, so it is
-- updated only when one of them is set. Before this, the index trigger
-- fired on every UPDATE of tasks; task_inherit_chain_repo (364) updates a
-- new row inside AFTER INSERT, before the index's own insert trigger runs,
-- so the index deleted a row it never had: SQLITE_CORRUPT ("database disk
-- image is malformed") on the insert and on later searches.
DROP TRIGGER IF EXISTS tasks_fts_au;
CREATE TRIGGER tasks_fts_au AFTER UPDATE OF title, description ON tasks BEGIN
  INSERT INTO tasks_fts(tasks_fts, rowid, title, description) VALUES('delete', old.rowid, old.title, old.description);
  INSERT INTO tasks_fts(rowid, title, description) VALUES (new.rowid, new.title, new.description);
END;

-- Repair an index damaged by the above.
INSERT INTO tasks_fts(tasks_fts) VALUES('rebuild');
