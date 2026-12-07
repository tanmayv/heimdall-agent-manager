package main

// Bridge-owned agent runs (`ham-ctl shell run`), Phase 2 of the agent-only shell
// redesign (design artifact art_18eee3f2f229fe9b, §2.3 and §4 "Phase 2").
//
// WHAT THIS FILE OWNS. An agent run is a one-shot command an agent asks THIS bridge
// to execute. Everything about it lives here, on this bridge: the in-memory record,
// the on-disk metadata (<data_dir>/agent_runs/<run_id>.json), the captured output
// (<data_dir>/agent_runs/<run_id>.out) and the caller's per-agent ledger
// (<data_dir>/agent_runs/ledgers/<agent_instance_id>.json). A local run makes NO Hub
// HTTP call, sends NO Hub WS frame and creates NO Hub SQLite row: it is served
// entirely by the agent.run.* local RPCs in agent_api.odin.
//
// WHAT IT REUSES rather than rebuilds:
//   - ham-pty-host spawn / signal / ChildExited for crash-surviving supervision. No
//     PTY stream worker is attached and nothing is encrypted: the daemon tees the
//     child's output to the .out file and that file is the only consumer.
//   - shell_cwd.odin (cwd validation), shell_output_sanitize.odin (read-time escape
//     stripping), shell_output_retention.odin (5-day .out reclaim and tombstones,
//     driven by the same 1h-debounced trigger), shell_exited_outbox.odin (durable
//     at-least-once envelopes) and agent_run_waiters.odin's waiter registry.
//   - The existing 30s shell exit sweep thread (shell_exit_sweep.odin): it also
//     enforces the 30-minute cap, finalizes lost exits and evicts terminal runs from
//     RAM. There is no thread per run.
//
// RUN IDS ARE SELF-ROUTING: run_<target_bridge_hex16>_<rand12>. The owning bridge is
// readable from the id alone, so status/log/kill never need a lookup service. A run
// id naming another bridge is served through the Hub's stateless relay
// (agent_run_remote.odin).
//
// EXIT NOTIFICATION. A run's end is written as an `agent_run_exited` envelope into a
// durable outbox rooted at <data_dir>/agent_runs (the shell_exited_outbox code, its
// own directory) when somebody must hear about it:
//   - a LOCAL run with notify_on_exit (born background, a foreground whose waiter
//     left while it was live, or one recovered after a bridge restart): drained
//     locally into the agent's notice path;
//   - a REMOTE run (started through the Hub relay by an agent on another bridge),
//     always: handed to the Hub WS exit queue, which removes the envelope only once
//     the frame is sent. The Hub wakes the caller's waiter and, for notify_on_exit,
//     routes a durable notice to the agent's own bridge.

import "base:runtime"
import "core:crypto"
import json "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

AGENT_RUN_ID_PREFIX :: contracts.AGENT_RUN_ID_PREFIX
AGENT_RUN_DIR_NAME :: "agent_runs"
AGENT_RUN_LEDGER_DIR_NAME :: "ledgers"
AGENT_RUN_SPEC_SUFFIX :: ".json"

// The 30-minute hard cap, measured from spawn.
AGENT_RUN_HARD_TIMEOUT_MS :: i64(30 * 60 * 1000)
// Terminal runs leave RAM this long after they finish; later reads come from disk.
AGENT_RUN_EVICT_AFTER_MS :: i64(5 * 60 * 1000)
// Log reads look at a bounded window from the END of the .out file, growing it only
// while it holds fewer lines than asked for, never past the max.
AGENT_RUN_LOG_WINDOW_BYTES :: 64 * 1024
AGENT_RUN_LOG_WINDOW_MAX_BYTES :: 1024 * 1024
// A paged (--offset/--limit/--grep) read streams the file and stops at this much output.
AGENT_RUN_LOG_PAGE_MAX_BYTES :: 256 * 1024
AGENT_RUN_LOG_CHUNK_BYTES :: 64 * 1024
// How often a parked foreground wait checks that its caller is still connected.
AGENT_RUN_PEER_CHECK_MS :: 1000
// Ledger bounds (caller side): terminal entries live 5 days (the .out retention),
// at most 256 entries, and a remote `running` entry with no exit after 45 minutes
// (the 30-minute cap plus grace) is given up on as `unreachable_expired`.
AGENT_RUN_LEDGER_MAX_ENTRIES :: 256
AGENT_RUN_LEDGER_TERMINAL_TTL_MS :: i64(5 * 24 * 60 * 60 * 1000)
AGENT_RUN_LEDGER_REMOTE_EXPIRE_MS :: i64(45 * 60 * 1000)
AGENT_RUN_LEDGER_CMD_PREVIEW :: 120
AGENT_RUN_STATUS_UNREACHABLE_EXPIRED :: "unreachable_expired"

Agent_Run_Status :: enum {
	Running,
	Exited,
	Killed,
	Timed_Out,
	Failed,
	// The bridge restarted while the run was live and found its process gone with
	// no recorded exit: nobody observed how it ended.
	Failed_Bridge_Restart,
}

agent_run_status_str :: proc(s: Agent_Run_Status) -> string {
	switch s {
	case .Running:               return "running"
	case .Exited:                return "exited"
	case .Killed:                return "killed"
	case .Timed_Out:             return "timed_out"
	case .Failed:                return "failed"
	case .Failed_Bridge_Restart: return "failed_bridge_restart"
	}
	return "failed"
}

agent_run_status_from_str :: proc(s: string) -> Agent_Run_Status {
	switch s {
	case "running":               return .Running
	case "exited":                return .Exited
	case "killed":                return .Killed
	case "timed_out":             return .Timed_Out
	case "failed_bridge_restart": return .Failed_Bridge_Restart
	}
	return .Failed
}

// Agent_Run is one run. In the store its strings belong to the store's heap; every
// copy handed out (agent_run_snapshot / agent_run_lookup) is a clone the caller frees
// with agent_run_free.
Agent_Run :: struct {
	run_id:            string,
	target_bridge_id:  string,
	agent_instance_id: string,
	cmd:               string,
	cwd:               string,
	label:             string,
	started_at:        string,
	pid:               int,
	status:            Agent_Run_Status,
	exit_code:         int,
	exit_code_set:     bool,
	started_unix_ms:   i64,
	finished_unix_ms:  i64,
	deadline_unix_ms:  i64,
	// notify_on_exit: tell the agent when it ends. Set for --bg, and flipped on when a
	// foreground waiter is released (disconnect, wait ceiling) while the run is live.
	notify_on_exit:    bool,
	kill_requested:    bool,
	timeout_requested: bool,
	// remote: started through the Hub relay by an agent hosted on another bridge. Its
	// end is reported to the Hub (never to a local agent), whatever notify_on_exit says.
	remote:            bool,
}

// Agent_Run_Spec is the on-disk shape of <run_id>.json. It is kept after the run ends
// (with its terminal status) so status and log keep working once RAM evicts the run.
Agent_Run_Spec :: struct {
	run_id:            string,
	target_bridge_id:  string,
	agent_instance_id: string,
	cmd:               string,
	cwd:               string,
	label:             string,
	started_at:        string,
	pid:               int,
	status:            string,
	exit_code:         int,
	exit_code_set:     bool,
	started_unix_ms:   i64,
	finished_unix_ms:  i64,
	deadline_unix_ms:  i64,
	notify_on_exit:    bool,
	kill_requested:    bool,
	timeout_requested: bool,
	remote:            bool,
}

agent_run_is_terminal :: proc(s: Agent_Run_Status) -> bool {
	return s != .Running
}

agent_run_clone :: proc(r: Agent_Run, allocator: runtime.Allocator) -> Agent_Run {
	out := r
	out.run_id = strings.clone(r.run_id, allocator)
	out.target_bridge_id = strings.clone(r.target_bridge_id, allocator)
	out.agent_instance_id = strings.clone(r.agent_instance_id, allocator)
	out.cmd = strings.clone(r.cmd, allocator)
	out.cwd = strings.clone(r.cwd, allocator)
	out.label = strings.clone(r.label, allocator)
	out.started_at = strings.clone(r.started_at, allocator)
	return out
}

agent_run_free :: proc(r: Agent_Run, allocator := context.allocator) {
	delete(r.run_id, allocator)
	delete(r.target_bridge_id, allocator)
	delete(r.agent_instance_id, allocator)
	delete(r.cmd, allocator)
	delete(r.cwd, allocator)
	delete(r.label, allocator)
	delete(r.started_at, allocator)
}

// ---- the backend seam ------------------------------------------------------

// Agent_Run_Probe is what the process supervisor knows about one run.
Agent_Run_Probe :: struct {
	in_roster:     bool,
	alive:         bool,
	has_exit_code: bool,
	exit_code:     int,
}

// Agent_Run_Backend is every side effect a run has outside this file: spawning,
// signalling, asking the supervisor about liveness and delivering the agent notice.
// Production uses the pty-host daemon; tests install a fake so they never spawn or
// signal a real process (see pty_host_test_fence_test.odin for why that matters).
//
// THE ROSTER IS THE ONLY LIVENESS AUTHORITY. Every run is spawned by the pty-host,
// so a run absent from a roster that WAS read has nothing supervising it: no
// ChildExited will ever arrive and no signal can reach it. A bare pid is never
// trusted instead: after a host reboot pids are recycled, and an unrelated process
// holding the old pid would keep the run "running" forever. When the roster cannot
// be read the decision is deferred to a later sweep, never guessed.
Agent_Run_Backend :: struct {
	// err is owned by the caller when non-empty.
	spawn:  proc(run_id, cmd, cwd, tee_path: string) -> (pid: int, ok: bool, err: string),
	signal: proc(run_id: string, sig: u8) -> (result: Pty_Host_Signal_Result, exit_code: i32),
	// probe fills out[i] for run_ids[i]; false when the roster could not be read.
	probe:  proc(run_ids: []string, out: []Agent_Run_Probe) -> bool,
	notify: proc(agent_instance_id, run_id, notice: string) -> bool,
	// hub_queue hands a remote run's exit report to the Hub WS exit queue (cloned).
	// The envelope stays on disk until the Hub acks it (agent_run_hub_acked).
	hub_queue: proc(event_json: string),
}

agent_run_backend: Agent_Run_Backend = {
	spawn     = agent_run_pty_spawn,
	signal    = agent_run_pty_signal,
	probe     = agent_run_pty_probe,
	notify    = agent_run_runtime_notify,
	hub_queue = agent_run_hub_queue,
}

