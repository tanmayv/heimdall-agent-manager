package sqlite

import "core:testing"

// Migration 277: a stop reason belongs to one run. The repair clears only a
// running, ready canonical bot left with an earlier run's idle stop, and the
// trigger clears the reason whenever any path starts a new run.
@(test)
test_run_scoped_stop_reason_migration :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "277_run_scoped_stop_reason.sql")
	if !testing.expect(t, migrated, err.message) do return
	seed :: `
INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,runtime_status,startup_status,run_count,stop_reason,stopped_by,created_at,updated_at) VALUES
 ('inst_bot','u','agt','brg','running','ready',7,'idle_ttl','','t','t'),
 ('inst_bot_stopping','u2','agt','brg','stopping','ready',3,'idle_ttl','','t','t'),
 ('inst_task','u','agt','brg','running','ready',2,'idle_ttl','','t','t'),
 ('inst_user','u3','agt','brg','running','ready',4,'user_requested','user','t','t');
INSERT INTO bot_web_activations(owner_user_id,bot_id,agent_instance_id,conversation_id,enabled,generation) VALUES
 ('u','bot_u','inst_bot','chat_u',1,1),('u2','bot_u2','inst_bot_stopping','chat_u2',1,1),('u3','bot_u3','inst_user','chat_u3',1,1);`
	if !testing.expect(t, exec(&conn, seed)) do return
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	migrated, err = run_migrations(&conn) // re-runnable
	testing.expect(t, migrated, err.message)
	testing.expect_value(t, migration_sql("277_run_scoped_stop_reason.sql", ""), migration_sql("277_run_scoped_stop_reason.sql", "src/hub/repository/sqlite/migrations"))

	reason_is :: proc(conn: ^Conn, id, reason: string) -> bool {
		n, ok := scalar_count(conn, fmt_query("SELECT COUNT(*) FROM agent_instances WHERE agent_instance_id='", id, "' AND stop_reason='", reason, "';"))
		return ok && n == 1
	}
	testing.expect(t, reason_is(&conn, "inst_bot", ""), "stale idle stop on a running, ready bot is repaired")
	testing.expect(t, reason_is(&conn, "inst_bot_stopping", "idle_ttl"), "an in-flight stop keeps its reason")
	testing.expect(t, reason_is(&conn, "inst_task", "idle_ttl"), "a scheduler stop intent on a non-bot instance is untouched")
	testing.expect(t, reason_is(&conn, "inst_user", "user_requested"), "a user stop is untouched")

	// Same run: the reason stays (the stop is still for this run).
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET runtime_status='running', updated_at='t2' WHERE agent_instance_id='inst_bot_stopping';"))
	testing.expect(t, reason_is(&conn, "inst_bot_stopping", "idle_ttl"))
	// A new run through any path (here the reconfiguration-style bare increment)
	// clears it; stopped_by is never changed by the trigger.
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET run_count=run_count+1 WHERE agent_instance_id IN ('inst_bot_stopping','inst_user');"))
	testing.expect(t, reason_is(&conn, "inst_bot_stopping", ""))
	testing.expect(t, reason_is(&conn, "inst_user", ""))
	n, ok := scalar_count(&conn, "SELECT COUNT(*) FROM agent_instances WHERE agent_instance_id='inst_user' AND stopped_by='user';")
	testing.expect(t, ok && n == 1, "stopped_by survives a new run")
}

@(private = "file")
fmt_query :: proc(parts: ..string) -> string {
	n := 0
	for p in parts do n += len(p)
	b := make([]u8, n)
	i := 0
	for p in parts { copy(b[i:], p); i += len(p) }
	return string(b)
}
