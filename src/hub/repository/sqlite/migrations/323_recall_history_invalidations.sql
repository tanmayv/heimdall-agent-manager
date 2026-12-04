BEGIN;

-- Recall rebuilds in memory and replays task upserts from revision zero.
-- Migration 320 already seeded every task. Reuse that owner's task key
-- for new history changes, without copying event prose or source rows.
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

CREATE INDEX IF NOT EXISTS idx_recall_task_scope_history
ON work_scope_decisions(owner_user_id, chain_id, item_id, decision_id)
WHERE item_kind = 'task' AND action = 'exclude';

COMMIT;
