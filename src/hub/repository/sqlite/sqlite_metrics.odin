package sqlite

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:time"
import dbt "odin_test:hub/platform/dbtelemetry"
import metrics "odin_test:lib/metrics"

// SQLite storage metrics (hub telemetry plan 3.8).
//
// Every statement in this package executes through sqlite3_step or
// sqlite3_exec, so those two FFI symbols are bound as *_raw in conn.odin and
// the Odin procs below (same names, same signatures) wrap them. Repositories
// are untouched; they keep calling sqlite3_step / sqlite3_exec.
//
// What is measured:
//   - heimdall_sqlite_query_duration_seconds{op}: wall time of ONE step or
//     exec call. A SELECT that yields N rows is observed N+1 times (one per
//     step), so `_count` is "step calls", not "statements"; `_sum` is still
//     the total time spent inside SQLite. `op` is the leading SQL keyword
//     (fixed enum, unknown -> other) and never the SQL text.
//   - heimdall_sqlite_busy_total: step/exec calls that came back SQLITE_BUSY
//     or SQLITE_LOCKED. With `PRAGMA busy_timeout` set, this fires only after
//     the in-library retry loop gave up, i.e. it counts real lock stalls.
//   - heimdall_sqlite_db_bytes / heimdall_sqlite_wal_bytes: collector that
//     stats the tracked database file and its -wal sidecar at scrape time.
//     The path is recorded by open() (reference counted across the main and
//     billing connections, which share one file) and released by close().
//
// Allocator rules: nothing here allocates on the hot path. The tracked path is
// cloned on the runtime heap (never context.allocator — open() is called from
// build_graph but also from tests with tracking allocators).

Sqlite_Metrics :: struct {
	query_duration: ^metrics.Family, // {op}
	busy_total:     ^metrics.Series,
	pool_wait:      ^metrics.Series,
	read_pool:      ^metrics.Series,
	read_main:      ^metrics.Series,
	escalation:     ^metrics.Family,
	checkpoint_duration: ^metrics.Series,
	checkpoint_pages: ^metrics.Series,
}

sqlite_metrics: Sqlite_Metrics

SQLITE_DURATION_BUCKETS := [?]f64{0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05, 0.1, 0.5, 1}

SQLITE_BUSY :: 5
SQLITE_LOCKED :: 6

@(private = "file")
tracked_path_mu: sync.Mutex
@(private = "file")
tracked_path: string // heap clone, "" when nothing is open
@(private = "file")
tracked_path_refs: int
@(private = "file")
collector_registered: bool

sqlite_metrics_init :: proc(reg: ^metrics.Registry) {
	if reg == nil do return
	m := &sqlite_metrics
	m.query_duration = metrics.new_histogram_seconds(reg, "heimdall_sqlite_query_duration_seconds",
		"Wall time of one sqlite3_step/sqlite3_exec call, by leading SQL keyword.", {"op"}, SQLITE_DURATION_BUCKETS[:])
	m.busy_total = metrics.with(metrics.new_counter(reg, "heimdall_sqlite_busy_total",
		"Statements that failed with SQLITE_BUSY or SQLITE_LOCKED after the busy_timeout retry loop."))
	m.pool_wait = metrics.with(metrics.new_histogram_seconds(reg, "heimdall_sqlite_read_pool_wait_seconds",
		"Time to obtain a pooled read connection, including exhausted attempts.", nil, SQLITE_DURATION_BUCKETS[:]))
	reads := metrics.new_counter(reg, "heimdall_sqlite_routed_reads_total", "Readonly statements by connection kind.", {"conn"})
	m.read_pool = metrics.with(reads, "read_pool")
	m.read_main = metrics.with(reads, "main")
	m.escalation = metrics.new_counter(reg, "heimdall_sqlite_scope_escalations_total",
		"Read-to-write scope escalations by static call site and outcome.", {"site", "outcome"})
	m.checkpoint_duration = metrics.with(metrics.new_histogram_seconds(reg, "heimdall_sqlite_wal_checkpoint_seconds",
		"Background WAL checkpoint call duration.", nil, SQLITE_DURATION_BUCKETS[:]))
	m.checkpoint_pages = metrics.with(metrics.new_counter(reg, "heimdall_sqlite_wal_checkpoint_pages_total",
		"Pages reported checkpointed by successful PASSIVE checkpoints."))
	if !collector_registered {
		collector_registered = true
		metrics.registry_add_collector(reg, nil, sqlite_size_collect)
	}
	sqlite_telemetry_init(reg)
}

// ---------------------------------------------------------------------------
// FFI wrappers. Same signature as the raw symbols so call sites are unchanged.

