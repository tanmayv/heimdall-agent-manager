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

-- Report/registration writers establish task state after writing their batch.
-- Deletion has no report batch and must still maintain state on FK cascades.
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
CREATE INDEX idx_work_refs_offline ON task_work_refs(clone_id, task_id) WHERE offline=1;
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
  UPDATE task_work_state
  SET bucket=(SELECT effective_bucket FROM task_work_refs WHERE task_id=task_work_state.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE owner_user_id=NEW.owner_user_id AND task_id IN (
    SELECT w.task_id FROM vcs_clones c
    JOIN task_work_refs w INDEXED BY idx_work_refs_offline ON w.clone_id=c.clone_id
    WHERE c.bridge_id=NEW.bridge_id AND w.offline=1
  )
  AND bucket<>(SELECT effective_bucket FROM task_work_refs WHERE task_id=task_work_state.task_id ORDER BY effective_bucket DESC LIMIT 1);
END;

-- Indexed list attributes are projections, not totals or preferences.
-- A member's per-turn activity is deliberately not part of the lifecycle bit.
ALTER TABLE task_chains ADD COLUMN work_project_id TEXT NOT NULL DEFAULT '';
ALTER TABLE task_chains ADD COLUMN work_live_agents INTEGER NOT NULL DEFAULT 0 CHECK(work_live_agents>=0);
ALTER TABLE task_chains ADD COLUMN work_pending INTEGER NOT NULL DEFAULT 0 CHECK(work_pending IN (0,1));
ALTER TABLE task_chains ADD COLUMN work_active_agents INTEGER GENERATED ALWAYS AS (work_live_agents>0) VIRTUAL;
ALTER TABLE task_chains ADD COLUMN work_open INTEGER GENERATED ALWAYS AS (status='active') VIRTUAL;

CREATE INDEX idx_work_conversation_by_instance ON chat_conversations(owner_user_id,agent_instance_id,created_at DESC,conversation_id DESC,project_id)
  WHERE project_id<>'';
CREATE INDEX idx_work_conversation_by_chain ON chat_conversations(owner_user_id,chain_id,created_at DESC,conversation_id DESC,project_id)
  WHERE project_id<>'';
CREATE INDEX idx_work_chains_by_coordinator ON task_chains(owner_user_id,coordinator_agent_instance_id);
CREATE INDEX idx_work_members_by_instance ON task_chain_members(owner_user_id,agent_instance_id,chain_id);

CREATE VIEW work_chain_project AS
SELECT ch.chain_id,ch.owner_user_id,coalesce(
  (SELECT project_id FROM chat_conversations
   WHERE owner_user_id=ch.owner_user_id AND agent_instance_id=ch.coordinator_agent_instance_id
     AND ch.coordinator_agent_instance_id<>'' AND project_id<>''
   ORDER BY created_at DESC,conversation_id DESC LIMIT 1),
  (SELECT project_id FROM chat_conversations
   WHERE owner_user_id=ch.owner_user_id AND chain_id=ch.chain_id AND project_id<>''
   ORDER BY created_at DESC,conversation_id DESC LIMIT 1),'') AS project_id
FROM task_chains ch;
CREATE VIEW work_chain_live_agents AS
SELECT ch.chain_id,ch.owner_user_id,
  (SELECT count(*) FROM task_chain_members m
   JOIN agent_instances a ON a.agent_instance_id=m.agent_instance_id AND a.owner_user_id=m.owner_user_id
   WHERE m.chain_id=ch.chain_id AND m.owner_user_id=ch.owner_user_id AND a.runtime_status IN ('running','live')) AS active_count
FROM task_chains ch;

UPDATE task_chains SET
  work_project_id=(SELECT project_id FROM work_chain_project p WHERE p.chain_id=task_chains.chain_id),
  work_live_agents=(SELECT active_count FROM work_chain_live_agents a WHERE a.chain_id=task_chains.chain_id),
  work_pending=coalesce((SELECT pending_tasks>0 FROM chain_work_rollup r WHERE r.chain_id=task_chains.chain_id),0)
WHERE chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains);

CREATE INDEX idx_work_chain_group_cover ON task_chains(owner_user_id,work_project_id,work_pending,work_active_agents,work_open,chain_id);
CREATE INDEX idx_work_chain_group_project ON task_chains(owner_user_id,work_project_id,updated_at DESC,chain_id DESC);
CREATE INDEX idx_work_chain_group_pending ON task_chains(owner_user_id,work_pending,updated_at DESC,chain_id DESC);
CREATE INDEX idx_work_chain_group_active ON task_chains(owner_user_id,work_active_agents,updated_at DESC,chain_id DESC);
CREATE INDEX idx_work_chain_group_open ON task_chains(owner_user_id,work_open,updated_at DESC,chain_id DESC);

-- run_migrations substitutes each writable-chain predicate only on fenced
-- schemas. Filter the target row, since one source write can affect both
-- writable and frozen chains. Persistent triggers cannot use the TEMP view.
CREATE TRIGGER wd_group_pending_insert AFTER INSERT ON chain_work_rollup
WHEN NEW.pending_tasks>0 BEGIN
  UPDATE task_chains SET work_pending=1 WHERE chain_id=NEW.chain_id AND owner_user_id=NEW.owner_user_id AND work_pending=0
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_pending_update AFTER UPDATE OF pending_tasks ON chain_work_rollup
WHEN (NEW.pending_tasks>0)<>(OLD.pending_tasks>0) BEGIN
  UPDATE task_chains SET work_pending=(NEW.pending_tasks>0)
  WHERE chain_id=NEW.chain_id AND owner_user_id=NEW.owner_user_id AND work_pending<>(NEW.pending_tasks>0)
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_pending_delete AFTER DELETE ON chain_work_rollup
WHEN OLD.pending_tasks>0 BEGIN
  UPDATE task_chains SET work_pending=0 WHERE chain_id=OLD.chain_id AND owner_user_id=OLD.owner_user_id AND work_pending=1
    AND /* writable chain */ 1;
