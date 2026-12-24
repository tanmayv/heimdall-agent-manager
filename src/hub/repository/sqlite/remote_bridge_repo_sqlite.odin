package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// remote_bridges (migration 395). One statement per write; the triggers guard the
// allowed transitions and write the audit row in the same statement.
Remote_Bridge_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_remote_bridge_repository :: proc(impl: ^Remote_Bridge_Repo_SQLite, conn: ^Conn) -> iface.Remote_Bridge_Repository {
	impl.conn = conn
	return iface.Remote_Bridge_Repository{
		ctx = rawptr(impl),
		get = remote_bridge_get_sqlite,
		ensure = remote_bridge_ensure_sqlite,
		transition = remote_bridge_transition_sqlite,
		list_transitions = remote_bridge_list_transitions_sqlite,
		allowed = remote_bridge_allowed_sqlite,
		find_by_bridge = remote_bridge_find_by_bridge_sqlite,
		list_in_states = remote_bridge_list_in_states_sqlite,
		set_bridge_kind = remote_bridge_set_bridge_kind_sqlite,
		other_live_family = remote_bridge_other_live_family_sqlite,
		bridge_kind = remote_bridge_kind_sqlite,
		set_start = remote_bridge_set_start_sqlite,
		set_enrol_marker = remote_bridge_set_enrol_marker_sqlite,
		clear_enrol_marker = remote_bridge_clear_enrol_marker_sqlite,
	}
}

@(private = "file")
REMOTE_BRIDGE_COLUMNS :: "owner_user_id, bridge_id, state, state_version, last_error, created_at, updated_at, start_id, boot_verifier, enrol_nonce, enrol_expires_at"

@(private = "file")
rb_open :: proc(ctx: rawptr) -> (^Remote_Bridge_Repo_SQLite, bool) {
	impl := (^Remote_Bridge_Repo_SQLite)(ctx)
	return impl, impl != nil && impl.conn != nil && impl.conn.db != nil
}

@(private = "file")
rb_prepare :: proc(impl: ^Remote_Bridge_Repo_SQLite, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), i32(len(query)), &stmt, nil) != SQLITE_OK do return nil, false
	return stmt, true
}

@(private = "file")
rb_row :: proc(stmt: sqlite3_stmt) -> (domain.Remote_Bridge, bool) {
	state, ok := domain.remote_bridge_state_from_string(column_text(stmt, 2))
	return domain.Remote_Bridge{
		owner_user_id = domain.User_ID(column_text(stmt, 0)), bridge_id = column_text(stmt, 1), state = state,
		state_version = sqlite3_column_int64(stmt, 3), last_error = column_text(stmt, 4),
		created_at = column_text(stmt, 5), updated_at = column_text(stmt, 6),
		start_id = column_text(stmt, 7), boot_verifier = column_text(stmt, 8),
		enrol_nonce = column_text(stmt, 9), enrol_expires_at = column_text(stmt, 10),
	}, ok
}

remote_bridge_get_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT " + REMOTE_BRIDGE_COLUMNS + " FROM remote_bridges WHERE owner_user_id = ?;")
	if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare remote bridge read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read the remote bridge")
	row, row_ok := rb_row(stmt)
	if !row_ok do return {}, false, domain.domain_error(.Internal_Error, "the stored remote bridge state is unknown")
	return row, true, {}
}

remote_bridge_ensure_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, now: string) -> (domain.Remote_Bridge, domain.Domain_Error) {
	{
		guard := tx_repository_enter(.Write)
		defer tx_repository_leave(guard)
		impl, ok := rb_open(ctx)
		if !ok do return {}, domain.domain_error(.Internal_Error, "sqlite repository is not open")
		if owner == "" || now == "" do return {}, domain.domain_error(.Validation_Failed, "owner and now are required")
		stmt, p_ok := rb_prepare(impl, "INSERT INTO remote_bridges (owner_user_id, last_reason, created_at, updated_at) VALUES (?, 'created', ?, ?) ON CONFLICT(owner_user_id) DO NOTHING;")
		if !p_ok do return {}, domain.domain_error(.Internal_Error, "failed to prepare remote bridge create")
		defer sqlite3_finalize(stmt)
		bind_text(stmt, 1, string(owner))
		bind_text(stmt, 2, now)
		bind_text(stmt, 3, now)
		if sqlite3_step(stmt) != SQLITE_DONE do return {}, domain.domain_error(.Internal_Error, "failed to create the remote bridge")
	}
	row, found, err := remote_bridge_get_sqlite(ctx, owner)
	if err.code != .None do return {}, err
	if !found do return {}, domain.domain_error(.Internal_Error, "the remote bridge was not created")
	return row, {}
}

