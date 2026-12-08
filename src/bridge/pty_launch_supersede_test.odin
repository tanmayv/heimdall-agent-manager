#+build !windows
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

// Mundus Ninjy 2026-11-29: a Hub restart of an epoch-carrying PTY instance must
// replace the live older-generation child instead of being treated as a
// duplicate of it; the same generation is still a duplicate (no close), and an
// unrelated assertion at the same generation is still refused.
@(test)
test_pty_launch_newer_generation_replaces_live_child :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	id := "pty_supersede_case"
	scratch := fmt.aprintf("/tmp/ham-pty-supersede-%d", os.get_pid())
	saved_config := bridge_config
	saved_started, saved_descriptor := bridge_runtime_local_endpoint_started, bridge_runtime_local_endpoint_descriptor
	was_worker := sync.atomic_exchange(&bridge_startup_worker_started, true)
	saved_events := pty_host_events_started
	bridge_runtime_local_endpoint_started = true
	bridge_runtime_local_endpoint_descriptor = "unix:/test-supersede-endpoint"
	pty_host_events_started = true
	bridge_config.data_dir = scratch
	bridge_config.local_endpoint_run_dir = scratch
	bridge_config.daemon_url = "http://127.0.0.1:1"
	bridge_config.bridge_token = "" // deterministic bootstrap failure after the duplicate check
	defer {
		bridge_config = saved_config
		bridge_runtime_local_endpoint_started, bridge_runtime_local_endpoint_descriptor = saved_started, saved_descriptor
		sync.atomic_store(&bridge_startup_worker_started, was_worker)
		pty_host_events_started = saved_events
	}
	reset_records :: proc(id: string) {
		sync.mutex_lock(&bridge_local_token_mutex)
		bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
		append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{agent_instance_id = id, token_hash = "run7-key", instance_token = "hit_pty_supersede_case~launch_a", role = .Agent, run_count = 7})
		sync.mutex_unlock(&bridge_local_token_mutex)
	}
	reset_records(id)
	path := fmt.aprintf("%s.sock", scratch)
	_ = posix.unlink(cstring(raw_data(path)))
	defer _ = posix.unlink(cstring(raw_data(path)))
	listener := posix.socket(.UNIX, .STREAM)
	if !testing.expect(t, listener >= 0) do return
	defer posix.close(listener)
	addr: posix.sockaddr_un
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD { addr.sun_len = c.uchar(size_of(addr)) }
	addr.sun_family = .UNIX
	for ch, i in path do addr.sun_path[i] = c.char(ch)
	if !testing.expect(t, posix.bind(listener, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK) do return
	if !testing.expect(t, posix.listen(listener, 8) == .OK) do return
	Host :: struct { listener: posix.FD, done: bool, pid: i32, closes, spawns: int }
	host := Host{listener = listener, pid = 101}
	worker := thread.create_and_start_with_data(&host, proc(data: rawptr) {
		context.allocator = runtime.heap_allocator()
		h := (^Host)(data)
		for !sync.atomic_load(&h.done) {
			pfd := posix.pollfd{fd = h.listener, events = {.IN}}
			if posix.poll(&pfd, 1, 100) <= 0 do continue
			fd := posix.accept(h.listener, nil, nil)
			if fd < 0 do return
			request, ok := pty_host_read_frame(fd)
			if !ok || len(request) == 0 { posix.close(fd); continue }
			payload := make([dynamic]byte)
			switch request[0] {
			case PTY_HOST_T_PING: append(&payload, PTY_HOST_T_PONG)
			case PTY_HOST_T_STARTUP_LAUNCH:
				off := 1
				inst, _ := pty_host_get_str(request, &off)
				key, _ := pty_host_get_str(request, &off)
				append(&payload, PTY_HOST_T_STARTUP_LAUNCH_REPLY)
				pty_host_put_str(&payload, inst)
				pty_host_put_i32(&payload, h.pid if key == "run7-key" else 0)
				pty_host_put_str(&payload, key)
				delete(inst); delete(key)
			case PTY_HOST_T_LIST:
				append(&payload, PTY_HOST_T_AGENTLIST)
				pty_host_put_u16(&payload, u16(1 if h.pid > 0 else 0))
				if h.pid > 0 {
					pty_host_put_str(&payload, "pty_supersede_case")
					pty_host_put_str(&payload, "/fake/provider")
					pty_host_put_i32(&payload, h.pid)
					append(&payload, 1, 0)
					pty_host_put_u16(&payload, 24); pty_host_put_u16(&payload, 80)
					pty_host_put_u64(&payload, 1000); pty_host_put_u64(&payload, 1000)
					append(&payload, 0)
				}
			case PTY_HOST_T_CLOSE:
				h.closes += 1; h.pid = 0
				append(&payload, PTY_HOST_T_CLOSED)
				pty_host_put_str(&payload, "pty_supersede_case")
			case PTY_HOST_T_SPAWN:
				h.spawns += 1
				append(&payload, PTY_HOST_T_ERROR)
				pty_host_put_str(&payload, "pty_supersede_case")
				pty_host_put_str(&payload, "unexpected spawn")
			case:
				append(&payload, PTY_HOST_T_ERROR)
				pty_host_put_str(&payload, "pty_supersede_case")
				pty_host_put_str(&payload, "unsupported")
			}
			reply := pty_host_frame(payload[:])
			_ = pty_host_send_all(fd, reply)
			delete(reply); delete(request); delete(payload); posix.close(fd)
		}
	})
	defer { sync.atomic_store(&host.done, true); thread.join(worker); thread.destroy(worker) }
	pty_host_test_swap := pty_host_test_install_socket(path)
	defer pty_host_test_restore_socket(pty_host_test_swap)

	launch :: proc(id: string, run_count: int, epoch: string) -> string {
		return fmt.aprintf(`{{"agent_instance_id":"%s","run_count":%d,"launch_epoch":"%s","instance_token":"hit_%s~%s","effective_transport":"pty","provider":"future","model":"model","conversation_id":"chat_pty_supersede_case"}}`, id, run_count, epoch, id, epoch)
	}
	// Hints shown to the running session (REQ-HRST): a duplicate or refused
	// launch keeps them; a fresh launch forgets them.
	room :: "chat_pty_supersede_case"
	citation :: "ktop_18ee000000000789:section:1"
	recall_state := &bridge_task_chain_search_state
	sync.mutex_lock(&recall_state.message_recall_seen_mu)
	recall_message_remember(recall_state, room, {{id = citation}}, id)
	sync.mutex_unlock(&recall_state.message_recall_seen_mu)
	defer {
		hint_route_test_forget(room)
		sync.mutex_lock(&recall_state.message_recall_seen_mu)
		resets := recall_message_resets_detach(&recall_state.message_recall_resets)
		sync.mutex_unlock(&recall_state.message_recall_seen_mu)
		recall_message_resets_destroy(&resets)
	}
	// (b) Same generation, same assertion: a duplicate of the live launch.
	same := launch(id, 7, "launch_a")
	defer delete(same)
	ok, detail, _ := bridge_runtime_launch_agent("dup", same)
	testing.expect(t, ok, detail)
	testing.expect_value(t, host.closes, 0)
	// (c) Same generation, different assertion: still refused, child kept.
	other := launch(id, 7, "launch_other")
	defer delete(other)
	ok, detail, _ = bridge_runtime_launch_agent("other", other)
	testing.expect(t, !ok && strings.contains(detail, "refusing duplicate launch"), detail)
	testing.expect_value(t, host.closes, 0)
	testing.expect(t, hint_route_test_seen(room, citation), "a duplicate or refused launch keeps the sent-hint record")
	// (a) Strictly newer generation with a fresh epoch: the older child is closed
	// and the launch proceeds (here to a deterministic bootstrap failure).
	newer := launch(id, 8, "launch_b")
	defer delete(newer)
	ok, detail, _ = bridge_runtime_launch_agent("restart", newer)
	testing.expect(t, !ok && strings.contains(detail, "bootstrap failed"), detail)
	testing.expect_value(t, host.closes, 1)
	testing.expect_value(t, host.spawns, 0)
	testing.expect_value(t, bridge_agent_instance_run_count(id), 8)
	testing.expect(t, !hint_route_test_seen(room, citation), "a fresh launch forgets the hints its predecessor was shown")
}
