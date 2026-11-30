-- Attention refresh (plan A6).

-- The list and the projector read only live cards; finished rows need no index
-- here (retention has idx_cards_settled). Replaces idx_cards_attention.
CREATE INDEX IF NOT EXISTS idx_cards_live ON cards(owner_user_id, provider, card_id)
  WHERE status IN ('pending', 'snoozed');
DROP INDEX IF EXISTS idx_cards_attention;

-- One row per source changed since it was last projected. The triggers mark it
-- in the transaction that changes it, so a lost notification leaves the mark; a
-- projection clears it in its own transaction. The recheck reads only this table.
--   task           source_id = task_id
--   agent_message  source_id = agent_instance_id
--   memory         source_id = memory_id
CREATE TABLE IF NOT EXISTS attention_source_marks (
    owner_user_id TEXT NOT NULL,
    source_kind TEXT NOT NULL CHECK (source_kind IN ('task', 'agent_message', 'memory')),
    source_id TEXT NOT NULL,
    PRIMARY KEY (owner_user_id, source_kind, source_id)
) WITHOUT ROWID;

-- Tickets: the row, its reviews, its placement diagnosis, its assignment and the
-- state of its chain. Finished tickets are marked too: their card must retire.
CREATE TRIGGER IF NOT EXISTS attention_mark_task_insert AFTER INSERT ON tasks
WHEN NEW.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_task_update AFTER UPDATE ON tasks
WHEN NEW.owner_user_id != '' AND (
    NEW.state IS NOT OLD.state OR NEW.blocked_on_json IS NOT OLD.blocked_on_json
    OR NEW.requires_user_approval IS NOT OLD.requires_user_approval OR NEW.attempt_no IS NOT OLD.attempt_no
    OR NEW.brief_json IS NOT OLD.brief_json OR NEW.kind IS NOT OLD.kind OR NEW.title IS NOT OLD.title
    OR NEW.priority IS NOT OLD.priority OR NEW.bridge_id IS NOT OLD.bridge_id OR NEW.chain_id IS NOT OLD.chain_id
    OR NEW.publish_state IS NOT OLD.publish_state OR NEW.generated_by_json IS NOT OLD.generated_by_json
    OR NEW.updated_at IS NOT OLD.updated_at) BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_review_insert AFTER INSERT ON task_reviews
