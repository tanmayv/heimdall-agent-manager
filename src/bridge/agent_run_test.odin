#+build !windows
package main

// Phase 2 agent_run tests. Each case owns a private data dir and installs a FAKE
// process backend, so no test spawns, signals or lists a real ham-pty-host (see
// pty_host_test_fence_test.odin for why that matters). The 30s sweep thread is never
// started; tests call agent_run_sweep_now with an injected clock instead.
//
// Contracts covered:
//   - routing: every agent.run.* method is bridge-local (no Hub relay route);
//   - start -> exit -> wait returns the exit code and the 200/100 tail;
//   - register-before-check: an exit before the wait and an exit during it are both seen;
//   - a waiter whose caller hangs up flips the live run to notify_on_exit, and the
//     exit then reaches the agent through the durable outbox;
//   - kill (SIGTERM path) and the 30-minute cap (enforced by the sweep, timed_out);
//   - terminal runs leave RAM after 5 minutes and stay readable from disk;
//   - log tail/page read a bounded window and still return the right lines;
//   - restart recovery: dead pid -> failed_bridge_restart + notice; live -> adopted;
//   - ledger: inline prune (45m remote expiry, 5d TTL, 256 cap) and mtime sweep;
//   - cross-bridge run ids and other agents' runs are refused.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

AR_TEST_BRIDGE :: "brg_0123456789abcdef"
AR_TEST_AGENT :: "inst_ar_test_agent"
AR_MIN_MS :: i64(60 * 1000)

// ---- fake backend ----------------------------------------------------------------

@(private = "file")
Ar_Fake :: struct {
	mu:            sync.Mutex,
	spawns:        int,
	spawn_fail:    bool,
	signals:       [dynamic]u8,
	signal_result: Pty_Host_Signal_Result,
	signal_code:   i32,
	roster:        map[string]Agent_Run_Probe,
	pid_alive:     bool,
	notify_ok:     bool,
	notices:       [dynamic]string, // "<agent>|<run_id>"
}

@(private = "file")
_ar_fake: Ar_Fake

@(private = "file")
_ar_heap :: proc() -> runtime.Allocator { return runtime.default_allocator() }

@(private = "file")
_ar_fake_reset :: proc() {
	sync.mutex_lock(&_ar_fake.mu)
	defer sync.mutex_unlock(&_ar_fake.mu)
	for n in _ar_fake.notices do delete(n, _ar_heap())
	delete(_ar_fake.notices)
	delete(_ar_fake.signals)
	for k in _ar_fake.roster do delete(k, _ar_heap())
	delete(_ar_fake.roster)
	_ar_fake.notices = make([dynamic]string, _ar_heap())
	_ar_fake.signals = make([dynamic]u8, _ar_heap())
	_ar_fake.roster = make(map[string]Agent_Run_Probe, allocator = _ar_heap())
	_ar_fake.spawns = 0
	_ar_fake.spawn_fail = false
	_ar_fake.signal_result = .Delivered
	_ar_fake.signal_code = 0
	_ar_fake.pid_alive = false
	_ar_fake.notify_ok = true
}

@(private = "file")
_ar_fake_set_roster :: proc(run_id: string, p: Agent_Run_Probe) {
	sync.mutex_lock(&_ar_fake.mu)
	defer sync.mutex_unlock(&_ar_fake.mu)
	_ar_fake.roster[strings.clone(run_id, _ar_heap())] = p
}

@(private = "file")
_ar_fake_notice_count :: proc() -> int {
	sync.mutex_lock(&_ar_fake.mu)
	defer sync.mutex_unlock(&_ar_fake.mu)
	return len(_ar_fake.notices)
}

@(private = "file")
_ar_fake_signals :: proc() -> []u8 {
	sync.mutex_lock(&_ar_fake.mu)
	defer sync.mutex_unlock(&_ar_fake.mu)
	return slice_clone_u8(_ar_fake.signals[:])
}

@(private = "file")
slice_clone_u8 :: proc(s: []u8) -> []u8 {
	out := make([]u8, len(s), context.temp_allocator)
	copy(out, s)
	return out
}