END;

CREATE TRIGGER wd_group_chain_insert AFTER INSERT ON task_chains BEGIN
  UPDATE task_chains SET work_project_id=p.project_id,work_live_agents=a.active_count
  FROM work_chain_project p JOIN work_chain_live_agents a ON a.chain_id=p.chain_id
  WHERE task_chains.chain_id=NEW.chain_id AND p.chain_id=NEW.chain_id
    AND (task_chains.work_project_id<>p.project_id OR task_chains.work_live_agents<>a.active_count)
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_coordinator AFTER UPDATE OF coordinator_agent_instance_id ON task_chains
WHEN OLD.coordinator_agent_instance_id<>NEW.coordinator_agent_instance_id BEGIN
  UPDATE task_chains SET work_project_id=p.project_id FROM work_chain_project p
  WHERE task_chains.chain_id=NEW.chain_id AND p.chain_id=NEW.chain_id AND task_chains.work_project_id<>p.project_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_conversation_insert AFTER INSERT ON chat_conversations
WHEN NEW.project_id<>'' BEGIN
  UPDATE task_chains SET work_project_id=p.project_id FROM work_chain_project p
  WHERE p.chain_id=task_chains.chain_id AND task_chains.owner_user_id=NEW.owner_user_id
    AND task_chains.chain_id IN (
      SELECT NEW.chain_id UNION ALL SELECT chain_id FROM task_chains
      WHERE NEW.agent_instance_id<>'' AND owner_user_id=NEW.owner_user_id AND coordinator_agent_instance_id=NEW.agent_instance_id
    )
    AND task_chains.work_project_id<>p.project_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_conversation_delete AFTER DELETE ON chat_conversations
WHEN OLD.project_id<>'' BEGIN
  UPDATE task_chains SET work_project_id=p.project_id FROM work_chain_project p
  WHERE p.chain_id=task_chains.chain_id AND task_chains.owner_user_id=OLD.owner_user_id
    AND task_chains.chain_id IN (
      SELECT OLD.chain_id UNION ALL SELECT chain_id FROM task_chains
      WHERE OLD.agent_instance_id<>'' AND owner_user_id=OLD.owner_user_id AND coordinator_agent_instance_id=OLD.agent_instance_id
    )
    AND task_chains.work_project_id<>p.project_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_conversation_update AFTER UPDATE OF project_id,agent_instance_id,chain_id ON chat_conversations
WHEN (NEW.project_id,NEW.agent_instance_id,NEW.chain_id)<>(OLD.project_id,OLD.agent_instance_id,OLD.chain_id) BEGIN
  UPDATE task_chains SET work_project_id=p.project_id FROM work_chain_project p
  WHERE p.chain_id=task_chains.chain_id AND task_chains.owner_user_id=NEW.owner_user_id
    AND task_chains.chain_id IN (
      SELECT OLD.chain_id UNION ALL SELECT NEW.chain_id UNION ALL SELECT chain_id FROM task_chains
      WHERE owner_user_id=NEW.owner_user_id AND coordinator_agent_instance_id<>'' AND coordinator_agent_instance_id IN (OLD.agent_instance_id,NEW.agent_instance_id)
    )
    AND task_chains.work_project_id<>p.project_id
    AND /* writable chain */ 1;
END;

CREATE TRIGGER wd_group_member_insert AFTER INSERT ON task_chain_members
WHEN EXISTS(SELECT 1 FROM agent_instances
 WHERE agent_instance_id=NEW.agent_instance_id AND owner_user_id=NEW.owner_user_id AND runtime_status IN ('running','live')) BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents+1
  WHERE chain_id=NEW.chain_id AND owner_user_id=NEW.owner_user_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_member_delete AFTER DELETE ON task_chain_members
WHEN EXISTS(SELECT 1 FROM agent_instances
 WHERE agent_instance_id=OLD.agent_instance_id AND owner_user_id=OLD.owner_user_id AND runtime_status IN ('running','live')) BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents-1
  WHERE chain_id=OLD.chain_id AND owner_user_id=OLD.owner_user_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_lifecycle AFTER UPDATE OF runtime_status ON agent_instances
WHEN (NEW.runtime_status IN ('running','live'))<>(OLD.runtime_status IN ('running','live')) BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents+(CASE WHEN NEW.runtime_status IN ('running','live') THEN 1 ELSE -1 END)
  WHERE owner_user_id=NEW.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=NEW.owner_user_id AND agent_instance_id=NEW.agent_instance_id
  ) AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_insert AFTER INSERT ON agent_instances
WHEN NEW.runtime_status IN ('running','live') BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents+1
  WHERE owner_user_id=NEW.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=NEW.owner_user_id AND agent_instance_id=NEW.agent_instance_id
  ) AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_delete AFTER DELETE ON agent_instances
WHEN OLD.runtime_status IN ('running','live') BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents-1
  WHERE owner_user_id=OLD.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=OLD.owner_user_id AND agent_instance_id=OLD.agent_instance_id
  ) AND /* writable chain */ 1;
END;
