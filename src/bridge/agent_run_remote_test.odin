#+build !windows
package main

// Phase 3 cross-bridge agent runs (agent_run_remote.odin), caller and target in one
// process. A fake Hub stands in for the stateless REST relay: it turns each REST call
// into the agent_run_* command the real Hub forwards and hands it to the REAL target
// side (agent_run_serve_command) with bridge_config.daemon_id switched to the target,
// then answers the way the Hub does (data, or {"error":{code,cause,message}}). No
// process is spawned (fake Agent_Run_Backend), and vault sealing is faked.
//
// Contracts covered:
//   - start/status/log/kill relay to the target; the caller keeps a ledger entry and
//     a watchdog entry; the boot id is cached per target;
//   - a stale boot id is refreshed exactly once;
//   - wait parks and wakes on the Hub's agent_run_wait_wake push (not the 15s poll);
//   - a remote run's exit is handed to the Hub exit queue (remote:true), and a
//     foreground wait then returns the exit code and output tail;
//   - an unreachable target releases a wait with a recoverable bridge_offline after the
//     grace; the run is not touched;
//   - the watchdog notifies the agent once after 2 minutes unreachable;
//   - the target refuses other agents' runs and runs of other bridges;
//   - an exit report stays on disk until the Hub acks it and is re-sent until then;
//   - a lost push still ends the wait through the status poll;
//   - reply frames are real JSON whatever the message holds.

import "base:runtime"
import json "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

ARR_CALLER :: "brg_aaaaaaaaaaaaaaaa"
ARR_TARGET :: "brg_bbbbbbbbbbbbbbbb"
ARR_AGENT :: "inst_arr_agent"
ARR_SEAL_PREFIX :: "SEALED:"

@(private = "file")
Arr_Fake :: struct {
	mu:              sync.Mutex,
	calls:           [dynamic]string, // "<METHOD> <path>"
	offline:         bool,
	stale_boots:     int,    // public-key answers a wrong boot id this many times
	status_override: string, // status replies claim this status (simulates the target ending)
	spawns:          int,
	signals:         int,
	notices:         [dynamic]string, // "<agent>|<run_id>"
	queued:          [dynamic]string, // exit envelopes handed to the Hub queue
}

@(private = "file")
_arr: Arr_Fake

@(private = "file")
_arr_heap :: proc() -> runtime.Allocator { return runtime.default_allocator() }

@(private = "file")
_arr_reset :: proc() {
	sync.mutex_lock(&_arr.mu)
	defer sync.mutex_unlock(&_arr.mu)
	for s in _arr.calls do delete(s, _arr_heap())
	for s in _arr.notices do delete(s, _arr_heap())
	for s in _arr.queued do delete(s, _arr_heap())
	delete(_arr.calls); delete(_arr.notices); delete(_arr.queued)
	_arr = {}
	_arr.calls = make([dynamic]string, _arr_heap())
	_arr.notices = make([dynamic]string, _arr_heap())
	_arr.queued = make([dynamic]string, _arr_heap())
}

@(private = "file")
_arr_count :: proc(prefix: string) -> int {
	sync.mutex_lock(&_arr.mu)
	defer sync.mutex_unlock(&_arr.mu)
	n := 0
	for c in _arr.calls do if strings.has_prefix(c, prefix) do n += 1
	return n
}

ARR_RUN_BACKEND :: Agent_Run_Backend{
	spawn = proc(run_id, cmd, cwd, tee_path: string) -> (int, bool, string) {
		sync.mutex_lock(&_arr.mu)
		defer sync.mutex_unlock(&_arr.mu)
		_arr.spawns += 1
		_ = os.write_entire_file(tee_path, []byte{})
		return 5151, true, ""
	},
	signal = proc(run_id: string, sig: u8) -> (Pty_Host_Signal_Result, i32) {
		sync.mutex_lock(&_arr.mu)
		defer sync.mutex_unlock(&_arr.mu)
		_arr.signals += 1
		return .Delivered, 0
	},
	probe = proc(run_ids: []string, out: []Agent_Run_Probe) -> bool {
		for _, i in run_ids do out[i] = Agent_Run_Probe{}
		return true
	},
	notify = proc(agent_instance_id, run_id, notice: string) -> bool {
		sync.mutex_lock(&_arr.mu)
		defer sync.mutex_unlock(&_arr.mu)
		append(&_arr.notices, strings.concatenate({agent_instance_id, "|", run_id}, _arr_heap()))
		return true
	},
	hub_queue = proc(event_json: string) {
		sync.mutex_lock(&_arr.mu)
		defer sync.mutex_unlock(&_arr.mu)
		append(&_arr.queued, strings.clone(event_json, _arr_heap()))
	},
}