AR_FAKE_BACKEND :: Agent_Run_Backend{
	spawn = proc(run_id, cmd, cwd, tee_path: string) -> (int, bool, string) {
		sync.mutex_lock(&_ar_fake.mu)
		defer sync.mutex_unlock(&_ar_fake.mu)
		if _ar_fake.spawn_fail do return 0, false, strings.clone("fake spawn refused")
		_ar_fake.spawns += 1
		// The daemon creates the tee file as the child starts writing.
		_ = os.write_entire_file(tee_path, []byte{})
		return 4242, true, ""
	},
	signal = proc(run_id: string, sig: u8) -> (Pty_Host_Signal_Result, i32) {
		sync.mutex_lock(&_ar_fake.mu)
		defer sync.mutex_unlock(&_ar_fake.mu)
		append(&_ar_fake.signals, sig)
		return _ar_fake.signal_result, _ar_fake.signal_code
	},
	probe = proc(run_ids: []string, out: []Agent_Run_Probe) -> bool {
		sync.mutex_lock(&_ar_fake.mu)
		defer sync.mutex_unlock(&_ar_fake.mu)
		for id, i in run_ids do out[i] = _ar_fake.roster[id] or_else Agent_Run_Probe{}
		return true
	},
	pid_alive = proc(pid: int) -> bool {
		sync.mutex_lock(&_ar_fake.mu)
		defer sync.mutex_unlock(&_ar_fake.mu)
		return _ar_fake.pid_alive
	},
	notify = proc(agent_instance_id, run_id, notice: string) -> bool {
		sync.mutex_lock(&_ar_fake.mu)
		defer sync.mutex_unlock(&_ar_fake.mu)
		if !_ar_fake.notify_ok do return false
		append(&_ar_fake.notices, strings.concatenate({agent_instance_id, "|", run_id}, _ar_heap()))
		return true
	},
}

// ---- per-case environment ------------------------------------------------------

@(private = "file")
Ar_Env :: struct {
	root:           string,
	dir:            string, // <root>/agent_runs
	saved_data_dir: string,
	saved_daemon:   string,
	saved_backend:  Agent_Run_Backend,
	saved_grace:    int,
	saved_auto:     bool,
}

// _ar_begin takes the package config lock for the whole case and points the bridge
// at a private, per-process data dir.
@(private = "file")
_ar_begin :: proc(name: string) -> Ar_Env {
	sync.mutex_lock(&bridge_test_config_mutex)
	env: Ar_Env
	env.root = fmt.aprintf("/tmp/ham-agent-run-%d-%s", os.get_pid(), name)
	_ = os.remove_all(env.root)
	_ = os.make_directory_all(env.root)
	env.dir = agent_run_dir(env.root)
	env.saved_data_dir = bridge_config.data_dir
	env.saved_daemon = bridge_config.daemon_id
	env.saved_backend = agent_run_backend
	env.saved_grace = agent_run_kill_grace_ms
	env.saved_auto = agent_run_sweep_autostart
	bridge_config.data_dir = env.root
	bridge_config.daemon_id = AR_TEST_BRIDGE
	agent_run_backend = AR_FAKE_BACKEND
	agent_run_kill_grace_ms = 0
	agent_run_sweep_autostart = false
	agent_run_store_reset()
	_ar_fake_reset()
	return env
}

@(private = "file")
_ar_end :: proc(t: ^testing.T, env: ^Ar_Env) {
	testing.expect(t, agent_run_kill_workers_wait(), "kill workers finished")
	agent_run_store_reset()
	agent_run_backend = env.saved_backend
	agent_run_kill_grace_ms = env.saved_grace
	agent_run_sweep_autostart = env.saved_auto
	bridge_config.data_dir = env.saved_data_dir
	bridge_config.daemon_id = env.saved_daemon
	_ = os.remove_all(env.root)
	delete(env.root)
	delete(env.dir)
	_ar_fake_reset()
	sync.mutex_unlock(&bridge_test_config_mutex)
}

