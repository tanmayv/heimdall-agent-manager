ALTER TABLE task_chain_directories ADD COLUMN destination_ref TEXT NOT NULL DEFAULT ''
  CHECK(length(CAST(destination_ref AS BLOB)) <= 255);

CREATE TABLE vcs_repos (
  repo_id INTEGER PRIMARY KEY,
  owner_user_id TEXT NOT NULL,
  repo_key TEXT NOT NULL CHECK(length(CAST(repo_key AS BLOB)) BETWEEN 1 AND 2048),
  provider TEXT NOT NULL CHECK(provider IN ('git','jj')),
  UNIQUE(owner_user_id, repo_key, provider)
);
CREATE TABLE vcs_clones (
  clone_id INTEGER PRIMARY KEY,
  repo_id INTEGER NOT NULL REFERENCES vcs_repos ON DELETE CASCADE,
  bridge_id TEXT NOT NULL REFERENCES bridges ON DELETE CASCADE,
  path TEXT NOT NULL CHECK(length(CAST(path AS BLOB)) BETWEEN 1 AND 4096),
  UNIQUE(bridge_id, path)
);
CREATE TABLE vcs_origin_tips (
  repo_id INTEGER NOT NULL REFERENCES vcs_repos ON DELETE CASCADE,
  destination_ref TEXT NOT NULL CHECK(length(CAST(destination_ref AS BLOB)) BETWEEN 1 AND 255),
  sha TEXT NOT NULL CHECK(length(sha) IN (40,64) AND sha NOT GLOB '*[^0-9a-f]*'),
  fetched_at INTEGER NOT NULL,
  PRIMARY KEY(repo_id, destination_ref)
) WITHOUT ROWID;

-- Rank equals severity. Pending ranks are the contiguous range above no_work.
CREATE TABLE task_work_refs (
  task_id TEXT NOT NULL REFERENCES tasks ON DELETE CASCADE,
  clone_id INTEGER NOT NULL REFERENCES vcs_clones ON DELETE CASCADE,
  directory_id TEXT NOT NULL REFERENCES task_chain_directories ON DELETE CASCADE,
  branch TEXT NOT NULL CHECK(length(CAST(branch AS BLOB)) BETWEEN 1 AND 255),
  base_sha TEXT NOT NULL CHECK(length(base_sha) IN (0,40,64) AND base_sha NOT GLOB '*[^0-9a-f]*'),
  head_sha TEXT NOT NULL CHECK(length(head_sha) IN (0,40,64) AND head_sha NOT GLOB '*[^0-9a-f]*'),
  bucket INTEGER NOT NULL CHECK(bucket BETWEEN 0 AND 6),
  cause INTEGER NOT NULL CHECK(cause BETWEEN 0 AND 5 AND ((bucket = 6) = (cause > 0))),
  flags INTEGER NOT NULL CHECK(flags BETWEEN 0 AND 3 AND (flags & 1 = 0 OR bucket = 3)),
  offline INTEGER NOT NULL DEFAULT 0 CHECK(offline IN (0,1)),
  effective_bucket INTEGER GENERATED ALWAYS AS (CASE WHEN offline THEN 2 ELSE bucket END) VIRTUAL,
  reported_at INTEGER NOT NULL,
  PRIMARY KEY(task_id, clone_id, branch)
) WITHOUT ROWID;
CREATE INDEX idx_work_refs_worst ON task_work_refs(task_id, effective_bucket DESC);
CREATE INDEX idx_work_refs_clone ON task_work_refs(clone_id, task_id, branch);
CREATE INDEX idx_work_refs_directory ON task_work_refs(directory_id, task_id, clone_id, branch);

CREATE TABLE task_work_state (
  task_id TEXT PRIMARY KEY REFERENCES tasks ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  chain_id TEXT NOT NULL REFERENCES task_chains ON DELETE CASCADE,
  bucket INTEGER NOT NULL CHECK(bucket BETWEEN 0 AND 6)
) WITHOUT ROWID;
CREATE INDEX idx_task_work_state_chain ON task_work_state(owner_user_id, chain_id, task_id, bucket);
CREATE INDEX idx_task_work_state_pending ON task_work_state(owner_user_id, chain_id, task_id, bucket) WHERE bucket > 1;

CREATE TABLE chain_work_rollup (
  chain_id TEXT PRIMARY KEY REFERENCES task_chains ON DELETE CASCADE,
  owner_user_id TEXT NOT NULL,
  pending_tasks INTEGER NOT NULL DEFAULT 0 CHECK(pending_tasks >= 0),
  needs_integration INTEGER NOT NULL DEFAULT 0 CHECK(needs_integration >= 0),
  unknown INTEGER NOT NULL DEFAULT 0 CHECK(unknown >= 0),
  landed INTEGER NOT NULL DEFAULT 0 CHECK(landed >= 0),
  updated_at INTEGER NOT NULL
) WITHOUT ROWID;
CREATE INDEX idx_chain_work_pending ON chain_work_rollup(owner_user_id, updated_at DESC, chain_id DESC) WHERE pending_tasks > 0;

CREATE TABLE work_integration_events (
  task_id TEXT NOT NULL REFERENCES tasks ON DELETE CASCADE,
  head_sha TEXT NOT NULL CHECK(length(head_sha) IN (40,64) AND head_sha NOT GLOB '*[^0-9a-f]*'),
  dest_sha TEXT NOT NULL CHECK(length(dest_sha) IN (40,64) AND dest_sha NOT GLOB '*[^0-9a-f]*'),
  cause INTEGER NOT NULL CHECK(cause BETWEEN 1 AND 5),
  PRIMARY KEY(task_id, head_sha, dest_sha, cause)
) WITHOUT ROWID;

