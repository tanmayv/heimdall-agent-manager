package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
SAD_KEY :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
@(private = "file")
SAD_MAC :: "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

// Migration 392 rebuilds sandbox_events to admit boundary_access / asked / revoked
// and keeps every pre-existing row (ids included).
@(test)
test_migration_391_rebuilds_sandbox_events_keeping_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "392_sandbox_access_decisions.sql")
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, exec(&conn, "INSERT INTO bridges (bridge_id, owner_user_id, created_at, updated_at) VALUES ('brg_mine','u_me','t','t');"))
	testing.expect(t, exec(&conn, "INSERT INTO sandbox_events (id, bridge_id, agent_instance_id, chain_id, project_id, kind, decision, detail_sealed, count, ts_ms, received_at) VALUES (7,'brg_mine','inst_1','c','p','egress_deny','deny','vault:v2:x',3,100,200), (9,'brg_mine','inst_1','','','spawn','',  '',1,101,201);"))
	testing.expect(t, !exec(&conn, "INSERT INTO sandbox_events (bridge_id, agent_instance_id, kind, decision, ts_ms, received_at) VALUES ('brg_mine','inst_1','boundary_access','asked',1,1);"), "old CHECK refuses the new kind")
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, migration_applied(&conn, "392_sandbox_access_decisions.sql"))
	impl := Sandbox_Event_Repo_SQLite{}
	repo := new_sandbox_event_repository(&impl, &conn)
	rows, lerr := iface.sandbox_event_list_by_instance(&repo, "u_me", "inst_1", 50, 0)
	testing.expect_value(t, lerr.code, domain.Error_Code.None)
	testing.expect_value(t, len(rows), 2)
	if len(rows) == 2 {
		testing.expect_value(t, rows[0].id, i64(9))
		testing.expect_value(t, rows[1].id, i64(7))
		testing.expect_value(t, rows[1].detail_sealed, "vault:v2:x")
		testing.expect_value(t, rows[1].count, 3)
		testing.expect_value(t, rows[1].chain_id, "c")
	}
	for decision in ([]string{"asked", "allow", "deny", "timeout", "revoked"}) {
		_, ierr := iface.sandbox_event_insert_batch(&repo, []domain.Sandbox_Event{{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "boundary_access", decision = decision, detail_sealed = "vault:v2:y", ts_ms = 5, received_at = 5}})
		testing.expectf(t, ierr.code == .None, "boundary_access/%s accepted: %s", decision, ierr.message)
	}
	_, ierr := iface.sandbox_event_insert_batch(&repo, []domain.Sandbox_Event{{bridge_id = "brg_mine", agent_instance_id = "inst_1", kind = "boundary_access", detail_sealed = "evil.example.com", ts_ms = 5, received_at = 5}})
	testing.expect(t, ierr.code != .None, "plaintext detail still refused")
	for kind in domain.SANDBOX_EVENT_KINDS do testing.expect(t, domain.sandbox_event_kind_valid(kind))
	testing.expect(t, domain.sandbox_event_kind_valid("boundary_access") && domain.sandbox_event_decision_valid("asked") && domain.sandbox_event_decision_valid("revoked"))
	testing.expect(t, sqlite_object_exists(&conn, "sandbox_events_instance") && sqlite_object_exists(&conn, "sandbox_events_received"), "indexes recreated")
}