@(private = "file")
_ar_start :: proc(t: ^testing.T, env: ^Ar_Env, background := false, timeout_ms: i64 = 0, now: i64 = 0) -> string {
	n := now if now > 0 else bridge_now_unix_ms()
	id, pid, err := agent_run_start(AR_TEST_AGENT, "echo hi", env.root, "lbl", background, timeout_ms, n)
	testing.expectf(t, err.code == "", "start failed: %s %s", err.code, err.message)
	if err.message != "" do delete(err.message)
	testing.expect_value(t, pid, 4242)
	return id
}

@(private = "file")
_ar_write_output :: proc(env: ^Ar_Env, run_id: string, lines: int, prefix := "line") {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for i in 1 ..= lines do fmt.sbprintf(&b, "%s %d\r\n", prefix, i)
	path := agent_run_file_path(env.dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(path)
	_ = os.write_entire_file(path, transmute([]byte)strings.to_string(b))
}

@(private = "file")
_ar_status :: proc(run_id: string) -> Agent_Run_Status {
	r, ok := agent_run_lookup(run_id)
	if !ok do return .Failed
	defer agent_run_free(r)
	return r.status
}

@(private = "file")
_ar_rec :: proc(agent := AR_TEST_AGENT) -> Bridge_Local_Agent_Token_Record {
	return Bridge_Local_Agent_Token_Record{agent_instance_id = agent, role = .Agent}
}

// ---- routing ------------------------------------------------------------------

@(test)
agent_run_methods_are_bridge_local_with_no_hub_route :: proc(t: ^testing.T) {
	for m in ([]string{"agent.run.start", "agent.run.wait", "agent.run.status", "agent.run.log", "agent.run.list", "agent.run.kill"}) {
		route := bridge_agent_route(m, "{}")
		testing.expectf(t, route.kind == .Local, "%s must be served locally (0 Hub calls), got %v", m, route.kind)
		testing.expectf(t, len(route.path) == 0, "%s must not name a Hub path", m)
		testing.expectf(t, bridge_agent_method_allowed(m), "%s must be allowlisted", m)
	}
}

// ---- ids ----------------------------------------------------------------------------

@(test)
agent_run_ids_route_to_their_bridge :: proc(t: ^testing.T) {
	id := agent_run_new_id(AR_TEST_BRIDGE)
	defer delete(id)
	hex, ok := agent_run_id_bridge_hex(id)
	testing.expect(t, ok, "a minted id is well-formed")
	testing.expect_value(t, hex, "0123456789abcdef")
	testing.expect_value(t, len(id), len("run_0123456789abcdef_") + 12)
	other := agent_run_new_id(AR_TEST_BRIDGE)
	defer delete(other)
	testing.expect(t, other != id, "ids are random")
	for bad in ([]string{"", "run_x", "run_0123456789abcdef_../../etc", "sh_0123456789abcdef_0123456789ab", "run_0123456789ABCDEF_0123456789ab"}) {
		_, valid := agent_run_id_bridge_hex(bad)
		testing.expectf(t, !valid, "%q must be rejected (it would be used in a path)", bad)
	}
}

// ---- start / exit / wait -------------------------------------------------------------

@(test)
agent_run_foreground_wait_returns_exit_code_and_tail :: proc(t: ^testing.T) {
	env := _ar_begin("fg-wait")
	defer _ar_end(t, &env)

	id := _ar_start(t, &env)
	defer delete(id)
	spec_path := agent_run_file_path(env.dir, id, AGENT_RUN_SPEC_SUFFIX)
	defer delete(spec_path)
	testing.expect(t, os.exists(spec_path), "run metadata is on disk under agent_runs/<id>.json")

	_ar_write_output(&env, id, 300)
	agent_run_on_child_exited(id, 3)

	outcome := agent_run_wait(id, 1000, local_socket.INVALID_SOCKET, false)
	testing.expect_value(t, outcome, Agent_Run_Wait_Outcome.Terminal)
	resp := agent_run_terminal_json("req1", id)
	defer delete(resp)
	testing.expect(t, strings.contains(resp, `"status":"exited"`), resp)
	testing.expect(t, strings.contains(resp, `"exit_code":3`), "the exit code is reported")
	testing.expect(t, strings.contains(resp, `"truncated":true`), "300 lines > 200 -> truncated")
	testing.expect(t, strings.contains(resp, `line 300\n`), "the tail ends with the last line")
	testing.expect(t, strings.contains(resp, `"output":"line 201\n`), "and keeps exactly the last 100 lines")
	testing.expect(t, !strings.contains(resp, "\\r"), "CRLF is sanitized away")
}

@(test)
agent_run_wait_sees_an_exit_that_lands_while_it_is_parked :: proc(t: ^testing.T) {
	env := _ar_begin("wait-race")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)

	// The exiter waits until the waiter is REGISTERED, then exits the run: if the
	// wait checked state before registering, this would be the lost wakeup.
	Ctx :: struct { id: string }
	ctx := Ctx{id = id}
	th := thread.create_and_start_with_data(&ctx, proc(data: rawptr) {
		c := (^Ctx)(data)
		for bridge_shell_wait_count(c.id) == 0 do time.sleep(time.Millisecond)
		agent_run_on_child_exited(c.id, 0)
	})
	outcome := agent_run_wait(id, 10_000, local_socket.INVALID_SOCKET, false)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, outcome, Agent_Run_Wait_Outcome.Terminal)
	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Exited)
	testing.expect_value(t, bridge_shell_wait_count(id), 0)
}

