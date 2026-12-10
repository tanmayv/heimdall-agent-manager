-- GitHub connection for delivery (forge sync, contracts/forge_wire.odin).
-- Installations a user linked through "Connect GitHub"; webhooks name the
-- installation, and only its linked users' repos are touched.
CREATE TABLE forge_github_installations (
  owner_user_id TEXT NOT NULL,
  installation_id INTEGER NOT NULL CHECK(installation_id > 0),
  account_login TEXT NOT NULL DEFAULT '' CHECK(length(CAST(account_login AS BLOB)) <= 255),
  account_type TEXT NOT NULL DEFAULT '' CHECK(length(CAST(account_type AS BLOB)) <= 32),
  repository_selection TEXT NOT NULL DEFAULT '' CHECK(length(CAST(repository_selection AS BLOB)) <= 32),
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (owner_user_id, installation_id)
) WITHOUT ROWID;
CREATE INDEX idx_forge_github_installation ON forge_github_installations(installation_id, owner_user_id);

-- One-time states of a connect flow: bound to the user who started it and
-- used once, so a callback can't link someone else's GitHub to this account.
CREATE TABLE forge_connect_states (
  state_hash TEXT PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  forge TEXT NOT NULL CHECK(forge IN ('github')),
  expires_at INTEGER NOT NULL
) WITHOUT ROWID;

-- Webhook deliveries already applied (X-GitHub-Delivery), so a redelivery
-- is answered without acting twice. Old rows are pruned on insert.
CREATE TABLE forge_webhook_deliveries (
  delivery_id TEXT PRIMARY KEY CHECK(length(CAST(delivery_id AS BLOB)) BETWEEN 1 AND 128),
  received_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX idx_forge_webhook_deliveries_at ON forge_webhook_deliveries(received_at);
