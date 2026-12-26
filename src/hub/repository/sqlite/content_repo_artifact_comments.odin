package sqlite

import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"

// Artifact comment threads, replies and @mentions (REQ-ART-C1..C2; schema in
// migrations/artifacts_002_annotations.sql).
//
// Every statement filters on owner_user_id and requires a live (not
// soft-deleted) artifact, so ids never leak across owners. Writes run in one
// SAVEPOINT under the tx gate: a batch of threads, comments and mentions lands
// together or not at all, and composes with an enclosing Unit_Of_Work (the
// service emits its outbox events in the same transaction).

ARTIFACT_THREADS_LIST_MAX :: 200

ARTIFACT_THREAD_FIELDS :: "t.thread_id, t.artifact_id, t.owner_user_id, t.artifact_version, t.status, t.anchor_kind, t.anchor_json, t.resolved_in_version, t.resolved_by, t.resolved_at, t.created_by_kind, t.created_by_id, t.created_by_instance_id, t.batch_id, t.created_at, t.updated_at"
ARTIFACT_COMMENT_FIELDS :: "c.comment_id, c.thread_id, c.artifact_id, c.owner_user_id, c.artifact_version, c.body, c.author_kind, c.author_id, c.author_instance_id, c.batch_id, c.created_at, c.updated_at"

@(private = "file")
acmt_db_error :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, what)
}

@(private = "file")
acmt_prepare :: proc(conn: ^Conn, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt
	rc := sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil)
	return stmt, rc == SQLITE_OK
}

// acmt_write runs one write with text args then integer args.
@(private = "file")
acmt_write :: proc(conn: ^Conn, query: string, args: []string, numbers: []i64 = nil) -> (ok: bool, changes: int) {
	stmt, prepared := acmt_prepare(conn, query)
	if !prepared do return false, 0
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	for n, i in numbers do sqlite3_bind_int64(stmt, i32(len(args) + i + 1), n)
	rc, n := step_changes(conn.db, stmt)
	return rc == SQLITE_DONE, n
}

// acmt_artifact_current_version answers the current version of a live
// artifact the owner holds; Not_Found otherwise (including another owner's).
@(private = "file")
acmt_artifact_current_version :: proc(conn: ^Conn, artifact_id: string, owner: domain.User_ID) -> (int, domain.Domain_Error) {
	stmt, ok := acmt_prepare(conn, "SELECT current_version FROM artifacts WHERE artifact_id = ?1 AND owner_user_id = ?2 AND COALESCE(deleted_at, '') = '';")
	if !ok do return 0, acmt_db_error("artifact lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, artifact_id)
	bind_text(stmt, 2, string(owner))
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
		v := int(sqlite3_column_int64(stmt, 0))
		return max(v, 1), {}
	case SQLITE_DONE:
		return 0, domain.domain_error(.Not_Found, "artifact not found")
	}
	return 0, acmt_db_error("artifact lookup failed")
}

@(private = "file")
acmt_thread_exists :: proc(conn: ^Conn, artifact_id, thread_id: string, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	stmt, ok := acmt_prepare(conn, "SELECT 1 FROM artifact_comment_threads WHERE thread_id = ?1 AND artifact_id = ?2 AND owner_user_id = ?3;")
	if !ok do return false, acmt_db_error("artifact thread lookup failed")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, thread_id)
	bind_text(stmt, 2, artifact_id)
	bind_text(stmt, 3, string(owner))
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return true, {}
	case SQLITE_DONE: return false, {}
	}
	return false, acmt_db_error("artifact thread lookup failed")
}

@(private = "file")
acmt_version_in_range :: proc(version, current: int) -> domain.Domain_Error {
	if version < 1 || version > current {
		return domain.domain_error(.Validation_Failed, fmt.tprintf("artifact_version %d is not a version of this artifact (current_version is %d)", version, current))
	}
	return {}
}

