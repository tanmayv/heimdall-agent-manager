-- A project chat also shows what its coordinator and other projects' coordinators
-- said to each other. Those rows are few among many, so each side gets its own
-- small index. The WHERE text must match the queries' (project_chat_sqlite.odin).
CREATE INDEX idx_chat_agent_received ON chat_messages(conversation_id, created_at DESC, message_id DESC)
  WHERE direction = 'agent_to_agent';
CREATE INDEX idx_chat_agent_sent ON chat_messages(owner_user_id, sender_agent_instance_id, created_at DESC, message_id DESC)
  WHERE direction = 'agent_to_agent';
