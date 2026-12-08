package sqlite

import "core:encoding/json"
import "core:strings"
import iface "odin_test:hub/repository/iface"
import contracts "odin_test:contracts"

telemetry_create_store :: proc(conn: ^Conn) -> iface.Telemetry_Store {
	return {
		ctx = conn, get_default = telemetry_read_default, set_default = telemetry_write_default, ingest = telemetry_ingest,
		activity = telemetry_read_activity, uptime = telemetry_read_uptime, recall = telemetry_read_recall,
		usage = telemetry_read_usage,
	}
}

@(private = "file")
telemetry_read_default :: proc(ctx: rawptr, owner: string) -> (enabled, ok: bool) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, "SELECT enabled FROM telemetry_account_default WHERE owner_user_id=?1", -1, &stmt, nil) != SQLITE_OK do return false, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE: return false, true
	case SQLITE_ROW: return sqlite3_column_int64(stmt, 0) == 1, true
	}
	return false, false
}

@(private = "file")
telemetry_write_default :: proc(ctx: rawptr, owner: string, enabled: bool) -> bool {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	query := cstring("INSERT INTO telemetry_account_default(owner_user_id,enabled) VALUES(?1,?2) ON CONFLICT(owner_user_id) DO UPDATE SET enabled=excluded.enabled")
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	sqlite3_bind_int64(stmt, 2, 1 if enabled else 0)
	return sqlite3_step(stmt) == SQLITE_DONE
}

@(private = "file")
// telemetry_ingest reports whether this call stored a new window. It is false
// when the statement fails, when the durable gate drops the batch, and for a
// window the receipt already fences (a duplicate, or one purged by opt-out).
// The intake trigger's own writes are invisible to sqlite3_changes, so the
// receipt is checked before and the stored rows after, under one write guard.
telemetry_ingest :: proc(ctx: rawptr, bridge_id: string, start: i64, rows_json: string) -> bool {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	fenced, fenced_ok := telemetry_window_exists(conn, "SELECT EXISTS(SELECT 1 FROM telemetry_window_receipt WHERE bridge_id=?1 AND window_start_ms=?2)", bridge_id, start)
	if !fenced_ok do return false
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, "INSERT INTO bridge_telemetry_intake(bridge_id,window_start_ms,rows) VALUES(?1,?2,?3)", -1, &stmt, nil) != SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	sqlite3_bind_int64(stmt, 2, start)
	bind_text(stmt, 3, rows_json)
	if sqlite3_step(stmt) != SQLITE_DONE || fenced do return false
	stored, stored_ok := telemetry_window_exists(conn, "SELECT EXISTS(SELECT 1 FROM metric_rollup WHERE bridge_id=?1 AND window_start_ms=?2)", bridge_id, start)
	return stored_ok && stored
}

@(private = "file")
telemetry_window_exists :: proc(conn: ^Conn, query: cstring, bridge_id: string, start: i64) -> (exists, ok: bool) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return false, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, bridge_id)
	sqlite3_bind_int64(stmt, 2, start)
	if sqlite3_step(stmt) != SQLITE_ROW do return false, false
	return sqlite3_column_int64(stmt, 0) == 1, true
}

telemetry_prune :: proc(conn: ^Conn, now_ms: i64) -> bool {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	cutoff := contracts.telemetry_window_start(now_ms - contracts.BRIDGE_TELEMETRY_RETENTION_MS)
	receipt_cutoff := contracts.telemetry_window_start(now_ms) - contracts.BRIDGE_TELEMETRY_WINDOW_MS
	return telemetry_delete_before(conn, "DELETE FROM metric_rollup WHERE window_start_ms < ?1", cutoff) &&
	       telemetry_delete_before(conn, "DELETE FROM telemetry_window_receipt WHERE window_start_ms < ?1", receipt_cutoff) &&
	       telemetry_delete_before(conn, `
	         DELETE FROM bridge_uptime_transition AS old WHERE old.at_ms < ?1 AND EXISTS(
	           SELECT 1 FROM bridge_uptime_transition newer
	           WHERE newer.owner_user_id=old.owner_user_id AND newer.bridge_id=old.bridge_id AND newer.at_ms < ?1
	             AND (newer.at_ms, newer.seq) > (old.at_ms, old.seq)
	         )
	       `, cutoff)
}

@(private = "file")
telemetry_delete_before :: proc(conn: ^Conn, query: cstring, cutoff: i64) -> bool {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return false
	defer sqlite3_finalize(stmt)
	sqlite3_bind_int64(stmt, 1, cutoff)
	return sqlite3_step(stmt) == SQLITE_DONE
}

