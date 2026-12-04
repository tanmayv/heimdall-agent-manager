
CREATE TABLE wd_inventory_clock (
  owner TEXT NOT NULL, bridge TEXT NOT NULL, revision INTEGER NOT NULL,
  PRIMARY KEY(owner,bridge)
) WITHOUT ROWID;

-- Keep only the newest membership mutation for each logical key. A removed
-- directory invalidates its child keys on the bridge, while a moved directory
-- re-announces the refs at the new path. Tombstones contain identities only.
CREATE TABLE wd_inventory_keys (
  owner TEXT NOT NULL, bridge TEXT NOT NULL, directory TEXT NOT NULL,
  task TEXT NOT NULL, branch TEXT NOT NULL, revision INTEGER NOT NULL,
  clone INTEGER NOT NULL, removed INTEGER NOT NULL,
  PRIMARY KEY(owner,bridge,directory,task,branch)
) WITHOUT ROWID;
CREATE INDEX wd_inventory_delta ON wd_inventory_keys(owner,bridge,revision,directory,task,branch);
CREATE INDEX wd_inventory_live_ref ON wd_inventory_keys(directory,task,branch,clone) WHERE removed=0;
CREATE INDEX wd_inventory_full ON wd_inventory_keys(owner,bridge,revision,directory,task,branch) WHERE removed=0;

ALTER TABLE task_work_refs ADD COLUMN manual INTEGER NOT NULL DEFAULT 0 CHECK(manual IN (0,1));
-- Prior reports did not record provenance. Only registrations that have never
-- received an observation can be identified unambiguously on upgrade.
UPDATE task_work_refs SET manual=1 WHERE reported_at=0;

INSERT INTO wd_inventory_clock
SELECT DISTINCT owner_user_id,bridge_id,1 FROM task_chain_directories WHERE bridge_id<>'';
INSERT INTO wd_inventory_keys
SELECT owner_user_id,bridge_id,directory_id,'','',1,0,0 FROM task_chain_directories WHERE bridge_id<>'';
INSERT INTO wd_inventory_keys
SELECT d.owner_user_id,d.bridge_id,d.directory_id,w.task_id,w.branch,1,w.clone_id,0
FROM task_chain_directories d JOIN vcs_clones c ON c.bridge_id=d.bridge_id AND c.path=d.path
JOIN task_work_refs w ON w.clone_id=c.clone_id AND w.directory_id=d.directory_id;

CREATE TRIGGER wd_inventory_directory_insert AFTER INSERT ON task_chain_directories BEGIN
  INSERT INTO wd_inventory_clock SELECT NEW.owner_user_id,NEW.bridge_id,1 WHERE NEW.bridge_id<>''
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  INSERT INTO wd_inventory_keys
  SELECT NEW.owner_user_id,NEW.bridge_id,NEW.directory_id,'','',(SELECT revision FROM wd_inventory_clock WHERE owner=NEW.owner_user_id AND bridge=NEW.bridge_id),0,0
  WHERE NEW.bridge_id<>''
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE TRIGGER wd_inventory_directory_update
AFTER UPDATE OF path,bridge_id,destination_ref,vcs_kind ON task_chain_directories
WHEN (OLD.path,OLD.bridge_id,OLD.destination_ref,OLD.vcs_kind)<>(NEW.path,NEW.bridge_id,NEW.destination_ref,NEW.vcs_kind)
BEGIN
  INSERT INTO wd_inventory_clock SELECT OLD.owner_user_id,OLD.bridge_id,1 WHERE OLD.bridge_id<>'' AND OLD.bridge_id<>NEW.bridge_id
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  UPDATE wd_inventory_keys SET revision=(SELECT revision FROM wd_inventory_clock WHERE owner=OLD.owner_user_id AND bridge=OLD.bridge_id),clone=0,removed=1
  WHERE owner=OLD.owner_user_id AND bridge=OLD.bridge_id AND directory=OLD.directory_id AND removed=0 AND OLD.bridge_id<>NEW.bridge_id;
  INSERT INTO wd_inventory_clock SELECT NEW.owner_user_id,NEW.bridge_id,1 WHERE NEW.bridge_id<>''
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  UPDATE wd_inventory_keys SET revision=(SELECT revision FROM wd_inventory_clock WHERE owner=NEW.owner_user_id AND bridge=NEW.bridge_id),clone=0,removed=1
  WHERE owner=NEW.owner_user_id AND bridge=NEW.bridge_id AND directory=NEW.directory_id AND removed=0 AND task<>'' AND OLD.bridge_id=NEW.bridge_id AND OLD.path<>NEW.path;
  INSERT INTO wd_inventory_keys
  SELECT NEW.owner_user_id,NEW.bridge_id,NEW.directory_id,'','',(SELECT revision FROM wd_inventory_clock WHERE owner=NEW.owner_user_id AND bridge=NEW.bridge_id),0,0
  WHERE NEW.bridge_id<>''
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
  INSERT INTO wd_inventory_keys
  SELECT NEW.owner_user_id,NEW.bridge_id,NEW.directory_id,w.task_id,w.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=NEW.owner_user_id AND bridge=NEW.bridge_id),w.clone_id,0
  FROM vcs_clones c JOIN task_work_refs w ON w.clone_id=c.clone_id AND w.directory_id=NEW.directory_id
  WHERE c.bridge_id=NEW.bridge_id AND c.path=NEW.path AND (OLD.path<>NEW.path OR OLD.bridge_id<>NEW.bridge_id)
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE TRIGGER wd_inventory_directory_delete BEFORE DELETE ON task_chain_directories BEGIN
  INSERT INTO wd_inventory_clock SELECT OLD.owner_user_id,OLD.bridge_id,1 WHERE OLD.bridge_id<>''
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  UPDATE wd_inventory_keys SET revision=(SELECT revision FROM wd_inventory_clock WHERE owner=OLD.owner_user_id AND bridge=OLD.bridge_id),clone=0,removed=1
  WHERE owner=OLD.owner_user_id AND bridge=OLD.bridge_id AND directory=OLD.directory_id AND removed=0;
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

CREATE TRIGGER wd_inventory_ref_update AFTER UPDATE OF base_sha,manual ON task_work_refs
WHEN (OLD.base_sha,OLD.manual)<>(NEW.base_sha,NEW.manual)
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
