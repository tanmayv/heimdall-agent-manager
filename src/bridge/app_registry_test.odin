#+build !windows
package main

import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// The registry snapshots and the loopback listeners of app_registry.odin. Run ids are unique per
// test: both are process-wide. A prune with no grace forgets every run without a live session, so
// the tests that hold a snapshot or listener take app_registry_test_mutex (expect only, never
// fail_now, while it is held).

app_registry_test_mutex: sync.Mutex

@(test)
test_app_registry_keeps_the_newest_snapshot :: proc(t: ^testing.T) {
	RUN :: "run_registry_newest"
	sync.mutex_guard(&app_registry_test_mutex)
	api := contracts.App_Registry_Entry_Wire{"api", "brg_b", "tcp", "ready", 2}
	taken, code := app_registry_apply({run_id = RUN, revision = 3, services = {api}})
	testing.expect(t, taken && code == "")
	testing.expect_value(t, app_registry_revision(RUN), i64(3))
	found, ok := app_registry_lookup(RUN, "api")
	testing.expect(t, ok && found.ready && found.bridge_id == "brg_b" && found.generation == 2)
	// An older or equal snapshot arriving late changes nothing.
	gone := api
	gone.state = "gone"
	taken, code = app_registry_apply({run_id = RUN, revision = 2, services = {gone}})
	testing.expect(t, !taken && code == "")
	taken, _ = app_registry_apply({run_id = RUN, revision = 3, services = {gone}})
	testing.expect(t, !taken)
	found, _ = app_registry_lookup(RUN, "api")
	testing.expect(t, found.ready)
	// Another run is another registry.
	testing.expect_value(t, app_registry_revision("run_registry_other"), i64(0))
	_, ok = app_registry_lookup("run_registry_other", "api")
	testing.expect(t, !ok)
	// Everything gone: no service is left, but the revision is, so a late older snapshot is refused
	// and the Hub, which reads this revision in app_status, does not send it again.
	taken, _ = app_registry_apply({run_id = RUN, revision = 4, services = {gone}})
	testing.expect(t, taken)
	testing.expect_value(t, app_registry_revision(RUN), i64(4))
	_, ok = app_registry_lookup(RUN, "api")
	testing.expect(t, !ok)
	taken, _ = app_registry_apply({run_id = RUN, revision = 3, services = {api}})
	testing.expect(t, !taken)
	_, ok = app_registry_lookup(RUN, "api")
	testing.expect(t, !ok)
	// Without a live session of the run here it is forgotten, after a grace for a start to come.
	m: Bridge_Shell_Session_Map
	defer delete(m.sessions)
	app_remote_listeners_prune(&m)
	testing.expect_value(t, app_registry_revision(RUN), i64(4))
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_registry_revision(RUN), i64(0))
	// Not ours.
	for bad in ([]contracts.App_Registry_Wire{
		{run_id = "", revision = 1}, {run_id = "../x", revision = 1}, {run_id = RUN, revision = -1},
		{run_id = RUN, revision = 5, services = {{"api", "brg_b", "udp", "ready", 1}}},
		{run_id = RUN, revision = 5, services = {{"api", "brg_b", "tcp", "maybe", 1}}},
		{run_id = RUN, revision = 5, services = {{"api", "brg_b", "tcp", "ready", 0}}},
		{run_id = RUN, revision = 5, services = {{"a/b", "brg_b", "tcp", "ready", 1}}},
	}) {
		taken, code = app_registry_apply(bad)
		testing.expectf(t, !taken && code == "invalid_payload", "%v", bad)
	}
}

// A listener lives while its run has a live session here, and a restarted bridge opens it again on
// the port its session recorded.
@(test)
test_app_remote_listener_lifetime :: proc(t: ^testing.T) {
	RUN :: "run_listener_life"
	sync.mutex_guard(&app_registry_test_mutex)
	m: Bridge_Shell_Session_Map
	defer {
		for _, s in m.sessions do bridge_shell_session_free_fields(s, bridge_shell_session_map_allocator(&m))
		delete(m.sessions)
	}
	port, ok := app_remote_listener_open(&m, RUN, "db")
	testing.expect(t, ok && port > 0)
	again, _ := app_remote_listener_open(&m, RUN, "db")
	testing.expect_value(t, again, port)
	_, ok = app_remote_listener_open(&m, "../x", "db")
	testing.expect(t, !ok)

	// No live session (the run stopped, or the start that opened it failed): kept for the grace that
	// covers a start in progress, then closed by a prune alone, as the periodic sweep and app_status
	// run it, without any other listener opening.
	app_remote_listeners_prune(&m)
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), port)
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), 0)
	testing.expect(t, wait_refused(port), "the listener still accepts")

	// A live session recorded it: restored on that very port, and kept by a prune.
	s := Bridge_Shell_Session {
		session_id = "sh_listener", shell_id = "sh_listener", kind = .App, status = .Running,
		app = {app_id = "app_l", env_id = "env_l", run_id = RUN, process = "web", commit = strings.repeat("a", 40, context.temp_allocator), remote = bridge_app_join("db=", bridge_app_itoa(port), "\n")},
	}
	copy := bridge_shell_session_clone(s, bridge_shell_session_map_allocator(&m))
	bridge_shell_session_register(&m, &copy)
	app_remote_listeners_restore(&m, RUN)
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), port)
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), port)
	app_remote_listeners_restore(&m, RUN) // open already: nothing changes
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), port)

	// The session ended: closed again.
	sess := m.sessions["sh_listener"]
	sess.status = .Exited
	m.sessions["sh_listener"] = sess
	app_remote_listeners_prune(&m, 0)
	testing.expect_value(t, app_remote_listener_port(RUN, "db"), 0)
	testing.expect(t, wait_refused(port), "the listener still accepts")
}

@(private = "file")
wait_refused :: proc(port: int) -> bool {
	for _ in 0 ..< 100 {
		socket, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, port})
		if err != nil do return true
		net.close(socket)
		time.sleep(20 * time.Millisecond)
	}
	return false
}
