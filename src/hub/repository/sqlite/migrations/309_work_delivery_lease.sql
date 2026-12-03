-- Preserve existing refs while allowing explicit-path registrations without
-- enrolling the clone as a chain directory or changing lease placement.
CREATE TEMP TABLE wd_old_refs AS
SELECT task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,offline,reported_at,manual
FROM task_work_refs;
DROP TABLE task_work_refs;

CREATE TABLE task_work_refs (
  task_id TEXT NOT NULL REFERENCES tasks ON DELETE CASCADE,
  clone_id INTEGER NOT NULL REFERENCES vcs_clones ON DELETE CASCADE,
  directory_id TEXT REFERENCES task_chain_directories ON DELETE CASCADE,
  branch TEXT NOT NULL CHECK(length(CAST(branch AS BLOB)) BETWEEN 1 AND 255),
  base_sha TEXT NOT NULL CHECK(length(base_sha) IN (0,40,64) AND base_sha NOT GLOB '*[^0-9a-f]*'),
  head_sha TEXT NOT NULL CHECK(length(head_sha) IN (0,40,64) AND head_sha NOT GLOB '*[^0-9a-f]*'),
  bucket INTEGER NOT NULL CHECK(bucket BETWEEN 0 AND 6),
  cause INTEGER NOT NULL CHECK(cause BETWEEN 0 AND 5 AND ((bucket = 6) = (cause > 0))),
  flags INTEGER NOT NULL CHECK(flags BETWEEN 0 AND 3 AND (flags & 1 = 0 OR bucket = 3)),
  offline INTEGER NOT NULL DEFAULT 0 CHECK(offline IN (0,1)),
  effective_bucket INTEGER GENERATED ALWAYS AS (CASE WHEN offline THEN 2 ELSE bucket END) VIRTUAL,
  reported_at INTEGER NOT NULL,
  manual INTEGER NOT NULL DEFAULT 0 CHECK(manual IN (0,1)),
  base_source INTEGER NOT NULL DEFAULT 0 CHECK(base_source BETWEEN 0 AND 2),
  bridge_id TEXT NOT NULL, -- denormalized immutable clone bridge for bounded lifecycle probes
  creation_id TEXT NOT NULL DEFAULT '' CHECK(length(creation_id) IN (0,32) AND creation_id NOT GLOB '*[^0-9a-f]*'),
  PRIMARY KEY(task_id, clone_id, branch)
) WITHOUT ROWID;
CREATE INDEX idx_work_refs_worst ON task_work_refs(task_id, effective_bucket DESC);
CREATE INDEX idx_work_refs_clone ON task_work_refs(clone_id, task_id, branch);
CREATE INDEX idx_work_refs_directory ON task_work_refs(directory_id, task_id, clone_id, branch);

INSERT INTO task_work_refs(task_id,clone_id,directory_id,branch,base_sha,head_sha,bucket,cause,flags,offline,reported_at,manual,bridge_id)
SELECT w.task_id,w.clone_id,w.directory_id,w.branch,w.base_sha,w.head_sha,w.bucket,w.cause,w.flags,w.offline,w.reported_at,w.manual,c.bridge_id
FROM wd_old_refs w JOIN vcs_clones c ON c.clone_id=w.clone_id;
DROP TABLE wd_old_refs;
CREATE INDEX idx_work_refs_online_nonlanded ON task_work_refs(clone_id, task_id, branch) WHERE offline=0 AND bucket>0;
CREATE INDEX idx_work_refs_offline ON task_work_refs(clone_id, task_id) WHERE offline=1;

CREATE TRIGGER wd_ref_delete AFTER DELETE ON task_work_refs BEGIN
  DELETE FROM task_work_state WHERE task_id=OLD.task_id
    AND NOT EXISTS (SELECT 1 FROM task_work_refs WHERE task_id=OLD.task_id);
  UPDATE task_work_state SET bucket=(SELECT effective_bucket FROM task_work_refs WHERE task_id=OLD.task_id ORDER BY effective_bucket DESC LIMIT 1)
  WHERE task_id=OLD.task_id AND bucket<>(SELECT effective_bucket FROM task_work_refs WHERE task_id=OLD.task_id ORDER BY effective_bucket DESC LIMIT 1);
END;

CREATE TRIGGER wd_inventory_ref_insert AFTER INSERT ON task_work_refs

