-- Remote bridges (C11.4, P-cloud3 §4.2): the hub's half of a remote bridge's split
-- wrap key, and an audit row for every release of it. The bridge seals its
-- persistent wrap private key under KDF(its Cloudflare-side secret, this half), so
-- neither a dump of the bridge's saved state nor this database alone opens the
-- vault. The half is generated when the remote bridge's approval commits, released
-- only to an authenticated boot of that live identity, and deleted when the identity
-- is revoked or retired. It never appears in any other table, response or log.
BEGIN IMMEDIATE;

CREATE TABLE vault_remote_bridge_halves (
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  hub_half TEXT NOT NULL CHECK(length(hub_half) = 64 AND hub_half NOT GLOB '*[^0-9a-f]*'),
  created_at TEXT NOT NULL,
  PRIMARY KEY (user_id, device_id)
);

CREATE TABLE vault_remote_bridge_releases (
  id INTEGER PRIMARY KEY,
  user_id TEXT NOT NULL,
  device_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL,
  directory_version INTEGER NOT NULL,
  current_epoch INTEGER NOT NULL,
  released_at TEXT NOT NULL
);

CREATE INDEX vault_remote_bridge_releases_device ON vault_remote_bridge_releases(user_id, device_id, id);

COMMIT;