// agent_run_hub_queue appends to the queue shell exits use, which sends it on the Hub
// WS loop. No outbox path is given to that queue: a sent frame is not yet a handled
// one, so the envelope is removed only by the Hub's agent_run_exited_ack.
agent_run_hub_queue :: proc(event_json: string) {
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	append(&bridge_shell_exited_outgoing, Bridge_Shell_Exited_Outgoing{event_json = strings.clone(event_json, _agent_run_heap())})
}

// An unacked remote exit report is handed to the Hub queue again after this long
// (the Hub could not apply it, or the socket dropped after the send).
agent_run_hub_resend_ms: i64 = 60_000

// Kill escalation grace (SIGTERM -> SIGKILL). A variable only so tests are not slow.
agent_run_kill_grace_ms := 5000
// Whether starting or recovering a run makes sure the 30s sweep thread runs. Tests
// turn it off and call agent_run_sweep_now themselves with an injected clock.
agent_run_sweep_autostart := true

agent_run_pty_spawn :: proc(run_id, cmd, cwd, tee_path: string) -> (pid: int, ok: bool, err: string) {
	socket, daemon_ok := bridge_pty_host_ensure_daemon()
	if !daemon_ok do return 0, false, strings.clone("pty-host daemon unavailable")
	// ChildExited is how a run's end is observed; make sure somebody is listening.
	bridge_pty_host_events_ensure()

	// sh -c wrapper, no external setsid: see bridge_hub_handle_shell_start.
	argv := bridge_os_shell_argv(cmd)
	cloned_argv := make([]string, len(argv))
	for a, i in argv do cloned_argv[i] = strings.clone(a)
	req := Pty_Host_Spawn_Request{
		instance     = strings.clone(run_id),
		argv         = cloned_argv,
		has_cwd      = cwd != "",
		cwd          = strings.clone(cwd) if cwd != "" else "",
		env          = bridge_shell_child_env(no_pager = true),
		rows         = PTY_HOST_DEFAULT_ROWS,
		cols         = PTY_HOST_DEFAULT_COLS,
		kind         = strings.clone("run"),
		has_kind     = true,
		tee_path     = strings.clone(tee_path),
		has_tee_path = true,
	}
	defer bridge_pty_host_spawn_request_delete(req)
	p, spawned, spawn_err := bridge_pty_host_spawn_detailed(socket, req)
	if !spawned do return 0, false, spawn_err
	delete(spawn_err)
	return int(p), true, ""
}

agent_run_pty_signal :: proc(run_id: string, sig: u8) -> (Pty_Host_Signal_Result, i32) {
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok do return .Refused, 0
	return bridge_pty_host_signal_detailed(&Pty_Host_Client{socket = socket}, run_id, sig)
}

agent_run_pty_probe :: proc(run_ids: []string, out: []Agent_Run_Probe) -> bool {
	socket, ok := bridge_pty_host_ensure_daemon()
	if !ok do return false
	reply, list_ok := bridge_pty_host_list(socket)
	if !list_ok do return false
	defer pty_host_reply_delete(reply)
	for id, i in run_ids {
		out[i] = {}
		for a in reply.agents {
			if a.instance_id != id do continue
			out[i] = Agent_Run_Probe{in_roster = true, alive = a.alive, has_exit_code = a.has_exit_code, exit_code = int(a.exit_code)}
			break
		}
	}
	return true
}

// Gated delivery: push to a live wrapper, else wake the local agent.
agent_run_runtime_notify :: proc(agent_instance_id, run_id, notice: string) -> bool {
	if strings.trim_space(agent_instance_id) == "" do return true // nobody to tell; drop
	return bridge_runtime_notify(agent_instance_id, {kind = .Notification, id = run_id, text = notice, key = run_id, origin = "shell_run"})
}

// ---- ids and paths ---------------------------------------------------------

// agent_run_bridge_hex / agent_run_id_bridge_hex: the self-routing id rules, shared
// with the Hub (contracts/agent_run_wire.odin).
agent_run_bridge_hex :: contracts.agent_run_bridge_hex
agent_run_id_bridge_hex :: contracts.agent_run_id_bridge_hex

// agent_run_id_is_local: the run id routes to this bridge.
agent_run_id_is_local :: proc(run_id: string) -> bool {
	hex, ok := agent_run_id_bridge_hex(run_id)
	if !ok do return false
	local := agent_run_bridge_hex(bridge_config.daemon_id, context.temp_allocator)
	return hex == local
}

agent_run_new_id :: proc(bridge_id: string, allocator := context.allocator) -> string {
	raw: [6]byte
	crypto.rand_bytes(raw[:])
	hex := agent_run_bridge_hex(bridge_id, context.temp_allocator)
	return fmt.aprintf("%s%s_%02x%02x%02x%02x%02x%02x", AGENT_RUN_ID_PREFIX, hex, raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], allocator = allocator)
}

// agent_run_dir is <data_dir>/agent_runs. Always a fresh allocation.
agent_run_dir :: proc(data_dir: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_right(data_dir, "/"), "/", AGENT_RUN_DIR_NAME}, allocator)
}

agent_run_file_path :: proc(dir, run_id, suffix: string, allocator := context.allocator) -> string {
	return strings.concatenate({dir, "/", run_id, suffix}, allocator)
}

@(private = "file")
_agent_run_current_dir :: proc(allocator := context.allocator) -> string {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	return agent_run_dir(data_dir, allocator)
}

// ---- the store -------------------------------------------------------------

// Every string the store holds is allocated from the process heap, never from
// context.allocator: entries are written on RPC threads and freed on the sweep thread
// (same rule as Bridge_Shell_Session_Map, REQ-SHELL-11).
@(private = "file")
_agent_runs: map[string]Agent_Run
@(private = "file")
_agent_runs_mu: sync.Mutex

@(private = "file")
_agent_run_heap :: proc() -> runtime.Allocator { return runtime.default_allocator() }

// Caller holds _agent_runs_mu.
@(private = "file")
_agent_run_insert_locked :: proc(r: Agent_Run) {
	heap := _agent_run_heap()
	if _agent_runs == nil do _agent_runs = make(map[string]Agent_Run, allocator = heap)
	if old, found := _agent_runs[r.run_id]; found {
		key := old.run_id
		delete_key(&_agent_runs, key)
		agent_run_free(old, heap)
	}
	c := agent_run_clone(r, heap)
	_agent_runs[c.run_id] = c
}

// Caller holds _agent_runs_mu.
@(private = "file")
_agent_run_remove_locked :: proc(run_id: string) {
	old, found := _agent_runs[run_id]
	if !found do return
	delete_key(&_agent_runs, old.run_id)
	agent_run_free(old, _agent_run_heap())
}

// agent_run_snapshot returns a clone of the in-RAM record (context.allocator).
agent_run_snapshot :: proc(run_id: string) -> (Agent_Run, bool) {
	sync.mutex_lock(&_agent_runs_mu)
	defer sync.mutex_unlock(&_agent_runs_mu)
	r, found := _agent_runs[run_id]
	if !found do return {}, false
	return agent_run_clone(r, context.allocator), true
}

// agent_run_in_memory is a test seam: whether a run is still held in RAM.
agent_run_in_memory :: proc(run_id: string) -> bool {
	sync.mutex_lock(&_agent_runs_mu)
	defer sync.mutex_unlock(&_agent_runs_mu)
	return run_id in _agent_runs
}

// agent_run_lookup: RAM first, then the on-disk record (a run RAM has evicted).
agent_run_lookup :: proc(run_id: string) -> (Agent_Run, bool) {
	if r, ok := agent_run_snapshot(run_id); ok do return r, true
	if _, valid := agent_run_id_bridge_hex(run_id); !valid do return {}, false
	dir := _agent_run_current_dir()
	defer delete(dir)
	path := agent_run_file_path(dir, run_id, AGENT_RUN_SPEC_SUFFIX)
	defer delete(path)
	return agent_run_load_spec(path)
}

// agent_run_store_reset clears RAM (tests).
agent_run_store_reset :: proc() {
	sync.mutex_lock(&_agent_runs_mu)
	defer sync.mutex_unlock(&_agent_runs_mu)
	heap := _agent_run_heap()
	for _, r in _agent_runs do agent_run_free(r, heap)
	clear(&_agent_runs)
}

// ---- spec persistence --------------------------------------------------------

agent_run_save_spec :: proc(dir: string, r: Agent_Run) -> bool {
	spec := Agent_Run_Spec{
		run_id = r.run_id, target_bridge_id = r.target_bridge_id, agent_instance_id = r.agent_instance_id,
		cmd = r.cmd, cwd = r.cwd, label = r.label, started_at = r.started_at, pid = r.pid,
		status = agent_run_status_str(r.status), exit_code = r.exit_code, exit_code_set = r.exit_code_set,
		started_unix_ms = r.started_unix_ms, finished_unix_ms = r.finished_unix_ms, deadline_unix_ms = r.deadline_unix_ms,
		notify_on_exit = r.notify_on_exit, kill_requested = r.kill_requested, timeout_requested = r.timeout_requested,
		remote = r.remote,
	}
	// Never the temp allocator: this runs on the pty-host events thread (ChildExited)
	// and the sweep thread, which live for the whole daemon.
	payload, merr := json.marshal(spec)
	if merr != nil do return false
	defer delete(payload)
	_ = bridge_make_directory_all(dir)
	path := agent_run_file_path(dir, r.run_id, AGENT_RUN_SPEC_SUFFIX)
	defer delete(path)
	return agent_run_write_atomic(path, payload)
}

agent_run_write_atomic :: proc(path: string, payload: []byte) -> bool {
	tmp := strings.concatenate({path, ".tmp"})
	defer delete(tmp)
	if os.write_entire_file(tmp, payload) != nil {
		fmt.eprintln("bridge agent_run: could not write", tmp)
		return false
	}
	if os.rename(tmp, path) != nil {
		fmt.eprintln("bridge agent_run: could not rename", tmp, "->", path)
		_ = os.remove(tmp)
		return false
	}
	return true
}

// agent_run_load_spec reads one <run_id>.json; the result is a context.allocator clone.
// The decode scratch lives in a local arena (not the temp allocator: the sweep and
// retention threads call this and never reset theirs).
agent_run_load_spec :: proc(path: string) -> (Agent_Run, bool) {
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return {}, false
	defer vm.arena_destroy(&arena)
	scratch := vm.arena_allocator(&arena)
	raw, rerr := os.read_entire_file(path, scratch)
	if rerr != nil do return {}, false
	spec: Agent_Run_Spec
	if json.unmarshal(raw, &spec, allocator = scratch) != nil do return {}, false
	if _, valid := agent_run_id_bridge_hex(spec.run_id); !valid do return {}, false
	r := Agent_Run{
		run_id = spec.run_id, target_bridge_id = spec.target_bridge_id, agent_instance_id = spec.agent_instance_id,
		cmd = spec.cmd, cwd = spec.cwd, label = spec.label, started_at = spec.started_at, pid = spec.pid,
		status = agent_run_status_from_str(spec.status), exit_code = spec.exit_code, exit_code_set = spec.exit_code_set,
		started_unix_ms = spec.started_unix_ms, finished_unix_ms = spec.finished_unix_ms, deadline_unix_ms = spec.deadline_unix_ms,
		notify_on_exit = spec.notify_on_exit, kill_requested = spec.kill_requested, timeout_requested = spec.timeout_requested,
		remote = spec.remote,
	}
	return agent_run_clone(r, context.allocator), true
}

