package sqlite

import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Storage usage per owner (budgets design Q0 section 8.5; migration
// budgets_002_account_usage.sql). Triggers keep account_usage exact on every
// write; this file counts a missing total once, reconciles totals, and saves an
// artifact behind a storage check.

Usage_Repo_SQLite :: struct { conn: ^Conn }

// Usage_Counted_Table is one table counted toward a storage resource and the
// stored size of one row. The size expression must match the triggers in
// budgets_002_account_usage.sql (test_account_usage_triggers_match_reconcile).
Usage_Counted_Table :: struct {
	resource: string,
	table:    string,
	size:     string,
}

USAGE_COUNTED_TABLES :: [?]Usage_Counted_Table{
	{iface.USAGE_STORAGE_ARTIFACTS, "artifacts", "size_bytes"},
	// Older versions' payloads, once per (owner, content hash); the head
	// version is the artifacts row above (artifacts_001_versions.sql).
	{iface.USAGE_STORAGE_ARTIFACTS, "artifact_blobs", "size_bytes"},
	{iface.USAGE_STORAGE_CONTENT, "chat_messages", "COALESCE(length(CAST(body AS BLOB)), 0) + COALESCE(length(CAST(metadata_json AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "channel_messages", "COALESCE(length(CAST(body AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "task_comments", "COALESCE(length(CAST(body AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "memories", "COALESCE(length(CAST(title AS BLOB)), 0) + COALESCE(length(CAST(description AS BLOB)), 0) + COALESCE(length(CAST(body AS BLOB)), 0) + COALESCE(length(CAST(evidence AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "issues", "COALESCE(length(CAST(title AS BLOB)), 0) + COALESCE(length(CAST(description AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "issue_comments", "COALESCE(length(CAST(body AS BLOB)), 0)"},
	{iface.USAGE_STORAGE_CONTENT, "templates", "COALESCE(length(CAST(name AS BLOB)), 0) + COALESCE(length(CAST(description AS BLOB)), 0) + COALESCE(length(CAST(persona AS BLOB)), 0) + COALESCE(length(CAST(instructions AS BLOB)), 0)"},
}

new_usage_repository :: proc(impl: ^Usage_Repo_SQLite, conn: ^Conn) -> iface.Usage_Repository {
	impl.conn = conn
	return iface.Usage_Repository{ctx = rawptr(impl), used = usage_used_sqlite, reconcile_batch = usage_reconcile_batch_sqlite}
}

// usage_sum_sql is one scalar SELECT of an owner's (?1) recomputed total.
usage_sum_sql :: proc(resource: string) -> (string, bool) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "SELECT 0")
	found := false
	for t in USAGE_COUNTED_TABLES {
		if t.resource != resource do continue
		found = true
		strings.write_string(&b, " + (SELECT COALESCE(SUM(")
		strings.write_string(&b, t.size)
		strings.write_string(&b, "), 0) FROM ")
		strings.write_string(&b, t.table)
		strings.write_string(&b, " WHERE owner_user_id = ?1)")
	}
	return strings.to_string(b), found
}

@(private = "file")
usage_error :: proc(conn: ^Conn, what: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, what)
}

@(private = "file")
usage_stmt :: proc(conn: ^Conn, query: string) -> (sqlite3_stmt, bool) {
	stmt: sqlite3_stmt
	rc := sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil)
	return stmt, rc == SQLITE_OK
}

// usage_query_i64 runs a one-row query and returns its first column; found is
// false when it returned no row.
@(private = "file")
usage_query_i64 :: proc(conn: ^Conn, query: string, args: []string) -> (value: i64, found: bool, ok: bool) {
	stmt, prepared := usage_stmt(conn, query)
	if !prepared do return 0, false, false
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return sqlite3_column_int64(stmt, 0), true, true
	case SQLITE_DONE: return 0, false, true
	}
	return 0, false, false
}

@(private = "file")
usage_write :: proc(conn: ^Conn, query: string, args: []string, numbers: []i64 = nil) -> bool {
	stmt, prepared := usage_stmt(conn, query)
	if !prepared do return false
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	for n, i in numbers do sqlite3_bind_int64(stmt, i32(len(args) + i + 1), n)
	return sqlite3_step(stmt) == SQLITE_DONE
}

// usage_ensure returns the owner's total, counting it once when the row is
// missing (backfill on first write). Call under tx_repository_enter. Also used
// by the artifact version writer (content_repo_versions.odin).
@(private)
usage_ensure :: proc(conn: ^Conn, user_id, resource: string) -> (int, domain.Domain_Error) {
	sum, known := usage_sum_sql(resource)
	if !known do return 0, domain.domain_error(.Validation_Failed, "unknown storage resource")
	insert := strings.concatenate({"INSERT INTO account_usage (user_id, resource, used) SELECT ?1, ?2, (", sum, ") WHERE NOT EXISTS (SELECT 1 FROM account_usage WHERE user_id = ?1 AND resource = ?2);"}, context.temp_allocator)
	if !usage_write(conn, insert, {user_id, resource}) do return 0, usage_error(conn, "could not count storage usage")
	used, found, ok := usage_query_i64(conn, "SELECT used FROM account_usage WHERE user_id = ?1 AND resource = ?2;", {user_id, resource})
	if !ok || !found do return 0, usage_error(conn, "could not read storage usage")
	return int(used), {}
}

usage_used_sqlite :: proc(ctx: rawptr, user_id, resource: string) -> (int, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	return usage_ensure((^Usage_Repo_SQLite)(ctx).conn, user_id, resource)
}

// usage_reconcile_batch_sqlite recomputes the totals of up to limit users after
// after_user_id, in one savepoint under the database lock, so no write lands
// between a recount and its correction.
usage_reconcile_batch_sqlite :: proc(ctx: rawptr, resource, after_user_id: string, limit: int, now: string) -> (out: iface.Usage_Reconcile_Batch, err: domain.Domain_Error) {
	conn := (^Usage_Repo_SQLite)(ctx).conn
	if _, known := usage_sum_sql(resource); !known do return {done = true}, domain.domain_error(.Validation_Failed, "unknown storage resource")
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	if !exec(conn, "SAVEPOINT usage_reconcile;") do return {}, usage_error(conn, "could not begin usage reconcile")
	done := false
	defer if !done {exec(conn, "ROLLBACK TO usage_reconcile;"); exec(conn, "RELEASE usage_reconcile;")}

	users := make([dynamic]string, context.temp_allocator)
	{
		stmt, prepared := usage_stmt(conn, "SELECT user_id FROM users WHERE user_id > ?1 ORDER BY user_id LIMIT ?2;")
		if !prepared do return {}, usage_error(conn, "could not list users for usage reconcile")
		defer sqlite3_finalize(stmt)
		bind_text(stmt, 1, after_user_id)
		sqlite3_bind_int64(stmt, 2, i64(max(limit, 1)))
		for sqlite3_step(stmt) == SQLITE_ROW do append(&users, strings.clone(column_text_unowned(stmt, 0), context.temp_allocator))
	}
	// One GROUP BY per counted table for the whole batch: tables without an
	// owner-leading index (chat_messages, channel_messages) are scanned once per
	// batch, not once per user.
	totals := make(map[string]i64, len(users), context.temp_allocator)
	if len(users) > 0 {
		ids, encode_err := json.marshal(users[:], allocator = context.temp_allocator)
		if encode_err != nil do return {}, usage_error(conn, "could not encode reconcile batch")
		for c in USAGE_COUNTED_TABLES {
			if c.resource != resource do continue
			query := strings.concatenate({"SELECT owner_user_id, COALESCE(SUM(", c.size, "), 0) FROM ", c.table,
				" WHERE owner_user_id IN (SELECT value FROM json_each(?1)) GROUP BY owner_user_id;"}, context.temp_allocator)
			stmt, prepared := usage_stmt(conn, query)
			if !prepared do return {}, usage_error(conn, "could not recount storage usage")
			bind_text(stmt, 1, string(ids))
			rc := sqlite3_step(stmt)
			for ; rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
				totals[strings.clone(column_text_unowned(stmt, 0), context.temp_allocator)] += sqlite3_column_int64(stmt, 1)
			}
			sqlite3_finalize(stmt)
			if rc != SQLITE_DONE do return {}, usage_error(conn, "could not recount storage usage")
		}
	}
	upsert := "INSERT INTO account_usage (user_id, resource, reconciled_at, used) VALUES (?1, ?2, ?3, ?4) ON CONFLICT (user_id, resource) DO UPDATE SET used = excluded.used, reconciled_at = excluded.reconciled_at;"
	for user_id in users {
		total := totals[user_id]
		stored, found, read_ok := usage_query_i64(conn, "SELECT used FROM account_usage WHERE user_id = ?1 AND resource = ?2;", {user_id, resource})
		if !read_ok do return {}, usage_error(conn, "could not read storage usage")
		if !found {
			out.backfilled += 1
		} else if stored != total {
			out.drifted += 1
			out.drift_bytes += abs(stored - total)
		}
		if !usage_write(conn, upsert, {user_id, resource, now}, {total}) do return {}, usage_error(conn, "could not correct storage usage")
		out.total_bytes += total
		out.max_bytes = max(out.max_bytes, total)
	}
	if !exec(conn, "RELEASE usage_reconcile;") do return {}, usage_error(conn, "could not finish usage reconcile")
	done = true
	out.users = len(users)
	out.done = len(users) < max(limit, 1)
	if len(users) > 0 do out.last_user_id = users[len(users) - 1]
	return out, {}
}

// content_save_artifact_counted_sqlite saves an artifact after check approves
// the owner's storage.artifacts total with it. The total is read (and counted
// once if missing) and the row written under one hold of the database lock, so
// two concurrent uploads cannot both pass when only one fits. The trigger on
// artifacts then changes the total in the same statement as the row.
// A write that does not grow the artifact (same or smaller size) is never
// refused: an owner over quota after a downgrade can still shrink and delete.
content_save_artifact_counted_sqlite :: proc(ctx: rawptr, a: domain.Artifact, check: iface.Storage_Check) -> (domain.Artifact, bool, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	conn := (^Content_Repo_SQLite)(ctx).conn
	owner := string(a.owner_user_id)
	used, used_err := usage_ensure(conn, owner, iface.USAGE_STORAGE_ARTIFACTS)
	if used_err.code != .None do return {}, false, used_err
	old, _, old_ok := usage_query_i64(conn, "SELECT size_bytes FROM artifacts WHERE artifact_id = ?1 AND owner_user_id = ?2;", {a.artifact_id, owner})
	if !old_ok do return {}, false, usage_error(conn, "could not read artifact size")
	if i64(a.size_bytes) > old && check.check != nil {
		if refused := check.check(check.ctx, owner, used - int(old) + a.size_bytes); refused.code != .None do return {}, false, refused
	}
	return content_save_artifact_sqlite(ctx, a)
}