@(test)
agent_run_background_start_releases_the_waiter_and_notifies_on_exit :: proc(t: ^testing.T) {
	env := _ar_begin("bg")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env, background = true)
	defer delete(id)
	testing.expect_value(t, agent_run_wait(id, 1000, local_socket.INVALID_SOCKET, false), Agent_Run_Wait_Outcome.Background)
	agent_run_on_child_exited(id, 0)
	testing.expect_value(t, _ar_fake_notice_count(), 1)
	// A duplicate ChildExited (the sweep racing the event) reports nothing twice.
	agent_run_on_child_exited(id, 0)
	testing.expect_value(t, _ar_fake_notice_count(), 1)
}

// ---- waiter disconnect -> auto-background ---------------------------------------------

@(test)
agent_run_waiter_disconnect_flips_notify_on_exit :: proc(t: ^testing.T) {
	env := _ar_begin("disconnect")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)

	a, b, ok := local_socket.pair()
	testing.expect(t, ok, "socketpair")
	defer local_socket.close(a)
	local_socket.close(b) // the CLI went away

	outcome := agent_run_wait(id, 30_000, a, true)
	testing.expect_value(t, outcome, Agent_Run_Wait_Outcome.Disconnected)
	r, found := agent_run_lookup(id)
	testing.expect(t, found && r.notify_on_exit, "the live run now notifies on exit")
	agent_run_free(r)

	// Persisted, not only in RAM.
	spec_path := agent_run_file_path(env.dir, id, AGENT_RUN_SPEC_SUFFIX)
	defer delete(spec_path)
	disk, dok := agent_run_load_spec(spec_path)
	testing.expect(t, dok && disk.notify_on_exit, "notify_on_exit is on disk")
	agent_run_free(disk)

	testing.expect_value(t, _ar_fake_notice_count(), 0)
	agent_run_on_child_exited(id, 0)
	testing.expect_value(t, _ar_fake_notice_count(), 1)
}

@(test)
agent_run_connected_waiter_is_not_backgrounded :: proc(t: ^testing.T) {
	env := _ar_begin("connected")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)
	a, b, ok := local_socket.pair()
	testing.expect(t, ok, "socketpair")
	defer local_socket.close(a)
	defer local_socket.close(b)
	agent_run_on_child_exited(id, 0)
	testing.expect_value(t, agent_run_wait(id, 1000, a, true), Agent_Run_Wait_Outcome.Terminal)
	testing.expect_value(t, _ar_fake_notice_count(), 0) // the foreground caller got the answer
}

// ---- kill and the 30-minute cap ------------------------------------------------------

