package sqlite

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// External instances (docs/plans/external-agents.md section 5.2). Strings in
// results live in the temp allocator, like the other wd_ readers. Every
// multi-statement write runs in one named SAVEPOINT under the write gate, so
// it is atomic for direct callers and inside a unit of work alike.

new_external_agent_repository :: proc(conn: ^Conn) -> iface.External_Agent_Repository {
	return {ctx = conn, create = xa_create, get = xa_get, list_by_chain = xa_list_by_chain, list_attached_by_connection = xa_list_attached_by_connection,
		update_link = xa_update_link, list_links = xa_list_links, touch = xa_touch, detach = xa_detach,
		seat_issue = xa_seat_issue, seat_get = xa_seat_get, seat_activate = xa_seat_activate, seat_joined = xa_seat_joined}
}

@(private = "file")
XA_COLUMNS :: "agent_instance_id, owner_user_id, agent_id, chain_id, external_kind, label, conversation_url, mcp_connection_id, state, detached_reason, revision, last_seen_at, created_at, updated_at, detached_at"

@(private = "file")
xa_savepoint :: proc(conn: ^Conn, name: string) -> bool {
	return exec(conn, strings.concatenate({"SAVEPOINT ", name, ";"}, context.temp_allocator))
}

@(private = "file")
xa_release :: proc(conn: ^Conn, name: string, commit: bool) -> bool {
	if commit do return exec(conn, strings.concatenate({"RELEASE ", name, ";"}, context.temp_allocator))
	_ = exec(conn, strings.concatenate({"ROLLBACK TO ", name, "; RELEASE ", name, ";"}, context.temp_allocator))
	return false
}

@(private = "file")
xa_scan :: proc(stmt: sqlite3_stmt) -> domain.Agent_Instance_External {
	return {
		agent_instance_id = wd_column(stmt, 0), owner_user_id = wd_column(stmt, 1),
		agent_id = wd_column(stmt, 2), chain_id = wd_column(stmt, 3),
		kind = wd_column(stmt, 4), label = wd_column(stmt, 5),
		conversation_url = wd_column(stmt, 6), mcp_connection_id = wd_column(stmt, 7),
		state = wd_column(stmt, 8), detached_reason = wd_column(stmt, 9),
		revision = int(sqlite3_column_int64(stmt, 10)), last_seen_at = wd_column(stmt, 11),
		created_at = wd_column(stmt, 12), updated_at = wd_column(stmt, 13),
		detached_at = wd_column(stmt, 14),
	}
}

// xa_read_one reads the side row inside the caller's gate.
@(private = "file")
xa_read_one :: proc(conn: ^Conn, owner, instance_id: string) -> (domain.Agent_Instance_External, bool, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, "SELECT " + XA_COLUMNS + " FROM agent_instance_external WHERE owner_user_id=? AND agent_instance_id=?", []WD_Arg{owner, instance_id})
	if err.code != .None do return {}, false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, wd_error("could not read the external agent")
	return xa_scan(stmt), true, {}
}

@(private = "file")
xa_not_found :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, "external agent not found")
}

@(private = "file")
xa_link_insert :: proc(conn: ^Conn, owner, instance_id, url, label, changed_by, at: string) -> domain.Domain_Error {
	_, err := wd_exec(conn, `INSERT INTO agent_instance_external_links(agent_instance_id, owner_user_id, conversation_url, label, changed_by, changed_at)
VALUES(?,?,?,?,?,?)`, instance_id, owner, url, label, changed_by, at)
	return err
}

