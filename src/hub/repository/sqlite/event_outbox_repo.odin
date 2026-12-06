package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Event_Outbox_Repo_SQLite :: struct {
	conn: ^Conn,
}
new_event_outbox_repository :: proc(impl: ^Event_Outbox_Repo_SQLite, conn: ^Conn) -> iface.Event_Outbox_Repository {
	impl.conn = conn
	return {
		ctx = impl,
  contains = outbox_contains,
  append_if_absent = outbox_append_if_absent,
		set_state_head = outbox_set_state_head,
		state_head_matches = outbox_state_head_matches,
		next_version = outbox_next_version,
		open_topic = outbox_open_topic,
		resolve_topic = outbox_resolve_topic,
		append = outbox_append,
		next = outbox_next,
		mark_published = outbox_mark,
		backlog = outbox_backlog,
	backlog_owner = outbox_backlog_owner,
		prune = outbox_prune,
		bridge_receipt_insert = outbox_bridge_receipt_insert,
		bridge_receipt_count_since = outbox_bridge_receipt_count_since,
	}
}
outbox_contains :: proc(ctx:rawptr,id:string)->(bool,domain.Domain_Error) {
 stmt,e:=outbox_prepare(ctx,"SELECT 1 FROM event_outbox WHERE event_id=?;")
 if e.code!=.None do return false,e
 defer sqlite3_finalize(stmt)
 bind_text(stmt,1,id)
 rc:=sqlite3_step(stmt)
 if rc==SQLITE_ROW do return true,{}
 if rc==SQLITE_DONE do return false,{}
 return false,domain.domain_error(.Internal_Error,"could not check event outbox")
}
outbox_append_if_absent :: proc(ctx:rawptr,row:domain.Event_Outbox_Row)->(bool,domain.Domain_Error) {
 stmt,e:=outbox_prepare(ctx,"INSERT INTO event_outbox(event_id,owner_user_id,subject,envelope_json,headers_json,created_at) VALUES(?,?,?,?,?,?) ON CONFLICT(event_id) DO NOTHING;")
 if e.code!=.None do return false,e
 defer sqlite3_finalize(stmt)
 bind_text(stmt,1,row.event_id);bind_text(stmt,2,row.owner_user_id);bind_text(stmt,3,row.subject)
 bind_text(stmt,4,row.envelope_json);bind_text(stmt,5,row.headers_json);bind_text(stmt,6,row.created_at)
 if sqlite3_step(stmt)!=SQLITE_DONE do return false,domain.domain_error(.Internal_Error,"could not append event outbox")
 impl:=(^Event_Outbox_Repo_SQLite)(ctx)
 inserted:=sqlite3_changes(impl.conn.db)>0
 if inserted do outbox_mark_appended()
 return inserted,{}
}
// The shared request connection must never expose uncommitted rows to the relay.
// Require the caller's UoW for reads as well as writes.
outbox_prepare :: proc(ctx: rawptr, query: cstring) -> (sqlite3_stmt, domain.Domain_Error) {
	impl := (^Event_Outbox_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil || !outbox_uow_owns(impl.conn) {
		return nil, domain.domain_error(.Internal_Error, "event outbox requires a unit of work")
	}
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(impl.conn.db, query, -1, &stmt, nil) != SQLITE_OK {
		return nil, domain.domain_error(.Internal_Error, "failed to prepare event outbox query")
	}
	return stmt, {}
}
outbox_append :: proc(ctx: rawptr, row: domain.Event_Outbox_Row) -> domain.Domain_Error {
	stmt, err := outbox_prepare(
		ctx,
		"INSERT INTO event_outbox(event_id,owner_user_id,subject,envelope_json,headers_json,created_at) VALUES(?,?,?,?,?,?);",
	)
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, row.event_id); bind_text(stmt, 2, row.owner_user_id); bind_text(stmt, 3, row.subject)
	bind_text(stmt, 4, row.envelope_json); bind_text(stmt, 5, row.headers_json if row.headers_json != "" else "{}")
	bind_text(stmt, 6, row.created_at)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to append event outbox")
	outbox_mark_appended()
	return {}
}
outbox_next :: proc(ctx: rawptr) -> (row: domain.Event_Outbox_Row, found: bool, err: domain.Domain_Error) {
	stmt: sqlite3_stmt
	stmt, err = outbox_prepare(
		ctx,
		"SELECT outbox_seq,event_id,owner_user_id,subject,envelope_json,headers_json,created_at FROM event_outbox WHERE published_at IS NULL ORDER BY outbox_seq LIMIT 1;",
	)
	if err.code != .None do return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return
	if rc != SQLITE_ROW {err = domain.domain_error(.Internal_Error, "failed to read event outbox"); return}
	row = {
		outbox_seq    = sqlite3_column_int64(stmt, 0),
		event_id      = column_text(stmt, 1),
		owner_user_id = column_text(stmt, 2),
		subject       = column_text(stmt, 3),
		envelope_json = column_text(stmt, 4),
		headers_json  = column_text(stmt, 5),
		created_at    = column_text(stmt, 6),
	}
	found = true
	return
}
outbox_mark :: proc(ctx: rawptr, seq: i64, published_at: string) -> domain.Domain_Error {
	stmt, err := outbox_prepare(
		ctx,
		"UPDATE event_outbox SET published_at=? WHERE outbox_seq=? AND published_at IS NULL;",
	)
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, published_at); sqlite3_bind_int64(stmt, 2, seq)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to mark event published")
	return {}
}
outbox_backlog :: proc(ctx: rawptr) -> (i64, domain.Domain_Error) {
	stmt, err := outbox_prepare(ctx, "SELECT count(*) FROM event_outbox WHERE published_at IS NULL;")
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, domain.domain_error(.Internal_Error, "failed to count event outbox")
	return sqlite3_column_int64(stmt, 0), {}
}
outbox_prune :: proc(ctx: rawptr, before: string) -> domain.Domain_Error {
	stmt, err := outbox_prepare(ctx, "DELETE FROM event_outbox WHERE published_at < ?;")
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, before)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to prune event outbox")
	// Bridge event receipts outlive the outbox: a replay within 30 days is
	// still recognised as a duplicate.
	receipts, receipts_err := outbox_prepare(ctx, "DELETE FROM bridge_event_receipts WHERE received_at < strftime('%Y-%m-%dT%H:%M:%SZ','now','-30 days');")
	if receipts_err.code != .None do return receipts_err
	defer sqlite3_finalize(receipts)
	if sqlite3_step(receipts) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to prune bridge event receipts")
	return {}
}

