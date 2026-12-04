BEGIN;

CREATE INDEX IF NOT EXISTS idx_work_chain_completions_latest
  ON work_chain_completions(owner_user_id,chain_id,completion_id DESC);

CREATE INDEX IF NOT EXISTS idx_recall_completion_memory_revision
  ON recall_search_changes(owner_user_id,revision) WHERE kind='memory';

CREATE INDEX IF NOT EXISTS idx_recall_completion_memory_pages
  ON memories(owner_user_id,memory_id) WHERE status IN ('active','pending');

CREATE TABLE IF NOT EXISTS recall_chain_digests (
  completion_id INTEGER PRIMARY KEY REFERENCES work_chain_completions(completion_id),
  digest TEXT NOT NULL
);

-- A digest replaces the chain description in the Bridge index. Reissue
-- constituent invalidations so compaction is physical and reopening is
-- reversible. The underlying content is never modified.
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

-- Pending and active candidates participate in completion deduplication.
-- Existing recall metadata triggers only cover a subset of scope changes.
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

COMMIT;
