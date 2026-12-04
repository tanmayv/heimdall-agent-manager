BEGIN;

ALTER TABLE memories ADD COLUMN supersedes TEXT NOT NULL DEFAULT '';
ALTER TABLE memories ADD COLUMN superseded_by TEXT NOT NULL DEFAULT '';
ALTER TABLE memories ADD COLUMN archived_from TEXT NOT NULL DEFAULT '';
ALTER TABLE memories ADD COLUMN delivered INTEGER NOT NULL DEFAULT 0;
ALTER TABLE memories ADD COLUMN retrieved INTEGER NOT NULL DEFAULT 0;
ALTER TABLE memories ADD COLUMN cited INTEGER NOT NULL DEFAULT 0;
ALTER TABLE memories ADD COLUMN last_used_at TEXT NOT NULL DEFAULT '';

-- Status changes invalidate recall even when content is unchanged. Historical
-- upserts are also filtered against live status at feed hydration.
CREATE TRIGGER recall_search_memory_status_au
AFTER UPDATE OF status ON memories
WHEN old.status IS NOT new.status BEGIN
  INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
  VALUES (new.owner_user_id, 'memory', new.memory_id, 0,
          CASE WHEN new.status = 'active' THEN 'upsert' ELSE 'delete' END);
END;

-- Previously shipped feeds could index non-active rows. Evict those on upgrade.
INSERT INTO recall_search_changes(owner_user_id, kind, entity_id, attempt_no, operation)
SELECT owner_user_id, 'memory', memory_id, 0, 'delete'
FROM memories WHERE status <> 'active';

COMMIT;
