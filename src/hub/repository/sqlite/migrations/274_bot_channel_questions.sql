-- Only a capability identifier, expiry and mode. The actual question and
-- answer remain in their ordinary sealed chat rows.
CREATE TABLE bot_channel_questions (
    message_id TEXT PRIMARY KEY NOT NULL REFERENCES bot_channel_reply_outbox(reply_message_id),
    code TEXT UNIQUE NOT NULL CHECK (length(code) = 20),
    expires_at_ms INTEGER NOT NULL DEFAULT 0,
    native INTEGER NOT NULL DEFAULT 0 CHECK (native IN (0,1))
);