WHEN NEW.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_review_update AFTER UPDATE ON task_reviews
WHEN NEW.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_review_delete AFTER DELETE ON task_reviews
WHEN OLD.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (OLD.owner_user_id, 'task', OLD.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_facet_insert AFTER INSERT ON task_attempt_facets
WHEN NEW.kind = 'placement' AND NEW.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_facet_update AFTER UPDATE ON task_attempt_facets
WHEN NEW.kind = 'placement' AND NEW.owner_user_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_assignment_insert AFTER INSERT ON attention_assignments
WHEN NEW.source_task_id != '' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.source_task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_assignment_update AFTER UPDATE OF status ON attention_assignments
WHEN NEW.source_task_id != '' AND NEW.status IS NOT OLD.status BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.source_task_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_chain_update AFTER UPDATE ON task_chains
WHEN NEW.owner_user_id != '' AND (NEW.status IS NOT OLD.status OR NEW.publish_state IS NOT OLD.publish_state) BEGIN
    INSERT INTO attention_source_marks
      SELECT t.owner_user_id, 'task', t.task_id FROM tasks t
      WHERE t.chain_id = NEW.chain_id AND t.owner_user_id = NEW.owner_user_id AND t.state NOT IN ('done', 'cancelled')
      ON CONFLICT DO NOTHING;
    INSERT INTO attention_source_marks
      SELECT DISTINCT c.owner_user_id, 'agent_message', c.agent_instance_id FROM chat_conversations c
      WHERE c.chain_id = NEW.chain_id AND c.owner_user_id = NEW.owner_user_id AND c.agent_instance_id != ''
      ON CONFLICT DO NOTHING;
END;
-- Whether "agent not running" or a placement failure needs the user depends on
-- the machine being away.
CREATE TRIGGER IF NOT EXISTS attention_mark_bridge_status AFTER UPDATE ON bridges
WHEN NEW.status IS NOT OLD.status OR NEW.revoked_at IS NOT OLD.revoked_at BEGIN
    INSERT INTO attention_source_marks
      SELECT t.owner_user_id, 'task', t.task_id FROM tasks t
      WHERE t.owner_user_id = NEW.owner_user_id AND t.state NOT IN ('done', 'cancelled')
        AND (t.blocked_on_json LIKE '%agent_not_running%' OR EXISTS (
          SELECT 1 FROM task_attempt_facets f WHERE f.task_id = t.task_id AND f.attempt_no = t.attempt_no AND f.kind = 'placement'
            AND json_array_length(CASE WHEN json_valid(f.body_json) THEN f.body_json ELSE '{}' END, '$.failures') > 0))
      ON CONFLICT DO NOTHING;
END;
-- Ticket and question cards carry the agent's name.
CREATE TRIGGER IF NOT EXISTS attention_mark_agent_name AFTER UPDATE ON agent_instances
WHEN NEW.display_name IS NOT OLD.display_name BEGIN
    INSERT INTO attention_source_marks
      SELECT c.owner_user_id, 'agent_message', NEW.agent_instance_id FROM cards c
      WHERE c.card_id = 'crd_msg_' || NEW.agent_instance_id AND c.owner_user_id = NEW.owner_user_id AND c.status IN ('pending', 'snoozed')
      ON CONFLICT DO NOTHING;
    INSERT INTO attention_source_marks
      SELECT c.owner_user_id, 'task', substr(c.card_id, length('crd_task_') + 1) FROM cards c
      WHERE c.owner_user_id = NEW.owner_user_id AND c.status IN ('pending', 'snoozed') AND c.provider = 'task_validation'
        AND substr(c.card_id, 1, length('crd_task_')) = 'crd_task_'
        AND json_extract(CASE WHEN json_valid(c.details_json) THEN c.details_json ELSE '{}' END, '$.holder_instance_id') = NEW.agent_instance_id
      ON CONFLICT DO NOTHING;
END;

-- Questions: keyed by the agent instance of the conversation.
CREATE TRIGGER IF NOT EXISTS attention_mark_message_insert AFTER INSERT ON chat_messages
WHEN NEW.direction != 'agent_to_agent' BEGIN
    INSERT INTO attention_source_marks
      SELECT c.owner_user_id, 'agent_message', c.agent_instance_id FROM chat_conversations c
      WHERE c.conversation_id = NEW.conversation_id AND c.owner_user_id = NEW.owner_user_id AND c.owner_user_id != '' AND c.agent_instance_id != ''
      ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_message_update AFTER UPDATE ON chat_messages
WHEN NEW.direction != 'agent_to_agent' AND (NEW.body IS NOT OLD.body OR NEW.metadata_json IS NOT OLD.metadata_json OR NEW.read_at IS NOT OLD.read_at) BEGIN
    INSERT INTO attention_source_marks
      SELECT c.owner_user_id, 'agent_message', c.agent_instance_id FROM chat_conversations c
      WHERE c.conversation_id = NEW.conversation_id AND c.owner_user_id = NEW.owner_user_id AND c.owner_user_id != '' AND c.agent_instance_id != ''
      ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_linked_question AFTER INSERT ON linked_questions BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'task', NEW.task_id) ON CONFLICT DO NOTHING;
    INSERT INTO attention_source_marks
      SELECT c.owner_user_id, 'agent_message', c.agent_instance_id
      FROM chat_messages m JOIN chat_conversations c ON c.conversation_id = m.conversation_id
      WHERE m.message_id = NEW.source_message_id AND c.owner_user_id = NEW.owner_user_id AND c.agent_instance_id != ''
      ON CONFLICT DO NOTHING;
END;

-- Memory proposals. Expiry writes nothing: the recheck reads it from the cards.
CREATE TRIGGER IF NOT EXISTS attention_mark_memory_insert AFTER INSERT ON memories
WHEN NEW.owner_user_id NOT IN ('', 'system') AND NEW.status = 'pending' BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'memory', NEW.memory_id) ON CONFLICT DO NOTHING;
END;
CREATE TRIGGER IF NOT EXISTS attention_mark_memory_update AFTER UPDATE ON memories
WHEN NEW.owner_user_id NOT IN ('', 'system') AND (OLD.status = 'pending' OR NEW.status = 'pending') BEGIN
    INSERT INTO attention_source_marks VALUES (NEW.owner_user_id, 'memory', NEW.memory_id) ON CONFLICT DO NOTHING;
END;
