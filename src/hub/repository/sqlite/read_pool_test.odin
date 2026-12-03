package sqlite

import "core:c"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Pool_Fixture :: struct {
	main: Conn,
	pool: Read_Pool,
	path: string,
}

pool_fixture_init :: proc(f: ^Pool_Fixture, t: ^testing.T, count := 2) -> bool {
	f.path = tmpl_tmp_db_path("routed_wal")
	db, ok, err := open(f.path)
	if !testing.expect(t, ok, err.message) do return false
	f.main = db
	if !testing.expect(t, exec(&f.main, "PRAGMA journal_mode=WAL; CREATE TABLE probe(n INTEGER);")) do return false
	return testing.expect(t, sqlite_read_pool_open(&f.pool, &f.main, count))
}

pool_fixture_destroy :: proc(f: ^Pool_Fixture) {
	sqlite_read_pool_close(&f.pool)
	close(&f.main)
	tmpl_remove_db(f.path)
}

pool_test_query :: proc(db: sqlite3, query: cstring) -> (i64, bool) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(db, query, -1, &stmt, nil) != SQLITE_OK do return 0, false
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, false
	return sqlite3_column_int64(stmt, 0), true
}

@(test)
test_read_pool_isolates_token_and_session :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	if !testing.expect(t, exec(&f.main, `CREATE TABLE bridge_tokens(token_id,bridge_id,kind,token_hash,family_id,generation,scope,issued_at,expires_at,family_expires_at,rotated_at,revoked_at,rotation_request_hash,first_used_at,regrant_claim);
		CREATE TABLE user_sessions(session_id_hash,user_id,created_at_ms,last_seen_at_ms,expires_at_ms,idle_expires_at_ms,id_token,user_agent);`)) {
		return
	}

	impl: SQLite_Unit_Of_Work_Factory
	factory := new_unit_of_work_factory(&impl, &f.main, nil)
	uow, ok, _ := iface.unit_of_work_begin(&factory)
	if !testing.expect(t, ok) do return
	if !testing.expect(t, exec(&f.main, "INSERT INTO bridge_tokens(token_id) VALUES('not_committed'); INSERT INTO user_sessions(session_id_hash) VALUES('not_committed');")) {
		iface.unit_of_work_rollback(&uow)
		return
	}
	count, counted := pool_test_query(f.main.db, "SELECT count(*) FROM user_sessions;")
	testing.expect(t, counted && count == 1, "the owner reads its own writes")
	Job :: struct { conn: ^Conn, finished: sync.Sema, isolated: bool }
	job := Job{conn = &f.main}
	worker := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
		bridge := Bridge_Repo_SQLite{conn = j.conn}
		session := Session_Repo_SQLite{conn = j.conn}
		_, token_found, token_err := bridge_get_token_sqlite(&bridge, "not_committed")
		_, session_found, session_err := session_get_sqlite(&session, "not_committed")
		j.isolated = !token_found && token_err.code == .Not_Found && !session_found && session_err.code == .None
		sync.sema_post(&j.finished)
	})
	completed_under_writer := sync.sema_wait_with_timeout(&job.finished, time.Second)
	iface.unit_of_work_rollback(&uow)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, completed_under_writer && job.isolated, "both auth lookups must finish without waiting for the UoW or reading its rows")
}

@(test)
test_read_pool_pin_lifetime_and_query_only :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t, 1) do return
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &stmt, nil), c.int(SQLITE_OK)) do return
	db := sqlite3_db_handle(stmt)
	testing.expect(t, db == f.pool.slots[0].db && f.pool.slots[0].pin == .Statement)
	_ = sqlite3_finalize(stmt)
	testing.expect(t, f.pool.slots[0].pin == .Free, "finalize returns the connection")

	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &stmt, nil), c.int(SQLITE_OK)) do return
	_ = sqlite3_finalize(stmt)
	testing.expect(t, f.pool.slots[0].pin == .Scope)
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &stmt, nil), c.int(SQLITE_OK)) do return
	testing.expect(t, sqlite3_db_handle(stmt) == db, "unguarded prepare inside a scope reuses its snapshot")
	_ = sqlite3_finalize(stmt)
	testing.expect(t, sqlite3_exec(db, "INSERT INTO probe VALUES(1);", nil, nil, nil) == 8, "query_only refuses direct writes")
}

@(test)
test_read_pool_pins_snapshot_and_rejects_stale_escalation :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	writer, ok, _ := open(f.path)
	if !testing.expect(t, ok) do return
	defer close(&writer)

	check := tx_repository_enter()
	defer tx_repository_leave(check)
	first, first_ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, first_ok && first == 0)
	// Simulate a dedicated writer that shares the same WAL and generation.
	testing.expect_value(t, sqlite_exec_on(writer.db, "INSERT INTO probe VALUES(7);", nil, nil, nil, #location()), c.int(SQLITE_OK))
	second, second_ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, second_ok && second == 0, "second SELECT retains the snapshot after another connection commits")
	sqlite_expect_stale_escalation = true
	defer sqlite_expect_stale_escalation = false
	stmt: sqlite3_stmt
	testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "INSERT INTO probe VALUES(8);", -1, &stmt, nil), c.int(SQLITE_BUSY_SNAPSHOT))
	testing.expect(t, stmt == nil)
}

@(test)
test_read_pool_current_escalation_routes_write_to_main :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	n, ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, ok && n == 0)
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "INSERT INTO probe VALUES(3);", -1, &stmt, nil), c.int(SQLITE_OK)) do return
	defer sqlite3_finalize(stmt)
	testing.expect(t, sqlite3_db_handle(stmt) == f.main.db)
	testing.expect_value(t, sqlite3_step(stmt), c.int(SQLITE_DONE))
}

