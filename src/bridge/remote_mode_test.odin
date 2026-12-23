#+build !windows
package main

// C3.1: remote mode bootstrap values, PID 1 spawn, publish hook and drain (plan rev 3
// §3.1, §3.2, §3.7). The full container stop (podman stop -> PID 1 -> drain -> exit 0)
// is C3.5's harness test; here each piece is tested on its own.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
RM_BOOT :: Remote_Boot{
	owner = "usr_rm", hub_url = "https://hub.example", state_url = "https://rb.example/v1/c/usr_rm/state",
	state_token = "statetok-1234", boot_token = "boottok-5678", start_id = "start-1", state_secret = "secret-9",
	pair_code = "PAIRCODE", pair_salt = "salt",
}

@(test)
remote_boot_values_round_trip_and_refuse_bad_input :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	data, ok := remote_boot_encode(RM_BOOT)
	testing.expect(t, ok)
	got, valid := remote_boot_decode(data)
	testing.expect(t, valid && got == RM_BOOT, "round trip")
	bad := RM_BOOT
	bad.state_token = "a\nHEIMDALL_HUB_URL=https://evil"
	_, ok = remote_boot_encode(bad)
	testing.expect(t, !ok, "a newline in a value is refused")
	_, valid = remote_boot_decode(transmute([]byte)string("HEIMDALL_OTHER=x\n"))
	testing.expect(t, !valid, "unknown name refused")
	_, valid = remote_boot_decode(transmute([]byte)string("HEIMDALL_REMOTE_OWNER=usr\n"))
	testing.expect(t, !valid, "missing required values refused")
}

@(test)
remote_agents_never_see_bootstrap_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env := []string{
		"PATH=/usr/bin", "HOME=/home/heimdall",
		"HEIMDALL_PAIR_CODE=x", "HEIMDALL_PAIR_SALT=x", "HEIMDALL_PAIR_ANYTHING=x",
		"HEIMDALL_STATE_URL=x", "HEIMDALL_STATE_TOKEN=x", "HEIMDALL_STATE_SECRET=x",
		"HEIMDALL_BOOT_TOKEN=x", "HEIMDALL_START_ID=x", "HEIMDALL_REMOTE_OWNER=x", "HEIMDALL_HUB_URL=x",
	}
	out := bridge_agent_env_strip(env, nil)
	testing.expect_value(t, len(out), 2)
	for e in out do testing.expect(t, !strings.has_prefix(e, "HEIMDALL_"), e)
}

@(test)
remote_entry_child_env_is_clean :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	env := []string{"PATH=/usr/bin", "HEIMDALL_STATE_TOKEN=x", "HEIMDALL_PAIR_CODE=y", "HEIMDALL_REMOTE_BOOT_FD=9", "TERM=xterm"}
	out := remote_entry_child_env(env)
	testing.expect_value(t, len(out), 3)
	testing.expect_value(t, out[2], "HEIMDALL_REMOTE_BOOT_FD=3")
}

// The bridge process remote-entry starts has no bootstrap value in its environment
// (what /proc/<pid>/environ shows) and reads them on fd 3. The child here is a shell
// that dumps its environment and fd 3.
@(test)
remote_bridge_environ_holds_no_bootstrap_value_after_start :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/remote-entry-%d-%d", os.get_env("HOME", context.temp_allocator), os.get_pid(), time.to_unix_nanoseconds(time.now()))
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	out := fmt.tprintf("%s/env", dir)
	parent_env := []string{"PATH=/usr/bin:/bin", fmt.tprintf("OUT=%s", out)}
	for name in REMOTE_BOOT_VARS do parent_env = append_elem(parent_env, fmt.tprintf("%s=leak-%s", name, name))
	payload, _ := remote_boot_encode(RM_BOOT)
	child_env := remote_entry_child_env(parent_env)
	pid, err := remote_entry_spawn("/bin/sh", []string{"/bin/sh", "-c", `env > "$OUT"; cat <&3 > "$OUT.boot"`}, child_env, payload)
	testing.expect_value(t, err, "")
	status: c.int
	for posix.waitpid(pid, &status, {}) == -1 && posix.errno() == .EINTR {}
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "child ran")
	env_dump, _ := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, !strings.contains(string(env_dump), "leak-"), "no bootstrap value in the child's environment")
	for name in REMOTE_BOOT_VARS do testing.expect(t, !strings.contains(string(env_dump), name), name)
	testing.expect(t, strings.contains(string(env_dump), "HEIMDALL_REMOTE_BOOT_FD=3"), "fd marker present")
	boot_dump, _ := os.read_entire_file(fmt.tprintf("%s.boot", out), context.temp_allocator)
	got, valid := remote_boot_decode(boot_dump)
	testing.expect(t, valid && got == RM_BOOT, "values delivered on fd 3")
}

@(private = "file")
append_elem :: proc(s: []string, v: string) -> []string {
	out := make([]string, len(s) + 1, context.temp_allocator)
	copy(out, s)
	out[len(s)] = v
	return out
}

@(test)
remote_pid1_env_values_are_overwritten :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	entries := []string{"PATH=/usr/bin", "HEIMDALL_STATE_TOKEN=supersecret", "HEIMDALL_PAIR_CODE=ABCD", "TERM=xterm"}
	block := make([]cstring, len(entries) + 1)
	for e, i in entries do block[i] = strings.clone_to_cstring(e)
	remote_entry_wipe_environ(raw_data(block))
	testing.expect_value(t, string(block[0]), "PATH=/usr/bin")
	testing.expect_value(t, string(block[1]), "HEIMDALL_STATE_TOKEN=")
	testing.expect_value(t, string(block[2]), "HEIMDALL_PAIR_CODE=")
	testing.expect_value(t, string(block[3]), "TERM=xterm")
	// The bytes after '=' are zeroed in place, not just cut short.
	raw := ([^]u8)(block[1])
	for i in len("HEIMDALL_STATE_TOKEN=") ..< len(entries[1]) do testing.expect_value(t, raw[i], u8(0))
}

