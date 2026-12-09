-- Which machines hold a clone of a repo, as last reported by those machines.
-- Information for people and agents choosing where to run work; the hub never
-- routes, places or merges by it.
CREATE TABLE IF NOT EXISTS machine_repos (
  owner_user_id TEXT NOT NULL,
  bridge_id     TEXT NOT NULL,
  repo_id       TEXT NOT NULL,
  path          TEXT NOT NULL DEFAULT '' CHECK(length(CAST(path AS BLOB)) <= 4096),
  kind          TEXT NOT NULL DEFAULT 'managed' CHECK(kind IN ('managed','linked')),
  seen_at       INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (owner_user_id, bridge_id, repo_id)
);
CREATE INDEX IF NOT EXISTS idx_machine_repos_repo ON machine_repos(owner_user_id, repo_id);