@(test)
test_read_pool_writer_gate_precedes_connection_mutex :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	factory_impl: SQLite_Unit_Of_Work_Factory
	factory := new_unit_of_work_factory(&factory_impl, &f.main, nil)
	uow, ok, _ := iface.unit_of_work_begin(&factory)
	if !testing.expect(t, ok) do return

	Job :: struct { conn: ^Conn, attempting, acquired: sync.Sema, written: bool }
	job := Job{conn = &f.main}
	worker := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
		guard := tx_repository_enter()
		defer tx_repository_leave(guard)
		mu := sqlite3_db_mutex(j.conn.db)
		sync.sema_post(&j.attempting)
		sqlite3_mutex_enter(mu)
		defer sqlite3_mutex_leave(mu)
		j.written = exec(j.conn, "INSERT INTO probe VALUES(10);")
		sync.sema_post(&j.acquired)
	})
	sync.sema_wait(&job.attempting)
	testing.expect(t, !sync.sema_wait_with_timeout(&job.acquired, 10 * time.Millisecond),
		"explicit SQLite mutex must not allow writes before the UoW releases the gate")
	// An inverted lock order deadlocks here, which the focused test command bounds.
	iface.unit_of_work_rollback(&uow)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, job.written)
	count, counted := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, counted && count == 1, "the competing writer must commit outside the UoW rollback")
}

@(test)
test_read_pool_checkpoints_on_separate_handle :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	testing.expect(t, f.pool.checkpoint_db != f.main.db)
	n, ok := pool_test_query(f.main.db, "PRAGMA wal_autocheckpoint;")
	testing.expect(t, ok && n == 0)
	testing.expect(t, exec(&f.main, "INSERT INTO probe VALUES(1);"))
	before, exists := sqlite_file_size(f.pool.wal_path)
	testing.expect(t, exists && before > 0)
	sqlite_checkpoint_tick(&f.pool, 1)
	after, available := sqlite_file_size(f.pool.wal_path)
	testing.expect(t, available && after == 0, "background checkpoint path reclaims the WAL after crossing the cap")
}

@(test)
test_read_pool_agent_notified_uses_writer_scope :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	if !testing.expect(t, exec(&f.main, `CREATE TABLE chat_messages(message_id, conversation_id, owner_user_id, direction, created_at);
		CREATE TABLE chat_conversations(conversation_id, owner_user_id, agent_notified_message_id, agent_notified_message_at);
		INSERT INTO chat_conversations VALUES('c','o','','');
		INSERT INTO chat_messages VALUES('m','c','o','user_to_agent','2026-12-03');`)) {
		return
	}
	impl := Content_Repo_SQLite{conn = &f.main}
	sqlite_escalation_test_site = {}
	through, changed, err := content_note_agent_notified_sqlite(&impl, domain.User_ID("o"), "c", "m")
	defer { delete(through.message_id); delete(through.created_at) }
	testing.expect(t, changed && err.code == .None)
	testing.expectf(t, sqlite_escalation_test_site.file_path == "", "read-then-write detected at %s:%d", sqlite_escalation_test_site.file_path, sqlite_escalation_test_site.line)
}

@(test)
test_read_pool_rechecks_generation_at_commit :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	writer, ok, _ := open(f.path)
	if !testing.expect(t, ok) do return
	defer close(&writer)

	guard := tx_repository_enter()
	n, read := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, read && n == 0)
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "INSERT INTO probe VALUES(8);", -1, &stmt, nil), c.int(SQLITE_OK)) {
		tx_repository_leave(guard)
		return
	}
	// A dedicated connection bypasses the gate even after the main statement
	// was prepared. The commit hook must still veto a write from the old view.
	worker := thread.create_and_start_with_poly_data(&writer, proc(conn: ^Conn) {
		_ = exec(conn, "INSERT INTO probe VALUES(7);")
	})
	thread.join(worker)
	thread.destroy(worker)
	sqlite_expect_stale_escalation = true
	testing.expect_value(t, sqlite3_step(stmt), c.int(SQLITE_BUSY_SNAPSHOT))
	_ = sqlite3_finalize(stmt)
	sqlite_expect_stale_escalation = false
	tx_repository_leave(guard)

	total, got_total := pool_test_query(f.main.db, "SELECT sum(n) FROM probe;")
	testing.expect(t, got_total && total == 7, "only the intervening writer persisted")
}

@(test)
test_read_pool_exhaustion_and_connection_local_pragma :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t, 1) do return
	pin: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &pin, nil), c.int(SQLITE_OK)) do return
	defer { _ = sqlite3_finalize(pin) }
	guard := tx_repository_enter()
	stmt: sqlite3_stmt
	rc := sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &stmt, nil)
	testing.expect(t, rc == SQLITE_OK && sqlite3_db_handle(stmt) == f.main.db, "a scoped lookup falls back after the short pool wait")
	_ = sqlite3_finalize(stmt)
	tx_repository_leave(guard)

	n, ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, ok && n == 0, "a second unguarded lookup can finish while the first holds the only pool slot")
	// PRAGMA query_only=OFF can take effect during prepare, so it must
	// never be probed on the pool even though SQLite reports it readonly.
	_ = sqlite3_finalize(pin)
	pin = nil
	testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "PRAGMA query_only=OFF;", -1, &stmt, nil), c.int(SQLITE_OK))
	_ = sqlite3_finalize(stmt)
	query_only, read := pool_test_query(f.pool.slots[0].db, "PRAGMA query_only;")
	testing.expect(t, read && query_only == 1, "the pooled connection was never reconfigured by the probe")
}
