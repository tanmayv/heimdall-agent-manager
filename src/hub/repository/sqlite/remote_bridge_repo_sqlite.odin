package sqlite

import "core:strings"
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
		run_open = remote_bridge_run_open_sqlite,
		run_close = remote_bridge_run_close_sqlite,
		open_run = remote_bridge_open_run_sqlite,
		runs_overlapping = remote_bridge_runs_overlapping_sqlite,
		settings_get = remote_bridge_settings_get_sqlite,
		settings_put = remote_bridge_settings_put_sqlite,
		active_leases = remote_bridge_active_leases_sqlite,
		set_last_busy = remote_bridge_set_last_busy_sqlite,
		set_hold = remote_bridge_set_hold_sqlite,
		clear_hold = remote_bridge_clear_hold_sqlite,
		note_stop = remote_bridge_note_stop_sqlite,
		set_stop_failed = remote_bridge_set_stop_failed_sqlite,
		clear_stop = remote_bridge_clear_stop_sqlite,
		switch_get = remote_bridge_switch_get_sqlite,
		switch_set = remote_bridge_switch_set_sqlite,
		switch_bump = remote_bridge_switch_bump_sqlite,
		switch_set_forced = remote_bridge_switch_set_forced_sqlite,
		owner_pause_set = remote_bridge_owner_pause_set_sqlite,
		owner_pause_clear = remote_bridge_owner_pause_clear_sqlite,
		owner_paused = remote_bridge_owner_paused_sqlite,
		paused_owners = remote_bridge_paused_owners_sqlite,
		set_alerted = remote_bridge_set_alerted_sqlite,
	}
}

@(private = "file")
REMOTE_BRIDGE_COLUMNS :: "owner_user_id, bridge_id, state, state_version, last_error, created_at, updated_at, start_id, boot_verifier, enrol_nonce, enrol_expires_at, last_busy_at, hold_reason, stop_requested_at, stop_failed_at"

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
		last_busy_at = column_text(stmt, 11), hold_reason = column_text(stmt, 12),
		stop_requested_at = column_text(stmt, 13), stop_failed_at = column_text(stmt, 14),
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
		// marker (migration 402) on every move; a move into starting or connected restarts
		// the idle clock (C5.2: a bridge that just connected gets the full idle window), and a
		// restart (into starting, or connected from sleeping, disabled or needs_reenroll)
		// clears the stop marks: they belong to the container before it. The guard trigger
		// refuses a transition that is not allowed.
		stmt, p_ok := rb_prepare(impl, "UPDATE remote_bridges SET state = ?1, state_version = state_version + 1, last_error = ?2, last_reason = ?3, last_actor_kind = ?4, last_actor_id = ?5, bridge_id = CASE WHEN ?6 != '' THEN ?7 ELSE bridge_id END, updated_at = ?8, start_id = CASE WHEN ?1 IN ('disabled', 'needs_reenroll') THEN '' ELSE start_id END, boot_verifier = CASE WHEN ?1 IN ('disabled', 'needs_reenroll') THEN '' ELSE boot_verifier END, enrol_nonce = '', enrol_expires_at = '', last_busy_at = CASE WHEN ?1 IN ('starting', 'connected') THEN ?8 ELSE last_busy_at END, stop_requested_at = CASE WHEN ?1 = 'starting' OR (?1 = 'connected' AND ?10 IN ('sleeping', 'disabled', 'needs_reenroll')) THEN '' ELSE stop_requested_at END, stop_failed_at = CASE WHEN ?1 = 'starting' OR (?1 = 'connected' AND ?10 IN ('sleeping', 'disabled', 'needs_reenroll')) THEN '' ELSE stop_failed_at END WHERE owner_user_id = ?9 AND state = ?10 AND state_version = ?11;")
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

// C5.1 metering (migration remote_bridge_008). The unique partial index
// remote_bridge_runs_one_open allows one open run per owner, so a second open is a
// no-op (false, no error) and two racing opens cannot both insert.
@(private = "file")
REMOTE_BRIDGE_RUN_COLUMNS :: "run_id, owner_user_id, started_at, started_unix, COALESCE(ended_at, ''), COALESCE(ended_unix, 0), start_kind, end_kind"

