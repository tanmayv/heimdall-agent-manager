-- Latest menu per pairing. Pending/unknown provider sends are not actionable.
CREATE TABLE bot_whatsapp_restart_menus (
  binding_id TEXT PRIMARY KEY REFERENCES channel_bindings(binding_id) ON DELETE CASCADE,
  code TEXT NOT NULL UNIQUE,
  scope TEXT NOT NULL,
  choices_json TEXT NOT NULL,
  provider_message_id TEXT NOT NULL DEFAULT '',
  expires_at_ms INTEGER NOT NULL DEFAULT 0,
  consumed INTEGER NOT NULL DEFAULT 0 CHECK (consumed IN (0, 1))
);

-- Signed events are claimed before external effects, including menu sends.
CREATE TABLE bot_whatsapp_restart_events (
  event_hash TEXT PRIMARY KEY,
  received_ms INTEGER NOT NULL
);
CREATE INDEX bot_whatsapp_restart_events_age ON bot_whatsapp_restart_events(received_ms);
