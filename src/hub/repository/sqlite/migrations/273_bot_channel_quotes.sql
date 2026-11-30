-- Only canonical IDs, never a copy of the quoted content or provider payload.
-- The source follows message retention. A removed destination becomes unavailable.
CREATE TABLE bot_channel_quote_refs (
    message_id TEXT PRIMARY KEY NOT NULL REFERENCES chat_messages(message_id) ON DELETE CASCADE,
    target_message_id TEXT NOT NULL DEFAULT '',
    CHECK (message_id <> target_message_id)
);
CREATE INDEX bot_channel_origins_binding_provider_message
    ON bot_channel_conversion_origins(binding_id, external_message_id) WHERE external_message_id <> '';

-- A send's account cannot be reconstructed safely from its triggering input
-- if a provider configuration changed. Previous receipts keep empty provenance.
ALTER TABLE bot_channel_reply_parts ADD COLUMN provider_account_id TEXT NOT NULL DEFAULT '';
