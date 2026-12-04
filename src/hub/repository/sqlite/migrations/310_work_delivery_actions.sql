CREATE TABLE task_owner_actions (
    task_id TEXT NOT NULL REFERENCES tasks(task_id) ON DELETE CASCADE,
    owner_user_id TEXT NOT NULL,
    request_id TEXT NOT NULL CHECK(length(request_id) BETWEEN 1 AND 128),
    action TEXT NOT NULL CHECK(action IN ('send_for_review','complete','commit','push','merge')),
    fingerprint TEXT NOT NULL CHECK(length(fingerprint)=64),
    bridge_id TEXT NOT NULL,
    branch TEXT NOT NULL,
    target TEXT NOT NULL,
    requested_at INTEGER NOT NULL,
    result_code TEXT,
    PRIMARY KEY(task_id, owner_user_id, request_id)
) WITHOUT ROWID;

-- Record the user decision in the task's audit stream at the same durable
-- boundary as the reservation. The receipt holds the result (or stays pending
-- if the relay result is unknown). The workflow verbs already log transitions.
CREATE TRIGGER task_owner_git_action_audit
AFTER INSERT ON task_owner_actions
WHEN NEW.action IN ('commit','push','merge')
BEGIN
    INSERT INTO task_events(task_id,chain_id,owner_user_id,ts_ms,actor_kind,actor_id,kind,payload_json)
    SELECT t.task_id,t.chain_id,t.owner_user_id,NEW.requested_at,'user',NEW.owner_user_id,'owner_git_action',
           json_object('request_id',NEW.request_id,'action',NEW.action,'bridge_id',NEW.bridge_id,'branch',NEW.branch,'target',NEW.target)
    FROM tasks t WHERE t.task_id=NEW.task_id AND t.owner_user_id=NEW.owner_user_id;
END;
