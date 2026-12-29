#+build !windows
package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import bridgesvc "odin_test:lib/bridgesvc"
import ws "odin_test:lib/ws"

// REQ-BRR-1/2/5/6: the bridge side of an owner-requested restart. The real stop
// and spawn are seams here; the isolated service-profile run proves them live.

@(private = "file")
Restart_Test_Record :: struct {
	calls:    [dynamic]string, // "reserve", "stop", "release", "spawn <argv>", "watchdog"
	stages:   [dynamic]string, // progress "stage|message"
	stop_ok:  bool,
	spawn_ok: bool,
	reserve_ok: bool,
}

@(private = "file")
g_restart_rec: Restart_Test_Record

@(private = "file")
restart_test_hooks :: proc() -> Bridge_Restart_Hooks {
	return Bridge_Restart_Hooks{
		target   = proc() -> (string, string) { return "heimdall-bridge-brrtest", "" },
		agents   = proc() -> int { return 2 },
		reserve  = proc() -> bool { append(&g_restart_rec.calls, "reserve"); return g_restart_rec.reserve_ok },
		release  = proc() { append(&g_restart_rec.calls, "release") },
		stop     = proc() -> (bool, string) { append(&g_restart_rec.calls, "stop"); return g_restart_rec.stop_ok, "pid 1 survived SIGKILL" },
		spawn    = proc(argv: []string) -> bool {
			append(&g_restart_rec.calls, fmt.tprintf("spawn %s", strings.join(argv[1:], " ", context.temp_allocator)))
			return g_restart_rec.spawn_ok
		},
		progress = proc(conn: ^ws.Connection, command_id, stage: string, percent: int, message: string) {
			append(&g_restart_rec.stages, fmt.tprintf("%s|%s", stage, message))
		},
		watchdog = proc(command_id: string) { append(&g_restart_rec.calls, "watchdog") },
	}
}

@(private = "file")
restart_test_reset :: proc(stop_ok, spawn_ok: bool, reserve_ok := true) {
	g_restart_rec = Restart_Test_Record{
		calls = make([dynamic]string, context.temp_allocator),
		stages = make([dynamic]string, context.temp_allocator),
		stop_ok = stop_ok, spawn_ok = spawn_ok, reserve_ok = reserve_ok,
	}
	sync.atomic_store(&bridge_restart_in_progress, false)
}

@(private = "file")
restart_test_frame :: proc(command_id: string) -> string {
	sealed := sealed_test_seal(sealed_test_doc(contracts.BRIDGE_RESTART_SEAL_KIND, SEALED_TEST_BRIDGE, `{"restart":true}`))
	return fmt.tprintf(`{{"type":"bridge_restart","command_id":%q,"sealed_op":%q}}`, command_id, sealed)
}

@(test)
test_bridge_restart_stops_pty_host_then_spawns_detached_service_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	defer sync.atomic_store(&bridge_restart_in_progress, false)

	// Unsealed: refused before anything is stopped.
	restart_test_reset(true, true)
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, `{"type":"bridge_restart","command_id":"cmd_rst_t0"}`, restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 0)
	// A seal without the restart confirmation is malformed.
	empty := sealed_test_seal(sealed_test_doc(contracts.BRIDGE_RESTART_SEAL_KIND, SEALED_TEST_BRIDGE, `{}`))
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, fmt.tprintf(`{{"type":"bridge_restart","command_id":"cmd_rst_te","sealed_op":%q}}`, empty), restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 0)

	// Sealed, supported: admission closed, PTY host stopped (REQ-BRR-2), then the
	// detached service restart, in that order.
	restart_test_reset(true, true)
	testing.expect(t, bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t1"), restart_test_hooks()), "restart handed off")
	want := []string{"reserve", "stop", "spawn service restart --service heimdall-bridge-brrtest", "watchdog"}
	testing.expect_value(t, len(g_restart_rec.calls), len(want))
	for c, i in g_restart_rec.calls do if i < len(want) do testing.expect_value(t, c, want[i])
	testing.expect(t, len(g_restart_rec.stages) == 2 && strings.has_prefix(g_restart_rec.stages[0], "bridge_restarting|Stopping 2 running agent(s)"), "progress names the agents it stops")
	testing.expect(t, sync.atomic_load(&bridge_restart_in_progress), "a restart is under way")

	// A second frame while it runs joins it: nothing is stopped or spawned again.
	g_restart_rec.calls = make([dynamic]string, context.temp_allocator)
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t2"), restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 0)
	// The same command id again is answered from the cache.
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t1"), restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 0)

	// The PTY host would not stop: nothing restarts, admission reopens, the card says why.
	restart_test_reset(false, true)
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t3"), restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 3)
	if len(g_restart_rec.calls) == 3 {
		testing.expect_value(t, g_restart_rec.calls[1], "stop")
		testing.expect_value(t, g_restart_rec.calls[2], "release")
	}
	last := g_restart_rec.stages[len(g_restart_rec.stages) - 1]
	testing.expect_value(t, last, fmt.tprintf("%s|%s", contracts.BRIDGE_RESTART_STATUS_FAILED, BRIDGE_RESTART_MSG_STOP_FAILED))
	testing.expect(t, !strings.contains(last, "SIGKILL"), "no raw process detail in the card")
	testing.expect(t, !sync.atomic_load(&bridge_restart_in_progress), "a failed restart can be retried")

	// The service restart could not start: release and report.
	restart_test_reset(true, false)
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t4"), restart_test_hooks()))
	testing.expect_value(t, g_restart_rec.calls[len(g_restart_rec.calls) - 1], "release")
	testing.expect_value(t, g_restart_rec.stages[len(g_restart_rec.stages) - 1], fmt.tprintf("%s|%s", contracts.BRIDGE_RESTART_STATUS_FAILED, BRIDGE_RESTART_MSG_SPAWN_FAILED))

	// An agent launch holds admission: nothing is stopped.
	restart_test_reset(true, true, reserve_ok = false)
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t5"), restart_test_hooks()))
	testing.expect_value(t, len(g_restart_rec.calls), 1)
	testing.expect_value(t, g_restart_rec.stages[len(g_restart_rec.stages) - 1], fmt.tprintf("%s|%s", contracts.BRIDGE_RESTART_STATUS_FAILED, BRIDGE_RESTART_MSG_BUSY))

	// Not a service: refused with the reason, nothing stopped.
	restart_test_reset(true, true)
	hooks := restart_test_hooks()
	hooks.target = proc() -> (string, string) { return "", "This bridge isn't running as a background service, so it can't restart itself." }
	testing.expect(t, !bridge_hub_handle_restart_command_with(nil, restart_test_frame("cmd_rst_t6"), hooks))
	testing.expect_value(t, len(g_restart_rec.calls), 0)
	testing.expect(t, strings.contains(g_restart_rec.stages[0], "background service"))
}

