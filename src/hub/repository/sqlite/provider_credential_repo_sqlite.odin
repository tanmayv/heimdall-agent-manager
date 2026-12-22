package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// provider_credentials (migration 398). Insert and replace are one statement each, and
// their triggers write the audit row in it; a delete writes its audit row itself (with
// the real actor) in the same savepoint.
Provider_Credential_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_provider_credential_repository :: proc(impl: ^Provider_Credential_Repo_SQLite, conn: ^Conn) -> iface.Provider_Credential_Repository {
	impl.conn = conn
	return iface.Provider_Credential_Repository{
		ctx = rawptr(impl),
		get = provider_credential_get_sqlite,
		put = provider_credential_put_sqlite,
		delete = provider_credential_delete_sqlite,
		list_writes = provider_credential_list_writes_sqlite,
	}
}

@(private = "file")
pc_open :: proc(ctx: rawptr) -> (^Provider_Credential_Repo_SQLite, bool) {
	impl := (^Provider_Credential_Repo_SQLite)(ctx)
	return impl, impl != nil && impl.conn != nil && impl.conn.db != nil
}

@(private = "file")
pc_prepare :: proc(impl: ^Provider_Credential_Repo_SQLite, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), i32(len(query)), &stmt, nil) != SQLITE_OK do return nil, false
	return stmt, true
}

provider_credential_get_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, provider: string) -> (domain.Provider_Credential, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := pc_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := pc_prepare(impl, "SELECT owner_user_id, provider, kind, envelope, version, updated_at, updated_by FROM provider_credentials WHERE owner_user_id = ? AND provider = ?;")
	if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare provider credential read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, provider)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read the provider credential")
	return domain.Provider_Credential{
		owner_user_id = domain.User_ID(column_text(stmt, 0)), provider = column_text(stmt, 1), kind = column_text(stmt, 2),
		envelope = column_text(stmt, 3), version = sqlite3_column_int64(stmt, 4), updated_at = column_text(stmt, 5),
		updated_by = column_text(stmt, 6),
	}, true, {}
}

provider_credential_put_sqlite :: proc(ctx: rawptr, c: domain.Provider_Credential) -> (domain.Provider_Credential, domain.Domain_Error) {
	{
		guard := tx_repository_enter(.Write)
		defer tx_repository_leave(guard)
		impl, ok := pc_open(ctx)
		if !ok do return {}, domain.domain_error(.Internal_Error, "sqlite repository is not open")
		if c.owner_user_id == "" || c.provider == "" || c.kind == "" || c.envelope == "" || c.updated_at == "" || c.updated_by == "" {
			return {}, domain.domain_error(.Validation_Failed, "owner, provider, kind, envelope, updated_at and updated_by are required")
		}
		stmt, p_ok := pc_prepare(impl, "INSERT INTO provider_credentials (owner_user_id, provider, kind, envelope, version, updated_at, updated_by) VALUES (?1, ?2, ?3, ?4, (SELECT COALESCE(MAX(version), 0) + 1 FROM provider_credential_writes WHERE owner_user_id = ?1 AND provider = ?2), ?5, ?6) ON CONFLICT(owner_user_id, provider) DO UPDATE SET kind = excluded.kind, envelope = excluded.envelope, version = provider_credentials.version + 1, updated_at = excluded.updated_at, updated_by = excluded.updated_by;")
		if !p_ok do return {}, domain.domain_error(.Internal_Error, "failed to prepare provider credential write")
		defer sqlite3_finalize(stmt)
		bind_text(stmt, 1, string(c.owner_user_id))
		bind_text(stmt, 2, c.provider)
		bind_text(stmt, 3, c.kind)
		bind_text(stmt, 4, c.envelope)
		bind_text(stmt, 5, c.updated_at)
		bind_text(stmt, 6, c.updated_by)
		if sqlite3_step(stmt) != SQLITE_DONE do return {}, domain.domain_error(.Validation_Failed, "the provider credential was refused by the store")
	}
	row, found, err := provider_credential_get_sqlite(ctx, c.owner_user_id, c.provider)
	if err.code != .None do return {}, err
	if !found do return {}, domain.domain_error(.Internal_Error, "the provider credential was not stored")
	return row, {}
}

// provider_credential_delete_sqlite removes the credential and audits the delete with
// the real actor and time, both in one savepoint (no trigger: it could only name the
// last writer).
provider_credential_delete_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, provider, actor, at: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := pc_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if actor == "" || at == "" do return false, domain.domain_error(.Validation_Failed, "actor and time are required")
	if !exec(impl.conn, "SAVEPOINT provider_credential_delete;") do return false, domain.domain_error(.Internal_Error, "could not begin provider credential delete")
	done := false
	defer if !done {exec(impl.conn, "ROLLBACK TO provider_credential_delete;"); exec(impl.conn, "RELEASE provider_credential_delete;")}
	audit, a_ok := pc_prepare(impl, "INSERT INTO provider_credential_writes (owner_user_id, provider, action, kind, version, actor, at) SELECT owner_user_id, provider, 'deleted', kind, version, ?3, ?4 FROM provider_credentials WHERE owner_user_id = ?1 AND provider = ?2;")
	if !a_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare provider credential delete audit")
	bind_text(audit, 1, string(owner))
	bind_text(audit, 2, provider)
	bind_text(audit, 3, actor)
	bind_text(audit, 4, at)
	a_rc := sqlite3_step(audit)
	sqlite3_finalize(audit)
	if a_rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to audit the provider credential delete")
	stmt, p_ok := pc_prepare(impl, "DELETE FROM provider_credentials WHERE owner_user_id = ? AND provider = ?;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare provider credential delete")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, provider)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to delete the provider credential")
	if !exec(impl.conn, "RELEASE provider_credential_delete;") do return false, domain.domain_error(.Internal_Error, "could not finish provider credential delete")
	done = true
	return changes == 1, {}
}

provider_credential_list_writes_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, limit: int) -> ([]domain.Provider_Credential_Write, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := pc_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := pc_prepare(impl, "SELECT owner_user_id, provider, action, kind, version, actor, at FROM provider_credential_writes WHERE owner_user_id = ? ORDER BY id LIMIT ?;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare provider credential audit read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, i64(limit if limit > 0 else 1000))
	out := make([dynamic]domain.Provider_Credential_Write)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to read the provider credential audit")
		append(&out, domain.Provider_Credential_Write{
			owner_user_id = domain.User_ID(column_text(stmt, 0)), provider = column_text(stmt, 1), action = column_text(stmt, 2),
			kind = column_text(stmt, 3), version = sqlite3_column_int64(stmt, 4), actor = column_text(stmt, 5), at = column_text(stmt, 6),
		})
	}
	return out[:], {}
}