// ---- start -------------------------------------------------------------------

Agent_Run_Start_Error :: struct {
	code:    string,
	message: string, // owned by the caller when non-empty
}

// agent_run_start spawns a run on THIS bridge and returns its id (caller owns it). The
// record is inserted and persisted BEFORE the spawn, so a ChildExited for a command
// that finishes instantly always finds its run, and a crash mid-spawn leaves a spec
// that restart recovery resolves.
//
// A relayed start (remote) passes the run id the caller bridge chose and sealed into
// its enc_spec; it must route to this bridge and must not exist yet. A local start
// passes "" and gets a fresh id.
agent_run_start :: proc(agent_instance_id, cmd, cwd, label: string, background: bool, timeout_ms: i64, now_ms: i64, chosen_run_id := "", remote := false) -> (run_id: string, pid: int, err: Agent_Run_Start_Error) {
	if strings.trim_space(cmd) == "" do return "", 0, {code = "bad_request", message = strings.clone("agent run requires a command (cmd)")}
	if chosen_run_id != "" {
		if !contracts.agent_run_id_routes_to(chosen_run_id, bridge_config.daemon_id) {
			return "", 0, {code = "bad_request", message = strings.clone("run id does not name this bridge")}
		}
		if existing, found := agent_run_lookup(chosen_run_id); found {
			agent_run_free(existing)
			return "", 0, {code = "conflict", message = strings.clone("run id is already in use")}
		}
	}

	cwd_resolved, verdict := bridge_shell_cwd_resolve(cwd)
	defer delete(cwd_resolved)
	if verdict != .Ok do return "", 0, {code = "invalid_cwd", message = bridge_shell_cwd_reject_message(verdict, cwd_resolved)}

	dir := _agent_run_current_dir()
	defer delete(dir)
	if bridge_make_directory_all(dir) != nil && !os.is_dir(dir) {
		return "", 0, {code = "storage_failed", message = strings.concatenate({"cannot create ", dir})}
	}

	limit := AGENT_RUN_HARD_TIMEOUT_MS
	if timeout_ms > 0 && timeout_ms < limit do limit = timeout_ms

	id := strings.clone(chosen_run_id) if chosen_run_id != "" else agent_run_new_id(bridge_config.daemon_id)
	started_at := bridge_format_rfc3339_utc_ms(now_ms) // temp-allocated; cloned by the store
	r := Agent_Run{
		run_id = id, target_bridge_id = bridge_config.daemon_id, agent_instance_id = agent_instance_id,
		cmd = cmd, cwd = cwd_resolved, label = label, started_at = started_at,
		status = .Running, started_unix_ms = now_ms, deadline_unix_ms = now_ms + limit,
		notify_on_exit = background, remote = remote,
	}

	sync.mutex_lock(&_agent_runs_mu)
	_agent_run_insert_locked(r)
	sync.mutex_unlock(&_agent_runs_mu)
	_ = agent_run_save_spec(dir, r)

	tee_path := agent_run_file_path(dir, id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(tee_path)
	spawned_pid, ok, spawn_err := agent_run_backend.spawn(id, cmd, cwd_resolved, tee_path)
	if !ok {
		sync.mutex_lock(&_agent_runs_mu)
		_agent_run_remove_locked(id)
		sync.mutex_unlock(&_agent_runs_mu)
		spec_path := agent_run_file_path(dir, id, AGENT_RUN_SPEC_SUFFIX)
		_ = os.remove(spec_path)
		delete(spec_path)
		_ = os.remove(tee_path)
		delete(id)
		msg := strings.concatenate({"spawn failed: ", spawn_err})
		if spawn_err != "" do delete(spawn_err)
		return "", 0, {code = "spawn_failed", message = msg}
	}

	// Record the pid, unless the run already finished (a ChildExited that beat us
	// here finalized it; the terminal spec it wrote must not be overwritten).
	updated: Agent_Run
	persist := false
	sync.mutex_lock(&_agent_runs_mu)
	if stored, found := &_agent_runs[id]; found {
		stored.pid = spawned_pid
		if !agent_run_is_terminal(stored.status) {
			updated = agent_run_clone(stored^, context.allocator)
			persist = true
		}
	}
	sync.mutex_unlock(&_agent_runs_mu)
	if persist {
		_ = agent_run_save_spec(dir, updated)
		// Display only (agent_run_events.odin): a run that already ended was reported
		// by its finalize, so a late "started" would resurrect a finished row.
		_ = agent_run_event_emit(updated, contracts.AGENT_RUN_EVENT_STARTED)
		agent_run_free(updated)
	}

	r.pid = spawned_pid
	// The ledger belongs to the CALLER's bridge: a relayed run is recorded there by
	// agent_run_remote_start, never here (the agent does not live on this bridge).
	if !remote {
		data_dir := bridge_shell_data_dir()
		defer delete(data_dir)
		agent_run_ledger_record(data_dir, r, now_ms)
	}

	// The 30s sweep enforces the cap and catches lost exits; it may not be running on
	// a bridge whose Hub link never came up. Retention is a create-time trigger.
	if agent_run_sweep_autostart do bridge_shell_session_sweep_ensure_started()
	bridge_shell_output_sweep_if_due()
	return id, spawned_pid, {}
}

// ---- finalize ------------------------------------------------------------------

// agent_run_finalize is THE exit path, shared by ChildExited, the sweep, the kill
// worker and restart recovery: claim the terminal status (once), persist it, update
// the ledger, release waiters and, when the agent asked to be told, enqueue the
// durable notice. Returns false when the run is unknown or already terminal.
agent_run_finalize :: proc(run_id: string, exit_code: int, exit_code_set: bool, forced: Maybe(Agent_Run_Status) = nil, now_ms: i64 = 0) -> bool {
	// Callers include the pty-host events thread, which lives as long as the daemon and
	// never resets its temp allocator: whatever the exit path (wait signalling, the
	// outbox, notice delivery) puts there is released on return.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	now := now_ms if now_ms > 0 else bridge_now_unix_ms()
	final: Agent_Run
	sync.mutex_lock(&_agent_runs_mu)
	r, found := &_agent_runs[run_id]
	if !found || agent_run_is_terminal(r.status) {
		sync.mutex_unlock(&_agent_runs_mu)
		return false
	}
	status: Agent_Run_Status = .Exited
	if f, has := forced.?; has {
		status = f
	} else if r.timeout_requested {
		status = .Timed_Out
	} else if r.kill_requested {
		status = .Killed
	}
	r.status = status
	r.exit_code = exit_code
	r.exit_code_set = exit_code_set
	r.finished_unix_ms = now
	final = agent_run_clone(r^, context.allocator)
	sync.mutex_unlock(&_agent_runs_mu)
	defer agent_run_free(final)

	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	dir := agent_run_dir(data_dir)
	defer delete(dir)
	_ = agent_run_save_spec(dir, final)
	if !final.remote do agent_run_ledger_record(data_dir, final, now)
	_ = agent_run_event_emit(final, contracts.AGENT_RUN_EVENT_EXITED)

	// Terminal state is in the store before any waiter wakes, so a woken waiter
	// re-reading it always sees the end (W3 in agent_run_waiters.odin: additive).
	bridge_shell_wait_signal_exit(run_id, .Exited, exit_code, exit_code_set)

	// A remote run always reports its end to the Hub: the caller's foreground waiter
	// is woken by it even when nobody asked for a notice.
	if final.notify_on_exit || final.remote {
		agent_run_outbox_enqueue(dir, final, now)
		agent_run_outbox_drain()
	}
	return true
}

// agent_run_on_child_exited is the pty-host ChildExited hook for run_ instances.
agent_run_on_child_exited :: proc(instance: string, code: i32) {
	_ = agent_run_finalize(instance, int(code), true)
}

// ---- kill ------------------------------------------------------------------------

Agent_Run_Kill_Result :: enum {
	Not_Found,
	Already_Terminal,
	Killing,
}

Agent_Run_Kill_Ctx :: struct {
	run_id: string,
}

@(private = "file")
_agent_run_kill_workers: int // atomic: live kill workers (tests wait for zero)

// agent_run_kill marks the run killed (or timed out) and starts the SIGTERM -> grace
// -> SIGKILL worker. Idempotent: a second kill of a run already being killed starts
// nothing.
agent_run_kill :: proc(run_id: string, timeout := false) -> Agent_Run_Kill_Result {
	sync.mutex_lock(&_agent_runs_mu)
	r, found := &_agent_runs[run_id]
	if !found {
		sync.mutex_unlock(&_agent_runs_mu)
		return .Not_Found
	}
	if agent_run_is_terminal(r.status) {
		sync.mutex_unlock(&_agent_runs_mu)
		return .Already_Terminal
	}
	already := r.kill_requested || r.timeout_requested
	if timeout do r.timeout_requested = true
	else do r.kill_requested = true
	sync.mutex_unlock(&_agent_runs_mu)
	if already do return .Killing

	ctx := new(Agent_Run_Kill_Ctx, _agent_run_heap())
	ctx.run_id = strings.clone(run_id, _agent_run_heap())
	sync.atomic_add(&_agent_run_kill_workers, 1)
	thread.run_with_data(rawptr(ctx), proc(data: rawptr) {
		ctx := (^Agent_Run_Kill_Ctx)(data)
		defer {
			delete(ctx.run_id, _agent_run_heap())
			free(ctx, _agent_run_heap())
			sync.atomic_sub(&_agent_run_kill_workers, 1)
		}
		agent_run_kill_worker(ctx.run_id)
	})
	return .Killing
}

// agent_run_kill_workers_wait blocks until no kill worker is running (tests).
agent_run_kill_workers_wait :: proc(deadline := 5 * time.Second) -> bool {
	start := time.tick_now()
	for sync.atomic_load(&_agent_run_kill_workers) > 0 {
		if time.tick_since(start) > deadline do return false
		time.sleep(2 * time.Millisecond)
	}
	return true
}

agent_run_kill_worker :: proc(run_id: string) {
	switch result, code := agent_run_backend.signal(run_id, 15); result {
	case .Delivered:
	case .Already_Exited:
		_ = agent_run_finalize(run_id, int(code), true)
		return
	case .Refused:
		// Usually: nothing left to kill and its ChildExited never reached us.
		if agent_run_resolve_gone(run_id) do return
	}
	// Grace period, ended early as soon as the run is observed terminal.
	waited := 0
	for waited < agent_run_kill_grace_ms {
		if r, ok := agent_run_snapshot(run_id); ok {
			terminal := agent_run_is_terminal(r.status)
			agent_run_free(r)
			if terminal do return
		} else {
			return
		}
		time.sleep(50 * time.Millisecond)
		waited += 50
	}
	ids := [1]string{run_id}
	probes: [1]Agent_Run_Probe
	if agent_run_backend.probe(ids[:], probes[:]) && probes[0].in_roster && probes[0].alive {
		if result, _ := agent_run_backend.signal(run_id, 9); result == .Refused {
			fmt.println("bridge agent_run: SIGKILL refused by the pty-host daemon; run still alive", run_id)
		}
	}
}

// agent_run_resolve_gone finalizes a run the supervisor reports gone (exited in the
// roster, or absent from a roster that was read). An unreadable roster decides
// nothing; the next sweep retries. Returns true when it finalized the run.
agent_run_resolve_gone :: proc(run_id: string) -> bool {
	ids := [1]string{run_id}
	probes: [1]Agent_Run_Probe
	if !agent_run_backend.probe(ids[:], probes[:]) do return false
	p := probes[0]
	if p.in_roster {
		if p.alive do return false
		return agent_run_finalize(run_id, p.exit_code, p.has_exit_code)
	}
	return agent_run_finalize(run_id, 0, false)
}

// ---- wait ------------------------------------------------------------------------

Agent_Run_Wait_Outcome :: enum {
	Not_Found,
	Terminal,     // the run ended; read it with agent_run_lookup
	Background,   // the run notifies on exit; the caller is released with the id
	Timed_Out,    // the wait call's own ceiling; the run is unaffected
	Disconnected, // the caller left while the run was live; it now notifies on exit
}

// agent_run_peer_gone reports whether the local RPC caller has hung up. A waiting
// caller sends nothing after its request, so a readable socket means EOF (or a
// protocol violation, treated the same way); poll errors also count as gone.
agent_run_peer_gone :: proc(peer: local_socket.Socket, have_peer: bool) -> bool {
	if !have_peer || !local_socket.valid(peer) do return false
	ready, ok := local_socket.poll_readable(peer, 0)
	return !ok || ready
}

// agent_run_set_notify flips notify_on_exit on for a LIVE run and persists it.
// Returns whether it changed anything (false for a terminal or unknown run).
agent_run_set_notify :: proc(run_id: string) -> bool {
	updated: Agent_Run
	sync.mutex_lock(&_agent_runs_mu)
	r, found := &_agent_runs[run_id]
	if !found || agent_run_is_terminal(r.status) || r.notify_on_exit {
		sync.mutex_unlock(&_agent_runs_mu)
		return false
	}
	r.notify_on_exit = true
	updated = agent_run_clone(r^, context.allocator)
	sync.mutex_unlock(&_agent_runs_mu)
	defer agent_run_free(updated)
	dir := _agent_run_current_dir()
	defer delete(dir)
	_ = agent_run_save_spec(dir, updated)
	if !updated.remote {
		data_dir := bridge_shell_data_dir()
		defer delete(data_dir)
		agent_run_ledger_record(data_dir, updated, bridge_now_unix_ms())
	}
	return true
}

// agent_run_wait parks a foreground caller until the run ends.
//
// REGISTER BEFORE CHECK. The waiter is registered first and the state is read
// second: an exit that lands before the registration is seen by the check, one that
// lands after it signals the registered waiter. There is no window in which an exit
// is missed (a lost wakeup).
//
// The block is sliced into AGENT_RUN_PEER_CHECK_MS steps so a caller that hung up is
// noticed; the run is then switched to notify_on_exit so the agent still learns how it
// ended. The same happens when the wait call's own ceiling elapses.
agent_run_wait :: proc(run_id: string, timeout_ms: int, peer: local_socket.Socket, have_peer: bool) -> Agent_Run_Wait_Outcome {
	w := bridge_shell_wait_register(run_id)
	defer bridge_shell_wait_unregister(run_id, w)

	r, found := agent_run_lookup(run_id)
	if !found do return .Not_Found
	terminal := agent_run_is_terminal(r.status)
	background := r.notify_on_exit
	agent_run_free(r)
	if terminal do return .Terminal
	if background do return .Background

	ms := timeout_ms
	if ms <= 0 || ms > BRIDGE_SHELL_WAIT_MAX_MS do ms = BRIDGE_SHELL_WAIT_MAX_MS
	deadline := time.time_add(time.now(), time.Duration(ms) * time.Millisecond)
	for {
		if agent_run_peer_gone(peer, have_peer) {
			if agent_run_set_notify(run_id) do return .Disconnected
			return .Terminal // ended in the meantime: nothing left to background
		}
		remaining_ms := int(time.diff(time.now(), deadline) / time.Millisecond)
		if remaining_ms <= 0 {
			if agent_run_set_notify(run_id) do return .Timed_Out
			return .Terminal
		}
		step := min(remaining_ms, AGENT_RUN_PEER_CHECK_MS)
		outcome, _, _, _ := bridge_shell_wait_block(w, step)
		switch outcome {
		case .Exited:    return .Terminal
		case .Unknown:   return .Not_Found
		case .Timed_Out:
		}
	}
}

// ---- log reading (bounded) ------------------------------------------------------

Agent_Run_Log :: struct {
	text:        string, // owned by the caller
	truncated:   bool,
	file_size:   i64,
	state:       Bridge_Shell_Output_State,
}

agent_run_output_state :: proc(dir, run_id: string) -> Bridge_Shell_Output_State {
	path := agent_run_file_path(dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(path)
	if os.exists(path) do return .Available
	tomb := agent_run_file_path(dir, run_id, BRIDGE_SHELL_TOMBSTONE_SUFFIX)
	defer delete(tomb)
	if os.exists(tomb) do return .Reclaimed
	return .Absent
}

// agent_run_read_window reads at most max_bytes from the END of path. from_mid says
// the window does not start at byte 0. Never reads the whole file.
agent_run_read_window :: proc(path: string, max_bytes: int, allocator := context.allocator) -> (data: []byte, file_size: i64, from_mid: bool, ok: bool) {
	f, err := os.open(path)
	if err != nil do return nil, 0, false, false
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil do return nil, 0, false, false
	want := i64(max_bytes)
	if want > size do want = size
	start := size - want
	buf := make([]byte, int(want), allocator)
	got := 0
	for got < len(buf) {
		n, rerr := os.read_at(f, buf[got:], start + i64(got))
		if n <= 0 || rerr != nil do break
		got += n
	}
	return buf[:got], size, start > 0, true
}

// agent_run_read_tail returns the last `keep` lines when the output has more than
// `threshold` lines (truncated=true), else all of it — the same contract as
// bridge_shell_tail, but read from a bounded window at the end of the file.
agent_run_read_tail :: proc(dir, run_id: string, threshold, keep: int) -> Agent_Run_Log {
	state := agent_run_output_state(dir, run_id)
	if state != .Available do return {text = strings.clone(""), state = state}
	path := agent_run_file_path(dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(path)

	window := AGENT_RUN_LOG_WINDOW_BYTES
	for {
		raw, size, from_mid, ok := agent_run_read_window(path, window)
		if !ok do return {text = strings.clone(""), state = .Absent}
		chunk := string(raw)
		can_widen := window < AGENT_RUN_LOG_WINDOW_MAX_BYTES && i64(window) < size
		if from_mid {
			// The window's first line is cut; drop it so a partial escape sequence or
			// half a line is never shown.
			if nl := strings.index_byte(chunk, '\n'); nl >= 0 {
				chunk = chunk[nl + 1:]
			} else if can_widen {
				// Not one newline yet (\r progress bars): look further back first.
				delete(raw)
				window = min(window * 4, AGENT_RUN_LOG_WINDOW_MAX_BYTES)
				continue
			}
			// Still no newline at the widest window: show its bytes rather than
			// nothing; the sanitizer drops any escape cut at the window's start.
		}
		sanitized := bridge_shell_sanitize_output(chunk)
		delete(raw)
		if !from_mid {
			tail, truncated := bridge_shell_tail(sanitized, threshold, keep)
			out := strings.clone(tail)
			delete(sanitized)
			return {text = out, truncated = truncated, file_size = size, state = .Available}
		}
		// The file is longer than the window, so it has more lines than the window
		// shows. Enough lines in hand -> keep the last `keep`; otherwise widen.
		tail, cut := bridge_shell_tail(sanitized, keep, keep)
		if cut || !can_widen {
			out := strings.clone(tail)
			delete(sanitized)
			return {text = out, truncated = true, file_size = size, state = .Available}
		}
		delete(sanitized)
		window *= 4
		if window > AGENT_RUN_LOG_WINDOW_MAX_BYTES do window = AGENT_RUN_LOG_WINDOW_MAX_BYTES
	}
}

// agent_run_read_page streams the file in fixed chunks for --offset/--limit/--grep:
// lines are numbered from 1, offset skips that many candidate (post-grep) lines,
// limit caps returned lines (<= 0: no line cap), and the output is also capped at
// AGENT_RUN_LOG_PAGE_MAX_BYTES. Memory is bounded by the chunk plus the output.
agent_run_read_page :: proc(dir, run_id: string, offset, limit: int, grep: string) -> Agent_Run_Log {
	state := agent_run_output_state(dir, run_id)
	if state != .Available do return {text = strings.clone(""), state = state}
	path := agent_run_file_path(dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX)
	defer delete(path)
	f, err := os.open(path)
	if err != nil do return {text = strings.clone(""), state = .Absent}
	defer os.close(f)
	size, _ := os.file_size(f)

	off := max(offset, 0)
	b := strings.builder_make()
	carry := make([dynamic]byte)
	defer delete(carry)
	chunk := make([]byte, AGENT_RUN_LOG_CHUNK_BYTES)
	defer delete(chunk)

	line_no, idx, emitted := 0, 0, 0
	truncated := off > 0
	done := false
	pos: i64 = 0

	handle_line :: proc(raw: []byte, line_no: int, grep: string, off, limit: int, idx, emitted: ^int, b: ^strings.Builder) -> (stop: bool, more: bool) {
		clean := bridge_shell_sanitize_output(string(raw))
		defer delete(clean)
		line := strings.trim_right(clean, "\n")
		if grep != "" && !strings.contains(line, grep) do return false, false
		defer idx^ += 1
		if idx^ < off do return false, false
		if limit > 0 && emitted^ >= limit do return true, true // a candidate beyond the page: stop and say so
		if strings.builder_len(b^) + len(line) + 16 > AGENT_RUN_LOG_PAGE_MAX_BYTES {
			if emitted^ > 0 do return true, true
			// The page's first line alone is over the cap: show its start, not nothing.
			line = line[:max(AGENT_RUN_LOG_PAGE_MAX_BYTES - 16 - 24, 0)]
			for len(line) > 0 && (line[len(line) - 1] & 0xC0) == 0x80 do line = line[:len(line) - 1] // no split rune
			if len(line) > 0 && line[len(line) - 1] >= 0xC0 do line = line[:len(line) - 1]
			if grep != "" {
				strings.write_int(b, line_no)
				strings.write_byte(b, ':')
			}
			strings.write_string(b, line)
			strings.write_byte(b, '\n')
			emitted^ += 1
			return true, true
		}
		if grep != "" {
			strings.write_int(b, line_no)
			strings.write_byte(b, ':')
		}
		strings.write_string(b, line)
		strings.write_byte(b, '\n')
		emitted^ += 1
		return false, false
	}

	for !done && pos < size {
		n, rerr := os.read_at(f, chunk, pos)
		if n <= 0 || rerr != nil do break
		pos += i64(n)
		data := chunk[:n]
		start := 0
		for i in 0 ..< len(data) {
			if data[i] != '\n' do continue
			line_no += 1
			stop, more: bool
			// The line is handed over WITH its '\n': the sanitizer must see a CRLF
			// as a line ending, not as a bare \r that erases the line.
			if len(carry) > 0 {
				append(&carry, ..data[start:i + 1])
				stop, more = handle_line(carry[:], line_no, grep, off, limit, &idx, &emitted, &b)
				clear(&carry)
			} else {
				stop, more = handle_line(data[start:i + 1], line_no, grep, off, limit, &idx, &emitted, &b)
			}
			start = i + 1
			if stop {
				truncated = truncated || more
				done = true
				break
			}
		}
		if !done && start < len(data) {
			append(&carry, ..data[start:])
			// A single line longer than the page cap cannot be shown whole anyway.
			if len(carry) > AGENT_RUN_LOG_PAGE_MAX_BYTES {
				line_no += 1
				stop, more := handle_line(carry[:AGENT_RUN_LOG_PAGE_MAX_BYTES], line_no, grep, off, limit, &idx, &emitted, &b)
				clear(&carry)
				truncated = true
				if stop { truncated = truncated || more; done = true }
			}
		}
	}
	if !done && len(carry) > 0 {
		line_no += 1
		stop, more := handle_line(carry[:], line_no, grep, off, limit, &idx, &emitted, &b)
		if stop do truncated = truncated || more
	}
	return {text = strings.to_string(b), truncated = truncated, file_size = size, state = .Available}
}

// ---- exit notification outbox ---------------------------------------------------

@(private = "file")
_agent_run_outbox_pending: bool // atomic: the outbox may hold undelivered envelopes
@(private = "file")
_agent_run_outbox_mu: sync.Mutex

// Agent_Run_Exited_Event is the durable exit envelope, and for a remote run also the
// frame the Hub receives, so it is the shared wire struct round-tripped through
// core:encoding/json. session_id repeats run_id because the shared outbox files
// envelopes by session id.
Agent_Run_Exited_Event :: contracts.Agent_Run_Exited_Wire

AGENT_RUN_EXITED_EVENT_TYPE :: contracts.AGENT_RUN_EXITED_FRAME

// agent_run_exited_event_json marshals the envelope; "" when it cannot.
agent_run_exited_event_json :: proc(r: Agent_Run, allocator := context.allocator) -> string {
	ev := Agent_Run_Exited_Event{
		type = AGENT_RUN_EXITED_EVENT_TYPE, run_id = r.run_id, session_id = r.run_id, bridge_id = r.target_bridge_id,
		agent_instance_id = r.agent_instance_id, status = agent_run_status_str(r.status), finished_unix_ms = r.finished_unix_ms,
		notify_on_exit = r.notify_on_exit,
	}
	if r.remote do ev.remote = true
	if r.exit_code_set do ev.exit_code = r.exit_code
	payload, err := json.marshal(ev, allocator = allocator)
	if err != nil do return ""
	return string(payload)
}

// agent_run_outbox_enqueue persists the exit notice (at-least-once) under
// <dir>/shell_exited_outbox, reusing the shell outbox's writer and its bounds.
agent_run_outbox_enqueue :: proc(dir: string, r: Agent_Run, now_ms: i64) {
	event := agent_run_exited_event_json(r)
	defer delete(event)
	if event == "" {
		fmt.eprintln("bridge agent_run: could not encode the exit notice for", r.run_id)
		return
	}
	path := bridge_shell_exited_outbox_write(dir, r.run_id, event, now_ms, 0)
	if path != "" do delete(path)
	sync.atomic_store(&_agent_run_outbox_pending, true)
}

// Envelope paths handed to the Hub WS exit queue by this process, and when. A remote
// report stays on disk until the Hub acks it; until then it is handed over again
// every agent_run_hub_resend_ms. The map is rebuilt from the directory on every
// drain, so an acked (removed) envelope falls out of it. A restart starts empty and
// re-hands whatever is still on disk, which is the at-least-once replay.
@(private = "file")
_agent_run_hub_handed: map[string]i64
// Set once the Hub runtime has created its exit queue (bridge_hub_runtime_start).
// Recovery runs before that, so until then remote envelopes stay on disk only.
@(private = "file")
_agent_run_hub_ready: bool // atomic

// agent_run_hub_queue_ready is called by bridge_hub_runtime_start right after it has
// built and restored the exit queue: remote envelopes on disk are handed over now.
agent_run_hub_queue_ready :: proc() {
	sync.atomic_store(&_agent_run_hub_ready, true)
	agent_run_outbox_mark_pending()
	agent_run_outbox_drain()
}

// agent_run_outbox_drain delivers every queued notice and removes the envelopes that
// were accepted: a local run's goes to its agent, a remote run's to the Hub WS exit
// queue. Single-flight; cheap when nothing is pending.
agent_run_outbox_drain :: proc() {
	if !sync.atomic_load(&_agent_run_outbox_pending) do return
	if !sync.mutex_try_lock(&_agent_run_outbox_mu) do return
	defer sync.mutex_unlock(&_agent_run_outbox_mu)
	sync.atomic_store(&_agent_run_outbox_pending, false)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // see agent_run_finalize
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil {
		sync.atomic_store(&_agent_run_outbox_pending, true)
		return
	}
	defer vm.arena_destroy(&arena)
	scratch := vm.arena_allocator(&arena)

	dir := _agent_run_current_dir()
	defer delete(dir)
	entries := bridge_shell_exited_outbox_load(dir, bridge_now_unix_ms())
	defer delete(entries)
	heap := _agent_run_heap()
	now := bridge_now_unix_ms()
	handed := make(map[string]i64, allocator = heap)
	defer {
		for k in _agent_run_hub_handed do delete(k, heap)
		delete(_agent_run_hub_handed)
		_agent_run_hub_handed = handed
	}
	left := 0
	for e in entries {
		defer bridge_shell_exited_outbox_entry_free(e)
		ev: Agent_Run_Exited_Event
		if json.unmarshal_string(e.event_json, &ev, allocator = scratch) != nil || ev.type != AGENT_RUN_EXITED_EVENT_TYPE {
			// Undecodable: it can never name its agent, so retrying it forever helps nobody.
			fmt.eprintln("bridge agent_run: dropping an unreadable exit notice:", e.path)
			bridge_shell_exited_outbox_remove(e.path)
			continue
		}
		if remote, _ := ev.remote.?; remote {
			if !sync.atomic_load(&_agent_run_hub_ready) {
				left += 1 // retried once the Hub queue exists
				continue
			}
			// Hand it to the Hub queue, again if the Hub has not acked it in time. It
			// counts as left: the sweep keeps draining until the ack removes it.
			handed_at, was_handed := _agent_run_hub_handed[e.path]
			if !was_handed || now - handed_at >= agent_run_hub_resend_ms {
				agent_run_backend.hub_queue(e.event_json)
				handed_at = now
			}
			handed[strings.clone(e.path, heap)] = handed_at
			left += 1
			continue
		}
		agent := ev.agent_instance_id
		status := ev.status if ev.status != "" else "exited"
		code_buf: [24]byte
		code := ""
		if c, has := ev.exit_code.?; has do code = fmt.bprintf(code_buf[:], "%d", c)
		notice := bridge_shell_run_notice(e.session_id, status, code)
		defer delete(notice)
		if agent_run_backend.notify(agent, e.session_id, notice) {
			bridge_shell_exited_outbox_remove(e.path)
		} else {
			left += 1
		}
	}
	if left > 0 do sync.atomic_store(&_agent_run_outbox_pending, true)
}

// agent_run_hub_acked is the Hub's agent_run_exited_ack: the report for run_id was
// handled (or will never be accepted), so its envelope is removed. Unknown run ids
// are ignored (an ack for a report already removed).
agent_run_hub_acked :: proc(run_id: string) {
	if _, valid := agent_run_id_bridge_hex(run_id); !valid do return
	sync.mutex_lock(&_agent_run_outbox_mu)
	defer sync.mutex_unlock(&_agent_run_outbox_mu)
	dir := _agent_run_current_dir()
	defer delete(dir)
	entries := bridge_shell_exited_outbox_load(dir, bridge_now_unix_ms())
	defer delete(entries)
	heap := _agent_run_heap()
	for e in entries {
		defer bridge_shell_exited_outbox_entry_free(e)
		if e.session_id != run_id do continue
		bridge_shell_exited_outbox_remove(e.path)
		for k in _agent_run_hub_handed do if k == e.path {
			delete_key(&_agent_run_hub_handed, k)
			delete(k, heap)
			break
		}
	}
}

// agent_run_outbox_mark_pending makes the next drain look at the directory (startup).
agent_run_outbox_mark_pending :: proc() {
	sync.atomic_store(&_agent_run_outbox_pending, true)
}

// ---- the 30s sweep ----------------------------------------------------------------

// agent_run_sweep_now runs inside the existing 30s shell exit sweep thread:
//   1. evicts terminal runs from RAM AGENT_RUN_EVICT_AFTER_MS after they ended
//      (no waiter parked on them; reads then come from disk);
//   2. enforces the 30-minute deadline through the normal kill path (timed_out);
//   3. finalizes runs whose ChildExited was lost: the roster says exited, or a roster
//      that was read does not list the run at all (see Agent_Run_Backend: the roster
//      is the only liveness authority; an unreadable roster defers to the next tick);
//   4. retries undelivered exit notices;
//   5. probes this bridge's agents' live REMOTE runs (agent_run_remote_watchdog),
//      which is a no-op when there are none.
// Cheap when idle: no live run means no daemon RPC. Its scratch memory is the
// caller's temp allocator; the sweep thread frees it after every tick.
agent_run_sweep_now :: proc(now_ms: i64) {
	live := make([dynamic]string, context.temp_allocator)
	overdue := make([dynamic]string, context.temp_allocator)
	sync.mutex_lock(&_agent_runs_mu)
	evict := make([dynamic]string, context.temp_allocator)
	for id, r in _agent_runs {
		if agent_run_is_terminal(r.status) {
			if now_ms - r.finished_unix_ms >= AGENT_RUN_EVICT_AFTER_MS do append(&evict, strings.clone(id, context.temp_allocator))
			continue
		}
		if r.pid <= 0 do continue // still spawning
		append(&live, strings.clone(id, context.temp_allocator))
		if now_ms >= r.deadline_unix_ms && !r.timeout_requested && !r.kill_requested {
			append(&overdue, strings.clone(id, context.temp_allocator))
		}
	}
	for id in evict {
		if bridge_shell_wait_count(id) > 0 do continue
		_agent_run_remove_locked(id)
	}
	sync.mutex_unlock(&_agent_runs_mu)

	for id in overdue {
		fmt.println("bridge agent_run: run", id, "reached its time limit; killing it")
		_ = agent_run_kill(id, timeout = true)
	}

	if len(live) > 0 {
		probes := make([]Agent_Run_Probe, len(live), context.temp_allocator)
		if agent_run_backend.probe(live[:], probes) {
			for id, i in live {
				p := probes[i]
				if p.in_roster {
					if !p.alive && agent_run_finalize(id, p.exit_code, p.has_exit_code, now_ms = now_ms) {
						fmt.println("bridge agent_run sweep: finalized", id, "— exited, its ChildExited was never received")
					}
					continue
				}
				if agent_run_finalize(id, 0, false, now_ms = now_ms) {
					fmt.println("bridge agent_run sweep: finalized", id, "as lost — the pty-host no longer supervises it")
				}
			}
		}
	}
	agent_run_outbox_drain()
	agent_run_remote_watchdog(now_ms)
}

// ---- restart recovery ---------------------------------------------------------------

// agent_run_recover runs once at bridge start. Every <run_id>.json still saying
// `running` belonged to the previous bridge process:
//   - the roster lists it alive          -> adopted back into RAM;
//   - the roster lists it exited         -> finalized with that code;
//   - the roster was read, run absent    -> failed_bridge_restart (nothing supervises
//     it; a pid that is "alive" is never trusted, see Agent_Run_Backend);
//   - the roster could not be read       -> kept running in RAM; the 30s sweep
//     resolves it once the roster is readable again.
// A recovered run's foreground waiter died with the old bridge, so every recovered run
// notifies on exit, and the ones finalized here go through the durable outbox now.
// A `running` record minted for a DIFFERENT bridge id (the bridge re-enrolled while
// reusing its data dir) can never be served or finalized here; it is closed on disk
// as failed_bridge_restart so retention can reclaim it.
agent_run_recover :: proc(now_ms: i64) {
	dir := _agent_run_current_dir()
	defer delete(dir)
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil do return
	defer os.file_info_slice_delete(infos, context.allocator)

	recovered := make([dynamic]Agent_Run)
	defer {
		for r in recovered do agent_run_free(r)
		delete(recovered)
	}
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, AGENT_RUN_SPEC_SUFFIX) do continue
		r, ok := agent_run_load_spec(info.fullpath)
		if !ok do continue
		if agent_run_is_terminal(r.status) {
			agent_run_free(r)
			continue
		}
		if r.target_bridge_id != bridge_config.daemon_id {
			r.status = .Failed_Bridge_Restart
			r.finished_unix_ms = now_ms
			_ = agent_run_save_spec(dir, r)
			fmt.println("bridge agent_run: run", r.run_id, "belongs to bridge", r.target_bridge_id, "(not this one); closed as failed_bridge_restart")
			agent_run_free(r)
			continue
		}
		append(&recovered, r)
	}

	agent_run_outbox_mark_pending()
	// Remote runs this bridge's agents started elsewhere: the watchdog's working set.
	{
		data_dir := bridge_shell_data_dir()
		defer delete(data_dir)
		agent_run_remote_recover(data_dir, now_ms)
	}
	if len(recovered) > 0 {
		ids := make([]string, len(recovered))
		defer delete(ids)
		for r, i in recovered do ids[i] = r.run_id
		probes := make([]Agent_Run_Probe, len(recovered))
		defer delete(probes)
		have_roster := agent_run_backend.probe(ids, probes)

		for &r, i in recovered {
			r.notify_on_exit = true
			sync.mutex_lock(&_agent_runs_mu)
			_agent_run_insert_locked(r)
			sync.mutex_unlock(&_agent_runs_mu)

			p := probes[i]
			switch {
			case !have_roster:
				_ = agent_run_save_spec(dir, r)
				fmt.println("bridge agent_run: pty-host roster unreadable; run", r.run_id, "kept running until a sweep can resolve it")
			case p.in_roster && p.alive:
				_ = agent_run_save_spec(dir, r)
				fmt.println("bridge agent_run: adopted live run", r.run_id, "after restart")
			case p.in_roster:
				_ = agent_run_finalize(r.run_id, p.exit_code, p.has_exit_code, now_ms = now_ms)
			case:
				_ = agent_run_finalize(r.run_id, 0, false, Agent_Run_Status.Failed_Bridge_Restart, now_ms)
				fmt.println("bridge agent_run: run", r.run_id, "was lost across a bridge restart; marked failed_bridge_restart")
			}
		}
	}
	agent_run_outbox_drain()
	// Live adoptions need the sweep (cap + lost exits); pending notices need retries.
	if agent_run_sweep_autostart && (len(recovered) > 0 || sync.atomic_load(&_agent_run_outbox_pending) || agent_run_remote_live_count() > 0) {
		bridge_shell_session_sweep_ensure_started()
	}
}

// ---- retention (piggybacks on the 1h-debounced shell output sweep) ----------------

// agent_run_output_is_live: a run whose output must not be reclaimed. RAM decides
// when it holds the run; otherwise the on-disk record does (terminal records are
// kept, so the presence of a .json alone says nothing about liveness).
agent_run_output_is_live :: proc(dir, run_id: string, spec_ids: ^map[string]bool) -> bool {
	if r, ok := agent_run_snapshot(run_id); ok {
		live := !agent_run_is_terminal(r.status)
		agent_run_free(r)
		return live
	}
	if spec_ids == nil || !spec_ids^[run_id] do return false
	path := agent_run_file_path(dir, run_id, AGENT_RUN_SPEC_SUFFIX)
	defer delete(path)
	r, ok := agent_run_load_spec(path)
	if !ok do return false
	defer agent_run_free(r)
	return !agent_run_is_terminal(r.status)
}

// agent_run_retention_sweep reclaims run output (.out, 5 days, tombstoned), terminal
// run records (.json, same 5 days) and ledgers untouched for 5 days. Called from
// bridge_shell_output_sweep_if_due, so it inherits that debounce and its triggers.
agent_run_retention_sweep :: proc(now_ms: i64) -> (outputs, tombstones, records, ledgers: int) {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	dir := agent_run_dir(data_dir)
	defer delete(dir)
	outputs, tombstones = bridge_output_sweep_dir(dir, now_ms, agent_run_output_is_live)

	cutoff := now_ms - AGENT_RUN_LEDGER_TERMINAL_TTL_MS
	if infos, rerr := os.read_directory_by_path(dir, -1, context.allocator); rerr == nil {
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			if info.type != .Regular || !strings.has_suffix(info.name, AGENT_RUN_SPEC_SUFFIX) do continue
			if time.to_unix_nanoseconds(info.modification_time) / 1_000_000 >= cutoff do continue
			run_id := info.name[:len(info.name) - len(AGENT_RUN_SPEC_SUFFIX)]
			if _, valid := agent_run_id_bridge_hex(run_id); !valid do continue
			if agent_run_output_is_live(dir, run_id, nil) do continue
			r, ok := agent_run_load_spec(info.fullpath)
			if ok {
				live := !agent_run_is_terminal(r.status)
				agent_run_free(r)
				if live do continue
			}
			if os.remove(info.fullpath) == nil do records += 1
		}
	}
	ledgers = agent_run_ledger_sweep(data_dir, now_ms)
	return
}

