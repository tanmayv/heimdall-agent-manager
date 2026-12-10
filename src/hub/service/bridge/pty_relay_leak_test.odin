package bridge

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"

// REQ-MEM-HUB-1 / REQ-MEM-HUB-2: the shells pane read loop and the preview WebSocket
// heartbeat run on the persistent heap for the life of their socket. Every keystroke,
// resize and heartbeat fetched an owned Bridge row (a dozen heap strings) and dropped
// it. Drive N of each through a tracking allocator standing in for that heap and
// require the heap to be back where it started. Temp is the caller's to reset per
// frame (the read loop does), so it gets its own arena here.

BRIDGE_RELAY_LEAK_FRAMES :: 1000

@(private = "file")
Relay_Leak_Sink :: struct { binary_frames, commands: int }

@(private = "file")
relay_leak_send_binary :: proc(ctx: rawptr, bridge_id: string, frame: []byte) -> (bool, domain.Domain_Error) {
	(^Relay_Leak_Sink)(ctx).binary_frames += 1
	return true, {}
}

@(private = "file")
relay_leak_send_command :: proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	(^Relay_Leak_Sink)(ctx).commands += 1
	return true, {}
}

@(private = "file")
expect_heap_clean :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, what: string) {
	residue := 0
	for _, entry in track.allocation_map do residue += entry.size
	testing.expectf(t, len(track.allocation_map) == 0, "%s left %d allocations (%d bytes) on the heap", what, len(track.allocation_map), residue)
	testing.expectf(t, len(track.bad_free_array) == 0, "%s freed %d pointers it did not own", what, len(track.bad_free_array))
}

@(test)
test_shell_pty_relay_and_preview_heartbeat_leave_nothing_on_the_heap :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened, "open") do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, "migrations") do return
	impl: sqlite.Bridge_Repo_SQLite
	repo := sqlite.new_bridge_repository(&impl, &conn)
	sink: Relay_Leak_Sink
	clock := platform.real_clock()
	ids := platform.real_id_generator()
	svc := new_bridge_service_with_runtime(&repo,
		project_service.Bridge_Command_Sink{ctx = &sink, send_runtime_command = relay_leak_send_command, send_runtime_binary = relay_leak_send_binary},
		&clock, &ids)
	now := platform.clock_now(&clock)
	_, saved, serr := iface.bridge_save_bridge(&repo, domain.Bridge{
		bridge_id = "brg_leak", owner_user_id = "u_leak", label = "leak probe", machine_hostname = "host",
		machine_os = "linux", machine_arch = "amd64", capabilities_json = "{}", hub_url = "https://hub.example",
		status = .Online, version = "0.0.0", created_at = now, updated_at = now, last_seen_at = now,
	})
	if !testing.expect(t, saved, serr.message) do return
	auth := contracts.Auth_Context{kind = .Internal_User, user_id = "u_leak"}
	payload := transmute([]byte)string("x")

	// Warm up once outside the tracker: first-use caches are process-lifetime.
	_, _ = send_shell_input_binary(&svc, auth, "brg_leak", "sh_leak", payload, false)
	_, _ = send_shell_resize(&svc, auth, "brg_leak", "sh_leak", 40, 120)
	_ = bridge_absent_or_offline(&svc, auth, "brg_leak")

	temp: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&temp) == nil, "temp arena")
	defer virtual.arena_destroy(&temp)

	// HUB-1: N input frames and N resize frames.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&track)
		sent_ok := true
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = virtual.arena_allocator(&temp)
			for i in 0 ..< BRIDGE_RELAY_LEAK_FRAMES {
				ok_in, _ := send_shell_input_binary(&svc, auth, "brg_leak", "sh_leak", payload, false)
				ok_rs, _ := send_shell_resize(&svc, auth, "brg_leak", "sh_leak", 40 + i % 3, 120)
				sent_ok = sent_ok && ok_in && ok_rs
			}
		}
		testing.expect(t, sent_ok, "every frame reached the sink")
		testing.expect_value(t, sink.binary_frames, BRIDGE_RELAY_LEAK_FRAMES + 1)
		testing.expect_value(t, sink.commands, BRIDGE_RELAY_LEAK_FRAMES + 1)
		expect_heap_clean(t, &track, "shell input/resize frames")
	}

	// HUB-2: the preview heartbeat's liveness probe, online and offline.
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&track)
		gone := false
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = virtual.arena_allocator(&temp)
			for _ in 0 ..< BRIDGE_RELAY_LEAK_FRAMES do gone = gone || bridge_absent_or_offline(&svc, auth, "brg_leak")
		}
		testing.expect(t, !gone, "an online bridge is live")
		expect_heap_clean(t, &track, "preview heartbeat probes")
	}

	// A refused owner and a missing bridge read nothing they keep, either.
	other := contracts.Auth_Context{kind = .Internal_User, user_id = "u_other"}
	_ = bridge_absent_or_offline(&svc, other, "brg_leak")
	{
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&track)
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = virtual.arena_allocator(&temp)
			for _ in 0 ..< 10 {
				testing.expect(t, bridge_absent_or_offline(&svc, other, "brg_leak"), "another owner's bridge reads as absent")
				refused, _ := send_shell_input_binary(&svc, other, "brg_leak", "sh_leak", payload, false)
				testing.expect(t, !refused, "another owner is refused")
			}
		}
		expect_heap_clean(t, &track, "refused frames")
	}
}
