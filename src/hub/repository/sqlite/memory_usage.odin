package sqlite

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// Uses a separate update from ordinary memory writes: usage neither changes
// content revisions nor invalidates the recall or bootstrap caches.
content_record_memory_usage_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, deltas: []contracts.Memory_Usage_Delta, now: string) -> domain.Domain_Error {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	sql :: `UPDATE memories SET delivered = min(9223372036854775000, delivered + ?),
		retrieved = min(9223372036854775000, retrieved + ?),
		cited = min(9223372036854775000, cited + ?),
		last_used_at = max(last_used_at, ?)
		WHERE owner_user_id = ? AND memory_id = ?;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(sql), -1, &stmt, nil) != SQLITE_OK do return domain.domain_error(.Internal_Error, "failed to prepare memory usage update")
	defer sqlite3_finalize(stmt)
	for d in deltas {
		sqlite3_bind_int64(stmt, 1, d.delivered)
		sqlite3_bind_int64(stmt, 2, d.retrieved)
		sqlite3_bind_int64(stmt, 3, d.cited)
		bind_text(stmt, 4, now)
		bind_text(stmt, 5, string(owner))
		bind_text(stmt, 6, d.memory_id)
		if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to record memory usage")
		sqlite3_reset(stmt)
	}
	return {}
}

content_list_memory_archive_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, after_id: string) -> (contracts.Memory_Archive_Page, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	q :: `SELECT memory_id, status, created_at, updated_at, retrieved, cited
		FROM memories WHERE owner_user_id = ? AND memory_id > ?
		AND status IN ('active', 'superseded') ORDER BY memory_id LIMIT ?;`
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, cstring(q), -1, &stmt, nil) != SQLITE_OK do return {}, domain.domain_error(.Internal_Error, "failed to prepare memory archive scan")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, after_id)
	sqlite3_bind_int64(stmt, 3, contracts.MEMORY_USAGE_BATCH_MAX + 1)
	rows := make([dynamic]contracts.Memory_Archive_Metadata, context.temp_allocator)
	page: contracts.Memory_Archive_Page
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return {}, domain.domain_error(.Internal_Error, "failed to read memory archive metadata")
		if len(rows) == contracts.MEMORY_USAGE_BATCH_MAX {
			page.next_id = rows[len(rows)-1].memory_id
			break
		}
		append(&rows, contracts.Memory_Archive_Metadata{
			memory_id = column_text(stmt, 0), status = column_text(stmt, 1),
			created_at = column_text(stmt, 2), updated_at = column_text(stmt, 3),
			retrieved = sqlite3_column_int64(stmt, 4), cited = sqlite3_column_int64(stmt, 5),
		})
	}
	page.memories = rows[:]
	return page, {}
}