@(private = "file")
acmt_insert_comment :: proc(conn: ^Conn, c: domain.Artifact_Comment, owner: domain.User_ID) -> domain.Domain_Error {
	ok, _ := acmt_write(conn, "INSERT INTO artifact_comments (comment_id, thread_id, artifact_id, owner_user_id, body, author_kind, author_id, author_instance_id, batch_id, created_at, updated_at, artifact_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12);",
		{c.comment_id, c.thread_id, c.artifact_id, string(owner), c.body, c.author_kind, c.author_id, c.author_instance_id, c.batch_id, c.created_at, c.updated_at}, {i64(c.artifact_version)})
	if !ok do return acmt_db_error("could not store artifact comment")
	for m in c.mentions {
		ok, _ = acmt_write(conn, "INSERT INTO artifact_comment_mentions (comment_id, thread_id, artifact_id, owner_user_id, mention_kind, mention_id, created_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT DO NOTHING;",
			{c.comment_id, c.thread_id, c.artifact_id, string(owner), m.kind, m.id, c.created_at})
		if !ok do return acmt_db_error("could not store artifact comment mention")
	}
	return {}
}

// content_save_artifact_comments_sqlite inserts new threads (with their
// comments) and replies to existing threads, all or nothing.
content_save_artifact_comments_sqlite :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, threads: []domain.Artifact_Comment_Thread, replies: []domain.Artifact_Comment) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if !exec(conn, "SAVEPOINT artifact_comments_save;") do return acmt_db_error("could not begin artifact comment write")
	committed := false
	defer if !committed do _ = exec(conn, "ROLLBACK TO artifact_comments_save; RELEASE artifact_comments_save;")

	current, cur_err := acmt_artifact_current_version(conn, artifact_id, owner)
	if cur_err.code != .None do return cur_err
	for th in threads {
		if th.artifact_id != artifact_id do return domain.domain_error(.Validation_Failed, "thread belongs to another artifact")
		if err := acmt_version_in_range(th.artifact_version, current); err.code != .None do return err
		ok, _ := acmt_write(conn, "INSERT INTO artifact_comment_threads (thread_id, artifact_id, owner_user_id, status, anchor_kind, anchor_json, resolved_by, resolved_at, created_by_kind, created_by_id, created_by_instance_id, batch_id, created_at, updated_at, artifact_version, resolved_in_version) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16);",
			{th.thread_id, artifact_id, string(owner), th.status, th.anchor_kind, th.anchor_json, th.resolved_by, th.resolved_at, th.created_by_kind, th.created_by_id, th.created_by_instance_id, th.batch_id, th.created_at, th.updated_at},
			{i64(th.artifact_version), i64(th.resolved_in_version)})
		if !ok do return acmt_db_error("could not store artifact thread")
		for c in th.comments {
			if c.thread_id != th.thread_id || c.artifact_id != artifact_id do return domain.domain_error(.Validation_Failed, "comment belongs to another thread")
			if err := acmt_version_in_range(c.artifact_version, current); err.code != .None do return err
			if err := acmt_insert_comment(conn, c, owner); err.code != .None do return err
		}
	}
	for c in replies {
		if c.artifact_id != artifact_id do return domain.domain_error(.Validation_Failed, "reply belongs to another artifact")
		if err := acmt_version_in_range(c.artifact_version, current); err.code != .None do return err
		exists, ex_err := acmt_thread_exists(conn, artifact_id, c.thread_id, owner)
		if ex_err.code != .None do return ex_err
		if !exists do return domain.domain_error(.Not_Found, "artifact thread not found")
		if err := acmt_insert_comment(conn, c, owner); err.code != .None do return err
		if ok, _ := acmt_write(conn, "UPDATE artifact_comment_threads SET updated_at = ?1 WHERE thread_id = ?2 AND owner_user_id = ?3;", {c.created_at, c.thread_id, string(owner)}); !ok {
			return acmt_db_error("could not update artifact thread")
		}
	}
	if !exec(conn, "RELEASE artifact_comments_save;") do return acmt_db_error("could not commit artifact comments")
	committed = true
	return {}
}

@(private = "file")
acmt_thread_from_stmt :: proc(s: sqlite3_stmt) -> domain.Artifact_Comment_Thread {
	return domain.Artifact_Comment_Thread{
		thread_id              = column_text(s, 0),
		artifact_id            = column_text(s, 1),
		owner_user_id          = domain.User_ID(column_text(s, 2)),
		artifact_version       = int(sqlite3_column_int64(s, 3)),
		status                 = column_text(s, 4),
		anchor_kind            = column_text(s, 5),
		anchor_json            = column_text(s, 6),
		resolved_in_version    = int(sqlite3_column_int64(s, 7)),
		resolved_by            = column_text(s, 8),
		resolved_at            = column_text(s, 9),
		created_by_kind        = column_text(s, 10),
		created_by_id          = column_text(s, 11),
		created_by_instance_id = column_text(s, 12),
		batch_id               = column_text(s, 13),
		created_at             = column_text(s, 14),
		updated_at             = column_text(s, 15),
	}
}