// With HEIMDALL_DB_TELEMETRY=basic they route to db_telemetry.odin, which keeps
// the legacy families' meaning and adds the conn-wait / exec split. `loc` is the
// caller (site label and slow-record file:line); call sites never pass it.

sqlite3_step :: proc(pStmt: sqlite3_stmt, loc := #caller_location) -> c.int {
	call: SQLite_Call
	sqlite_call_enter(&call)
	if dbt.enabled() do return sqlite_route_result(&call, telemetry_step(pStmt, loc), loc)
	start := time.tick_now()
	rc := sqlite3_step_raw(pStmt)
	sqlite_metrics_record(sqlite3_sql(pStmt), rc, time.tick_since(start))
	return sqlite_route_result(&call, rc, loc)
}

sqlite3_exec :: proc(db: sqlite3, sql: cstring, callback: rawptr, arg: rawptr, errmsg: [^]cstring, loc := #caller_location) -> c.int {
	if repository_scope.depth > 0 && (repository_scope.pin == nil || repository_scope.pin.db != db) {
		if !repository_scope_write(loc) do return SQLITE_BUSY_SNAPSHOT
	}
	return sqlite_exec_on(db, sql, callback, arg, errmsg, loc)
}

@(private)
sqlite_exec_on :: proc(db: sqlite3, sql: cstring, callback: rawptr, arg: rawptr, errmsg: [^]cstring, loc := #caller_location) -> c.int {
	call: SQLite_Call
	sqlite_call_enter(&call)
	if dbt.enabled() do return sqlite_route_result(&call, telemetry_exec(db, sql, callback, arg, errmsg, loc), loc)
	start := time.tick_now()
	rc := sqlite3_exec_raw(db, sql, callback, arg, errmsg)
	sqlite_metrics_record(sql, rc, time.tick_since(start))
	return sqlite_route_result(&call, rc, loc)
}

sqlite3_prepare_v2 :: proc(db: sqlite3, zSql: cstring, nByte: c.int, ppStmt: [^]sqlite3_stmt, pzTail: [^]cstring, loc := #caller_location) -> c.int {
	return sqlite_route_prepare(db, zSql, nByte, ppStmt, pzTail, loc)
}

@(private)
sqlite_prepare_on :: proc(db: sqlite3, zSql: cstring, nByte: c.int, ppStmt: [^]sqlite3_stmt, pzTail: [^]cstring, loc := #caller_location) -> c.int {
	call: SQLite_Call
	sqlite_call_enter(&call)
	if dbt.enabled() do return sqlite_route_result(&call, telemetry_prepare(db, zSql, nByte, ppStmt, pzTail, loc), loc)
	return sqlite_route_result(&call, sqlite3_prepare_v2_raw(db, zSql, nByte, ppStmt, pzTail), loc)
}

@(private)
sqlite_prepare_discard :: proc(stmt: sqlite3_stmt) -> c.int {
	return sqlite3_finalize_raw(stmt)
}

sqlite3_finalize :: proc(pStmt: sqlite3_stmt, loc := #caller_location) -> c.int {
	call: SQLite_Call
	sqlite_call_enter(&call)
	pin: ^Read_Slot
	if pStmt != nil {
		db := sqlite3_db_handle(pStmt)
		scope_pin := repository_scope.pin
		if scope_pin != nil && scope_pin.db == db {
			// sqlite3_finalize consumes the statement even when it returns an error.
			for stmt, i in scope_pin.scope_statements {
				if stmt == pStmt {
					unordered_remove(&scope_pin.scope_statements, i)
					break
				}
			}
		} else {
			pin = sqlite_pool_statement_pin(db)
		}
	}
	defer if pin != nil do sqlite_pool_put(pin)
	if pStmt != nil && dbt.enabled() do return sqlite_route_result(&call, telemetry_finalize(pStmt, loc), loc)
	return sqlite_route_result(&call, sqlite3_finalize_raw(pStmt), loc)
}

@(private)
sqlite_pool_finalize_scope_leaks :: proc(slot: ^Read_Slot) {
	// The scope still owns the slot. Do not mutate the list during traversal
	// via the normal finalize wrapper.
	for stmt in slot.scope_statements {
		// Log the original SQL, never the values bound to its parameters.
		log.errorf("SQLite reader scope leaked a statement: %q", string(sqlite3_sql(stmt)))
		_ = sqlite3_finalize_raw(stmt)
	}
	clear(&slot.scope_statements)
}

