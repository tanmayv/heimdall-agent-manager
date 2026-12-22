package http

import "core:mem/virtual"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import rb "odin_test:hub/service/remote_bridge"

// C1.3: the remote-bridge record follows the same admitted hello and guarded
// disconnect that drive liveness. A disconnect of a superseded connection (a newer
// hello already won) changes nothing; the current connection's disconnect moves the
// record connected -> sleeping. A local bridge's paths are untouched (no record).
@(test)
test_remote_bridge_record_follows_hello_and_current_disconnect_only :: proc(t: ^testing.T) {
	f := runtime_persist_test_open(t)
	defer runtime_persist_test_close(f)
	context.allocator = virtual.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator

	impl: sqlite.Remote_Bridge_Repo_SQLite
	repo := sqlite.new_remote_bridge_repository(&impl, &f.fixture.conn)
	svc := rb.new_service(&repo, &f.fixture.clock)
	rb.with_live_check(&svc, proc(ctx: rawptr, bridge_id: string) -> bool {
		return project.bridge_runtime_registry_has_live((^project.Bridge_Runtime_Registry)(ctx), bridge_id)
	}, &f.registry)
	f.handlers.remote_bridges = &svc

	// Local-bridge behaviour first: no record names the bridge, nothing is created.
	testing.expect(t, runtime_persist_test_reconnect(f), "a local hello is admitted")
	_, named, _ := rb.record_for_bridge(&svc, f.fixture.bridge_pin)
	testing.expect(t, !named, "a local hello creates no record")

	// Make it the owner's remote bridge (as the enrolment commit does).
	row, found, _ := iface.bridge_get_bridge(&f.fixture.br_repo, f.fixture.bridge_pin)
	testing.expect(t, found)
	owner := row.owner_user_id
	domain.bridge_destroy(&row)
	testing.expect_value(t, rb.on_enrolled(&svc, owner, f.fixture.bridge_pin).code, domain.Error_Code.None)
	stale_generation := project.bridge_runtime_registry_generation(&f.registry, f.fixture.bridge_pin)

	// A newer hello: sleeping -> connected.
	testing.expect(t, runtime_persist_test_reconnect(f), "the newer hello is admitted")
	cur, _, _ := iface.remote_bridge_get(&repo, owner)
	testing.expect_value(t, cur.state, domain.Remote_Bridge_State.Connected)

	// The superseded connection's disconnect (the production path): the record stays
	// connected because the newer connection is live.
	bridge_ws_disconnect(&f.handlers, f.fixture.bridge_pin, stale_generation)
	cur, _, _ = iface.remote_bridge_get(&repo, owner)
	testing.expect_value(t, cur.state, domain.Remote_Bridge_State.Connected)

	// The current connection's disconnect: connected -> sleeping, audited.
	bridge_ws_disconnect(&f.handlers, f.fixture.bridge_pin, project.bridge_runtime_registry_generation(&f.registry, f.fixture.bridge_pin))
	cur, _, _ = iface.remote_bridge_get(&repo, owner)
	testing.expect_value(t, cur.state, domain.Remote_Bridge_State.Sleeping)
	audit, _ := iface.remote_bridge_list_transitions(&repo, owner, 0)
	reasons: [dynamic]string
	for a in audit do append(&reasons, a.reason)
	testing.expect_value(t, len(reasons), 4) // created, enrolled, hello, disconnect
	if len(reasons) == 4 {
		testing.expect_value(t, reasons[2], "hello")
		testing.expect_value(t, reasons[3], "disconnect")
	}
}
