package sqlite

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): agent sleep (migration
// agent_sleep_001; contract in iface/agent_sleep.odin).

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

agent_set_sleep_sqlite :: proc(ctx: rawptr, instance_id, wake_on, until: string) -> (bool, domain.Domain_Error) {
	return sleep_update(ctx, "UPDATE agent_instances SET sleep_wake_on = ?2, sleep_until = ?3 WHERE agent_instance_id = ?1;", instance_id, wake_on, until)
}

agent_clear_sleep_if_sqlite :: proc(ctx: rawptr, instance_id, wake_on, until: string) -> (bool, domain.Domain_Error) {
	return sleep_update(ctx, "UPDATE agent_instances SET sleep_wake_on = '', sleep_until = '' WHERE agent_instance_id = ?1 AND sleep_wake_on = ?2 AND sleep_until = ?3 AND (sleep_wake_on != '' OR sleep_until != '');", instance_id, wake_on, until)
}

agent_get_sleep_sqlite :: proc(ctx: rawptr, instance_id: string) -> (iface.Agent_Sleep, bool, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, sleep_wake_on, sleep_until FROM agent_instances WHERE agent_instance_id = ?1;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare sleep lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "sleep could not be read")
	return sleep_row(stmt), true, {}
}

agent_list_sleep_due_sqlite :: proc(ctx: rawptr, now: string) -> ([]iface.Agent_Sleep, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, sleep_wake_on, sleep_until FROM agent_instances WHERE sleep_until != '' AND sleep_until <= ?1 ORDER BY sleep_until, agent_instance_id;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare due sleep list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, now)
	out := make([dynamic]iface.Agent_Sleep)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "due sleeps could not be listed")
		append(&out, sleep_row(stmt))
	}
	return out[:], {}
}

@(private = "file")
sleep_row :: proc(stmt: sqlite3_stmt) -> iface.Agent_Sleep {
	return {
		agent_instance_id = column_text(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		wake_on = column_text(stmt, 2), until = column_text(stmt, 3),
	}
}

@(private = "file")
sleep_update :: proc(ctx: rawptr, query, instance_id, wake_on, until: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare sleep update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id); bind_text(stmt, 2, wake_on); bind_text(stmt, 3, until)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "sleep could not be saved")
	return changes > 0, {}
}