@(test)
agent_run_kill_sends_sigterm_and_reports_killed :: proc(t: ^testing.T) {
	env := _ar_begin("kill")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)

	testing.expect_value(t, agent_run_kill(id), Agent_Run_Kill_Result.Killing)
	testing.expect_value(t, agent_run_kill(id), Agent_Run_Kill_Result.Killing) // idempotent
	testing.expect(t, agent_run_kill_workers_wait(), "worker finished")
	sigs := _ar_fake_signals()
	testing.expect(t, len(sigs) == 1 && sigs[0] == 15, "exactly one SIGTERM")

	agent_run_on_child_exited(id, 143)
	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Killed)
	testing.expect_value(t, agent_run_kill(id), Agent_Run_Kill_Result.Already_Terminal)
}

@(test)
agent_run_sweep_enforces_the_deadline_as_timed_out :: proc(t: ^testing.T) {
	env := _ar_begin("timeout")
	defer _ar_end(t, &env)
	now := bridge_now_unix_ms()
	id := _ar_start(t, &env, timeout_ms = 1000, now = now)
	defer delete(id)
	_ar_fake_set_roster(id, {in_roster = true, alive = true})
	_ar_fake.signal_result = .Already_Exited
	_ar_fake.signal_code = 137

	agent_run_sweep_now(now + 500)
	testing.expect(t, agent_run_kill_workers_wait(), "no kill before the deadline")
	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Running)

	agent_run_sweep_now(now + 1500)
	testing.expect(t, agent_run_kill_workers_wait(), "kill worker finished")
	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Timed_Out)
}

@(test)
agent_run_default_cap_is_thirty_minutes :: proc(t: ^testing.T) {
	env := _ar_begin("cap")
	defer _ar_end(t, &env)
	now := bridge_now_unix_ms()
	id := _ar_start(t, &env, timeout_ms = 2 * AGENT_RUN_HARD_TIMEOUT_MS, now = now)
	defer delete(id)
	r, _ := agent_run_lookup(id)
	defer agent_run_free(r)
	testing.expect_value(t, r.deadline_unix_ms, now + AGENT_RUN_HARD_TIMEOUT_MS)
}

@(test)
agent_run_sweep_finalizes_a_lost_exit :: proc(t: ^testing.T) {
	env := _ar_begin("lost")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)
	_ar_fake_set_roster(id, {in_roster = true, alive = false, has_exit_code = true, exit_code = 7})
	agent_run_sweep_now(bridge_now_unix_ms())
	r, _ := agent_run_lookup(id)
	defer agent_run_free(r)
	testing.expect(t, r.status == .Exited && r.exit_code == 7, "the roster's exit code is used")
}

// ---- RAM eviction, disk-backed reads ---------------------------------------------------

@(test)
agent_run_terminal_runs_leave_ram_after_five_minutes :: proc(t: ^testing.T) {
	env := _ar_begin("evict")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)
	_ar_write_output(&env, id, 3)
	now := bridge_now_unix_ms()
	_ = agent_run_finalize(id, 0, true, now_ms = now)

	agent_run_sweep_now(now + 4 * AR_MIN_MS)
	testing.expect(t, agent_run_in_memory(id), "kept for 5 minutes")
	agent_run_sweep_now(now + 5 * AR_MIN_MS)
	testing.expect(t, !agent_run_in_memory(id), "evicted after 5 minutes")

	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Exited) // from disk
	resp := agent_run_rpc(`r1`, "run.log", fmt.tprintf(`{{"run_id":"%s"}}`, id), _ar_rec())
	defer delete(resp)
	testing.expect(t, strings.contains(resp, `"output":"line 1\nline 2\nline 3\n"`), resp)
}

// ---- bounded log reads ------------------------------------------------------------------

@(test)
agent_run_tail_reads_the_end_of_a_large_file :: proc(t: ^testing.T) {
	env := _ar_begin("tail-large")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)
	// ~3 MiB: larger than the biggest window the tail reader will ever allocate.
	_ar_write_output(&env, id, 200_000, "a-fairly-long-log-line-to-fill-the-file")

	log := agent_run_read_tail(env.dir, id, 5, 5)
	defer delete(log.text)
	testing.expect(t, log.truncated, "truncated")
	testing.expect(t, log.file_size > AGENT_RUN_LOG_WINDOW_MAX_BYTES, "the fixture is larger than the window cap")
	want := "a-fairly-long-log-line-to-fill-the-file 199996\na-fairly-long-log-line-to-fill-the-file 199997\na-fairly-long-log-line-to-fill-the-file 199998\na-fairly-long-log-line-to-fill-the-file 199999\na-fairly-long-log-line-to-fill-the-file 200000\n"
	testing.expect_value(t, log.text, want)
}