@(private = "file")
acmt_comment_from_stmt :: proc(s: sqlite3_stmt) -> domain.Artifact_Comment {
	return domain.Artifact_Comment{
		comment_id         = column_text(s, 0),
		thread_id          = column_text(s, 1),
		artifact_id        = column_text(s, 2),
		owner_user_id      = domain.User_ID(column_text(s, 3)),
		artifact_version   = int(sqlite3_column_int64(s, 4)),
		body               = column_text(s, 5),
		author_kind        = column_text(s, 6),
		author_id          = column_text(s, 7),
		author_instance_id = column_text(s, 8),
		batch_id           = column_text(s, 9),
		created_at         = column_text(s, 10),
		updated_at         = column_text(s, 11),
	}
}

// acmt_thread_where is the shared filter over alias t: ?1 artifact, ?2 owner,
// ?3 status ('' = any), ?4 thread ('' = any), ?5 version (0 = any).
@(private = "file")
ACMT_THREAD_WHERE :: " t.artifact_id = ?1 AND t.owner_user_id = ?2 AND (?3 = '' OR t.status = ?3) AND (?4 = '' OR t.thread_id = ?4) AND (?5 <= 0 OR t.artifact_version = ?5)"

@(private = "file")
acmt_bind_filter :: proc(stmt: sqlite3_stmt, artifact_id: string, owner: domain.User_ID, status, thread_id: string, version: int) {
	bind_text(stmt, 1, artifact_id)
	bind_text(stmt, 2, string(owner))
	bind_text(stmt, 3, status)
	bind_text(stmt, 4, thread_id)
	sqlite3_bind_int64(stmt, 5, i64(version))
}

// acmt_load_threads reads threads matching the filter with their comments and
// mentions (three statements, never one per thread).
@(private = "file")
acmt_load_threads :: proc(conn: ^Conn, artifact_id: string, owner: domain.User_ID, status, thread_id: string, version, limit: int) -> ([]domain.Artifact_Comment_Thread, domain.Domain_Error) {
	q := strings.concatenate({"SELECT ", ARTIFACT_THREAD_FIELDS, " FROM artifact_comment_threads t WHERE", ACMT_THREAD_WHERE, " ORDER BY t.created_at, t.rowid LIMIT ?6;"}, context.temp_allocator)
	stmt, ok := acmt_prepare(conn, q)
	if !ok do return nil, acmt_db_error("artifact thread list failed")
	acmt_bind_filter(stmt, artifact_id, owner, status, thread_id, version)
	sqlite3_bind_int64(stmt, 6, i64(limit))
	threads := make([dynamic]domain.Artifact_Comment_Thread)
	index := make(map[string]int, allocator = context.temp_allocator)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		append(&threads, acmt_thread_from_stmt(stmt))
		index[threads[len(threads) - 1].thread_id] = len(threads) - 1
	}
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		domain.artifact_comment_threads_destroy(threads[:])
		return nil, acmt_db_error("artifact thread list failed")
	}
	if len(threads) == 0 do return threads[:], {}

	// Comments of the selected threads (same filter; LIMIT applies to threads only).
	comments := make([][dynamic]domain.Artifact_Comment, len(threads), context.temp_allocator)
	comment_index := make(map[string][2]int, allocator = context.temp_allocator)
	cq := strings.concatenate({"SELECT ", ARTIFACT_COMMENT_FIELDS, " FROM artifact_comments c JOIN artifact_comment_threads t ON t.thread_id = c.thread_id WHERE", ACMT_THREAD_WHERE, " AND c.owner_user_id = ?2 ORDER BY c.created_at, c.rowid;"}, context.temp_allocator)
	cstmt, cok := acmt_prepare(conn, cq)
	if !cok {
		domain.artifact_comment_threads_destroy(threads[:])
		return nil, acmt_db_error("artifact comment list failed")
	}
	acmt_bind_filter(cstmt, artifact_id, owner, status, thread_id, version)
	rc = sqlite3_step(cstmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(cstmt) {
		c := acmt_comment_from_stmt(cstmt)
		ti, found := index[c.thread_id]
		if !found {
			domain.artifact_comment_destroy(&c)
			continue
		}
		append(&comments[ti], c)
		comment_index[c.comment_id] = {ti, len(comments[ti]) - 1}
	}
	sqlite3_finalize(cstmt)
	// Mentions of those comments.
	mentions := make([][dynamic]domain.Artifact_Mention, 0, context.temp_allocator)
	mention_slot := make(map[[2]int]int, allocator = context.temp_allocator)
	if rc == SQLITE_DONE {
		mq := strings.concatenate({"SELECT m.comment_id, m.mention_kind, m.mention_id FROM artifact_comment_mentions m JOIN artifact_comment_threads t ON t.thread_id = m.thread_id WHERE", ACMT_THREAD_WHERE, " AND m.owner_user_id = ?2 ORDER BY m.rowid;"}, context.temp_allocator)
		mstmt, mok := acmt_prepare(conn, mq)
		if !mok {
			rc = 1 // SQLITE_ERROR
		} else {
			acmt_bind_filter(mstmt, artifact_id, owner, status, thread_id, version)
			lists := make([dynamic][dynamic]domain.Artifact_Mention, context.temp_allocator)
			rc = sqlite3_step(mstmt)
			for ; rc == SQLITE_ROW; rc = sqlite3_step(mstmt) {
				at, found := comment_index[column_text_unowned(mstmt, 0)]
				if !found do continue
				slot, has := mention_slot[at]
				if !has {
					append(&lists, make([dynamic]domain.Artifact_Mention))
					slot = len(lists) - 1
					mention_slot[at] = slot
				}
				append(&lists[slot], domain.Artifact_Mention{kind = column_text(mstmt, 1), id = column_text(mstmt, 2)})
			}
			sqlite3_finalize(mstmt)
			mentions = lists[:]
		}
	}
	for at, slot in mention_slot do comments[at[0]][at[1]].mentions = mentions[slot][:]
	for &th, i in threads {
		th.comments = comments[i][:]
		th.comment_count = len(th.comments)
	}
	if rc != SQLITE_DONE {
		domain.artifact_comment_threads_destroy(threads[:])
		return nil, acmt_db_error("artifact comment list failed")
	}
	return threads[:], {}
}