// ---- the caller-side per-agent ledger -----------------------------------------------

Agent_Run_Ledger_Entry :: struct {
	run_id:           string,
	target_bridge_id: string,
	cmd_preview:      string,
	cwd:              string,
	mode:             string, // "fg" | "bg"
	started_at_ms:    i64,
	updated_at_ms:    i64,
	last_status:      string,
	exit_code:        int,
	has_exit_code:    bool,
}

Agent_Run_Ledger :: struct {
	agent_instance_id: string,
	entries:           [dynamic]Agent_Run_Ledger_Entry,
}

@(private = "file")
_agent_run_ledger_mu: sync.Mutex

agent_run_ledger_dir :: proc(data_dir: string, allocator := context.allocator) -> string {
	return strings.concatenate({strings.trim_right(data_dir, "/"), "/", AGENT_RUN_DIR_NAME, "/", AGENT_RUN_LEDGER_DIR_NAME}, allocator)
}

// agent_run_ledger_path: the agent id is reduced to [A-Za-z0-9_-] so it cannot name a
// file outside the ledger directory.
agent_run_ledger_path :: proc(data_dir, agent_instance_id: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, strings.trim_right(data_dir, "/"))
	strings.write_string(&b, "/" + AGENT_RUN_DIR_NAME + "/" + AGENT_RUN_LEDGER_DIR_NAME + "/")
	for ch in agent_instance_id {
		switch {
		case ch >= 'a' && ch <= 'z', ch >= 'A' && ch <= 'Z', ch >= '0' && ch <= '9', ch == '_', ch == '-':
			strings.write_rune(&b, ch)
		case:
			strings.write_byte(&b, '_')
		}
	}
	strings.write_string(&b, ".json")
	return strings.to_string(b)
}

