package sqlite

import "core:strings"
import "core:testing"

// Migration 283: existing edges become input edges and keep every 098 rule; a
// recovery edge needs the hub, and a ticket gets only one, removed or not.
@(test)
test_recovery_dependencies_migration :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "283_recovery_dependencies.sql")
	if !testing.expect(t, migrated, err.message) do return
	seed :: `
BEGIN;
INSERT INTO users(user_id,name,display_name,status,created_at,updated_at) VALUES ('u','u','u','active','t','t');
INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES ('c','u','c','t','t');
INSERT INTO workflow_runs(run_id,chain_id,owner_user_id,title,definition_ref,spec_json,inputs_json,current_execution_no,request_id,request_hash,created_by_kind,created_by_id,created_at,updated_at,revision) VALUES ('run','c','u','Run','def@1','{}','{}',1,'q','h','user','u','t','t',1);
INSERT INTO workflow_run_executions(run_id,execution_no,chain_id,owner_user_id,state,resolved_inputs_json,output_manifest_json,revision) VALUES ('run',1,'c','u','running','{}','{}',1);
INSERT INTO tasks(task_id,chain_id,owner_user_id,title,description,publish_state,state,kind,attempt_no,brief_json,created_at,updated_at) VALUES
 ('started','c','u','x','','published','backlog','task',2,'{}','t','t'),('fresh','c','u','x','','published','backlog','task',0,'{}','t','t'),
 ('r1','c','u','x','','published','backlog','task',0,'{}','t','t'),('r2','c','u','x','','published','backlog','task',0,'{}','t','t'),
 ('r3','c','u','x','','published','backlog','task',0,'{}','t','t');
INSERT INTO tasks(task_id,chain_id,owner_user_id,title,description,publish_state,state,kind,attempt_no,workflow_run_id,workflow_execution_no,stage_key,stage_index,brief_json,created_at,updated_at) VALUES
 ('stage','c','u','x','','published','backlog','task',1,'run',1,'build',0,'{}','t','t');
INSERT INTO work_dependencies(dependency_id,chain_id,owner_user_id,dependent_kind,dependent_id,prerequisite_kind,prerequisite_id,created_by_kind,created_by_id,created_at) VALUES ('old','c','u','task','fresh','task','started','agent','i','t');
COMMIT;`
	if !testing.expect(t, exec(&conn, seed), "seed") do return
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	migrated, err = run_migrations(&conn) // re-runnable
	testing.expect(t, migrated, err.message)
	testing.expect_value(t, migration_sql("283_recovery_dependencies.sql", ""), migration_sql("283_recovery_dependencies.sql", "src/hub/repository/sqlite/migrations"))
	n, ok := scalar_count(&conn, "SELECT COUNT(*) FROM work_dependencies WHERE dependency_id='old' AND edge_kind='input';")
	testing.expect(t, ok && n == 1, "existing edges are inputs")

	edge :: proc(conn: ^Conn, id, dependent, prerequisite, by, kind: string) -> bool {
		return exec(conn, strings.concatenate({"INSERT INTO work_dependencies(dependency_id,chain_id,owner_user_id,dependent_kind,dependent_id,prerequisite_kind,prerequisite_id,created_by_kind,created_by_id,created_at,edge_kind) VALUES ('", id, "','c','u','task','", dependent, "','task','", prerequisite, "','", by, "','','t','", kind, "');"}))
	}
	testing.expect(t, !edge(&conn, "e1", "started", "r1", "hub", "input"), "started work takes no input, even from the hub")
	testing.expect(t, !edge(&conn, "e2", "stage", "r1", "hub", "input"), "a stage ticket takes no input edge")
	testing.expect(t, !edge(&conn, "e3", "started", "r1", "user", "recovery"), "only the hub recovers")
	testing.expect(t, !edge(&conn, "e4", "started", "r1", "agent", "recovery"), "only the hub recovers")
	testing.expect(t, !edge(&conn, "e5", "started", "r1", "hub", "other"), "known kinds only")
	testing.expect(t, edge(&conn, "e6", "started", "r1", "hub", "recovery"), "hub recovery of started work")
	testing.expect(t, edge(&conn, "e7", "stage", "r2", "hub", "recovery"), "hub recovery of a stage ticket")
	testing.expect(t, !edge(&conn, "e8", "r1", "fresh", "hub", "recovery"), "a recovery task has no recovery")
	testing.expect(t, !exec(&conn, "UPDATE work_dependencies SET removed_at='t',removed_by_kind='user',removed_by_id='u',removal_reason='x' WHERE dependency_id='e6';"), "only the hub ends it")
	testing.expect(t, exec(&conn, "UPDATE work_dependencies SET removed_at='t',removed_by_kind='hub',removal_reason='x' WHERE dependency_id='e6';"), "the hub ends it")
	testing.expect(t, !edge(&conn, "e9", "started", "r3", "hub", "recovery"), "one recovery per ticket, ever")
}