// _arr_as_target runs the target side: this bridge IS the target while it runs.
@(private = "file")
_arr_as_target :: proc(text: string) -> string {
	bridge_config.daemon_id = ARR_TARGET
	defer bridge_config.daemon_id = ARR_CALLER
	return agent_run_serve_command(text)
}

@(private = "file")
_arr_http :: proc(status: int, body: string) -> httpc.Response {
	return httpc.Response{status = status, body = transmute([]byte)strings.clone(body)}
}

@(private = "file")
_arr_status_for :: proc(code: string) -> int {
	switch code {
	case "not_found":         return 404
	case "forbidden":         return 403
	case "validation_failed": return 400
	case "conflict":          return 409
	case "gone":              return 410
	case "vault_locked":      return 423
	}
	return 500
}

// _arr_hub is the fake Hub: owner checks are the real Hub's job (agent_run_handlers_test);
// here it maps REST to the WS command and the target's answer back to REST.
@(private = "file")
_arr_hub :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	path := strings.join(req.path, "/", context.temp_allocator)
	sync.mutex_lock(&_arr.mu)
	append(&_arr.calls, fmt.aprintf("%s %s", httpc.method_name(req.method), path, allocator = _arr_heap()))
	offline := _arr.offline
	stale := _arr.stale_boots > 0
	if stale do _arr.stale_boots -= 1
	override := strings.clone(_arr.status_override, context.temp_allocator)
	sync.mutex_unlock(&_arr.mu)

	if offline do return _arr_http(409, `{"error":{"code":"bridge_offline","message":"the bridge is offline"}}`), .None
	if len(req.path) < 5 || req.path[3] != ARR_TARGET do return _arr_http(404, `{"error":{"code":"not_found","message":"bridge not found"}}`), .None
	if req.path[4] == "public-key" {
		boot := "deadbeef" if stale else bridge_unseal_boot_id()
		return _arr_http(200, fmt.tprintf(`{{"data":{{"unseal_boot_id":"%s"}}}}`, boot)), .None
	}

	cmd := contracts.Agent_Run_Command{command_id = "cmd_arr", agent_instance_id = ARR_AGENT}
	switch {
	case len(req.path) == 5 && req.method == .POST:
		raw, _ := req.body.(httpc.Json_Body)
		body: contracts.Agent_Run_Start_Body
		_ = json.unmarshal(raw.encoded, &body, allocator = context.temp_allocator)
		cmd.type, cmd.run_id, cmd.enc_spec, cmd.label, cmd.background, cmd.run_timeout_ms = contracts.AGENT_RUN_START_COMMAND, body.run_id, body.enc_spec, body.label, body.background, body.run_timeout_ms
	case len(req.path) == 6 && req.method == .DELETE:
		cmd.type, cmd.run_id = contracts.AGENT_RUN_KILL_COMMAND, req.path[5]
	case len(req.path) == 7 && req.path[6] == "status":
		cmd.type, cmd.run_id = contracts.AGENT_RUN_STATUS_COMMAND, req.path[5]
		if override != "" {
			return _arr_http(200, fmt.tprintf(`{{"data":{{"run_id":"%s","status":"%s","exit_code":3}}}}`, cmd.run_id, override)), .None
		}
	case len(req.path) == 7 && req.path[6] == "log":
		cmd.type, cmd.run_id = contracts.AGENT_RUN_LOG_COMMAND, req.path[5]
		for q in req.query {
			n, _ := fmt_parse_int(q.value)
			switch q.name {
			case "tail":      cmd.tail = n
			case "threshold": cmd.threshold = n
			case "offset":    cmd.offset = n
			case "limit":     cmd.limit = n
			case "grep":      cmd.grep = q.value
			}
		}
	case len(req.path) == 7 && req.path[6] == "background":
		cmd.type, cmd.run_id = contracts.AGENT_RUN_BACKGROUND_COMMAND, req.path[5]
	case:
		return _arr_http(404, `{"error":{"code":"not_found","message":"route not found"}}`), .None
	}
	text, _ := json.marshal(cmd, allocator = context.temp_allocator)
	reply := _arr_as_target(string(text))
	defer delete(reply)
	frame: struct {
		type: string,
		ok:   bool,
		data: json.Value,
		error: struct {
			code, cause, message: string,
		},
	}
	if json.unmarshal_string(reply, &frame, allocator = context.temp_allocator) != nil || frame.type != contracts.AGENT_RUN_RESULT_FRAME {
		return _arr_http(500, `{"error":{"code":"internal_error","message":"unreadable reply"}}`), .None
	}
	if !frame.ok {
		errj, _ := json.marshal(frame.error, allocator = context.temp_allocator)
		return _arr_http(_arr_status_for(frame.error.code), fmt.tprintf(`{{"error":%s}}`, string(errj))), .None
	}
	data, _ := json.marshal(frame.data, allocator = context.temp_allocator)
	return _arr_http(200, fmt.tprintf(`{{"data":%s}}`, string(data))), .None
}

