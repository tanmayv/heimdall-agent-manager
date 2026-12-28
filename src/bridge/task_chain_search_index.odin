package main

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"

// Task-chain search plaintext is deliberately confined to this in-memory SQLite
// database. The Hub remains a ciphertext source and relay; closing this handle on
// vault lock makes the searchable plaintext unreachable without leaving a file.
when ODIN_OS == .Windows {
	// Windows has no system SQLite; link the static sqlite3.lib built from the
	// official amalgamation (scripts/windows/build.ps1).
	foreign import task_chain_search_sqlite "system:sqlite3.lib"
} else {
	foreign import task_chain_search_sqlite "system:sqlite3"
}

Task_Chain_Search_SQLite :: distinct rawptr
Task_Chain_Search_Stmt :: distinct rawptr

TASK_CHAIN_SEARCH_SQLITE_OK :: 0
// SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE (what sqlite3_open uses) plus
// SQLITE_OPEN_FULLMUTEX.
TASK_CHAIN_SEARCH_SQLITE_OPEN_SERIALIZED :: c.int(0x00000002 | 0x00000004 | 0x00010000)
TASK_CHAIN_SEARCH_SQLITE_ROW :: 100
TASK_CHAIN_SEARCH_SQLITE_DONE :: 101
TASK_CHAIN_SEARCH_SQLITE_UTF8 :: 1
TASK_CHAIN_SEARCH_SQLITE_DETERMINISTIC :: 0x800
TASK_CHAIN_SEARCH_SQLITE_TRANSIENT :: rawptr(~uintptr(0))

