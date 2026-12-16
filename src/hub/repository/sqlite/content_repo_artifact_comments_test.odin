package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Artifact comment threads (REQ-ART-C1): schema, all-or-nothing writes,
// owner isolation, status transitions, deletes and cascade.

@(private = "file")
ac_open :: proc(t: ^testing.T) -> (Conn, bool) {
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return conn, false
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) {
		close(&conn)
		return conn, false
	}
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', 't', 't');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', 't', 't');`))
	return conn, true
}

@(private = "file")
ac_artifact :: proc(t: ^testing.T, repo: ^iface.Content_Repository, id, owner: string) {
	a := domain.Artifact{artifact_id = id, owner_user_id = domain.User_ID(owner), kind = "file", name = id,
		content_type = "text/markdown", mime = "text/markdown", size_bytes = 2, content = "v1",
		created_at = "2026-12-16T00:00:00Z", updated_at = "2026-12-16T00:00:00Z", current_version = 1, version_count = 1}
	_, saved, err := iface.content_save_artifact(repo, a)
	testing.expect(t, saved, err.message)
}

@(private = "file")
ac_thread :: proc(tid, cid, artifact, owner: string, version: int, mentions: []domain.Artifact_Mention = nil) -> domain.Artifact_Comment_Thread {
	comments := make([]domain.Artifact_Comment, 1, context.temp_allocator)
	comments[0] = {comment_id = cid, thread_id = tid, artifact_id = artifact, owner_user_id = domain.User_ID(owner), artifact_version = version,
		body = "vault:v2:sealed-body", author_kind = "user", author_id = owner, mentions = mentions,
		created_at = "2026-12-16T01:00:00Z", updated_at = "2026-12-16T01:00:00Z"}
	return {thread_id = tid, artifact_id = artifact, owner_user_id = domain.User_ID(owner), artifact_version = version,
		status = "open", anchor_kind = "image_bbox", anchor_json = `{"bbox":{"x":0.1,"y":0.2,"w":0.3,"h":0.4}}`,
		created_by_kind = "user", created_by_id = owner, created_at = "2026-12-16T01:00:00Z", updated_at = "2026-12-16T01:00:00Z", comments = comments}
}

@(private = "file")
ac_count :: proc(conn: ^Conn, table: string) -> i64 {
	stmt: sqlite3_stmt
	q := strings.concatenate({"SELECT COUNT(*) FROM ", table, ";"}, context.temp_allocator)
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(q, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return -999
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return sqlite3_column_int64(stmt, 0)
}

@(test)
test_artifact_comment_threads_crud_and_isolation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := ac_open(t)
	if !ok do return
	defer close(&conn)
	testing.expect(t, migration_applied(&conn, "artifacts_002_annotations.sql"))
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	ac_artifact(t, &repo, "art_a", "alice")
	ac_artifact(t, &repo, "art_b", "bob")
	// v2 so version bounds can be exercised.
	_, _, v_err := iface.content_save_artifact_version(&repo, {artifact_id = "art_a", owner_user_id = "alice", base_version = 1, content = "v2", created_at = "2026-12-16T00:30:00Z"}, {})
	testing.expect_value(t, v_err.code, domain.Error_Code.None)

	mentions := []domain.Artifact_Mention{{kind = "agent", id = "agt_x"}, {kind = "instance", id = "inst_y"}}
	threads := []domain.Artifact_Comment_Thread{ac_thread("ath_1", "acmt_1", "art_a", "alice", 1, mentions), ac_thread("ath_2", "acmt_2", "art_a", "alice", 2)}
	testing.expect_value(t, iface.content_save_artifact_comments(&repo, "art_a", "alice", threads, nil).code, domain.Error_Code.None)

	// Reply on ath_1 bumps updated_at and lists in insertion order.
	reply := []domain.Artifact_Comment{{comment_id = "acmt_3", thread_id = "ath_1", artifact_id = "art_a", owner_user_id = "alice", artifact_version = 2,
		body = "vault:v2:reply", author_kind = "agent", author_id = "agt_x", author_instance_id = "inst_y", created_at = "2026-12-16T02:00:00Z", updated_at = "2026-12-16T02:00:00Z"}}
	testing.expect_value(t, iface.content_save_artifact_comments(&repo, "art_a", "alice", nil, reply).code, domain.Error_Code.None)

	rows, err := iface.content_list_artifact_threads(&repo, "art_a", "alice", {})
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	if !testing.expect_value(t, len(rows), 2) do return
	testing.expect_value(t, rows[0].thread_id, "ath_1")
	testing.expect_value(t, rows[0].anchor_kind, "image_bbox")
	testing.expect_value(t, rows[0].updated_at, "2026-12-16T02:00:00Z")
	if testing.expect_value(t, len(rows[0].comments), 2) {
		testing.expect_value(t, rows[0].comments[0].comment_id, "acmt_1")
		testing.expect_value(t, rows[0].comments[0].body, "vault:v2:sealed-body")
		testing.expect_value(t, len(rows[0].comments[0].mentions), 2)
		testing.expect_value(t, rows[0].comments[1].comment_id, "acmt_3")
		testing.expect_value(t, rows[0].comments[1].author_instance_id, "inst_y")
		testing.expect_value(t, len(rows[0].comments[1].mentions), 0)
	}
	testing.expect_value(t, len(rows[1].comments), 1)

	// Filters: version and status.
	v1, _ := iface.content_list_artifact_threads(&repo, "art_a", "alice", {version = 2})
	testing.expect_value(t, len(v1), 1)

	// Cross-owner isolation: bob sees nothing of alice's artifact and cannot write to it.
	_, foreign_err := iface.content_list_artifact_threads(&repo, "art_a", "bob", {})
	testing.expect_value(t, foreign_err.code, domain.Error_Code.Not_Found)
	_, foreign_get := iface.content_get_artifact_thread(&repo, "art_a", "ath_1", "bob")
	testing.expect_value(t, foreign_get.code, domain.Error_Code.Not_Found)
	steal := []domain.Artifact_Comment{{comment_id = "acmt_x", thread_id = "ath_1", artifact_id = "art_b", owner_user_id = "bob", artifact_version = 1, body = "x", created_at = "t", updated_at = "t"}}
	testing.expect_value(t, iface.content_save_artifact_comments(&repo, "art_b", "bob", nil, steal).code, domain.Error_Code.Not_Found)
	testing.expect_value(t, iface.content_set_artifact_thread_status(&repo, {thread_id = "ath_1", artifact_id = "art_a", owner_user_id = "bob", status = "resolved", at = "t"}).code, domain.Error_Code.Not_Found)
	_, del_foreign := iface.content_delete_artifact_comment(&repo, "art_a", "ath_1", "acmt_1", "bob")
	testing.expect_value(t, del_foreign.code, domain.Error_Code.Not_Found)

	// All or nothing: a batch with one bad version stores nothing.
	before := ac_count(&conn, "artifact_comment_threads")
	bad := []domain.Artifact_Comment_Thread{ac_thread("ath_3", "acmt_4", "art_a", "alice", 1), ac_thread("ath_4", "acmt_5", "art_a", "alice", 9)}
	testing.expect_value(t, iface.content_save_artifact_comments(&repo, "art_a", "alice", bad, nil).code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, ac_count(&conn, "artifact_comment_threads"), before)
	testing.expect_value(t, ac_count(&conn, "artifact_comments"), 3)

	// Resolve defaults resolved_in_version to the current version; reopen clears it.
	testing.expect_value(t, iface.content_set_artifact_thread_status(&repo, {thread_id = "ath_1", artifact_id = "art_a", owner_user_id = "alice", status = "resolved", resolved_by = "alice", at = "2026-12-16T03:00:00Z"}).code, domain.Error_Code.None)
	th, get_err := iface.content_get_artifact_thread(&repo, "art_a", "ath_1", "alice")
	testing.expect_value(t, get_err.code, domain.Error_Code.None)
	testing.expect_value(t, th.status, "resolved")
	testing.expect_value(t, th.resolved_in_version, 2)
	testing.expect_value(t, th.resolved_by, "alice")
	open_rows, _ := iface.content_list_artifact_threads(&repo, "art_a", "alice", {status = "open"})
	testing.expect_value(t, len(open_rows), 1)
	testing.expect_value(t, iface.content_set_artifact_thread_status(&repo, {thread_id = "ath_1", artifact_id = "art_a", owner_user_id = "alice", status = "resolved", resolved_in_version = 7, at = "t"}).code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, iface.content_set_artifact_thread_status(&repo, {thread_id = "ath_1", artifact_id = "art_a", owner_user_id = "alice", status = "open", at = "2026-12-16T04:00:00Z"}).code, domain.Error_Code.None)
	th2, _ := iface.content_get_artifact_thread(&repo, "art_a", "ath_1", "alice")
	testing.expect_value(t, th2.status, "open")
	testing.expect_value(t, th2.resolved_in_version, 0)

	// Deleting a reply keeps the thread; deleting its last comment removes it (mentions cascade).
	gone, d_err := iface.content_delete_artifact_comment(&repo, "art_a", "ath_1", "acmt_3", "alice")
	testing.expect(t, d_err.code == .None && !gone)
	gone, d_err = iface.content_delete_artifact_comment(&repo, "art_a", "ath_1", "acmt_1", "alice")
	testing.expect(t, d_err.code == .None && gone)
	testing.expect_value(t, ac_count(&conn, "artifact_comment_mentions"), 0)
	_, missing := iface.content_get_artifact_thread(&repo, "art_a", "ath_1", "alice")
	testing.expect_value(t, missing.code, domain.Error_Code.Not_Found)

	// Soft-deleted artifact hides its threads; a hard delete removes them.
	testing.expect(t, exec(&conn, "DELETE FROM artifacts WHERE artifact_id = 'art_a';"))
	testing.expect_value(t, ac_count(&conn, "artifact_comment_threads"), 0)
	testing.expect_value(t, ac_count(&conn, "artifact_comments"), 0)
}

@(test)
test_artifact_comment_migration_indexes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := ac_open(t)
	if !ok do return
	defer close(&conn)
	for name in ([]string{"artifact_comment_threads", "artifact_comments", "artifact_comment_mentions",
		"artifact_comment_threads_artifact_status_version", "artifact_comment_mentions_target", "artifact_comment_threads_artifact_gone"}) {
		testing.expect(t, sqlite_object_exists(&conn, name), name)
	}
	// Re-running is a no-op (ledger) and the crash-repair probe recognises the schema.
	again, err := run_migrations(&conn)
	testing.expect(t, again, err.message)
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version = 'artifacts_002_annotations.sql';"))
	again, err = run_migrations(&conn)
	testing.expect(t, again, err.message)
	testing.expect(t, migration_applied(&conn, "artifacts_002_annotations.sql"))
}