@(private = "file")
fmt_parse_int :: proc(s: string) -> (int, bool) {
	n := 0
	if s == "" do return 0, false
	for c in transmute([]u8)s {
		if c < '0' || c > '9' do return 0, false
		n = n * 10 + int(c - '0')
	}
	return n, true
}

@(private = "file")
_arr_rec_for :: proc(agent: string) -> (Bridge_Local_Agent_Token_Record, bool) {
	return Bridge_Local_Agent_Token_Record{agent_instance_id = agent, instance_token = strings.clone("hit_arr~epoch"), role = .Agent}, true
}

@(private = "file")
Arr_Env :: struct {
	root:                                  string,
	saved_data_dir, saved_daemon:          string,
	saved_backend:                         Agent_Run_Backend,
	saved_remote:                          Agent_Run_Remote_Backend,
	saved_grace:                           int,
	saved_auto:                            bool,
	saved_poll:                            int,
	saved_offline_grace:                   i64,
	saved_resend:                          i64,
}

@(private = "file")
_arr_begin :: proc(name: string) -> Arr_Env {
	sync.mutex_lock(&bridge_test_config_mutex)
	env: Arr_Env
	env.root = fmt.aprintf("/tmp/ham-agent-run-remote-%d-%s", os.get_pid(), name)
	_ = os.remove_all(env.root)
	_ = os.make_directory_all(env.root)
	env.saved_data_dir, env.saved_daemon = bridge_config.data_dir, bridge_config.daemon_id
	env.saved_backend, env.saved_remote = agent_run_backend, agent_run_remote_backend
	env.saved_grace, env.saved_auto = agent_run_kill_grace_ms, agent_run_sweep_autostart
	env.saved_poll, env.saved_offline_grace = agent_run_remote_poll_ms, agent_run_remote_offline_grace_ms
	env.saved_resend = agent_run_hub_resend_ms
	bridge_config.data_dir, bridge_config.daemon_id = env.root, ARR_CALLER
	agent_run_backend = ARR_RUN_BACKEND
	agent_run_remote_backend = Agent_Run_Remote_Backend{
		fetch = _arr_hub,
		seal = proc(plaintext: string) -> (string, bool) { return strings.concatenate({ARR_SEAL_PREFIX, plaintext}, context.temp_allocator), true },
		open_spec = proc(enc_spec: string) -> (string, string) {
			if !strings.has_prefix(enc_spec, ARR_SEAL_PREFIX) do return "", "invalid_vault_key"
			return strings.clone(enc_spec[len(ARR_SEAL_PREFIX):], context.temp_allocator), ""
		},
		rec_for = _arr_rec_for,
		now_ms = bridge_now_unix_ms,
	}
	agent_run_kill_grace_ms, agent_run_sweep_autostart = 0, false
	agent_run_store_reset()
	agent_run_remote_live_reset()
	agent_run_remote_boot_cache_reset()
	_arr_reset()
	agent_run_hub_queue_ready() // the Hub exit queue exists (bridge_hub_runtime_start)
	return env
}