// Date bins are UTC. Activity is inferred from the Hub's own lifecycle records;
// all four series are available even if no bridge has granted telemetry.
@(private = "file")
telemetry_read_activity :: proc(ctx: rawptr, owner, metric: string, from_s, to_s: i64) -> ([]i64, bool) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	series: string
	switch metric {
	case "tasks_completed":
		series = `(SELECT COUNT(*) FROM tasks t WHERE t.owner_user_id=?1 AND t.state='done'
		            AND unixepoch(t.completed_at)>=d.at AND unixepoch(t.completed_at)<d.at+86400)`
	case "active_chains":
		series = `(SELECT COUNT(*) FROM task_chains t WHERE t.owner_user_id=?1 AND t.publish_state='published'
		            AND unixepoch(NULLIF(t.published_at,''))<d.at+86400
		            AND (t.completed_at='' OR unixepoch(t.completed_at)>=d.at+86400))`
	case "agent_instances":
		series = `(SELECT COUNT(*) FROM agent_instances a WHERE a.owner_user_id=?1
		            AND unixepoch(NULLIF(a.started_at,''))<d.at+86400
		            AND (a.stopped_at='' OR unixepoch(a.stopped_at)>=d.at+86400))`
	case "bridges_connected":
		series = `(SELECT COUNT(*) FROM bridges b WHERE b.owner_user_id=?1 AND 1=(
		            SELECT t.online FROM bridge_uptime_transition t WHERE t.owner_user_id=?1
		             AND t.bridge_id=b.bridge_id AND t.at_ms<(d.at+86400)*1000
		            ORDER BY t.at_ms DESC,t.seq DESC LIMIT 1))`
	case: return nil, false
	}
	query := strings.concatenate({
		`WITH RECURSIVE d(at) AS (SELECT ?2 UNION ALL SELECT at+86400 FROM d WHERE at<?3) SELECT `,
		series, ` FROM d ORDER BY d.at`,
	}, context.temp_allocator)
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	sqlite3_bind_int64(stmt, 2, from_s)
	sqlite3_bind_int64(stmt, 3, to_s)
	out := make([dynamic]i64, context.temp_allocator)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_ROW: append(&out, sqlite3_column_int64(stmt, 0))
		case SQLITE_DONE: return out[:], true
		case: return nil, false
		}
	}
}

@(private = "file")
telemetry_read_uptime :: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]iface.Telemetry_Uptime_Transition, bool) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	query :: `
	   SELECT at_ms, online FROM bridge_uptime_transition
	   WHERE owner_user_id=?1 AND bridge_id=?2 AND (
	     at_ms>=?3 OR seq=(SELECT seq FROM bridge_uptime_transition
	       WHERE owner_user_id=?1 AND bridge_id=?2 AND at_ms<?3
	       ORDER BY at_ms DESC,seq DESC LIMIT 1)
	   ) ORDER BY at_ms,seq`
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	bind_text(stmt, 2, bridge_id)
	sqlite3_bind_int64(stmt, 3, from_ms)
	out := make([dynamic]iface.Telemetry_Uptime_Transition, context.temp_allocator)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_ROW: append(&out, iface.Telemetry_Uptime_Transition{sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1) != 0})
		case SQLITE_DONE: return out[:], true
		case: return nil, false
		}
	}
}

@(private = "file")
telemetry_read_recall :: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]iface.Telemetry_Rollup, bool) {
	return telemetry_read_rollups(ctx, owner, bridge_id, from_ms, "recall.%")
}

@(private = "file")
telemetry_read_usage :: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]iface.Telemetry_Rollup, bool) {
	return telemetry_read_rollups(ctx, owner, bridge_id, from_ms, "usage.%")
}

// telemetry_read_rollups returns a consenting, unrevoked bridge's rollups
// whose metric matches the LIKE pattern, oldest window first.
@(private = "file")
telemetry_read_rollups :: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64, metric_like: string) -> ([]iface.Telemetry_Rollup, bool) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt: sqlite3_stmt
	query :: `
	  SELECT r.window_start_ms,r.metric,r.provider,r.count,r.sum,r.min,r.max,r.buckets
	  FROM metric_rollup r JOIN bridges b USING(owner_user_id,bridge_id)
	  LEFT JOIN telemetry_account_default d USING(owner_user_id)
	  WHERE r.owner_user_id=?1 AND r.bridge_id=?2 AND r.window_start_ms>=?3 AND r.metric LIKE ?4
	   AND b.status<>'revoked' AND (b.telemetry_enabled='enabled' OR (b.telemetry_enabled IN ('','inherit') AND d.enabled=1))
	  ORDER BY r.window_start_ms,r.metric,r.provider`
	if sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil) != SQLITE_OK do return nil, false
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner)
	bind_text(stmt, 2, bridge_id)
	sqlite3_bind_int64(stmt, 3, from_ms)
	bind_text(stmt, 4, metric_like)
	out := make([dynamic]iface.Telemetry_Rollup, context.temp_allocator)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_ROW:
			row := contracts.Telemetry_Row{
				metric = strings.clone(column_text_unowned(stmt, 1), context.temp_allocator),
				provider = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
				count = sqlite3_column_int64(stmt, 3),
				sum = sqlite3_column_double(stmt, 4), min = sqlite3_column_double(stmt, 5), max = sqlite3_column_double(stmt, 6),
			}
			if json.unmarshal_string(column_text_unowned(stmt, 7), &row.buckets, allocator = context.temp_allocator) != nil do return nil, false
			append(&out, iface.Telemetry_Rollup{sqlite3_column_int64(stmt, 0), row})
		case SQLITE_DONE: return out[:], true
		case: return nil, false
		}
	}
}