outbox_bridge_receipt_insert :: proc(ctx: rawptr, owner, bridge_id, event_type, key, at: string) -> (bool, domain.Domain_Error) {
	stmt, err := outbox_prepare(ctx, "INSERT INTO bridge_event_receipts(owner_user_id,bridge_id,event_type,idempotency_key,received_at) VALUES(?,?,?,?,?) ON CONFLICT DO NOTHING RETURNING 1;")
	if err.code != .None do return false, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner); bind_text(stmt, 2, bridge_id); bind_text(stmt, 3, event_type); bind_text(stmt, 4, key); bind_text(stmt, 5, at)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW do return true, {}
	if rc == SQLITE_DONE do return false, {}
	return false, domain.domain_error(.Internal_Error, "failed to record bridge event receipt")
}

outbox_bridge_receipt_count_since :: proc(ctx: rawptr, owner, event_type, since: string) -> (int, domain.Domain_Error) {
	stmt, err := outbox_prepare(ctx, "SELECT COUNT(*) FROM bridge_event_receipts WHERE owner_user_id=? AND event_type=? AND received_at>=?;")
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner); bind_text(stmt, 2, event_type); bind_text(stmt, 3, since)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, domain.domain_error(.Internal_Error, "failed to count bridge event receipts")
	return int(sqlite3_column_int64(stmt, 0)), {}
}