@(private = "file")
rb_run_row :: proc(stmt: sqlite3_stmt) -> domain.Remote_Bridge_Run {
	return domain.Remote_Bridge_Run{
		run_id = sqlite3_column_int64(stmt, 0), owner_user_id = domain.User_ID(column_text(stmt, 1)),
		started_at = column_text(stmt, 2), started_unix = sqlite3_column_int64(stmt, 3),
		ended_at = column_text(stmt, 4), ended_unix = sqlite3_column_int64(stmt, 5),
		start_kind = column_text(stmt, 6), end_kind = column_text(stmt, 7),
	}
}

remote_bridge_run_open_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_Start_Kind) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || at == "" || at_unix <= 0 do return false, domain.domain_error(.Validation_Failed, "owner and start time are required")
	stmt, p_ok := rb_prepare(impl, "INSERT INTO remote_bridge_runs (owner_user_id, started_at, started_unix, start_kind) VALUES (?1, ?2, ?3, ?4) ON CONFLICT DO NOTHING;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare the run open")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, at)
	sqlite3_bind_int64(stmt, 3, at_unix)
	bind_text(stmt, 4, domain.REMOTE_BRIDGE_RUN_START_KIND_IDS[kind])
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to open the run")
	return changes == 1, {}
}

// remote_bridge_run_close_sqlite closes the owner's open run at `at`, clamped to its
// start (an end is never before the start).
remote_bridge_run_close_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_End_Kind) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || at == "" || at_unix <= 0 do return false, domain.domain_error(.Validation_Failed, "owner and end time are required")
	stmt, p_ok := rb_prepare(impl, "UPDATE remote_bridge_runs SET ended_at = CASE WHEN ?2 < started_unix THEN started_at ELSE ?1 END, ended_unix = MAX(?2, started_unix), end_kind = ?3 WHERE owner_user_id = ?4 AND ended_at IS NULL;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare the run close")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, at)
	sqlite3_bind_int64(stmt, 2, at_unix)
	bind_text(stmt, 3, domain.REMOTE_BRIDGE_RUN_END_KIND_IDS[kind])
	bind_text(stmt, 4, string(owner))
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to close the run")
	return changes == 1, {}
}

remote_bridge_open_run_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge_Run, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT " + REMOTE_BRIDGE_RUN_COLUMNS + " FROM remote_bridge_runs WHERE owner_user_id = ? AND ended_at IS NULL;")
	if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare the open run read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read the open run")
	return rb_run_row(stmt), true, {}
}

// remote_bridge_runs_overlapping_sqlite: every run of owner overlapping
// [from_unix, to_unix), oldest first, read through (owner_user_id, started_unix).
remote_bridge_runs_overlapping_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, from_unix, to_unix: i64) -> ([]domain.Remote_Bridge_Run, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT " + REMOTE_BRIDGE_RUN_COLUMNS + " FROM remote_bridge_runs WHERE owner_user_id = ?1 AND started_unix < ?3 AND (ended_unix IS NULL OR ended_unix > ?2) ORDER BY started_unix, run_id;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare the runs read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, from_unix)
	sqlite3_bind_int64(stmt, 3, to_unix)
	out := make([dynamic]domain.Remote_Bridge_Run)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out[:], domain.domain_error(.Internal_Error, "failed to read the runs")
		append(&out, rb_run_row(stmt))
	}
	return out[:], {}
}

remote_bridge_settings_get_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge_Settings, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return {}, false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT idle_stop_minutes, monthly_hour_limit, concurrency_cap, alert_percent, alerted_month, updated_at FROM remote_bridge_settings WHERE owner_user_id = ?;")
	if !p_ok do return {}, false, domain.domain_error(.Internal_Error, "failed to prepare the settings read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, domain.domain_error(.Internal_Error, "failed to read the settings")
	return domain.Remote_Bridge_Settings{
		idle_stop_minutes = int(sqlite3_column_int64(stmt, 0)), monthly_hour_limit = int(sqlite3_column_int64(stmt, 1)),
		concurrency_cap = int(sqlite3_column_int64(stmt, 2)), alert_percent = int(sqlite3_column_int64(stmt, 3)),
		alerted_month = column_text(stmt, 4), updated_at = column_text(stmt, 5),
	}, true, {}
}