@(private = "file")
restart_test_registered :: proc(host: bridgesvc.Host, name: string) -> bool { return name == "heimdall-bridge-brrtest" }

// REQ-BRR-5: only a Linux/macOS bridge running under its own registered service
// can restart itself; everything else is disabled with a one-line reason.
@(test)
test_bridge_restart_target_only_for_registered_systemd_or_launchd_service :: proc(t: ^testing.T) {
	linux := bridgesvc.Host{os = .Linux, home = "/home/u"}
	mac := bridgesvc.Host{os = .Darwin, home = "/Users/u"}
	name, reason := bridge_restart_target_for(linux, "heimdall-bridge-brrtest.service", restart_test_registered)
	testing.expectf(t, name == "heimdall-bridge-brrtest" && reason == "", "linux service: got %q %q", name, reason)
	name, reason = bridge_restart_target_for(mac, "heimdall-bridge-brrtest", restart_test_registered)
	testing.expectf(t, name == "heimdall-bridge-brrtest" && reason == "", "macOS service: got %q %q", name, reason)
	for c in ([][2]string{
		{"", "background service"},                              // a foreground bridge
		{"heimdall-bridge-unregistered", "background service"},  // not installed
		{"sshd", "background service"},                          // not a bridge service name
	}) {
		_, reason = bridge_restart_target_for(linux, c[0], restart_test_registered)
		testing.expectf(t, strings.contains(reason, c[1]), "%q: got %q", c[0], reason)
	}
	_, reason = bridge_restart_target_for(bridgesvc.Host{os = .Termux}, "heimdall-bridge-brrtest", restart_test_registered)
	testing.expect(t, strings.contains(reason, "Termux"), "termux is disabled with a reason")
	_, reason = bridge_restart_target_for(bridgesvc.Host{os = .Windows}, "heimdall-bridge-brrtest", restart_test_registered)
	testing.expect(t, strings.contains(reason, "platform"), "windows is disabled with a reason")
}

// The frame is classified, scheduled with updates and uninstalls, and sealed.
@(test)
test_bridge_restart_command_spec_and_authority :: proc(t: ^testing.T) {
	spec, known := bridge_command_spec(contracts.BRIDGE_RESTART_COMMAND)
	testing.expect(t, known && spec.class == .Exclusive && spec.requires_id, "bridge_restart is an exclusive, id-carrying command")
	key := bridge_command_ordering_key(contracts.BRIDGE_RESTART_COMMAND, `{}`)
	defer delete(key)
	testing.expect_value(t, key, "bridge-update")
	authority, _ := bridge_command_authority(contracts.BRIDGE_RESTART_COMMAND)
	testing.expect_value(t, authority, Bridge_Command_Authority.Sealed)
	found := false
	for route in bridge_hub_command_table do if route.type == contracts.BRIDGE_RESTART_COMMAND do found = true
	testing.expect(t, found, "bridge_restart is routed")
}
