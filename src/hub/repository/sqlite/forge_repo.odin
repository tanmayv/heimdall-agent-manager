package sqlite

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Webhook delivery ids are kept this long to answer redeliveries.
FORGE_DELIVERY_KEEP_MS :: 7 * 24 * 60 * 60 * 1000

new_forge_repository :: proc(conn: ^Conn) -> iface.Forge_Repository {
	return {ctx = conn, list_github = fg_list_github, link_github = fg_link_github, unlink_github = fg_unlink_github,
		github_owners = fg_github_owners, drop_github = fg_drop_github, put_state = fg_put_state, take_state = fg_take_state,
		note_delivery = fg_note_delivery, forget_delivery = fg_forget_delivery,
		set_github_user = fg_set_github_user, github_user = fg_github_user, clear_github_user = fg_clear_github_user,
		record_token_mint = fg_record_token_mint, list_token_mints = fg_list_token_mints,
		git_token_scope = fg_git_token_scope}
}

fg_list_github :: proc(ctx: rawptr, owner: string) -> ([]domain.Forge_GitHub_Installation, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, `SELECT installation_id, account_login, account_type, repository_selection, created_at, updated_at
FROM forge_github_installations WHERE owner_user_id=? ORDER BY created_at, installation_id LIMIT 100`, []WD_Arg{owner})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Forge_GitHub_Installation, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not list GitHub installations")
		append(&out, domain.Forge_GitHub_Installation{owner_user_id = owner, installation_id = sqlite3_column_int64(stmt, 0),
			account_login = wd_column(stmt, 1), account_type = wd_column(stmt, 2), repository_selection = wd_column(stmt, 3),
			created_at = sqlite3_column_int64(stmt, 4), updated_at = sqlite3_column_int64(stmt, 5)})
	}
	return out[:], {}
}

fg_link_github :: proc(ctx: rawptr, inst: domain.Forge_GitHub_Installation) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, `INSERT INTO forge_github_installations(owner_user_id, installation_id, account_login, account_type, repository_selection, created_at, updated_at)
VALUES(?,?,?,?,?,?,?) ON CONFLICT(owner_user_id, installation_id) DO UPDATE SET account_login=excluded.account_login,
  account_type=excluded.account_type, repository_selection=excluded.repository_selection, updated_at=excluded.updated_at`,
		inst.owner_user_id, inst.installation_id, inst.account_login, inst.account_type, inst.repository_selection, inst.created_at, inst.updated_at)
	return err
}

fg_unlink_github :: proc(ctx: rawptr, owner: string, installation_id: i64) -> (bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	n, err := wd_exec(conn, "DELETE FROM forge_github_installations WHERE owner_user_id=? AND installation_id=?", owner, installation_id)
	return n > 0, err
}

fg_github_owners :: proc(ctx: rawptr, installation_id: i64) -> ([]string, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT owner_user_id FROM forge_github_installations WHERE installation_id=? ORDER BY owner_user_id LIMIT 1000", []WD_Arg{installation_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]string, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not read GitHub installation owners")
		append(&out, wd_column(stmt, 0))
	}
	return out[:], {}
}

fg_drop_github :: proc(ctx: rawptr, installation_id: i64) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, "DELETE FROM forge_github_installations WHERE installation_id=?", installation_id)
	return err
}

fg_put_state :: proc(ctx: rawptr, state_hash, owner, forge: string, expires_at: i64) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	// Expired states are dropped as new ones are made (no timer).
	if _, err := wd_exec(conn, "DELETE FROM forge_connect_states WHERE expires_at<?", expires_at - 2 * (10 * 60 * 1000)); err.code != .None do return err
	_, err := wd_exec(conn, "INSERT INTO forge_connect_states(state_hash, owner_user_id, forge, expires_at) VALUES(?,?,?,?)", state_hash, owner, forge, expires_at)
	return err
}

fg_take_state :: proc(ctx: rawptr, state_hash, forge: string, now: i64) -> (string, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "DELETE FROM forge_connect_states WHERE state_hash=? AND forge=? RETURNING owner_user_id, expires_at", []WD_Arg{state_hash, forge})
	if err.code != .None do return "", false, err
	owner: string
	expires: i64
	rc := sqlite3_step(stmt)
	found := rc == SQLITE_ROW
	if found {
		owner, expires = wd_column(stmt, 0), sqlite3_column_int64(stmt, 1)
		rc = sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE do return "", false, wd_error("could not read the connect state")
	if !found || expires < now do return "", false, {}
	return owner, true, {}
}

