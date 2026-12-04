-- Expand the kind constraint while preserving every cursor and producer.
-- Do not copy chat or topic content into this invalidation log.
BEGIN;
DROP TRIGGER IF EXISTS recall_search_message_ai;
DROP TRIGGER IF EXISTS recall_search_message_au;
DROP TRIGGER IF EXISTS recall_search_message_ad;
DROP TRIGGER IF EXISTS recall_search_topic_ai;
DROP TRIGGER IF EXISTS recall_search_topic_au;
DROP TRIGGER IF EXISTS recall_search_topic_ad;
DROP TRIGGER IF EXISTS recall_search_message_conversation_au;
DROP TRIGGER IF EXISTS recall_search_message_conversation_ad;
DROP TRIGGER recall_search_task_ai;
DROP TRIGGER recall_search_task_au;
DROP TRIGGER recall_search_task_ad;
DROP TRIGGER recall_search_handoff_ai;
DROP TRIGGER recall_search_handoff_au;
DROP TRIGGER recall_search_handoff_ad;
DROP TRIGGER recall_search_comment_ai;
DROP TRIGGER recall_search_comment_au;
DROP TRIGGER recall_search_comment_ad;
DROP TRIGGER recall_search_memory_ai;
DROP TRIGGER recall_search_memory_au;
DROP TRIGGER recall_search_memory_ad;
DROP TRIGGER recall_search_memory_status_au;
DROP TRIGGER recall_search_task_metadata_au;
DROP TRIGGER recall_search_memory_metadata_au;
DROP TRIGGER recall_search_chain_project_au;
DROP TRIGGER recall_search_task_history_ai;
DROP TRIGGER recall_search_task_scope_ai;

DROP TRIGGER recall_digest_publish;
DROP TRIGGER recall_chain_tier_change;
DROP TRIGGER recall_completion_memory_scope_au;
DROP INDEX idx_recall_search_changes_owner_revision;
ALTER TABLE recall_search_changes RENAME TO recall_search_changes_previous;
CREATE TABLE IF NOT EXISTS recall_search_changes (
  revision INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_user_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('task', 'handoff', 'comment', 'memory', 'message', 'topic')),
  entity_id TEXT NOT NULL,
  attempt_no INTEGER NOT NULL DEFAULT 0,
  operation TEXT NOT NULL CHECK (operation IN ('upsert', 'delete'))
);
CREATE INDEX IF NOT EXISTS idx_recall_search_changes_owner_revision
  ON recall_search_changes(owner_user_id, revision);

INSERT INTO recall_search_changes
SELECT * FROM recall_search_changes_previous;
UPDATE sqlite_sequence SET seq = max(seq, coalesce(
  (SELECT seq FROM sqlite_sequence WHERE name = 'recall_search_changes_previous'), 0))
WHERE name = 'recall_search_changes';
DROP TABLE recall_search_changes_previous;
CREATE INDEX idx_recall_completion_memory_revision
  ON recall_search_changes(owner_user_id,revision) WHERE kind='memory';
CREATE INDEX idx_recall_search_changes_backfill ON recall_search_changes(owner_user_id, kind, entity_id);

CREATE TRIGGER IF NOT EXISTS recall_search_task_ai
AFTER INSERT ON tasks BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_au
AFTER UPDATE OF title, brief_json ON tasks
WHEN (old.title IS NOT new.title OR old.brief_json IS NOT new.brief_json) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_ad
AFTER DELETE ON tasks BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'task', old.task_id, 0, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_ai
AFTER INSERT ON task_attempt_facets
WHEN new.kind = 'handoff' BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'handoff', new.task_id, new.attempt_no, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_au
AFTER UPDATE OF body_json ON task_attempt_facets
WHEN new.kind = 'handoff' AND (old.body_json IS NOT new.body_json) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'handoff', new.task_id, new.attempt_no, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_handoff_ad
AFTER DELETE ON task_attempt_facets
WHEN old.kind = 'handoff' BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'handoff', old.task_id, old.attempt_no, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_ai
AFTER INSERT ON task_comments BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'comment', new.comment_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_au
AFTER UPDATE OF body ON task_comments
WHEN (old.body IS NOT new.body) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'comment', new.comment_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_comment_ad
AFTER DELETE ON task_comments BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'comment', old.comment_id, 0, 'delete');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_ai
AFTER INSERT ON memories BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_au
AFTER UPDATE OF title, description, body ON memories
WHEN (old.title IS NOT new.title OR old.description IS NOT new.description OR old.body IS NOT new.body) BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_ad
AFTER DELETE ON memories BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (old.owner_user_id, 'memory', old.memory_id, 0, 'delete');
END;

