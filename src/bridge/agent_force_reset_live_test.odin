#+build linux
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// Real ham-pty-host and real children that ignore SIGTERM. Opt in like the
// other live test, with a test-owned daemon binary in HEIMDALL_HAM_PTY_HOST_BIN.
when #config(HEIMDALL_PTY_LIVENESS_LIVE_TEST, false) {
	@(test)
	test_force_reset_kills_a_real_child_the_probe_cannot_bind :: proc(t: ^testing.T) {
		sync.mutex_lock(&bridge_test_config_mutex)
		defer sync.mutex_unlock(&bridge_test_config_mutex)
		bin := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator)
		if !testing.expect(t, strings.has_prefix(bin, "/") && os.exists(bin), "set the absolute fixture daemon binary") do return
		dir := fmt.tprintf("/tmp/ham-force-live-%d-%d", os.get_pid(), time.tick_now()._nsec)
		if !testing.expect(t, os.make_directory(dir, {.Read_User, .Write_User, .Execute_User}) == nil) do return
		defer _ = os.remove_all(dir)
		prev_config := bridge_config
		bridge_config.local_endpoint_run_dir, bridge_config.daemon_id, bridge_config.data_dir = dir, "force-fixture", dir
		defer bridge_config = prev_config
		prev_tokens := bridge_local_token_records
		bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record)
		defer bridge_local_token_records = prev_tokens
		socket := pty_host_socket_path()
		swap := pty_host_test_install_socket(socket)
		defer pty_host_test_restore_socket(swap)
		daemon, spawn_err := os.process_start({command = {bin, "daemon", "--socket", socket}, env = {fmt.tprintf("HOME=%s", dir), "PATH=/usr/bin:/bin"}})
		if !testing.expect(t, spawn_err == nil, "could not start fixture daemon") do return
		daemon_up := true
		defer if daemon_up { _ = os.process_kill(daemon); _, _ = os.process_wait(daemon) }
		ready := false
		for deadline := time.tick_now()._nsec + i64(5 * time.Second); time.tick_now()._nsec < deadline; {
			if bridge_pty_host_ping(socket) { ready = true; break }
			time.sleep(10 * time.Millisecond)
		}
		if !testing.expect(t, ready, "private daemon failed to answer") do return

		start_child :: proc(t: ^testing.T, socket, dir, id: string, pipe := false) -> (pid: i32, ok: bool) {
			ready_path := fmt.tprintf("%s/%s-ready", dir, id)
			argv := []string{"/bin/sh", "-c", "trap '' TERM HUP; : > \"$1\"; while :; do sleep 1; done", "fixture", ready_path}
			env := [][2]string{{"PATH", "/usr/bin:/bin"}, {"HOME", dir}, {"HEIMDALL_AGENT_INSTANCE_ID", id}}
			if pipe {
				reply, sent := pty_host_spawn_pipe(socket, {mode = .Pipe, instance = id, argv = argv, env = env, cwd = dir, has_cwd = true})
				pid, ok = reply.pid, sent && reply.kind == .Spawned
				pty_host_reply_delete(reply)
			} else {
				pid, ok = bridge_pty_host_spawn(socket, {instance = id, argv = argv, env = env, cwd = dir, has_cwd = true})
			}
			for deadline := time.tick_now()._nsec + i64(2 * time.Second); ok && !os.exists(ready_path) && time.tick_now()._nsec < deadline; do time.sleep(10 * time.Millisecond)
			ok = ok && os.exists(ready_path)
			return
		}
		// 1. Listed PTY and pipe (ACP) children whose run the Bridge never recorded.
		for pipe in ([]bool{false, true}) {
			id := "inst_force_live_pipe" if pipe else "inst_force_live_pty"
			pid, spawned := start_child(t, socket, dir, id, pipe)
			if !testing.expectf(t, spawned, "%s: spawn a child that ignores SIGTERM", id) do return
			identity := bridge_agent_process_os_read(pid).identity
			started := time.tick_now()
			result := bridge_agent_force_reset(id, 4)
			testing.expectf(t, result.ok && result.outcome == contracts.FORCE_RESET_KILLED && result.pid == pid, "%s: ok=%v outcome=%s pid=%d %s %s", id, result.ok, result.outcome, result.pid, result.cause, result.message)
			testing.expect_value(t, bridge_agent_process_match(identity, bridge_agent_process_os_read(pid)), Bridge_Agent_Process_State.Gone)
			testing.expect_value(t, bridge_instance_probe(id).state, "absent")
			testing.expect(t, time.tick_since(started) < 8 * time.Second)
			again := bridge_agent_force_reset(id, 4)
			testing.expect(t, again.ok && again.outcome == contracts.FORCE_RESET_ALREADY_ABSENT, again.message)
			// The entry is cleared: a new child can be registered under the id.
			_ = os.remove(fmt.tprintf("%s/%s-ready", dir, id))
			second, respawned := start_child(t, socket, dir, id, pipe)
			testing.expectf(t, respawned && second != pid, "%s: a new run starts", id)
			testing.expect(t, bridge_agent_force_reset(id, 5).ok)
		}
		// 2. Daemon killed, children survive it. A recorded one is reaped, and so
		// is an unrecorded one that still carries the instance id.
		known, stray := "inst_force_live_orphan", "inst_force_live_stray"
		known_pid, known_ok := start_child(t, socket, dir, known, true)
		stray_pid, stray_ok := start_child(t, socket, dir, stray, true)
		if !testing.expect(t, known_ok && stray_ok) do return
		token := bridge_agent_token_issue(known, "fixture~epoch", .Agent, 6)
		rec, _ := bridge_agent_token_verify(token.plaintext_token)
		bridge_agent_remember_process(known, rec.token_hash, known_pid)
		known_identity := bridge_agent_previous_process(known, 6)
		stray_identity := bridge_agent_process_os_read(stray_pid).identity
		defer _ = bridge_agent_process_kill_orphan(stray_identity)
		defer _ = bridge_agent_process_kill_orphan(known_identity)
		_ = os.process_kill(daemon)
		_, _ = os.process_wait(daemon)
		daemon_up = false
		if !testing.expect(t, bridge_agent_process_match(known_identity, bridge_agent_process_os_read(known_pid)) == .Alive, "the fixture child outlives its daemon") do return
		orphan := bridge_agent_force_reset(known, 6)
		testing.expectf(t, orphan.ok && orphan.outcome == contracts.FORCE_RESET_KILLED, "orphan: %s %s", orphan.cause, orphan.message)
		testing.expect_value(t, bridge_agent_process_match(known_identity, bridge_agent_process_os_read(known_pid)), Bridge_Agent_Process_State.Gone)
		// Force ends a process carrying the instance id even when no run recorded it.
		stray_reset := bridge_agent_force_reset(stray, 6)
		testing.expectf(t, stray_reset.ok && stray_reset.outcome == contracts.FORCE_RESET_KILLED && stray_reset.pid == stray_pid, "stray: ok=%v outcome=%s pid=%d warning=%s", stray_reset.ok, stray_reset.outcome, stray_reset.pid, stray_reset.warning)
		testing.expect_value(t, bridge_agent_process_match(stray_identity, bridge_agent_process_os_read(stray_pid)), Bridge_Agent_Process_State.Gone)
	}
}
