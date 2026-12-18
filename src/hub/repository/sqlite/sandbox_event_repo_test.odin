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
		// Plaintext detail: refused by the table's CHECK (not inserted).
		{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "egress_deny", detail_sealed = "evil.example.com", ts_ms = 4, received_at = 13},
	}
	n, err := iface.sandbox_event_insert_batch(&repo, events)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, n, 3)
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
