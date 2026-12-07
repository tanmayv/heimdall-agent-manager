package sqlite

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Provider Group storage (provider_groups_001_core.sql). Multi-statement writes
// run under a savepoint, so they are atomic for direct callers and inside a
// unit of work alike. Validation of names, entries and strategy happens in the
// service (service/providergroup); the schema's CHECKs are the backstop.
Provider_Group_Repo_SQLite :: struct {
	conn: ^Conn,
}

new_provider_group_repository :: proc(impl: ^Provider_Group_Repo_SQLite, conn: ^Conn) -> iface.Provider_Group_Repository {
	impl.conn = conn
	return iface.Provider_Group_Repository {
		ctx = rawptr(impl),
		create = provider_group_create_sqlite,
		get = provider_group_get_sqlite,
		list = provider_group_list_sqlite,
		update = provider_group_update_sqlite,
		delete = provider_group_delete_sqlite,
		usage_list = provider_group_usage_list_sqlite,
		usage_record = provider_group_usage_record_sqlite,
	}
}

@(private = "file")
pg_db_error :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, strings.concatenate({"provider group storage failed: ", what}, context.temp_allocator))
}

@(private = "file")
pg_conn :: proc(ctx: rawptr) -> ^Conn {
	impl := (^Provider_Group_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil do return nil
	return impl.conn
}

@(private = "file")
pg_prepare :: proc(conn: ^Conn, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil, false
	return stmt, true
}

@(private = "file")
pg_strategy_from_text :: proc(name: string) -> contracts.Provider_Group_Strategy {
	// Storage CHECKs keep the column to the four names; '' cannot occur.
	s, _ := contracts.provider_group_strategy_parse(name)
	return s
}

PG_SQL_GROUP_COLUMNS :: "provider_group_id, owner_user_id, name, description, strategy, revision, created_at, updated_at"

@(private = "file")
pg_group_from_stmt :: proc(stmt: sqlite3_stmt) -> domain.Provider_Group {
	return domain.Provider_Group {
		provider_group_id = column_text(stmt, 0),
		owner_user_id = column_text(stmt, 1),
		name = column_text(stmt, 2),
		description = column_text(stmt, 3),
		strategy = pg_strategy_from_text(column_text_unowned(stmt, 4)),
		revision = i64(sqlite3_column_int64(stmt, 5)),
		created_at = column_text(stmt, 6),
		updated_at = column_text(stmt, 7),
	}
}

// pg_entries_load reads a group's entries in position order (caller-owned).
@(private = "file")
pg_entries_load :: proc(conn: ^Conn, provider_group_id: string) -> ([]contracts.Provider_Group_Entry, domain.Domain_Error) {
	stmt, ok := pg_prepare(conn, "SELECT position, provider, provider_profile, model, transport FROM provider_group_entries WHERE provider_group_id = ? ORDER BY position ASC;")
	if !ok do return nil, pg_db_error("prepare entries")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, provider_group_id)
	rows := make([dynamic]contracts.Provider_Group_Entry, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {
			for e in rows do domain.provider_group_entry_destroy(e)
			return nil, pg_db_error("read entries")
		}
		append(&rows, contracts.Provider_Group_Entry {
			position = int(sqlite3_column_int64(stmt, 0)),
			provider = column_text(stmt, 1),
			provider_profile = column_text(stmt, 2),
			model = column_text(stmt, 3),
			transport = column_text(stmt, 4),
		})
	}
	if len(rows) == 0 do return nil, {}
	out := make([]contracts.Provider_Group_Entry, len(rows))
	copy(out, rows[:])
	return out, {}
}