BEGIN
  INSERT INTO wd_inventory_clock SELECT d.owner_user_id,d.bridge_id,1 FROM task_chain_directories d JOIN vcs_clones c ON c.clone_id=NEW.clone_id AND c.bridge_id=d.bridge_id AND c.path=d.path WHERE d.directory_id=NEW.directory_id
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  INSERT INTO wd_inventory_keys
  SELECT d.owner_user_id,d.bridge_id,NEW.directory_id,NEW.task_id,NEW.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=d.owner_user_id AND bridge=d.bridge_id),NEW.clone_id,0
  FROM task_chain_directories d JOIN vcs_clones c ON c.clone_id=NEW.clone_id AND c.bridge_id=d.bridge_id AND c.path=d.path WHERE d.directory_id=NEW.directory_id
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE TRIGGER wd_inventory_ref_update AFTER UPDATE OF base_sha,manual,creation_id ON task_work_refs
WHEN (OLD.base_sha,OLD.manual,OLD.creation_id)<>(NEW.base_sha,NEW.manual,NEW.creation_id)
BEGIN
  INSERT INTO wd_inventory_clock SELECT d.owner_user_id,d.bridge_id,1 FROM task_chain_directories d JOIN vcs_clones c ON c.clone_id=NEW.clone_id AND c.bridge_id=d.bridge_id AND c.path=d.path WHERE d.directory_id=NEW.directory_id
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  INSERT INTO wd_inventory_keys
  SELECT d.owner_user_id,d.bridge_id,NEW.directory_id,NEW.task_id,NEW.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=d.owner_user_id AND bridge=d.bridge_id),NEW.clone_id,0
  FROM task_chain_directories d JOIN vcs_clones c ON c.clone_id=NEW.clone_id AND c.bridge_id=d.bridge_id AND c.path=d.path WHERE d.directory_id=NEW.directory_id
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE TRIGGER wd_inventory_ref_delete BEFORE DELETE ON task_work_refs

BEGIN
  INSERT INTO wd_inventory_clock SELECT k.owner,k.bridge,1 FROM wd_inventory_keys k WHERE k.directory=OLD.directory_id AND k.task=OLD.task_id AND k.branch=OLD.branch AND k.clone=OLD.clone_id AND k.removed=0
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  INSERT INTO wd_inventory_keys
  SELECT k.owner,k.bridge,OLD.directory_id,OLD.task_id,OLD.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=k.owner AND bridge=k.bridge),0,1
  FROM wd_inventory_keys k WHERE k.directory=OLD.directory_id AND k.task=OLD.task_id AND k.branch=OLD.branch AND k.clone=OLD.clone_id AND k.removed=0
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE INDEX idx_work_refs_task_bridge_branch ON task_work_refs(task_id,bridge_id,branch);
CREATE INDEX idx_work_refs_task_bridge_manual ON task_work_refs(task_id,bridge_id) WHERE manual=1;

-- A second-precision clock cannot identify a submission. Preserve legacy
-- checkpoints as unbound history and key new rows by their exact event.
CREATE TEMP TABLE wd_old_checkpoints AS SELECT * FROM task_work_checkpoints;
DROP TABLE task_work_checkpoints;
CREATE TABLE task_work_checkpoints (
  task_id TEXT NOT NULL REFERENCES tasks ON DELETE CASCADE,
  clone_id INTEGER NOT NULL REFERENCES vcs_clones ON DELETE CASCADE,
  branch TEXT NOT NULL CHECK(length(CAST(branch AS BLOB)) BETWEEN 1 AND 255),
  stage TEXT NOT NULL CHECK(stage IN ('submit','done','lease_end')),
  recorded_at INTEGER NOT NULL,
  event_id INTEGER NOT NULL DEFAULT 0,
  release_id TEXT NOT NULL DEFAULT '' CHECK(length(CAST(release_id AS BLOB))<=128),
  head_sha TEXT NOT NULL CHECK(length(head_sha) IN (0,40,64) AND head_sha NOT GLOB '*[^0-9a-f]*'),
  bucket INTEGER NOT NULL CHECK(bucket BETWEEN 0 AND 6),
  PRIMARY KEY(task_id,recorded_at,event_id,release_id,stage,clone_id,branch)
) WITHOUT ROWID;
INSERT INTO task_work_checkpoints(task_id,clone_id,branch,stage,recorded_at,head_sha,bucket)
SELECT task_id,clone_id,branch,stage,recorded_at*1000,head_sha,bucket FROM wd_old_checkpoints;
DROP TABLE wd_old_checkpoints;
CREATE UNIQUE INDEX idx_work_checkpoint_submission ON task_work_checkpoints(task_id,event_id,stage)
WHERE event_id>0;

CREATE UNIQUE INDEX idx_work_checkpoint_release ON task_work_checkpoints(task_id,release_id)
WHERE release_id<>'';
