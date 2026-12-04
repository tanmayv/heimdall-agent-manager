package sqlite

import "core:c"
import "core:log"
import "core:strings"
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

// A pooled handle may retain SQLite-owned FTS statements after a search.
// Reusing that handle for an unrelated guarded authorization read must work.
@(test)
test_read_pool_fts_then_bridge_token_lookup :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t, 1) do return
	if !testing.expect(t, exec(&f.main, `CREATE VIRTUAL TABLE docs_fts USING fts5(body);
		INSERT INTO docs_fts VALUES ('needle');
		CREATE TABLE bridge_tokens(token_id,bridge_id,kind,token_hash,family_id,generation,scope,issued_at,expires_at,family_expires_at,rotated_at,revoked_at,rotation_request_hash,first_used_at,regrant_claim);
		INSERT INTO bridge_tokens(token_id,bridge_id) VALUES('known','bridge');`)) {
		return
	}

	// A one-slot pool makes reuse deterministic, without relying on timing.
	for _ in 0..<2 {
		count, counted := pool_test_query(f.main.db, "SELECT count(*) FROM docs_fts WHERE docs_fts MATCH 'needle';")
		if !testing.expect(t, counted && count == 1, "full-text search on the reader succeeds") do return
		impl := Bridge_Repo_SQLite{conn = &f.main}
		token, found, err := bridge_get_token_sqlite(&impl, "known")
		defer delete(token.token_id)
		defer delete(token.bridge_id)
		testing.expect(t, found && err.code == .None && token.bridge_id == "bridge", "the next guarded lookup can reuse the reader")
	}
}

@(test)
test_read_pool_scope_recovers_owned_leaks :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t, 1) do return
	if !testing.expect(t, exec(&f.main, "INSERT INTO probe VALUES (7), (8);")) do return

	Capture :: struct { outer: log.Logger, active, idle: bool }
	capture := Capture{outer = context.logger}
	{
		guard := tx_repository_enter()
		defer tx_repository_leave(guard)
		// Exercise the release recovery below the test-build assertion.
		defer if repository_scope.pin != nil {
			context.logger = {data = &capture, lowest_level = .Error, procedure = proc(data: rawptr, level: log.Level, msg: string, opts: log.Options, loc := #caller_location) {
				c := (^Capture)(data)
				switch msg {
				case `SQLite reader scope leaked a statement: "SELECT n FROM probe ORDER BY n;"`: c.active = true
				case `SQLite reader scope leaked a statement: "SELECT count(*) FROM probe;"`: c.idle = true
				case: c.outer.procedure(c.outer.data, level, msg, opts, loc)
				}
			}}
			sqlite_pool_finalize_scope_leaks(repository_scope.pin)
			context.logger = capture.outer
		}
		active, idle: sqlite3_stmt
		if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe ORDER BY n;", -1, &active, nil), c.int(SQLITE_OK)) do return
		if !testing.expect_value(t, sqlite3_step(active), c.int(SQLITE_ROW)) do return
		testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT count(*) FROM probe;", -1, &idle, nil), c.int(SQLITE_OK))
	}
	testing.expect(t, capture.active && capture.idle, "recovery logs the SQL for both leaks")
	reader := f.pool.slots[0].db
	testing.expect(t, sqlite3_next_stmt(reader, nil) == nil, "both active and unstepped leaked statements were finalized")
	testing.expect_value(t, sqlite3_get_autocommit(reader), c.int(1))
	count, counted := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, counted && count == 2, "the slot serves a subsequent lookup")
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
	rc = sqlite3_prepare_v2(f.main.db, "INSERT INTO probe VALUES(3);", -1, &stmt, nil)
	if testing.expect(t, rc == SQLITE_OK && sqlite3_db_handle(stmt) == f.main.db, "a current fallback read can escalate on main") {
		testing.expect_value(t, sqlite3_step(stmt), c.int(SQLITE_DONE))
		testing.expect_value(t, sqlite3_get_autocommit(f.main.db), c.int(1))
	}
	_ = sqlite3_finalize(stmt)
	tx_repository_leave(guard)

	n, ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, ok && n == 1, "a second unguarded lookup can finish while the first holds the only pool slot")
	// PRAGMA query_only=OFF can take effect during prepare, so it must
	// never be probed on the pool even though SQLite reports it readonly.
	_ = sqlite3_finalize(pin)
	pin = nil
	testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "; /* pragma stays on main */ EXPLAIN PRAGMA query_only=OFF;", -1, &stmt, nil), c.int(SQLITE_OK))
	_ = sqlite3_finalize(stmt)
	query_only, read := pool_test_query(f.pool.slots[0].db, "PRAGMA query_only;")
	testing.expect(t, read && query_only == 1, "the pooled connection was never reconfigured by the probe")
}

@(test)
test_read_pool_snapshot_during_commit_publication_cannot_escalate :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	writer, ok, _ := open(f.path)
	if !testing.expect(t, ok) do return
	defer close(&writer)
	entered, release: sync.Sema
	f.pool.test_commit_entered = &entered
	f.pool.test_commit_release = &release
	worker := thread.create_and_start_with_poly_data(&writer, proc(conn: ^Conn) {
		_ = exec(conn, "INSERT INTO probe VALUES(7);")
	})
	hook_entered := sync.sema_wait_with_timeout(&entered, time.Second)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	n, read := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	sync.sema_post(&release)
	thread.join(worker)
	thread.destroy(worker)
	f.pool.test_commit_entered = nil
	f.pool.test_commit_release = nil
	testing.expect(t, hook_entered && read && n == 0, "reader observed the old WAL view after the commit hook ran")
	testing.expect_value(t, sync.atomic_load(&f.pool.publishing), 0)
	sqlite_expect_stale_escalation = true
	defer sqlite_expect_stale_escalation = false
	stmt: sqlite3_stmt
	rc := sqlite3_prepare_v2(f.main.db, "INSERT INTO probe VALUES(8);", -1, &stmt, nil)
	testing.expect(t, rc == SQLITE_BUSY_SNAPSHOT && stmt == nil, "the old snapshot must not authorize a write after publication")
	if stmt != nil do sqlite3_finalize(stmt)
}