// remote_bridge_settings_put_sqlite stores the four limits; alerted_month is C5.3's
// and is kept on update.
remote_bridge_settings_put_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, s: domain.Remote_Bridge_Settings, now: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || now == "" do return domain.domain_error(.Validation_Failed, "owner and now are required")
	stmt, p_ok := rb_prepare(impl, "INSERT INTO remote_bridge_settings (owner_user_id, idle_stop_minutes, monthly_hour_limit, concurrency_cap, alert_percent, updated_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6) ON CONFLICT(owner_user_id) DO UPDATE SET idle_stop_minutes = excluded.idle_stop_minutes, monthly_hour_limit = excluded.monthly_hour_limit, concurrency_cap = excluded.concurrency_cap, alert_percent = excluded.alert_percent, updated_at = excluded.updated_at;")
	if !p_ok do return domain.domain_error(.Internal_Error, "failed to prepare the settings write")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	sqlite3_bind_int64(stmt, 2, i64(s.idle_stop_minutes))
	sqlite3_bind_int64(stmt, 3, i64(s.monthly_hour_limit))
	sqlite3_bind_int64(stmt, 4, i64(s.concurrency_cap))
	sqlite3_bind_int64(stmt, 5, i64(s.alert_percent))
	bind_text(stmt, 6, now)
	rc, _ := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to store the settings")
	return {}
}

remote_bridge_active_leases_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> (int, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return 0, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" || bridge_id == "" do return 0, {}
	stmt, p_ok := rb_prepare(impl, "SELECT COUNT(*) FROM task_leases WHERE owner_user_id = ?1 AND bridge_id = ?2 AND phase = 'active' AND kind IN ('work', 'review');")
	if !p_ok do return 0, domain.domain_error(.Internal_Error, "failed to prepare the active lease count")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, bridge_id)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, domain.domain_error(.Internal_Error, "failed to count active leases")
	return int(sqlite3_column_int64(stmt, 0)), {}
}

// ── C5.2: idle clock, holds and stop marks (no transition, no version bump) ──────

// rb_exec_owner runs one UPDATE whose ?1 is the owner and ?2.. are texts; answers
// the rows changed.
@(private = "file")
rb_exec_owner :: proc(impl: ^Remote_Bridge_Repo_SQLite, query: string, owner: domain.User_ID, args: ..string) -> (int, bool) {
	stmt, p_ok := rb_prepare(impl, query)
	if !p_ok do return 0, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	for a, i in args do bind_text(stmt, i + 2, a)
	rc, changes := step_changes(impl.conn.db, stmt)
	return changes, rc == SQLITE_DONE
}

// rb_audit_note writes an audit row that is not a transition (from = to = the current
// state), e.g. 'hold:user_stop' or 'stop:orphan'.
@(private = "file")
rb_audit_note :: proc(impl: ^Remote_Bridge_Repo_SQLite, owner: domain.User_ID, reason: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> bool {
	_, ok := rb_exec_owner(impl, "INSERT INTO remote_bridge_transitions (owner_user_id, bridge_id, from_state, to_state, state_version, reason, actor_kind, actor_id, at) SELECT owner_user_id, bridge_id, state, state, state_version, ?2, ?3, ?4, ?5 FROM remote_bridges WHERE owner_user_id = ?1;",
		owner, reason, domain.REMOTE_BRIDGE_ACTOR_IDS[actor_kind], actor_id, now)
	return ok
}

remote_bridge_set_last_busy_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, at: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if _, done := rb_exec_owner(impl, "UPDATE remote_bridges SET last_busy_at = ?2 WHERE owner_user_id = ?1;", owner, at); !done {
		return domain.domain_error(.Internal_Error, "failed to store the idle clock")
	}
	return {}
}