agent_run_ledger_status_terminal :: proc(status: string) -> bool {
	return status != "running"
}

// agent_run_ledger_prune applies the inline bounds, in place:
//   - a REMOTE `running` entry older than 45 minutes becomes unreachable_expired;
//   - terminal entries not updated for 5 days are dropped;
//   - over 256 entries, the oldest terminal entries go first, then the oldest overall.
agent_run_ledger_prune :: proc(entries: ^[dynamic]Agent_Run_Ledger_Entry, now_ms: i64, local_bridge_id: string) {
	for &e in entries {
		if e.last_status == "running" && e.target_bridge_id != local_bridge_id && now_ms - e.started_at_ms > AGENT_RUN_LEDGER_REMOTE_EXPIRE_MS {
			e.last_status = AGENT_RUN_STATUS_UNREACHABLE_EXPIRED
			e.updated_at_ms = now_ms
		}
	}
	for i := len(entries) - 1; i >= 0; i -= 1 {
		e := entries[i]
		if agent_run_ledger_status_terminal(e.last_status) && now_ms - e.updated_at_ms > AGENT_RUN_LEDGER_TERMINAL_TTL_MS {
			ordered_remove(entries, i)
		}
	}
	for len(entries) > AGENT_RUN_LEDGER_MAX_ENTRIES {
		victim := -1
		for e, i in entries {
			if !agent_run_ledger_status_terminal(e.last_status) do continue
			if victim < 0 || e.updated_at_ms < entries[victim].updated_at_ms do victim = i
		}
		if victim < 0 {
			for e, i in entries {
				if victim < 0 || e.started_at_ms < entries[victim].started_at_ms do victim = i
			}
		}
		ordered_remove(entries, victim)
	}
}

