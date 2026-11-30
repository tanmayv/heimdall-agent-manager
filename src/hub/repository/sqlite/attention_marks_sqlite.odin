package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Sources changed since they were last projected (migration 286).

ATTENTION_LIST_MARKS_SQL :: "SELECT owner_user_id, source_kind, source_id FROM attention_source_marks WHERE (owner_user_id, source_kind, source_id) > (?, ?, ?) ORDER BY owner_user_id, source_kind, source_id LIMIT ?;"

// The live index is walked once; only proposals' JSON is read.
ATTENTION_LIST_EXPIRED_MEMORIES_SQL :: "SELECT owner_user_id, 'memory', substr(card_id, length('crd_mem_') + 1) FROM cards INDEXED BY idx_cards_live WHERE status IN ('pending', 'snoozed') AND provider = 'memory_proposal' AND substr(card_id, 1, length('crd_mem_')) = 'crd_mem_' AND NULLIF(json_extract(CASE WHEN json_valid(details_json) THEN details_json ELSE '{}' END, '$.expires_at'), '') <= ?;"

@(private = "file")
marks_from_stmt :: proc(stmt: sqlite3_stmt) -> ([]iface.Attention_Source_Mark, domain.Domain_Error) {
	out := make([dynamic]iface.Attention_Source_Mark)
	for {
		step_rc := sqlite3_step(stmt)
		if step_rc == SQLITE_DONE do break
		if step_rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "attention mark list failed")
		append(&out, iface.Attention_Source_Mark{owner = domain.User_ID(column_text(stmt, 0)), kind = column_text(stmt, 1), id = column_text(stmt, 2)})
	}
	return out[:], {}
}

attention_list_marks_sqlite :: proc(ctx: rawptr, after: iface.Attention_Source_Mark, limit: int) -> ([]iface.Attention_Source_Mark, domain.Domain_Error) {
	impl, ok := attention_repo_open(ctx)
	if !ok do return nil, not_open()
	stmt: sqlite3_stmt
	query := ATTENTION_LIST_MARKS_SQL
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare attention mark list")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(after.owner))
	bind_text(stmt, 2, after.kind)
	bind_text(stmt, 3, after.id)
	sqlite3_bind_int64(stmt, 4, i64(limit))
	return marks_from_stmt(stmt)
}

attention_clear_mark_sqlite :: proc(ctx: rawptr, mark: iface.Attention_Source_Mark) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)

	impl, ok := attention_repo_open(ctx)
	if !ok do return not_open()
	stmt: sqlite3_stmt
	query := "DELETE FROM attention_source_marks WHERE owner_user_id = ? AND source_kind = ? AND source_id = ?;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return domain.domain_error(.Internal_Error, "failed to prepare attention mark clear")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(mark.owner))
	bind_text(stmt, 2, mark.kind)
	bind_text(stmt, 3, mark.id)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "attention mark clear failed")
	return {}
}

attention_list_expired_memories_sqlite :: proc(ctx: rawptr, now: string) -> ([]iface.Attention_Source_Mark, domain.Domain_Error) {
	impl, ok := attention_repo_open(ctx)
	if !ok do return nil, not_open()
	stmt: sqlite3_stmt
	query := ATTENTION_LIST_EXPIRED_MEMORIES_SQL
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare expired proposal list")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, now)
	return marks_from_stmt(stmt)
}