@(default_calling_convention="c")
foreign task_chain_search_sqlite {
	sqlite3_open :: proc(filename: cstring, db: [^]Task_Chain_Search_SQLite) -> c.int ---
	// Serialized read-write opens (bridge_sqlite_open) and read-only opens of a
	// provider's own session log (acp_turn_outcome_antigravity.odin).
	sqlite3_open_v2 :: proc(filename: cstring, db: [^]Task_Chain_Search_SQLite, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_busy_timeout :: proc(db: Task_Chain_Search_SQLite, ms: c.int) -> c.int ---
	sqlite3_close :: proc(db: Task_Chain_Search_SQLite) -> c.int ---
	// NULL unless the connection has its own mutex (serialized mode).
	sqlite3_db_mutex :: proc(db: Task_Chain_Search_SQLite) -> rawptr ---
	sqlite3_exec :: proc(db: Task_Chain_Search_SQLite, sql: cstring, callback, arg: rawptr, errmsg: [^]cstring) -> c.int ---
	sqlite3_free :: proc(ptr: rawptr) ---
	sqlite3_prepare_v2 :: proc(db: Task_Chain_Search_SQLite, sql: cstring, bytes: c.int, stmt: [^]Task_Chain_Search_Stmt, tail: [^]cstring) -> c.int ---
	sqlite3_progress_handler :: proc(db: Task_Chain_Search_SQLite, instructions: c.int, callback: proc "c" (arg: rawptr) -> c.int, arg: rawptr) ---
	sqlite3_reset :: proc(stmt: Task_Chain_Search_Stmt) -> c.int ---
	sqlite3_finalize :: proc(stmt: Task_Chain_Search_Stmt) -> c.int ---
	sqlite3_step :: proc(stmt: Task_Chain_Search_Stmt) -> c.int ---
	sqlite3_bind_text :: proc(stmt: Task_Chain_Search_Stmt, index: c.int, value: cstring, bytes: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_blob :: proc(stmt: Task_Chain_Search_Stmt, index: c.int, value: rawptr, bytes: c.int, destructor: rawptr) -> c.int ---
	sqlite3_create_function_v2 :: proc(db: Task_Chain_Search_SQLite, name: cstring, argc, flags: c.int, user: rawptr, scalar: proc "c" (ctx: rawptr, argc: c.int, argv: [^]rawptr), step, final, destroy: rawptr) -> c.int ---
	sqlite3_value_blob :: proc(value: rawptr) -> [^]byte ---
	sqlite3_value_bytes :: proc(value: rawptr) -> c.int ---
	sqlite3_result_double :: proc(ctx: rawptr, value: c.double) ---
	sqlite3_bind_int :: proc(stmt: Task_Chain_Search_Stmt, index: c.int, value: c.int) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: Task_Chain_Search_Stmt, index: c.int, value: i64) -> c.int ---
	sqlite3_column_text :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> cstring ---
	sqlite3_column_bytes :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> c.int ---
	sqlite3_column_blob :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> rawptr ---
	sqlite3_column_type :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> i64 ---
	sqlite3_column_double :: proc(stmt: Task_Chain_Search_Stmt, column: c.int) -> c.double ---
}

Task_Chain_Search_Document :: struct {
	kind: string, // empty is the legacy task-chain document
	id: string,
	attempt_no: int,
	part: int, // zero except for individual handoff decisions/dead ends
	owner_user_id: string,
	task_id: string,
	agent_id: string,
	agent_ids_json: string,
	conversation_id, template_id: string,
	created_at: string,
	project_ids_json: string,
	chain_id: string,
	project_id: string,
	status, chain_status: string,
	source_revision: i64,
	digest_completion_id: i64, // transport metadata only, never stored in the local index
	event_id, related_event_id, scope_decision_id: i64,
	updated_at: string,
	title: string,
	description: string,
}

Task_Chain_Search_Hit :: struct {
	rowid: i64, // internal stable identity of one indexed document
	kind: string,
	id: string,
	task_id: string,
	chain_id: string,
	project_id: string,
	status: string,
	updated_at: string,
	title: string,
	description_snippet: string,
	conversation_id: string, // a message's conversation; empty for other kinds
	score: f64,
	attempt_no: int,
	event_id, related_event_id, scope_decision_id: i64,
}

Task_Chain_Search_Change :: struct {
	operation: string,
	document: Task_Chain_Search_Document,
	chain_id: string,
	revision: i64,
}

Task_Chain_Search_Index :: struct {
	db: Task_Chain_Search_SQLite,
	indexed_revision: i64,
	recall_revision: i64,
	recall_ready: bool, // some feed page has committed
	// A feed pass reached its last page (has_more=false) for this index. Reset
	// with the index (vault lock, keyring change); the refresh worker's first-pass
	// retry waits on it (RC1b).
	recall_pass_complete: bool,
	vector_fingerprint: string, // points at the compiled model registry
	vector_revision: i64,
	vector_pending: bool,
	vector_ready: bool, // has completed a full pass for the current fingerprint
	// When vector_pending last turned true; zero while nothing is pending.
	// Drives the 24 h idle_only override (embedding_idle.odin).
	vector_pending_since: time.Time,
}

recall_index_set_vector_pending :: proc(index: ^Task_Chain_Search_Index, pending: bool) {
	if pending && !index.vector_pending do index.vector_pending_since = time.now()
	if !pending do index.vector_pending_since = {}
	index.vector_pending = pending
}

Task_Chain_Search_State :: struct {
	mutex: sync.RW_Mutex,
	index: Task_Chain_Search_Index,
	ready: bool,
	stale: bool,
	vault_generation: i64,
	vault_locked: bool,
	message_recall_seen_mu: sync.Mutex,
	message_recall_seen: map[string]^Recall_Message_IDs, // conversation → rendered citation IDs
	message_recall_resets: Recall_Message_Resets, // fresh-session resets; under message_recall_seen_mu
}

bridge_task_chain_search_state: Task_Chain_Search_State

TASK_CHAIN_SEARCH_SCHEMA :: `
PRAGMA journal_mode=MEMORY;
PRAGMA synchronous=OFF;
PRAGMA temp_store=MEMORY;
PRAGMA secure_delete=ON;
CREATE TABLE task_chain_search_docs (
  rowid INTEGER PRIMARY KEY,
  kind TEXT NOT NULL,
  id TEXT NOT NULL,
  attempt_no INTEGER NOT NULL,
  part INTEGER NOT NULL,
  owner_user_id TEXT NOT NULL,
  chain_id TEXT NOT NULL,
  task_id TEXT NOT NULL,
  agent_id TEXT NOT NULL,
  agent_ids_json TEXT NOT NULL,
  conversation_id TEXT NOT NULL,
  template_id TEXT NOT NULL,
  created_at TEXT NOT NULL,
  project_ids_json TEXT NOT NULL,
  project_id TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL,
  chain_status TEXT NOT NULL,
  source_revision INTEGER NOT NULL,
  event_id INTEGER NOT NULL,
  related_event_id INTEGER NOT NULL,
  scope_decision_id INTEGER NOT NULL,
  updated_at TEXT NOT NULL,
  title TEXT NOT NULL,
  description TEXT NOT NULL,
  UNIQUE(kind, id, attempt_no, part)
);
CREATE INDEX task_chain_search_hiccup_parent
ON task_chain_search_docs(owner_user_id, task_id, source_revision) WHERE kind = 'hiccup';
CREATE TABLE recall_topic_headers (
  topic_id TEXT PRIMARY KEY, owner TEXT NOT NULL, project TEXT NOT NULL, template TEXT NOT NULL,
  title TEXT NOT NULL, summary TEXT NOT NULL, profile TEXT NOT NULL, pinned INTEGER NOT NULL, updated TEXT NOT NULL
);
CREATE TABLE recall_topic_usage (
  topic_id TEXT PRIMARY KEY, hits INTEGER NOT NULL
);
-- Title and goal of a compacted task, keyed by its docs row. Not searchable:
-- read only by the chain knowledge check (REQ-TOPQ-3).
CREATE TABLE recall_task_text (
  rowid INTEGER PRIMARY KEY,
  text TEXT NOT NULL
);
CREATE TRIGGER recall_task_text_update AFTER UPDATE ON task_chain_search_docs BEGIN
  DELETE FROM recall_task_text WHERE rowid = old.rowid;
END;
CREATE TRIGGER recall_task_text_delete AFTER DELETE ON task_chain_search_docs BEGIN
  DELETE FROM recall_task_text WHERE rowid = old.rowid;
END;
CREATE TABLE recall_vectors (
  rowid INTEGER PRIMARY KEY,
  embedding BLOB NOT NULL
);
CREATE TRIGGER recall_vector_update AFTER UPDATE ON task_chain_search_docs BEGIN
  DELETE FROM recall_vectors WHERE rowid = old.rowid;
END;
CREATE TRIGGER recall_vector_delete AFTER DELETE ON task_chain_search_docs BEGIN
  DELETE FROM recall_vectors WHERE rowid = old.rowid;
END;
CREATE VIRTUAL TABLE task_chain_search_fts USING fts5(
  title,
  description,
  content='task_chain_search_docs',
  content_rowid='rowid',
  tokenize='porter unicode61'
);
CREATE TRIGGER task_chain_search_docs_ai AFTER INSERT ON task_chain_search_docs BEGIN
  INSERT INTO task_chain_search_fts(rowid, title, description)
  VALUES (new.rowid, new.title, new.description);
END;
CREATE TRIGGER task_chain_search_docs_ad AFTER DELETE ON task_chain_search_docs BEGIN
  INSERT INTO task_chain_search_fts(task_chain_search_fts, rowid, title, description)
  VALUES ('delete', old.rowid, old.title, old.description);
END;
CREATE TRIGGER task_chain_search_docs_au AFTER UPDATE ON task_chain_search_docs BEGIN
  INSERT INTO task_chain_search_fts(task_chain_search_fts, rowid, title, description)
  VALUES ('delete', old.rowid, old.title, old.description);
  INSERT INTO task_chain_search_fts(rowid, title, description)
  VALUES (new.rowid, new.title, new.description);
END;
`

task_chain_search_exec :: proc(index: ^Task_Chain_Search_Index, sql: string) -> bool {
	if index == nil || index.db == nil do return false
	err_msg: cstring
	c_sql := strings.clone_to_cstring(sql, context.temp_allocator)
	rc := sqlite3_exec(index.db, c_sql, nil, nil, &err_msg)
	if rc == TASK_CHAIN_SEARCH_SQLITE_OK do return true
	if err_msg != nil {
		fmt.eprintln("task-chain search sqlite error:", string(err_msg))
		blog_warn(.search_index_error, blog_sym(.stage, .sqlite))
		sqlite3_free(rawptr(err_msg))
	}
	return false
}

// bridge_sqlite_open opens a read-write connection in SERIALIZED mode. The
// bridge links the platform SQLite, and macOS ships /usr/lib/libsqlite3.dylib
// built with SQLITE_THREADSAFE=2 (multi-thread): plain sqlite3_open there gives
// a connection with NO mutex. The recall index is queried by many threads at
// once under a shared (read) lock, so two threads parsing on one connection
// corrupted its lookaside allocator and crashed the bridge (SIGSEGV in
// sqlite3DbMallocRawNNTyped under recall_index_arm, 2026-12-09). FULLMUTEX
// makes each connection safe to share whatever the library's compile default.
bridge_sqlite_open :: proc(path: cstring, db: ^Task_Chain_Search_SQLite) -> c.int {
	return sqlite3_open_v2(path, db, TASK_CHAIN_SEARCH_SQLITE_OPEN_SERIALIZED, nil)
}

task_chain_search_index_open :: proc() -> (Task_Chain_Search_Index, bool) {
	index: Task_Chain_Search_Index
	path := strings.clone_to_cstring(":memory:", context.temp_allocator)
	if bridge_sqlite_open(path, &index.db) != TASK_CHAIN_SEARCH_SQLITE_OK {
		task_chain_search_index_close(&index)
		return Task_Chain_Search_Index{}, false
	}
	sqlite3_progress_handler(index.db, 250, recall_delivery_expired, nil)
	if !task_chain_search_exec(&index, TASK_CHAIN_SEARCH_SCHEMA) ||
	   sqlite3_create_function_v2(index.db, "recall_cosine", 2, TASK_CHAIN_SEARCH_SQLITE_UTF8 | TASK_CHAIN_SEARCH_SQLITE_DETERMINISTIC, nil, recall_sql_cosine, nil, nil, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		task_chain_search_index_close(&index)
		return Task_Chain_Search_Index{}, false
	}
	return index, true
}

task_chain_search_index_close :: proc(index: ^Task_Chain_Search_Index) {
	if index == nil do return
	if index.db != nil {
		// secure_delete overwrites vector records before releasing the RAM DB.
		if index.vector_fingerprint != "" do _ = task_chain_search_exec(index, "DELETE FROM recall_vectors")
		_ = sqlite3_close(index.db)
	}
	index^ = Task_Chain_Search_Index{}
}

task_chain_search_bind_text :: proc(stmt: Task_Chain_Search_Stmt, index: int, value: string) -> bool {
	c_value := cstring(raw_data(value)) if value != "" else cstring("")
	return sqlite3_bind_text(stmt, c.int(index), c_value, c.int(len(value)), TASK_CHAIN_SEARCH_SQLITE_TRANSIENT) == TASK_CHAIN_SEARCH_SQLITE_OK
}

task_chain_search_column_text :: proc(stmt: Task_Chain_Search_Stmt, column: int) -> string {
	value := sqlite3_column_text(stmt, c.int(column))
	if value == nil do return ""
	n := int(sqlite3_column_bytes(stmt, c.int(column)))
	if n <= 0 do return ""
	bytes := ([^]byte)(rawptr(value))[:n]
	return strings.clone(string(bytes), runtime.default_allocator())
}

task_chain_search_index_upsert :: proc(index: ^Task_Chain_Search_Index, document: Task_Chain_Search_Document) -> bool {
	kind := document.kind if document.kind != "" else "task-chain"
	id := document.id if document.id != "" else document.chain_id
	if index == nil || index.db == nil || id == "" ||
	   strings.contains(document.title, "vault:") ||
	   strings.contains(document.description, "vault:") {
		return false
	}
	query: cstring = `INSERT INTO task_chain_search_docs
    (kind, id, attempt_no, part, owner_user_id, chain_id, task_id, agent_id, agent_ids_json, created_at,
     project_ids_json, project_id, status, source_revision, updated_at, title, description, event_id, related_event_id, scope_decision_id, conversation_id, template_id, chain_status)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(kind, id, attempt_no, part) DO UPDATE SET
      owner_user_id=excluded.owner_user_id, chain_id=excluded.chain_id, task_id=excluded.task_id,
      agent_id=excluded.agent_id, agent_ids_json=excluded.agent_ids_json, created_at=excluded.created_at, project_ids_json=excluded.project_ids_json,
      project_id=excluded.project_id, status=excluded.status, chain_status=excluded.chain_status, source_revision=excluded.source_revision,
      updated_at=excluded.updated_at, title=excluded.title, description=excluded.description,
      event_id=excluded.event_id, related_event_id=excluded.related_event_id, scope_decision_id=excluded.scope_decision_id,
      conversation_id=excluded.conversation_id, template_id=excluded.template_id
    WHERE excluded.source_revision >= task_chain_search_docs.source_revision;`
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, kind) ||
	   !task_chain_search_bind_text(stmt, 2, id) ||
	   sqlite3_bind_int64(stmt, 3, i64(document.attempt_no)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 4, i64(document.part)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   !task_chain_search_bind_text(stmt, 5, document.owner_user_id) ||
	   !task_chain_search_bind_text(stmt, 6, document.chain_id) ||
	   !task_chain_search_bind_text(stmt, 7, document.task_id) ||
	   !task_chain_search_bind_text(stmt, 8, document.agent_id) ||
	   !task_chain_search_bind_text(stmt, 9, document.agent_ids_json if document.agent_ids_json != "" else "[]") ||
	   !task_chain_search_bind_text(stmt, 10, document.created_at) ||
	   !task_chain_search_bind_text(stmt, 11, document.project_ids_json if document.project_ids_json != "" else "[]") ||
	   !task_chain_search_bind_text(stmt, 12, document.project_id) ||
	   !task_chain_search_bind_text(stmt, 13, document.status) ||
	   sqlite3_bind_int64(stmt, 14, document.source_revision) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   !task_chain_search_bind_text(stmt, 15, document.updated_at) ||
	   !task_chain_search_bind_text(stmt, 16, document.title) ||
	   !task_chain_search_bind_text(stmt, 17, document.description) ||
	   sqlite3_bind_int64(stmt, 18, document.event_id) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 19, document.related_event_id) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 20, document.scope_decision_id) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   !task_chain_search_bind_text(stmt, 21, document.conversation_id) ||
	   !task_chain_search_bind_text(stmt, 22, document.template_id) ||
	   !task_chain_search_bind_text(stmt, 23, document.chain_status) {
		return false
	}
	return sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_DONE
}