content_list_artifact_threads_sqlite :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, filter: domain.Artifact_Thread_Filter) -> ([]domain.Artifact_Comment_Thread, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if _, err := acmt_artifact_current_version(conn, artifact_id, owner); err.code != .None do return nil, err
	limit := filter.limit
	if limit <= 0 || limit > ARTIFACT_THREADS_LIST_MAX do limit = ARTIFACT_THREADS_LIST_MAX
	return acmt_load_threads(conn, artifact_id, owner, filter.status, "", filter.version, limit)
}

content_get_artifact_thread_sqlite :: proc(ctx: rawptr, artifact_id, thread_id: string, owner: domain.User_ID) -> (domain.Artifact_Comment_Thread, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if _, err := acmt_artifact_current_version(conn, artifact_id, owner); err.code != .None do return {}, err
	if thread_id == "" do return {}, domain.domain_error(.Not_Found, "artifact thread not found")
	rows, err := acmt_load_threads(conn, artifact_id, owner, "", thread_id, 0, 1)
	if err.code != .None do return {}, err
	if len(rows) == 0 {
		delete(rows)
		return {}, domain.domain_error(.Not_Found, "artifact thread not found")
	}
	th := rows[0]
	delete(rows)
	return th, {}
}

// content_set_artifact_thread_status_sqlite moves a thread between open and
// resolved. Resolving records resolved_in_version (validated against the
// artifact's versions), resolved_by and resolved_at; reopening clears them.
content_set_artifact_thread_status_sqlite :: proc(ctx: rawptr, change: domain.Artifact_Thread_Status_Change) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	current, cur_err := acmt_artifact_current_version(conn, change.artifact_id, change.owner_user_id)
	if cur_err.code != .None do return cur_err
	ok: bool
	n: int
	switch change.status {
	case domain.ARTIFACT_THREAD_STATUS_RESOLVED:
		resolved_in := change.resolved_in_version
		if resolved_in == 0 do resolved_in = current
		if err := acmt_version_in_range(resolved_in, current); err.code != .None do return err
		ok, n = acmt_status_update(conn, change, resolved_in)
	case domain.ARTIFACT_THREAD_STATUS_OPEN:
		ok, n = acmt_status_update(conn, change, 0)
	case:
		return domain.domain_error(.Validation_Failed, "status must be open or resolved")
	}
	if !ok do return acmt_db_error("could not update artifact thread")
	if n == 0 do return domain.domain_error(.Not_Found, "artifact thread not found")
	return {}
}

