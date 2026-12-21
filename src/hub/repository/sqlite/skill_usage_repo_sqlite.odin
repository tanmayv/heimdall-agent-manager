package sqlite

// Skill usage storage (docs/plans/skills-catalog-and-usage.md §2.3, §5.4):
// skill_usage_events, skill_usage_daily and skill_deliveries from migration
// skills_002_usage. Every multi-row write is one BEGIN IMMEDIATE transaction
// on the main connection, under the repository write guard.

import "core:c"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Skill_Usage_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_skill_usage_repository :: proc(impl: ^Skill_Usage_Repo_SQLite, conn: ^Conn) -> iface.Skill_Usage_Repository {
	impl.conn = conn
	return {
		ctx = impl, record_events = skill_usage_record_events_sqlite, replace_deliveries = skill_usage_replace_deliveries_sqlite,
		ref_owned = skill_usage_ref_owned_sqlite, prune = skill_usage_prune_sqlite,
		aggregate = skill_usage_aggregate_sqlite, list_events = skill_usage_list_events_sqlite,
		skill_stats = skill_usage_skill_stats_sqlite, bridge_deliveries = skill_usage_bridge_deliveries_sqlite,
	}
}

@(private = "file")
Su_Arg :: union { string, i64 }

@(private = "file")
su_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "skill usage storage operation failed")
}

@(private = "file")
su_prepare :: proc(conn: ^Conn, query: string, args: []Su_Arg) -> (stmt: sqlite3_stmt, ok: bool) {
	if conn == nil || conn.db == nil do return nil, false
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil, false
	for arg, i in args {
		switch v in arg {
		case string: bind_text(stmt, i + 1, v)
		case i64: sqlite3_bind_int64(stmt, c.int(i + 1), v)
		}
	}
	return stmt, true
}

// su_write runs one statement and returns the rows it changed.
@(private = "file")
su_write :: proc(conn: ^Conn, query: string, args: ..Su_Arg) -> (changes: int, ok: bool) {
	stmt, prepared := su_prepare(conn, query, args)
	if !prepared do return 0, false
	defer sqlite3_finalize(stmt)
	rc, n := step_changes(conn.db, stmt)
	return n, rc == SQLITE_DONE
}

// su_tx runs body inside BEGIN IMMEDIATE ... COMMIT on the main connection.
@(private = "file")
su_tx :: proc(conn: ^Conn, body: proc(conn: ^Conn, data: rawptr) -> bool, data: rawptr) -> bool {
	if conn == nil || conn.db == nil do return false
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	mutex := sqlite3_db_mutex(conn.db)
	sqlite3_mutex_enter(mutex)
	defer sqlite3_mutex_leave(mutex)
	if !exec(conn, "BEGIN IMMEDIATE;") do return false
	committed := false
	defer if !committed do _ = exec(conn, "ROLLBACK;")
	if !body(conn, data) do return false
	if !exec(conn, "COMMIT;") do return false
	committed = true
	return true
}

SKILL_USAGE_ROLLUP_LOAD_SQL :: `INSERT INTO skill_usage_daily(owner_user_id, day, skill_kind, skill_ref, agent_id, provider, loads, delivered)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, 1, 0)
ON CONFLICT(owner_user_id, day, skill_kind, skill_ref, agent_id, provider) DO UPDATE SET loads = loads + 1`

SKILL_USAGE_ROLLUP_DELIVERED_SQL :: `INSERT INTO skill_usage_daily(owner_user_id, day, skill_kind, skill_ref, agent_id, provider, loads, delivered)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, 0, 1)
ON CONFLICT(owner_user_id, day, skill_kind, skill_ref, agent_id, provider) DO UPDATE SET delivered = delivered + 1`

@(private = "file")
Su_Events_Data :: struct {
	rows:     []iface.Skill_Usage_Event_Row,
	inserted: int,
}