// SIGTERM to PID 1 reaches the bridge, which exits; PID 1 reports its status.
@(test)
remote_pid1_forwards_sigterm_to_the_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	payload, _ := remote_boot_encode(RM_BOOT)
	pid, err := remote_entry_spawn("/bin/sh", []string{"/bin/sh", "-c", `trap 'exit 0' TERM; while :; do sleep 0.05; done`}, []string{"PATH=/usr/bin:/bin"}, payload)
	testing.expect_value(t, err, "")
	time.sleep(200 * time.Millisecond)
	posix.kill(pid, .SIGTERM) // what remote_entry_forward does with the stored pid
	started := time.tick_now()
	status: c.int
	for posix.waitpid(pid, &status, {}) == -1 && posix.errno() == .EINTR {}
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "the bridge exited 0 on SIGTERM")
	testing.expect(t, time.tick_since(started) < 2 * time.Second, "promptly")
}

// ---- Publish hook -------------------------------------------------------------------

@(private = "file")
rm_dirty_at_commit: int // 1 = clean at commit, 2 = dirty at commit

@(test)
remote_save_after_refresh_publish_never_inside_commit_pair :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	f := cs_setup("rm"); defer cs_teardown(f)
	saved_active := sync.atomic_load(&bridge_remote_active)
	saved_ready := sync.atomic_load(&bridge_remote_state_ready)
	saved_saver := bridge_remote_saver
	defer {sync.atomic_store(&bridge_remote_active, saved_active); sync.atomic_store(&bridge_remote_state_ready, saved_ready); bridge_remote_saver = saved_saver}
	bridge_remote_saver = {}
	sync.atomic_store(&bridge_remote_active, true)
	sync.atomic_store(&bridge_remote_state_ready, true) // state restored: saves apply (C3.2 gates them on it)
	rm_dirty_at_commit = 0
	f.env.commit_pair = proc(path, refresh_path, api, bridge_id: string, cred: Bridge_Enroll_Credential) -> bool {
		rm_dirty_at_commit = 2 if remote_state_saver_dirty(&bridge_remote_saver) else 1
		return bridge_refresh_pair_commit(path, refresh_path, api, bridge_id, cred)
	}
	cs_advance(3_600_000, 3_600_000) // past expiry: a refresh is due
	outcome, _ := cs_drive(f)
	testing.expect_value(t, outcome, Bridge_Renewal_Outcome.Published)
	testing.expect_value(t, rm_dirty_at_commit, 1) // the commit ran before any save trigger
	testing.expect(t, remote_state_saver_dirty(&bridge_remote_saver), "a save is due after the publish")
	// Outside remote mode the hook does nothing.
	bridge_remote_saver = {}
	sync.atomic_store(&bridge_remote_active, false)
	bridge_refresh_after_publish()
	testing.expect(t, !remote_state_saver_dirty(&bridge_remote_saver), "no save outside remote mode")
}

// ---- Drain --------------------------------------------------------------------------

@(private = "file")
Drain_Log :: struct {
	steps:      [dynamic]string,
	agent_ms:   int,
	save_ms:    int,
	save_ok:    bool,
}

@(test)
remote_sigterm_drain_stops_work_then_agents_then_saves_within_budget :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	saved_ready := sync.atomic_load(&bridge_remote_state_ready)
	defer sync.atomic_store(&bridge_remote_state_ready, saved_ready)
	sync.atomic_store(&bridge_remote_state_ready, true)
	log := Drain_Log{save_ok = true}
	deps := Remote_Drain_Deps{
		ctx = &log,
		stop_work = proc(ctx: rawptr) {append(&(^Drain_Log)(ctx).steps, "stop_work")},
		stop_renewals = proc(ctx: rawptr, wait_ms: int) -> bool {append(&(^Drain_Log)(ctx).steps, "stop_renewals"); return true},
		stop_agents = proc(ctx: rawptr, grace_ms: int) -> (int, int) {
			l := (^Drain_Log)(ctx); append(&l.steps, "stop_agents"); l.agent_ms = grace_ms
			return 2, 0
		},
		save = proc(ctx: rawptr, budget_ms: int) -> bool {
			l := (^Drain_Log)(ctx); append(&l.steps, "save"); l.save_ms = budget_ms
			return l.save_ok
		},
	}
	r := remote_drain(deps)
	testing.expect_value(t, len(log.steps), 4)
	testing.expect(t, log.steps[0] == "stop_work" && log.steps[1] == "stop_renewals" && log.steps[2] == "stop_agents" && log.steps[3] == "save", "order")
	testing.expect(t, r.saved && r.stopped == 2, "saved, agents stopped")
	// Budget: agents 5 s + save 8 s fit the Worker's 30 s deadline with the WIP steps
	// (3 s + until t = 18 s) that C3.6 adds.
	testing.expect_value(t, log.agent_ms, 5_000)
	testing.expect_value(t, log.save_ms, 8_000)
	testing.expect(t, log.agent_ms + log.save_ms < 30_000, "inside the deadline")
}

@(test)
remote_no_agent_launch_while_draining :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	saved := sync.atomic_load(&bridge_remote_draining)
	defer sync.atomic_store(&bridge_remote_draining, saved)
	sync.atomic_store(&bridge_remote_draining, true)
	ok, detail, _ := bridge_runtime_launch_agent_pty_host("cmd", "inst_x", "/nonexistent", "", "claude", "m", "", "x", 1)
	testing.expect(t, !ok && detail == "remote bridge is stopping", detail)
}