@(private = "file")
acmt_status_update :: proc(conn: ^Conn, change: domain.Artifact_Thread_Status_Change, resolved_in: int) -> (bool, int) {
	if change.status == domain.ARTIFACT_THREAD_STATUS_RESOLVED {
		return acmt_write(conn, "UPDATE artifact_comment_threads SET status = 'resolved', resolved_by = ?1, resolved_at = ?2, updated_at = ?2, resolved_in_version = ?6 WHERE thread_id = ?3 AND owner_user_id = ?4 AND artifact_id = ?5;",
			{change.resolved_by, change.at, change.thread_id, string(change.owner_user_id), change.artifact_id}, {i64(resolved_in)})
	}
	return acmt_write(conn, "UPDATE artifact_comment_threads SET status = 'open', resolved_by = '', resolved_at = '', resolved_in_version = 0, updated_at = ?1 WHERE thread_id = ?2 AND owner_user_id = ?3 AND artifact_id = ?4;",
		{change.at, change.thread_id, string(change.owner_user_id), change.artifact_id})
}

// content_delete_artifact_comment_sqlite removes one comment (mentions
// cascade); a thread left without comments is removed too.
content_delete_artifact_comment_sqlite :: proc(ctx: rawptr, artifact_id, thread_id, comment_id: string, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if _, err := acmt_artifact_current_version(conn, artifact_id, owner); err.code != .None do return false, err
	if !exec(conn, "SAVEPOINT artifact_comment_delete;") do return false, acmt_db_error("could not begin artifact comment delete")
	committed := false
	defer if !committed do _ = exec(conn, "ROLLBACK TO artifact_comment_delete; RELEASE artifact_comment_delete;")
	ok, n := acmt_write(conn, "DELETE FROM artifact_comments WHERE comment_id = ?1 AND thread_id = ?2 AND artifact_id = ?3 AND owner_user_id = ?4;", {comment_id, thread_id, artifact_id, string(owner)})
	if !ok do return false, acmt_db_error("could not delete artifact comment")
	if n == 0 do return false, domain.domain_error(.Not_Found, "artifact comment not found")
	ok, n = acmt_write(conn, "DELETE FROM artifact_comment_threads WHERE thread_id = ?1 AND owner_user_id = ?2 AND NOT EXISTS (SELECT 1 FROM artifact_comments c WHERE c.thread_id = ?1);", {thread_id, string(owner)})
	if !ok do return false, acmt_db_error("could not delete artifact thread")
	if !exec(conn, "RELEASE artifact_comment_delete;") do return false, acmt_db_error("could not commit artifact comment delete")
	committed = true
	return n > 0, {}
}

// ---- Threads that mention me (REQ-AML-1..3) ----------------------------------

ARTIFACT_MENTION_THREADS_DEFAULT :: 50

// ACMT_MENTION_MATCH selects the caller's mention rows (alias m) on live
// artifacts (alias a): ?1 owner, ?2 instance, ?3 agent ('' = none), ?4 chain,
// ?5 project. An agent-kind mention counts only on an artifact of the caller's
// chain, or of its project when the artifact has no chain (the wake's scope,
// content.artifact_mention_agent_instance), so sibling instances of the same
// agent on other chains do not see each other's work.
@(private = "file")
ACMT_MENTION_MATCH :: " m.owner_user_id = ?1 AND ((m.mention_kind = 'instance' AND m.mention_id = ?2) OR (?3 <> '' AND m.mention_kind = 'agent' AND m.mention_id = ?3 AND ((?4 <> '' AND COALESCE(a.chain_id, '') = ?4) OR (COALESCE(a.chain_id, '') = '' AND ?5 <> '' AND COALESCE(a.project_id, '') = ?5))))"