@(private = "file")
skill_usage_record_events_sqlite :: proc(ctx: rawptr, rows: []iface.Skill_Usage_Event_Row) -> (inserted: int, err: domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	if len(rows) == 0 do return 0, {}
	data := Su_Events_Data{rows = rows}
	body :: proc(conn: ^Conn, raw: rawptr) -> bool {
		d := (^Su_Events_Data)(raw)
		for r in d.rows {
			n, ok := su_write(conn, `INSERT OR IGNORE INTO skill_usage_events(event_id, owner_user_id, skill_kind, skill_ref, skill_revision, agent_id, instance_id, chain_id, task_id, project_id, bridge_id, provider, signal, occurred_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)`,
				r.event_id, r.owner_user_id, r.skill_kind, r.skill_ref, r.skill_revision, r.agent_id, r.instance_id,
				r.chain_id, r.task_id, r.project_id, r.bridge_id, r.provider, r.signal, r.occurred_at)
			if !ok do return false
			// A duplicate event_id (a retried batch) changes nothing: the
			// rollup only counts rows this call inserted.
			if n != 1 do continue
			if _, rok := su_write(conn, SKILL_USAGE_ROLLUP_LOAD_SQL, r.owner_user_id, r.occurred_at[:10], r.skill_kind, r.skill_ref, r.agent_id, r.provider); !rok do return false
			d.inserted += 1
		}
		return true
	}
	if !su_tx(impl.conn, body, &data) do return 0, su_error()
	return data.inserted, {}
}

@(private = "file")
Su_Delivery_Data :: struct {
	write:   iface.Skill_Delivery_Write,
	counted: int,
}

@(private = "file")
skill_usage_replace_deliveries_sqlite :: proc(ctx: rawptr, write: iface.Skill_Delivery_Write) -> (newly_delivered: int, err: domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	data := Su_Delivery_Data{write = write}
	body :: proc(conn: ^Conn, raw: rawptr) -> bool {
		d := (^Su_Delivery_Data)(raw)
		w := d.write
		// Previously delivered revisions of this instance, keyed kind|ref.
		previous := make(map[string]i64, context.temp_allocator)
		{
			stmt, ok := su_prepare(conn, "SELECT skill_kind, skill_ref, skill_revision FROM skill_deliveries WHERE instance_id = ?1 AND status = 'delivered'", []Su_Arg{w.instance_id})
			if !ok do return false
			defer sqlite3_finalize(stmt)
			for {
				rc := sqlite3_step(stmt)
				if rc == SQLITE_DONE do break
				if rc != SQLITE_ROW do return false
				key := strings.concatenate({column_text_unowned(stmt, 0), "|", column_text_unowned(stmt, 1)}, context.temp_allocator)
				previous[key] = sqlite3_column_int64(stmt, 2)
			}
		}
		if _, ok := su_write(conn, "DELETE FROM skill_deliveries WHERE instance_id = ?1", w.instance_id); !ok do return false
		for it in w.items {
			if _, ok := su_write(conn, `INSERT INTO skill_deliveries(instance_id, skill_kind, skill_ref, owner_user_id, agent_id, bridge_id, run_count, skill_revision, status, reason, reported_at)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)`,
				w.instance_id, it.skill_kind, it.skill_ref, w.owner_user_id, w.agent_id, w.bridge_id, w.run_count, it.revision, it.status, it.reason, w.reported_at); !ok {
				return false
			}
			if it.status != "delivered" do continue
			key := strings.concatenate({it.skill_kind, "|", it.skill_ref}, context.temp_allocator)
			if rev, seen := previous[key]; seen && rev == it.revision do continue
			if _, ok := su_write(conn, SKILL_USAGE_ROLLUP_DELIVERED_SQL, w.owner_user_id, w.day, it.skill_kind, it.skill_ref, w.agent_id, w.provider); !ok do return false
			d.counted += 1
		}
		return true
	}
	if !su_tx(impl.conn, body, &data) do return 0, su_error()
	return data.counted, {}
}

