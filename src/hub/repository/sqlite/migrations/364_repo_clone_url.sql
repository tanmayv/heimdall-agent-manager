-- The URL a machine clones from, as the user gave it. remote_url_norm stays
-- the identity; it is not always clonable (ssh://host/path drops the user).
ALTER TABLE repos ADD COLUMN clone_url TEXT NOT NULL DEFAULT '' CHECK(length(CAST(clone_url AS BLOB)) <= 2048);
UPDATE repos SET clone_url = coalesce((
  SELECT trim(p.repo_url) FROM project_repos pr JOIN projects p ON p.project_id = pr.project_id AND p.owner_user_id = pr.owner_user_id
  WHERE pr.repo_id = repos.repo_id AND trim(p.repo_url) <> '' ORDER BY p.rowid LIMIT 1), '')
WHERE clone_url = '';

-- A new task takes the repo and destination of its chain's most recent task
-- that has one, so most tasks need no setup. Fires only for a real insert.
CREATE TRIGGER task_inherit_chain_repo AFTER INSERT ON tasks
WHEN NEW.repo_id = '' BEGIN
  UPDATE tasks SET repo_id = p.repo_id, dest_ref = p.dest_ref
  FROM (SELECT repo_id, dest_ref FROM tasks
        WHERE chain_id = NEW.chain_id AND owner_user_id = NEW.owner_user_id AND task_id <> NEW.task_id AND repo_id <> ''
        ORDER BY created_at DESC, rowid DESC LIMIT 1) p
  WHERE tasks.task_id = NEW.task_id AND tasks.repo_id = '';
END;
