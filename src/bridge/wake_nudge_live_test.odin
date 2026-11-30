#+build !windows
package main

// T8: a wake_agent run[] entry marked deliver="nudge" for a child that is
// confirmed live on the same generation keeps the process: the bridge rewrites
// TASK.md and types a `lease next` line instead of killing and re-bootstrapping.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"

@(test)
test_wake_nudge_line_names_lease_and_lease_next :: proc(t: ^testing.T) {
	work := bridge_wake_nudge_line("lease_1", "task_1", "worker")
	defer delete(work)
	testing.expect(t, strings.contains(work, "lease_1") && strings.contains(work, "task_1") && strings.contains(work, "ham-ctl lease next") && strings.contains(work, "work lease"), work)
	review := bridge_wake_nudge_line("lease_2", "task_2", "reviewer")
	defer delete(review)
	testing.expect(t, strings.contains(review, "review lease") && strings.contains(review, "TASK.md"), review)
	testing.expect(t, !strings.contains(review, "\n"), "one line")
}

// Without a persisted generation the nudge path declines, so the handler
// falls back to a full launch — no daemon is contacted.
@(test)
test_wake_nudge_declines_without_persisted_generation :: proc(t: ^testing.T) {
	testing.expect(t, bridge_wake_nudge_live_child("t8_nudge_never_launched", "task", "worker", "lease", 3, "{}") == .Unavailable, "no persisted generation → launch")
	testing.expect(t, bridge_wake_nudge_live_child("t8_nudge_never_launched", "task", "worker", "lease", 0, "{}") == .Unavailable, "no generation → launch")
}

