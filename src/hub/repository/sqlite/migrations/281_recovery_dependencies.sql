-- Recovery dependencies (attention cards plan A4): when a started ticket has a
-- system problem the hub makes it wait for a coordinator recovery task. Only
-- hub-created recovery edges may be added to started work or to a workflow
-- stage task; every other edge keeps the 098 contract.
BEGIN IMMEDIATE;
ALTER TABLE work_dependencies ADD COLUMN edge_kind TEXT NOT NULL DEFAULT 'input' CHECK(edge_kind IN ('input', 'recovery'));

-- One recovery per ticket, ever (removed edges count): a second failure
-- escalates to the user, so recoveries cannot loop.
CREATE UNIQUE INDEX idx_work_dependencies_recovery ON work_dependencies(dependent_kind, dependent_id) WHERE edge_kind = 'recovery';
CREATE INDEX idx_work_dependencies_recovery_task ON work_dependencies(prerequisite_id) WHERE edge_kind = 'recovery';

CREATE TRIGGER work_dependencies_recovery_shape BEFORE INSERT ON work_dependencies
WHEN NEW.edge_kind = 'recovery' AND (NEW.created_by_kind != 'hub' OR NEW.dependent_kind != 'task' OR NEW.prerequisite_kind != 'task'
 OR EXISTS (SELECT 1 FROM work_dependencies d WHERE d.edge_kind = 'recovery' AND d.prerequisite_id IN (NEW.dependent_id, NEW.prerequisite_id)))
BEGIN SELECT RAISE(ABORT, 'a recovery dependency is hub-created, joins two tickets, and a recovery task never gets its own recovery'); END;

DROP TRIGGER work_dependencies_endpoint_scope;
CREATE TRIGGER work_dependencies_endpoint_scope BEFORE INSERT ON work_dependencies
WHEN NOT (((NEW.dependent_kind = 'task' AND EXISTS (
 SELECT 1 FROM tasks t WHERE t.task_id = NEW.dependent_id
 AND t.chain_id = NEW.chain_id AND t.owner_user_id = NEW.owner_user_id
 AND (t.stage_key = '' OR (NEW.edge_kind = 'recovery' AND NEW.created_by_kind = 'hub')) AND t.kind = 'task')) OR
 (NEW.dependent_kind = 'workflow_run' AND EXISTS (
 SELECT 1 FROM workflow_runs r WHERE r.run_id = NEW.dependent_id
 AND r.chain_id = NEW.chain_id AND r.owner_user_id = NEW.owner_user_id))) AND ((NEW.prerequisite_kind = 'task' AND EXISTS (
 SELECT 1 FROM tasks t WHERE t.task_id = NEW.prerequisite_id
 AND t.chain_id = NEW.chain_id AND t.owner_user_id = NEW.owner_user_id
 AND t.stage_key = '' AND t.kind = 'task')) OR
 (NEW.prerequisite_kind = 'workflow_run' AND EXISTS (
 SELECT 1 FROM workflow_runs r WHERE r.run_id = NEW.prerequisite_id
 AND r.chain_id = NEW.chain_id AND r.owner_user_id = NEW.owner_user_id))))
BEGIN SELECT RAISE(ABORT, 'mixed-work endpoints must be ordinary tickets or runs in the same owned chain'); END;

DROP TRIGGER work_dependencies_consumer_started;
CREATE TRIGGER work_dependencies_consumer_started BEFORE INSERT ON work_dependencies
WHEN (NEW.dependent_kind = 'task' AND NOT (NEW.edge_kind = 'recovery' AND NEW.created_by_kind = 'hub') AND EXISTS (
 SELECT 1 FROM tasks WHERE task_id = NEW.dependent_id
 AND (attempt_no > 0 OR state NOT IN ('backlog', 'ready'))))
 OR (NEW.dependent_kind = 'workflow_run' AND EXISTS (
 SELECT 1 FROM workflow_runs r JOIN workflow_run_executions e
 ON e.run_id = r.run_id AND e.execution_no = r.current_execution_no
 WHERE r.run_id = NEW.dependent_id AND (e.state NOT IN ('draft', 'pending') OR e.started_at != '')))
BEGIN SELECT RAISE(ABORT, 'cannot add prerequisites to started work'); END;

DROP TRIGGER work_dependencies_remove_only;
CREATE TRIGGER work_dependencies_remove_only BEFORE UPDATE ON work_dependencies
WHEN OLD.removed_at != '' OR NEW.removed_at = ''
 OR NEW.dependency_id IS NOT OLD.dependency_id OR NEW.chain_id IS NOT OLD.chain_id
 OR NEW.owner_user_id IS NOT OLD.owner_user_id OR NEW.dependent_kind IS NOT OLD.dependent_kind
 OR NEW.dependent_id IS NOT OLD.dependent_id OR NEW.prerequisite_kind IS NOT OLD.prerequisite_kind
 OR NEW.prerequisite_id IS NOT OLD.prerequisite_id OR NEW.created_by_kind IS NOT OLD.created_by_kind
 OR NEW.created_by_id IS NOT OLD.created_by_id OR NEW.edge_kind IS NOT OLD.edge_kind
 OR (OLD.edge_kind = 'recovery' AND NEW.removed_by_kind != 'hub') OR NEW.created_at IS NOT OLD.created_at
BEGIN SELECT RAISE(ABORT, 'dependency may only be removed once with provenance'); END;

-- A recovery edge orders work; it is never a consumed input.
CREATE TRIGGER work_input_receipts_not_recovery BEFORE INSERT ON work_input_receipts
WHEN EXISTS (SELECT 1 FROM work_dependencies d WHERE d.edge_kind = 'recovery' AND d.removed_at = ''
 AND d.dependent_kind = NEW.dependent_kind AND d.dependent_id = NEW.dependent_id
 AND d.prerequisite_kind = NEW.prerequisite_kind AND d.prerequisite_id = NEW.prerequisite_id)
BEGIN SELECT RAISE(ABORT, 'a recovery dependency is not an input'); END;
COMMIT;
