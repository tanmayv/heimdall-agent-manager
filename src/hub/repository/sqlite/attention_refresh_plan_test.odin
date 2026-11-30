package sqlite

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
attention_plan :: proc(conn: ^Conn, query: string) -> string {
	stmt: sqlite3_stmt
	full := strings.concatenate({"EXPLAIN QUERY PLAN ", query}, context.temp_allocator)
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(full, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return ""
	defer sqlite3_finalize(stmt)
	b := strings.builder_make(context.temp_allocator)
	for sqlite3_step(stmt) == SQLITE_ROW {
		strings.write_string(&b, column_text_unowned(stmt, 3))
		strings.write_string(&b, "\n")
	}
	return strings.to_string(b)
}

// Migration 288: the reads that run on every list, projection and recheck use
// the live-row index or the marks' key, never the settled rows.
@(test)
test_attention_live_reads_use_the_partial_index :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	name :: "288_attention_refresh.sql"
	conn, path, opened := tmpl_open_file_prod(t, "attention_refresh_plan")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)
	ok, err := run_migrations(&conn, stop_before = name)
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, sqlite_object_exists(&conn, "idx_cards_attention") && !sqlite_object_exists(&conn, "idx_cards_live"), "before")
	testing.expect(t, exec(&conn, `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
INSERT INTO cards (card_id, owner_user_id, project_id, title, provider, kind, status, attention_since, created_at, updated_at)
SELECT printf('crd_task_%04d', i), 'usr', '', 't', 'task_validation', 'task', CASE WHEN i <= 5 THEN 'pending' ELSE 'resolved' END, '2026-10-01T00:00:00Z', '', '' FROM n;`), "seed")
	ok, err = run_migrations(&conn)
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, !sqlite_object_exists(&conn, "idx_cards_attention") && sqlite_object_exists(&conn, "idx_cards_live"), "replaced")

	for with_stats in ([]bool{false, true}) {
		if with_stats do testing.expect(t, exec(&conn, "ANALYZE;"))
		for c in ([]struct{what, sql, want: string}{
			{"page", ATTENTION_PAGE_SQL, "SEARCH cards USING INDEX idx_cards_live (owner_user_id=?)"},
			{"live cards", ATTENTION_LIST_LIVE_CARDS_SQL, "SEARCH cards USING INDEX idx_cards_live (owner_user_id=? AND provider=?)"},
			{"expired proposals", ATTENTION_LIST_EXPIRED_MEMORIES_SQL, "SCAN cards USING INDEX idx_cards_live"},
			{"marks", ATTENTION_LIST_MARKS_SQL, "SEARCH attention_source_marks USING PRIMARY KEY"},
		}) {
			plan := attention_plan(&conn, c.sql)
			if with_stats do fmt.eprintfln("plan %s:\n%s", c.what, plan)
			testing.expectf(t, strings.contains(plan, c.want), "%s (stats %v): %s", c.what, with_stats, plan)
			for line in strings.split_lines(plan) {
				testing.expectf(t, !strings.has_prefix(line, "SCAN cards") || strings.contains(line, "idx_cards_live"), "%s scans settled rows: %s", c.what, line)
			}
		}
	}
	// Rerunning is harmless.
	ok, err = run_migrations(&conn)
	testing.expect(t, ok, err.message)
	impl := Attention_Repo_SQLite{conn = &conn}
	rows, list_err := attention_list_live_cards_sqlite(&impl, "usr", "task_validation")
	testing.expect(t, list_err.code == .None && len(rows) == 5, fmt.tprintf("live rows: %d", len(rows)))
}