// A newer decision for the same key revokes the older one atomically; the
// schema refuses plaintext targets, bad keys and unknown resources; revoke is
// owner-scoped and one-shot.
@(test)
test_sandbox_access_repo_supersede_checks_and_revoke :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, mig_ok := tmpl_clone_migrated(t)
	testing.expect(t, mig_ok, "migrated template clone ok")
	defer close(&conn)
	impl := Sandbox_Access_Repo_SQLite{}
	repo := new_sandbox_access_repository(&impl, &conn)
	base := domain.Sandbox_Access_Decision{owner_user_id = "u_me", project_id = "prj", chain_id = "chn", resource = "host", target_key = SAD_KEY, target_sealed = "vault:v2:t", decision = "allow", grant_mac = SAD_MAC, created_at = "2026-12-19T10:00:00Z"}
	d1 := base; d1.decision_id = "sad_1"
	testing.expect_value(t, iface.sandbox_access_insert(&repo, d1).code, domain.Error_Code.None)
	d2 := base; d2.decision_id = "sad_2"; d2.decision = "deny"; d2.grant_mac = ""; d2.created_at = "2026-12-19T10:00:05Z"
	testing.expect_value(t, iface.sandbox_access_insert(&repo, d2).code, domain.Error_Code.None)
	d3 := base; d3.decision_id = "sad_3"; d3.chain_id = ""
	testing.expect_value(t, iface.sandbox_access_insert(&repo, d3).code, domain.Error_Code.None)

	got, found, _ := iface.sandbox_access_lookup(&repo, "u_me", "prj", "chn", "host", SAD_KEY)
	testing.expect(t, found && got.decision_id == "sad_2" && got.decision == "deny", got.decision_id)
	_, found, _ = iface.sandbox_access_lookup(&repo, "u_other", "prj", "chn", "host", SAD_KEY)
	testing.expect(t, !found, "owner-scoped")
	all, _ := iface.sandbox_access_list_by_project(&repo, "u_me", "prj", true, 50)
	testing.expect_value(t, len(all), 3)
	if len(all) == 3 {
		testing.expect_value(t, all[0].decision_id, "sad_2")
		for d in all do if d.decision_id == "sad_1" do testing.expect_value(t, d.revoked_at, "2026-12-19T10:00:05Z")
	}
	live, _ := iface.sandbox_access_list_by_project(&repo, "u_me", "prj", false, 50)
	testing.expect_value(t, len(live), 2)

	// The row keeps the bridge's grant_mac; a deny may carry none.
	for d in all {
		if d.decision_id == "sad_1" do testing.expect_value(t, d.grant_mac, SAD_MAC)
		if d.decision_id == "sad_2" do testing.expect_value(t, d.grant_mac, "")
	}

	bad := base; bad.decision_id = "sad_bad"; bad.grant_mac = ""
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "allow without grant_mac refused")
	bad.grant_mac = "ABCDEF"
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "malformed grant_mac refused")
	bad.grant_mac = "FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210"
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "uppercase grant_mac refused")
	// A refused insert leaves the live decision in place (the supersede trigger rolls back with it).
	still, still_found, _ := iface.sandbox_access_lookup(&repo, "u_me", "prj", "chn", "host", SAD_KEY)
	testing.expect(t, still_found && still.decision_id == "sad_2", still.decision_id)
	bad.grant_mac = SAD_MAC; bad.target_sealed = "api.example.com"
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "plaintext target refused")
	bad.target_sealed = ""; bad.target_key = "ABC"
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "bad key refused")
	bad.target_key = SAD_KEY; bad.resource = "ssh"
	testing.expect(t, iface.sandbox_access_insert(&repo, bad).code != .None, "unknown resource refused")

	_, revoked, _ := iface.sandbox_access_revoke(&repo, "u_other", "sad_2", "2026-12-19T11:00:00Z")
	testing.expect(t, !revoked, "foreign owner cannot revoke")
	r, revoked2, rerr := iface.sandbox_access_revoke(&repo, "u_me", "sad_2", "2026-12-19T11:00:00Z")
	testing.expect(t, revoked2, rerr.message)
	testing.expect_value(t, r.revoked_at, "2026-12-19T11:00:00Z")
	testing.expect_value(t, r.chain_id, "chn")
	_, revoked, _ = iface.sandbox_access_revoke(&repo, "u_me", "sad_2", "2026-12-19T12:00:00Z")
	testing.expect(t, !revoked, "already revoked")
	_, found, _ = iface.sandbox_access_lookup(&repo, "u_me", "prj", "chn", "host", SAD_KEY)
	testing.expect(t, !found, "revoked decisions never match")
}
