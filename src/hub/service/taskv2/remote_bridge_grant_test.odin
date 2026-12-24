package taskv2

// C5.2 (plan docs/plans/c5-idle-limits-increments.md §3.3): the grant path re-reads a
// remote bridge's record inside its write unit of work. A grant that read connected
// before an idle drain's CAS but commits after it reads draining and is refused, so the
// drain never stops a bridge under a fresh lease.

import "core:testing"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import rb "odin_test:hub/service/remote_bridge"

@(test)
test_a_grant_after_the_idle_re_check_reads_draining_and_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok, _ := sqlite.open(":memory:")
	testing.expect(t, ok)
	defer sqlite.close(&conn)
	mig_ok, _ := sqlite.run_migrations(&conn)
	testing.expect(t, mig_ok)
	impl: sqlite.Remote_Bridge_Repo_SQLite
	repo := sqlite.new_remote_bridge_repository(&impl, &conn)
	now := "2026-12-22T08:00:00Z"
	clock := platform.Clock{ctx = rawptr(&now), now = proc(ctx: rawptr) -> string {return (^string)(ctx)^}}
	remote := rb.new_service(&repo, &clock)
	owner := domain.User_ID("usr_grant")
	testing.expect(t, sqlite.exec(&conn, "INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('brg_cloud', 'usr_grant', 'box', 'https://hub', 'online', 'h', 't', 't');"), "bridge")
	testing.expect_value(t, rb.on_enrolled(&remote, owner, "brg_cloud").code, domain.Error_Code.None)
	svc := Service{remote_bridges = &repo}

	// Local bridges (no record) and the placeable remote states are granted.
	testing.expect_value(t, remote_bridge_grant_refusal(&svc, "brg_local").code, domain.Error_Code.None)
	testing.expect_value(t, remote_bridge_grant_refusal(&svc, "brg_cloud").code, domain.Error_Code.None) // sleeping
	_, _ = rb.transition(&remote, {owner = owner, to = .Connected, reason = "hello", actor_kind = .Bridge})
	testing.expect_value(t, remote_bridge_grant_refusal(&svc, "brg_cloud").code, domain.Error_Code.None)
	// The idle drain's CAS has happened: the grant is refused.
	_, _ = rb.transition(&remote, {owner = owner, to = .Draining, reason = "idle", actor_kind = .Hub})
	testing.expect_value(t, remote_bridge_grant_refusal(&svc, "brg_cloud").code, domain.Error_Code.Conflict)
	rec, _, _ := iface.remote_bridge_get(&repo, owner)
	testing.expect_value(t, rec.state, domain.Remote_Bridge_State.Draining)
	_, _ = rb.transition(&remote, {owner = owner, to = .Needs_Reenroll, reason = "x", actor_kind = .System})
	testing.expect_value(t, remote_bridge_grant_refusal(&svc, "brg_cloud").code, domain.Error_Code.Conflict)
}
