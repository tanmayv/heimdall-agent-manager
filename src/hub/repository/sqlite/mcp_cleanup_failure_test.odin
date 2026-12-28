package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

// N8: a failed MCP metadata cleanup names its step and SQLite's error kind, in
// fixed words, so the hub's one log line says why it failed.
@(test)
test_mcp_cleanup_failure_names_step_and_kind :: proc(t: ^testing.T) {
	// No mcp_records table: the first statement cannot be prepared.
	impl: MCP_Repo_SQLite
	path := tmpl_tmp_db_path("mcp_cleanup")
	defer tmpl_remove_db(path)
	_, err := open_mcp_repository(&impl, path)
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	defer close(&impl.conn)
	failed := mcp_cleanup(&impl, 1000)
	testing.expect_value(t, failed.code, domain.Error_Code.Internal_Error)
	testing.expect_value(t, failed.message, "prepare retry capsule expiry failed: other")

	// Another connection holds the write lock: the step and "busy" are named.
	testing.expect(t, exec(&impl.conn, "CREATE TABLE mcp_records (kind TEXT, metadata_json TEXT);"))
	testing.expect(t, exec(&impl.conn, `INSERT INTO mcp_records VALUES ('refresh','{"retry_capsule":"secret-capsule","retry_deadline_ms":1}');`))
	testing.expect(t, exec(&impl.conn, "PRAGMA busy_timeout = 0;"))
	other, opened, _ := open(path)
	if !testing.expect(t, opened) do return
	defer close(&other)
	testing.expect(t, exec(&other, "BEGIN IMMEDIATE;"))
	busy := mcp_cleanup(&impl, 1000)
	testing.expect_value(t, busy.message, "expire retry capsules failed: busy")
	// Fixed words only: no stored value reaches the message.
	testing.expect(t, !strings.contains(busy.message, "secret"))
	testing.expect(t, exec(&other, "ROLLBACK;"))
	testing.expect_value(t, mcp_cleanup(&impl, 1000).code, domain.Error_Code.None)
}