@(private = "file")
_arr_end :: proc(t: ^testing.T, env: ^Arr_Env) {
	testing.expect(t, agent_run_kill_workers_wait(), "kill workers finished")
	agent_run_store_reset()
	agent_run_remote_live_reset()
	agent_run_remote_boot_cache_reset()
	agent_run_backend, agent_run_remote_backend = env.saved_backend, env.saved_remote
	agent_run_kill_grace_ms, agent_run_sweep_autostart = env.saved_grace, env.saved_auto
	agent_run_remote_poll_ms, agent_run_remote_offline_grace_ms = env.saved_poll, env.saved_offline_grace
	agent_run_hub_resend_ms = env.saved_resend
	bridge_config.data_dir, bridge_config.daemon_id = env.saved_data_dir, env.saved_daemon
	_ = os.remove_all(env.root)
	delete(env.root)
	_arr_reset()
	sync.mutex_unlock(&bridge_test_config_mutex)
}

@(private = "file")
_arr_rec :: proc() -> Bridge_Local_Agent_Token_Record {
	return Bridge_Local_Agent_Token_Record{agent_instance_id = ARR_AGENT, instance_token = "hit_arr~epoch", role = .Agent}
}

@(private = "file")
Arr_Answer :: struct {
	ok:    bool,
	data:  struct {
		run_id, status, bridge_id, message: string,
		exit_code:                          Maybe(int),
		output:                             string,
		background, timed_out, disconnected: bool,
	},
	error: struct {
		code, message: string,
	},
}

// _arr_rpc calls agent.run.* exactly as the agent's ham-ctl does, on the CALLER.
@(private = "file")
_arr_rpc :: proc(t: ^testing.T, op, params: string, loc := #caller_location) -> (Arr_Answer, string) {
	raw := agent_run_rpc("r1", op, params, _arr_rec())
	text := strings.clone(raw, context.temp_allocator)
	delete(raw)
	a: Arr_Answer
	testing.expect(t, json.unmarshal_string(text, &a, allocator = context.temp_allocator) == nil, text, loc = loc)
	return a, text
}

@(private = "file")
_arr_start :: proc(t: ^testing.T, env: ^Arr_Env, background := false, loc := #caller_location) -> string {
	a, text := _arr_rpc(t, "run.start", fmt.tprintf(`{{"cmd":"make test","cwd":"%s","label":"tests","bridge_id":"%s","background":%v}}`, env.root, ARR_TARGET, background), loc)
	testing.expect(t, a.ok, text, loc = loc)
	testing.expect(t, contracts.agent_run_id_routes_to(a.data.run_id, ARR_TARGET), text, loc = loc)
	return a.data.run_id
}

// _arr_finish ends the run on the TARGET the way a ChildExited does.
@(private = "file")
_arr_finish :: proc(run_id: string, code: int) {
	bridge_config.daemon_id = ARR_TARGET
	defer bridge_config.daemon_id = ARR_CALLER
	_ = agent_run_finalize(run_id, code, true)
}

@(private = "file")
_arr_write_output :: proc(env: ^Arr_Env, run_id: string, lines: int) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for i in 1 ..= lines do fmt.sbprintf(&b, "out %d\r\n", i)
	dir := agent_run_dir(env.root)
	defer delete(dir)
	path := agent_run_file_path(dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(path)
	_ = os.write_entire_file(path, transmute([]byte)strings.to_string(b))
}