@(test)
test_wake_nudge_live_child_keeps_process_and_refreshes_task_md :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	launches := bridge_runtime_test_isolate_launches()
	defer bridge_runtime_test_restore_launches(launches)
	context.allocator = runtime.heap_allocator()
	id := "t8_wake_nudge_live"
	was_started := sync.atomic_exchange(&bridge_startup_worker_started, true)
	defer sync.atomic_store(&bridge_startup_worker_started, was_started)
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = id, token_hash = "t8-nudge-token", instance_token = "hit_t8_wake_nudge_live", role = .Agent, run_count = 4}
	sync.mutex_lock(&bridge_local_token_mutex)
	saved_records := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
	append(&bridge_local_token_records, rec)
	sync.mutex_unlock(&bridge_local_token_mutex)
	defer {
		sync.mutex_lock(&bridge_local_token_mutex)
		delete(bridge_local_token_records)
		bridge_local_token_records = saved_records
		sync.mutex_unlock(&bridge_local_token_mutex)
	}
	root := fmt.tprintf("/tmp/ham-t8-nudge-run-%d", os.get_pid())
	saved_run_dir := bridge_config.local_endpoint_run_dir
	bridge_config.local_endpoint_run_dir = root
	defer bridge_config.local_endpoint_run_dir = saved_run_dir
	run_dir := bridge_runtime_default_run_dir(id)
	defer delete(run_dir)
	_ = bridge_make_directory_all(run_dir)
	task_md := fmt.tprintf("%s/TASK.md", run_dir)
	defer {
		_ = os.remove(task_md)
		_ = os.remove(run_dir)
		_ = os.remove(fmt.tprintf("%s/instances", root))
		_ = os.remove(root)
	}
	bridge_runtime_record_launch(Bridge_Runtime_Launch{agent_instance_id = id, run_dir = run_dir})
	defer bridge_runtime_remove_launch(id)
	// The nudge goes through the durable inbox (delivered at a trusted idle).
	bridge_inbox_forget_all()
	defer bridge_inbox_forget_all()
	prev_data := bridge_config.data_dir
	notice_dir := fmt.aprintf("%s/.cache/heimdall-tests/wake-nudge-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	bridge_config.data_dir = notice_dir
	defer { bridge_config.data_dir = prev_data; os.remove_all(notice_dir); delete(notice_dir) }
	bridge_runtime_set_status(id, "running", "idle")
	defer bridge_runtime_set_status(id, "stopped", "idle")
	wake_test_trusted_idle(id)

	path := fmt.aprintf("/tmp/ham-t8-nudge-%d.sock", os.get_pid())
	defer delete(path)
	_ = posix.unlink(cstring(raw_data(path)))
	defer _ = posix.unlink(cstring(raw_data(path)))
	listener := posix.socket(.UNIX, .STREAM)
	if !testing.expect(t, listener >= 0) do return
	defer posix.close(listener)
	addr: posix.sockaddr_un
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sun_len = c.uchar(size_of(addr))
	}
	addr.sun_family = .UNIX
	for ch, i in path do addr.sun_path[i] = c.char(ch)
	if !testing.expect(t, posix.bind(listener, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK) do return
	if !testing.expect(t, posix.listen(listener, 8) == .OK) do return
	Server :: struct {
		listener: posix.FD,
		pings, queries, inputs, keys, unexpected: int,
		stop: bool, // set by the test once the handler returned; the server never gives up on a slow client
		typed: [dynamic]byte,
	}
	server := Server{listener = listener}
	defer delete(server.typed)
	worker := thread.create_and_start_with_data(&server, proc(data: rawptr) {
		context.allocator = runtime.heap_allocator()
		s := (^Server)(data)
		for !sync.atomic_load(&s.stop) {
			pfd := posix.pollfd{fd = s.listener, events = {.IN}}
			if posix.poll(&pfd, 1, 50) <= 0 do continue
			fd := posix.accept(s.listener, nil, nil)
			if fd < 0 do continue
			request, ok := pty_host_read_frame(fd)
			if !ok || len(request) == 0 { posix.close(fd); continue }
			payload := make([dynamic]byte)
			reply_needed := true
			switch request[0] {
			case PTY_HOST_T_PING:
				s.pings += 1
				append(&payload, PTY_HOST_T_PONG)
			case PTY_HOST_T_STARTUP_LAUNCH:
				s.queries += 1
				off := 1
				iid, iok := pty_host_get_str(request, &off)
				key, kok := pty_host_get_str(request, &off)
				if !iok || !kok { posix.close(fd); continue }
				append(&payload, PTY_HOST_T_STARTUP_LAUNCH_REPLY)
				pty_host_put_str(&payload, iid)
				pty_host_put_i32(&payload, 321 if key == "t8-nudge-token" else 0)
				pty_host_put_str(&payload, key)
				delete(iid); delete(key)
			case PTY_HOST_T_INPUT:
				s.inputs += 1
				off := 1
				iid, iok := pty_host_get_str(request, &off)
				if iok {
					append(&s.typed, ..request[off:])
					delete(iid)
				}
				reply_needed = false
			case PTY_HOST_T_KEY:
				s.keys += 1
				reply_needed = false
			case:
				s.unexpected += 1
				append(&payload, PTY_HOST_T_ERROR)
				pty_host_put_str(&payload, "t8_wake_nudge_live")
				pty_host_put_str(&payload, "unexpected operation")
			}
			if reply_needed {
				reply := pty_host_frame(payload[:])
				_ = pty_host_send_all(fd, reply)
				delete(reply)
			}
			delete(request); delete(payload)
			posix.close(fd)
		}
	})
	defer thread.destroy(worker)
	pty_host_test_swap := pty_host_test_install_socket(path)
	defer pty_host_test_restore_socket(pty_host_test_swap)

	pack := `{"task_id":"task_t8","attempt_no":2,"task":{"title":"T8 nudge"},"brief":{"goal":"NUDGE_GOAL","acceptance":["a"]}}`
	wake := strings.concatenate({
		`{"type":"wake_agent","chain_id":"chain_t8","payload":{"run":[{"agent_instance_id":"`, id,
		`","task_id":"task_t8","role":"worker","lease_id":"lease_t8","run_count":4,"deliver":"nudge","pack":`, pack,
		`}],"stop":[]}}`,
	})
	defer delete(wake)
	bridge_hub_handle_wake_agent(nil, wake)
	wake_test_trusted_idle(id)
	bridge_task_notice_tick(bridge_runtime_now_ms()+BRIDGE_TASK_NOTICE_WINDOW_MS)
	launch, has := bridge_runtime_get_launch(id)
	testing.expect(t, has && launch.role == "worker", "launch record kept, role refreshed")
	// Model the state after restart: the token and live daemon survived, and
	// adoption restored runtime readiness but not the in-memory launch record.
	bridge_runtime_remove_launch(id)
	bridge_runtime_set_status(id, "running", "idle")
	wake_test_trusted_idle(id)
	_ = os.remove(task_md)
	bridge_hub_handle_wake_agent(nil, wake)
	wake_test_trusted_idle(id)
	bridge_task_notice_tick(bridge_runtime_now_ms()+BRIDGE_TASK_NOTICE_WINDOW_MS)
	snapshot, _ := bridge_runtime_instance_snapshot(id)
	testing.expect(t, snapshot.runtime_status == "running" && snapshot.start_success_seen, "same-generation wake preserves readiness")
	sync.atomic_store(&server.stop, true)
	thread.join(worker)

	testing.expect_value(t, server.unexpected, 0) // no close / spawn: the child is kept
	testing.expect_value(t, server.queries, 2)
	testing.expect(t, server.inputs >= 2 && server.keys >= 2, "typed and submitted before and after losing the launch record")
	typed := string(server.typed[:])
	testing.expect(t, strings.contains(typed, "ham-ctl lease next") && strings.contains(typed, "lease_t8"), typed)
	md, read_err := os.read_entire_file(task_md, context.allocator)
	if testing.expect(t, read_err == nil, "TASK.md refreshed from the pack") {
		testing.expect(t, strings.contains(string(md), "NUDGE_GOAL"), string(md))
		delete(md)
	}
	sync.mutex_lock(&bridge_local_token_mutex)
	testing.expect_value(t, bridge_local_token_records[0].invalidated_at_unix_ms, 0) // token not rotated
	sync.mutex_unlock(&bridge_local_token_mutex)
}

// wake_test_trusted_idle records a pane-diff idle (a trusted idle source) for
// an instance, as the activity detector would.
wake_test_trusted_idle :: proc(id: string) {
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	for &inst in bridge_runtime_instances do if inst.agent_instance_id == id {
		inst.runtime_transport = pty_agent_runtime.transport
		inst.activity_status = "idle"
		inst.activity_source = "pane_diff"
		inst.activity_source_kind = .Pane_Diff
		// After any typing so far: the typed turn has been seen.
		inst.activity_updated_unix_ms = bridge_runtime_now_ms() + 1
		inst.pty_process_alive = true
		inst.start_success_seen = true
	}
}