// agent_run_ledger_load reads a ledger into `allocator` (an arena in every caller).
agent_run_ledger_load :: proc(path: string, allocator: runtime.Allocator) -> Agent_Run_Ledger {
	ledger := Agent_Run_Ledger{entries = make([dynamic]Agent_Run_Ledger_Entry, allocator)}
	raw, rerr := os.read_entire_file(path, allocator)
	if rerr != nil do return ledger
	if json.unmarshal(raw, &ledger, allocator = allocator) != nil {
		fmt.eprintln("bridge agent_run: corrupt ledger, starting over:", path)
		ledger = Agent_Run_Ledger{entries = make([dynamic]Agent_Run_Ledger_Entry, allocator)}
	}
	return ledger
}

// agent_run_ledger_upsert records (or updates) one run in its agent's ledger and
// prunes inline before writing. Every write is one atomic file replace.
agent_run_ledger_upsert :: proc(data_dir, agent_instance_id: string, entry: Agent_Run_Ledger_Entry, now_ms: i64) {
	if strings.trim_space(agent_instance_id) == "" do return
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return
	defer vm.arena_destroy(&arena)
	alloc := vm.arena_allocator(&arena)

	sync.mutex_lock(&_agent_run_ledger_mu)
	defer sync.mutex_unlock(&_agent_run_ledger_mu)

	path := agent_run_ledger_path(data_dir, agent_instance_id, alloc)
	ledger := agent_run_ledger_load(path, alloc)
	ledger.agent_instance_id = agent_instance_id
	replaced := false
	for &e in ledger.entries {
		if e.run_id != entry.run_id do continue
		started := e.started_at_ms
		e = entry
		if started > 0 do e.started_at_ms = started
		replaced = true
		break
	}
	if !replaced do append(&ledger.entries, entry)
	agent_run_ledger_prune(&ledger.entries, now_ms, bridge_config.daemon_id)

	payload, merr := json.marshal(ledger, allocator = alloc)
	if merr != nil do return
	_ = bridge_make_directory_all(agent_run_ledger_dir(data_dir, alloc))
	_ = agent_run_write_atomic(path, payload)
}

