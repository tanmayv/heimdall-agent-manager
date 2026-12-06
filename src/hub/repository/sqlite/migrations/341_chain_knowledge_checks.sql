BEGIN;

-- One knowledge-check row per chain (REQ-TOPQ-2). The Bridge moves
-- unchecked -> needs_action | no_action; the consuming agent moves
-- needs_action -> handled. Completing or reopening the chain, or writing a
-- non-cancelled task after the watermark, resets it to unchecked with a new
-- generation, so a result computed for an older generation is rejected.
-- Ids, enums and timestamps only: no task or chain text.
CREATE TABLE IF NOT EXISTS chain_knowledge_checks (
  chain_id TEXT PRIMARY KEY REFERENCES task_chains(chain_id) ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'unchecked'
    CHECK (state IN ('unchecked','needs_action','no_action','handled')),
  generation INTEGER NOT NULL DEFAULT 1,
  -- Pull cursor: increases each time the row returns to unchecked.
  queue_seq INTEGER NOT NULL DEFAULT 0,
  -- updated_at of the newest task the last recorded check covered.
  watermark TEXT NOT NULL DEFAULT '',
  outcome TEXT NOT NULL DEFAULT '' CHECK (outcome IN ('','acted','discarded')),
  unchecked_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ','now')),
  checked_at TEXT NOT NULL DEFAULT '',
  handled_at TEXT NOT NULL DEFAULT ''
);

-- MAX(queue_seq) runs on every requeue, including task writes.
CREATE INDEX IF NOT EXISTS idx_chain_knowledge_checks_seq
  ON chain_knowledge_checks(queue_seq);

CREATE INDEX IF NOT EXISTS idx_chain_knowledge_checks_unchecked
  ON chain_knowledge_checks(owner_user_id,queue_seq) WHERE state='unchecked';

CREATE TRIGGER IF NOT EXISTS chain_knowledge_check_completed
AFTER UPDATE OF status ON task_chains
WHEN new.status='completed' AND old.status IS NOT 'completed' AND old.status IS NOT 'archived'
BEGIN
  INSERT INTO chain_knowledge_checks(chain_id,owner_user_id,queue_seq)
    VALUES(new.chain_id,new.owner_user_id,(SELECT COALESCE(MAX(queue_seq),0)+1 FROM chain_knowledge_checks))
  ON CONFLICT(chain_id) DO UPDATE SET
    state='unchecked', generation=generation+1, queue_seq=excluded.queue_seq,
    outcome='', unchecked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now');
END;

CREATE TRIGGER IF NOT EXISTS chain_knowledge_check_reopened
AFTER UPDATE OF status ON task_chains
WHEN old.status IN ('completed','archived') AND new.status NOT IN ('completed','archived')
BEGIN
  UPDATE chain_knowledge_checks SET
    state='unchecked', generation=generation+1,
    queue_seq=(SELECT COALESCE(MAX(queue_seq),0)+1 FROM chain_knowledge_checks),
    outcome='', unchecked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
  WHERE chain_id=new.chain_id;
END;

-- Timestamps have one-second resolution, so a write in the same second as the
-- watermark also counts (>=): a repeat check is cheap, a missed task is not.
CREATE TRIGGER IF NOT EXISTS chain_knowledge_check_task_insert
AFTER INSERT ON tasks WHEN new.state IS NOT 'cancelled'
BEGIN
  UPDATE chain_knowledge_checks SET
    state='unchecked', generation=generation+1,
    queue_seq=(SELECT COALESCE(MAX(queue_seq),0)+1 FROM chain_knowledge_checks),
    outcome='', unchecked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
  WHERE chain_id=new.chain_id AND new.updated_at>=watermark;
END;

CREATE TRIGGER IF NOT EXISTS chain_knowledge_check_task_update
AFTER UPDATE OF updated_at ON tasks
WHEN new.state IS NOT 'cancelled' AND new.updated_at IS NOT old.updated_at
BEGIN
  UPDATE chain_knowledge_checks SET
    state='unchecked', generation=generation+1,
    queue_seq=(SELECT COALESCE(MAX(queue_seq),0)+1 FROM chain_knowledge_checks),
    outcome='', unchecked_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
  WHERE chain_id=new.chain_id AND new.updated_at>=watermark;
END;

-- Chains completed before this migration start as no_action at their newest
-- task, so only later changes queue them; resetting state to 'unchecked'
-- queues the history deliberately.
INSERT OR IGNORE INTO chain_knowledge_checks(chain_id,owner_user_id,state,watermark,checked_at)
  SELECT c.chain_id,c.owner_user_id,'no_action',
    COALESCE((SELECT MAX(t.updated_at) FROM tasks t WHERE t.chain_id=c.chain_id),''),
    strftime('%Y-%m-%dT%H:%M:%SZ','now')
  FROM task_chains c WHERE c.status IN ('completed','archived');

COMMIT;