xa_create :: proc(ctx: rawptr, inst: domain.Agent_Instance, ext: domain.Agent_Instance_External, changed_by: string) -> (domain.Agent_Instance_External, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	if !domain.agent_instance_is_external(inst) do return {}, domain.domain_error(.Validation_Failed, "not an external instance")
	if inst.agent_instance_id == "" || inst.agent_instance_id != ext.agent_instance_id || string(inst.owner_user_id) != ext.owner_user_id ||
	   inst.agent_id != ext.agent_id || inst.chain_id != ext.chain_id {
		return {}, domain.domain_error(.Validation_Failed, "external instance and side row disagree")
	}
	if e := domain.external_ref_validate(ext.kind, ext.label, ext.conversation_url); e.code != .None do return {}, e
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if !xa_savepoint(conn, "external_agent_create") do return {}, wd_error("could not begin external agent create")
	committed := false
	defer if !committed do xa_release(conn, "external_agent_create", false)

	// X4, checked here so the client gets a typed answer; the partial unique
	// index still holds if this check is ever bypassed.
	{
		stmt, err := wd_prepare(conn, "SELECT 1 FROM agent_instance_external WHERE owner_user_id=? AND agent_id=? AND chain_id=? AND state='attached' LIMIT 1", []WD_Arg{ext.owner_user_id, ext.agent_id, ext.chain_id})
		if err.code != .None do return {}, err
		rc := sqlite3_step(stmt)
		sqlite3_finalize(stmt)
		if rc == SQLITE_ROW do return {}, domain.domain_error(.Conflict, "this agent already has an attached external instance in this chain", domain.EXTERNAL_ERR_ALREADY_ATTACHED)
		if rc != SQLITE_DONE do return {}, wd_error("could not check attached external agents")
	}
	if _, err := wd_exec(conn, `INSERT INTO agent_instances(agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model,
  project_id, project_path, chain_id, conversation_id, runtime_status, startup_status, activity_status, status_message,
  last_applied_seq, run_count, created_at, updated_at, last_seen_at, kind)
VALUES(?, ?, ?, '', ?, '', '', ?, '', ?, ?, 'external', 'external', 'unknown', '', 0, 0, ?, ?, ?, 'agent')`,
		inst.agent_instance_id, string(inst.owner_user_id), inst.agent_id, inst.display_name, string(inst.project_id),
		inst.chain_id, inst.conversation_id, inst.created_at, inst.updated_at, ext.last_seen_at); err.code != .None {
		return {}, wd_error("could not create the external instance")
	}
	if _, err := wd_exec(conn, `INSERT INTO agent_instance_external(agent_instance_id, owner_user_id, agent_id, chain_id, external_kind, label,
  conversation_url, mcp_connection_id, state, revision, last_seen_at, created_at, updated_at)
VALUES(?,?,?,?,?,?,?,?,'attached',1,?,?,?)`,
		ext.agent_instance_id, ext.owner_user_id, ext.agent_id, ext.chain_id, ext.kind, ext.label, ext.conversation_url,
		ext.mcp_connection_id, ext.last_seen_at, ext.created_at, ext.updated_at); err.code != .None {
		return {}, wd_error("could not record the external agent")
	}
	if err := xa_link_insert(conn, ext.owner_user_id, ext.agent_instance_id, ext.conversation_url, ext.label, changed_by, ext.created_at); err.code != .None do return {}, err
	saved, found, rerr := xa_read_one(conn, ext.owner_user_id, ext.agent_instance_id)
	if rerr.code != .None do return {}, rerr
	if !found do return {}, wd_error("external agent vanished during create")
	if !xa_release(conn, "external_agent_create", true) do return {}, wd_error("could not commit external agent create")
	committed = true
	return saved, {}
}

xa_get :: proc(ctx: rawptr, owner, instance_id: string) -> (domain.Agent_Instance_External, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	return xa_read_one(conn, owner, instance_id)
}

xa_list_by_chain :: proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Agent_Instance_External, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT " + XA_COLUMNS + " FROM agent_instance_external WHERE owner_user_id=? AND chain_id=? ORDER BY state='detached', created_at, agent_instance_id LIMIT 500", []WD_Arg{owner, chain_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Agent_Instance_External, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not list external agents")
		append(&out, xa_scan(stmt))
	}
	return out[:], {}
}

xa_list_attached_by_connection :: proc(ctx: rawptr, owner, connection_id: string) -> ([]domain.Agent_Instance_External, domain.Domain_Error) {
	if connection_id == "" do return nil, {}
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT " + XA_COLUMNS + " FROM agent_instance_external WHERE owner_user_id=? AND mcp_connection_id=? AND state='attached' ORDER BY created_at, agent_instance_id LIMIT 500", []WD_Arg{owner, connection_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Agent_Instance_External, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not list external agents")
		append(&out, xa_scan(stmt))
	}
	return out[:], {}
}

// xa_require_attached reads the row and checks owner, revision and state, in
// that order, inside the caller's savepoint.
@(private = "file")
xa_require_attached :: proc(conn: ^Conn, owner, instance_id: string, expected_revision: int) -> (domain.Agent_Instance_External, domain.Domain_Error) {
	cur, found, err := xa_read_one(conn, owner, instance_id)
	if err.code != .None do return {}, err
	if !found do return {}, xa_not_found()
	if cur.state != domain.EXTERNAL_STATE_ATTACHED do return {}, domain.domain_error(.Conflict, "this external agent is detached", domain.EXTERNAL_ERR_DETACHED)
	if cur.revision != expected_revision do return {}, domain.domain_error(.Conflict, "the external agent changed; read it again", domain.EXTERNAL_ERR_REVISION)
	return cur, {}
}

