package sqlite

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import jsonx "odin_test:lib/jsonx"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Artifact versions (REQ-ART-V1..V6): backfill, optimistic concurrency,
// rollback-as-new-version, content-addressed history and exact storage totals.

@(private = "file")
av_open :: proc(t: ^testing.T, tag: string) -> (Conn, string, bool) {
	conn, path, opened := tmpl_open_file_prod(t, tag)
	if !opened do return conn, path, false
	migrated, migration_err := run_migrations(&conn, "/nonexistent/artifact-versions")
	if !testing.expect(t, migrated && migration_err.code == .None, migration_err.message) {
		close(&conn)
		return conn, path, false
	}
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', 't', 't');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', 't', 't');`))
	return conn, path, true
}

@(private = "file")
av_i64 :: proc(conn: ^Conn, query: string, args: ..string) -> i64 {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return -999
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return sqlite3_column_int64(stmt, 0)
}

@(private = "file")
av_used :: proc(conn: ^Conn, owner: string) -> i64 {
	return av_i64(conn, "SELECT used FROM account_usage WHERE user_id = ?1 AND resource = 'storage.artifacts';", owner)
}

@(private = "file")
av_recount :: proc(conn: ^Conn, owner: string) -> i64 {
	sum, _ := usage_sum_sql(iface.USAGE_STORAGE_ARTIFACTS)
	return av_i64(conn, sum, owner)
}

@(private = "file")
av_artifact :: proc(id, owner, content: string) -> domain.Artifact {
	return domain.Artifact{artifact_id = id, owner_user_id = domain.User_ID(owner), kind = "file", name = id,
		content_type = "text/markdown", mime = "text/markdown", size_bytes = len(content), content = content,
		agent_id = "agt_w", agent_instance_id = "inst_w", created_at = "2026-12-16T00:00:00Z", updated_at = "2026-12-16T00:00:00Z"}
}

@(private = "file")
av_write :: proc(id, owner: string, base: int, content: string, rollback_of := 0) -> domain.Artifact_Version_Write {
	return domain.Artifact_Version_Write{artifact_id = id, owner_user_id = domain.User_ID(owner), base_version = base,
		rollback_of = rollback_of, content = content, change_summary = "vault:v2:sealed-summary", author_kind = "agent",
		author_id = "agt_w", author_instance_id = "inst_w", created_at = "2026-12-16T01:00:00Z"}
}

@(private = "file")
av_content :: proc(repo: ^iface.Content_Repository, id, owner: string, version: int) -> string {
	v, err := iface.content_get_artifact_version(repo, id, domain.User_ID(owner), version, true)
	if err.code != .None do return fmt.tprintf("<error %v: %s>", err.code, err.message)
	return v.content
}

// Existing artifacts become version 1, byte for byte, with no change to the
// storage total; the migration is idempotent and repairs a missing ledger row.
@(test)
test_artifact_versions_backfill_existing_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "artifact_versions_backfill")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)
	name :: "artifacts_001_versions.sql"
	ok, err := run_migrations(&conn, "/nonexistent/artifact-versions", stop_before = name)
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, !sqlite_object_exists(&conn, "artifact_versions"))
	binary := "\x00\x01\xffbinary\x00payload"
	stmt: sqlite3_stmt
	q := "INSERT INTO artifacts (artifact_id, owner_user_id, kind, name, content_type, size_bytes, content, agent_id, agent_instance_id, mime, sha256, created_at, updated_at) VALUES (?1, 'alice', 'file', ?1, ?2, ?3, ?4, ?5, ?6, ?2, 'abc', '2026-01-01T00:00:00Z', '2026-01-02T00:00:00Z');"
	for row in ([?][4]string{{"art_text", "text/plain", "hello", "agt_a"}, {"art_bin", "application/octet-stream", binary, ""}}) {
		if !testing.expect(t, sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) == SQLITE_OK) do return
		bind_text(stmt, 1, row[0]); bind_text(stmt, 2, row[1]); sqlite3_bind_int64(stmt, 3, i64(len(row[2]))); bind_text(stmt, 4, row[2])
		bind_text(stmt, 5, row[3]); bind_text(stmt, 6, "inst_a" if row[3] != "" else "")
		testing.expect_value(t, sqlite3_step(stmt), SQLITE_DONE)
		sqlite3_finalize(stmt)
	}
	testing.expect(t, exec(&conn, "INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', 't', 't'); INSERT INTO account_usage (user_id, resource, used) SELECT 'alice', 'storage.artifacts', SUM(size_bytes) FROM artifacts;"))
	before := av_used(&conn, "alice")

	ok, err = run_migrations(&conn, "/nonexistent/artifact-versions")
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, migration_applied(&conn, name))
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_versions;"), 2)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 0)
	for id in ([?]string{"art_text", "art_bin"}) {
		a, found, _ := iface.content_get_artifact(&repo, id)
		testing.expect(t, found)
		testing.expect_value(t, a.current_version, 1)
		testing.expect_value(t, a.version_count, 1)
		versions, list_err := iface.content_list_artifact_versions(&repo, id, "alice", 0, 10)
		if !testing.expect_value(t, list_err.code, domain.Error_Code.None) || !testing.expect_value(t, len(versions), 1) do continue
		v := versions[0]
		testing.expect_value(t, v.version_no, 1)
		testing.expect_value(t, v.size_bytes, a.size_bytes)
		testing.expect_value(t, v.sha256, "abc")
		testing.expect_value(t, v.content_type, a.content_type)
		testing.expect_value(t, v.created_at, "2026-01-01T00:00:00Z")
		testing.expect_value(t, v.content, "") // listing never carries payloads
		testing.expect_value(t, av_content(&repo, id, "alice", 1), a.content)
		testing.expect_value(t, av_content(&repo, id, "alice", 0), a.content)
	}
	text, _ := iface.content_get_artifact_version(&repo, "art_text", "alice", 1, false)
	testing.expect_value(t, text.author_kind, "agent")
	testing.expect_value(t, text.author_id, "agt_a")
	testing.expect_value(t, text.author_instance_id, "inst_a")
	bin, _ := iface.content_get_artifact_version(&repo, "art_bin", "alice", 1, false)
	testing.expect_value(t, bin.author_kind, "user")
	testing.expect_value(t, bin.author_id, "alice")
	testing.expect_value(t, av_content(&repo, "art_bin", "alice", 1), binary)
	// No storage drift from the migration.
	testing.expect_value(t, av_used(&conn, "alice"), before)
	testing.expect_value(t, av_recount(&conn, "alice"), before)
	// Crash repair: the schema committed but the ledger row is missing.
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version = 'artifacts_001_versions.sql';"))
	testing.expect(t, !migration_applied(&conn, name))
	ok, err = run_migrations(&conn, "/nonexistent/artifact-versions")
	testing.expect(t, ok, err.message)
	testing.expect(t, migration_applied(&conn, name))
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_versions;"), 2)
}

// Upload, stale base_version, versioned reads, rollback as a new head and the
// storage total (content-addressed history) across all of them.
@(test)
test_artifact_versions_update_conflict_rollback :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := av_open(t, "artifact_versions_flow")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	v1 := "# Title\nfirst draft\n"
	roomy := Usage_Test_Cap{max = 1 << 30}
	_, saved, _ := iface.content_save_artifact_counted(&repo, av_artifact("art_doc", "alice", v1), {ctx = &roomy, check = av_cap_check})
	if !testing.expect(t, saved) do return
	testing.expect_value(t, av_used(&conn, "alice"), i64(len(v1)))

	v2 := "# Title\nsecond draft, longer\n"
	head, ver, err := iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 1, v2), {})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	testing.expect_value(t, head.current_version, 2)
	testing.expect_value(t, head.version_count, 2)
	testing.expect_value(t, head.size_bytes, len(v2))
	testing.expect_value(t, head.content_type, "text/markdown") // inherited when the upload names no type
	testing.expect_value(t, ver.version_no, 2)
	testing.expect_value(t, ver.change_summary, "vault:v2:sealed-summary")
	testing.expect_value(t, ver.author_instance_id, "inst_w")
	// Stale base_version: 409 version_conflict with the current version.
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 1, "lost update"), {})
	testing.expect_value(t, err.code, domain.Error_Code.Version_Conflict)
	testing.expect_value(t, domain.error_code_string(err.code), "version_conflict")
	testing.expectf(t, jsonx.extract_int(err.details_json, "current_version", -1) == 2, "details %q message %q", err.details_json, err.message)
	// Reads: exact bytes per version; 0 is the head; the head row is unchanged
	// for legacy readers.
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 1), v1)
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 2), v2)
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 0), v2)
	a, _, _ := iface.content_get_artifact(&repo, "art_doc")
	testing.expect_value(t, a.content, v2)
	_, err = iface.content_get_artifact_version(&repo, "art_doc", "alice", 9, true)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, err = iface.content_get_artifact_version(&repo, "art_doc", "bob", 1, true)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	// History: v1 lives once in artifact_blobs, charged once.
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_used(&conn, "alice"), i64(len(v1) + len(v2)))
	testing.expect_value(t, av_recount(&conn, "alice"), av_used(&conn, "alice"))

	// Rollback to v1: a new head v3 with v1's bytes; history is kept.
	head, ver, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 2, "", rollback_of = 1), {})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	testing.expect_value(t, head.current_version, 3)
	testing.expect_value(t, ver.rollback_of, 1)
	testing.expect_value(t, ver.size_bytes, len(v1))
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 3), v1)
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 2), v2)
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 1), v1)
	versions, _ := iface.content_list_artifact_versions(&repo, "art_doc", "alice", 0, 10)
	if testing.expect_value(t, len(versions), 3) {
		testing.expect_value(t, versions[0].version_no, 3)
		testing.expect_value(t, versions[2].version_no, 1)
	}
	// v1's bytes are now the head: its blob was released, v2's was stored.
	// Nothing is stored or charged twice.
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_used(&conn, "alice"), i64(len(v1) + len(v2)))
	testing.expect_value(t, av_recount(&conn, "alice"), av_used(&conn, "alice"))
	// Rollback to a version that does not exist, or a stale base, fails cleanly.
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 3, "", rollback_of = 7), {})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 2, "", rollback_of = 1), {})
	testing.expect_value(t, err.code, domain.Error_Code.Version_Conflict)
	testing.expect_value(t, av_i64(&conn, "SELECT current_version FROM artifacts WHERE artifact_id = 'art_doc';"), 3)
	// Paging: newest first, before_version cursor.
	page, _ := iface.content_list_artifact_versions(&repo, "art_doc", "alice", 3, 1)
	if testing.expect_value(t, len(page), 2) do testing.expect_value(t, page[0].version_no, 2) // limit+1 rows: has_more
	// A metadata PATCH (upsert of the same row) keeps the version state.
	a, _, _ = iface.content_get_artifact(&repo, "art_doc")
	a.name = "renamed"
	_, saved, _ = iface.content_save_artifact(&repo, a)
	testing.expect(t, saved)
	testing.expect_value(t, av_content(&repo, "art_doc", "alice", 1), v1)
	testing.expect_value(t, av_i64(&conn, "SELECT current_version FROM artifacts WHERE artifact_id = 'art_doc';"), 3)
	// Other owners and soft-deleted artifacts are invisible.
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "bob", 3, "x"), {})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	testing.expect(t, exec(&conn, "UPDATE artifacts SET deleted_at = 't' WHERE artifact_id = 'art_doc';"))
	_, err = iface.content_list_artifact_versions(&repo, "art_doc", "alice", 0, 10)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_doc", "alice", 3, "x"), {})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
}

// Identical payloads are stored once per owner across artifacts, and a hard
// delete releases history no other version needs; totals stay exact.
@(test)
test_artifact_versions_dedupe_and_delete :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := av_open(t, "artifact_versions_dedupe")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	shared := strings.repeat("s", 100, context.temp_allocator)
	for id in ([?]string{"art_a", "art_b"}) {
		_, saved, _ := iface.content_save_artifact_counted(&repo, av_artifact(id, "alice", shared), {})
		testing.expect(t, saved)
		_, _, err := iface.content_save_artifact_version(&repo, av_write(id, "alice", 1, fmt.tprintf("new %s", id)), {})
		testing.expect_value(t, err.code, domain.Error_Code.None)
	}
	// Both v1s are the same 100 bytes: one blob.
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_used(&conn, "alice"), i64(100 + 2 * len("new art_a")))
	testing.expect_value(t, av_recount(&conn, "alice"), av_used(&conn, "alice"))
	// An identical re-upload of the head stores nothing new.
	_, _, err := iface.content_save_artifact_version(&repo, av_write("art_a", "alice", 2, "new art_a"), {})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_content(&repo, "art_a", "alice", 2), "new art_a")
	testing.expect_value(t, av_content(&repo, "art_a", "alice", 3), "new art_a")
	// Deleting art_a keeps the blob art_b's v1 still needs.
	deleted, _ := iface.content_delete_artifact(&repo, "art_a", "alice")
	testing.expect(t, deleted)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_versions WHERE artifact_id = 'art_a';"), 0)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_content(&repo, "art_b", "alice", 1), shared)
	testing.expect_value(t, av_recount(&conn, "alice"), av_used(&conn, "alice"))
	// Deleting art_b releases it: the owner stores nothing.
	deleted, _ = iface.content_delete_artifact(&repo, "art_b", "alice")
	testing.expect(t, deleted)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 0)
	testing.expect_value(t, av_used(&conn, "alice"), 0)
	testing.expect_value(t, av_recount(&conn, "alice"), 0)
}

// storage.artifacts is checked against the exact total after the write: a
// growing version over the cap is refused and leaves nothing behind; a
// rollback or re-upload that adds no bytes is never refused; reconcile finds
// no drift.
@(test)
test_artifact_versions_storage_quota_and_reconcile :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := av_open(t, "artifact_versions_quota")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	cap := Usage_Test_Cap{max = 300}
	check := iface.Storage_Check{ctx = &cap, check = av_cap_check}
	_, saved, _ := iface.content_save_artifact_counted(&repo, av_artifact("art_q", "alice", strings.repeat("a", 100, context.temp_allocator)), check)
	testing.expect(t, saved)
	_, _, err := iface.content_save_artifact_version(&repo, av_write("art_q", "alice", 1, strings.repeat("b", 150, context.temp_allocator)), check)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, av_used(&conn, "alice"), 250)
	// 250 - 150 + 120 (new head) + 150 (v2 history) = 370 > 300: refused, unchanged.
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_q", "alice", 2, strings.repeat("c", 120, context.temp_allocator)), check)
	testing.expect_value(t, err.code, domain.Error_Code.Plan_Limit_Reached)
	testing.expect_value(t, av_used(&conn, "alice"), 250)
	testing.expect_value(t, av_i64(&conn, "SELECT current_version FROM artifacts WHERE artifact_id = 'art_q';"), 2)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_versions WHERE artifact_id = 'art_q';"), 2)
	testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_blobs;"), 1)
	testing.expect_value(t, av_content(&repo, "art_q", "alice", 0), strings.repeat("b", 150, context.temp_allocator))
	// Over quota after a downgrade: rollback to v1 adds no bytes (v1's blob
	// becomes the head, v2's bytes become the blob): allowed without a check.
	cap.max = 10
	calls := sync.atomic_load(&cap.calls)
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_q", "alice", 2, "", rollback_of = 1), check)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, sync.atomic_load(&cap.calls), calls)
	testing.expect_value(t, av_used(&conn, "alice"), 250)
	// A smaller upload still grows the total when the outgoing head must be
	// kept as history (-96 head, +100 history), so it is checked.
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_q", "alice", 3, "tiny"), check)
	testing.expect_value(t, err.code, domain.Error_Code.Plan_Limit_Reached)
	cap.max = 1000
	_, _, err = iface.content_save_artifact_version(&repo, av_write("art_q", "alice", 3, "tiny"), check)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	// Reconcile: zero drift with history blobs counted.
	uimpl: Usage_Repo_SQLite
	urepo := new_usage_repository(&uimpl, &conn)
	out, rerr := iface.usage_reconcile_batch(&urepo, iface.USAGE_STORAGE_ARTIFACTS, "", 200, "2026-12-16T02:00:00Z")
	testing.expect_value(t, rerr.code, domain.Error_Code.None)
	testing.expect_value(t, out.drifted, 0)
	testing.expect_value(t, av_used(&conn, "alice"), i64(4 + 100 + 150))
	// Injected drift on the history table is found and repaired.
	testing.expect(t, exec(&conn, "UPDATE account_usage SET used = used - 150 WHERE user_id = 'alice' AND resource = 'storage.artifacts';"))
	out, _ = iface.usage_reconcile_batch(&urepo, iface.USAGE_STORAGE_ARTIFACTS, "", 200, "2026-12-16T03:00:00Z")
	testing.expect_value(t, out.drifted, 1)
	testing.expect_value(t, out.drift_bytes, 150)
	testing.expect_value(t, av_used(&conn, "alice"), i64(254))
}

@(private = "file")
av_cap_check :: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error {
	c := (^Usage_Test_Cap)(ctx)
	sync.atomic_add(&c.calls, 1)
	if after > c.max do return domain.domain_error(.Plan_Limit_Reached, fmt.tprintf("storage.artifacts: %d allowed, %d after", c.max, after))
	return {}
}

AV_Race :: struct {
	repo:  ^iface.Content_Repository,
	start: ^sync.Barrier,
	body:  string,
	err:   domain.Domain_Error,
}

@(private = "file")
av_race_write :: proc(data: rawptr) {
	r := (^AV_Race)(data)
	context.allocator = context.temp_allocator
	sync.barrier_wait(r.start)
	_, _, r.err = iface.content_save_artifact_version(r.repo, av_write("art_race", "alice", 1, r.body), {})
}

// Two writers on the same base_version: exactly one wins, the other gets 409
// version_conflict naming the winner's version.
@(test)
test_artifact_versions_concurrent_base_conflict :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := av_open(t, "artifact_versions_race")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	for round in 0 ..< 5 {
		testing.expect(t, exec(&conn, "DELETE FROM artifacts WHERE artifact_id = 'art_race';"))
		_, saved, _ := iface.content_save_artifact_counted(&repo, av_artifact("art_race", "alice", "base"), {})
		testing.expect(t, saved)
		start: sync.Barrier
		sync.barrier_init(&start, 3)
		left := AV_Race{repo = &repo, start = &start, body = fmt.tprintf("left %d", round)}
		right := AV_Race{repo = &repo, start = &start, body = fmt.tprintf("right %d", round)}
		a := thread.create_and_start_with_data(&left, av_race_write)
		b := thread.create_and_start_with_data(&right, av_race_write)
		sync.barrier_wait(&start)
		thread.join(a); thread.join(b)
		thread.destroy(a); thread.destroy(b)
		testing.expect(t, (left.err.code == .None) != (right.err.code == .None), "exactly one writer wins")
		loser := right.err if left.err.code == .None else left.err
		testing.expect_value(t, loser.code, domain.Error_Code.Version_Conflict)
		testing.expect_value(t, jsonx.extract_int(loser.details_json, "current_version", -1), 2)
		testing.expect_value(t, av_i64(&conn, "SELECT count(*) FROM artifact_versions WHERE artifact_id = 'art_race';"), 2)
		testing.expect_value(t, av_recount(&conn, "alice"), av_used(&conn, "alice"))
	}
}
