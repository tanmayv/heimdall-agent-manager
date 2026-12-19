package sqlite

import "core:c"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"

// sandbox_access_decisions (migration 392, docs/specs/sandboxed-agents.md §5.12).
// Supersession is the table's BEFORE INSERT trigger, so an insert is one
// statement: the older live decision for the key is revoked atomically.
Sandbox_Access_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_sandbox_access_repository :: proc(impl: ^Sandbox_Access_Repo_SQLite, conn: ^Conn) -> iface.Sandbox_Access_Repository {
	impl.conn = conn
	return iface.Sandbox_Access_Repository{
		ctx = rawptr(impl),
		insert = sandbox_access_insert_sqlite,
		lookup = sandbox_access_lookup_sqlite,
		list_by_project = sandbox_access_list_sqlite,
		revoke = sandbox_access_revoke_sqlite,
	}
}

@(private = "file")
SANDBOX_ACCESS_COLUMNS :: "decision_id, owner_user_id, project_id, chain_id, resource, target_key, target_sealed, decision, grant_mac, created_at, revoked_at"

@(private = "file")
sandbox_access_row :: proc(stmt: sqlite3_stmt) -> domain.Sandbox_Access_Decision {
	return domain.Sandbox_Access_Decision{
		decision_id = column_text(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		project_id = column_text(stmt, 2), chain_id = column_text(stmt, 3), resource = column_text(stmt, 4),
		target_key = column_text(stmt, 5), target_sealed = column_text(stmt, 6), decision = column_text(stmt, 7),
		grant_mac = column_text(stmt, 8), created_at = column_text(stmt, 9), revoked_at = column_text(stmt, 10),
	}
}

@(private = "file")
sandbox_access_open :: proc(ctx: rawptr) -> (^Sandbox_Access_Repo_SQLite, bool) {
	impl := (^Sandbox_Access_Repo_SQLite)(ctx)
	return impl, impl != nil && impl.conn != nil && impl.conn.db != nil
}

sandbox_access_insert_sqlite :: proc(ctx: rawptr, d: domain.Sandbox_Access_Decision) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := sandbox_access_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	query :: "INSERT INTO sandbox_access_decisions (" + SANDBOX_ACCESS_COLUMNS + ") VALUES (?,?,?,?,?,?,?,?,?,?,'');"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &stmt, nil) != SQLITE_OK do return domain.domain_error(.Internal_Error, "failed to prepare sandbox access insert")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, d.decision_id); bind_text(stmt, 2, string(d.owner_user_id)); bind_text(stmt, 3, d.project_id)
	bind_text(stmt, 4, d.chain_id); bind_text(stmt, 5, d.resource); bind_text(stmt, 6, d.target_key)
	bind_text(stmt, 7, d.target_sealed); bind_text(stmt, 8, d.decision); bind_text(stmt, 9, d.grant_mac)
	bind_text(stmt, 10, d.created_at)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Validation_Failed, "sandbox access decision was refused")
	return {}
}

sandbox_access_lookup_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project_id, chain_id, resource, target_key: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := sandbox_access_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	query :: "SELECT " + SANDBOX_ACCESS_COLUMNS + " FROM sandbox_access_decisions WHERE owner_user_id = ? AND project_id = ? AND chain_id = ? AND resource = ? AND target_key = ? AND revoked_at = '' ORDER BY created_at DESC, rowid DESC LIMIT 1;"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &stmt, nil) != SQLITE_OK do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare sandbox access lookup")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner)); bind_text(stmt, 2, project_id); bind_text(stmt, 3, chain_id)
	bind_text(stmt, 4, resource); bind_text(stmt, 5, target_key)
	if sqlite3_step(stmt) != SQLITE_ROW do return {}, false, {}
	return sandbox_access_row(stmt), true, {}
}

sandbox_access_list_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, project_id: string, include_revoked: bool, limit: int) -> ([]domain.Sandbox_Access_Decision, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := sandbox_access_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	query :: "SELECT " + SANDBOX_ACCESS_COLUMNS + " FROM sandbox_access_decisions WHERE owner_user_id = ? AND project_id = ? AND (? = 1 OR revoked_at = '') ORDER BY created_at DESC, rowid DESC LIMIT ?;"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare sandbox access list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner)); bind_text(stmt, 2, project_id)
	sqlite3_bind_int(stmt, 3, 1 if include_revoked else 0)
	sqlite3_bind_int(stmt, 4, c.int(clamp(limit, 1, 500)))
	out := make([dynamic]domain.Sandbox_Access_Decision)
	for sqlite3_step(stmt) == SQLITE_ROW do append(&out, sandbox_access_row(stmt))
	return out[:], {}
}

sandbox_access_revoke_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, decision_id, revoked_at: string) -> (domain.Sandbox_Access_Decision, bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := sandbox_access_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	update :: "UPDATE sandbox_access_decisions SET revoked_at = ? WHERE decision_id = ? AND owner_user_id = ? AND revoked_at = '';"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(update))), -1, &stmt, nil) != SQLITE_OK do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare sandbox access revoke")
	bind_text(stmt, 1, revoked_at); bind_text(stmt, 2, decision_id); bind_text(stmt, 3, string(owner))
	rc, changes := step_changes(impl.conn.db, stmt)
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE do return {}, false, domain.domain_error(.Internal_Error, "sandbox access revoke failed")
	if changes != 1 do return {}, false, {}
	query :: "SELECT " + SANDBOX_ACCESS_COLUMNS + " FROM sandbox_access_decisions WHERE decision_id = ? AND owner_user_id = ?;"
	sel: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &sel, nil) != SQLITE_OK do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare sandbox access read")
	defer sqlite3_finalize(sel)
	bind_text(sel, 1, decision_id); bind_text(sel, 2, string(owner))
	if sqlite3_step(sel) != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "revoked sandbox access decision vanished")
	return sandbox_access_row(sel), true, {}
}
