package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
xa_test_open :: proc(t: ^testing.T, conn: ^Conn) -> (iface.External_Agent_Repository, bool) {
	opened: bool
	conn^, opened, _ = open(":memory:")
	if !testing.expect(t, opened) do return {}, false
	migrated, err := run_migrations(conn)
	if !testing.expect(t, migrated, err.message) do return {}, false
	return new_external_agent_repository(conn), true
}

@(private = "file")
xa_test_pair :: proc(id, owner, agent, chain: string) -> (domain.Agent_Instance, domain.Agent_Instance_External) {
	inst := domain.Agent_Instance{agent_instance_id = id, owner_user_id = domain.User_ID(owner), agent_id = agent, chain_id = chain,
		bridge_id = "", runtime_status = domain.RUNTIME_STATUS_EXTERNAL, display_name = "Claude cloud", conversation_id = "",
		created_at = "2026-12-19T10:00:00Z", updated_at = "2026-12-19T10:00:00Z"}
	ext := domain.Agent_Instance_External{agent_instance_id = id, owner_user_id = owner, agent_id = agent, chain_id = chain,
		kind = domain.EXTERNAL_KIND_CLAUDE_CLOUD, label = "Claude cloud", conversation_url = "https://claude.ai/code/session_01",
		mcp_connection_id = "mcpc_1", last_seen_at = "2026-12-19T10:00:00Z", created_at = "2026-12-19T10:00:00Z", updated_at = "2026-12-19T10:00:00Z"}
	return inst, ext
}

@(private = "file")
xa_test_count :: proc(conn: ^Conn, sql: cstring, args: ..WD_Arg) -> i64 {
	stmt, err := wd_prepare(conn, sql, args)
	if err.code != .None do return -1
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return sqlite3_column_int64(stmt, 0)
}

@(test)
test_external_agent_repo_create_get_and_isolation :: proc(t: ^testing.T) {
	conn: Conn
	r, ok := xa_test_open(t, &conn)
	defer close(&conn)
	if !ok do return
	inst, ext := xa_test_pair("inst_x1", "alice", "agt_a", "chain_1")
	saved, err := r.create(r.ctx, inst, ext, "mcp:mcpc_1")
	if !testing.expect(t, err.code == .None, err.message) do return
	testing.expect_value(t, saved.state, domain.EXTERNAL_STATE_ATTACHED)
	testing.expect_value(t, saved.revision, 1)
	testing.expect_value(t, saved.conversation_url, "https://claude.ai/code/session_01")

	// The instance row has the external shape (X1).
	testing.expect_value(t, xa_test_count(&conn, "SELECT count(*) FROM agent_instances WHERE agent_instance_id=? AND runtime_status='external' AND bridge_id='' AND run_count=0", "inst_x1"), 1)
	// The first link history row is written with it (X6).
	links, lerr := r.list_links(r.ctx, "alice", "inst_x1")
	testing.expect(t, lerr.code == .None)
	testing.expect_value(t, len(links), 1)
	if len(links) == 1 do testing.expect_value(t, links[0].changed_by, "mcp:mcpc_1")

	got, found, gerr := r.get(r.ctx, "alice", "inst_x1")
	testing.expect(t, found && gerr.code == .None)
	testing.expect_value(t, got.kind, domain.EXTERNAL_KIND_CLAUDE_CLOUD)
	// Another owner sees nothing (X8).
	_, found, gerr = r.get(r.ctx, "bob", "inst_x1")
	testing.expect(t, !found && gerr.code == .None)
	links, _ = r.list_links(r.ctx, "bob", "inst_x1")
	testing.expect_value(t, len(links), 0)
	rows, _ := r.list_by_chain(r.ctx, "bob", "chain_1")
	testing.expect_value(t, len(rows), 0)
	rows, _ = r.list_by_chain(r.ctx, "alice", "chain_1")
	testing.expect_value(t, len(rows), 1)
}

@(test)
test_external_agent_repo_one_attached_per_agent_and_chain :: proc(t: ^testing.T) {
	conn: Conn
	r, ok := xa_test_open(t, &conn)
	defer close(&conn)
	if !ok do return
	inst, ext := xa_test_pair("inst_x1", "alice", "agt_a", "chain_1")
	_, err := r.create(r.ctx, inst, ext, "user")
	if !testing.expect(t, err.code == .None, err.message) do return
	inst2, ext2 := xa_test_pair("inst_x2", "alice", "agt_a", "chain_1")
	_, err = r.create(r.ctx, inst2, ext2, "user")
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	testing.expect_value(t, err.details_json, domain.EXTERNAL_ERR_ALREADY_ATTACHED)
	// Nothing of the refused create is left behind (X3: one savepoint).
	testing.expect_value(t, xa_test_count(&conn, "SELECT count(*) FROM agent_instances WHERE agent_instance_id=?", "inst_x2"), 0)
	// Another chain or another agent is fine.
	inst3, ext3 := xa_test_pair("inst_x3", "alice", "agt_a", "chain_2")
	_, err = r.create(r.ctx, inst3, ext3, "user")
	testing.expect(t, err.code == .None, err.message)
	// After a detach the same agent and chain can attach a new instance.
	_, err = r.detach(r.ctx, "alice", "inst_x1", 1, domain.EXTERNAL_DETACH_USER, "2026-12-19T11:00:00Z")
	testing.expect(t, err.code == .None, err.message)
	_, err = r.create(r.ctx, inst2, ext2, "user")
	testing.expect(t, err.code == .None, err.message)
}