@(test)
agent_run_page_offsets_limits_and_greps :: proc(t: ^testing.T) {
	env := _ar_begin("page")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)
	_ar_write_output(&env, id, 50)

	p := agent_run_read_page(env.dir, id, 10, 3, "")
	testing.expect_value(t, p.text, "line 11\nline 12\nline 13\n")
	testing.expect(t, p.truncated, "lines skipped and lines remaining")
	delete(p.text)

	g := agent_run_read_page(env.dir, id, 0, 0, "line 4")
	testing.expect_value(t, g.text, "4:line 4\n40:line 40\n41:line 41\n42:line 42\n43:line 43\n44:line 44\n45:line 45\n46:line 46\n47:line 47\n48:line 48\n49:line 49\n")
	testing.expect(t, !g.truncated, "every match returned")
	delete(g.text)
}

// ---- restart recovery ------------------------------------------------------------------

@(private = "file")
_ar_write_running_spec :: proc(env: ^Ar_Env, run_id: string, pid: int) {
	r := Agent_Run{
		run_id = run_id, target_bridge_id = AR_TEST_BRIDGE, agent_instance_id = AR_TEST_AGENT,
		cmd = "sleep 100", started_at = "2026-12-07T00:00:00Z", pid = pid, status = .Running,
		started_unix_ms = bridge_now_unix_ms(), deadline_unix_ms = bridge_now_unix_ms() + AGENT_RUN_HARD_TIMEOUT_MS,
	}
	testing_ok := agent_run_save_spec(env.dir, r)
	assert(testing_ok)
}

@(test)
agent_run_restart_marks_dead_runs_failed_and_adopts_live_ones :: proc(t: ^testing.T) {
	env := _ar_begin("recover")
	defer _ar_end(t, &env)
	dead := "run_0123456789abcdef_00000000dead"
	live := "run_0123456789abcdef_000000001111"
	exited := "run_0123456789abcdef_000000002222"
	_ar_write_running_spec(&env, dead, 999_999)
	_ar_write_running_spec(&env, live, 1234)
	_ar_write_running_spec(&env, exited, 1235)
	_ar_fake_set_roster(live, {in_roster = true, alive = true})
	_ar_fake_set_roster(exited, {in_roster = true, alive = false, has_exit_code = true, exit_code = 2})

	agent_run_recover(bridge_now_unix_ms())

	testing.expect_value(t, _ar_status(dead), Agent_Run_Status.Failed_Bridge_Restart)
	testing.expect_value(t, _ar_status(exited), Agent_Run_Status.Exited)
	testing.expect_value(t, _ar_status(live), Agent_Run_Status.Running)
	testing.expect(t, agent_run_in_memory(live), "a surviving run is adopted")
	// The dead and exited runs' agent is told; the envelopes were removed on delivery.
	testing.expect_value(t, _ar_fake_notice_count(), 2)
	outbox := bridge_shell_exited_outbox_load(env.dir, bridge_now_unix_ms())
	testing.expect_value(t, len(outbox), 0)
	delete(outbox)

	// The adopted run notifies when it ends (its foreground caller died with the bridge).
	agent_run_on_child_exited(live, 0)
	testing.expect_value(t, _ar_fake_notice_count(), 3)
}

@(test)
agent_run_undelivered_notice_stays_in_the_outbox_until_accepted :: proc(t: ^testing.T) {
	env := _ar_begin("outbox")
	defer _ar_end(t, &env)
	_ar_fake.notify_ok = false
	id := _ar_start(t, &env, background = true)
	defer delete(id)
	agent_run_on_child_exited(id, 1)
	testing.expect_value(t, _ar_fake_notice_count(), 0)
	pending := bridge_shell_exited_outbox_load(env.dir, bridge_now_unix_ms())
	testing.expect_value(t, len(pending), 1)
	for e in pending do bridge_shell_exited_outbox_entry_free(e)
	delete(pending)

	_ar_fake.notify_ok = true
	agent_run_sweep_now(bridge_now_unix_ms()) // the 30s tick retries
	testing.expect_value(t, _ar_fake_notice_count(), 1)
	left := bridge_shell_exited_outbox_load(env.dir, bridge_now_unix_ms())
	testing.expect_value(t, len(left), 0)
	delete(left)
}