@(test)
agent_run_remote_start_status_log_kill_relay_through_the_hub :: proc(t: ^testing.T) {
	env := _arr_begin("relay")
	defer _arr_end(t, &env)
	id := _arr_start(t, &env)
	testing.expect_value(t, _arr_count("GET api/v1/bridges/"+ARR_TARGET+"/public-key"), 1)
	testing.expect_value(t, _arr_count("POST api/v1/bridges/"+ARR_TARGET+"/agent-runs"), 1)
	testing.expect_value(t, _arr.spawns, 1)

	// The target owns the run (remote, scoped to the agent); the caller keeps a ledger
	// entry naming the target and a watchdog entry.
	r, found := agent_run_lookup(id)
	if testing.expect(t, found, "the target holds the run") {
		testing.expect(t, r.remote, "started through the relay")
		testing.expect_value(t, r.agent_instance_id, ARR_AGENT)
		testing.expect_value(t, r.cmd, "make test")
		agent_run_free(r)
	}
	e, in_ledger := agent_run_ledger_find(env.root, ARR_AGENT, id, context.temp_allocator)
	testing.expect(t, in_ledger && e.target_bridge_id == ARR_TARGET && e.last_status == "running", "caller ledger entry")
	testing.expect_value(t, agent_run_remote_live_count(), 1)

	a, text := _arr_rpc(t, "run.status", fmt.tprintf(`{{"run_id":"%s"}}`, id))
	testing.expect(t, a.ok && a.data.status == "running", text)

	_arr_write_output(&env, id, 5)
	a, text = _arr_rpc(t, "run.log", fmt.tprintf(`{{"run_id":"%s","tail":2}}`, id))
	testing.expect(t, a.ok && strings.contains(text, "out 5") && !strings.contains(text, "out 1\\"), text)

	a, text = _arr_rpc(t, "run.kill", fmt.tprintf(`{{"run_id":"%s"}}`, id))
	testing.expect(t, a.ok, text)
	testing.expect_value(t, _arr_count(fmt.tprintf("DELETE api/v1/bridges/%s/agent-runs/%s", ARR_TARGET, id)), 1)
	testing.expect(t, agent_run_kill_workers_wait(), "kill worker finished")
	testing.expect(t, _arr.signals >= 1, "the target signalled its run")

	// A second start reuses the cached boot id.
	_ = _arr_start(t, &env)
	testing.expect_value(t, _arr_count("GET api/v1/bridges/"+ARR_TARGET+"/public-key"), 1)
}

@(test)
agent_run_remote_start_refreshes_a_stale_boot_id_once :: proc(t: ^testing.T) {
	env := _arr_begin("stale")
	defer _arr_end(t, &env)
	_arr.stale_boots = 1
	_ = _arr_start(t, &env)
	testing.expect_value(t, _arr_count("GET api/v1/bridges/"+ARR_TARGET+"/public-key"), 2)
	testing.expect_value(t, _arr_count("POST api/v1/bridges/"+ARR_TARGET+"/agent-runs"), 2)
	testing.expect_value(t, _arr.spawns, 1)

	// Stale twice in a row: refused, not looped.
	agent_run_remote_boot_cache_reset()
	_arr.stale_boots = 3
	a, text := _arr_rpc(t, "run.start", fmt.tprintf(`{{"cmd":"x","cwd":"%s","bridge_id":"%s"}}`, env.root, ARR_TARGET))
	testing.expect(t, !a.ok && a.error.code == AGENT_RUN_STALE_BOOT_CAUSE, text)
	testing.expect_value(t, _arr.spawns, 1)
}

@(private = "file")
Arr_Wake :: struct {
	run_id: string,
}

@(test)
agent_run_remote_wait_wakes_on_the_hub_push :: proc(t: ^testing.T) {
	env := _arr_begin("wake")
	defer _arr_end(t, &env)
	agent_run_remote_poll_ms = 60_000 // a wake that relied on the poll would hang the test
	id := _arr_start(t, &env)
	_arr_write_output(&env, id, 3)
	polls_before := _arr_count(fmt.tprintf("GET api/v1/bridges/%s/agent-runs/%s/status", ARR_TARGET, id))

	wake := new(Arr_Wake, _arr_heap())
	wake.run_id = strings.clone(id, _arr_heap())
	th := thread.create_and_start_with_data(wake, proc(data: rawptr) {
		w := (^Arr_Wake)(data)
		time.sleep(200 * time.Millisecond)
		// The target reports the end; the Hub pushes the wake to the caller's bridge.
		sync.mutex_lock(&_arr.mu)
		_arr.status_override = "exited"
		sync.mutex_unlock(&_arr.mu)
		frame := fmt.aprintf(`{{"type":"agent_run_wait_wake","command_id":"cmd_w","run_id":"%s","agent_instance_id":"%s","target_bridge_id":"%s","status":"exited","exit_code":3}}`, w.run_id, ARR_AGENT, ARR_TARGET)
		defer delete(frame)
		agent_run_remote_handle_wake(frame)
	})
	started := time.tick_now()
	a, text := _arr_rpc(t, "run.wait", fmt.tprintf(`{{"run_id":"%s","timeout_ms":30000}}`, id))
	elapsed := time.duration_milliseconds(time.tick_since(started))
	thread.join(th); thread.destroy(th)
	delete(wake.run_id, _arr_heap()); free(wake, _arr_heap())

	testing.expect(t, a.ok, text)
	testing.expectf(t, elapsed < 10_000, "woken by the push, not the poll (%.0fms)", elapsed)
	testing.expect(t, strings.contains(text, "out 3"), text)
	// One status read before parking, one after the wake.
	testing.expect_value(t, _arr_count(fmt.tprintf("GET api/v1/bridges/%s/agent-runs/%s/status", ARR_TARGET, id)) - polls_before, 2)
	// The wake recorded the end on the caller and the watchdog let go of the run.
	e, _ := agent_run_ledger_find(env.root, ARR_AGENT, id, context.temp_allocator)
	testing.expect_value(t, e.last_status, "exited")
	testing.expect_value(t, agent_run_remote_live_count(), 0)
}