@(test)
test_external_agent_repo_link_update_revision_and_history :: proc(t: ^testing.T) {
	conn: Conn
	r, ok := xa_test_open(t, &conn)
	defer close(&conn)
	if !ok do return
	inst, ext := xa_test_pair("inst_x1", "alice", "agt_a", "chain_1")
	_, err := r.create(r.ctx, inst, ext, "user")
	if !testing.expect(t, err.code == .None, err.message) do return

	updated, uerr := r.update_link(r.ctx, "alice", "inst_x1", 1, "Claude cloud (resumed)", "https://claude.ai/code/session_02", "user", "2026-12-19T10:05:00Z")
	if !testing.expect(t, uerr.code == .None, uerr.message) do return
	testing.expect_value(t, updated.revision, 2)
	testing.expect_value(t, updated.conversation_url, "https://claude.ai/code/session_02")
	testing.expect_value(t, xa_test_count(&conn, "SELECT count(*) FROM agent_instances WHERE agent_instance_id=? AND display_name='Claude cloud (resumed)'", "inst_x1"), 1)

	// A stale revision is refused and changes nothing.
	_, uerr = r.update_link(r.ctx, "alice", "inst_x1", 1, "Other", "https://claude.ai/code/session_03", "user", "2026-12-19T10:06:00Z")
	testing.expect_value(t, uerr.details_json, domain.EXTERNAL_ERR_REVISION)
	// An invalid link is refused (X6).
	_, uerr = r.update_link(r.ctx, "alice", "inst_x1", 2, "Other", "http://claude.ai/x", "user", "2026-12-19T10:06:00Z")
	testing.expect_value(t, uerr.details_json, domain.EXTERNAL_ERR_REF_INVALID)
	// Another owner cannot edit.
	_, uerr = r.update_link(r.ctx, "bob", "inst_x1", 2, "Other", "https://claude.ai/code/session_03", "user", "2026-12-19T10:06:00Z")
	testing.expect_value(t, uerr.code, domain.Error_Code.Not_Found)
	// The same values again is a no-op, not a new revision.
	same, serr := r.update_link(r.ctx, "alice", "inst_x1", 2, "Claude cloud (resumed)", "https://claude.ai/code/session_02", "user", "2026-12-19T10:07:00Z")
	testing.expect(t, serr.code == .None)
	testing.expect_value(t, same.revision, 2)

	links, _ := r.list_links(r.ctx, "alice", "inst_x1")
	testing.expect_value(t, len(links), 2)
	if len(links) == 2 {
		testing.expect_value(t, links[0].conversation_url, "https://claude.ai/code/session_02")
		testing.expect_value(t, links[1].conversation_url, "https://claude.ai/code/session_01")
	}
}