task_chain_search_index_delete :: proc(index: ^Task_Chain_Search_Index, id: string, source_revision: i64, kind := "task-chain", attempt_no := 0) -> bool {
	if index == nil || index.db == nil || id == "" do return false
	query: cstring = `DELETE FROM task_chain_search_docs
    WHERE id = ? AND source_revision <= ? AND attempt_no = ?
      AND (kind = ? OR (? = 'handoff' AND kind IN ('decision', 'dead_end')));`
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	if !task_chain_search_bind_text(stmt, 1, id) ||
	   sqlite3_bind_int64(stmt, 2, source_revision) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 3, i64(attempt_no)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   !task_chain_search_bind_text(stmt, 4, kind) ||
	   !task_chain_search_bind_text(stmt, 5, kind) {
		return false
	}
	return sqlite3_step(stmt) == TASK_CHAIN_SEARCH_SQLITE_DONE
}

// Treat user text as literal prefix terms, not as FTS syntax. This both avoids
// MATCH parse errors and makes incremental typing useful without exposing a rich
// query language through the encrypted RPC.
task_chain_search_match_query :: proc(query: string) -> string {
	parts := strings.fields(query)
	defer delete(parts)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	written := 0
	for part in parts {
		term := strings.trim_space(part)
		if term == "" do continue
		if written >= 64 do break
		if written > 0 do strings.write_string(&b, " OR ")
		strings.write_byte(&b, '"')
		for ch in term {
			if ch == '"' do strings.write_byte(&b, '"')
			strings.write_rune(&b, ch)
		}
		strings.write_string(&b, `"*`)
		written += 1
	}
	if written == 0 do return ""
	return strings.clone(strings.to_string(b))
}