remote_bridge_set_hold_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if hold == "" do return false, domain.domain_error(.Validation_Failed, "a hold is required")
	changes, done := rb_exec_owner(impl, "UPDATE remote_bridges SET hold_reason = ?2 WHERE owner_user_id = ?1 AND hold_reason != ?2;", owner, hold)
	if !done do return false, domain.domain_error(.Validation_Failed, "the hold could not be stored")
	if changes == 1 && !rb_audit_note(impl, owner, strings.concatenate({"hold:", hold}, context.temp_allocator), actor_kind, actor_id, now) {
		return true, domain.domain_error(.Internal_Error, "failed to audit the hold")
	}
	return changes == 1, {}
}

remote_bridge_clear_hold_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if hold == "" do return false, {}
	changes, done := rb_exec_owner(impl, "UPDATE remote_bridges SET hold_reason = '' WHERE owner_user_id = ?1 AND hold_reason = ?2;", owner, hold)
	if !done do return false, domain.domain_error(.Internal_Error, "failed to clear the hold")
	if changes == 1 && !rb_audit_note(impl, owner, strings.concatenate({"unhold:", hold}, context.temp_allocator), actor_kind, actor_id, now) {
		return true, domain.domain_error(.Internal_Error, "failed to audit the hold")
	}
	return changes == 1, {}
}

remote_bridge_note_stop_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, reason, now: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if reason == "" || now == "" do return domain.domain_error(.Validation_Failed, "reason and now are required")
	if _, done := rb_exec_owner(impl, "UPDATE remote_bridges SET stop_requested_at = CASE WHEN stop_requested_at = '' THEN ?2 ELSE stop_requested_at END WHERE owner_user_id = ?1;", owner, now); !done {
		return domain.domain_error(.Internal_Error, "failed to store the stop request")
	}
	if !rb_audit_note(impl, owner, strings.concatenate({"stop:", reason}, context.temp_allocator), .Hub, "", now) {
		return domain.domain_error(.Internal_Error, "failed to audit the stop")
	}
	return {}
}

remote_bridge_set_stop_failed_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, at: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if _, done := rb_exec_owner(impl, "UPDATE remote_bridges SET stop_failed_at = ?2 WHERE owner_user_id = ?1;", owner, at); !done {
		return domain.domain_error(.Internal_Error, "failed to store the stop failure")
	}
	return {}
}

remote_bridge_clear_stop_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if _, done := rb_exec_owner(impl, "UPDATE remote_bridges SET stop_requested_at = '', stop_failed_at = '' WHERE owner_user_id = ?1 AND (stop_requested_at != '' OR stop_failed_at != '');", owner); !done {
		return domain.domain_error(.Internal_Error, "failed to clear the stop marks")
	}
	return {}
}

// ── C5.4: the hub kill switch (migration remote_bridge_009, one row) ─────────────

remote_bridge_switch_get_sqlite :: proc(ctx: rawptr) -> (domain.Remote_Bridge_Switch, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return {}, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT paused, version, actor, updated_at, env_forced FROM hub_remote_bridge_switch WHERE id = 1;")
	if !p_ok do return {}, domain.domain_error(.Internal_Error, "failed to prepare the kill switch read")
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return {}, domain.domain_error(.Internal_Error, "the kill switch row is missing")
	return domain.Remote_Bridge_Switch{
		paused = sqlite3_column_int64(stmt, 0) != 0, version = sqlite3_column_int64(stmt, 1),
		actor = column_text(stmt, 2), updated_at = column_text(stmt, 3), env_forced = sqlite3_column_int64(stmt, 4) != 0,
	}, {}
}

remote_bridge_switch_set_sqlite :: proc(ctx: rawptr, paused: bool, actor, now: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	changes, done := rb_exec_owner(impl, "UPDATE hub_remote_bridge_switch SET paused = CAST(?1 AS INTEGER), version = version + 1, actor = ?2, updated_at = ?3 WHERE id = 1;", domain.User_ID("1" if paused else "0"), actor, now)
	if !done || changes != 1 do return domain.domain_error(.Internal_Error, "failed to store the kill switch")
	return {}
}