remote_bridge_transition_sqlite :: proc(ctx: rawptr, c: domain.Remote_Bridge_Change) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	changed := false
	{
		guard := tx_repository_enter(.Write)
		defer tx_repository_leave(guard)
		impl, ok := rb_open(ctx)
		if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
		if c.owner_user_id == "" || c.now == "" || c.expected_version < 1 do return {}, false, domain.domain_error(.Validation_Failed, "owner, now and expected_version are required")
		// One statement: the compare-and-set, the reason/actor the audit trigger copies,
		// (optionally) the enrolled bridge id, and the clearing of the stored start
		// (migration 397) on a move to disabled or needs_reenroll, and the enrolment
		// marker (migration 402) on every move. The guard trigger
		// refuses a transition that is not allowed.
		stmt, p_ok := rb_prepare(impl, "UPDATE remote_bridges SET state = ?1, state_version = state_version + 1, last_error = ?2, last_reason = ?3, last_actor_kind = ?4, last_actor_id = ?5, bridge_id = CASE WHEN ?6 != '' THEN ?7 ELSE bridge_id END, updated_at = ?8, start_id = CASE WHEN ?1 IN ('disabled', 'needs_reenroll') THEN '' ELSE start_id END, boot_verifier = CASE WHEN ?1 IN ('disabled', 'needs_reenroll') THEN '' ELSE boot_verifier END, enrol_nonce = '', enrol_expires_at = '' WHERE owner_user_id = ?9 AND state = ?10 AND state_version = ?11;")
		if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare remote bridge transition")
		defer sqlite3_finalize(stmt)
		bind_text(stmt, 1, domain.remote_bridge_state_string(c.to_state))
		bind_text(stmt, 2, c.last_error)
		bind_text(stmt, 3, c.reason)
		bind_text(stmt, 4, domain.REMOTE_BRIDGE_ACTOR_IDS[c.actor_kind])
		bind_text(stmt, 5, c.actor_id)
		bind_text(stmt, 6, c.bridge_id)
		bind_text(stmt, 7, c.bridge_id)
		bind_text(stmt, 8, c.now)
		bind_text(stmt, 9, string(c.owner_user_id))
		bind_text(stmt, 10, domain.remote_bridge_state_string(c.expected_state))
		sqlite3_bind_int64(stmt, 11, c.expected_version)
		rc, changes := step_changes(impl.conn.db, stmt)
		if rc != SQLITE_DONE do return {}, false, domain.domain_error(.Validation_Failed, "remote bridge transition not allowed")
		changed = changes == 1
	}
	row, found, err := remote_bridge_get_sqlite(ctx, c.owner_user_id)
	if err.code != .None do return {}, false, err
	if !found do return {}, false, domain.domain_error(.Not_Found, "no remote bridge for this owner")
	return row, changed, {}
}

remote_bridge_list_transitions_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, limit: int) -> ([]domain.Remote_Bridge_Transition, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT owner_user_id, bridge_id, from_state, to_state, state_version, reason, actor_kind, actor_id, at FROM remote_bridge_transitions WHERE owner_user_id = ? ORDER BY id LIMIT ?;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare remote bridge audit read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, i64(limit if limit > 0 else 1000))
	out := make([dynamic]domain.Remote_Bridge_Transition)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to read the remote bridge audit")
		append(&out, domain.Remote_Bridge_Transition{
			owner_user_id = domain.User_ID(column_text(stmt, 0)), bridge_id = column_text(stmt, 1), from_state = column_text(stmt, 2),
			to_state = column_text(stmt, 3), state_version = sqlite3_column_int64(stmt, 4), reason = column_text(stmt, 5),
			actor_kind = column_text(stmt, 6), actor_id = column_text(stmt, 7), at = column_text(stmt, 8),
		})
	}
	return out[:], {}
}

remote_bridge_allowed_sqlite :: proc(ctx: rawptr) -> ([][2]string, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT from_state, to_state FROM remote_bridge_allowed_transitions ORDER BY from_state, to_state;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare allowed transitions read")
	defer sqlite3_finalize(stmt)
	out := make([dynamic][2]string)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to read allowed transitions")
		append(&out, [2]string{column_text(stmt, 0), column_text(stmt, 1)})
	}
	return out[:], {}
}

remote_bridge_find_by_bridge_sqlite :: proc(ctx: rawptr, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if bridge_id == "" do return {}, false, {}
	stmt, p_ok := rb_prepare(impl, "SELECT " + REMOTE_BRIDGE_COLUMNS + " FROM remote_bridges WHERE bridge_id = ? LIMIT 1;")
	if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare remote bridge read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read the remote bridge")
	row, row_ok := rb_row(stmt)
	if !row_ok do return {}, false, domain.domain_error(.Internal_Error, "the stored remote bridge state is unknown")
	return row, true, {}
}

