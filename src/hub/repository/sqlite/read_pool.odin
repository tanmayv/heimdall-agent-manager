package sqlite

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import metrics "odin_test:lib/metrics"

SQLITE_READ_POOL_DEFAULT :: 4
SQLITE_READ_POOL_MAX :: 16
SQLITE_WAL_CAP :: 64 * 1024 * 1024
SQLITE_POOL_WAIT :: 2 * time.Millisecond

@(private)
Read_Pin :: enum { Free, Scope, Statement }
@(private)
Read_Slot :: struct {
	db: sqlite3,
	pool: ^Read_Pool,
	pin: Read_Pin,
	// Only Hub statements on a .Scope pin. SQLite's own virtual table
	// statements can remain cached across users of this connection.
	scope_statements: [dynamic]sqlite3_stmt,
}

Read_Pool :: struct {
	main: ^Conn,
	slots: [SQLITE_READ_POOL_MAX]Read_Slot,
	count: int,
	available: sync.Cond,
	mu: sync.Mutex,
	generation: u64,
	publishing: int,
	test_commit_entered, test_commit_release: ^sync.Sema,
	checkpoint_db: sqlite3,
	wal_path: string,
	worker: ^thread.Thread,
	stop: sync.Sema,
	next: ^Read_Pool,
}

@(private)
sqlite_pools_mu: sync.Mutex
@(private)
sqlite_pools: ^Read_Pool

@(private)
sqlite_pool_any :: proc() -> bool {
	sync.lock(&sqlite_pools_mu)
	defer sync.unlock(&sqlite_pools_mu)
	return sqlite_pools != nil
}

@(private)
sqlite_pool_for_path :: proc(path: string) -> ^Read_Pool {
	sync.lock(&sqlite_pools_mu)
	defer sync.unlock(&sqlite_pools_mu)
	for p := sqlite_pools; p != nil; p = p.next {
		if p.main.path == path do return p
	}
	return nil
}

@(private)
sqlite_pool_for_main :: proc(db: sqlite3) -> ^Read_Pool {
	sync.lock(&sqlite_pools_mu)
	defer sync.unlock(&sqlite_pools_mu)
	for p := sqlite_pools; p != nil; p = p.next {
		if p.main.db == db do return p
	}
	return nil
}

@(private)
sqlite_pool_statement_pin :: proc(db: sqlite3) -> ^Read_Slot {
	sync.lock(&sqlite_pools_mu)
	defer sync.unlock(&sqlite_pools_mu)
	for p := sqlite_pools; p != nil; p = p.next {
		for &slot in p.slots[:p.count] {
			// This statement's own pin has not been released yet.
			if slot.db == db && slot.pin == .Statement do return &slot
		}
	}
	return nil
}

@(private)
sqlite_pool_take :: proc(p: ^Read_Pool, pin: Read_Pin) -> ^Read_Slot {
	start := time.tick_now()
	defer metrics.observe_duration(sqlite_metrics.pool_wait, time.tick_since(start))
	sync.lock(&p.mu)
	defer sync.unlock(&p.mu)
	for {
		for &slot in p.slots[:p.count] {
			if slot.pin == .Free {
				slot.pin = pin
				return &slot
			}
		}
		left := SQLITE_POOL_WAIT - time.tick_since(start)
		if left <= 0 || !sync.cond_wait_with_timeout(&p.available, &p.mu, left) do return nil
	}
}

@(private)
sqlite_pool_put :: proc(slot: ^Read_Slot) {
	sync.lock(&slot.pool.mu)
	slot.pin = .Free
	sync.cond_signal(&slot.pool.available)
	sync.unlock(&slot.pool.mu)
}

// The commit hook runs under SQLite's write lock, but before the WAL commit
// becomes visible. Keep a publication window open until the enclosing C
// call returns. A reader pinning inside that window cannot later escalate.
@(private)
sqlite_configure_wal_writer :: proc(conn: ^Conn, p: ^Read_Pool) -> bool {
	if !exec(conn, "PRAGMA wal_autocheckpoint=0; PRAGMA journal_size_limit=67108864;") do return false
	sqlite3_commit_hook(conn.db, proc "c" (data: rawptr) -> c.int {
		pool := (^Read_Pool)(data)
		s := &repository_scope
		owns_snapshot := s.write && s.read_pool == pool
		if owns_snapshot {
			// Dedicated and unguarded writers can commit past tx_gate. Check
			// again here, while SQLite holds the WAL writer lock.
			if s.stale || sync.atomic_load(&pool.generation) != s.generation {
				s.stale = true
				s.commit_veto = true
				return 1
			}
		}
		call := sqlite_current_call
		if call == nil do return 1 // fail closed if a new commit-capable raw call bypasses the C-call boundary
		if call.publishing == nil {
			call.publishing = pool
			sync.atomic_add(&pool.publishing, 1)
		}
		generation := sync.atomic_add(&pool.generation, 1) + 1
		if owns_snapshot do s.generation = generation
		when ODIN_TEST {
			if pool.test_commit_entered != nil {
				sync.sema_post(pool.test_commit_entered)
				sync.sema_wait(pool.test_commit_release)
			}
		}
		return 0
	}, p)
	conn.managed_wal = true
	return true
}