remote_bridge_switch_bump_sqlite :: proc(ctx: rawptr, actor, now: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	changes, done := rb_exec_owner(impl, "UPDATE hub_remote_bridge_switch SET version = version + 1, actor = ?1, updated_at = ?2 WHERE id = 1;", domain.User_ID(actor), now)
	if !done || changes != 1 do return domain.domain_error(.Internal_Error, "failed to store the kill switch")
	return {}
}

remote_bridge_switch_set_forced_sqlite :: proc(ctx: rawptr, forced: bool) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if _, done := rb_exec_owner(impl, "UPDATE hub_remote_bridge_switch SET env_forced = CAST(?1 AS INTEGER) WHERE id = 1;", domain.User_ID("1" if forced else "0")); !done {
		return domain.domain_error(.Internal_Error, "failed to store the kill switch force")
	}
	return {}
}

remote_bridge_owner_pause_set_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, actor, now: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	if owner == "" do return false, domain.domain_error(.Validation_Failed, "owner is required")
	changes, done := rb_exec_owner(impl, "INSERT INTO remote_bridge_paused_owners (owner_user_id, actor, paused_at) VALUES (?1, ?2, ?3) ON CONFLICT(owner_user_id) DO NOTHING;", owner, actor, now)
	if !done do return false, domain.domain_error(.Internal_Error, "failed to store the account pause")
	return changes > 0, {}
}

remote_bridge_owner_pause_clear_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	changes, done := rb_exec_owner(impl, "DELETE FROM remote_bridge_paused_owners WHERE owner_user_id = ?1;", owner)
	if !done do return false, domain.domain_error(.Internal_Error, "failed to clear the account pause")
	return changes > 0, {}
}

remote_bridge_owner_paused_sqlite :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT 1 FROM remote_bridge_paused_owners WHERE owner_user_id = ?;")
	if !p_ok do return false, domain.domain_error(.Internal_Error, "failed to prepare the account pause read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW do return true, {}
	if rc != SQLITE_DONE do return false, domain.domain_error(.Internal_Error, "failed to read the account pause")
	return false, {}
}

remote_bridge_paused_owners_sqlite :: proc(ctx: rawptr) -> ([]domain.User_ID, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	stmt, p_ok := rb_prepare(impl, "SELECT owner_user_id FROM remote_bridge_paused_owners ORDER BY owner_user_id;")
	if !p_ok do return nil, domain.domain_error(.Internal_Error, "failed to prepare the account pause list")
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.User_ID)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, domain.domain_error(.Internal_Error, "failed to list paused accounts")
		append(&out, domain.User_ID(column_text(stmt, 0)))
	}
	return out[:], {}
}

// C5.3: one statement; a missing row is inserted with the column defaults (the
// approved defaults) only when expected is ''.
remote_bridge_set_alerted_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, month, expected, now: string) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	impl, ok := rb_open(ctx)
	if !ok do return false, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	changes, done := rb_exec_owner(impl, "INSERT INTO remote_bridge_settings (owner_user_id, alerted_month, updated_at) SELECT ?1, ?2, ?4 WHERE ?3 = '' ON CONFLICT(owner_user_id) DO UPDATE SET alerted_month = excluded.alerted_month WHERE remote_bridge_settings.alerted_month = ?3;", owner, month, expected, now)
	if !done do return false, domain.domain_error(.Internal_Error, "failed to store the usage alert month")
	if changes > 0 do return true, {}
	if expected == "" do return false, {}
	changes, done = rb_exec_owner(impl, "UPDATE remote_bridge_settings SET alerted_month = ?2 WHERE owner_user_id = ?1 AND alerted_month = ?3;", owner, month, expected)
	if !done do return false, domain.domain_error(.Internal_Error, "failed to store the usage alert month")
	return changes > 0, {}
}
