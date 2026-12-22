-- C12 (REQ-CLD-12): Git access for remote bridges through the GitHub App.
-- The owner's GitHub login, captured at "Connect GitHub" (GET /user with the
-- user token, which is used once and never stored). The hub checks the owner's
-- push permission on a repo with it before minting a repo-scoped token.
CREATE TABLE forge_github_users (
  owner_user_id TEXT PRIMARY KEY,
  github_user_id INTEGER NOT NULL DEFAULT 0,
  login TEXT NOT NULL CHECK(length(CAST(login AS BLOB)) BETWEEN 1 AND 255),
  updated_at INTEGER NOT NULL
) WITHOUT ROWID;

-- One row per repo-scoped token request (minted or refused). There is no token
-- column: tokens are returned once and never stored.
CREATE TABLE forge_git_token_mints (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_user_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL DEFAULT '',
  repo_id TEXT NOT NULL DEFAULT '',
  installation_id INTEGER NOT NULL DEFAULT 0,
  outcome TEXT NOT NULL CHECK(outcome IN ('minted', 'refused')),
  reason TEXT NOT NULL DEFAULT '' CHECK(length(CAST(reason AS BLOB)) <= 64),
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_forge_git_token_mints_owner ON forge_git_token_mints(owner_user_id, created_at);