@(private = "file")
skill_usage_ref_owned_sqlite :: proc(ctx: rawptr, owner, skill_kind, skill_ref: string) -> (owned: bool, err: domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	query: string
	switch skill_kind {
	case "catalog": query = "SELECT EXISTS(SELECT 1 FROM skills WHERE skill_id = ?1 AND owner_user_id = ?2)"
	case "memory": query = "SELECT EXISTS(SELECT 1 FROM memories WHERE memory_id = ?1 AND owner_user_id = ?2)"
	case: return false, {}
	}
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, ok := su_prepare(impl.conn, query, []Su_Arg{skill_ref, owner})
	if !ok do return false, su_error()
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return false, su_error()
	return sqlite3_column_int64(stmt, 0) == 1, {}
}

@(private = "file")
Su_Prune_Data :: struct {
	events_before, deliveries_before: string,
	events, deliveries:               int,
}

@(private = "file")
skill_usage_prune_sqlite :: proc(ctx: rawptr, events_before, deliveries_before: string) -> (events, deliveries: int, err: domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	data := Su_Prune_Data{events_before = events_before, deliveries_before = deliveries_before}
	body :: proc(conn: ^Conn, raw: rawptr) -> bool {
		d := (^Su_Prune_Data)(raw)
		ok: bool
		d.events, ok = su_write(conn, "DELETE FROM skill_usage_events WHERE occurred_at < ?1", d.events_before)
		if !ok do return false
		stale: int
		stale, ok = su_write(conn, `DELETE FROM skill_deliveries WHERE reported_at < ?1 AND NOT EXISTS (
  SELECT 1 FROM agent_instances i WHERE i.agent_instance_id = skill_deliveries.instance_id AND i.runtime_status IN ` + domain.CHAIN_RUNNING_STATES + `)`, d.deliveries_before)
		if !ok do return false
		gone: int
		gone, ok = su_write(conn, "DELETE FROM skill_deliveries WHERE NOT EXISTS (SELECT 1 FROM agent_instances i WHERE i.agent_instance_id = skill_deliveries.instance_id)")
		if !ok do return false
		d.deliveries = stale + gone
		return true
	}
	if !su_tx(impl.conn, body, &data) do return 0, 0, su_error()
	return data.events, data.deliveries, {}
}

// ── Read side (§3.2) ──────────────────────────────────────────────────────────

// su_query runs a read and calls row for each result row; the statement is
// finalized before returning.
@(private = "file")
su_query :: proc(conn: ^Conn, query: string, args: []Su_Arg, row: proc(stmt: sqlite3_stmt, data: rawptr), data: rawptr) -> bool {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, ok := su_prepare(conn, query, args)
	if !ok do return false
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do return true
		if rc != SQLITE_ROW do return false
		row(stmt, data)
	}
}

// The group_by column of each source. Only these whitelisted expressions are
// ever spliced into SQL; "" means the request cannot be served by that source.
@(private = "file")
su_group_column :: proc(group_by: string, from_events: bool) -> string {
	switch group_by {
	case "day":      return "substr(occurred_at, 1, 10)" if from_events else "day"
	case "agent":    return "agent_id"
	case "provider": return "provider"
	case "chain":    return "chain_id" if from_events else ""
	case "skill":    return "''"
	}
	return ""
}