// ---- ledger ---------------------------------------------------------------------------

@(test)
agent_run_ledger_prune_applies_all_three_bounds :: proc(t: ^testing.T) {
	now := i64(10_000_000_000)
	entries := make([dynamic]Agent_Run_Ledger_Entry)
	defer delete(entries)
	append(&entries, Agent_Run_Ledger_Entry{run_id = "remote-stuck", target_bridge_id = "brg_other", last_status = "running", started_at_ms = now - 46 * AR_MIN_MS, updated_at_ms = now - 46 * AR_MIN_MS})
	append(&entries, Agent_Run_Ledger_Entry{run_id = "remote-young", target_bridge_id = "brg_other", last_status = "running", started_at_ms = now - 10 * AR_MIN_MS, updated_at_ms = now})
	append(&entries, Agent_Run_Ledger_Entry{run_id = "local-old-running", target_bridge_id = AR_TEST_BRIDGE, last_status = "running", started_at_ms = now - 60 * AR_MIN_MS, updated_at_ms = now})
	append(&entries, Agent_Run_Ledger_Entry{run_id = "old-terminal", target_bridge_id = AR_TEST_BRIDGE, last_status = "exited", started_at_ms = now - 6 * DAY_MS_AR, updated_at_ms = now - 6 * DAY_MS_AR})
	agent_run_ledger_prune(&entries, now, AR_TEST_BRIDGE)

	testing.expect_value(t, len(entries), 3)
	for e in entries {
		switch e.run_id {
		case "remote-stuck": testing.expect_value(t, e.last_status, AGENT_RUN_STATUS_UNREACHABLE_EXPIRED)
		case "remote-young", "local-old-running": testing.expect_value(t, e.last_status, "running")
		case: testing.expectf(t, false, "unexpected survivor %s", e.run_id)
		}
	}

	// Cap: 300 entries -> 256, oldest TERMINAL first, live entries kept.
	clear(&entries)
	append(&entries, Agent_Run_Ledger_Entry{run_id = "live", target_bridge_id = AR_TEST_BRIDGE, last_status = "running", started_at_ms = 1, updated_at_ms = 1})
	for i in 0 ..< 299 {
		append(&entries, Agent_Run_Ledger_Entry{run_id = "t", target_bridge_id = AR_TEST_BRIDGE, last_status = "exited", started_at_ms = now - i64(i), updated_at_ms = now - i64(i)})
	}
	agent_run_ledger_prune(&entries, now, AR_TEST_BRIDGE)
	testing.expect_value(t, len(entries), AGENT_RUN_LEDGER_MAX_ENTRIES)
	testing.expect_value(t, entries[0].run_id, "live")
	oldest := now
	for e in entries[1:] do oldest = min(oldest, e.updated_at_ms)
	testing.expect_value(t, oldest, now - i64(AGENT_RUN_LEDGER_MAX_ENTRIES - 2)) // the 44 oldest went
}

DAY_MS_AR :: i64(24 * 60 * 60 * 1000)

