package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import jsonx "odin_test:lib/jsonx"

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
	// Cited rows only: resolve subject and item from the latest row shown to
	// instance_id when written (REQ-CITE-3). subject_id is then the fallback
	// used when nothing was shown; empty means drop unattributed rows.
	attribute: bool,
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
	if row.attribute && (row.kind != .Cited || row.instance_id == "" || row.self_found) do return false
	if !recall_citation_id_valid(row.subject_id, !row.attribute) || !recall_citation_id_valid(row.item_id, true) ||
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
	if bridge_sqlite_open(name, &store.db) != TASK_CHAIN_SEARCH_SQLITE_OK ||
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
	for input in rows {
		if !recall_citation_valid(input) do continue
		row := input
		if row.attribute {
			resolved, keep := recall_citations_attribute(store, row)
			if !keep do continue
			row = resolved
		}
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

// The latest item shown to the same instance that the cited id names: the
// same id, a part of it (cited task_A, shown task_A:1:decision:2) or its base
// (cited ktop_X:section:3, shown ktop_X). Unmatched memory and topic ids are
// kept as self-found, since agents only learn those from recall or memory;
// unmatched task and message ids are mostly an agent's own work and dropped.
// Rows of the same batch are visible here: the write runs in one transaction.
recall_citations_attribute :: proc(store: Recall_Citation_Store, row: Recall_Citation) -> (Recall_Citation, bool) {
	out := row
	out.attribute = false
	base := row.item_id
	if at := strings.index_byte(base, ':'); at > 0 do base = base[:at]
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(store.db, `SELECT subject_id,surface,conversation_id,task_id,item_id FROM recall_citations
	WHERE kind = 'shown' AND instance_id = ?1
	  AND (item_id = ?2 OR item_id = ?3 OR substr(item_id, 1, length(?2) + 1) = ?2 || ':')
	ORDER BY (item_id = ?2) DESC, seq DESC LIMIT 1`, -1, &stmt, nil) == TASK_CHAIN_SEARCH_SQLITE_OK {
		defer sqlite3_finalize(stmt)
		if task_chain_search_bind_text(stmt, 1, row.instance_id) && task_chain_search_bind_text(stmt, 2, row.item_id) &&
		   task_chain_search_bind_text(stmt, 3, base) && sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_ROW {
			out.subject_id = strings.clone(recall_citations_column(stmt, 0), context.temp_allocator)
			out.surface = recall_citations_column(stmt, 1) == "task" ? .Task : .Message
			out.conversation_id = strings.clone(recall_citations_column(stmt, 2), context.temp_allocator)
			out.task_id = strings.clone(recall_citations_column(stmt, 3), context.temp_allocator)
			out.item_id = strings.clone(recall_citations_column(stmt, 4), context.temp_allocator)
			return out, true
		}
	}
	if row.subject_id == "" || !(strings.has_prefix(row.item_id, "mem_") || strings.has_prefix(row.item_id, "ktop_")) do return {}, false
	out.self_found = true
	return out, true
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

// ---------------------------------------------------------------------------
// Capture points. Callers pass ids the bridge already holds; nothing here reads
// the disk. Hermetic tests call the row builders and the store directly.

RECALL_CITATION_PREFIXES :: [?]string{"task_", "mem_", "msg_", "ktop_"}

// Every recall item id in text: a known prefix at a token start, extended over
// id bytes and ':' (composite ids such as task_X:1:decision:2), whose base has
// the production id shape. Order is kept; duplicates are dropped.
recall_citation_tokens :: proc(text: string, out: ^[dynamic]string) {
	is_id :: proc(b: byte) -> bool {return b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' || b == '_' || b == '-'}
	prefixes := RECALL_CITATION_PREFIXES
	for i := 0; i < len(text); i += 1 {
		if i > 0 && (is_id(text[i-1]) || text[i-1] == ':') do continue
		prefix := ""
		for p in prefixes do if strings.has_prefix(text[i:], p) {prefix = p; break}
		if prefix == "" do continue
		end := i
		for end < len(text) && (is_id(text[end]) || text[end] == ':') do end += 1
		token := strings.trim_right(text[i:end], ":")
		i = end - 1
		base := token
		if at := strings.index_byte(base, ':'); at > 0 do base = base[:at]
		shaped := recall_delivery_typed_id(base, prefix) ||
			prefix == "msg_" && (recall_delivery_typed_id(base, "msg_", 64) || recall_delivery_typed_id(base, "msg_channel_", 64) || recall_delivery_typed_id(base, "msg_pctx_", 64))
		if !shaped || !recall_citation_id_valid(token, true) do continue
		dup := false
		for seen in out do if seen == token {dup = true; break}
		if !dup do append(out, strings.clone(token, context.temp_allocator))
	}
}

recall_citation_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / i64(time.Millisecond)
}

recall_citation_shown_rows :: proc(surface: Recall_Citation_Surface, subject, conversation, task, instance: string,
	ids: []string, at_ms: i64, allocator := context.temp_allocator) -> []Recall_Citation {
	rows := make([dynamic]Recall_Citation, allocator)
	for id in ids {
		if id == "" do continue
		append(&rows, Recall_Citation{at_ms = at_ms, kind = .Shown, surface = surface, subject_id = subject,
			conversation_id = conversation, task_id = task, instance_id = instance, item_id = id})
	}
	return rows[:]
}

// Fallback subject for ids the agent was never shown: the user message a chat
// reply answers, or the task a comment or lease write belongs to.
recall_citation_cited_rows :: proc(method, params, relay_body, instance: string, ids: []string, at_ms: i64,
	allocator := context.temp_allocator) -> []Recall_Citation {
	rows := make([dynamic]Recall_Citation, allocator)
	if instance == "" do return rows[:]
	surface := Recall_Citation_Surface.Task
	subject, task := "", ""
	switch method {
	case "agent.chat.send":
		surface = .Message
		subject = jsonx.extract_string(params, "reply_to", "", true, context.temp_allocator)
	case "agent.task.comment":
		task = jsonx.extract_string(params, "task_id", "", true, context.temp_allocator)
	case:
		data, _ := jsonx.extract_raw_object(relay_body, "data", true, context.temp_allocator)
		inner, has_inner := jsonx.extract_raw_object(data, "data", true, context.temp_allocator)
		if has_inner do data = inner
		task_obj, _ := jsonx.extract_raw_object(data, "task", true, context.temp_allocator)
		task = jsonx.extract_string(data, "task_id", jsonx.extract_string(task_obj, "task_id", "", true, context.temp_allocator), true, context.temp_allocator)
	}
	if surface == .Task do subject = task
	if !recall_citation_id_valid(subject, false) do subject, task = "", ""
	for id in ids {
		append(&rows, Recall_Citation{at_ms = at_ms, kind = .Cited, surface = surface, subject_id = subject,
			task_id = task, instance_id = instance, item_id = id, attribute = true})
	}
	return rows[:]
}

recall_citation_capture_shown :: proc(surface: Recall_Citation_Surface, subject, conversation, task, instance: string, ids: []string) {
	when ODIN_TEST do return
	for row in recall_citation_shown_rows(surface, subject, conversation, task, instance, ids, recall_citation_now_ms()) {
		_ = recall_citation_enqueue(row)
	}
}

recall_citation_capture_cited :: proc(method, params, relay_body, instance: string, ids: []string) {
	when ODIN_TEST do return
	for row in recall_citation_cited_rows(method, params, relay_body, instance, ids, recall_citation_now_ms()) {
		_ = recall_citation_enqueue(row)
	}
}

// ---------------------------------------------------------------------------
// Read path (REQ-CITE-4, REQ-CITE-4a). Served as op "recall_citations" inside
// the sealed task-chain search envelope, so the Hub relays it without reading
// ids or titles. Rows come from the citations file; titles come from the
// in-memory search index and are empty while it is locked or not loaded.

RECALL_CITATIONS_READ_MAX :: 200

Recall_Citations_Read_Request :: struct {
	conversation_id, task_id: string,
	after: i64,
	limit: int,
}

// What the read shows for one item: a title, and for a message the
// conversation that holds it so the UI can open it there.
Recall_Citation_Label :: struct {
	title, conversation_id: string,
}

// Longest message preview, in bytes; cut back to a rune boundary.
RECALL_CITATION_EXCERPT_MAX :: 280

// A one-line preview of a message body: quoted context dropped, whitespace
// collapsed, cut at a rune boundary with an ellipsis. Allocated in temp.
recall_citation_excerpt :: proc(body: string) -> string {
	text := strings.trim_space(recall_delivery_message_text(body))
	b := strings.builder_make(context.temp_allocator)
	space := false
	for r in text {
		if strings.is_space(r) {
			space = true
			continue
		}
		_, width := utf8.encode_rune(r)
		gap := 1 if space && strings.builder_len(b) > 0 else 0
		if strings.builder_len(b) + gap + width > RECALL_CITATION_EXCERPT_MAX {
			strings.write_string(&b, "…")
			break
		}
		if gap == 1 do strings.write_byte(&b, ' ')
		space = false
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

// A message has no title of its own: show the start of its body and name its
// conversation. Empty when the message is not indexed.
recall_citation_message_label :: proc(index: ^Task_Chain_Search_Index, item_id: string) -> Recall_Citation_Label {
	stmt: Task_Chain_Search_Stmt
	sql: cstring = "SELECT title, description, conversation_id FROM task_chain_search_docs WHERE kind = 'message' AND id = ?1 ORDER BY part LIMIT 1"
	if sqlite3_prepare_v2(index.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return {}
	defer _ = sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, item_id) || sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_ROW do return {}
	// The hub feed sends messages without a title; should one be indexed, it is
	// capped and collapsed the same way so a row never shows an unbounded line.
	title := recall_citations_column(stmt, 0)
	if title == "" do title = recall_citations_column(stmt, 1)
	return {
		title = recall_citation_excerpt(title),
		conversation_id = strings.clone(recall_citations_column(stmt, 2), context.temp_allocator),
	}
}

// Label for one item: a message's preview and conversation, else the exact
// indexed document's title, then its base id (a task for task_X:1:decision:2),
// then the topic header for a ktop_ base.
recall_citation_label :: proc(index: ^Task_Chain_Search_Index, item_id: string) -> Recall_Citation_Label {
	if index == nil || index.db == nil do return {}
	if strings.has_prefix(item_id, "msg_") do return recall_citation_message_label(index, item_id)
	return {title = recall_citation_title(index, item_id)}
}

// Title for one item: the exact indexed document, then its base id (a task for
// task_X:1:decision:2), then the topic header for a ktop_ base.
recall_citation_title :: proc(index: ^Task_Chain_Search_Index, item_id: string) -> string {
	if index == nil || index.db == nil do return ""
	base := item_id
	if at := strings.index_byte(base, ':'); at > 0 do base = base[:at]
	lookups := [?]cstring{
		"SELECT title FROM task_chain_search_docs WHERE id = ?1 AND title <> '' LIMIT 1",
		"SELECT title FROM task_chain_search_docs WHERE id = ?1 AND title <> '' LIMIT 1",
		"SELECT title FROM recall_topic_headers WHERE topic_id = ?1 AND title <> '' LIMIT 1",
	}
	keys := [?]string{item_id, base, base}
	for sql, i in lookups {
		if i == 1 && base == item_id do continue
		stmt: Task_Chain_Search_Stmt
		if sqlite3_prepare_v2(index.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do continue
		title := ""
		if task_chain_search_bind_text(stmt, 1, keys[i]) && sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_ROW {
			title = strings.clone(recall_citations_column(stmt, 0), context.temp_allocator)
		}
		_ = sqlite3_finalize(stmt)
		if title != "" do return title
	}
	return ""
}

// The plaintext response for one read, or an error code from the search
// RPC's vocabulary. store_path empty means the bridge data dir file; a
// missing file is simply no rows yet.
recall_citations_read_response :: proc(req: Recall_Citations_Read_Request, request_id, bridge_id: string,
	store_path := "", state_arg: ^Task_Chain_Search_State = nil) -> (response: string, code: string) {
	if (req.conversation_id == "") == (req.task_id == "") ||
	   !recall_citation_id_valid(req.conversation_id, false) || !recall_citation_id_valid(req.task_id, false) ||
	   req.after < 0 {
		return "", "invalid_envelope"
	}
	if req.limit < 1 || req.limit > RECALL_CITATIONS_READ_MAX do return "", "limit_exceeded"
	path := store_path if store_path != "" else recall_citations_path(context.temp_allocator)
	rows: [dynamic]Recall_Citation
	if store_path == ":memory:" || os.exists(path) {
		store, opened := recall_citations_open(path)
		if !opened do return "", "search_not_ready"
		defer recall_citations_close(&store)
		read_ok: bool
		rows, read_ok = recall_citations_read(store, req.conversation_id, req.task_id, req.after, req.limit, context.temp_allocator)
		if !read_ok do return "", "search_not_ready"
	}
	labels := make(map[string]Recall_Citation_Label, allocator = context.temp_allocator)
	state := state_arg if state_arg != nil else &bridge_task_chain_search_state
	titled := false
	if len(rows) > 0 {
		sync.rw_mutex_shared_lock(&state.mutex)
		if state.ready && !state.vault_locked {
			titled = true
			for row in rows do if row.item_id not_in labels do labels[row.item_id] = recall_citation_label(&state.index, row.item_id)
		}
		sync.rw_mutex_shared_unlock(&state.mutex)
	}
	kinds := RECALL_CITATION_KIND_NAMES
	surfaces := RECALL_CITATION_SURFACE_NAMES
	next := req.after
	b := strings.builder_make()
	strings.write_string(&b, `{"op":"recall_citations","request_id":"`); bridge_runtime_write_json_string(&b, request_id)
	strings.write_string(&b, `","bridge_id":"`); bridge_runtime_write_json_string(&b, bridge_id)
	strings.write_string(&b, `","titles_available":`); strings.write_string(&b, "true" if titled || len(rows) == 0 else "false")
	strings.write_string(&b, `,"rows":[`)
	for row, i in rows {
		if i > 0 do strings.write_byte(&b, ',')
		next = max(next, row.seq)
		fmt.sbprintf(&b, `{{"seq":%d,"at_ms":%d,"kind":"%s","self_found":%s,"surface":"%s","subject_id":"`,
			row.seq, row.at_ms, kinds[row.kind], "true" if row.self_found else "false", surfaces[row.surface])
		bridge_runtime_write_json_string(&b, row.subject_id)
		strings.write_string(&b, `","conversation_id":"`); bridge_runtime_write_json_string(&b, row.conversation_id)
		strings.write_string(&b, `","task_id":"`); bridge_runtime_write_json_string(&b, row.task_id)
		strings.write_string(&b, `","item_id":"`); bridge_runtime_write_json_string(&b, row.item_id)
		label := labels[row.item_id]
		strings.write_string(&b, `","title":"`); bridge_runtime_write_json_string(&b, label.title)
		strings.write_string(&b, `","item_conversation_id":"`); bridge_runtime_write_json_string(&b, label.conversation_id)
		strings.write_string(&b, `"}`)
	}
	fmt.sbprintf(&b, `],"next_after":%d,"has_more":%s}`, next, "true" if len(rows) == req.limit else "false")
	return strings.to_string(b), ""
}
