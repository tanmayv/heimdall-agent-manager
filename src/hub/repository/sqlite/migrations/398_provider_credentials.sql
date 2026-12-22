-- C3.3 (plan docs/plans/c3-remote-bridge-runtime-increments.md §3.5, REQ-CLD-9): the
-- owner's sealed provider credential for the cloud bridge (a `claude setup-token` OAuth
-- token or an API key). CIPHERTEXT ONLY: envelope is a vault v2 token sealed under AAD
-- heimdall-provider-credential-v1|<owner>|<provider>|<kind> (src/lib/vault/provider_credential.odin,
-- fixture docs/fixtures/provider_credential_envelope.json). The hub holds no key that
-- opens it. version is the ETag of GET /api/v1/bridge/self/provider-credential and
-- grows by one on every write. updated_by names the writer (bridge:<id> or user:<id>).
-- C6 writes the same table through its own user route; every write is audited (insert
-- and replace by triggers, delete by the repository). The audit rows carry no envelope.
-- A version is never reused for an (owner, provider), even across a delete: a new row
-- starts at 1 + the highest audited version, so a cached ETag never matches new content.
BEGIN IMMEDIATE;

CREATE TABLE provider_credentials (
  owner_user_id TEXT NOT NULL,
  provider TEXT NOT NULL CHECK (provider = 'claude'),
  kind TEXT NOT NULL CHECK (kind IN ('oauth_token', 'api_key')),
  envelope TEXT NOT NULL CHECK (substr(envelope, 1, 9) = 'vault:v2:' AND length(envelope) <= 16384),
  version INTEGER NOT NULL CHECK (version >= 1),
  updated_at TEXT NOT NULL,
  updated_by TEXT NOT NULL CHECK (length(updated_by) BETWEEN 1 AND 300),
  PRIMARY KEY (owner_user_id, provider)
) WITHOUT ROWID;

CREATE TABLE provider_credential_writes (
  id INTEGER PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  provider TEXT NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('stored', 'replaced', 'deleted')),
  kind TEXT NOT NULL,
  version INTEGER NOT NULL,
  actor TEXT NOT NULL,
  at TEXT NOT NULL
);

CREATE INDEX provider_credential_writes_owner ON provider_credential_writes(owner_user_id, id);

CREATE TRIGGER provider_credentials_stored AFTER INSERT ON provider_credentials
BEGIN
  INSERT INTO provider_credential_writes (owner_user_id, provider, action, kind, version, actor, at)
  VALUES (NEW.owner_user_id, NEW.provider, 'stored', NEW.kind, NEW.version, NEW.updated_by, NEW.updated_at);
END;

CREATE TRIGGER provider_credentials_replaced AFTER UPDATE ON provider_credentials
BEGIN
  INSERT INTO provider_credential_writes (owner_user_id, provider, action, kind, version, actor, at)
  VALUES (NEW.owner_user_id, NEW.provider, 'replaced', NEW.kind, NEW.version, NEW.updated_by, NEW.updated_at);
END;

-- A delete is audited by the repository (provider_credential_delete), which writes the
-- 'deleted' row with the real actor and time in the same savepoint as the DELETE: a
-- trigger could only name OLD.updated_by, the last writer.

COMMIT;
