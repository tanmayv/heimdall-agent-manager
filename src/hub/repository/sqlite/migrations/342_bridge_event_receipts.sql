BEGIN;

-- One row per accepted Bridge event (REQ-TOPQ-4). A replay with the same key
-- is a duplicate and emits nothing. Rows are kept 30 days (event outbox prune)
-- and also bound each type's daily cap.
CREATE TABLE IF NOT EXISTS bridge_event_receipts (
  owner_user_id TEXT NOT NULL,
  bridge_id TEXT NOT NULL,
  event_type TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  received_at TEXT NOT NULL,
  PRIMARY KEY (owner_user_id,bridge_id,event_type,idempotency_key)
) WITHOUT ROWID;

CREATE INDEX IF NOT EXISTS idx_bridge_event_receipts_daily
  ON bridge_event_receipts(owner_user_id,event_type,received_at);
CREATE INDEX IF NOT EXISTS idx_bridge_event_receipts_received
  ON bridge_event_receipts(received_at);

COMMIT;
