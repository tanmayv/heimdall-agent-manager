package sqlite

// C4.2a, migration 399: agent_instances.pending_start_reason and the launcher's
// compare-and-set. The column is never written by an instance save.

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
pending_instance_row :: proc(id, chain_id: string) -> domain.Agent_Instance {
	return domain.Agent_Instance{
		agent_instance_id = id, owner_user_id = "u1", agent_id = "agt_1", bridge_id = "brg_r", chain_id = chain_id,
		display_name = id, provider = "claude", model = "m", runtime_status = "stopped", startup_status = "stopped",
		activity_status = "unknown", created_at = "2026-12-22T00:00:00Z", updated_at = "2026-12-22T00:00:00Z",
	}
}

@(test)
test_migration_399_pending_start_column_and_launcher_cas :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	ok, err := run_migrations(&conn, "/missing-pending-start-migration", "remote_bridge_006_agent_pending_start.sql")
	if !testing.expect(t, ok && err.code == .None) do return
	testing.expect(t, !table_column_exists(&conn, "agent_instances", "pending_start_reason"), "absent before 399")
	for _ in 0 ..< 2 {
		ok, err = run_migrations(&conn, "/missing-pending-start-migration")
		testing.expect(t, ok && err.code == .None, err.message)
	}
	testing.expect(t, table_column_exists(&conn, "agent_instances", "pending_start_reason"), "added by 399")
	testing.expect(t, sqlite_object_exists(&conn, "idx_agent_instances_pending_start"), "indexed by bridge")
	impl: Agent_Repo_SQLite
	repo := new_agent_repository(&impl, &conn)
	timpl: Taskchain_Repo_SQLite
	chains := new_taskchain_repository(&timpl, &conn)
	_, chain_ok, _ := iface.taskchain_save_chain(&chains, {chain_id = "chain_1", owner_user_id = "u1", title = "c", kind = "mixed_work", status = .Active, created_at = "t", updated_at = "t"})
	testing.expect(t, chain_ok, "chain")
	for id in ([]string{"inst_a", "inst_b", "inst_c", "inst_d"}) {
		_, saved, serr := iface.agent_save_instance(&repo, pending_instance_row(id, "chain_1" if id == "inst_d" else ""))
		testing.expect(t, saved, serr.message)
	}
	// set is idempotent: only the first records it.
	first, _ := iface.agent_pending_start_set(&repo, "inst_a", "remote_start", "2026-12-22T00:00:01Z")
	again, _ := iface.agent_pending_start_set(&repo, "inst_a", "remote_start", "2026-12-22T00:00:01Z")
	testing.expect(t, first && !again, "set once")
	// An instance save never clears it.
	row, _, _ := iface.agent_get_instance(&repo, "inst_a")
	row.display_name = "renamed"
	_, _, _ = iface.agent_save_instance(&repo, row)
	reason, _ := iface.agent_pending_start_get(&repo, "inst_a")
	testing.expect_value(t, reason, "remote_start")
	rows, _ := iface.agent_pending_start_list(&repo, "brg_r")
	testing.expect(t, len(rows) == 1 && rows[0].agent_instance_id == "inst_a" && rows[0].owner_user_id == "u1" && rows[0].set_at == "2026-12-22T00:00:01Z", "listed by bridge, with when it was recorded")
	// take: once, and only while still set.
	taken, _ := iface.agent_pending_start_take(&repo, "inst_a")
	again_taken, _ := iface.agent_pending_start_take(&repo, "inst_a")
	testing.expect(t, taken && !again_taken, "taken once")
	// take refuses an instance its owner stopped, one that is running, and a closed chain.
	_, _ = iface.agent_pending_start_set(&repo, "inst_b", "remote_start", "t")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET stopped_by = 'user' WHERE agent_instance_id = 'inst_b';"))
	_, _ = iface.agent_pending_start_set(&repo, "inst_c", "remote_start", "t")
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET runtime_status = 'running' WHERE agent_instance_id = 'inst_c';"))
	_, _ = iface.agent_pending_start_set(&repo, "inst_d", "remote_start", "t")
	testing.expect(t, exec(&conn, "UPDATE task_chains SET status = 'archived' WHERE chain_id = 'chain_1';"))
	for id in ([]string{"inst_b", "inst_c", "inst_d"}) {
		took, _ := iface.agent_pending_start_take(&repo, id)
		testing.expectf(t, !took, "%s is not taken", id)
	}
	// clear and clear-by-chain.
	cleared, _ := iface.agent_pending_start_clear(&repo, "inst_b")
	testing.expect(t, cleared, "cleared")
	n, _ := iface.agent_pending_start_clear_chain(&repo, "chain_1")
	testing.expect_value(t, n, 1)
	all, _ := iface.agent_pending_start_list(&repo, "")
	testing.expect(t, len(all) == 1 && all[0].agent_instance_id == "inst_c", "only inst_c is left")
}
