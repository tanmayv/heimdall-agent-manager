package sqlite

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import metrics "odin_test:lib/metrics"

// Examine the actual statement start, without the metrics scan limit. Main
// is selected only for known nonquery/control verbs. Anything inconclusive
// probes the isolated handle and cannot fall through on a prepare error.
@(private)
sqlite_prepare_needs_main :: proc "contextless" (sql: cstring, bytes: c.int) -> bool {
	limit := max(int) if bytes < 0 else int(bytes)
	cursor := 0
	word := sqlite_sql_word(sql, &cursor, limit)
	if string(word.buf[:word.len]) == "explain" {
		// A PRAGMA can take effect at prepare time even with EXPLAIN.
		word = sqlite_sql_word(sql, &cursor, limit)
		if string(word.buf[:word.len]) == "query" {
			plan := sqlite_sql_word(sql, &cursor, limit)
			if string(plan.buf[:plan.len]) == "plan" do word = sqlite_sql_word(sql, &cursor, limit)
		}
	}
	switch string(word.buf[:word.len]) {
	case "pragma", "begin", "commit", "end", "rollback", "savepoint", "release",
	     "attach", "detach", "vacuum", "reindex", "analyze", "alter", "create", "drop",
	     "insert", "update", "delete", "replace":
		return true
	}
	return false
}

@(private)
sqlite_readonly_statement :: proc(stmt: sqlite3_stmt) -> bool {
	return stmt != nil && sqlite3_stmt_readonly(stmt) != 0 && !sqlite_prepare_needs_main(sqlite3_sql(stmt), -1)
}

// The first read of main fixes SQLite's view. Observe both ends of that
// operation so a snapshot pinned during commit publication is unambiguously
// read-only, even if the commit generation has already advanced.
@(private)
sqlite_scope_pin_snapshot :: proc(pool: ^Read_Pool, db: sqlite3, generation: u64, quiet: bool, loc: runtime.Source_Code_Location) -> c.int {
	rc := sqlite_exec_on(db, "BEGIN; SELECT name FROM main.sqlite_schema LIMIT 1;", nil, nil, nil, loc)
	if rc != SQLITE_OK {
		_ = sqlite_exec_on(db, "ROLLBACK;", nil, nil, nil, loc)
		return rc
	}
	s := &repository_scope
	s.read_pool = pool
	s.generation = generation
	s.snapshot_certain = quiet && sync.atomic_load(&pool.publishing) == 0 &&
		sync.atomic_load(&pool.generation) == generation
	return SQLITE_OK
}

@(private)
sqlite_prepare_main_fallback :: proc(pool: ^Read_Pool, sql: cstring, bytes: c.int, out: [^]sqlite3_stmt, tail: [^]cstring, loc: runtime.Source_Code_Location) -> c.int {
	s := &repository_scope
	db := pool.main.db
	if s.fallback_db == db {
		rc := sqlite_prepare_on(db, sql, bytes, out, tail, loc)
		if rc != SQLITE_OK || sqlite_readonly_statement(out[0]) {
			if rc == SQLITE_OK do metrics.counter_inc(sqlite_metrics.read_main)
			return rc
		}
		_ = sqlite_prepare_discard(out[0])
		out[0] = nil
		if !repository_scope_write(loc) do return SQLITE_BUSY_SNAPSHOT
		return sqlite_prepare_on(db, sql, bytes, out, tail, loc)
	}

	repository_scope_lock(loc)
	// The gate excludes units of work. The connection mutex separately
	// prevents legacy unguarded writes from joining this read transaction.
	mu := sqlite_main_snapshot_mutex_enter(db)
	if mu == nil {
		out[0] = nil
		return SQLITE_BUSY
	}
	keep_locked := false
	defer if !keep_locked do sqlite3_mutex_leave(mu)
	if sqlite3_get_autocommit(db) == 0 || sqlite3_txn_state(db, "main") != 0 {
		out[0] = nil
		return SQLITE_BUSY
	}
	generation := sync.atomic_load(&pool.generation)
	quiet := sync.atomic_load(&pool.publishing) == 0
	rc := sqlite_prepare_on(db, sql, bytes, out, tail, loc)
	if rc != SQLITE_OK do return rc
	if !sqlite_readonly_statement(out[0]) {
		_ = repository_scope_write(loc)
		return SQLITE_OK
	}
	if pin_rc := sqlite_scope_pin_snapshot(pool, db, generation, quiet, loc); pin_rc != SQLITE_OK {
		_ = sqlite_prepare_discard(out[0])
		out[0] = nil
		return pin_rc
	}
	s.fallback_db = db
	s.fallback_mutex = mu
	keep_locked = true
	metrics.counter_inc(sqlite_metrics.read_main)
	return SQLITE_OK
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
	// Never probe connection-local operations on a read handle.
	if pool == nil || (s.read_pool != nil && s.read_pool != pool) || sqlite_prepare_needs_main(sql, bytes) {
		if scoped && !repository_scope_write(loc) {
			out[0] = nil
			return SQLITE_BUSY_SNAPSHOT
		}
		return sqlite_prepare_on(db, sql, bytes, out, tail, loc)
	}
	if s.fallback_db != nil do return sqlite_prepare_main_fallback(pool, sql, bytes, out, tail, loc)

	slot := s.pin
	if slot == nil {
		slot = sqlite_pool_take(pool, .Scope if scoped else .Statement)
		if slot == nil {
			if !scoped do return sqlite_prepare_overflow(pool, sql, bytes, out, tail, loc)
			return sqlite_prepare_main_fallback(pool, sql, bytes, out, tail, loc)
		}
	}
	generation: u64
	quiet: bool
	if scoped && s.pin == nil {
		generation = sync.atomic_load(&pool.generation)
		quiet = sync.atomic_load(&pool.publishing) == 0
	}
	rc := sqlite_prepare_on(slot.db, sql, bytes, out, tail, loc)
	if rc != SQLITE_OK {
		// The reader's schema is authoritative for read candidates. Main may
		// have an uncommitted table that is deliberately invisible here.
		if s.pin != slot do sqlite_pool_put(slot)
		return rc
	}
	if sqlite_readonly_statement(out[0]) {
		if scoped && s.pin == nil {
			if pin_rc := sqlite_scope_pin_snapshot(pool, slot.db, generation, quiet, loc); pin_rc != SQLITE_OK {
				_ = sqlite_prepare_discard(out[0])
				out[0] = nil
				sqlite_pool_put(slot)
				return pin_rc
			}
			s.pin = slot
		}
		if scoped {
			if slot.scope_statements == nil {
				slot.scope_statements = make([dynamic]sqlite3_stmt, 0, 4, runtime.heap_allocator())
			}
			append(&slot.scope_statements, out[0])
		}
		metrics.counter_inc(sqlite_metrics.read_pool)
		return SQLITE_OK
	}
	if out[0] == nil {
		if s.pin != slot do sqlite_pool_put(slot)
		return SQLITE_OK
	}
	_ = sqlite_prepare_discard(out[0])
	out[0] = nil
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
	if rc != SQLITE_OK || out[0] == nil {
		_ = sqlite3_close(probe)
		return rc
	}
	_ = sqlite_prepare_discard(out[0])
	out[0] = nil
	_ = sqlite3_close(probe)
	return sqlite_prepare_on(pool.main.db, sql, bytes, out, tail, loc)
}