// Versions and topics are protected by the same caller-owned UoW as the outbox.
outbox_next_version :: proc(ctx: rawptr, owner, kind, id: string) -> (i64, domain.Domain_Error) {
	stmt, err := outbox_prepare(
		ctx,
		"INSERT INTO event_entity_versions(owner_user_id,entity_kind,entity_id,version) VALUES(?,?,?,1) ON CONFLICT(owner_user_id,entity_kind,entity_id) DO UPDATE SET version=version+1 RETURNING version;",
	)
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner); bind_text(stmt, 2, kind); bind_text(stmt, 3, id)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, domain.domain_error(.Internal_Error, "failed to increment event version")
	return sqlite3_column_int64(stmt, 0), {}
}
outbox_open_topic :: proc(
	ctx: rawptr,
	owner, topic, event_id: string,
	replace_open: bool,
) -> (
	i64,
	bool,
	domain.Domain_Error,
) {
	// Gate evaluation and recovery may revisit an unchanged pending request.
	// Only a new triggering change may replace an already-open generation.
	stmt, err := outbox_prepare(
		ctx,
		"INSERT INTO event_topics(owner_user_id,topic_key,generation,opened_event_id) VALUES(?,?,1,?) ON CONFLICT(owner_user_id,topic_key) DO UPDATE SET generation=generation+1,opened_event_id=excluded.opened_event_id WHERE ? OR generation<=resolved_generation RETURNING generation;",
	)
	if err.code != .None do return 0, false, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner); bind_text(stmt, 2, topic); bind_text(stmt, 3, event_id)
	sqlite3_bind_int(stmt, 4, 1 if replace_open else 0)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return 0, false, {}
	if rc != SQLITE_ROW do return 0, false, domain.domain_error(.Internal_Error, "failed to open event topic")
	return sqlite3_column_int64(stmt, 0), true, {}
}
outbox_resolve_topic :: proc(ctx: rawptr, owner, topic, at, event_id: string) -> domain.Domain_Error {
	stmt, err := outbox_prepare(
		ctx,
		"UPDATE event_topics SET resolved_generation=generation,resolved_at=?,resolved_by_event_id=? WHERE owner_user_id=? AND topic_key=? AND resolved_generation<generation;",
	)
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, at); bind_text(stmt, 2, event_id); bind_text(stmt, 3, owner); bind_text(stmt, 4, topic)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to resolve event topic")
	return {}
}

outbox_backlog_owner :: proc(ctx: rawptr, owner: string) -> (i64, domain.Domain_Error) {
	stmt, err := outbox_prepare(ctx, "SELECT count(*) FROM event_outbox WHERE published_at IS NULL AND owner_user_id=?;")
	if err.code != .None do return 0, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	if sqlite3_step(stmt) != SQLITE_ROW do return 0, domain.domain_error(.Internal_Error, "failed to count owner outbox")
	return sqlite3_column_int64(stmt, 0), {}
}

// Head writes and reads require the producer/router caller's unit of work.
outbox_set_state_head :: proc(ctx: rawptr, owner, kind, id, event_type, event_id: string, version: i64) -> domain.Domain_Error {
	stmt, err := outbox_prepare(ctx, "INSERT INTO event_state_heads(owner_user_id,entity_kind,entity_id,event_type,event_id,entity_version) VALUES(?,?,?,?,?,?) ON CONFLICT(owner_user_id,entity_kind,entity_id,event_type) DO UPDATE SET event_id=excluded.event_id,entity_version=excluded.entity_version;")
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner); bind_text(stmt, 2, kind); bind_text(stmt, 3, id); bind_text(stmt, 4, event_type); bind_text(stmt, 5, event_id)
	sqlite3_bind_int64(stmt, 6, version)
	if sqlite3_step(stmt) != SQLITE_DONE do return domain.domain_error(.Internal_Error, "failed to set event state head")
	return {}
}
outbox_state_head_matches :: proc(ctx: rawptr, owner, kind, id, event_type, event_id: string) -> (bool, domain.Domain_Error) {
	stmt, err := outbox_prepare(ctx, "SELECT event_id=? FROM event_state_heads WHERE owner_user_id=? AND entity_kind=? AND entity_id=? AND event_type=?;")
	if err.code != .None do return false, err
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, event_id); bind_text(stmt, 2, owner); bind_text(stmt, 3, kind); bind_text(stmt, 4, id); bind_text(stmt, 5, event_type)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return false, {}
	if rc != SQLITE_ROW do return false, domain.domain_error(.Internal_Error, "failed to read event state head")
	return sqlite3_column_int64(stmt, 0) != 0, {}
}
