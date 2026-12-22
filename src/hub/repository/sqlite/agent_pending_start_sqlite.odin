package sqlite

// Pending starts (C4.2a, migration 399; contract in iface/agent_pending_start.odin).

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// A pending start may launch only while its instance is not running and was not
// stopped by its owner, and its chain (if any) is still active.
@(private = "file")
PENDING_START_LAUNCHABLE_SQL :: " AND stopped_by = '' AND runtime_status NOT IN ('running','idle','busy','launching','starting','stopping','blocked') AND (chain_id = '' OR NOT EXISTS (SELECT 1 FROM task_chains c WHERE c.chain_id = agent_instances.chain_id AND c.status != 'active'))"

agent_pending_start_set_sqlite :: proc(ctx: rawptr, instance_id, reason, now: string) -> (bool, domain.Domain_Error) {
	return pending_start_update(ctx, "UPDATE agent_instances SET pending_start_reason = ?2, pending_start_at = ?3 WHERE agent_instance_id = ?1 AND pending_start_reason = '';", instance_id, reason, now)
}

agent_pending_start_take_sqlite :: proc(ctx: rawptr, instance_id: string) -> (bool, domain.Domain_Error) {
	return pending_start_update(ctx, "UPDATE agent_instances SET pending_start_reason = '', pending_start_at = '' WHERE agent_instance_id = ?1 AND pending_start_reason != ''" + PENDING_START_LAUNCHABLE_SQL + ";", instance_id, "")
}

agent_pending_start_clear_sqlite :: proc(ctx: rawptr, instance_id: string) -> (bool, domain.Domain_Error) {
	return pending_start_update(ctx, "UPDATE agent_instances SET pending_start_reason = '', pending_start_at = '' WHERE agent_instance_id = ?1 AND pending_start_reason != '';", instance_id, "")
}

agent_pending_start_clear_chain_sqlite :: proc(ctx: rawptr, chain_id: string) -> (int, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "UPDATE agent_instances SET pending_start_reason = '', pending_start_at = '' WHERE chain_id = ?1 AND pending_start_reason != '';"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return 0, domain.domain_error(.Internal_Error, "failed to prepare pending start clear")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, chain_id)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return 0, domain.domain_error(.Internal_Error, "pending starts could not be cleared")
	return changes, {}
}

agent_pending_start_get_sqlite :: proc(ctx: rawptr, instance_id: string) -> (string, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT pending_start_reason FROM agent_instances WHERE agent_instance_id = ?1;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return "", domain.domain_error(.Internal_Error, "failed to prepare pending start lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return "", {}
	return column_text(stmt, 0), {}
}

agent_pending_start_list_sqlite :: proc(ctx: rawptr, bridge_id: string) -> ([]iface.Agent_Pending_Start, domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	query := "SELECT agent_instance_id, owner_user_id, bridge_id, chain_id, pending_start_reason, pending_start_at FROM agent_instances WHERE pending_start_reason != '' AND (?1 = '' OR bridge_id = ?1) ORDER BY updated_at, agent_instance_id;"
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare pending start list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	out := make([dynamic]iface.Agent_Pending_Start)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "pending starts could not be listed")
		append(&out, iface.Agent_Pending_Start{
			agent_instance_id = column_text(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)),
			bridge_id = column_text(stmt, 2), chain_id = column_text(stmt, 3), reason = column_text(stmt, 4), set_at = column_text(stmt, 5),
		})
	}
	return out[:], {}
}

@(private = "file")
pending_start_update :: proc(ctx: rawptr, query, instance_id, reason: string, now := "") -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Agent_Repo_SQLite)(ctx)
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, domain.domain_error(.Internal_Error, "failed to prepare pending start update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id)
	if reason != "" do bind_text(stmt, 2, reason)
	if now != "" do bind_text(stmt, 3, now)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "pending start could not be saved")
	return changes > 0, {}
}
