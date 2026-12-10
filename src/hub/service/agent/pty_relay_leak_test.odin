package agent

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

// REQ-MEM-HUB-1: the agent pane read loop runs on the persistent heap for the life of
// the socket and calls these two procs once per keystroke / resize frame. Each call
// fetched an owned Agent_Instance (a dozen heap strings) and dropped it, and the
// resize path also dropped its command JSON, so the hub grew with every keystroke.
// Drive N frames through each proc on a tracking allocator standing in for that heap
// and require the heap to be back where it started. Temp is the caller's to reset per
// frame (the read loop does), so it gets its own arena here.

PTY_RELAY_LEAK_FRAMES :: 1000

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

@(test)
test_agent_pty_input_and_resize_leave_nothing_on_the_heap :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened, "open") do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, "migrations") do return
	agent_impl: sqlite.Agent_Repo_SQLite
	bridge_impl: sqlite.Bridge_Repo_SQLite
	agents := sqlite.new_agent_repository(&agent_impl, &conn)
	bridges := sqlite.new_bridge_repository(&bridge_impl, &conn)
	registry: project_service.Bridge_Runtime_Registry
	defer project_service.bridge_runtime_registry_destroy(&registry)
	sink: Relay_Leak_Sink
	clock := platform.real_clock()
	ids := platform.real_id_generator()
	service := new_agent_service_with_runtime(&agents, &bridges, nil, nil, nil,
		project_service.Bridge_Command_Sink{ctx = &sink, send_runtime_command = relay_leak_send_command, send_runtime_binary = relay_leak_send_binary},
		&registry, &clock, &ids)
	now := platform.clock_now(&clock)
	_, saved, serr := iface.agent_save_instance(&agents, domain.Agent_Instance{
		agent_instance_id = "inst_leak", owner_user_id = "u_leak", agent_id = "agt_leak", bridge_id = "brg_leak",
		display_name = "leak probe", provider = "claude", runtime_status = "running", run_count = 1, created_at = now, updated_at = now,
	})
	if !testing.expect(t, saved, serr.message) do return
	auth := contracts.Auth_Context{kind = .Internal_User, user_id = "u_leak"}
	payload := transmute([]byte)string("x")

	// Warm up once outside the tracker: first-use caches (prepared statements and the
	// like) are process-lifetime, not per-frame.
	_, _ = agent_service_send_pty_input_binary(&service, auth, "inst_leak", payload, false)
	_, _ = agent_service_send_pty_resize(&service, auth, "inst_leak", 40, 120)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track)
	temp: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&temp) == nil, "temp arena")
	defer virtual.arena_destroy(&temp)
	sent_ok := true
	{
		context.allocator = mem.tracking_allocator(&track)
		context.temp_allocator = virtual.arena_allocator(&temp)
		for i in 0 ..< PTY_RELAY_LEAK_FRAMES {
			ok_in, _ := agent_service_send_pty_input_binary(&service, auth, "inst_leak", payload, false)
			ok_rs, _ := agent_service_send_pty_resize(&service, auth, "inst_leak", 40 + i % 3, 120)
			sent_ok = sent_ok && ok_in && ok_rs
		}
	}
	testing.expect(t, sent_ok, "every frame reached the sink")
	testing.expect_value(t, sink.binary_frames, PTY_RELAY_LEAK_FRAMES + 1)
	testing.expect_value(t, sink.commands, PTY_RELAY_LEAK_FRAMES + 1)
	residue := 0
	for _, entry in track.allocation_map do residue += entry.size
	testing.expectf(t, len(track.allocation_map) == 0, "%d input + %d resize frames left %d allocations (%d bytes) on the heap",
		PTY_RELAY_LEAK_FRAMES, PTY_RELAY_LEAK_FRAMES, len(track.allocation_map), residue)
	testing.expectf(t, len(track.bad_free_array) == 0, "freed %d pointers it did not own", len(track.bad_free_array))

	// The refusal path (another owner) must not leak the row it read either.
	other := contracts.Auth_Context{kind = .Internal_User, user_id = "u_other"}
	_, _ = agent_service_send_pty_input_binary(&service, other, "inst_leak", payload, false)
	track2: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track2, runtime.heap_allocator())
	defer mem.tracking_allocator_destroy(&track2)
	{
		context.allocator = mem.tracking_allocator(&track2)
		context.temp_allocator = virtual.arena_allocator(&temp)
		for _ in 0 ..< 10 {
			refused, _ := agent_service_send_pty_input_binary(&service, other, "inst_leak", payload, false)
			testing.expect(t, !refused, "another owner is refused")
		}
	}
	testing.expectf(t, len(track2.allocation_map) == 0, "refused frames left %d allocations on the heap", len(track2.allocation_map))
}
