package main

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Recall citations (REQ-CITE-1, REQ-CITE-6): which recall items were shown to
// an agent for a message or task, and which of them the agent later cited.
//
// Rows hold opaque ids only, never titles, queries or other prose, so they are
// kept in their own on-disk file. The search index is an in-memory database
// rebuilt from the Hub, and this history must outlive those rebuilds and vault
// locks. Hot paths only enqueue; one short-lived writer thread drains the queue
// in a single transaction and never runs on a request thread.

RECALL_CITATIONS_FILENAME :: "recall-citations.db"
RECALL_CITATIONS_RETENTION :: 90 * 24 * time.Hour
RECALL_CITATIONS_PRUNE_EVERY :: 24 * time.Hour
RECALL_CITATIONS_QUEUE_MAX :: 1024
RECALL_CITATIONS_ID_MAX :: 128

RECALL_CITATIONS_SCHEMA :: `
PRAGMA journal_mode=WAL;
PRAGMA synchronous=NORMAL;
PRAGMA busy_timeout=2000;
CREATE TABLE IF NOT EXISTS recall_citations (
  seq INTEGER PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('shown','cited')),
  self_found INTEGER NOT NULL DEFAULT 0,
  surface TEXT NOT NULL CHECK (surface IN ('message','task')),
  subject_id TEXT NOT NULL,
  conversation_id TEXT NOT NULL DEFAULT '',
  task_id TEXT NOT NULL DEFAULT '',
  instance_id TEXT NOT NULL DEFAULT '',
  item_id TEXT NOT NULL,
  UNIQUE (subject_id, kind, item_id)
);
CREATE INDEX IF NOT EXISTS recall_citations_conversation ON recall_citations(conversation_id, seq) WHERE conversation_id <> '';
CREATE INDEX IF NOT EXISTS recall_citations_task ON recall_citations(task_id, seq) WHERE task_id <> '';
CREATE INDEX IF NOT EXISTS recall_citations_shown ON recall_citations(instance_id, item_id, seq) WHERE kind = 'shown';
CREATE INDEX IF NOT EXISTS recall_citations_age ON recall_citations(at_ms);
`

Recall_Citation_Kind :: enum u8 {Shown, Cited}
Recall_Citation_Surface :: enum u8 {Message, Task}

RECALL_CITATION_KIND_NAMES :: [Recall_Citation_Kind]string{.Shown = "shown", .Cited = "cited"}
RECALL_CITATION_SURFACE_NAMES :: [Recall_Citation_Surface]string{.Message = "message", .Task = "task"}

Recall_Citation :: struct {
	seq: i64, // assigned by the store; ignored on write
	at_ms: i64,
	kind: Recall_Citation_Kind,
	self_found: bool,
	surface: Recall_Citation_Surface,
	subject_id, conversation_id, task_id, instance_id, item_id: string,
}

Recall_Citation_Store :: struct {db: Task_Chain_Search_SQLite}

// Ids are opaque tokens. Anything else (spaces, quotes, prose) is refused, so
// the file can never become a store of user text.
recall_citation_id_valid :: proc(id: string, required: bool) -> bool {
	if id == "" do return !required
	if len(id) > RECALL_CITATIONS_ID_MAX do return false
	for b in transmute([]byte)id {
		ok := b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || b == '_' || b == '-' || b == ':'
		if !ok do return false
	}
	return true
}

recall_citation_valid :: proc(row: Recall_Citation) -> bool {
	if row.at_ms <= 0 do return false
	if !recall_citation_id_valid(row.subject_id, true) || !recall_citation_id_valid(row.item_id, true) ||
	   !recall_citation_id_valid(row.conversation_id, false) || !recall_citation_id_valid(row.task_id, false) ||
	   !recall_citation_id_valid(row.instance_id, false) {
		return false
	}
	if row.kind == .Shown && row.self_found do return false
	return true
}

recall_citations_path :: proc(allocator := context.allocator) -> string {
	root := bridge_shell_data_dir()
	defer delete(root)
	return strings.concatenate({root, "/", RECALL_CITATIONS_FILENAME}, allocator)
}

recall_citations_open :: proc(path: string) -> (Recall_Citation_Store, bool) {
	store: Recall_Citation_Store
	name := strings.clone_to_cstring(path, context.temp_allocator)
	if sqlite3_open(name, &store.db) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_exec(store.db, RECALL_CITATIONS_SCHEMA, nil, nil, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		recall_citations_close(&store)
		return {}, false
	}
	return store, true
}

recall_citations_close :: proc(store: ^Recall_Citation_Store) {
	if store.db != nil do _ = sqlite3_close(store.db)
	store.db = nil
}

