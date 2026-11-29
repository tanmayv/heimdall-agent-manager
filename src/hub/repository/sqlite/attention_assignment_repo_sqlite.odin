package sqlite

import "core:strings"
import domain "odin_test:hub/domain"

ASSIGNMENT_FIELDS :: "owner_user_id, request_id, request_payload, card_id, source_marker, source_task_id, work_task_id, chain_id, agent_id, instance_id, agent_name, previous_assignee, previous_block, fix, status, attempt_no, decision_targets_json"

attention_assignment_insert_sqlite :: proc(ctx: rawptr, a: domain.Attention_Assignment) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Taskchain_Repo_SQLite)(ctx)
	stmt, err := assignment_prepare(impl, "INSERT INTO attention_assignments (" + ASSIGNMENT_FIELDS + ") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);", "attention assignment insert")
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	values := []string{string(a.owner), a.request_id, a.request_payload, string(a.card_id), a.source_marker, string(a.source_task_id), string(a.work_task_id), string(a.chain_id), a.agent_id, a.instance_id, a.agent_name, a.previous_assignee, a.previous_block}
	for value, i in values do bind_text(stmt, i + 1, value)
	sqlite3_bind_int64(stmt, 14, i64(a.fix))
	bind_text(stmt, 15, a.status)
	sqlite3_bind_int64(stmt, 16, i64(a.attempt_no))
	bind_text(stmt, 17, a.decision_targets_json)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Conflict, "attention assignment could not be stored")
	return {}
}

attention_assignment_list_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, key: domain.Attention_Assignment_Key, value: string, open_only: bool) -> ([]domain.Attention_Assignment, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	impl := (^Taskchain_Repo_SQLite)(ctx)
	key_columns := [domain.Attention_Assignment_Key]string{.Request="request_id", .Card="card_id", .Source_Task="source_task_id", .Work_Task="work_task_id", .Instance="instance_id", .Agent="agent_id"}
	assert(owner != "" || (key == .Instance && open_only))
	sql := strings.concatenate({"SELECT ", ASSIGNMENT_FIELDS, " FROM attention_assignments WHERE ", key_columns[key], "=?", " AND owner_user_id=?" if owner != "" else "", " AND status='assigned'" if open_only else "", " ORDER BY rowid DESC", " LIMIT 1" if key == .Card || key == .Request || key == .Work_Task else "", ";"}, context.temp_allocator)
	stmt, err := assignment_prepare(impl, sql, "attention assignment lookup")
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, value)
	if owner != "" do bind_text(stmt, 2, string(owner))
	out := make([dynamic]domain.Attention_Assignment)
	for rc := sqlite3_step(stmt); rc != SQLITE_DONE; rc = sqlite3_step(stmt) {
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "attention assignment lookup failed")
		append(&out, domain.Attention_Assignment{
			owner=domain.User_ID(column_text(stmt, 0)), request_id=column_text(stmt, 1), request_payload=column_text(stmt, 2),
			card_id=domain.Card_ID(column_text(stmt, 3)), source_marker=column_text(stmt, 4), source_task_id=domain.Task_ID(column_text(stmt, 5)),
			work_task_id=domain.Task_ID(column_text(stmt, 6)), chain_id=domain.Task_Chain_ID(column_text(stmt, 7)),
			agent_id=column_text(stmt, 8), instance_id=column_text(stmt, 9), agent_name=column_text(stmt, 10),
			previous_assignee=column_text(stmt, 11), previous_block=column_text(stmt, 12), fix=sqlite3_column_int64(stmt, 13) != 0,
			status=column_text(stmt, 14), attempt_no=int(sqlite3_column_int64(stmt, 15)), decision_targets_json=column_text(stmt,16),
		})
	}
	return out[:], {}
}

attention_assignment_update_sqlite :: proc(ctx: rawptr, a: domain.Attention_Assignment) -> domain.Domain_Error {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Taskchain_Repo_SQLite)(ctx)
	stmt, err := assignment_prepare(impl, "UPDATE attention_assignments SET status=?, instance_id=?, attempt_no=? WHERE owner_user_id=? AND request_id=? AND status='assigned';", "attention assignment update")
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, a.status)
	bind_text(stmt, 2, a.instance_id)
	sqlite3_bind_int64(stmt, 3, i64(a.attempt_no))
	bind_text(stmt, 4, string(a.owner))
	bind_text(stmt, 5, a.request_id)
	rc, changed := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE || changed != 1 do return domain.domain_error(.Conflict, "attention assignment changed")
	return {}
}

@(private = "file")
assignment_prepare :: proc(impl: ^Taskchain_Repo_SQLite, sql: string, what: string) -> (sqlite3_stmt, domain.Domain_Error) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(sql, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, what)
	}
	return stmt, {}
}
