BEGIN IMMEDIATE;
ALTER TABLE conversation_message_requests ADD COLUMN body_digest TEXT NOT NULL DEFAULT '';
CREATE INDEX idx_chat_transcribing_recent ON chat_messages(created_at,message_id)
    WHERE message_status='transcribing' AND direction='user_to_agent';
CREATE INDEX idx_chat_voice_note_owner_recent ON chat_messages(owner_user_id,created_at)
    WHERE direction='user_to_agent';
COMMIT;