Task_Chain_Search_Filter :: struct {
	kinds, owner, projects, chains, tasks: string, // exact CSV lists (IDs do not contain commas)
	not_projects, not_chains, not_tasks, exclude, status, id: string,
	chains_only, raw_excerpt, include_archived: bool,
	offset: int,
	viewer_project, viewer_template, conversation, omit_id, before_at: string,
	// The owner's own palette: owner-scoped messages and topic sections are not
	// narrowed to one conversation, project or template. Never set for an agent.
	owner_view: bool,
	// An agent asked for topics directly (by project or topic-only scope), so
	// match every topic the owner has. Automatic hints leave this unset.
	all_topics: bool,
}

// Broad recall keeps to the agent's own project and role, since matching topic
// sections rank first and other projects' topics would crowd out its results.
recall_wants_all_topics :: proc(filter: Task_Chain_Search_Filter) -> bool {
	return filter.projects != "" || filter.kinds == "topic-section"
}

task_chain_search_index_query :: proc(index: ^Task_Chain_Search_Index, query, project_id, status: string, limit: int) -> ([]Task_Chain_Search_Hit, bool) {
	return task_chain_search_index_query_filtered(index, query, {kinds = "task-chain", projects = project_id, status = status, include_archived = status == "archived"}, clamp(limit if limit > 0 else 20, 1, 50))
}