@(test)
agent_run_remote_exit_goes_to_the_hub_queue_and_the_wait_returns_it :: proc(t: ^testing.T) {
	env := _arr_begin("exit")
	defer _arr_end(t, &env)
	fg := _arr_start(t, &env)
	bg := _arr_start(t, &env, background = true)
	_arr_write_output(&env, fg, 4)
	_arr_finish(fg, 3)
	_arr_finish(bg, 0)

	// A remote run's end is never told to a local agent; it goes to the Hub queue.
	testing.expect_value(t, len(_arr.notices), 0)
	if testing.expect_value(t, len(_arr.queued), 2) {
		for q, i in _arr.queued {
			ev: contracts.Agent_Run_Exited_Wire
			testing.expect(t, json.unmarshal_string(q, &ev, allocator = context.temp_allocator) == nil, q)
			remote, _ := ev.remote.?
			testing.expect(t, remote && ev.type == contracts.AGENT_RUN_EXITED_FRAME && ev.agent_instance_id == ARR_AGENT && ev.bridge_id == ARR_TARGET, q)
			testing.expect_value(t, ev.notify_on_exit, i == 1) // only the background run asks for a notice
		}
	}
	a, text := _arr_rpc(t, "run.wait", fmt.tprintf(`{{"run_id":"%s","timeout_ms":5000}}`, fg))
	code, has := a.data.exit_code.?
	testing.expect(t, a.ok && a.data.status == "exited" && has && code == 3 && strings.contains(text, "out 4"), text)
}

@(test)
agent_run_remote_wait_releases_with_bridge_offline_after_the_grace :: proc(t: ^testing.T) {
	env := _arr_begin("offline")
	defer _arr_end(t, &env)
	agent_run_remote_poll_ms = 50
	agent_run_remote_offline_grace_ms = 300
	id := _arr_start(t, &env)
	_arr.offline = true
	a, text := _arr_rpc(t, "run.wait", fmt.tprintf(`{{"run_id":"%s","timeout_ms":30000}}`, id))
	testing.expect(t, !a.ok && a.error.code == AGENT_RUN_BRIDGE_OFFLINE_CODE && strings.contains(a.error.message, "recoverable"), text)
	// Released, not killed: the run still runs on the target and is still watched.
	_arr.offline = false
	r, found := agent_run_lookup(id)
	testing.expect(t, found && r.status == .Running, "the run is untouched")
	if found do agent_run_free(r)
	testing.expect_value(t, _arr.signals, 0)
	testing.expect_value(t, agent_run_remote_live_count(), 1)
}

