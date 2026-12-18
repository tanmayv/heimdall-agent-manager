package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// sandbox_events: sealed-or-empty details enforced by the schema; the owner list
// only returns events reported by that owner's bridges, newest first.
@(test)
test_sandbox_event_repo_owner_scoped_and_sealed_only :: proc(t: ^testing.T) {
	conn, mig_ok := tmpl_clone_migrated(t)
	testing.expect(t, mig_ok, "migrated template clone ok")
	defer close(&conn)
	testing.expect(t, exec(&conn, "INSERT INTO bridges (bridge_id, owner_user_id, created_at, updated_at) VALUES ('brg_mine','u_me','t','t'), ('brg_other','u_other','t','t');"), "bridges")
	impl := Sandbox_Event_Repo_SQLite{}
	repo := new_sandbox_event_repository(&impl, &conn)
	events := []domain.Sandbox_Event{
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "spawn", ts_ms = 1, received_at = 10},
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "egress_deny", decision = "deny", detail_sealed = "vault:v2:abc", ts_ms = 2, received_at = 11},
		{bridge_id = "brg_other", agent_instance_id = "inst_1", kind = "stop", ts_ms = 3, received_at = 12},
	}
	n, err := iface.sandbox_event_insert_batch(&repo, events)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, n, 3)
	// A chunk with a plaintext detail or an unknown decision violates the table's
	// CHECKs: the whole statement fails (no partial insert) and the error is
	// returned so the service keeps the batch instead of dropping the audit trail.
	bad_detail := []domain.Sandbox_Event{
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "spawn", ts_ms = 4, received_at = 13},
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "egress_deny", detail_sealed = "evil.example.com", ts_ms = 5, received_at = 14},
	}
	bn, berr := iface.sandbox_event_insert_batch(&repo, bad_detail)
	testing.expect(t, berr.code != domain.Error_Code.None, "plaintext detail refused")
	testing.expect_value(t, bn, 0)
	bad_decision := []domain.Sandbox_Event{{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "egress_deny", decision = "evil.example.com", ts_ms = 6, received_at = 15}}
	dn, derr := iface.sandbox_event_insert_batch(&repo, bad_decision)
	testing.expect(t, derr.code != domain.Error_Code.None, "free-text decision refused")
	testing.expect_value(t, dn, 0)
	mine, lerr := iface.sandbox_event_list_by_instance(&repo, "u_me", "inst_1", 50, 0)
	testing.expect_value(t, lerr.code, domain.Error_Code.None)
	testing.expect_value(t, len(mine), 2)
	if len(mine) == 2 {
		testing.expect_value(t, mine[0].kind, "egress_deny")
		testing.expect_value(t, mine[0].detail_sealed, "vault:v2:abc")
		testing.expect_value(t, mine[1].kind, "spawn")
		page, _ := iface.sandbox_event_list_by_instance(&repo, "u_me", "inst_1", 50, mine[0].id)
		testing.expect_value(t, len(page), 1)
		for &e in page do domain.sandbox_event_destroy(&e)
		delete(page)
	}
	for &e in mine do domain.sandbox_event_destroy(&e)
	delete(mine)
}

// prune_before removes only rows received before the cutoff and reports the count.
@(test)
test_sandbox_event_repo_prune_before :: proc(t: ^testing.T) {
	conn, mig_ok := tmpl_clone_migrated(t)
	testing.expect(t, mig_ok, "migrated template clone ok")
	defer close(&conn)
	testing.expect(t, exec(&conn, "INSERT INTO bridges (bridge_id, owner_user_id, created_at, updated_at) VALUES ('brg_mine','u_me','t','t');"), "bridges")
	impl := Sandbox_Event_Repo_SQLite{}
	repo := new_sandbox_event_repository(&impl, &conn)
	events := []domain.Sandbox_Event{
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "spawn", ts_ms = 1, received_at = 100},
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "ready", ts_ms = 2, received_at = 200},
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "stop", ts_ms = 3, received_at = 300},
	}
	_, err := iface.sandbox_event_insert_batch(&repo, events)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	pruned, perr := iface.sandbox_event_prune_before(&repo, 250)
	testing.expect_value(t, perr.code, domain.Error_Code.None)
	testing.expect_value(t, pruned, 2)
	left, _ := iface.sandbox_event_list_by_instance(&repo, "u_me", "inst_1", 50, 0)
	testing.expect_value(t, len(left), 1)
	if len(left) == 1 do testing.expect_value(t, left[0].kind, "stop")
	for &e in left do domain.sandbox_event_destroy(&e)
	delete(left)
}

// Chunks are each atomic: a bad row in the second chunk leaves the first chunk
// committed and reports exactly how many rows went in.
@(test)
test_sandbox_event_repo_reports_committed_rows_on_chunk_failure :: proc(t: ^testing.T) {
	conn, mig_ok := tmpl_clone_migrated(t)
	testing.expect(t, mig_ok, "migrated template clone ok")
	defer close(&conn)
	testing.expect(t, exec(&conn, "INSERT INTO bridges (bridge_id, owner_user_id, created_at, updated_at) VALUES ('brg_mine','u_me','t','t');"), "bridges")
	impl := Sandbox_Event_Repo_SQLite{}
	repo := new_sandbox_event_repository(&impl, &conn)
	events := make([]domain.Sandbox_Event, 300, context.temp_allocator)
	for i in 0..<300 do events[i] = {bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "spawn", ts_ms = i64(i), received_at = 10}
	events[280].detail_sealed = "evil.example.com" // refused by the CHECK, in chunk 2
	n, err := iface.sandbox_event_insert_batch(&repo, events)
	testing.expect(t, err.code != domain.Error_Code.None, "chunk 2 refused")
	testing.expect_value(t, n, SANDBOX_EVENT_INSERT_CHUNK)
	got, _ := iface.sandbox_event_list_by_instance(&repo, "u_me", "inst_1", 1000, 0)
	testing.expect_value(t, len(got), SANDBOX_EVENT_INSERT_CHUNK)
	for &e in got do domain.sandbox_event_destroy(&e)
	delete(got)
}