sqlite3_reset :: proc(stmt: sqlite3_stmt, loc := #caller_location) -> c.int {
	call: SQLite_Call
	sqlite_call_enter(&call)
	return sqlite_route_result(&call, sqlite3_reset_raw(stmt), loc)
}

@(private)
sqlite_main_snapshot_mutex_enter :: proc(db: sqlite3) -> rawptr {
	assert(repository_scope.locked)
	mu := sqlite3_db_mutex(db)
	if mu != nil do sqlite3_mutex_enter_raw(mu)
	return mu
}

sqlite3_mutex_enter :: proc(mutex: rawptr, loc := #caller_location) {
	// Explicit repository locks are acquired only after the transaction gate.
	// Internal telemetry locks go straight to the raw binding.
	if repository_scope.depth > 0 do _ = repository_scope_write(loc)
	sqlite3_mutex_enter_raw(mutex)
}

@(thread_local, private)
sqlite_expect_stale_escalation: bool
@(thread_local, private)
sqlite_escalation_test_site: runtime.Source_Code_Location

@(private)
SQLite_Call :: struct {
	previous: ^SQLite_Call,
	publishing: ^Read_Pool,
}

@(thread_local, private)
sqlite_current_call: ^SQLite_Call

@(private)
sqlite_call_enter :: #force_inline proc(call: ^SQLite_Call) {
	call.previous = sqlite_current_call
	sqlite_current_call = call
}

@(private)
sqlite_route_result :: proc(call: ^SQLite_Call, rc: c.int, loc: runtime.Source_Code_Location) -> c.int {
	sqlite_current_call = call.previous
	if pool := call.publishing; pool != nil do sync.atomic_sub(&pool.publishing, 1)
	if !repository_scope.commit_veto do return rc
	repository_scope.commit_veto = false
	sqlite_escalation_observe(loc, true)
	return SQLITE_BUSY_SNAPSHOT
}

@(private)
sqlite_escalation_observe :: proc(loc: runtime.Source_Code_Location, stale: bool) {
	when ODIN_TEST {
		sqlite_escalation_test_site = loc
	}
	site := fmt.tprintf("%s:%d", file_basename(loc.file_path), loc.line)
	metrics.counter_inc(metrics.with(sqlite_metrics.escalation, site, "stale" if stale else "ok"))
	if stale {
		fmt.eprintfln("SQLite refused stale read-to-write scope at %s", site)
		when ODIN_TEST {
			assert(sqlite_expect_stale_escalation, "mark the read-then-write repository scope .Write")
		}
	}
}

// sqlite_metrics_record never touches context.allocator: the metrics package
// uses its own registry allocator for series creation and atomics otherwise.
@(private = "file")
sqlite_metrics_record :: proc(sql: cstring, rc: c.int, elapsed: time.Duration) {
	m := &sqlite_metrics
	if m.query_duration == nil && m.busy_total == nil do return
	metrics.observe_duration(metrics.with(m.query_duration, sqlite_op_from_sql(sql)), elapsed)
	code := rc & 0xff // primary result code (extended codes keep it in the low byte)
	if code == SQLITE_BUSY || code == SQLITE_LOCKED do metrics.counter_inc(m.busy_total)
}

@(private)
SQLite_SQL_Word :: struct {
	buf: [12]u8,
	len: int,
}

@(private)
sqlite_sql_word :: proc "contextless" (sql: cstring, cursor: ^int, limit: int) -> (word: SQLite_SQL_Word) {
	if sql == nil do return
	p := ([^]u8)(sql)
	at :: #force_inline proc "contextless" (ptr: [^]u8, i, end: int) -> u8 {
		return ptr[i] if i < end else 0
	}
	i := cursor^
	for i < limit {
		ch := at(p, i, limit)
		switch ch {
		case 0: return
		case ' ', '\t', '\n', '\r', '\f', ';':
			i += 1
			continue
		case 0xef:
			if at(p, i+1, limit) == 0xbb && at(p, i+2, limit) == 0xbf {
				i += 3
				continue
			}
		case '-':
			if at(p, i+1, limit) == '-' {
				i += 2
				for at(p, i, limit) != 0 && at(p, i, limit) != '\n' do i += 1
				continue
			}
		case '/':
			if at(p, i+1, limit) == '*' {
				i += 2
				for at(p, i, limit) != 0 && !(at(p, i, limit) == '*' && at(p, i+1, limit) == '/') do i += 1
				if at(p, i, limit) != 0 do i += 2
				continue
			}
		}
		break
	}
	for word.len < len(word.buf) {
		ch := at(p, i, limit)
		if ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
		if ch < 'a' || ch > 'z' do break
		word.buf[word.len] = ch
		word.len += 1
		i += 1
	}
	cursor^ = i
	return
}