// pg_entries_write replaces a group's entries and prunes usage rows of
// entries that are no longer in the group. Runs inside the caller's savepoint.
@(private = "file")
pg_entries_write :: proc(conn: ^Conn, provider_group_id: string, entries: []contracts.Provider_Group_Entry) -> domain.Domain_Error {
	del, ok := pg_prepare(conn, "DELETE FROM provider_group_entries WHERE provider_group_id = ?;")
	if !ok do return pg_db_error("prepare entry delete")
	bind_text(del, 1, provider_group_id)
	rc := sqlite3_step(del); sqlite3_finalize(del)
	if rc != SQLITE_DONE do return pg_db_error("delete entries")
	for e in entries {
		ins, iok := pg_prepare(conn, "INSERT INTO provider_group_entries (provider_group_id, position, provider, provider_profile, model, transport) VALUES (?, ?, ?, ?, ?, ?);")
		if !iok do return pg_db_error("prepare entry insert")
		bind_text(ins, 1, provider_group_id); sqlite3_bind_int64(ins, 2, i64(e.position))
		bind_text(ins, 3, e.provider); bind_text(ins, 4, e.provider_profile); bind_text(ins, 5, e.model); bind_text(ins, 6, e.transport)
		irc := sqlite3_step(ins); sqlite3_finalize(ins)
		if irc & 0xff == SQLITE_CONSTRAINT do return domain.domain_error(.Unprocessable_Entity, "provider group entries are invalid or duplicated", `{"code":"provider_group_entry_duplicate"}`)
		if irc != SQLITE_DONE do return pg_db_error("insert entry")
	}
	prune, pok := pg_prepare(conn, `DELETE FROM provider_group_usage WHERE provider_group_id = ?1 AND NOT EXISTS (
		SELECT 1 FROM provider_group_entries e WHERE e.provider_group_id = ?1 AND e.provider = provider_group_usage.provider
		AND e.provider_profile = provider_group_usage.provider_profile AND e.model = provider_group_usage.model
		AND e.transport = provider_group_usage.transport);`)
	if !pok do return pg_db_error("prepare usage prune")
	bind_text(prune, 1, provider_group_id)
	rc = sqlite3_step(prune); sqlite3_finalize(prune)
	if rc != SQLITE_DONE do return pg_db_error("prune usage")
	return {}
}

// Named savepoints around multi-statement writes (callers hold the db mutex).
@(private = "file")
pg_savepoint_begin :: proc(conn: ^Conn, name: string) -> bool {
	return exec(conn, strings.concatenate({"SAVEPOINT ", name, ";"}, context.temp_allocator))
}
@(private = "file")
pg_savepoint_end :: proc(conn: ^Conn, name: string, commit: bool) -> bool {
	if commit do return exec(conn, strings.concatenate({"RELEASE ", name, ";"}, context.temp_allocator))
	_ = exec(conn, strings.concatenate({"ROLLBACK TO ", name, "; RELEASE ", name, ";"}, context.temp_allocator))
	return false
}

provider_group_create_sqlite :: proc(ctx: rawptr, group: domain.Provider_Group) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return pg_db_error("repository is not open")
	mu := sqlite3_db_mutex(conn.db); sqlite3_mutex_enter(mu); defer sqlite3_mutex_leave(mu)
	if !pg_savepoint_begin(conn, "provider_group_create") do return pg_db_error("begin create")
	committed := false
	defer if !committed do pg_savepoint_end(conn, "provider_group_create", false)
	stmt, ok := pg_prepare(conn, "INSERT INTO provider_groups (" + PG_SQL_GROUP_COLUMNS + ") VALUES (?, ?, ?, ?, ?, 1, ?, ?);")
	if !ok do return pg_db_error("prepare create")
	bind_text(stmt, 1, group.provider_group_id); bind_text(stmt, 2, group.owner_user_id)
	bind_text(stmt, 3, group.name); bind_text(stmt, 4, group.description)
	bind_text(stmt, 5, contracts.provider_group_strategy_name(group.strategy))
	bind_text(stmt, 6, group.created_at); bind_text(stmt, 7, group.updated_at)
	rc := sqlite3_step(stmt); sqlite3_finalize(stmt)
	if rc & 0xff == SQLITE_CONSTRAINT do return domain.domain_error(.Conflict, "a provider group with this name already exists", `{"code":"provider_group_name_taken"}`)
	if rc != SQLITE_DONE do return pg_db_error("create")
	if err := pg_entries_write(conn, group.provider_group_id, group.entries); err.code != .None do return err
	if !pg_savepoint_end(conn, "provider_group_create", true) do return pg_db_error("commit create")
	committed = true
	return {}
}

provider_group_get_sqlite :: proc(ctx: rawptr, owner_user_id, provider_group_id: string) -> (domain.Provider_Group, bool, domain.Domain_Error) {
	guard := tx_repository_enter(); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return {}, false, pg_db_error("repository is not open")
	stmt, ok := pg_prepare(conn, "SELECT " + PG_SQL_GROUP_COLUMNS + " FROM provider_groups WHERE owner_user_id = ? AND provider_group_id = ?;")
	if !ok do return {}, false, pg_db_error("prepare get")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner_user_id); bind_text(stmt, 2, provider_group_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, pg_db_error("get")
	group := pg_group_from_stmt(stmt)
	entries, err := pg_entries_load(conn, group.provider_group_id)
	if err.code != .None {domain.provider_group_destroy(group); return {}, false, err}
	group.entries = entries
	return group, true, {}
}