// agent_run_ledger_set_status patches the status of a run already in the agent's
// ledger (a remote run's end, observed by the caller bridge). Unknown runs, and a
// terminal entry asked to go back to "running", are left alone. Returns whether it
// wrote. The whole read-modify-write is under the ledger lock.
agent_run_ledger_set_status :: proc(data_dir, agent_instance_id, run_id, status: string, exit_code: int, has_exit_code: bool, now_ms: i64) -> bool {
	if strings.trim_space(agent_instance_id) == "" do return false
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return false
	defer vm.arena_destroy(&arena)
	alloc := vm.arena_allocator(&arena)

	sync.mutex_lock(&_agent_run_ledger_mu)
	defer sync.mutex_unlock(&_agent_run_ledger_mu)
	path := agent_run_ledger_path(data_dir, agent_instance_id, alloc)
	ledger := agent_run_ledger_load(path, alloc)
	changed := false
	for &e in ledger.entries {
		if e.run_id != run_id do continue
		if agent_run_ledger_status_terminal(e.last_status) && !agent_run_ledger_status_terminal(status) do break
		if e.last_status == status && e.has_exit_code == has_exit_code && e.exit_code == exit_code do break
		e.last_status = status
		e.exit_code = exit_code
		e.has_exit_code = has_exit_code
		e.updated_at_ms = now_ms
		changed = true
		break
	}
	if !changed do return false
	ledger.agent_instance_id = agent_instance_id
	agent_run_ledger_prune(&ledger.entries, now_ms, bridge_config.daemon_id)
	payload, merr := json.marshal(ledger, allocator = alloc)
	if merr != nil do return false
	return agent_run_write_atomic(path, payload)
}

// agent_run_ledger_find returns one entry of the agent's ledger (cloned into allocator).
agent_run_ledger_find :: proc(data_dir, agent_instance_id, run_id: string, allocator: runtime.Allocator) -> (Agent_Run_Ledger_Entry, bool) {
	sync.mutex_lock(&_agent_run_ledger_mu)
	defer sync.mutex_unlock(&_agent_run_ledger_mu)
	path := agent_run_ledger_path(data_dir, agent_instance_id, allocator)
	ledger := agent_run_ledger_load(path, allocator)
	for e in ledger.entries do if e.run_id == run_id do return e, true
	return {}, false
}

// agent_run_ledger_record is the upsert the run lifecycle calls.
agent_run_ledger_record :: proc(data_dir: string, r: Agent_Run, now_ms: i64) {
	preview := r.cmd
	if len(preview) > AGENT_RUN_LEDGER_CMD_PREVIEW do preview = preview[:AGENT_RUN_LEDGER_CMD_PREVIEW]
	agent_run_ledger_upsert(data_dir, r.agent_instance_id, Agent_Run_Ledger_Entry{
		run_id = r.run_id, target_bridge_id = r.target_bridge_id, cmd_preview = preview, cwd = r.cwd,
		mode = "bg" if r.notify_on_exit else "fg", started_at_ms = r.started_unix_ms, updated_at_ms = now_ms,
		last_status = agent_run_status_str(r.status), exit_code = r.exit_code, has_exit_code = r.exit_code_set,
	}, now_ms)
}

// agent_run_ledger_list returns the agent's ledger, pruned, newest first, at most
// `limit` entries (<= 0: all). Everything is allocated in `allocator` (an arena in
// every caller); agent.run.list marshals the result.
agent_run_ledger_list :: proc(data_dir, agent_instance_id: string, limit: int, now_ms: i64, allocator: runtime.Allocator) -> []Agent_Run_Ledger_Entry {
	sync.mutex_lock(&_agent_run_ledger_mu)
	path := agent_run_ledger_path(data_dir, agent_instance_id, allocator)
	ledger := agent_run_ledger_load(path, allocator)
	sync.mutex_unlock(&_agent_run_ledger_mu)
	agent_run_ledger_prune(&ledger.entries, now_ms, bridge_config.daemon_id)

	// The in-RAM record is fresher than the ledger for a local run.
	for &e in ledger.entries {
		if r, ok := agent_run_snapshot(e.run_id); ok {
			e.last_status = strings.clone(agent_run_status_str(r.status), allocator)
			e.exit_code = r.exit_code
			e.has_exit_code = r.exit_code_set
			agent_run_free(r)
		}
	}
	slice.sort_by(ledger.entries[:], proc(a, b: Agent_Run_Ledger_Entry) -> bool { return a.started_at_ms > b.started_at_ms })
	entries := ledger.entries[:]
	if limit > 0 && len(entries) > limit do entries = entries[:limit]
	return entries
}

// agent_run_ledger_sweep deletes ledgers not written for 5 days: an agent that has
// not started or finished a run in that long has nothing left the ledger could point
// at (output retention is the same 5 days), and a retired agent's file goes with it.
agent_run_ledger_sweep :: proc(data_dir: string, now_ms: i64) -> (removed: int) {
	dir := agent_run_ledger_dir(data_dir)
	defer delete(dir)
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil do return 0
	defer os.file_info_slice_delete(infos, context.allocator)
	cutoff := now_ms - AGENT_RUN_LEDGER_TERMINAL_TTL_MS
	sync.mutex_lock(&_agent_run_ledger_mu)
	defer sync.mutex_unlock(&_agent_run_ledger_mu)
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") do continue
		if time.to_unix_nanoseconds(info.modification_time) / 1_000_000 >= cutoff do continue
		if os.remove(info.fullpath) == nil do removed += 1
	}
	return
}

// ---- JSON rendering ---------------------------------------------------------------

// Agent_Run_View is every agent.run.* response body: the run's fields, plus whichever
// of the optional groups an op fills (output for wait/log, output_state for status,
// one release flag and a message for a released wait or a kill). Maybe + omitempty
// keeps an unset field out of the JSON rather than sending a zero.
Agent_Run_View :: struct {
	run_id:            string,
	bridge_id:         string,
	status:            string,
	pid:               int,
	cmd:               string,
	cwd:               string,
	label:             string,
	start_time:        string,
	background:        bool,
	exit_code:         Maybe(int) `json:"exit_code,omitempty"`,
	execution_time_ms: Maybe(i64) `json:"execution_time_ms,omitempty"`,
	elapsed_ms:        Maybe(i64) `json:"elapsed_ms,omitempty"`,
	output:            Maybe(string) `json:"output,omitempty"`,
	truncated:         Maybe(bool) `json:"truncated,omitempty"`,
	output_size_bytes: Maybe(i64) `json:"output_size_bytes,omitempty"`,
	output_state:      string `json:"output_state,omitempty"`,
	timed_out:         Maybe(bool) `json:"timed_out,omitempty"`,
	disconnected:      Maybe(bool) `json:"disconnected,omitempty"`,
	already_terminal:  Maybe(bool) `json:"already_terminal,omitempty"`,
	killing:           Maybe(bool) `json:"killing,omitempty"`,
	message:           string `json:"message,omitempty"`,
}

Agent_Run_List_View :: struct {
	runs: []Agent_Run_Ledger_Entry,
}

// agent_run_view borrows r's strings; it must not outlive r.
agent_run_view :: proc(r: Agent_Run, now_ms: i64) -> Agent_Run_View {
	v := Agent_Run_View{
		run_id = r.run_id, bridge_id = r.target_bridge_id, status = agent_run_status_str(r.status), pid = r.pid,
		cmd = r.cmd, cwd = r.cwd, label = r.label, start_time = r.started_at, background = r.notify_on_exit,
	}
	if agent_run_is_terminal(r.status) {
		if r.exit_code_set do v.exit_code = r.exit_code
		v.execution_time_ms = max(r.finished_unix_ms - r.started_unix_ms, 0)
	} else {
		v.elapsed_ms = max(now_ms - r.started_unix_ms, 0)
	}
	return v
}

