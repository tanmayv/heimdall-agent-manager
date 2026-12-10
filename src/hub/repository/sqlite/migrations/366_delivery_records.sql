-- Delivery records (checkpoint 2 of the delivery tracking plan).
-- The hub keeps what is wanted (a task's repo and destination) and one
-- filterable row of delivery facts per task. Commit lists and diffs are never
-- stored here; they come from the task's machine.

-- remote_url_norm empty = a local-only repo. Projects reach repos through
-- project_repos, so one repo can belong to several projects.
CREATE TABLE repos (
  repo_id TEXT PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 255),
  vcs TEXT NOT NULL CHECK(vcs IN ('git','jj')),
  remote_url_norm TEXT NOT NULL DEFAULT '' CHECK(length(CAST(remote_url_norm AS BLOB)) <= 2048),
  default_branch TEXT NOT NULL DEFAULT '' CHECK(length(CAST(default_branch AS BLOB)) <= 255),
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX idx_repos_owner_url ON repos(owner_user_id, remote_url_norm) WHERE remote_url_norm <> '';
CREATE INDEX idx_repos_owner ON repos(owner_user_id, name, repo_id);

CREATE TABLE project_repos (
  owner_user_id TEXT NOT NULL,
  project_id TEXT NOT NULL,
  repo_id TEXT NOT NULL REFERENCES repos ON DELETE CASCADE,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (project_id, repo_id)
) WITHOUT ROWID;
CREATE INDEX idx_project_repos_repo ON project_repos(repo_id, project_id);

-- '' = no repo (no tracking) / the repo's default branch.
ALTER TABLE tasks ADD COLUMN repo_id TEXT NOT NULL DEFAULT '';
ALTER TABLE tasks ADD COLUMN dest_ref TEXT NOT NULL DEFAULT '';
CREATE INDEX idx_tasks_chain_repo ON tasks(chain_id, owner_user_id, created_at DESC) WHERE repo_id <> '';

-- One row per task that has a repo. Each write replaces the whole row.
CREATE TABLE task_delivery (
  task_id TEXT PRIMARY KEY REFERENCES tasks ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  chain_id TEXT NOT NULL,
  project_id TEXT NOT NULL DEFAULT '',
  repo_id TEXT NOT NULL,
  dest_ref TEXT NOT NULL DEFAULT '',
  bridge_id TEXT NOT NULL DEFAULT '',
  attempt INTEGER NOT NULL DEFAULT 0,
  worktree TEXT NOT NULL DEFAULT 'none' CHECK(worktree IN ('none','preparing','ready','missing','failed')),
  worktree_path TEXT NOT NULL DEFAULT '',
  branch TEXT NOT NULL DEFAULT '',
  state TEXT NOT NULL CHECK(state IN ('working','no_changes','uncommitted','not_pushed','pushed','landed','attention')),
  base_sha TEXT NOT NULL DEFAULT '',
  head_sha TEXT NOT NULL DEFAULT '',
  commits_n INTEGER NOT NULL DEFAULT 0,
  files_n INTEGER NOT NULL DEFAULT 0,
  adds INTEGER NOT NULL DEFAULT 0,
  dels INTEGER NOT NULL DEFAULT 0,
  landed_sha TEXT NOT NULL DEFAULT '',
  landed_via TEXT NOT NULL DEFAULT '' CHECK(landed_via IN ('','merge','ancestry','patch','pr')),
  landed_at INTEGER NOT NULL DEFAULT 0,
  source TEXT NOT NULL DEFAULT '',
  observed_at INTEGER NOT NULL DEFAULT 0,
  note TEXT NOT NULL DEFAULT '',
  updated_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX idx_task_delivery_chain ON task_delivery(owner_user_id, chain_id, state);
CREATE INDEX idx_task_delivery_project ON task_delivery(owner_user_id, project_id, state);
CREATE INDEX idx_task_delivery_repo ON task_delivery(owner_user_id, repo_id, dest_ref, state);

-- Existing projects with a repo URL become repo records. Projects that share
-- a URL share one repo.
INSERT INTO repos(repo_id, owner_user_id, name, vcs, remote_url_norm, default_branch, created_at, updated_at)
SELECT 'repo_' || lower(hex(randomblob(8))), p.owner_user_id,
       CASE WHEN p.slug <> '' THEN p.slug ELSE trim(p.repo_url) END,
       CASE WHEN p.vcs_kind = 'jj' THEN 'jj' ELSE 'git' END,
       trim(p.repo_url), '', CAST(unixepoch('subsec') * 1000 AS INTEGER), CAST(unixepoch('subsec') * 1000 AS INTEGER)
FROM projects p
WHERE trim(p.repo_url) <> '' AND p.vcs_kind <> 'none'
  AND p.rowid = (SELECT min(q.rowid) FROM projects q
                 WHERE q.owner_user_id = p.owner_user_id AND trim(q.repo_url) = trim(p.repo_url) AND q.vcs_kind <> 'none');

INSERT INTO project_repos(owner_user_id, project_id, repo_id, created_at)
SELECT p.owner_user_id, p.project_id, r.repo_id, r.created_at
FROM projects p JOIN repos r ON r.owner_user_id = p.owner_user_id AND r.remote_url_norm = trim(p.repo_url)
WHERE trim(p.repo_url) <> '' AND p.vcs_kind <> 'none';