@(private)
sqlite_detach_wal_writer :: proc(conn: ^Conn) {
	if !conn.managed_wal do return
	sqlite3_commit_hook(conn.db, nil, nil)
	conn.managed_wal = false
}

sqlite_read_pool_open :: proc(p: ^Read_Pool, main: ^Conn, count := SQLITE_READ_POOL_DEFAULT) -> bool {
	if main.path == ":memory:" do return true
	if count < 1 || count > SQLITE_READ_POOL_MAX do return false
	p.main = main
	p.count = count
	ok := false
	defer if !ok do sqlite_read_pool_close(p)
	path := strings.clone_to_cstring(main.path, context.temp_allocator)
	for &slot in p.slots[:count] {
		slot.pool = p
		// SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX.
		if sqlite_open_pool_handle(path, &slot.db, true) != SQLITE_OK do return false
		if sqlite3_exec(slot.db, "PRAGMA query_only=ON; PRAGMA busy_timeout=5000;", nil, nil, nil) != SQLITE_OK do return false
	}
	// Checkpointing needs a writable handle, but must never wait for a writer.
	if sqlite_open_pool_handle(path, &p.checkpoint_db, false) != SQLITE_OK do return false
	// SQLite may report -1 page counts before this handle has accessed main.
	if sqlite3_exec(p.checkpoint_db, "SELECT name FROM main.sqlite_schema LIMIT 1;", nil, nil, nil) != SQLITE_OK do return false
	p.wal_path = strings.concatenate({main.path, "-wal"})
	if !sqlite_configure_wal_writer(main, p) do return false
	sync.lock(&sqlite_pools_mu)
	p.next = sqlite_pools
	sqlite_pools = p
	sync.unlock(&sqlite_pools_mu)
	ok = true
	return true
}

sqlite_read_pool_start :: proc(p: ^Read_Pool) -> bool {
	if p.checkpoint_db == nil do return true
	context.allocator = runtime.heap_allocator()
	p.worker = thread.create_and_start_with_poly_data(p, proc(pool: ^Read_Pool) {
		for !sync.sema_wait_with_timeout(&pool.stop, 2 * time.Second) {
			sqlite_checkpoint_tick(pool)
		}
	})
	return p.worker != nil
}

@(private)
sqlite_checkpoint_tick :: proc(p: ^Read_Pool, cap := i64(SQLITE_WAL_CAP)) {
	pages, done: c.int
	start := time.tick_now()
	rc := sqlite3_wal_checkpoint_v2(p.checkpoint_db, "main", 0, &pages, &done) // PASSIVE
	metrics.observe_duration(sqlite_metrics.checkpoint_duration, time.tick_since(start))
	if rc != SQLITE_OK || done < 0 do return
	metrics.counter_add(sqlite_metrics.checkpoint_pages, u64(done))
	if pages != done do return
	if size, found := sqlite_file_size(p.wal_path); found && size > cap {
		// Best effort: no busy handler, so a concurrent transaction wins.
		start = time.tick_now()
		_ = sqlite3_wal_checkpoint_v2(p.checkpoint_db, "main", 3, nil, nil) // TRUNCATE
		metrics.observe_duration(sqlite_metrics.checkpoint_duration, time.tick_since(start))
	}
}

// Call after producers stop and dedicated writers are closed.
sqlite_read_pool_close :: proc(p: ^Read_Pool) {
	if p.main == nil do return
	if p.worker != nil {
		sync.sema_post(&p.stop)
		thread.join(p.worker)
		thread.destroy(p.worker)
		p.worker = nil
	}
	sync.lock(&sqlite_pools_mu)
	for it := &sqlite_pools; it^ != nil; it = &it^.next {
		if it^ == p {
			it^ = p.next
			break
		}
	}
	sync.unlock(&sqlite_pools_mu)
	sqlite_detach_wal_writer(p.main)
	for &slot in p.slots[:p.count] {
		assert(slot.pin == .Free)
		if slot.db != nil do sqlite3_close(slot.db)
		delete(slot.scope_statements)
	}
	if p.checkpoint_db != nil do sqlite3_close(p.checkpoint_db)
	delete(p.wal_path)
	p^ = {}
}
