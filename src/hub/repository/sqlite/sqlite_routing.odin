package sqlite

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import metrics "odin_test:lib/metrics"

@(private)
sqlite_readonly_statement :: proc(stmt: sqlite3_stmt) -> bool {
	if stmt == nil || sqlite3_stmt_readonly(stmt) == 0 do return false
	// SQLite also reports transaction control and other connection-local
	// operations as readonly. Only route actual SQL queries.
	return sqlite_op_from_sql(sqlite3_sql(stmt)) == "select"
}

@(private)
sqlite_route_prepare :: proc(db: sqlite3, sql: cstring, bytes: c.int, out: [^]sqlite3_stmt, tail: [^]cstring, loc: runtime.Source_Code_Location) -> c.int {
	s := &repository_scope
	scoped := s.depth > 0
	if s.stale {
		if out != nil do out[0] = nil
		return SQLITE_BUSY_SNAPSHOT
	}
	if tx_thread_owns_uow() || s.write || out == nil {
		rc := sqlite_prepare_on(db, sql, bytes, out, tail, loc)
		if rc == SQLITE_OK && out != nil && sqlite_readonly_statement(out[0]) do metrics.counter_inc(sqlite_metrics.read_main)
		return rc
	}

	pool := sqlite_pool_for_main(db)
	// Some PRAGMAs take effect at prepare time, before sqlite3_stmt_readonly
	// can classify them. Only probe SQL that can be an actual query.
	if pool == nil || (s.pin != nil && s.pin.pool != pool) || sqlite_op_from_sql(sql, bytes) != "select" {
		if scoped && !repository_scope_write(loc) {
			out[0] = nil
			return SQLITE_BUSY_SNAPSHOT
		}
		return sqlite_prepare_on(db, sql, bytes, out, tail, loc)
	}

	slot := s.pin
	if slot == nil {
		slot = sqlite_pool_take(pool, .Scope if scoped else .Statement)
		if slot == nil {
			if !scoped do return sqlite_prepare_overflow(pool, sql, bytes, out, tail, loc)
			_ = repository_scope_write(loc)
			rc := sqlite_prepare_on(db, sql, bytes, out, tail, loc)
			if rc == SQLITE_OK && sqlite_readonly_statement(out[0]) do metrics.counter_inc(sqlite_metrics.read_main)
			return rc
		}
	}
	// Our generation predates even a commit concurrent with pinning the
	// snapshot. This can conservatively reject a write, but not miss one.
	generation := sync.atomic_load(&pool.generation)
	rc := sqlite_prepare_on(slot.db, sql, bytes, out, tail, loc)
	if rc == SQLITE_OK && sqlite_readonly_statement(out[0]) {
		if scoped && s.pin == nil {
			// BEGIN DEFERRED by itself does not establish a SQLite snapshot.
			if sqlite_exec_on(slot.db, "BEGIN; SELECT name FROM main.sqlite_schema LIMIT 1;", nil, nil, nil, loc) != SQLITE_OK {
				_ = sqlite3_finalize(out[0], loc)
				out[0] = nil
				_ = sqlite_exec_on(slot.db, "ROLLBACK;", nil, nil, nil, loc)
				sqlite_pool_put(slot)
				return SQLITE_BUSY
			}
			s.pin = slot
			s.generation = generation
		}
		metrics.counter_inc(sqlite_metrics.read_pool)
		return rc
	}
	// Probe/prepare may fail on read-only handles for writes to virtual tables.
	// Let the main prepare report its own error or succeed there.
	if out[0] != nil {
		_ = sqlite_prepare_discard(out[0])
		out[0] = nil
	}
	if s.pin != slot do sqlite_pool_put(slot)
	if scoped && !repository_scope_write(loc) do return SQLITE_BUSY_SNAPSHOT
	return sqlite_prepare_on(db, sql, bytes, out, tail, loc)
}

// An unguarded statement has no scope in which it can take the write gate.
// When all pooled handles are pinned, preserve that invariant and isolation
// with a one-shot readonly handle for this statement (not a pool member).
@(private)
sqlite_prepare_overflow :: proc(pool: ^Read_Pool, sql: cstring, bytes: c.int, out: [^]sqlite3_stmt, tail: [^]cstring, loc: runtime.Source_Code_Location) -> c.int {
	probe: sqlite3
	path := strings.clone_to_cstring(pool.main.path, context.temp_allocator)
	if sqlite_open_pool_handle(path, &probe, true) != SQLITE_OK ||
	   sqlite_exec_on(probe, "PRAGMA query_only=ON; PRAGMA busy_timeout=5000;", nil, nil, nil, loc) != SQLITE_OK {
		if probe != nil do sqlite3_close(probe)
		out[0] = nil
		return SQLITE_BUSY
	}
	rc := sqlite_prepare_on(probe, sql, bytes, out, tail, loc)
	if rc == SQLITE_OK && sqlite_readonly_statement(out[0]) {
		// close_v2 defers destruction until this last statement finalizes.
		_ = sqlite3_close_v2(probe)
		metrics.counter_inc(sqlite_metrics.read_pool)
		return rc
	}
	if out[0] != nil do _ = sqlite_prepare_discard(out[0])
	out[0] = nil
	_ = sqlite3_close(probe)
	return sqlite_prepare_on(pool.main.db, sql, bytes, out, tail, loc)
}