CREATE TABLE task_work_checkpoints (
  task_id TEXT NOT NULL REFERENCES tasks ON DELETE CASCADE,
  clone_id INTEGER NOT NULL REFERENCES vcs_clones ON DELETE CASCADE,
  branch TEXT NOT NULL CHECK(length(CAST(branch AS BLOB)) BETWEEN 1 AND 255),
  stage TEXT NOT NULL CHECK(stage IN ('submit','done','lease_end')),
  recorded_at INTEGER NOT NULL,
  head_sha TEXT NOT NULL CHECK(length(head_sha) IN (0,40,64) AND head_sha NOT GLOB '*[^0-9a-f]*'),
  bucket INTEGER NOT NULL CHECK(bucket BETWEEN 0 AND 6),
  PRIMARY KEY(task_id, recorded_at, stage, clone_id, branch)
) WITHOUT ROWID;

-- All state changes share the report transaction. LIMIT 1 is an index seek,
-- not a recount, regardless of how many clones have refs for the task.
CREATE TRIGGER wd_ref_insert AFTER INSERT ON task_work_refs BEGIN
  INSERT INTO task_work_state(task_id, owner_user_id, chain_id, bucket)
  SELECT task_id, owner_user_id, chain_id,
    (SELECT effective_bucket FROM task_work_refs WHERE task_id=NEW.task_id ORDER BY effective_bucket DESC LIMIT 1)
  FROM tasks WHERE task_id=NEW.task_id
  ON CONFLICT(task_id) DO UPDATE SET bucket=excluded.bucket WHERE bucket<>excluded.bucket;
END;
CREATE TRIGGER wd_ref_bucket AFTER UPDATE ON task_work_refs
WHEN OLD.effective_bucket<>NEW.effective_bucket BEGIN
  UPDATE task_work_state SET bucket=(SELECT effective_bucket FROM task_work_refs WHERE task_id=NEW.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE task_id=NEW.task_id AND bucket<>(SELECT effective_bucket FROM task_work_refs WHERE task_id=NEW.task_id ORDER BY effective_bucket DESC LIMIT 1);
END;
CREATE TRIGGER wd_ref_delete AFTER DELETE ON task_work_refs BEGIN
  DELETE FROM task_work_state WHERE task_id=OLD.task_id
    AND NOT EXISTS (SELECT 1 FROM task_work_refs WHERE task_id=OLD.task_id);
  UPDATE task_work_state SET bucket=(SELECT effective_bucket FROM task_work_refs WHERE task_id=OLD.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE task_id=OLD.task_id AND bucket<>(SELECT effective_bucket FROM task_work_refs WHERE task_id=OLD.task_id ORDER BY effective_bucket DESC LIMIT 1);
END;
CREATE TRIGGER wd_state_insert AFTER INSERT ON task_work_state BEGIN
  INSERT INTO chain_work_rollup(chain_id, owner_user_id, pending_tasks, needs_integration, unknown, landed, updated_at)
  VALUES(NEW.chain_id, NEW.owner_user_id, NEW.bucket>1, NEW.bucket=6, NEW.bucket=2, NEW.bucket=0, unixepoch())
  ON CONFLICT(chain_id) DO UPDATE SET
    pending_tasks=pending_tasks+excluded.pending_tasks, needs_integration=needs_integration+excluded.needs_integration,
    unknown=unknown+excluded.unknown, landed=landed+excluded.landed, updated_at=excluded.updated_at;
END;
CREATE TRIGGER wd_state_bucket AFTER UPDATE OF bucket ON task_work_state WHEN OLD.bucket<>NEW.bucket BEGIN
  UPDATE chain_work_rollup SET
    pending_tasks=pending_tasks+(NEW.bucket>1)-(OLD.bucket>1),
    needs_integration=needs_integration+(NEW.bucket=6)-(OLD.bucket=6),
    unknown=unknown+(NEW.bucket=2)-(OLD.bucket=2),
    landed=landed+(NEW.bucket=0)-(OLD.bucket=0),
    updated_at=unixepoch()
  WHERE chain_id=NEW.chain_id;
END;
CREATE TRIGGER wd_state_delete AFTER DELETE ON task_work_state BEGIN
  UPDATE chain_work_rollup SET
    pending_tasks=pending_tasks-(OLD.bucket>1), needs_integration=needs_integration-(OLD.bucket=6),
    unknown=unknown-(OLD.bucket=2), landed=landed-(OLD.bucket=0), updated_at=unixepoch()
  WHERE chain_id=OLD.chain_id;
END;

CREATE INDEX idx_work_refs_online_nonlanded ON task_work_refs(clone_id, task_id, branch) WHERE offline=0 AND bucket>0;
CREATE INDEX idx_work_tasks_by_owner_chain ON tasks(owner_user_id, chain_id, task_id);
CREATE INDEX idx_work_chains_by_owner ON task_chains(owner_user_id, updated_at DESC, chain_id DESC);

-- The bridge service already owns the heartbeat timeout and persists its
-- online/offline transitions. Never rewrite the saved observation time here.
CREATE TRIGGER wd_bridge_offline AFTER UPDATE OF status ON bridges
WHEN OLD.status='online' AND NEW.status<>'online' BEGIN
  UPDATE task_work_refs SET offline=1
  WHERE clone_id IN (SELECT clone_id FROM vcs_clones WHERE bridge_id=NEW.bridge_id)
    AND offline=0 AND bucket>0
    AND NOT EXISTS (
      SELECT 1 FROM task_work_state s JOIN tasks t ON t.task_id=s.task_id
      WHERE s.task_id=task_work_refs.task_id AND (s.bucket=0 OR (s.bucket=1 AND t.state='done'))
    );
END;