@(test)
agent_run_ledger_tracks_runs_and_ages_out_with_retention :: proc(t: ^testing.T) {
	env := _ar_begin("ledger")
	defer _ar_end(t, &env)
	now := bridge_now_unix_ms()
	first := _ar_start(t, &env, now = now - 1000)
	defer delete(first)
	second := _ar_start(t, &env, background = true, now = now)
	defer delete(second)
	agent_run_on_child_exited(first, 0)

	resp := agent_run_rpc("l1", "run.list", "{}", _ar_rec())
	defer delete(resp)
	i_second := strings.index(resp, second)
	i_first := strings.index(resp, first)
	testing.expect(t, i_second >= 0 && i_first > i_second, "both runs listed, newest first")
	testing.expect(t, strings.contains(resp, `"last_status":"exited"`), resp)
	testing.expect(t, strings.contains(resp, `"mode":"bg"`), resp)

	other := agent_run_rpc("l2", "run.list", "{}", _ar_rec("inst_someone_else"))
	defer delete(other)
	testing.expect(t, strings.contains(other, `"runs":[]`), "another agent sees none of them")

	path := agent_run_ledger_path(env.root, AR_TEST_AGENT)
	defer delete(path)
	testing.expect(t, os.exists(path), "ledger is on disk under agent_runs/ledgers/")
	testing.expect_value(t, agent_run_ledger_sweep(env.root, now + 4 * DAY_MS_AR), 0)
	testing.expect_value(t, agent_run_ledger_sweep(env.root, now + 6 * DAY_MS_AR), 1)
	testing.expect(t, !os.exists(path), "a ledger untouched for 5 days is deleted")
}

@(test)
agent_run_retention_reclaims_old_output_and_records_but_never_a_live_run :: proc(t: ^testing.T) {
	env := _ar_begin("retention")
	defer _ar_end(t, &env)
	now := bridge_now_unix_ms()
	done := _ar_start(t, &env)
	defer delete(done)
	live := _ar_start(t, &env)
	defer delete(live)
	_ar_write_output(&env, done, 2)
	_ar_write_output(&env, live, 2)
	_ = agent_run_finalize(done, 0, true)

	outputs, _, records, _ := agent_run_retention_sweep(now + 6 * DAY_MS_AR)
	testing.expect_value(t, outputs, 1)
	testing.expect_value(t, records, 1)
	testing.expect_value(t, agent_run_output_state(env.dir, done), Bridge_Shell_Output_State.Reclaimed)
	testing.expect_value(t, agent_run_output_state(env.dir, live), Bridge_Shell_Output_State.Available)
}

// ---- scope -----------------------------------------------------------------------------

@(test)
agent_run_rpcs_refuse_other_bridges_and_other_agents :: proc(t: ^testing.T) {
	env := _ar_begin("scope")
	defer _ar_end(t, &env)
	id := _ar_start(t, &env)
	defer delete(id)

	remote := agent_run_rpc("s1", "run.status", `{"run_id":"run_fedcba9876543210_0123456789ab"}`, _ar_rec())
	defer delete(remote)
	testing.expect(t, strings.contains(remote, AGENT_RUN_CROSS_BRIDGE_CODE), remote)

	start_remote := agent_run_rpc("s2", "run.start", `{"cmd":"true","bridge_id":"brg_fedcba9876543210"}`, _ar_rec())
	defer delete(start_remote)
	testing.expect(t, strings.contains(start_remote, AGENT_RUN_CROSS_BRIDGE_CODE), start_remote)
	testing.expect_value(t, _ar_fake.spawns, 1) // nothing was spawned for it

	other_agent := agent_run_rpc("s3", "run.kill", fmt.tprintf(`{{"run_id":"%s"}}`, id), _ar_rec("inst_someone_else"))
	defer delete(other_agent)
	testing.expect(t, strings.contains(other_agent, `"forbidden"`), other_agent)
	testing.expect_value(t, _ar_status(id), Agent_Run_Status.Running)
}

@(test)
agent_run_start_rejects_a_bad_cwd_and_cleans_up_a_failed_spawn :: proc(t: ^testing.T) {
	env := _ar_begin("start-errors")
	defer _ar_end(t, &env)
	_, _, err := agent_run_start(AR_TEST_AGENT, "true", "/definitely/not/here", "", false, 0, bridge_now_unix_ms())
	testing.expect_value(t, err.code, "invalid_cwd")
	delete(err.message)

	_ar_fake.spawn_fail = true
	_, _, err2 := agent_run_start(AR_TEST_AGENT, "true", env.root, "", false, 0, bridge_now_unix_ms())
	testing.expect_value(t, err2.code, "spawn_failed")
	delete(err2.message)
	infos, _ := os.read_directory_by_path(env.dir, -1, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		testing.expectf(t, info.type == .Directory, "a failed spawn leaves no record or output behind: %s", info.name)
	}
}