@(private = "file")
skill_usage_aggregate_sqlite :: proc(ctx: rawptr, q: iface.Skill_Usage_Query) -> ([]iface.Skill_Usage_Group_Row, domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	column := su_group_column(q.group_by, q.from_events)
	if column == "" do return nil, domain.domain_error(.Validation_Failed, "unsupported usage grouping")
	table, at, delivered := "skill_usage_daily", "day", "SUM(delivered)"
	if q.from_events {
		table, at, delivered = "skill_usage_events", "occurred_at", "0"
	}
	kind_ref := "skill_kind, skill_ref" if q.group_by == "skill" else "'', ''"
	group := "skill_kind, skill_ref" if q.group_by == "skill" else "1"
	order := "1 ASC" if q.group_by == "day" else "4 DESC, 1 ASC, 2 ASC, 3 ASC"
	sql := strings.concatenate({
		"SELECT ", column, ", ", kind_ref, ", SUM(", "1" if q.from_events else "loads", "), ", delivered,
		" FROM ", table,
		" WHERE owner_user_id = ?1 AND (?2 = '' OR skill_kind = ?2) AND (?3 = '' OR skill_ref = ?3)",
		" AND (?4 = '' OR agent_id = ?4) AND (?5 = '' OR provider = ?5)",
		" AND (?6 = '' OR ", at, " >= ?6) AND (?7 = '' OR ", at, " <= ?7)",
		" GROUP BY ", group, " ORDER BY ", order, " LIMIT ?8",
	}, context.temp_allocator)
	limit := q.limit if q.limit > 0 else 1000
	out := make([dynamic]iface.Skill_Usage_Group_Row)
	collect :: proc(stmt: sqlite3_stmt, data: rawptr) {
		rows := (^[dynamic]iface.Skill_Usage_Group_Row)(data)
		append(rows, iface.Skill_Usage_Group_Row{
			key = column_text(stmt, 0), skill_kind = column_text(stmt, 1), skill_ref = column_text(stmt, 2),
			loads = sqlite3_column_int64(stmt, 3), delivered = sqlite3_column_int64(stmt, 4),
		})
	}
	args := []Su_Arg{q.owner_user_id, q.skill_kind, q.skill_ref, q.agent_id, q.provider, q.from, q.to, i64(limit)}
	if !su_query(impl.conn, sql, args, collect, &out) {
		for r in out { delete(r.key); delete(r.skill_kind); delete(r.skill_ref) }
		delete(out)
		return nil, su_error()
	}
	return out[:], {}
}

@(private = "file")
skill_usage_list_events_sqlite :: proc(ctx: rawptr, q: iface.Skill_Usage_Event_Query) -> ([]iface.Skill_Usage_Event_Record, domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	limit := q.limit if q.limit > 0 else 50
	out := make([dynamic]iface.Skill_Usage_Event_Record)
	collect :: proc(stmt: sqlite3_stmt, data: rawptr) {
		rows := (^[dynamic]iface.Skill_Usage_Event_Record)(data)
		rec: iface.Skill_Usage_Event_Record
		rec.seq = sqlite3_column_int64(stmt, 0)
		rec.event_id = column_text(stmt, 1)
		rec.owner_user_id = column_text(stmt, 2)
		rec.skill_kind = column_text(stmt, 3)
		rec.skill_ref = column_text(stmt, 4)
		rec.skill_revision = sqlite3_column_int64(stmt, 5)
		rec.agent_id = column_text(stmt, 6)
		rec.instance_id = column_text(stmt, 7)
		rec.chain_id = column_text(stmt, 8)
		rec.task_id = column_text(stmt, 9)
		rec.project_id = column_text(stmt, 10)
		rec.bridge_id = column_text(stmt, 11)
		rec.provider = column_text(stmt, 12)
		rec.signal = column_text(stmt, 13)
		rec.occurred_at = column_text(stmt, 14)
		append(rows, rec)
	}
	ok := su_query(impl.conn, `SELECT seq, event_id, owner_user_id, skill_kind, skill_ref, skill_revision, agent_id, instance_id, chain_id, task_id, project_id, bridge_id, provider, signal, occurred_at
FROM skill_usage_events
WHERE owner_user_id = ?1 AND (?2 = '' OR skill_kind = ?2) AND (?3 = '' OR skill_ref = ?3) AND (?4 = '' OR agent_id = ?4) AND (?5 <= 0 OR seq < ?5)
ORDER BY seq DESC LIMIT ?6`, []Su_Arg{q.owner_user_id, q.skill_kind, q.skill_ref, q.agent_id, q.before_seq, i64(limit)}, collect, &out)
	if !ok {
		delete(out)
		return nil, su_error()
	}
	return out[:], {}
}

