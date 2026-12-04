-- Explicit-path registrations (directory_id NULL, 310) have no chain
-- directory, so the 309/310 inventory triggers never announced them: no
-- bridge observed them and their bucket stayed unknown. Announce each
-- (clone, chain) pair as a path scope instead: a directory-shaped key
--   'wdpath:<clone_id>:<chain_id>'   (task='' and branch='')
-- whose path is the clone's, with ordinary ref keys under it. The key carries
-- the clone so the inventory read can resolve its path. Bridges need no
-- change: a path scope is one more directory to them.

CREATE TRIGGER wd_inventory_path_ref_insert AFTER INSERT ON task_work_refs
WHEN NEW.directory_id IS NULL
BEGIN
  INSERT INTO wd_inventory_clock SELECT t.owner_user_id,NEW.bridge_id,1 FROM tasks t WHERE t.task_id=NEW.task_id
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  -- Re-stamping a live scope would make the bridge discard the observations
  -- of every ref under it, so only a new or removed scope is (re)announced.
  INSERT INTO wd_inventory_keys
  SELECT t.owner_user_id,NEW.bridge_id,'wdpath:'||NEW.clone_id||':'||t.chain_id,'','',
         (SELECT revision FROM wd_inventory_clock WHERE owner=t.owner_user_id AND bridge=NEW.bridge_id),NEW.clone_id,0
  FROM tasks t WHERE t.task_id=NEW.task_id
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=0
  WHERE wd_inventory_keys.removed=1;
  INSERT INTO wd_inventory_keys
  SELECT t.owner_user_id,NEW.bridge_id,'wdpath:'||NEW.clone_id||':'||t.chain_id,NEW.task_id,NEW.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=t.owner_user_id AND bridge=NEW.bridge_id),NEW.clone_id,0
  FROM tasks t WHERE t.task_id=NEW.task_id
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

CREATE TRIGGER wd_inventory_path_ref_update AFTER UPDATE OF base_sha,manual,creation_id ON task_work_refs
WHEN NEW.directory_id IS NULL AND (OLD.base_sha,OLD.manual,OLD.creation_id)<>(NEW.base_sha,NEW.manual,NEW.creation_id)
BEGIN
  INSERT INTO wd_inventory_clock SELECT t.owner_user_id,NEW.bridge_id,1 FROM tasks t WHERE t.task_id=NEW.task_id
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  INSERT INTO wd_inventory_keys
  SELECT t.owner_user_id,NEW.bridge_id,'wdpath:'||NEW.clone_id||':'||t.chain_id,NEW.task_id,NEW.branch,
         (SELECT revision FROM wd_inventory_clock WHERE owner=t.owner_user_id AND bridge=NEW.bridge_id),NEW.clone_id,0
  FROM tasks t WHERE t.task_id=NEW.task_id
  ON CONFLICT(owner,bridge,directory,task,branch) DO UPDATE SET
    revision=excluded.revision,clone=excluded.clone,removed=excluded.removed;
END;

-- The task row may already be gone (cascade), so resolve the keys from the
-- clone's scope range ('wdpath:<clone>:' .. 'wdpath:<clone>;') instead.
-- The scope is removed with its last ref.
CREATE TRIGGER wd_inventory_path_ref_delete BEFORE DELETE ON task_work_refs
WHEN OLD.directory_id IS NULL
BEGIN
  INSERT INTO wd_inventory_clock SELECT k.owner,k.bridge,1 FROM wd_inventory_keys k
  WHERE k.directory>'wdpath:'||OLD.clone_id||':' AND k.directory<'wdpath:'||OLD.clone_id||';'
    AND k.task=OLD.task_id AND k.branch=OLD.branch AND k.clone=OLD.clone_id AND k.removed=0
  ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
  UPDATE wd_inventory_keys
  SET revision=(SELECT c.revision FROM wd_inventory_clock c WHERE c.owner=wd_inventory_keys.owner AND c.bridge=wd_inventory_keys.bridge),
      clone=0,removed=1
  WHERE directory>'wdpath:'||OLD.clone_id||':' AND directory<'wdpath:'||OLD.clone_id||';'
    AND task=OLD.task_id AND branch=OLD.branch AND clone=OLD.clone_id AND removed=0;
  UPDATE wd_inventory_keys
  SET revision=(SELECT c.revision FROM wd_inventory_clock c WHERE c.owner=wd_inventory_keys.owner AND c.bridge=wd_inventory_keys.bridge),
      clone=0,removed=1
  WHERE directory>'wdpath:'||OLD.clone_id||':' AND directory<'wdpath:'||OLD.clone_id||';'
    AND task='' AND branch='' AND clone=OLD.clone_id AND removed=0
    AND NOT EXISTS (SELECT 1 FROM wd_inventory_keys r
                    WHERE r.directory=wd_inventory_keys.directory AND r.task<>'' AND r.removed=0);
END;

-- Backfill the registrations made before this migration. Advance each
-- affected bridge clock so bridges holding a delta watermark receive them.
INSERT INTO wd_inventory_clock
SELECT DISTINCT t.owner_user_id,w.bridge_id,1
FROM task_work_refs w JOIN tasks t ON t.task_id=w.task_id
WHERE w.directory_id IS NULL
ON CONFLICT(owner,bridge) DO UPDATE SET revision=revision+1;
INSERT INTO wd_inventory_keys
SELECT DISTINCT t.owner_user_id,w.bridge_id,'wdpath:'||w.clone_id||':'||t.chain_id,'','',c.revision,w.clone_id,0
FROM task_work_refs w JOIN tasks t ON t.task_id=w.task_id
JOIN wd_inventory_clock c ON c.owner=t.owner_user_id AND c.bridge=w.bridge_id
WHERE w.directory_id IS NULL
ON CONFLICT(owner,bridge,directory,task,branch) DO NOTHING;
INSERT INTO wd_inventory_keys
SELECT t.owner_user_id,w.bridge_id,'wdpath:'||w.clone_id||':'||t.chain_id,w.task_id,w.branch,c.revision,w.clone_id,0
FROM task_work_refs w JOIN tasks t ON t.task_id=w.task_id
JOIN wd_inventory_clock c ON c.owner=t.owner_user_id AND c.bridge=w.bridge_id
WHERE w.directory_id IS NULL
ON CONFLICT(owner,bridge,directory,task,branch) DO NOTHING;