remote_bridge_list_in_states_sqlite :: proc(ctx: rawptr, states: []domain.Remote_Bridge_State) -> ([]domain.Remote_Bridge, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	out := make([dynamic]domain.Remote_Bridge)
	stmt, p_ok := rb_prepare(impl, "SELECT " + REMOTE_BRIDGE_COLUMNS + " FROM remote_bridges WHERE state = ? ORDER BY owner_user_id;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare remote bridge list")
	defer sqlite3_finalize(stmt)
	for st in states {
		sqlite3_reset(stmt)
		bind_text(stmt, 1, domain.remote_bridge_state_string(st))
		for {
			rc := sqlite3_step(stmt)
			if rc == SQLITE_DONE do break
			if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to list remote bridges")
			row, row_ok := rb_row(stmt)
			if row_ok do append(&out, row)
		}
	}
	return out[:], {}
}

remote_bridge_set_bridge_kind_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string, remote: bool) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "UPDATE bridges SET kind = ? WHERE bridge_id = ? AND owner_user_id = ?;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare bridge kind update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, "remote" if remote else "local")
	bind_text(stmt, 2, bridge_id)
	bind_text(stmt, 3, string(owner))
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to update the bridge kind")
	return changes == 1, {}
}

remote_bridge_other_live_family_sqlite :: proc(ctx: rawptr, bridge_id, family_id: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT 1 FROM bridge_tokens WHERE bridge_id = ? AND family_id != ? AND revoked_at = '' LIMIT 1;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare token family read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	bind_text(stmt, 2, family_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW do return true, {}
	if rc == SQLITE_DONE do return false, {}
	return false, domain.domain_error(.Internal_Error, "failed to read token families")
}

remote_bridge_kind_sqlite :: proc(ctx: rawptr, bridge_id: string) -> (string, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return "", false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT kind FROM bridges WHERE bridge_id = ?;")
	if !p_ok do return "", false, domain.domain_error(.Internal_Error, "failed to prepare bridge kind read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return "", false, {}
	if rc != SQLITE_ROW do return "", false, domain.domain_error(.Internal_Error, "failed to read the bridge kind")
	return column_text(stmt, 0), true, {}
}

// remote_bridge_set_start_sqlite stores a start answer under its guard (one statement;
// state_version and updated_at are left alone so no lifecycle CAS or backoff moves).
remote_bridge_set_start_sqlite :: proc(ctx: rawptr, a: domain.Remote_Bridge_Start_Answer) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if a.owner_user_id == "" || a.version < 1 do return false, domain.domain_error(.Validation_Failed, "owner and version are required")
	query: string
	switch a.guard {
	case .Kick:
		// The kick's own starting version, or its direct successor in connected (the
		// only move out of that version that keeps this start running).
		query = "UPDATE remote_bridges SET start_id = ?1, boot_verifier = ?2 WHERE owner_user_id = ?3 AND ((state = 'starting' AND state_version = ?4) OR (state = 'connected' AND state_version = ?4 + 1));"
	case .Status_Read:
		query = "UPDATE remote_bridges SET start_id = ?1, boot_verifier = ?2 WHERE owner_user_id = ?3 AND state_version = ?4 AND state IN ('sleeping', 'starting', 'connected', 'draining');"
	}
	stmt, p_ok := rb_prepare(impl, query)
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare remote bridge start update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, a.start_id)
	bind_text(stmt, 2, a.boot_verifier)
	bind_text(stmt, 3, string(a.owner_user_id))
	sqlite3_bind_int64(stmt, 4, a.version)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to store the remote bridge start")
	return changes == 1, {}
}

// remote_bridge_set_enrol_marker_sqlite records the Enable ceremony's marker (migration
// 402) for a record that is still disabled or needs_reenroll at the version Enable
// read. One statement; state_version and updated_at are left alone (no transition).
remote_bridge_set_enrol_marker_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, nonce, expires_at: string, expected_version: i64) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || nonce == "" || expires_at == "" || expected_version < 1 do return false, domain.domain_error(.Validation_Failed, "owner, nonce, expires_at and version are required")
	stmt, p_ok := rb_prepare(impl, "UPDATE remote_bridges SET enrol_nonce = ?1, enrol_expires_at = ?2 WHERE owner_user_id = ?3 AND state_version = ?4 AND state IN ('disabled', 'needs_reenroll');")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare the enrolment marker update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, nonce)
	bind_text(stmt, 2, expires_at)
	bind_text(stmt, 3, string(owner))
	sqlite3_bind_int64(stmt, 4, expected_version)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to store the enrolment marker")
	return changes == 1, {}
}

// remote_bridge_clear_enrol_marker_sqlite clears the marker while it still holds nonce.
remote_bridge_clear_enrol_marker_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, nonce: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || nonce == "" do return false, domain.domain_error(.Validation_Failed, "owner and nonce are required")
	stmt, p_ok := rb_prepare(impl, "UPDATE remote_bridges SET enrol_nonce = '', enrol_expires_at = '' WHERE owner_user_id = ?1 AND enrol_nonce = ?2;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare the enrolment marker clear")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, nonce)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to clear the enrolment marker")
	return changes == 1, {}
}