xa_update_link :: proc(ctx: rawptr, owner, instance_id: string, expected_revision: int, label, url, changed_by, now: string) -> (domain.Agent_Instance_External, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if !xa_savepoint(conn, "external_agent_link") do return {}, wd_error("could not begin external link update")
	committed := false
	defer if !committed do xa_release(conn, "external_agent_link", false)
	cur, rerr := xa_require_attached(conn, owner, instance_id, expected_revision)
	if rerr.code != .None do return {}, rerr
	if e := domain.external_ref_validate(cur.kind, label, url); e.code != .None do return {}, e
	if cur.label == label && cur.conversation_url == url {
		committed = xa_release(conn, "external_agent_link", true)
		return cur, {}
	}
	n, err := wd_exec(conn, "UPDATE agent_instance_external SET label=?, conversation_url=?, revision=revision+1, updated_at=? WHERE owner_user_id=? AND agent_instance_id=? AND revision=? AND state='attached'",
		label, url, now, owner, instance_id, i64(expected_revision))
	if err.code != .None do return {}, err
	if n != 1 do return {}, domain.domain_error(.Conflict, "the external agent changed; read it again", domain.EXTERNAL_ERR_REVISION)
	// The display name follows the label so lists and chat headers agree.
	if _, derr := wd_exec(conn, "UPDATE agent_instances SET display_name=?, updated_at=? WHERE owner_user_id=? AND agent_instance_id=?", label, now, owner, instance_id); derr.code != .None do return {}, derr
	if lerr := xa_link_insert(conn, owner, instance_id, url, label, changed_by, now); lerr.code != .None do return {}, lerr
	saved, found, serr := xa_read_one(conn, owner, instance_id)
	if serr.code != .None do return {}, serr
	if !found do return {}, xa_not_found()
	if !xa_release(conn, "external_agent_link", true) do return {}, wd_error("could not commit external link update")
	committed = true
	return saved, {}
}

xa_list_links :: proc(ctx: rawptr, owner, instance_id: string) -> ([]domain.Agent_Instance_External_Link, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT conversation_url, label, changed_by, changed_at FROM agent_instance_external_links WHERE owner_user_id=? AND agent_instance_id=? ORDER BY link_id DESC LIMIT 200", []WD_Arg{owner, instance_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Agent_Instance_External_Link, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not list external links")
		append(&out, domain.Agent_Instance_External_Link{conversation_url = wd_column(stmt, 0), label = wd_column(stmt, 1), changed_by = wd_column(stmt, 2), changed_at = wd_column(stmt, 3)})
	}
	return out[:], {}
}

xa_touch :: proc(ctx: rawptr, owner, instance_id, now: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	n, err := wd_exec(conn, "UPDATE agent_instance_external SET last_seen_at=? WHERE owner_user_id=? AND agent_instance_id=? AND state='attached' AND last_seen_at<?", now, owner, instance_id, now)
	if err.code != .None do return err
	if n == 1 do return {}
	// Nothing changed: either the clock did not move, or the row is missing,
	// another owner's, or detached. Only the last three are errors.
	cur, found, rerr := xa_read_one(conn, owner, instance_id)
	if rerr.code != .None do return rerr
	if !found do return xa_not_found()
	if cur.state != domain.EXTERNAL_STATE_ATTACHED do return domain.domain_error(.Conflict, "this external agent is detached", domain.EXTERNAL_ERR_DETACHED)
	return {}
}

xa_detach :: proc(ctx: rawptr, owner, instance_id: string, expected_revision: int, reason, now: string) -> (domain.Agent_Instance_External, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	if !domain.external_detach_reason_valid(reason) do return {}, domain.domain_error(.Validation_Failed, "unknown detach reason")
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if !xa_savepoint(conn, "external_agent_detach") do return {}, wd_error("could not begin external detach")
	committed := false
	defer if !committed do xa_release(conn, "external_agent_detach", false)
	if _, rerr := xa_require_attached(conn, owner, instance_id, expected_revision); rerr.code != .None do return {}, rerr
	n, err := wd_exec(conn, "UPDATE agent_instance_external SET state='detached', detached_reason=?, detached_at=?, revision=revision+1, updated_at=? WHERE owner_user_id=? AND agent_instance_id=? AND revision=? AND state='attached'",
		reason, now, now, owner, instance_id, i64(expected_revision))
	if err.code != .None do return {}, err
	if n != 1 do return {}, domain.domain_error(.Conflict, "the external agent changed; read it again", domain.EXTERNAL_ERR_REVISION)
	// The instance row keeps runtime_status 'external' (X1); stopped_at records
	// when it left, for lists that sort by it.
	if _, ierr := wd_exec(conn, "UPDATE agent_instances SET stopped_at=?, updated_at=?, activity_status='unknown' WHERE owner_user_id=? AND agent_instance_id=?", now, now, owner, instance_id); ierr.code != .None do return {}, ierr
	// A detached instance has no live seat: its token stops working at once.
	if serr := xa_seat_revoke_live(conn, owner, instance_id, domain.SEAT_REVOKE_DETACHED, now); serr.code != .None do return {}, serr
	saved, found, serr := xa_read_one(conn, owner, instance_id)
	if serr.code != .None do return {}, serr
	if !found do return {}, xa_not_found()
	if !xa_release(conn, "external_agent_detach", true) do return {}, wd_error("could not commit external detach")
	committed = true
	return saved, {}
}