agent_run_view_set_output :: proc(v: ^Agent_Run_View, log: Agent_Run_Log) {
	v.output = log.text
	v.truncated = log.truncated
	v.output_size_bytes = log.file_size
}

// agent_run_response_data marshals a response body into a local RPC success reply.
agent_run_response_data :: proc(request_id: string, body: $T) -> string {
	payload, err := json.marshal(body)
	if err != nil do return bridge_local_response_error(request_id, "internal", "could not encode the agent run response")
	defer delete(payload)
	return bridge_local_response_data(request_id, string(payload))
}

// ---- local RPCs: agent.run.{start,wait,status,log,list,kill} ------------------------

// agent_run_rpc serves every agent.run.* local op. Scope: a caller sees and controls
// only runs its own agent instance started.
// A run on another bridge (its id names that bridge, or start names it) goes through
// the Hub relay (agent_run_remote.odin); the target bridge enforces the same scope.
agent_run_rpc :: proc(request_id, op, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	switch op {
	case "run.start":  return agent_run_rpc_start(request_id, params, rec)
	case "run.list":   return agent_run_rpc_list(request_id, params, rec)
	case "run.wait", "run.status", "run.log", "run.kill":
	case:
		return bridge_local_response_error(request_id, "bad_request", strings.concatenate({"unknown local op: ", op}, context.temp_allocator))
	}

	run_id := strings.trim_space(bridge_local_extract_json_string(params, "run_id", "", context.temp_allocator))
	if run_id == "" do return bridge_local_response_error(request_id, "bad_request", "agent run requires <run_id>")
	if _, valid := agent_run_id_bridge_hex(run_id); !valid {
		return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	}
	if !agent_run_id_is_local(run_id) do return agent_run_remote_rpc(request_id, op, run_id, params, rec)

	r, found := agent_run_lookup(run_id)
	if !found do return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	owner_ok := r.agent_instance_id == "" || rec.agent_instance_id == "" || r.agent_instance_id == rec.agent_instance_id
	agent_run_free(r)
	if !owner_ok do return bridge_local_response_error(request_id, "forbidden", "that run belongs to a different agent instance")

	switch op {
	case "run.wait":   return agent_run_rpc_wait(request_id, run_id, params)
	case "run.status": return agent_run_rpc_status(request_id, run_id)
	case "run.log":    return agent_run_rpc_log(request_id, run_id, params)
	case "run.kill":   return agent_run_rpc_kill(request_id, run_id)
	}
	return bridge_local_response_error(request_id, "bad_request", "unknown local op")
}

agent_run_rpc_start :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	target := strings.trim_space(bridge_local_extract_json_string(params, "bridge_id", "", context.temp_allocator))
	if target != "" && target != bridge_config.daemon_id do return agent_run_remote_rpc_start(request_id, params, rec, target)
	cmd := bridge_local_extract_json_string(params, "cmd", "", context.temp_allocator)
	cwd := bridge_local_extract_json_string(params, "cwd", "", context.temp_allocator)
	label := bridge_local_extract_json_string(params, "label", "", context.temp_allocator)
	background := bridge_agent_params_bool(params, "background")
	timeout_ms := i64(bridge_local_extract_json_int(params, "timeout_ms", 0))

	now := bridge_now_unix_ms()
	run_id, _, err := agent_run_start(rec.agent_instance_id, cmd, cwd, label, background, timeout_ms, now)
	if err.code != "" {
		defer delete(err.message)
		return bridge_local_response_error(request_id, err.code, err.message)
	}
	defer delete(run_id)
	r, ok := agent_run_lookup(run_id)
	if !ok do return bridge_local_response_error(request_id, "internal", "run vanished after start")
	defer agent_run_free(r)
	return agent_run_response_data(request_id, agent_run_view(r, now))
}

// agent_run_terminal_json renders a finished run with its tailed output — the answer
// a foreground caller gets. Same tail contract as the shell path: more than 200
// lines -> the last 100, truncated=true.
agent_run_terminal_json :: proc(request_id, run_id: string) -> string {
	r, ok := agent_run_lookup(run_id)
	if !ok do return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	defer agent_run_free(r)
	dir := _agent_run_current_dir()
	defer delete(dir)
	log := agent_run_read_tail(dir, run_id, BRIDGE_SHELL_TAIL_THRESHOLD, BRIDGE_SHELL_TAIL_KEEP)
	defer delete(log.text)
	if log.state == .Reclaimed do return bridge_local_response_error(request_id, BRIDGE_SHELL_OUTPUT_RECLAIMED_CODE, BRIDGE_SHELL_OUTPUT_RECLAIMED_MESSAGE)
	v := agent_run_view(r, bridge_now_unix_ms())
	agent_run_view_set_output(&v, log)
	return agent_run_response_data(request_id, v)
}

// Agent_Run_Release says why a caller got the run back without its end.
Agent_Run_Release :: enum {
	None,
	Timed_Out,
	Disconnected,
	Already_Terminal,
	Killing,
}

agent_run_released_json :: proc(request_id, run_id: string, release: Agent_Run_Release, message: string) -> string {
	r, ok := agent_run_lookup(run_id)
	if !ok do return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	defer agent_run_free(r)
	v := agent_run_view(r, bridge_now_unix_ms())
	switch release {
	case .None:
	case .Timed_Out:        v.timed_out = true
	case .Disconnected:     v.disconnected = true
	case .Already_Terminal: v.already_terminal = true
	case .Killing:          v.killing = true
	}
	v.message = message
	return agent_run_response_data(request_id, v)
}

agent_run_rpc_wait :: proc(request_id, run_id, params: string) -> string {
	timeout_ms := bridge_local_extract_json_int(params, "timeout_ms", BRIDGE_SHELL_WAIT_DEFAULT_MS)
	switch agent_run_wait(run_id, timeout_ms, bridge_local_request_peer, bridge_local_request_peer_set) {
	case .Not_Found:
		return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	case .Terminal:
		return agent_run_terminal_json(request_id, run_id)
	case .Background:
		return agent_run_released_json(request_id, run_id, .None, "Run is in the background; you will be notified when it finishes.")
	case .Timed_Out:
		return agent_run_released_json(request_id, run_id, .Timed_Out, "Still running; the wait ended but the run was not affected. You will be notified when it finishes.")
	case .Disconnected:
		// Nobody is left to read this; the run now notifies on exit.
		return agent_run_released_json(request_id, run_id, .Disconnected, "Caller disconnected; the run continues in the background.")
	}
	return bridge_local_response_error(request_id, "internal", "unknown wait outcome")
}

agent_run_rpc_status :: proc(request_id, run_id: string) -> string {
	r, ok := agent_run_lookup(run_id)
	if !ok do return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	defer agent_run_free(r)
	dir := _agent_run_current_dir()
	defer delete(dir)
	v := agent_run_view(r, bridge_now_unix_ms())
	state := agent_run_output_state(dir, run_id)
	switch state {
	case .Available: v.output_state = "available"
	case .Reclaimed: v.output_state = "reclaimed"
	case .Absent:    v.output_state = "absent"
	}
	if state == .Available {
		path := agent_run_file_path(dir, run_id, BRIDGE_SHELL_OUTPUT_SUFFIX, context.temp_allocator)
		if info, err := os.stat(path, context.temp_allocator); err == nil do v.output_size_bytes = info.size
	}
	return agent_run_response_data(request_id, v)
}

// agent.run.log: `tail` (lines, default 100) reads from the end of the file;
// `offset`/`limit`/`grep` page through it. Neither reads the whole file into RAM.
agent_run_rpc_log :: proc(request_id, run_id, params: string) -> string {
	offset := bridge_local_extract_json_int(params, "offset", 0)
	limit := bridge_local_extract_json_int(params, "limit", 0)
	grep := bridge_local_extract_json_string(params, "grep", "", context.temp_allocator)
	tail := bridge_local_extract_json_int(params, "tail", 0)
	// threshold (optional, >= tail): show everything up to this many lines and only
	// cut to `tail` beyond it, the foreground-run contract (200 -> last 100). A remote
	// foreground wait reads its run's output through this op.
	threshold := bridge_local_extract_json_int(params, "threshold", 0)

	dir := _agent_run_current_dir()
	defer delete(dir)
	log: Agent_Run_Log
	if offset > 0 || limit > 0 || grep != "" {
		log = agent_run_read_page(dir, run_id, offset, limit, grep)
	} else {
		if tail <= 0 do tail = BRIDGE_SHELL_TAIL_KEEP
		if threshold < tail do threshold = tail
		log = agent_run_read_tail(dir, run_id, threshold, tail)
	}
	defer delete(log.text)
	if log.state == .Reclaimed do return bridge_local_response_error(request_id, BRIDGE_SHELL_OUTPUT_RECLAIMED_CODE, BRIDGE_SHELL_OUTPUT_RECLAIMED_MESSAGE)

	r, ok := agent_run_lookup(run_id)
	if !ok do return bridge_local_response_error(request_id, "not_found", strings.concatenate({"no agent run with id ", run_id}, context.temp_allocator))
	defer agent_run_free(r)
	v := agent_run_view(r, bridge_now_unix_ms())
	agent_run_view_set_output(&v, log)
	return agent_run_response_data(request_id, v)
}

agent_run_rpc_kill :: proc(request_id, run_id: string) -> string {
	result := agent_run_kill(run_id)
	if result == .Not_Found {
		// Evicted from RAM, so it ended a while ago: answer with its record.
		return agent_run_released_json(request_id, run_id, .Already_Terminal, "Run had already finished.")
	}
	if result == .Already_Terminal do return agent_run_released_json(request_id, run_id, .Already_Terminal, "Run had already finished.")
	return agent_run_released_json(request_id, run_id, .Killing, "Kill sent (SIGTERM, then SIGKILL after a grace period).")
}

agent_run_rpc_list :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	if strings.trim_space(rec.agent_instance_id) == "" do return agent_run_response_data(request_id, Agent_Run_List_View{runs = {}})
	limit := bridge_local_extract_json_int(params, "limit", 0)
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return bridge_local_response_error(request_id, "internal", "out of memory")
	defer vm.arena_destroy(&arena)
	runs := agent_run_ledger_list(data_dir, rec.agent_instance_id, limit, bridge_now_unix_ms(), vm.arena_allocator(&arena))
	return agent_run_response_data(request_id, Agent_Run_List_View{runs = runs})
}
