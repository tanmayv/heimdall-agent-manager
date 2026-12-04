BEGIN;

-- An index receipt records a successful Bridge commit for this immutable
-- completion, not a claim that a particular Bridge is still online/unlocked.
ALTER TABLE recall_chain_digests ADD COLUMN indexed INTEGER NOT NULL DEFAULT 0;
ALTER TABLE recall_chain_digests ADD COLUMN auto_archived_at TEXT NOT NULL DEFAULT '';
ALTER TABLE recall_chain_digests ADD COLUMN tracks_proposals INTEGER NOT NULL DEFAULT 0;

CREATE TABLE recall_chain_digest_proposals (
  completion_id INTEGER NOT NULL REFERENCES recall_chain_digests(completion_id),
  memory_id TEXT NOT NULL,
  PRIMARY KEY(completion_id,memory_id)
);

CREATE INDEX idx_chain_auto_archive_candidates ON task_chains(chain_id) WHERE status='completed';
CREATE INDEX idx_chain_archive_hygiene ON task_chains(owner_user_id,chain_id) WHERE status IN ('completed','archived');
CREATE INDEX idx_chain_archive_legacy_proposals ON memories(owner_user_id,proposed_in_chain_id) WHERE status='pending';
CREATE INDEX idx_chain_archive_comments ON task_comments(owner_user_id,chain_id,updated_at DESC);

COMMIT;