@(test)
test_read_pool_prepare_failure_cannot_read_uncommitted_schema :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, exhaust: bool) {
		f: Pool_Fixture
		defer pool_fixture_destroy(&f)
		if !pool_fixture_init(&f, t, 1) do return
		pin: sqlite3_stmt
		if exhaust {
			if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &pin, nil), c.int(SQLITE_OK)) do return
		}
		defer sqlite3_finalize(pin)
		factory_impl: SQLite_Unit_Of_Work_Factory
		factory := new_unit_of_work_factory(&factory_impl, &f.main, nil)
		uow, ok, _ := iface.unit_of_work_begin(&factory)
		if !testing.expect(t, ok) do return
		if !testing.expect(t, exec(&f.main, "CREATE TABLE private_schema(secret INTEGER); INSERT INTO private_schema VALUES(42);")) {
			iface.unit_of_work_rollback(&uow)
			return
		}
		Job :: struct { conn: ^Conn, completed: sync.Sema, rc: c.int }
		job := Job{conn = &f.main}
		worker := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
			stmt: sqlite3_stmt
			j.rc = sqlite3_prepare_v2(j.conn.db, "SELECT secret FROM private_schema;", -1, &stmt, nil)
			_ = sqlite3_finalize(stmt)
			sync.sema_post(&j.completed)
		})
		before_rollback := sync.sema_wait_with_timeout(&job.completed, time.Second)
		iface.unit_of_work_rollback(&uow)
		thread.join(worker)
		thread.destroy(worker)
		testing.expect(t, before_rollback && job.rc == 1, "the isolated reader must report a missing table without touching main")
	}
	check(t, false)
	check(t, true)
}

@(test)
test_read_pool_exhausted_scope_keeps_main_snapshot :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t, 1) do return
	writer, ok, _ := open(f.path)
	if !testing.expect(t, ok) do return
	defer close(&writer)

	pin: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(f.main.db, "SELECT n FROM probe;", -1, &pin, nil), c.int(SQLITE_OK)) do return
	defer sqlite3_finalize(pin)
	guard := tx_repository_enter()
	first, first_ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, first_ok && first == 0)
	worker := thread.create_and_start_with_poly_data(&writer, proc(conn: ^Conn) {
		_ = exec(conn, "INSERT INTO probe VALUES(7);")
	})
	thread.join(worker)
	thread.destroy(worker)
	second, second_ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, second_ok && second == 0, "dedicated commit must not move the exhausted scope's view")
	tx_repository_leave(guard)
	after, after_ok := pool_test_query(f.main.db, "SELECT count(*) FROM probe;")
	testing.expect(t, after_ok && after == 1, "leaving the guard must release the old snapshot")
}

@(test)
test_read_pool_prefixed_queries_do_not_read_uncommitted_rows :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	if !pool_fixture_init(&f, t) do return
	factory_impl: SQLite_Unit_Of_Work_Factory
	factory := new_unit_of_work_factory(&factory_impl, &f.main, nil)
	uow, ok, _ := iface.unit_of_work_begin(&factory)
	if !testing.expect(t, ok) do return
	if !testing.expect(t, exec(&f.main, "INSERT INTO probe VALUES(42);")) {
		iface.unit_of_work_rollback(&uow)
		return
	}

	padding: [4200]u8
	for &ch in padding do ch = 'x'
	long_sql := strings.concatenate({"/*", string(padding[:]), "*/ ; SELECT count(*) FROM probe;"}, context.temp_allocator)
	Job :: struct { conn: ^Conn, long_sql: string, finished: sync.Sema, isolated: [4]bool }
	job := Job{conn = &f.main, long_sql = long_sql}
	worker := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
		check :: proc(db: sqlite3, sql: cstring, size: c.int) -> bool {
			stmt: sqlite3_stmt
			if sqlite3_prepare_v2(db, sql, size, &stmt, nil) != SQLITE_OK do return false
			defer sqlite3_finalize(stmt)
			return sqlite3_db_handle(stmt) != db && sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int64(stmt, 0) == 0
		}
		j.isolated[0] = check(j.conn.db, "; SELECT count(*) FROM probe;", -1)
		j.isolated[1] = check(j.conn.db, "\xef\xbb\xbf; -- trivia\n\fSeLeCt count(*) FROM probe;", -1)
		j.isolated[2] = check(j.conn.db, cstring(raw_data(j.long_sql)), c.int(len(j.long_sql)))
		j.isolated[3] = check(j.conn.db, strings.clone_to_cstring(j.long_sql, context.temp_allocator), -1)
		sync.sema_post(&j.finished)
	})
	done := sync.sema_wait_with_timeout(&job.finished, time.Second)
	iface.unit_of_work_rollback(&uow)
	thread.join(worker)
	thread.destroy(worker)
	testing.expect(t, done, "reads must finish while the writer owns the gate")
	for isolated, i in job.isolated {
		testing.expectf(t, isolated, "query prefix case %d must read on an isolated connection", i)
	}
}