// content_list_artifact_mention_threads_sqlite answers one row per matching
// thread with its latest matching mention time and the mentioning comment ids,
// newest first, keyset-paged by (last_mentioned_at, thread_id). It runs one
// aggregate statement over the artifact_comment_mentions_target index; with
// include_comments each returned thread's comments are loaded as for a
// per-artifact list.
content_list_artifact_mention_threads_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, filter: domain.Artifact_Mention_Thread_Filter) -> ([]domain.Artifact_Mention_Thread, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	if filter.instance_id == "" do return nil, domain.domain_error(.Validation_Failed, "instance_id is required")
	limit := filter.limit
	if limit <= 0 do limit = ARTIFACT_MENTION_THREADS_DEFAULT
	if limit > ARTIFACT_THREADS_LIST_MAX do limit = ARTIFACT_THREADS_LIST_MAX
	q := strings.concatenate({
		"SELECT ", ARTIFACT_THREAD_FIELDS, ", MAX(m.created_at), GROUP_CONCAT(DISTINCT m.comment_id), MIN(CASE m.mention_kind WHEN 'instance' THEN 0 ELSE 1 END)",
		" FROM artifact_comment_mentions m",
		" JOIN artifact_comment_threads t ON t.thread_id = m.thread_id AND t.owner_user_id = m.owner_user_id",
		" JOIN artifacts a ON a.artifact_id = t.artifact_id AND a.owner_user_id = t.owner_user_id AND COALESCE(a.deleted_at, '') = ''",
		" WHERE", ACMT_MENTION_MATCH, " AND (?6 = '' OR t.status = ?6)",
		" GROUP BY t.thread_id",
		" HAVING (?7 = '' OR MAX(m.created_at) >= ?7) AND (?8 = '' OR MAX(m.created_at) < ?8 OR (MAX(m.created_at) = ?8 AND t.thread_id < ?9))",
		" ORDER BY MAX(m.created_at) DESC, t.thread_id DESC LIMIT ?10;",
	}, context.temp_allocator)
	stmt, ok := acmt_prepare(conn, q)
	if !ok do return nil, acmt_db_error("artifact mention thread list failed")
	for v, i in ([]string{string(owner), filter.instance_id, filter.agent_id, filter.chain_id, filter.project_id, filter.status, filter.since, filter.cursor_at, filter.cursor_thread_id}) {
		bind_text(stmt, i + 1, v)
	}
	sqlite3_bind_int64(stmt, 10, i64(limit))
	rows := make([dynamic]domain.Artifact_Mention_Thread)
	rc := sqlite3_step(stmt)
	for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		row := domain.Artifact_Mention_Thread{
			thread            = acmt_thread_from_stmt(stmt),
			last_mentioned_at = column_text(stmt, 16),
			mentioned_as      = strings.clone(domain.ARTIFACT_MENTION_INSTANCE if sqlite3_column_int64(stmt, 18) == 0 else domain.ARTIFACT_MENTION_AGENT),
		}
		ids := strings.split(column_text_unowned(stmt, 17), ",", context.temp_allocator)
		list := make([dynamic]string)
		for id in ids do if id != "" do append(&list, strings.clone(id))
		row.mentioning_comment_ids = list[:]
		append(&rows, row)
	}
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		domain.artifact_mention_threads_destroy(rows[:])
		return nil, acmt_db_error("artifact mention thread list failed")
	}
	if filter.include_comments {
		for &row in rows {
			loaded, err := acmt_load_threads(conn, row.thread.artifact_id, owner, "", row.thread.thread_id, 0, 1)
			if err.code != .None {
				domain.artifact_mention_threads_destroy(rows[:])
				return nil, err
			}
			if len(loaded) == 1 {
				domain.artifact_comment_thread_destroy(&row.thread)
				row.thread = loaded[0]
				delete(loaded)
			} else {
				domain.artifact_comment_threads_destroy(loaded)
			}
		}
	} else {
		// comment_count without loading bodies.
		cstmt, cok := acmt_prepare(conn, "SELECT COUNT(*) FROM artifact_comments WHERE thread_id = ?1 AND owner_user_id = ?2;")
		if !cok {
			domain.artifact_mention_threads_destroy(rows[:])
			return nil, acmt_db_error("artifact comment count failed")
		}
		defer sqlite3_finalize(cstmt)
		for &row in rows {
			_ = sqlite3_reset(cstmt)
			bind_text(cstmt, 1, row.thread.thread_id)
			bind_text(cstmt, 2, string(owner))
			if sqlite3_step(cstmt) == SQLITE_ROW do row.thread.comment_count = int(sqlite3_column_int64(cstmt, 0))
		}
	}
	return rows[:], {}
}
