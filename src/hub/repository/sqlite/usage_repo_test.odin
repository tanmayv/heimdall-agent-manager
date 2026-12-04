package sqlite

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Budgets Q6 (design Q0 section 8.5): account_usage totals kept by triggers,
// counted artifact saves, reconcile and backfill.

@(private = "file")
usage_open :: proc(t: ^testing.T, tag: string) -> (Conn, string, bool) {
	conn, path, opened := tmpl_open_file_prod(t, tag)
	if !opened do return conn, path, false
	migrated, migration_err := run_migrations(&conn, "/nonexistent/usage-migrations")
	if !testing.expect(t, migrated && migration_err.code == .None, migration_err.message) {
		close(&conn)
		return conn, path, false
	}
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', '2026-12-03T00:00:00Z', '2026-12-03T00:00:00Z');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', '2026-12-03T00:00:00Z', '2026-12-03T00:00:00Z');
		INSERT INTO users VALUES ('carol', 'carol', 'Carol', '', 'active', '2026-12-03T00:00:00Z', '2026-12-03T00:00:00Z');`))
	return conn, path, true
}

// usage_stored reads the trigger-kept total; -1 when there is no row.
@(private = "file")
usage_stored :: proc(conn: ^Conn, user_id, resource: string) -> i64 {
	v, found, ok := usage_test_i64(conn, "SELECT used FROM account_usage WHERE user_id = ?1 AND resource = ?2;", {user_id, resource})
	if !ok || !found do return -1
	return v
}

@(private = "file")
usage_recount :: proc(conn: ^Conn, user_id, resource: string) -> i64 {
	sum, _ := usage_sum_sql(resource)
	v, _, _ := usage_test_i64(conn, sum, {user_id})
	return v
}

@(private = "file")
usage_test_i64 :: proc(conn: ^Conn, query: string, args: []string) -> (i64, bool, bool) {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return 0, false, false
	defer sqlite3_finalize(stmt)
	for arg, i in args do bind_text(stmt, i + 1, arg)
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return sqlite3_column_int64(stmt, 0), true, true
	case SQLITE_DONE: return 0, false, true
	}
	return 0, false, false
}

@(private = "file")
usage_artifact :: proc(id, owner: string, size: int) -> domain.Artifact {
	return domain.Artifact{artifact_id = id, owner_user_id = domain.User_ID(owner), kind = "file", name = id,
		size_bytes = size, content = strings.repeat("x", size, context.temp_allocator),
		created_at = "2026-12-03T00:00:00Z", updated_at = "2026-12-03T00:00:00Z"}
}

// A check with a fixed cap per owner, as storage.artifacts in enforce mode.
Usage_Test_Cap :: struct {
	max:   int,
	calls: int, // atomic
}

@(private = "file")
usage_cap_check :: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error {
	c := (^Usage_Test_Cap)(ctx)
	sync.atomic_add(&c.calls, 1)
	if after > c.max do return domain.domain_error(.Plan_Limit_Reached, fmt.tprintf("storage.artifacts: %d allowed, %d after", c.max, after))
	return {}
}

// Totals are exact after create, replace (upsert, bigger and smaller) and
// delete; the first counted save backfills artifacts stored before counting.
@(test)
test_account_usage_artifact_totals_exact :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := usage_open(t, "usage_artifacts")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	cap := Usage_Test_Cap{max = 1000}
	check := iface.Storage_Check{ctx = &cap, check = usage_cap_check}

	// Stored before any total existed: not counted until the first counted save.
	_, saved, _ := iface.content_save_artifact(&repo, usage_artifact("art_old", "alice", 30))
	testing.expect(t, saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), -1)

	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_a", "alice", 100), check)
	testing.expect(t, saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 130) // backfill 30 + 100
	// Replace with a larger and then a smaller body (the save is an upsert).
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_a", "alice", 250), check)
	testing.expect(t, saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 280)
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_a", "alice", 40), check)
	testing.expect(t, saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 70)
	// Delete subtracts.
	deleted, _ := iface.content_delete_artifact(&repo, "art_old", "alice")
	testing.expect(t, deleted)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 40)
	testing.expect_value(t, usage_recount(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 40)

	// At the cap: a new artifact is refused with the check's error and nothing
	// is stored; delete then create succeeds.
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_b", "alice", 960), check)
	testing.expect(t, saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 1000)
	err: domain.Domain_Error
	_, saved, err = iface.content_save_artifact_counted(&repo, usage_artifact("art_c", "alice", 1), check)
	testing.expect(t, !saved)
	testing.expect_value(t, err.code, domain.Error_Code.Plan_Limit_Reached)
	_, found, _ := usage_test_i64(&conn, "SELECT 1 FROM artifacts WHERE artifact_id = 'art_c';", nil)
	testing.expect(t, !found, "a refused artifact is not stored")
	deleted, _ = iface.content_delete_artifact(&repo, "art_a", "alice")
	testing.expect(t, deleted)
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_c", "alice", 1), check)
	testing.expect(t, saved, "delete then create succeeds")

	// Over quota after a downgrade: data stays, a shrink or same-size save is
	// allowed, a new artifact is refused.
	cap.max = 500
	calls := sync.atomic_load(&cap.calls)
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_b", "alice", 900), check)
	testing.expect(t, saved, "shrinking is never refused")
	testing.expect_value(t, sync.atomic_load(&cap.calls), calls) // no check for a write that does not grow
	_, saved, _ = iface.content_save_artifact_counted(&repo, usage_artifact("art_d", "alice", 1), check)
	testing.expect(t, !saved)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 901)
	testing.expect_value(t, usage_recount(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 901)
	// Bob is counted separately.
	testing.expect_value(t, usage_stored(&conn, "bob", iface.USAGE_STORAGE_ARTIFACTS), -1)
}

Usage_Race :: struct {
	repo:  ^iface.Content_Repository,
	check: iface.Storage_Check,
	start: ^sync.Barrier,
	id:    string,
	saved: bool,
	err:   domain.Domain_Error,
}

@(private = "file")
usage_race_save :: proc(data: rawptr) {
	r := (^Usage_Race)(data)
	context.allocator = context.temp_allocator
	sync.barrier_wait(r.start)
	_, r.saved, r.err = iface.content_save_artifact_counted(r.repo, usage_artifact(r.id, "bob", 600), r.check)
}

// Two concurrent uploads where only one fits: exactly one is stored.
@(test)
test_account_usage_concurrent_uploads_one_fits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := usage_open(t, "usage_race")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	cap := Usage_Test_Cap{max = 1000}
	check := iface.Storage_Check{ctx = &cap, check = usage_cap_check}
	for round in 0 ..< 5 {
		testing.expect(t, exec(&conn, "DELETE FROM artifacts; DELETE FROM account_usage;"))
		start: sync.Barrier
		sync.barrier_init(&start, 3)
		left := Usage_Race{repo = &repo, check = check, start = &start, id = fmt.tprintf("art_left_%d", round)}
		right := Usage_Race{repo = &repo, check = check, start = &start, id = fmt.tprintf("art_right_%d", round)}
		a := thread.create_and_start_with_data(&left, usage_race_save)
		b := thread.create_and_start_with_data(&right, usage_race_save)
		sync.barrier_wait(&start)
		thread.join(a); thread.join(b)
		thread.destroy(a); thread.destroy(b)
		testing.expect(t, left.saved != right.saved, "exactly one upload fits")
		loser := right.err if left.saved else left.err
		testing.expect_value(t, loser.code, domain.Error_Code.Plan_Limit_Reached)
		testing.expect_value(t, usage_stored(&conn, "bob", iface.USAGE_STORAGE_ARTIFACTS), 600)
		testing.expect_value(t, usage_recount(&conn, "bob", iface.USAGE_STORAGE_ARTIFACTS), 600)
	}
}

// Every counted table: insert, update and delete through plain SQL (any
// writer) keep the trigger total equal to the reconcile recount, so the
// triggers and USAGE_COUNTED_TABLES agree.
@(test)
test_account_usage_triggers_match_reconcile :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := usage_open(t, "usage_triggers")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	testing.expect(t, exec(&conn, `INSERT INTO account_usage (user_id, resource) VALUES ('carol', 'storage.artifacts'), ('carol', 'storage.content');`))
	T :: "'2026-12-03T00:00:00Z'"
	steps := [?]string{
		`INSERT INTO artifacts (artifact_id, owner_user_id, name, size_bytes, content, created_at, updated_at) VALUES ('art_1', 'carol', 'a', 5, 'hello', ` + T + `, ` + T + `);`,
		`UPDATE artifacts SET size_bytes = 9, content = 'hello wor' WHERE artifact_id = 'art_1';`,
		`INSERT INTO chat_conversations (conversation_id, owner_user_id, title, created_at, updated_at) VALUES ('conv_1', 'carol', 't', ` + T + `, ` + T + `);`,
		`INSERT INTO chat_messages (message_id, conversation_id, owner_user_id, body, metadata_json, created_at) VALUES ('msg_1', 'conv_1', 'carol', 'héllo', '{"a":1}', ` + T + `);`,
		`UPDATE chat_messages SET body = 'longer body', read_at = 'x' WHERE message_id = 'msg_1';`,
		`UPDATE chat_messages SET read_at = 'y' WHERE message_id = 'msg_1';`,
		`INSERT INTO task_comments (comment_id, task_id, chain_id, owner_user_id, body, created_at, updated_at) VALUES ('tc_1', 'task', 'chain', 'carol', 'a comment', ` + T + `, ` + T + `);`,
		`UPDATE task_comments SET body = 'edited' WHERE comment_id = 'tc_1';`,
		`INSERT INTO memories (memory_id, owner_user_id, status, title, body, evidence, description, created_at, updated_at) VALUES ('mem_1', 'carol', 'active', 'title', 'body', 'ev', 'desc', ` + T + `, ` + T + `);`,
		`UPDATE memories SET evidence = 'more evidence', status = 'archived' WHERE memory_id = 'mem_1';`,
		`INSERT INTO issues (issue_id, owner_user_id, title, description, created_at, updated_at) VALUES ('iss_1', 'carol', 'bug', 'it breaks', ` + T + `, ` + T + `);`,
		`INSERT INTO issue_comments (comment_id, issue_id, owner_user_id, author_id, body, created_at) VALUES ('ic_1', 'iss_1', 'carol', 'carol', 'me too', ` + T + `);`,
		`UPDATE issues SET description = '' WHERE issue_id = 'iss_1';`,
		`INSERT INTO templates (template_id, owner_user_id, name, description, persona, instructions, created_at, updated_at) VALUES ('tmpl_1', 'carol', 'n', 'd', 'p', 'instructions', ` + T + `, ` + T + `);`,
		`UPDATE templates SET persona = 'a persona' WHERE template_id = 'tmpl_1';`,
		`INSERT INTO channel_messages (message_id, binding_id, owner_user_id, bot_id, direction, body, created_at) VALUES ('cm_1', 'bind', 'carol', 'bot', 'inbound', 'channel text', ` + T + `);`,
		`UPDATE channel_messages SET body = '', body_purged = 1 WHERE message_id = 'cm_1';`,
		`INSERT INTO artifacts (artifact_id, owner_user_id, name, size_bytes, created_at, updated_at) VALUES ('art_1', 'carol', 'a', 3, ` + T + `, ` + T + `) ON CONFLICT (artifact_id) DO UPDATE SET size_bytes = excluded.size_bytes;`,
		`DELETE FROM issue_comments WHERE comment_id = 'ic_1';`,
		`DELETE FROM issues WHERE issue_id = 'iss_1';`,
		`DELETE FROM templates WHERE template_id = 'tmpl_1';`,
		`DELETE FROM memories WHERE memory_id = 'mem_1';`,
		`DELETE FROM task_comments WHERE comment_id = 'tc_1';`,
		`DELETE FROM chat_messages WHERE message_id = 'msg_1';`,
		`DELETE FROM channel_messages WHERE message_id = 'cm_1';`,
	}
	grew := false
	for step in steps {
		if !testing.expectf(t, exec(&conn, step), "step failed: %s", step) do continue
		for resource in ([?]string{iface.USAGE_STORAGE_ARTIFACTS, iface.USAGE_STORAGE_CONTENT}) {
			stored := usage_stored(&conn, "carol", resource)
			testing.expectf(t, stored == usage_recount(&conn, "carol", resource), "%s after %q: stored %d, recount %d", resource, step, stored, usage_recount(&conn, "carol", resource))
			if stored > 0 && resource == iface.USAGE_STORAGE_CONTENT do grew = true
		}
	}
	testing.expect(t, grew, "content was counted at some step")
	testing.expect_value(t, usage_stored(&conn, "carol", iface.USAGE_STORAGE_CONTENT), 0)
	testing.expect_value(t, usage_stored(&conn, "carol", iface.USAGE_STORAGE_ARTIFACTS), 3)
}

// The guard for "a counted table gains a writer that skips the total": every
// write to a counted table goes through its triggers, so a writer can only
// skip the total if (a) a table rebuild drops the triggers or (b) it uses
// REPLACE, whose implicit delete fires no delete trigger (recursive_triggers is
// off), counting the replaced row twice. This test fails on either.
@(test)
test_account_usage_every_counted_table_has_triggers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := usage_open(t, "usage_coverage")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	for c in USAGE_COUNTED_TABLES {
		for suffix in ([?]string{"ai", "ad", "au"}) {
			name := fmt.tprintf("account_usage_%s_%s", c.table, suffix)
			_, found, _ := usage_test_i64(&conn, "SELECT 1 FROM sqlite_master WHERE type = 'trigger' AND name = ?1 AND tbl_name = ?2;", {name, c.table})
			testing.expectf(t, found, "trigger %s is missing on %s: a migration that rebuilds a counted table must recreate its usage triggers", name, c.table)
		}
	}
	// No REPLACE into a counted table, in code or in migrations after budgets_002.
	files := 0
	usage_scan_dir(t, "src/hub", &files)
	testing.expectf(t, files > 100, "scanned %d source files from the repository root", files)
}

@(private = "file")
usage_scan_dir :: proc(t: ^testing.T, dir: string, files: ^int) {
	infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return
	for info in infos {
		full := strings.concatenate({dir, "/", info.name}, context.temp_allocator)
		if info.type == .Directory {
			usage_scan_dir(t, full, files)
			continue
		}
		if !strings.has_suffix(info.name, ".odin") && !strings.has_suffix(info.name, ".sql") do continue
		if strings.has_suffix(info.name, "_test.odin") do continue
		// Migrations ordered before budgets_002 ran before the triggers existed.
		if strings.has_suffix(info.name, ".sql") && !usage_migration_counted(info.name) do continue
		data, read_err := os.read_entire_file(full, context.temp_allocator)
		if read_err != nil do continue
		files^ += 1
		text := strings.to_lower(string(data), context.temp_allocator)
		for c in USAGE_COUNTED_TABLES {
			for form in ([?]string{"replace into %s ", "replace into %s(", "replace into \"%s\""}) {
				needle := fmt.tprintf(form, c.table)
				testing.expectf(t, !strings.contains(text, needle), "%s writes %s with REPLACE: its implicit delete skips the storage total; use ON CONFLICT DO UPDATE", full, c.table)
			}
		}
	}
}

// Reconcile repairs injected drift and counts it; owners never counted are
// backfilled (not drift); batches walk every user.
@(test)
test_account_usage_reconcile_repairs_drift :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := usage_open(t, "usage_reconcile")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	impl: Usage_Repo_SQLite
	repo := new_usage_repository(&impl, &conn)
	testing.expect(t, exec(&conn, `INSERT INTO artifacts (artifact_id, owner_user_id, name, size_bytes, created_at, updated_at) VALUES
			('art_a1', 'alice', 'a', 100, 't', 't'), ('art_a2', 'alice', 'b', 20, 't', 't'), ('art_b1', 'bob', 'c', 7, 't', 't');`))
	// used counts a missing total once.
	used, err := iface.usage_used(&repo, "alice", iface.USAGE_STORAGE_ARTIFACTS)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, used, 120)
	// Inject drift: a writer that bypassed the triggers.
	testing.expect(t, exec(&conn, `UPDATE account_usage SET used = used - 50 WHERE user_id = 'alice';`))
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 70)

	// One user per batch: three batches walk alice, bob, carol.
	after := ""
	total: iface.Usage_Reconcile_Batch
	for batch in 0 ..< 10 {
		out, batch_err := iface.usage_reconcile_batch(&repo, iface.USAGE_STORAGE_ARTIFACTS, after, 1, "2026-12-03T01:00:00Z")
		if !testing.expect_value(t, batch_err.code, domain.Error_Code.None) do return
		total.users += out.users
		total.backfilled += out.backfilled
		total.drifted += out.drifted
		total.drift_bytes += out.drift_bytes
		total.total_bytes += out.total_bytes
		total.max_bytes = max(total.max_bytes, out.max_bytes)
		after = out.last_user_id
		if out.done do break
	}
	testing.expect_value(t, total.users, 3)
	testing.expect_value(t, total.drifted, 1)
	testing.expect_value(t, total.drift_bytes, 50)
	testing.expect_value(t, total.backfilled, 2) // bob and carol had no row
	testing.expect_value(t, total.total_bytes, 127)
	testing.expect_value(t, total.max_bytes, 120)
	testing.expect_value(t, usage_stored(&conn, "alice", iface.USAGE_STORAGE_ARTIFACTS), 120)
	testing.expect_value(t, usage_stored(&conn, "bob", iface.USAGE_STORAGE_ARTIFACTS), 7)
	testing.expect_value(t, usage_stored(&conn, "carol", iface.USAGE_STORAGE_ARTIFACTS), 0)
	reconciled, _, _ := usage_test_i64(&conn, "SELECT count(*) FROM account_usage WHERE reconciled_at = '2026-12-03T01:00:00Z';", nil)
	testing.expect_value(t, reconciled, 3)
	// A second pass finds nothing to repair.
	out, _ := iface.usage_reconcile_batch(&repo, iface.USAGE_STORAGE_ARTIFACTS, "", 200, "2026-12-03T02:00:00Z")
	testing.expect(t, out.done && out.users == 3 && out.drifted == 0 && out.backfilled == 0)
	// Content totals reconcile the same way.
	testing.expect(t, exec(&conn, `INSERT INTO issues (issue_id, owner_user_id, title, description, created_at, updated_at) VALUES ('iss_1', 'bob', 'abc', 'de', 't', 't');`))
	out, _ = iface.usage_reconcile_batch(&repo, iface.USAGE_STORAGE_CONTENT, "", 200, "2026-12-03T02:00:00Z")
	testing.expect_value(t, out.backfilled, 3)
	testing.expect_value(t, usage_stored(&conn, "bob", iface.USAGE_STORAGE_CONTENT), 5)
	// Unknown resources are refused.
	_, err = iface.usage_used(&repo, "bob", "storage.volumes")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
}

// usage_migration_counted: the migration runs at or after budgets_002 (the
// triggers exist), so it must not REPLACE into a counted table either.
@(private = "file")
usage_migration_counted :: proc(name: string) -> bool {
	order := migration_order
	seen := false
	for m in order {
		if m == "budgets_002_account_usage.sql" do seen = true
		if m == name do return seen
	}
	return false
}