provider_group_list_sqlite :: proc(ctx: rawptr, owner_user_id: string) -> ([dynamic]domain.Provider_Group, domain.Domain_Error) {
	guard := tx_repository_enter(); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return nil, pg_db_error("repository is not open")
	stmt, ok := pg_prepare(conn, "SELECT " + PG_SQL_GROUP_COLUMNS + " FROM provider_groups WHERE owner_user_id = ? ORDER BY name ASC, provider_group_id ASC;")
	if !ok do return nil, pg_db_error("prepare list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, owner_user_id)
	groups := make([dynamic]domain.Provider_Group)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {domain.provider_groups_destroy(groups); return nil, pg_db_error("list")}
		append(&groups, pg_group_from_stmt(stmt))
	}
	for &g in groups {
		entries, err := pg_entries_load(conn, g.provider_group_id)
		if err.code != .None {domain.provider_groups_destroy(groups); return nil, err}
		g.entries = entries
	}
	return groups, {}
}

provider_group_update_sqlite :: proc(ctx: rawptr, group: domain.Provider_Group, expected_revision: i64) -> (i64, domain.Domain_Error) {
	guard := tx_repository_enter(.Write); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return 0, pg_db_error("repository is not open")
	mu := sqlite3_db_mutex(conn.db); sqlite3_mutex_enter(mu); defer sqlite3_mutex_leave(mu)
	if !pg_savepoint_begin(conn, "provider_group_update") do return 0, pg_db_error("begin update")
	committed := false
	defer if !committed do pg_savepoint_end(conn, "provider_group_update", false)
	stmt, ok := pg_prepare(conn, "UPDATE provider_groups SET name = ?3, description = ?4, strategy = ?5, revision = revision + 1, updated_at = ?6 WHERE owner_user_id = ?1 AND provider_group_id = ?2 AND revision = ?7;")
	if !ok do return 0, pg_db_error("prepare update")
	bind_text(stmt, 1, group.owner_user_id); bind_text(stmt, 2, group.provider_group_id)
	bind_text(stmt, 3, group.name); bind_text(stmt, 4, group.description)
	bind_text(stmt, 5, contracts.provider_group_strategy_name(group.strategy)); bind_text(stmt, 6, group.updated_at)
	sqlite3_bind_int64(stmt, 7, expected_revision)
	rc, changes := step_changes(conn.db, stmt); sqlite3_finalize(stmt)
	if rc & 0xff == SQLITE_CONSTRAINT do return 0, domain.domain_error(.Conflict, "a provider group with this name already exists", `{"code":"provider_group_name_taken"}`)
	if rc != SQLITE_DONE do return 0, pg_db_error("update")
	if changes == 0 {
		// Tell a missing group from a stale revision.
		current, found, err := provider_group_get_sqlite(ctx, group.owner_user_id, group.provider_group_id)
		if err.code != .None do return 0, err
		if !found do return 0, domain.domain_error(.Not_Found, "provider group not found")
		domain.provider_group_destroy(current)
		e := domain.domain_error(.Conflict, "provider group changed; reload it and retry", `{"code":"provider_group_revision_conflict"}`)
		e.cause = "provider_group_revision_conflict"
		return 0, e
	}
	if err := pg_entries_write(conn, group.provider_group_id, group.entries); err.code != .None do return 0, err
	if !pg_savepoint_end(conn, "provider_group_update", true) do return 0, pg_db_error("commit update")
	committed = true
	return expected_revision + 1, {}
}