// Bounded classification for a metrics label, never a routing decision.
sqlite_op_from_sql :: proc "contextless" (sql: cstring, bytes: c.int = -1) -> string {
	limit := 4096 if bytes < 0 else min(4096, int(bytes))
	cursor := 0
	word := sqlite_sql_word(sql, &cursor, limit)
	buf, n := word.buf, word.len
	switch string(buf[:n]) {
	case "select", "insert", "update", "delete", "begin", "commit", "rollback", "pragma", "create":
		return sqlite_op_intern(buf[:n])
	case "with", "values":
		return "select"
	case "replace":
		return "insert"
	case "end":
		return "commit"
	}
	return "other"
}

// sqlite_op_intern maps a matched keyword back to a static string so the label
// value never points into the caller's stack buffer.
@(private = "file")
sqlite_op_intern :: proc "contextless" (kw: []u8) -> string {
	switch string(kw) {
	case "select":   return "select"
	case "insert":   return "insert"
	case "update":   return "update"
	case "delete":   return "delete"
	case "begin":    return "begin"
	case "commit":   return "commit"
	case "rollback": return "rollback"
	case "pragma":   return "pragma"
	case "create":   return "create"
	}
	return "other"
}

// ---------------------------------------------------------------------------
// Database file size collector.

// sqlite_metrics_track_path remembers the file behind an opened connection.
// Reference counted: the hub opens the same file twice (main + billing).
sqlite_metrics_track_path :: proc(path: string) {
	if path == "" || path == ":memory:" do return
	sync.lock(&tracked_path_mu)
	defer sync.unlock(&tracked_path_mu)
	if tracked_path == "" {
		tracked_path = strings.clone(path, runtime.heap_allocator())
		tracked_path_refs = 1
		return
	}
	if tracked_path == path do tracked_path_refs += 1
}

sqlite_metrics_untrack_path :: proc(path: string) {
	sync.lock(&tracked_path_mu)
	defer sync.unlock(&tracked_path_mu)
	if tracked_path == "" || tracked_path != path do return
	tracked_path_refs -= 1
	if tracked_path_refs <= 0 {
		delete(tracked_path, runtime.heap_allocator())
		tracked_path = ""
		tracked_path_refs = 0
	}
}

// sqlite_metrics_set_db_path overrides the tracked file explicitly (the app
// may call it with config.database_path; tests use it to pin a known file).
// An empty path clears tracking.
sqlite_metrics_set_db_path :: proc(path: string) {
	sync.lock(&tracked_path_mu)
	defer sync.unlock(&tracked_path_mu)
	if tracked_path != "" do delete(tracked_path, runtime.heap_allocator())
	tracked_path = ""
	tracked_path_refs = 0
	if path == "" do return
	tracked_path = strings.clone(path, runtime.heap_allocator())
	tracked_path_refs = 1
}

// sqlite_metrics_tracked_path copies the tracked path into `buf` (for the
// collector and tests). Returns "" when nothing is tracked or it does not fit.
sqlite_metrics_tracked_path :: proc(buf: []u8) -> string {
	sync.lock(&tracked_path_mu)
	defer sync.unlock(&tracked_path_mu)
	if tracked_path == "" || len(tracked_path) > len(buf) do return ""
	copy(buf, tracked_path)
	return string(buf[:len(tracked_path)])
}

@(private = "file")
sqlite_size_collect :: proc(ctx: rawptr, e: ^metrics.Exposition) {
	path_buf: [4096]u8
	path := sqlite_metrics_tracked_path(path_buf[:4096 - len("-wal")])
	if path == "" do return
	if size, ok := sqlite_file_size(path); ok {
		metrics.expo_header(e, "heimdall_sqlite_db_bytes", "Size of the hub SQLite database file.", .Gauge)
		metrics.expo_sample_i64(e, "heimdall_sqlite_db_bytes", nil, nil, size)
	}
	// Append "-wal" in place; the buffer was sized to leave room for it.
	n := len(path)
	copy(path_buf[n:], "-wal")
	wal_size, wal_ok := sqlite_file_size(string(path_buf[:n + 4]))
	if !wal_ok do wal_size = 0 // no WAL file = nothing pending; still expose 0
	metrics.expo_header(e, "heimdall_sqlite_wal_bytes", "Size of the hub SQLite write-ahead log (0 when absent).", .Gauge)
	metrics.expo_sample_i64(e, "heimdall_sqlite_wal_bytes", nil, nil, wal_size)
}

