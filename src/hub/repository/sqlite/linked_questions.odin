package sqlite

import "core:strings"
import domain "odin_test:hub/domain"

content_bind_linked_question_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, source: string, task: domain.Task_ID) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Content_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt
	q := `INSERT INTO linked_questions (source_message_id, owner_user_id, task_id)
		VALUES (?, ?, ?) ON CONFLICT(source_message_id) DO NOTHING;`
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
		return domain.domain_error(.Internal_Error, "failed to prepare question link")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, source)
	bind_text(stmt, 2, string(owner))
	bind_text(stmt, 3, string(task))
	rc, changed := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to bind question")
	if changed == 0 do return domain.domain_error(.Conflict, "That question has already been linked.")
	return {}
}

content_linked_question_task_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, source: string) -> (domain.Task_ID, domain.Domain_Error) {
	impl := (^Content_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt
	q := `SELECT task_id FROM linked_questions WHERE owner_user_id = ? AND source_message_id = ?;`
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
		return "", domain.domain_error(.Internal_Error, "failed to prepare question link lookup")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, source)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return "", {}
	case SQLITE_ROW: return domain.Task_ID(column_text(stmt, 0)), {}
	}
	return "", domain.domain_error(.Internal_Error, "failed to read question link")
}

attention_linked_question_tasks_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, instance: string) -> ([]domain.Task_ID, domain.Domain_Error) {
	impl, ok := attention_repo_open(ctx)
	if !ok do return nil, not_open()
	stmt: sqlite3_stmt
	q := `SELECT t.task_id FROM linked_questions l
		CROSS JOIN tasks t ON t.task_id = l.task_id AND t.owner_user_id = l.owner_user_id
		CROSS JOIN chat_messages m ON m.message_id = l.source_message_id AND m.owner_user_id = l.owner_user_id
		WHERE l.owner_user_id = ? AND m.sender_agent_instance_id = ?
		  AND t.state NOT IN ('done','cancelled')
		  AND CASE WHEN json_valid(t.blocked_on_json) THEN json_extract(t.blocked_on_json, '$.source_message_id') = m.message_id ELSE false END;`
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare linked task lookup")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, instance)
	out := make([dynamic]domain.Task_ID, context.temp_allocator)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return out[:], {}
		case SQLITE_ROW: append(&out, domain.Task_ID(column_text(stmt, 0)))
		case: return nil, domain.domain_error(.Internal_Error, "failed to read linked tasks")
		}
	}
}