CREATE TRIGGER recall_search_memory_status_au
AFTER UPDATE OF status ON memories
WHEN old.status IS NOT new.status BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0,
          CASE WHEN new.status = 'active' THEN 'upsert' ELSE 'delete' END);
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_metadata_au
AFTER UPDATE OF chain_id, state, updated_at, description ON tasks
WHEN old.title IS new.title AND old.brief_json IS new.brief_json
  AND (old.chain_id IS NOT new.chain_id OR old.state IS NOT new.state OR old.updated_at IS NOT new.updated_at OR old.description IS NOT new.description)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_memory_metadata_au
AFTER UPDATE OF agent_ids, project_ids, updated_at ON memories
WHEN old.title IS new.title AND old.description IS new.description AND old.body IS new.body
  AND old.status IS new.status AND new.status = 'active'
  AND (old.agent_ids IS NOT new.agent_ids OR old.project_ids IS NOT new.project_ids OR old.updated_at IS NOT new.updated_at)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_chain_project_au
AFTER UPDATE OF work_project_id ON task_chains
WHEN old.work_project_id IS NOT new.work_project_id
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  SELECT owner_user_id, 'task', task_id, 0, 'upsert'
    FROM tasks WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id
  UNION ALL
  SELECT owner_user_id, 'handoff', task_id, attempt_no, 'upsert'
    FROM task_attempt_facets WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id AND kind = 'handoff'
  UNION ALL
  SELECT owner_user_id, 'comment', comment_id, 0, 'upsert'
    FROM task_comments WHERE owner_user_id = new.owner_user_id AND chain_id = new.chain_id;
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_history_ai
AFTER INSERT ON task_events
WHEN new.kind IN (
  'review_posted', 'changes_requested', 'approved', 'blocked', 'answered',
  'cancelled', 'reopened', 'merge_conflict', 'lease_granted', 'lease_expired',
  'migrated', 'recovery_opened', 'recovery_resolved', 'recovery_escalated'
) AND EXISTS (
  SELECT 1 FROM tasks t WHERE t.task_id = new.task_id
    AND t.owner_user_id = new.owner_user_id AND t.chain_id = new.chain_id
)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.task_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_search_task_scope_ai
AFTER INSERT ON work_scope_decisions
WHEN new.item_kind = 'task' AND new.action = 'exclude' AND EXISTS (
  SELECT 1 FROM tasks t WHERE t.task_id = new.item_id
    AND t.owner_user_id = new.owner_user_id AND t.chain_id = new.chain_id
)
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'task', new.item_id, 0, 'upsert');
END;

CREATE TRIGGER IF NOT EXISTS recall_digest_publish
AFTER INSERT ON recall_chain_digests BEGIN
  INSERT INTO task_chain_search_changes(owner_user_id,chain_id,operation)
    SELECT owner_user_id,chain_id,'upsert' FROM work_chain_completions WHERE completion_id=new.completion_id;
  INSERT INTO recall_search_changes(owner_user_id,kind,entity_id,attempt_no,operation)
    SELECT x.owner_user_id,'task',t.task_id,0,'upsert' FROM work_chain_completions x
    JOIN tasks t ON t.owner_user_id=x.owner_user_id AND t.chain_id=x.chain_id
    WHERE x.completion_id=new.completion_id
    UNION ALL
    SELECT x.owner_user_id,'handoff',f.task_id,f.attempt_no,'upsert' FROM work_chain_completions x
    JOIN task_attempt_facets f ON f.owner_user_id=x.owner_user_id AND f.chain_id=x.chain_id AND f.kind='handoff'
    WHERE x.completion_id=new.completion_id
    UNION ALL
    SELECT x.owner_user_id,'comment',c.comment_id,0,'upsert' FROM work_chain_completions x
    JOIN task_comments c ON c.owner_user_id=x.owner_user_id AND c.chain_id=x.chain_id
    WHERE x.completion_id=new.completion_id;
END;

CREATE TRIGGER IF NOT EXISTS recall_chain_tier_change
AFTER UPDATE OF status ON task_chains
WHEN old.status IS NOT new.status
 AND (old.status IN ('completed','archived') OR new.status IN ('completed','archived'))
