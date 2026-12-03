CREATE TABLE work_integration_links (
  original_task_id TEXT NOT NULL PRIMARY KEY REFERENCES tasks ON DELETE CASCADE,
  integrate_task_id TEXT NOT NULL UNIQUE REFERENCES tasks ON DELETE CASCADE,
  CHECK(original_task_id <> integrate_task_id)
) WITHOUT ROWID;
