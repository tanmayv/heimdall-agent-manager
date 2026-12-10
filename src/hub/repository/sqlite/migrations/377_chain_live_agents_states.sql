-- The sidebar's "With active agents" group counted an agent only while its
-- runtime_status was 'running' or 'live'. A started agent mostly sits in
-- 'idle' or 'busy', so a chain with a working coordinator fell under "No
-- active agents". Count every live runtime state, the same set the chain
-- row indicators and the hub use (domain.agent_runtime_status_live):
-- launching, starting, running, idle, busy, blocked, stopping.
--
-- run_migrations rewrites "/* writable chain */ 1" on databases with owner
-- legacy fences, as for 308, so frozen and imported chains are never written.

DROP TRIGGER IF EXISTS wd_group_member_insert;
DROP TRIGGER IF EXISTS wd_group_member_delete;
DROP TRIGGER IF EXISTS wd_group_agent_lifecycle;
DROP TRIGGER IF EXISTS wd_group_agent_insert;
DROP TRIGGER IF EXISTS wd_group_agent_delete;
DROP VIEW IF EXISTS work_chain_live_agents;

CREATE VIEW work_chain_live_agents AS
SELECT ch.chain_id,ch.owner_user_id,
  (SELECT count(*) FROM task_chain_members m
   JOIN agent_instances a ON a.agent_instance_id=m.agent_instance_id AND a.owner_user_id=m.owner_user_id
   WHERE m.chain_id=ch.chain_id AND m.owner_user_id=ch.owner_user_id
     AND a.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live')) AS active_count
FROM task_chains ch;

CREATE TRIGGER wd_group_member_insert AFTER INSERT ON task_chain_members
WHEN EXISTS(SELECT 1 FROM agent_instances
 WHERE agent_instance_id=NEW.agent_instance_id AND owner_user_id=NEW.owner_user_id
   AND runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live')) BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents+1
  WHERE chain_id=NEW.chain_id AND owner_user_id=NEW.owner_user_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_member_delete AFTER DELETE ON task_chain_members
WHEN EXISTS(SELECT 1 FROM agent_instances
 WHERE agent_instance_id=OLD.agent_instance_id AND owner_user_id=OLD.owner_user_id
   AND runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live')) BEGIN
  UPDATE task_chains SET work_live_agents=max(work_live_agents-1,0)
  WHERE chain_id=OLD.chain_id AND owner_user_id=OLD.owner_user_id
    AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_lifecycle AFTER UPDATE OF runtime_status ON agent_instances
WHEN (NEW.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live'))
  <>(OLD.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live')) BEGIN
  UPDATE task_chains SET work_live_agents=max(work_live_agents+(CASE WHEN NEW.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live') THEN 1 ELSE -1 END),0)
  WHERE owner_user_id=NEW.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=NEW.owner_user_id AND agent_instance_id=NEW.agent_instance_id
  ) AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_insert AFTER INSERT ON agent_instances
WHEN NEW.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live') BEGIN
  UPDATE task_chains SET work_live_agents=work_live_agents+1
  WHERE owner_user_id=NEW.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=NEW.owner_user_id AND agent_instance_id=NEW.agent_instance_id
  ) AND /* writable chain */ 1;
END;
CREATE TRIGGER wd_group_agent_delete AFTER DELETE ON agent_instances
WHEN OLD.runtime_status IN ('launching','starting','running','idle','busy','blocked','stopping','live') BEGIN
  UPDATE task_chains SET work_live_agents=max(work_live_agents-1,0)
  WHERE owner_user_id=OLD.owner_user_id AND chain_id IN (
    SELECT chain_id FROM task_chain_members WHERE owner_user_id=OLD.owner_user_id AND agent_instance_id=OLD.agent_instance_id
  ) AND /* writable chain */ 1;
END;

-- Recount once under the new rule; only chains whose count changes are written.
UPDATE task_chains SET work_live_agents=(SELECT active_count FROM work_chain_live_agents a WHERE a.chain_id=task_chains.chain_id)
WHERE work_live_agents<>(SELECT active_count FROM work_chain_live_agents a WHERE a.chain_id=task_chains.chain_id)
  AND chain_id NOT IN (SELECT chain_id FROM owner_legacy_frozen_chains);