@(test)
agent_run_remote_watchdog_notifies_once_after_two_minutes_unreachable :: proc(t: ^testing.T) {
	env := _arr_begin("watchdog")
	defer _arr_end(t, &env)
	id := _arr_start(t, &env)
	live, found := agent_run_remote_live_get(id)
	if !testing.expect(t, found, "watched") do return
	t0 := live.started_ms
	before := _arr_count(fmt.tprintf("GET api/v1/bridges/%s/agent-runs/%s/status", ARR_TARGET, id))
	agent_run_remote_watchdog(t0 + 10_000) // not due yet
	testing.expect_value(t, _arr_count(fmt.tprintf("GET api/v1/bridges/%s/agent-runs/%s/status", ARR_TARGET, id)), before)

	_arr.offline = true
	agent_run_remote_watchdog(t0 + 31_000)  // unreachable from here
	agent_run_remote_watchdog(t0 + 120_000) // 89s: not yet
	testing.expect_value(t, len(_arr.notices), 0)
	agent_run_remote_watchdog(t0 + 152_000) // 121s: tell the agent, once
	agent_run_remote_watchdog(t0 + 190_000)
	if testing.expect_value(t, len(_arr.notices), 1) do testing.expect_value(t, _arr.notices[0], fmt.tprintf("%s|%s", ARR_AGENT, id))

	// Reachable again: the probe resets; the run is still tracked.
	_arr.offline = false
	agent_run_remote_watchdog(t0 + 230_000)
	live, found = agent_run_remote_live_get(id)
	testing.expect(t, found && live.unreachable_since_ms == 0 && !live.notified, "reset after a good probe")

	// No live remote run: the watchdog does nothing at all.
	agent_run_remote_live_reset()
	calls := _arr_count("")
	agent_run_remote_watchdog(t0 + 400_000)
	testing.expect_value(t, _arr_count(""), calls)
}

@(test)
agent_run_remote_target_refuses_other_agents_and_other_bridges_runs :: proc(t: ^testing.T) {
	env := _arr_begin("refuse")
	defer _arr_end(t, &env)
	id := _arr_start(t, &env)
	serve :: proc(type, run_id, agent: string) -> string {
		text, _ := json.marshal(contracts.Agent_Run_Command{type = type, command_id = "c", run_id = run_id, agent_instance_id = agent}, allocator = context.temp_allocator)
		reply := _arr_as_target(string(text))
		out := strings.clone(reply, context.temp_allocator)
		delete(reply)
		return out
	}
	reply := serve(contracts.AGENT_RUN_STATUS_COMMAND, id, "inst_somebody_else")
	testing.expect(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, `"code":"forbidden"`), reply)
	reply = serve(contracts.AGENT_RUN_KILL_COMMAND, id, "")
	testing.expect(t, strings.contains(reply, `"code":"forbidden"`), reply)
	other := agent_run_new_id(ARR_CALLER, context.temp_allocator)
	reply = serve(contracts.AGENT_RUN_STATUS_COMMAND, other, ARR_AGENT)
	testing.expect(t, strings.contains(reply, `"code":"not_found"`), reply)
	// A start spec bound to another bridge is refused (and never spawns).
	spec, _ := json.marshal(contracts.Agent_Run_Enc_Spec{cmd = "x", cwd = env.root, timestamp = bridge_now_unix_ms(), nonce = "00112233445566778899aabbccddeeff", bridge_id = ARR_CALLER, session_id = id, kind = contracts.AGENT_RUN_ENC_SPEC_KIND, boot_id = bridge_unseal_boot_id()}, allocator = context.temp_allocator)
	fresh := agent_run_new_id(ARR_TARGET, context.temp_allocator)
	start, _ := json.marshal(contracts.Agent_Run_Command{type = contracts.AGENT_RUN_START_COMMAND, command_id = "c", run_id = fresh, agent_instance_id = ARR_AGENT, enc_spec = strings.concatenate({ARR_SEAL_PREFIX, string(spec)}, context.temp_allocator)}, allocator = context.temp_allocator)
	reply = _arr_as_target(string(start))
	testing.expect(t, strings.contains(reply, `"code":"forbidden"`), reply)
	delete(reply)
	testing.expect_value(t, _arr.spawns, 1)
}

@(private = "file")
_arr_outbox_count :: proc(env: ^Arr_Env) -> int {
	dir := agent_run_dir(env.root)
	defer delete(dir)
	entries := bridge_shell_exited_outbox_load(dir, bridge_now_unix_ms())
	defer delete(entries)
	for e in entries do bridge_shell_exited_outbox_entry_free(e)
	return len(entries)
}