@(test)
test_external_agent_repo_touch_and_detach_is_final :: proc(t: ^testing.T) {
	conn: Conn
	r, ok := xa_test_open(t, &conn)
	defer close(&conn)
	if !ok do return
	inst, ext := xa_test_pair("inst_x1", "alice", "agt_a", "chain_1")
	_, err := r.create(r.ctx, inst, ext, "user")
	if !testing.expect(t, err.code == .None, err.message) do return

	testing.expect(t, r.touch(r.ctx, "alice", "inst_x1", "2026-12-19T10:30:00Z").code == .None)
	// An older time never moves last_seen backwards, and is not an error.
	testing.expect(t, r.touch(r.ctx, "alice", "inst_x1", "2026-12-19T10:10:00Z").code == .None)
	got, _, _ := r.get(r.ctx, "alice", "inst_x1")
	testing.expect_value(t, got.last_seen_at, "2026-12-19T10:30:00Z")
	testing.expect_value(t, got.revision, 1)
	testing.expect_value(t, r.touch(r.ctx, "bob", "inst_x1", "2026-12-19T10:40:00Z").code, domain.Error_Code.Not_Found)

	_, err = r.detach(r.ctx, "alice", "inst_x1", 1, "bogus", "2026-12-19T11:00:00Z")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	detached, derr := r.detach(r.ctx, "alice", "inst_x1", 1, domain.EXTERNAL_DETACH_TAKEOVER, "2026-12-19T11:00:00Z")
	if !testing.expect(t, derr.code == .None, derr.message) do return
	testing.expect_value(t, detached.state, domain.EXTERNAL_STATE_DETACHED)
	testing.expect_value(t, detached.detached_reason, domain.EXTERNAL_DETACH_TAKEOVER)
	testing.expect_value(t, detached.revision, 2)
	// The instance stays external (X1) and records when it left.
	testing.expect_value(t, xa_test_count(&conn, "SELECT count(*) FROM agent_instances WHERE agent_instance_id=? AND runtime_status='external' AND stopped_at!=''", "inst_x1"), 1)

	// Detached means detached: no second detach, no edits, no touch (X5).
	_, derr = r.detach(r.ctx, "alice", "inst_x1", 2, domain.EXTERNAL_DETACH_USER, "2026-12-19T11:01:00Z")
	testing.expect_value(t, derr.details_json, domain.EXTERNAL_ERR_DETACHED)
	_, derr = r.update_link(r.ctx, "alice", "inst_x1", 2, "x", "https://claude.ai/x", "user", "2026-12-19T11:01:00Z")
	testing.expect_value(t, derr.details_json, domain.EXTERNAL_ERR_DETACHED)
	testing.expect_value(t, r.touch(r.ctx, "alice", "inst_x1", "2026-12-19T11:02:00Z").details_json, domain.EXTERNAL_ERR_DETACHED)
	// And the trigger refuses a direct reattach.
	testing.expect(t, !exec(&conn, "UPDATE agent_instance_external SET state='attached', detached_reason='', detached_at='' WHERE agent_instance_id='inst_x1';"))
}

@(test)
test_external_agent_repo_triggers_guard_the_instance_shape :: proc(t: ^testing.T) {
	conn: Conn
	r, ok := xa_test_open(t, &conn)
	defer close(&conn)
	if !ok do return
	inst, ext := xa_test_pair("inst_x1", "alice", "agt_a", "chain_1")
	_, err := r.create(r.ctx, inst, ext, "user")
	if !testing.expect(t, err.code == .None, err.message) do return
	// X1: an external row can never become a bridge row, or name a bridge.
	testing.expect(t, !exec(&conn, "UPDATE agent_instances SET runtime_status='running' WHERE agent_instance_id='inst_x1';"))
	testing.expect(t, !exec(&conn, "UPDATE agent_instances SET bridge_id='brg_1' WHERE agent_instance_id='inst_x1';"))
	testing.expect(t, !exec(&conn, "INSERT INTO agent_instances(agent_instance_id, owner_user_id, agent_id, bridge_id, runtime_status, created_at, updated_at) VALUES('inst_bad','alice','agt_a','brg_1','external','t','t');"))
	// And a bridge row can never become external.
	testing.expect(t, exec(&conn, "INSERT INTO agent_instances(agent_instance_id, owner_user_id, agent_id, bridge_id, runtime_status, created_at, updated_at) VALUES('inst_b','alice','agt_a','brg_1','stopped','t','t');"))
	testing.expect(t, !exec(&conn, "UPDATE agent_instances SET runtime_status='external', bridge_id='' WHERE agent_instance_id='inst_b';"))
	// X3: a side row needs its external instance, same owner.
	testing.expect(t, !exec(&conn, "INSERT INTO agent_instance_external(agent_instance_id, owner_user_id, agent_id, chain_id, external_kind, label, conversation_url, created_at, updated_at) VALUES('inst_b','alice','agt_a','','claude_cloud','x','https://claude.ai/x','t','t');"))
	// The create proc refuses a mismatched pair before touching the database.
	bad_inst, bad_ext := xa_test_pair("inst_x9", "alice", "agt_a", "chain_9")
	bad_ext.owner_user_id = "bob"
	_, err = r.create(r.ctx, bad_inst, bad_ext, "user")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	bad_inst.bridge_id = "brg_1"
	bad_ext.owner_user_id = "alice"
	_, err = r.create(r.ctx, bad_inst, bad_ext, "user")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_external_agents_migration_repairs_a_missing_ledger_row :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	// A crash after COMMIT but before the ledger write: the schema is there,
	// the ledger row is not. The next start must not run the file again.
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version='external_agents_001.sql';"))
	migrated, err = run_migrations(&conn)
	testing.expect(t, migrated, err.message)
	testing.expect(t, migration_applied(&conn, "external_agents_001.sql"))
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version='external_agents_002_seats.sql';"))
	migrated, err = run_migrations(&conn)
	testing.expect(t, migrated, err.message)
	testing.expect(t, migration_applied(&conn, "external_agents_002_seats.sql"))
}
