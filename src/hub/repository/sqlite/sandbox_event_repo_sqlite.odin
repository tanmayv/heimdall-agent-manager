package sqlite

import "core:c"
import "core:strings"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"

Sandbox_Event_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_sandbox_event_repository :: proc(impl: ^Sandbox_Event_Repo_SQLite, conn: ^Conn) -> iface.Sandbox_Event_Repository {
	impl.conn = conn
	return iface.Sandbox_Event_Repository{ctx = rawptr(impl), insert_batch = sandbox_event_insert_batch_sqlite, list_by_instance = sandbox_event_list_by_instance_sqlite, prune_before = sandbox_event_prune_before_sqlite}
}

// insert_batch writes the batch as multi-row INSERTs, one statement (= one
// implicit transaction, as bridge_log_events: no explicit BEGIN on the shared
// connection) per SANDBOX_EVENT_INSERT_CHUNK rows. Each chunk is all or nothing;
// on a failure (busy, a CHECK the ingest validation missed) it returns the
// number of rows already committed by earlier chunks plus the error, so the
// caller retries only events[n:] and never duplicates committed rows.
SANDBOX_EVENT_INSERT_CHUNK :: 256

sandbox_event_insert_batch_sqlite :: proc(ctx: rawptr, events: []domain.Sandbox_Event) -> (int, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Sandbox_Event_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil do return 0, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	inserted := 0
	for start := 0; start < len(events); start += SANDBOX_EVENT_INSERT_CHUNK {
		chunk := events[start:min(start + SANDBOX_EVENT_INSERT_CHUNK, len(events))]
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "INSERT INTO sandbox_events (bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at) VALUES ")
		for _, k in chunk {
			if k > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, "(?,?,?,?,?,?,?,?,?,?)")
		}
		strings.write_byte(&b, ';')
		stmt: sqlite3_stmt = nil
		if sqlite3_prepare_v2(impl.conn.db, strings.clone_to_cstring(strings.to_string(b), context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
			return inserted, domain.domain_error(.Internal_Error, "failed to prepare sandbox_events insert")
		}
		for e, k in chunk {
			base := k * 10
			bind_text(stmt, base + 1, e.bridge_id); bind_text(stmt, base + 2, e.agent_instance_id); bind_text(stmt, base + 3, e.chain_id); bind_text(stmt, base + 4, e.project_id)
			bind_text(stmt, base + 5, e.kind); bind_text(stmt, base + 6, e.decision); bind_text(stmt, base + 7, e.detail_sealed)
			sqlite3_bind_int(stmt, c.int(base + 8), c.int(max(e.count, 1))); sqlite3_bind_int64(stmt, c.int(base + 9), e.ts_ms); sqlite3_bind_int64(stmt, c.int(base + 10), e.received_at)
		}
		rc := sqlite3_step(stmt)
		sqlite3_finalize(stmt)
		if rc != SQLITE_DONE do return inserted, domain.domain_error(.Conflict, "sandbox_events insert failed; batch kept")
		inserted += len(chunk)
	}
	return inserted, {}
}

sandbox_event_prune_before_sqlite :: proc(ctx: rawptr, received_before_ms: i64) -> (int, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	impl := (^Sandbox_Event_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil do return 0, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	query :: "DELETE FROM sandbox_events WHERE received_at < ?;"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &stmt, nil) != SQLITE_OK do return 0, domain.domain_error(.Internal_Error, "failed to prepare sandbox_events prune")
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, received_before_ms)
	rc, changes := step_changes(impl.conn.db, stmt)
	if rc != SQLITE_DONE do return 0, domain.domain_error(.Internal_Error, "sandbox_events prune failed")
	return changes, {}
}

sandbox_event_list_by_instance_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, instance_id: string, limit: int, before_id: i64) -> ([]domain.Sandbox_Event, domain.Domain_Error) {
	impl := (^Sandbox_Event_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil do return nil, domain.domain_error(.Internal_Error, "sqlite repository is not open")
	query :: "SELECT e.id, e.bridge_id, e.agent_instance_id, e.chain_id, e.project_id, e.kind, e.decision, e.detail_sealed, e.count, e.ts_ms, e.received_at FROM sandbox_events e JOIN bridges b ON b.bridge_id = e.bridge_id WHERE b.owner_user_id = ? AND e.agent_instance_id = ? AND (? <= 0 OR e.id < ?) ORDER BY e.id DESC LIMIT ?;"
	stmt: sqlite3_stmt = nil
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(string(query))), -1, &stmt, nil) != SQLITE_OK do return nil, domain.domain_error(.Internal_Error, "failed to prepare sandbox_events list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner)); bind_text(stmt, 2, instance_id)
	sqlite3_bind_int64(stmt, 3, before_id); sqlite3_bind_int64(stmt, 4, before_id)
	sqlite3_bind_int(stmt, 5, c.int(clamp(limit, 1, 500)))
	out := make([dynamic]domain.Sandbox_Event)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, domain.Sandbox_Event{
			id = sqlite3_column_int64(stmt, 0), bridge_id = column_text(stmt, 1), agent_instance_id = column_text(stmt, 2),
			chain_id = column_text(stmt, 3), project_id = column_text(stmt, 4), kind = column_text(stmt, 5), decision = column_text(stmt, 6),
			detail_sealed = column_text(stmt, 7), count = int(sqlite3_column_int64(stmt, 8)), ts_ms = sqlite3_column_int64(stmt, 9), received_at = sqlite3_column_int64(stmt, 10),
		})
	}
	return out[:], {}
}