BEGIN
  INSERT INTO recall_search_changes(owner_user_id,kind,entity_id,attempt_no,operation)
    SELECT new.owner_user_id,'task',task_id,0,'upsert' FROM tasks
     WHERE owner_user_id=new.owner_user_id AND chain_id=new.chain_id
    UNION ALL
    SELECT new.owner_user_id,'handoff',task_id,attempt_no,'upsert' FROM task_attempt_facets
     WHERE owner_user_id=new.owner_user_id AND chain_id=new.chain_id AND kind='handoff'
    UNION ALL
    SELECT new.owner_user_id,'comment',comment_id,0,'upsert' FROM task_comments
     WHERE owner_user_id=new.owner_user_id AND chain_id=new.chain_id;
END;

CREATE TRIGGER IF NOT EXISTS recall_completion_memory_scope_au
AFTER UPDATE OF project_ids,agent_ids,template_ids,bridge_ids ON memories
WHEN old.status IS new.status AND old.title IS new.title AND old.description IS new.description AND old.body IS new.body
  AND (
    (new.status='pending' AND (
      old.project_ids IS NOT new.project_ids OR old.agent_ids IS NOT new.agent_ids
      OR old.template_ids IS NOT new.template_ids OR old.bridge_ids IS NOT new.bridge_ids
    ))
    OR (new.status='active'
      AND old.project_ids IS new.project_ids AND old.agent_ids IS new.agent_ids AND old.updated_at IS new.updated_at
      AND (old.template_ids IS NOT new.template_ids OR old.bridge_ids IS NOT new.bridge_ids))
  )
BEGIN
  INSERT INTO recall_search_changes(owner_user_id,kind,entity_id,attempt_no,operation)
  VALUES(new.owner_user_id,'memory',new.memory_id,0,
    CASE WHEN new.status='active' THEN 'upsert' ELSE 'delete' END);
END;

CREATE TRIGGER recall_search_message_ai
AFTER INSERT ON chat_messages BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (new.owner_user_id, 'message', new.message_id, 'upsert');
END;

CREATE TRIGGER recall_search_message_au
AFTER UPDATE OF body, message_status, conversation_id, direction ON chat_messages BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (new.owner_user_id, 'message', new.message_id, 'upsert');
END;

CREATE TRIGGER recall_search_message_ad
AFTER DELETE ON chat_messages BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (old.owner_user_id, 'message', old.message_id, 'delete');
END;

INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
SELECT src.owner_user_id, 'message', src.message_id, 'upsert' FROM chat_messages src
WHERE NOT EXISTS (SELECT 1 FROM recall_search_changes r
  WHERE r.owner_user_id = src.owner_user_id AND r.kind = 'message' AND r.entity_id = src.message_id);

CREATE TRIGGER recall_search_topic_ai
AFTER INSERT ON knowledge_topics BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (new.owner_user_id, 'topic', new.topic_id, 'upsert');
END;

CREATE TRIGGER recall_search_topic_au
AFTER UPDATE OF revision, header, sections_json, freshness ON knowledge_topics BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (new.owner_user_id, 'topic', new.topic_id, 'upsert');
END;

CREATE TRIGGER recall_search_topic_ad
AFTER DELETE ON knowledge_topics BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (old.owner_user_id, 'topic', old.topic_id, 'delete');
END;

INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
SELECT src.owner_user_id, 'topic', src.topic_id, 'upsert' FROM knowledge_topics src
WHERE NOT EXISTS (SELECT 1 FROM recall_search_changes r
  WHERE r.owner_user_id = src.owner_user_id AND r.kind = 'topic' AND r.entity_id = src.topic_id);

-- Conversation scoping can change independently of message prose.
CREATE INDEX IF NOT EXISTS idx_recall_messages_conversation
ON chat_messages(conversation_id, owner_user_id);
CREATE TRIGGER recall_search_message_conversation_au
AFTER UPDATE OF project_id, chain_id ON chat_conversations
WHEN old.project_id IS NOT new.project_id OR old.chain_id IS NOT new.chain_id
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  SELECT owner_user_id, 'message', message_id, 'upsert' FROM chat_messages
  WHERE conversation_id = new.conversation_id AND owner_user_id = new.owner_user_id;
END;
CREATE TRIGGER recall_search_message_conversation_ad
AFTER DELETE ON chat_conversations
BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  SELECT owner_user_id, 'message', message_id, 'delete' FROM chat_messages
  WHERE conversation_id = old.conversation_id AND owner_user_id = old.owner_user_id;
END;

DROP INDEX idx_recall_search_changes_backfill;
COMMIT;