@(private = "file")
skill_usage_skill_stats_sqlite :: proc(ctx: rawptr, owner, since_day: string) -> ([]iface.Skill_Usage_Skill_Stats, domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	out := make([dynamic]iface.Skill_Usage_Skill_Stats)
	collect :: proc(stmt: sqlite3_stmt, data: rawptr) {
		rows := (^[dynamic]iface.Skill_Usage_Skill_Stats)(data)
		append(rows, iface.Skill_Usage_Skill_Stats{
			skill_kind = column_text(stmt, 0), skill_ref = column_text(stmt, 1),
			loads = sqlite3_column_int64(stmt, 2), last_used_at = column_text(stmt, 3),
		})
	}
	// The newest raw event is exact; past raw retention the newest rollup day
	// with loads is the best remaining answer.
	ok := su_query(impl.conn, `SELECT d.skill_kind, d.skill_ref,
  SUM(CASE WHEN d.day >= ?2 THEN d.loads ELSE 0 END),
  COALESCE((SELECT MAX(e.occurred_at) FROM skill_usage_events e WHERE e.owner_user_id = ?1 AND e.skill_kind = d.skill_kind AND e.skill_ref = d.skill_ref),
           MAX(CASE WHEN d.loads > 0 THEN d.day END), '')
FROM skill_usage_daily d WHERE d.owner_user_id = ?1
GROUP BY d.skill_kind, d.skill_ref`, []Su_Arg{owner, since_day}, collect, &out)
	if !ok {
		delete(out)
		return nil, su_error()
	}
	return out[:], {}
}

@(private = "file")
skill_usage_bridge_deliveries_sqlite :: proc(ctx: rawptr, owner, skill_kind, skill_ref: string) -> ([]iface.Skill_Bridge_Delivery_Row, domain.Domain_Error) {
	impl := (^Skill_Usage_Repo_SQLite)(ctx)
	out := make([dynamic]iface.Skill_Bridge_Delivery_Row)
	collect :: proc(stmt: sqlite3_stmt, data: rawptr) {
		rows := (^[dynamic]iface.Skill_Bridge_Delivery_Row)(data)
		append(rows, iface.Skill_Bridge_Delivery_Row{
			bridge_id = column_text(stmt, 0), delivered = int(sqlite3_column_int64(stmt, 1)), skipped = int(sqlite3_column_int64(stmt, 2)),
			revision = sqlite3_column_int64(stmt, 3), last_reported_at = column_text(stmt, 4), reason = column_text(stmt, 5),
		})
	}
	ok := su_query(impl.conn, `SELECT d.bridge_id,
  SUM(CASE WHEN d.status = 'delivered' THEN 1 ELSE 0 END),
  SUM(CASE WHEN d.status = 'skipped' THEN 1 ELSE 0 END),
  MAX(CASE WHEN d.status = 'delivered' THEN d.skill_revision ELSE 0 END),
  MAX(d.reported_at),
  COALESCE((SELECT s.reason FROM skill_deliveries s WHERE s.owner_user_id = ?1 AND s.skill_kind = ?2 AND s.skill_ref = ?3
            AND s.bridge_id = d.bridge_id AND s.status = 'skipped' ORDER BY s.reported_at DESC, s.instance_id LIMIT 1), '')
FROM skill_deliveries d
WHERE d.owner_user_id = ?1 AND d.skill_kind = ?2 AND d.skill_ref = ?3
GROUP BY d.bridge_id ORDER BY d.bridge_id`, []Su_Arg{owner, skill_kind, skill_ref}, collect, &out)
	if !ok {
		delete(out)
		return nil, su_error()
	}
	return out[:], {}
}
