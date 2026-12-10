-- Pull requests in a chain (the PR stage of delivery tracking).
-- A chain's PRs are links a person (or later a forge) added; task_prs says
-- which tasks' work each PR carries. While a PR is open, its pushed tasks
-- show as "In PR"; a PR marked merged lands them (landed_via 'pr').
CREATE TABLE chain_prs (
  pr_id TEXT PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  chain_id TEXT NOT NULL REFERENCES task_chains(chain_id) ON DELETE CASCADE,
  repo_id TEXT NOT NULL DEFAULT '',
  number INTEGER NOT NULL DEFAULT 0,
  url TEXT NOT NULL CHECK(length(CAST(url AS BLOB)) BETWEEN 1 AND 2048),
  title TEXT NOT NULL DEFAULT '' CHECK(length(CAST(title AS BLOB)) <= 512),
  head_branch TEXT NOT NULL DEFAULT '' CHECK(length(CAST(head_branch AS BLOB)) <= 255),
  base_branch TEXT NOT NULL DEFAULT '' CHECK(length(CAST(base_branch AS BLOB)) <= 255),
  state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open','draft','merged','closed')),
  merge_sha TEXT NOT NULL DEFAULT '',
  source TEXT NOT NULL DEFAULT 'manual' CHECK(source IN ('manual','forge')),
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX idx_chain_prs_url ON chain_prs(owner_user_id, chain_id, url);
CREATE INDEX idx_chain_prs_chain ON chain_prs(owner_user_id, chain_id, created_at);

-- how: 'hand' = a person added the task; 'branch' = the PR's head branch is
-- the task's branch.
CREATE TABLE task_prs (
  pr_id TEXT NOT NULL REFERENCES chain_prs(pr_id) ON DELETE CASCADE,
  task_id TEXT NOT NULL REFERENCES tasks(task_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  how TEXT NOT NULL DEFAULT 'hand' CHECK(how IN ('hand','branch')),
  created_at INTEGER NOT NULL,
  PRIMARY KEY (pr_id, task_id)
) WITHOUT ROWID;
CREATE INDEX idx_task_prs_task ON task_prs(owner_user_id, task_id, pr_id);