provider_group_delete_sqlite :: proc(ctx: rawptr, owner_user_id, provider_group_id: string, expected_revision: i64) -> (bool, domain.Domain_Error) {
	guard := tx_repository_enter(.Write); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return false, pg_db_error("repository is not open")
	mu := sqlite3_db_mutex(conn.db); sqlite3_mutex_enter(mu); defer sqlite3_mutex_leave(mu)
	if !pg_savepoint_begin(conn, "provider_group_delete") do return false, pg_db_error("begin delete")
	committed := false
	defer if !committed do pg_savepoint_end(conn, "provider_group_delete", false)
	stmt, ok := pg_prepare(conn, "DELETE FROM provider_groups WHERE owner_user_id = ?1 AND provider_group_id = ?2 AND (?3 = 0 OR revision = ?3);")
	if !ok do return false, pg_db_error("prepare delete")
	bind_text(stmt, 1, owner_user_id); bind_text(stmt, 2, provider_group_id); sqlite3_bind_int64(stmt, 3, expected_revision)
	rc, changes := step_changes(conn.db, stmt); sqlite3_finalize(stmt)
	if rc != SQLITE_DONE do return false, pg_db_error("delete")
	if changes == 0 {
		if expected_revision == 0 do return false, {}
		current, found, err := provider_group_get_sqlite(ctx, owner_user_id, provider_group_id)
		if err.code != .None do return false, err
		if !found do return false, {}
		domain.provider_group_destroy(current)
		e := domain.domain_error(.Conflict, "provider group changed; reload it and retry", `{"code":"provider_group_revision_conflict"}`)
		e.cause = "provider_group_revision_conflict"
		return false, e
	}
	// Foreign keys cascade; the explicit deletes keep a connection without
	// PRAGMA foreign_keys consistent too.
	for query in ([2]string{"DELETE FROM provider_group_entries WHERE provider_group_id = ?;", "DELETE FROM provider_group_usage WHERE provider_group_id = ?;"}) {
		child, cok := pg_prepare(conn, query)
		if !cok do return false, pg_db_error("prepare child delete")
		bind_text(child, 1, provider_group_id)
		crc := sqlite3_step(child); sqlite3_finalize(child)
		if crc != SQLITE_DONE do return false, pg_db_error("child delete")
	}
	if !pg_savepoint_end(conn, "provider_group_delete", true) do return false, pg_db_error("commit delete")
	committed = true
	return true, {}
}

provider_group_usage_list_sqlite :: proc(ctx: rawptr, provider_group_id, bridge_id: string) -> ([dynamic]domain.Provider_Group_Usage, domain.Domain_Error) {
	guard := tx_repository_enter(); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return nil, pg_db_error("repository is not open")
	stmt, ok := pg_prepare(conn, "SELECT bridge_id, provider, provider_profile, model, transport, last_used_at, use_count, rr_seq FROM provider_group_usage WHERE provider_group_id = ? AND bridge_id = ? ORDER BY rr_seq ASC, provider ASC, provider_profile ASC, model ASC, transport ASC;")
	if !ok do return nil, pg_db_error("prepare usage list")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, provider_group_id); bind_text(stmt, 2, bridge_id)
	rows := make([dynamic]domain.Provider_Group_Usage)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW {domain.provider_group_usages_destroy(rows); return nil, pg_db_error("usage list")}
		append(&rows, domain.Provider_Group_Usage {
			bridge_id = column_text(stmt, 0),
			provider = column_text(stmt, 1),
			provider_profile = column_text(stmt, 2),
			model = column_text(stmt, 3),
			transport = column_text(stmt, 4),
			last_used_at = column_text(stmt, 5),
			use_count = i64(sqlite3_column_int64(stmt, 6)),
			rr_seq = i64(sqlite3_column_int64(stmt, 7)),
		})
	}
	return rows, {}
}

// One statement: the next rr_seq is computed inside the upsert, so concurrent
// recorders on the single writer connection never reuse a sequence value.
PG_SQL_USAGE_RECORD :: `INSERT INTO provider_group_usage (provider_group_id, bridge_id, provider, provider_profile, model, transport, last_used_at, use_count, rr_seq)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 1, (SELECT COALESCE(MAX(rr_seq), 0) + 1 FROM provider_group_usage WHERE provider_group_id = ?1 AND bridge_id = ?2))
ON CONFLICT (provider_group_id, bridge_id, provider, provider_profile, model, transport) DO UPDATE SET
	last_used_at = excluded.last_used_at, use_count = provider_group_usage.use_count + 1, rr_seq = excluded.rr_seq;`

provider_group_usage_record_sqlite :: proc(ctx: rawptr, provider_group_id, bridge_id: string, entry: contracts.Provider_Group_Entry, used_at: string) -> domain.Domain_Error {
	guard := tx_repository_enter(.Write); defer tx_repository_leave(guard)
	conn := pg_conn(ctx)
	if conn == nil do return pg_db_error("repository is not open")
	stmt, ok := pg_prepare(conn, PG_SQL_USAGE_RECORD)
	if !ok do return pg_db_error("prepare usage record")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, provider_group_id); bind_text(stmt, 2, bridge_id)
	bind_text(stmt, 3, entry.provider); bind_text(stmt, 4, entry.provider_profile); bind_text(stmt, 5, entry.model); bind_text(stmt, 6, entry.transport)
	bind_text(stmt, 7, used_at)
	rc := sqlite3_step(stmt)
	if rc & 0xff == SQLITE_CONSTRAINT do return domain.domain_error(.Not_Found, "provider group not found")
	if rc != SQLITE_DONE do return pg_db_error("usage record")
	return {}
}