// ---- seats (docs/plans/external-agents.md section 11.2) --------------------

@(private = "file")
XA_SEAT_COLUMNS :: "seat_id, agent_instance_id, owner_user_id, join_code_hash, join_expires_at, token_hash, state, created_by, created_at, joined_at, revoked_at, revoked_reason"

@(private = "file")
xa_seat_revoke_live :: proc(conn: ^Conn, owner, instance_id, reason, now: string) -> domain.Domain_Error {
	_, err := wd_exec(conn, "UPDATE agent_instance_seats SET state='revoked', revoked_at=?, revoked_reason=? WHERE owner_user_id=? AND agent_instance_id=? AND state IN ('pending','active')", now, reason, owner, instance_id)
	return err
}

xa_seat_issue :: proc(ctx: rawptr, seat: domain.Agent_Instance_Seat) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if seat.seat_id == "" || seat.agent_instance_id == "" || seat.owner_user_id == "" || len(seat.join_code_hash) != 64 || seat.join_expires_at == "" || seat.created_at == "" {
		return domain.domain_error(.Validation_Failed, "incomplete seat")
	}
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if !xa_savepoint(conn, "external_seat_issue") do return wd_error("could not begin seat issue")
	committed := false
	defer if !committed do xa_release(conn, "external_seat_issue", false)
	cur, found, rerr := xa_read_one(conn, seat.owner_user_id, seat.agent_instance_id)
	if rerr.code != .None do return rerr
	if !found do return xa_not_found()
	if cur.state != domain.EXTERNAL_STATE_ATTACHED do return domain.domain_error(.Conflict, "this external agent is detached", domain.EXTERNAL_ERR_DETACHED)
	if err := xa_seat_revoke_live(conn, seat.owner_user_id, seat.agent_instance_id, domain.SEAT_REVOKE_REISSUED, seat.created_at); err.code != .None do return err
	if _, err := wd_exec(conn, `INSERT INTO agent_instance_seats(seat_id, agent_instance_id, owner_user_id, join_code_hash, join_expires_at, state, created_by, created_at)
VALUES(?,?,?,?,?,'pending',?,?)`, seat.seat_id, seat.agent_instance_id, seat.owner_user_id, seat.join_code_hash, seat.join_expires_at, seat.created_by, seat.created_at); err.code != .None {
		return wd_error("could not record the seat")
	}
	if !xa_release(conn, "external_seat_issue", true) do return wd_error("could not commit seat issue")
	committed = true
	return {}
}

xa_seat_get :: proc(ctx: rawptr, seat_id: string) -> (domain.Agent_Instance_Seat, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT " + XA_SEAT_COLUMNS + " FROM agent_instance_seats WHERE seat_id=?", []WD_Arg{seat_id})
	if err.code != .None do return {}, false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, wd_error("could not read the seat")
	return domain.Agent_Instance_Seat{
		seat_id = wd_column(stmt, 0), agent_instance_id = wd_column(stmt, 1), owner_user_id = wd_column(stmt, 2),
		join_code_hash = wd_column(stmt, 3), join_expires_at = wd_column(stmt, 4), token_hash = wd_column(stmt, 5),
		state = wd_column(stmt, 6), created_by = wd_column(stmt, 7), created_at = wd_column(stmt, 8),
		joined_at = wd_column(stmt, 9), revoked_at = wd_column(stmt, 10), revoked_reason = wd_column(stmt, 11),
	}, true, {}
}

xa_seat_joined :: proc(ctx: rawptr, owner, instance_id: string) -> (bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, "SELECT 1 FROM agent_instance_seats WHERE owner_user_id=? AND agent_instance_id=? AND state='active'", []WD_Arg{owner, instance_id})
	if err.code != .None do return false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW && rc != SQLITE_DONE do return false, wd_error("could not read the seat")
	return rc == SQLITE_ROW, {}
}

xa_seat_activate :: proc(ctx: rawptr, seat_id, join_code_hash, token_hash, now: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if len(token_hash) != 64 do return domain.domain_error(.Validation_Failed, "invalid seat token digest")
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	n, err := wd_exec(conn, `UPDATE agent_instance_seats SET state='active', token_hash=?, joined_at=?
WHERE seat_id=? AND state='pending' AND join_code_hash=? AND join_expires_at>?
  AND EXISTS (SELECT 1 FROM agent_instance_external x WHERE x.agent_instance_id=agent_instance_seats.agent_instance_id AND x.state='attached')`,
		token_hash, now, seat_id, join_code_hash, now)
	if err.code != .None do return err
	if n != 1 do return domain.domain_error(.Unauthenticated, "the join code is invalid, used or expired")
	return {}
}