fg_note_delivery :: proc(ctx: rawptr, delivery_id: string, at: i64) -> (bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, err := wd_exec(conn, "DELETE FROM forge_webhook_deliveries WHERE received_at<?", at - FORGE_DELIVERY_KEEP_MS); err.code != .None do return false, err
	n, err := wd_exec(conn, "INSERT OR IGNORE INTO forge_webhook_deliveries(delivery_id, received_at) VALUES(?,?)", delivery_id, at)
	return n > 0, err
}

fg_forget_delivery :: proc(ctx: rawptr, delivery_id: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, "DELETE FROM forge_webhook_deliveries WHERE delivery_id=?", delivery_id)
	return err
}

fg_set_github_user :: proc(ctx: rawptr, owner: string, github_user_id: i64, login: string, at: i64) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, `INSERT INTO forge_github_users(owner_user_id, github_user_id, login, updated_at) VALUES(?,?,?,?)
ON CONFLICT(owner_user_id) DO UPDATE SET github_user_id=excluded.github_user_id, login=excluded.login, updated_at=excluded.updated_at`,
		owner, github_user_id, login, at)
	return err
}

fg_github_user :: proc(ctx: rawptr, owner: string) -> (string, i64, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT login, github_user_id FROM forge_github_users WHERE owner_user_id=?", []WD_Arg{owner})
	if err.code != .None do return "", 0, false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return "", 0, false, {}
	if rc != SQLITE_ROW do return "", 0, false, domain.domain_error(.Internal_Error, "failed to read the GitHub login")
	return strings.clone(column_text(stmt, 0), context.temp_allocator), sqlite3_column_int64(stmt, 1), true, {}
}

fg_clear_github_user :: proc(ctx: rawptr, owner: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, "DELETE FROM forge_github_users WHERE owner_user_id=?", owner)
	return err
}

fg_record_token_mint :: proc(ctx: rawptr, row: iface.Forge_Token_Mint) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	_, err := wd_exec(conn, `INSERT INTO forge_git_token_mints(owner_user_id, bridge_id, repo_id, installation_id, outcome, reason, created_at) VALUES(?,?,?,?,?,?,?)`,
		row.owner_user_id, row.bridge_id, row.repo_id, row.installation_id, row.outcome, row.reason, row.created_at)
	return err
}

fg_list_token_mints :: proc(ctx: rawptr, owner: string, limit: int) -> ([]iface.Forge_Token_Mint, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, `SELECT owner_user_id, bridge_id, repo_id, installation_id, outcome, reason, created_at
FROM forge_git_token_mints WHERE owner_user_id=? ORDER BY id LIMIT ?`, []WD_Arg{owner, i64(limit if limit > 0 else 1000)})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]iface.Forge_Token_Mint, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to read token mints")
		append(&out, iface.Forge_Token_Mint{
			owner_user_id = strings.clone(column_text(stmt, 0), context.temp_allocator), bridge_id = strings.clone(column_text(stmt, 1), context.temp_allocator),
			repo_id = strings.clone(column_text(stmt, 2), context.temp_allocator), installation_id = sqlite3_column_int64(stmt, 3),
			outcome = strings.clone(column_text(stmt, 4), context.temp_allocator), reason = strings.clone(column_text(stmt, 5), context.temp_allocator),
			created_at = sqlite3_column_int64(stmt, 6),
		})
	}
	return out[:], {}
}

// fg_git_token_scope: see iface.Forge_Repository.git_token_scope. A waiting claim
// (phase 'waiting') is not live work; a Done task leaves the set once its merge
// settles (merge_pending, migration 263, cleared by merged or merge_conflict).
fg_git_token_scope :: proc(ctx: rawptr, owner, bridge_id, repo_id: string) -> (bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	if owner == "" || bridge_id == "" || repo_id == "" do return false, {}
	stmt, err := wd_prepare(conn, `SELECT
  EXISTS(SELECT 1 FROM task_leases l JOIN tasks t ON t.task_id = l.task_id
         WHERE l.owner_user_id = ?1 AND t.owner_user_id = ?1 AND t.repo_id = ?3 AND l.bridge_id = ?2
           AND l.phase = 'active' AND l.kind IN ('work', 'review'))
  OR EXISTS(SELECT 1 FROM tasks t
         WHERE t.owner_user_id = ?1 AND t.repo_id = ?3 AND t.state = 'done' AND t.merge_pending = 1
           AND (SELECT json_extract(e.payload_json, '$.bridge_id') FROM task_events e
                WHERE e.task_id = t.task_id AND e.kind = 'lease_granted'
                  AND coalesce(json_extract(e.payload_json, '$.kind'), 'work') = 'work'
                ORDER BY e.event_id DESC LIMIT 1) = ?2)`, []WD_Arg{owner, bridge_id, repo_id})
	if err.code != .None do return false, err
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return false, wd_error("could not read the git token scope")
	return sqlite3_column_int64(stmt, 0) != 0, {}
}
