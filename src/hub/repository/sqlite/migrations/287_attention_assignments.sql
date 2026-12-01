CREATE TABLE IF NOT EXISTS attention_assignments (
    owner_user_id TEXT NOT NULL,
    request_id TEXT NOT NULL,
    request_payload TEXT NOT NULL,
    card_id TEXT NOT NULL,
    source_marker TEXT NOT NULL,
    source_task_id TEXT NOT NULL,
    work_task_id TEXT NOT NULL,
    chain_id TEXT NOT NULL REFERENCES task_chains(chain_id) ON DELETE CASCADE,
    agent_id TEXT NOT NULL,
    instance_id TEXT NOT NULL,
    agent_name TEXT NOT NULL,
    previous_assignee TEXT NOT NULL,
    previous_block TEXT NOT NULL,
    fix INTEGER NOT NULL CHECK (fix IN (0, 1)),
    status TEXT NOT NULL CHECK (status IN ('assigned', 'returned', 'taken_back', 'stopped', 'cancelled')),
    attempt_no INTEGER NOT NULL DEFAULT 0,
    decision_targets_json TEXT NOT NULL DEFAULT '[]',
    PRIMARY KEY (owner_user_id, request_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS attention_assignment_open_card
    ON attention_assignments(owner_user_id, card_id) WHERE status = 'assigned';
CREATE UNIQUE INDEX IF NOT EXISTS attention_assignment_open_work
    ON attention_assignments(owner_user_id, work_task_id) WHERE status = 'assigned';
CREATE INDEX IF NOT EXISTS attention_assignment_card_lookup
    ON attention_assignments(owner_user_id, card_id);
CREATE INDEX IF NOT EXISTS attention_assignment_source_guard
    ON attention_assignments(owner_user_id, source_task_id) WHERE status = 'assigned';
CREATE INDEX IF NOT EXISTS attention_assignment_agent_guard
    ON attention_assignments(owner_user_id, agent_id) WHERE status = 'assigned';
CREATE INDEX IF NOT EXISTS attention_assignment_instance_stop
    ON attention_assignments(instance_id) WHERE status = 'assigned';

-- An assignment moves its card between views even if its source did not
-- change. Bump the same cursor fence as a regular attention-card update.
CREATE TRIGGER IF NOT EXISTS attention_assignment_card_insert
AFTER INSERT ON attention_assignments
BEGIN
    UPDATE cards SET attention_revision = attention_revision
      WHERE owner_user_id = NEW.owner_user_id AND card_id = NEW.card_id;
END;

CREATE TRIGGER IF NOT EXISTS attention_assignment_card_update
AFTER UPDATE OF status ON attention_assignments
WHEN OLD.status <> NEW.status
BEGIN
    UPDATE cards SET attention_revision = attention_revision
      WHERE owner_user_id = NEW.owner_user_id AND card_id = NEW.card_id;
END;
