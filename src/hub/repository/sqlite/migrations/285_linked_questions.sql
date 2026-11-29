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

-- Approval cards now participate in the same revision fence as the other
-- persisted attention cards.
DROP TRIGGER cards_attention_revision_insert;
DROP TRIGGER cards_attention_revision_update;

CREATE TRIGGER cards_attention_revision_insert
AFTER INSERT ON cards
WHEN NEW.kind IN ('task', 'message', 'memory', 'approval')
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;

CREATE TRIGGER cards_attention_revision_update
AFTER UPDATE ON cards
WHEN NEW.kind IN ('task', 'message', 'memory', 'approval') AND NEW.attention_revision = OLD.attention_revision
BEGIN
    INSERT INTO attention_card_revisions (owner_user_id, revision) VALUES (NEW.owner_user_id, 1)
      ON CONFLICT(owner_user_id) DO UPDATE SET revision = revision + 1;
    UPDATE cards SET attention_revision = (SELECT revision FROM attention_card_revisions WHERE owner_user_id = NEW.owner_user_id)
      WHERE card_id = NEW.card_id;
END;
