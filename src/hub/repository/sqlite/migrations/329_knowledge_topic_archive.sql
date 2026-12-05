BEGIN;

ALTER TABLE knowledge_topics ADD COLUMN archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1));
ALTER TABLE knowledge_topics ADD COLUMN sealed_status_reason TEXT NOT NULL DEFAULT '';

-- Preserve the namespace key index. Only visibility changes.
DROP TRIGGER recall_search_topic_au;
CREATE TRIGGER recall_search_topic_au
AFTER UPDATE OF revision, header, sections_json, freshness, archived ON knowledge_topics BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, operation)
  VALUES (new.owner_user_id, 'topic', new.topic_id, CASE new.archived WHEN 1 THEN 'delete' ELSE 'upsert' END);
END;

COMMIT;
