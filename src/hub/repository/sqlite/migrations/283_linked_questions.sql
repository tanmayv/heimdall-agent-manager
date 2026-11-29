-- One source can bind once. Retain the binding after a block clears so an
-- unanswered chat control cannot become live again. Message removal owns GC.
CREATE TABLE linked_questions (
  source_message_id TEXT PRIMARY KEY REFERENCES chat_messages(message_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  task_id TEXT NOT NULL
);
CREATE INDEX idx_linked_questions_task ON linked_questions(owner_user_id, task_id);

-- With equality on both columns, SQLite can use the implicit rowid suffix
-- for the last visible insertion without walking the conversation history.
CREATE INDEX idx_chat_visible_conversation ON chat_messages(conversation_id, owner_user_id)
  WHERE direction != 'agent_to_agent';