task_chain_search_index_query_filtered :: proc(index: ^Task_Chain_Search_Index, query: string, filter: Task_Chain_Search_Filter, limit: int) -> ([]Task_Chain_Search_Hit, bool) {
	return recall_index_arm(index, query, filter, limit, .Lexical)
}

Recall_Index_Arm :: enum { Lexical, Exact, Vector, Recent, Citation }

// The storage key is shared by an attempt's handoff and evidence rows.
// Use the emitted citation ID for projection, matching and exact priority.
RECALL_PUBLIC_ID_SQL :: `CASE WHEN d.kind IN ('decision','dead_end','handoff') AND d.attempt_no <> 0
    THEN d.id || ':' || d.attempt_no || ':' || d.kind || ':' || d.part WHEN d.kind = 'topic-section' THEN d.id || ':section:' || d.part ELSE d.id END`


recall_index_arm :: proc(index: ^Task_Chain_Search_Index, query: string, filter: Task_Chain_Search_Filter, limit: int,
	arm: Recall_Index_Arm, vector: []f32 = nil, delivery_match := "") -> ([]Task_Chain_Search_Hit, bool) {
	if index == nil || index.db == nil || strings.contains(query, "vault:") do return nil, false
	match_query := query
	source, score, predicate, snippet, inferred_order, citation_kind: string
	switch arm {
	case .Lexical:
		match_query = delivery_match if delivery_match != "" else task_chain_search_match_query(query)
		source = "task_chain_search_fts JOIN task_chain_search_docs d ON d.rowid = task_chain_search_fts.rowid"
		score = "-bm25(task_chain_search_fts, 6.0, 1.0)"
		predicate = "task_chain_search_fts MATCH ?1"
		inferred_order = "CASE WHEN d.kind = 'hiccup' THEN 1 ELSE 0 END, "
		snippet = "substr(d.description,1,240)" if filter.raw_excerpt else "snippet(task_chain_search_fts, 1, '[', ']', '…', 12)"
	case .Exact:
		source = "task_chain_search_docs d"
		score = "CASE WHEN (" + RECALL_PUBLIC_ID_SQL + ") = ?1 THEN 3 WHEN lower(d.title) = lower(?1) THEN 2 ELSE 1 END"
		predicate = "((" + RECALL_PUBLIC_ID_SQL + ") = ?1 OR instr(lower(d.title),lower(?1)) > 0 OR instr(lower(d.description),lower(?1)) > 0)"
		snippet = "substr(d.description,1,240)"
	case .Citation:
		citation_kind, match_query = recall_delivery_citation_key(query)
		if citation_kind == "" || (filter.id != "" && filter.id != query) do return nil, true
		source = "task_chain_search_docs d"
		score = "3.0"
		// The UNIQUE index starts with (kind, id). Compare the complete
		// public citation only within that storage key.
		predicate = "d.kind = ?22 AND d.id = ?1 AND (" + RECALL_PUBLIC_ID_SQL + ") = ?14"
		snippet = "substr(d.description,1,240)"
	case .Vector:
		if len(vector) == 0 do return nil, true
		source = "recall_vectors v JOIN task_chain_search_docs d ON d.rowid = v.rowid"
		score = "recall_cosine(v.embedding, ?1)"
		predicate = "length(v.embedding) = length(?1)"
		snippet = "substr(d.description,1,240)"
	case .Recent:
		match_query = "recent"
		source = "task_chain_search_docs d"
		score = "0.0"
		predicate = "?1 = 'recent'"
		snippet = "substr(d.description,1,240)"
	}
	// A compacted task keeps only a metadata-only parent row. Hide it from
	// text, vector and recent arms, but let its exact public ID resolve so a
	// copied task citation from a completed chain still names its chain.
	compacted_exempt := "(" + RECALL_PUBLIC_ID_SQL + ") = ?1 OR " if arm == .Exact else ""
	defer if arm == .Lexical && delivery_match == "" do delete(match_query)
	if match_query == "" do return nil, true
	sql := strings.clone_to_cstring(strings.concatenate({`SELECT d.chain_id, coalesce(nullif(chain.project_id,''),d.project_id),
      CASE WHEN d.kind IN ('comment','handoff','decision','dead_end','hiccup') THEN coalesce(parent.status,'') ELSE d.status END,
      d.updated_at, d.title,
      `, snippet, `,
      `, score, `, d.kind,
      `, RECALL_PUBLIC_ID_SQL, `,
      d.task_id, d.rowid, d.attempt_no, d.event_id, d.related_event_id, d.scope_decision_id, d.conversation_id
    FROM `, source, `
    LEFT JOIN task_chain_search_docs chain ON chain.kind = 'task-chain' AND chain.id = d.chain_id AND (chain.owner_user_id = d.owner_user_id OR chain.owner_user_id = '')
    LEFT JOIN task_chain_search_docs parent
      ON parent.kind = 'task' AND parent.id = d.task_id AND parent.owner_user_id = d.owner_user_id
      AND parent.attempt_no = 0 AND parent.part = 0
    WHERE `, predicate, `
      AND (?2 = '' OR instr(',' || ?2 || ',', ',' || d.kind || ',') > 0)
      AND (?3 = '' OR d.owner_user_id = ?3 OR (d.kind = 'task-chain' AND d.owner_user_id = ''))
      AND (?4 = '' OR instr(',' || ?4 || ',', ',' || coalesce(nullif(chain.project_id,''),d.project_id) || ',') > 0
        OR EXISTS (SELECT 1 FROM json_each(d.project_ids_json) WHERE instr(',' || ?4 || ',', ',' || value || ',') > 0))
      AND (?5 = '' OR instr(',' || ?5 || ',', ',' || d.chain_id || ',') > 0)
      AND (?6 = '' OR instr(',' || ?6 || ',', ',' || d.task_id || ',') > 0)
      AND (?7 = '' OR (instr(',' || ?7 || ',', ',' || coalesce(nullif(chain.project_id,''),d.project_id) || ',') = 0
        AND NOT EXISTS (SELECT 1 FROM json_each(d.project_ids_json) WHERE instr(',' || ?7 || ',', ',' || value || ',') > 0)))
      AND (?8 = '' OR instr(',' || ?8 || ',', ',' || d.chain_id || ',') = 0)
      AND (?9 = '' OR instr(',' || ?9 || ',', ',' || d.task_id || ',') = 0)
      AND (?10 = '' OR instr(lower(d.title || ' ' || d.description),lower(?10)) = 0)
      AND (?11 = '' OR ?11 = CASE WHEN d.kind IN ('comment','handoff','decision','dead_end','hiccup') THEN coalesce(parent.status,'') ELSE d.status END)
      AND (?14 = '' OR (`, RECALL_PUBLIC_ID_SQL, `) = ?14)
      AND (?15 = 0 OR d.kind = 'task-chain')
      AND (d.kind <> 'topic-section' OR ((?23 <> 0 OR ?24 <> 0) AND ?3 <> '') OR ((d.project_id = '' OR d.project_id = ?16)
        AND (d.template_id = '' OR d.template_id = ?17)))
      AND (d.kind <> 'message' OR (?18 <> '' AND d.conversation_id = ?18) OR (?23 <> 0 AND ?3 <> '' AND ?18 = ''))
      AND (?19 = '' OR d.id <> ?19)
      AND (d.kind <> 'message' OR ?20 = '' OR d.updated_at < ?20)
      AND (?21 != 0 OR (d.chain_status <> 'archived' AND COALESCE(chain.status, '') <> 'archived'))
      AND (`, compacted_exempt, `NOT (d.kind = 'task' AND d.title = '' AND d.description = '' AND COALESCE(NULLIF(d.chain_status,''),chain.status,'') IN ('completed','archived')))
    ORDER BY `, inferred_order, `7 DESC, d.updated_at DESC, d.kind, d.id, d.attempt_no, d.part
    LIMIT ?12 OFFSET ?13;`}, context.temp_allocator), context.temp_allocator)
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(index.db, sql, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	if arm == .Vector {
		if !recall_bind_vector(stmt, 1, vector) do return nil, false
	} else if !task_chain_search_bind_text(stmt, 1, match_query) do return nil, false
	for value, i in ([?]string{filter.kinds, filter.owner, filter.projects, filter.chains, filter.tasks,
		filter.not_projects, filter.not_chains, filter.not_tasks, filter.exclude, filter.status}) {
		if !task_chain_search_bind_text(stmt, i + 2, value) do return nil, false
	}
	if sqlite3_bind_int64(stmt, 12, i64(limit)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int64(stmt, 13, i64(filter.offset)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   !task_chain_search_bind_text(stmt, 14, query if arm == .Citation else filter.id) ||
	   sqlite3_bind_int(stmt, 15, c.int(1 if filter.chains_only else 0)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int(stmt, 21, c.int(1 if filter.include_archived else 0)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int(stmt, 23, c.int(1 if filter.owner_view else 0)) != TASK_CHAIN_SEARCH_SQLITE_OK ||
	   sqlite3_bind_int(stmt, 24, c.int(1 if filter.all_topics else 0)) != TASK_CHAIN_SEARCH_SQLITE_OK {
		return nil, false
	}

	if arm == .Citation && !task_chain_search_bind_text(stmt, 22, citation_kind) do return nil, false

	for value, i in ([?]string{filter.viewer_project, filter.viewer_template, filter.conversation, filter.omit_id, filter.before_at}) {
		if !task_chain_search_bind_text(stmt, 16 + i, value) do return nil, false
	}

	out := make([dynamic]Task_Chain_Search_Hit, runtime.default_allocator())
	for {
		rc := sqlite3_step(stmt)
		if rc == TASK_CHAIN_SEARCH_SQLITE_DONE do return out[:], true
		if rc != TASK_CHAIN_SEARCH_SQLITE_ROW {
			task_chain_search_hits_destroy(out[:])
			return nil, false
		}
		append(&out, Task_Chain_Search_Hit{
			chain_id = task_chain_search_column_text(stmt, 0),
			project_id = task_chain_search_column_text(stmt, 1),
			status = task_chain_search_column_text(stmt, 2),
			updated_at = task_chain_search_column_text(stmt, 3),
			title = task_chain_search_column_text(stmt, 4),
			description_snippet = task_chain_search_column_text(stmt, 5),
			score = f64(sqlite3_column_double(stmt, 6)),
			kind = task_chain_search_column_text(stmt, 7),
			id = task_chain_search_column_text(stmt, 8),
			task_id = task_chain_search_column_text(stmt, 9),
			rowid = i64(sqlite3_column_int64(stmt, 10)),
			attempt_no = int(sqlite3_column_int64(stmt, 11)),
			event_id = sqlite3_column_int64(stmt, 12),
			related_event_id = sqlite3_column_int64(stmt, 13),
			scope_decision_id = sqlite3_column_int64(stmt, 14),
			conversation_id = task_chain_search_column_text(stmt, 15),
		})
	}
}

task_chain_search_hits_destroy :: proc(hits: []Task_Chain_Search_Hit) {
	for hit in hits {
		for text in ([?]string{hit.title, hit.description_snippet}) {
			if len(text) != 0 do crypto.zero_explicit(raw_data(text), len(text))
		}
		delete(hit.kind, runtime.default_allocator())
		delete(hit.id, runtime.default_allocator())
		delete(hit.task_id, runtime.default_allocator())
		delete(hit.chain_id, runtime.default_allocator())
		delete(hit.project_id, runtime.default_allocator())
		delete(hit.status, runtime.default_allocator())
		delete(hit.updated_at, runtime.default_allocator())
		delete(hit.title, runtime.default_allocator())
		delete(hit.description_snippet, runtime.default_allocator())
		delete(hit.conversation_id, runtime.default_allocator())
	}
	delete(hits, runtime.default_allocator())
}

// Rebuild only the chain documents. The recall feed has its own cursor and
// may already be ready even if the initial chain fetch failed.
//
// With `skips`, a document the index refuses (task_chain_search_index_upsert
// false: a plaintext that still holds a vault envelope, or a statement error) is
// left out and appended to `skips` as an .Apply skip, and the rest commits (N1).
// Without it, one refused document fails the whole rebuild. Before N1 the
// refresh passed none, so one such chain kept the index unready and retried the
// full page every 30 s, logging only "stage=apply".
bridge_task_chain_search_rebuild :: proc(documents: []Task_Chain_Search_Document, revision: i64, expected_generation: i64 = -1,
	skips: ^[dynamic]Task_Chain_Search_Skip = nil) -> bool {
	state := &bridge_task_chain_search_state
	sync.rw_mutex_lock(&state.mutex)
	defer sync.rw_mutex_unlock(&state.mutex)
	if state.vault_locked || (expected_generation >= 0 && state.vault_generation != expected_generation) do return false
	if state.index.db == nil {
		index, ok := task_chain_search_index_open()
		if !ok do return false
		state.index = index
	}
	index := &state.index
	if !task_chain_search_exec(index, "BEGIN IMMEDIATE;") do return false
	committed := false
	defer if !committed do _ = task_chain_search_exec(index, "ROLLBACK;")
	if !task_chain_search_exec(index, "DELETE FROM task_chain_search_docs WHERE kind = 'task-chain';") do return false
	for document in documents {
		if task_chain_search_index_upsert(index, document) do continue
		if skips == nil do return false
		task_chain_search_skip(skips, .Apply, document.chain_id)
	}
	committed = task_chain_search_exec(index, "COMMIT;")
	if !committed do return false
	index.indexed_revision = revision
	if index.vector_fingerprint != "" do recall_index_set_vector_pending(index, true)
	state.ready = true
	state.stale = false
	return true
}

task_chain_search_set_vault_locked :: proc(state: ^Task_Chain_Search_State, locked: bool) {
	sync.rw_mutex_lock(&state.mutex)
	state.vault_generation += 1
	state.vault_locked = locked
	old := state.index
	state.index = {}
	// An unlocked keyring refresh invalidates the index, not the history of
	// hints already shown. Only a vault lock ends that history.
	seen: map[string]^Recall_Message_IDs
	resets: Recall_Message_Resets
	if locked {
		sync.mutex_lock(&state.message_recall_seen_mu)
		seen = state.message_recall_seen
		state.message_recall_seen = nil
		resets = recall_message_resets_detach(&state.message_recall_resets)
		sync.mutex_unlock(&state.message_recall_seen_mu)
	}
	state.ready = false
	state.stale = false
	sync.rw_mutex_unlock(&state.mutex)
	task_chain_search_index_close(&old)
	recall_message_seen_destroy(seen)
	recall_message_resets_destroy(&resets)
}

bridge_task_chain_search_set_vault_locked :: proc(locked: bool) {
	if locked do bridge_hint_wipe(&bridge_hint_queue, false)
	task_chain_search_set_vault_locked(&bridge_task_chain_search_state, locked)
	// The index the skip count and last error described is gone.
	task_chain_search_health_reset(&bridge_task_chain_search_health)
	if !locked do bridge_hint_wipe(&bridge_hint_queue, true)
	bridge_bootstrap_forget_topic_context()
	// REQ-SR-3: an unlock or keyring change (new vault generation) rebuilds now.
	if !locked do bridge_task_chain_search_refresh_kick()
}

bridge_task_chain_search_admission :: proc() -> (generation: i64, unlocked: bool) {
	sync.rw_mutex_shared_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_shared_unlock(&bridge_task_chain_search_state.mutex)
	return bridge_task_chain_search_state.vault_generation, !bridge_task_chain_search_state.vault_locked
}

bridge_task_chain_search_mark_stale :: proc() {
	sync.rw_mutex_lock(&bridge_task_chain_search_state.mutex)
	bridge_task_chain_search_state.stale = bridge_task_chain_search_state.ready
	sync.rw_mutex_unlock(&bridge_task_chain_search_state.mutex)
}

bridge_task_chain_search_apply_changes :: proc(documents: []Task_Chain_Search_Document, deleted_chain_ids: []string, revision: i64) -> bool {
	sync.rw_mutex_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_unlock(&bridge_task_chain_search_state.mutex)
	if !bridge_task_chain_search_state.ready || bridge_task_chain_search_state.index.db == nil do return false
	index := &bridge_task_chain_search_state.index
	if !task_chain_search_exec(index, "BEGIN IMMEDIATE;") do return false
	for document in documents {
		if !task_chain_search_index_upsert(index, document) {
			_ = task_chain_search_exec(index, "ROLLBACK;")
			bridge_task_chain_search_state.stale = true
			return false
		}
	}
	for chain_id in deleted_chain_ids {
		if !task_chain_search_index_delete(index, chain_id, revision) {
			_ = task_chain_search_exec(index, "ROLLBACK;")
			bridge_task_chain_search_state.stale = true
			return false
		}
	}
	if !task_chain_search_exec(index, "COMMIT;") {
		_ = task_chain_search_exec(index, "ROLLBACK;")
		bridge_task_chain_search_state.stale = true
		return false
	}
	index.indexed_revision = revision
	if index.vector_fingerprint != "" && (len(documents) > 0 || len(deleted_chain_ids) > 0) do recall_index_set_vector_pending(index, true)
	bridge_task_chain_search_state.stale = false
	return true
}

// Applies feed entries in revision order. This matters when a chain is deleted and
// recreated within one page: grouping upserts and tombstones would let the older
// operation win even though the feed itself is correctly ordered.
//
// With `skips`, a refused upsert is left out as an .Apply skip (as in
// bridge_task_chain_search_rebuild): the chain keeps its older entry, if any,
// until its next readable update or the next full rebuild. A failed delete still
// fails the page, because skipping it would keep a removed chain searchable.
bridge_task_chain_search_apply_ordered_changes :: proc(changes: []Task_Chain_Search_Change, revision: i64, expected_generation: i64 = -1,
	skips: ^[dynamic]Task_Chain_Search_Skip = nil) -> bool {
	sync.rw_mutex_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_unlock(&bridge_task_chain_search_state.mutex)
	if expected_generation >= 0 && bridge_task_chain_search_state.vault_generation != expected_generation do return false
	if !bridge_task_chain_search_state.ready || bridge_task_chain_search_state.index.db == nil do return false
	index := &bridge_task_chain_search_state.index
	if !task_chain_search_exec(index, "BEGIN IMMEDIATE;") do return false
	for change in changes {
		upsert := change.operation == "upsert"
		ok := task_chain_search_index_upsert(index, change.document) if upsert else task_chain_search_index_delete(index, change.chain_id, change.revision)
		if !ok && upsert && skips != nil {
			task_chain_search_skip(skips, .Apply, change.chain_id)
			continue
		}
		if !ok {
			_ = task_chain_search_exec(index, "ROLLBACK;")
			bridge_task_chain_search_state.stale = true
			return false
		}
	}
	if !task_chain_search_exec(index, "COMMIT;") {
		_ = task_chain_search_exec(index, "ROLLBACK;")
		bridge_task_chain_search_state.stale = true
		return false
	}
	index.indexed_revision = revision
	if index.vector_fingerprint != "" && len(changes) > 0 do recall_index_set_vector_pending(index, true)
	bridge_task_chain_search_state.stale = false
	return true
}

bridge_task_chain_search_status :: proc() -> (ready, stale: bool, revision: i64) {
	sync.rw_mutex_shared_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_shared_unlock(&bridge_task_chain_search_state.mutex)
	return bridge_task_chain_search_state.ready, bridge_task_chain_search_state.stale, bridge_task_chain_search_state.index.indexed_revision
}

bridge_task_chain_search_query :: proc(query, project_id, status: string, limit: int) -> ([]Task_Chain_Search_Hit, bool, bool, i64) {
	sync.rw_mutex_shared_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_shared_unlock(&bridge_task_chain_search_state.mutex)
	if !bridge_task_chain_search_state.ready do return nil, false, false, 0
	hits, ok := task_chain_search_index_query(&bridge_task_chain_search_state.index, query, project_id, status, limit)
	return hits, ok, bridge_task_chain_search_state.stale, bridge_task_chain_search_state.index.indexed_revision
}