// Writes every valid row in one transaction. A repeated (subject, kind, item)
// keeps its first row, so replays and lease refreshes cannot add duplicates.
recall_citations_write :: proc(store: Recall_Citation_Store, rows: []Recall_Citation) -> (written: int, ok: bool) {
	if store.db == nil do return 0, false
	if len(rows) == 0 do return 0, true
	if sqlite3_exec(store.db, "BEGIN IMMEDIATE", nil, nil, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return 0, false
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(store.db, `INSERT OR IGNORE INTO recall_citations
	(at_ms,kind,self_found,surface,subject_id,conversation_id,task_id,instance_id,item_id)
	VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)`, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		_ = sqlite3_exec(store.db, "ROLLBACK", nil, nil, nil)
		return 0, false
	}
	kinds := RECALL_CITATION_KIND_NAMES
	surfaces := RECALL_CITATION_SURFACE_NAMES
	for row in rows {
		if !recall_citation_valid(row) do continue
		_ = sqlite3_reset(stmt)
		bound := sqlite3_bind_int64(stmt, 1, row.at_ms) == TASK_CHAIN_SEARCH_SQLITE_OK &&
			task_chain_search_bind_text(stmt, 2, kinds[row.kind]) &&
			sqlite3_bind_int(stmt, 3, c.int(row.self_found)) == TASK_CHAIN_SEARCH_SQLITE_OK &&
			task_chain_search_bind_text(stmt, 4, surfaces[row.surface]) &&
			task_chain_search_bind_text(stmt, 5, row.subject_id) &&
			task_chain_search_bind_text(stmt, 6, row.conversation_id) &&
			task_chain_search_bind_text(stmt, 7, row.task_id) &&
			task_chain_search_bind_text(stmt, 8, row.instance_id) &&
			task_chain_search_bind_text(stmt, 9, row.item_id)
		if !bound || sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_DONE {
			_ = sqlite3_finalize(stmt)
			_ = sqlite3_exec(store.db, "ROLLBACK", nil, nil, nil)
			return 0, false
		}
		written += 1
	}
	_ = sqlite3_finalize(stmt)
	if sqlite3_exec(store.db, "COMMIT", nil, nil, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		_ = sqlite3_exec(store.db, "ROLLBACK", nil, nil, nil)
		return 0, false
	}
	return written, true
}

recall_citations_prune :: proc(store: Recall_Citation_Store, cutoff_ms: i64) -> bool {
	if store.db == nil do return false
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(store.db, "DELETE FROM recall_citations WHERE at_ms < ?1", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	return sqlite3_bind_int64(stmt, 1, cutoff_ms) == TASK_CHAIN_SEARCH_SQLITE_OK &&
		sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_DONE
}

// Rows for one conversation or one task after a seq cursor, oldest first.
// Exactly one of conversation_id and task_id is used; the strings in the
// result are allocated with allocator.
recall_citations_read :: proc(store: Recall_Citation_Store, conversation_id, task_id: string, after: i64, limit: int,
	allocator := context.allocator) -> (rows: [dynamic]Recall_Citation, ok: bool) {
	rows = make([dynamic]Recall_Citation, allocator)
	if store.db == nil || limit <= 0 || (conversation_id == "") == (task_id == "") do return rows, false
	sql: cstring = `SELECT seq,at_ms,kind,self_found,surface,subject_id,conversation_id,task_id,instance_id,item_id
	FROM recall_citations WHERE conversation_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3`
	key := conversation_id
	if task_id != "" {
		sql = `SELECT seq,at_ms,kind,self_found,surface,subject_id,conversation_id,task_id,instance_id,item_id
	FROM recall_citations WHERE task_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3`
		key = task_id
	}
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(store.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return rows, false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, key) ||
	   sqlite3_bind_int64(stmt, 2, after) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 3, i64(limit)) != TASK_CHAIN_SEARCH_SQLITE_OK {
		return rows, false
	}
	for {
		rc := sqlite3_step(stmt)
		if rc == TASK_CHAIN_SEARCH_SQLITE_DONE do break
		if rc != TASK_CHAIN_SEARCH_SQLITE_ROW do return rows, false
		row := Recall_Citation{
			seq = sqlite3_column_int64(stmt, 0),
			at_ms = sqlite3_column_int64(stmt, 1),
			kind = recall_citations_column(stmt, 2) == "cited" ? .Cited : .Shown,
			self_found = sqlite3_column_int64(stmt, 3) != 0,
			surface = recall_citations_column(stmt, 4) == "task" ? .Task : .Message,
			subject_id = strings.clone(recall_citations_column(stmt, 5), allocator),
			conversation_id = strings.clone(recall_citations_column(stmt, 6), allocator),
			task_id = strings.clone(recall_citations_column(stmt, 7), allocator),
			instance_id = strings.clone(recall_citations_column(stmt, 8), allocator),
			item_id = strings.clone(recall_citations_column(stmt, 9), allocator),
		}
		append(&rows, row)
	}
	return rows, true
}

// Borrowed view of a text column, valid until the next step or finalize.
@(private = "file")
recall_citations_column :: proc(stmt: Task_Chain_Search_Stmt, column: int) -> string {
	value := sqlite3_column_text(stmt, c.int(column))
	if value == nil do return ""
	n := int(sqlite3_column_bytes(stmt, c.int(column)))
	if n <= 0 do return ""
	return string(([^]byte)(rawptr(value))[:n])
}

recall_citations_rows_delete :: proc(rows: []Recall_Citation, allocator := context.allocator) {
	for row in rows {
		delete(row.subject_id, allocator)
		delete(row.conversation_id, allocator)
		delete(row.task_id, allocator)
		delete(row.instance_id, allocator)
		delete(row.item_id, allocator)
	}
}

// ---------------------------------------------------------------------------
// Queue and writer. Enqueue never blocks: it uses try_lock and drops the row
// (counted) rather than wait. A writer thread is started only when none is
// running, and drains everything queued in one transaction per pass.

Recall_Citation_Queue :: struct {
	mu: sync.Mutex,
	path: string, // empty: the bridge data dir file
	rows: [dynamic]Recall_Citation,
	writing: bool,
	dropped: u64,
	last_prune_ms: i64,
	run_inline: bool, // tests: drain on the calling thread instead of a new one
}

bridge_recall_citation_queue: Recall_Citation_Queue

recall_citation_enqueue :: proc(row: Recall_Citation, queue: ^Recall_Citation_Queue = nil) -> bool {
	q := queue if queue != nil else &bridge_recall_citation_queue
	if !recall_citation_valid(row) do return false
	if !sync.mutex_try_lock(&q.mu) {
		sync.atomic_add_explicit(&q.dropped, 1, .Relaxed)
		return false
	}
	if len(q.rows) >= RECALL_CITATIONS_QUEUE_MAX {
		sync.mutex_unlock(&q.mu)
		sync.atomic_add_explicit(&q.dropped, 1, .Relaxed)
		return false
	}
	heap := runtime.heap_allocator()
	if q.rows.allocator.procedure == nil do q.rows = make([dynamic]Recall_Citation, heap)
	owned := row
	owned.seq = 0
	owned.subject_id = strings.clone(row.subject_id, heap)
	owned.conversation_id = strings.clone(row.conversation_id, heap)
	owned.task_id = strings.clone(row.task_id, heap)
	owned.instance_id = strings.clone(row.instance_id, heap)
	owned.item_id = strings.clone(row.item_id, heap)
	append(&q.rows, owned)
	start := !q.writing
	if start do q.writing = true
	inline := q.run_inline
	sync.mutex_unlock(&q.mu)
	if !start do return true
	if inline {
		recall_citation_writer(q)
		return true
	}
	if thread.create_and_start_with_poly_data(q, recall_citation_writer, self_cleanup = true) == nil {
		// No thread: leave the rows queued for the next enqueue to retry.
		sync.mutex_lock(&q.mu)
		q.writing = false
		sync.mutex_unlock(&q.mu)
	}
	return true
}

recall_citation_writer :: proc(q: ^Recall_Citation_Queue) {
	heap := runtime.heap_allocator()
	path := q.path if q.path != "" else recall_citations_path(context.temp_allocator)
	store, opened := recall_citations_open(path)
	defer recall_citations_close(&store)
	for {
		sync.mutex_lock(&q.mu)
		batch := q.rows
		q.rows = make([dynamic]Recall_Citation, heap)
		if len(batch) == 0 || !opened {
			// Unopenable file: drop what is queued rather than grow without bound.
			if !opened do sync.atomic_add_explicit(&q.dropped, u64(len(batch)), .Relaxed)
			q.writing = false
			sync.mutex_unlock(&q.mu)
			recall_citations_rows_delete(batch[:], heap)
			delete(batch)
			return
		}
		sync.mutex_unlock(&q.mu)
		if _, ok := recall_citations_write(store, batch[:]); !ok {
			sync.atomic_add_explicit(&q.dropped, u64(len(batch)), .Relaxed)
		}
		recall_citations_rows_delete(batch[:], heap)
		delete(batch)
		now_ms := time.to_unix_nanoseconds(time.now()) / i64(time.Millisecond)
		if now_ms - sync.atomic_load(&q.last_prune_ms) >= i64(RECALL_CITATIONS_PRUNE_EVERY / time.Millisecond) {
			if recall_citations_prune(store, now_ms - i64(RECALL_CITATIONS_RETENTION / time.Millisecond)) {
				sync.atomic_store(&q.last_prune_ms, now_ms)
			}
		}
	}
}