@(test)
agent_run_remote_exit_report_stays_until_the_hub_acks_it :: proc(t: ^testing.T) {
	env := _arr_begin("ack")
	defer _arr_end(t, &env)
	id := _arr_start(t, &env, background = true)
	_arr_finish(id, 0)
	testing.expect_value(t, len(_arr.queued), 1)
	// Sent is not handled: the report stays on disk.
	testing.expect_value(t, _arr_outbox_count(&env), 1)
	bridge_config.daemon_id = ARR_TARGET
	agent_run_outbox_drain() // inside the resend interval: not handed again
	testing.expect_value(t, len(_arr.queued), 1)
	// No ack in time (the Hub could not write the notice, or the socket dropped): re-sent.
	agent_run_hub_resend_ms = 0
	agent_run_outbox_drain()
	testing.expect_value(t, len(_arr.queued), 2)
	testing.expect_value(t, _arr_outbox_count(&env), 1)
	// The ack, through the WS handler, removes it; nothing is sent after that.
	ack, _ := json.marshal(contracts.Agent_Run_Exited_Ack_Wire{type = contracts.AGENT_RUN_EXITED_ACK_COMMAND, command_id = "cmd_ack", run_id = id}, allocator = context.temp_allocator)
	bridge_hub_cmd_agent_run_exited_ack(nil, string(ack))
	testing.expect_value(t, _arr_outbox_count(&env), 0)
	agent_run_outbox_mark_pending()
	agent_run_outbox_drain()
	bridge_config.daemon_id = ARR_CALLER
	testing.expect_value(t, len(_arr.queued), 2)
}

@(test)
agent_run_remote_wait_ends_on_the_poll_when_the_push_is_lost :: proc(t: ^testing.T) {
	env := _arr_begin("poll")
	defer _arr_end(t, &env)
	agent_run_remote_poll_ms = 100
	id := _arr_start(t, &env)
	_arr_write_output(&env, id, 2)
	th := thread.create_and_start(proc() {
		time.sleep(250 * time.Millisecond)
		// The run ends on the target, but no agent_run_wait_wake ever arrives.
		sync.mutex_lock(&_arr.mu)
		_arr.status_override = "exited"
		sync.mutex_unlock(&_arr.mu)
	})
	a, text := _arr_rpc(t, "run.wait", fmt.tprintf(`{{"run_id":"%s","timeout_ms":30000}}`, id))
	thread.join(th); thread.destroy(th)
	testing.expect(t, a.ok && strings.contains(text, "out 2"), text)
	testing.expect(t, _arr_count(fmt.tprintf("GET api/v1/bridges/%s/agent-runs/%s/status", ARR_TARGET, id)) >= 3, "polled more than once")
}

@(test)
agent_run_remote_reply_frames_are_json :: proc(t: ^testing.T) {
	message := "bad \"cwd\"\nsecond line \\ done"
	reply := agent_run_reply_error("cmd \"1\"", "invalid_cwd", message)
	defer delete(reply)
	frame: contracts.Agent_Run_Result_Wire
	testing.expect(t, json.unmarshal_string(reply, &frame, allocator = context.temp_allocator) == nil, reply)
	e, has := frame.error.?
	testing.expect(t, has && !frame.ok && frame.type == contracts.AGENT_RUN_RESULT_FRAME && frame.command_id == "cmd \"1\"", reply)
	testing.expect(t, e.code == "validation_failed" && e.cause == "invalid_cwd" && e.message == message, reply)

	ok := agent_run_reply_from_local("c2", `{"v":1,"id":"","ok":true,"data":{"run_id":"run_x","label":"a \"b\"\nc"}}`)
	defer delete(ok)
	frame = {}
	testing.expect(t, json.unmarshal_string(ok, &frame, allocator = context.temp_allocator) == nil, ok)
	obj, is_obj := frame.data.(json.Object)
	testing.expect(t, frame.ok && is_obj && obj["label"].(json.String) == "a \"b\"\nc", ok)
	_, has = frame.error.?
	testing.expect(t, !has, ok)

	failed := agent_run_reply_from_local("c3", `{"ok":false,"error":{"code":"output_reclaimed","message":"gone \"now\""}}`)
	defer delete(failed)
	frame = {}
	testing.expect(t, json.unmarshal_string(failed, &frame, allocator = context.temp_allocator) == nil, failed)
	e, has = frame.error.?
	testing.expect(t, has && e.code == "gone" && e.cause == "output_reclaimed" && e.message == "gone \"now\"", failed)
}
