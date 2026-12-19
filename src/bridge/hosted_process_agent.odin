package main

// Agents on the hosted-process core (hosted_process.odin, docs/hosted-processes.md), PTY and ACP
// alike. The key is the agent instance id; the generation is the Hub's run_count. ham-pty-host lists
// pipe (ACP) children in the same roster as PTY ones, so one kind covers both transports.
//
//   start      bridge_runtime_launch_agent_pty_host and acp_runtime_launch / acp_runtime_recover_lost
//              spawn through agent_hosted_spawn (hosted_spawn), with a launch record in the ledger.
//   adopt      a live child found after a bridge restart gets back what its exit, activity and wake
//              paths need: startup.pty_pid, startup.rec (run_count), the launch record, the transport.
//              ACP session re-attach stays in acp_runtime_reconcile (launch_epoch semantics).
//   exited     a child that died while the bridge was away is reported once, generation-bound, when
//              the daemon still holds its exit (the tombstone's code). One that left no tombstone has
//              no exit code the Hub would accept; it is recorded here and resolved by the Hub's own
//              generation-bound probe (agent_hosted_report_lost).
//   gate       agent launch, wake and input wait for the first pass (bridge_agent_gate).
//
// Evidence bar: exits nobody observed are reported only on proof (strict_exit), the bar
// bridge_agent_roster_loss_confirmed keeps: a complete roster plus an OS identity that is gone.
// Every report is fenced per launch in the token store (exit_reported), so a run's exit reaches the
// Hub exactly once across bridge restarts.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

AGENT_HOSTED_KIND :: "agent"

// Agent_Hosted_Launch is the launch record kept with the ledger entry (Hosted_Record.launch).
Agent_Hosted_Launch :: struct {
	transport:           string,
	provider, model:     string,
	launch_epoch:        string,
	launched_at_unix_ms: i64,
	project_path:        string,
	token_hash:          string, // the launch's local token (never the token itself)
}

agent_hosted_launch_json :: proc(l: Agent_Hosted_Launch) -> string {
	bytes, err := json.marshal(l, allocator = context.temp_allocator)
	return string(bytes) if err == nil else ""
}

// agent_hosted_launch_parse reads a launch record. Temp.
agent_hosted_launch_parse :: proc(raw: string) -> (l: Agent_Hosted_Launch, ok: bool) {
	if raw == "" do return
	return l, json.unmarshal_string(raw, &l, allocator = context.temp_allocator) == nil
}

// Agent_Hosted_Pass collects the exits a pass decided. They are published after the pass let go of the
// kind lock: publishing reaches the runtime's own locks (an ACP child's dispatcher), and an ACP
// recovery holds those while it spawns, which takes the kind lock.
Agent_Hosted_Pass :: struct {
	exits: [dynamic]Agent_Hosted_Exit, // temp
}

Agent_Hosted_Exit :: struct {
	key:        string,
	run:        int,
	pid:        i32,
	code:       i32,
	rec:        Bridge_Local_Agent_Token_Record, // temp
	launch:     Agent_Hosted_Launch,
	has_launch: bool,
}

agent_hosted_adapter :: proc(pass: ^Agent_Hosted_Pass = nil) -> Hosted_Adapter {
	return {
		kind = AGENT_HOSTED_KIND, data = pass,
		hub_intents = agent_hosted_intents, on_adopt = agent_hosted_adopt, on_exited = agent_hosted_exited, health = agent_hosted_health,
		claim = agent_hosted_claim, release = agent_hosted_release, defer_exit = agent_hosted_defer_exit,
		strict_exit = true,
	}
}

// An ACP (pipe-hosted) child's exit is acp_runtime_reconcile's: it re-attaches a live child, reports
// one that died during an outage (agent_hosted_acp_outage_exit), recovers it on an explicit retry, or
// reports it lost (acp_runtime_lost_status). The pass leaves the daemon entry and the record to it
// (agent_hosted_acp_outage_exit and agent_hosted_acp_exit_handed_on drop the record).
@(private = "file")
agent_hosted_defer_exit :: proc(a: ^Hosted_Adapter, key: string, generation: int) -> bool {
	return agent_hosted_pipe_hosted(key, generation)
}

// agent_hosted_pipe_hosted: whether this run of the instance is a pipe-hosted (ACP) launch, from its
// launch record, or for a launch from before the ledger, from the ACP journal of its launch epoch.
agent_hosted_pipe_hosted :: proc(key: string, run: int) -> bool {
	if launch, _, found := agent_hosted_launch_of(key, run); found {
		return contracts.runtime_transport_capabilities(launch.transport).pipe_hosted
	}
	epoch := bridge_agent_instance_launch_epoch(key)
	defer delete(epoch)
	if epoch == "" do return false
	base := bridge_shell_data_dir()
	defer delete(base)
	path, ok := acp_state_path(base, key, epoch)
	defer delete(path)
	return ok && os.exists(path)
}

// agent_hosted_acp_exit_handed_on: an ACP terminal path (lost, stop confirmed, terminal checkpoint)
// reported the instance's current run as ended. Its launch is fenced and its record dropped, so no
// pass decides it again. The caller may hold the instance's lifecycle lock and acp_runtime_mu (both
// before the kind lock; a pass never takes acp_runtime_mu).
agent_hosted_acp_exit_handed_on :: proc(instance: string) {
	run := bridge_agent_instance_run_count(instance)
	if run <= 0 do return
	if rec, found := bridge_agent_run_record(instance, run, context.temp_allocator); found {
		if bridge_agent_launch_mark_exit_reported(instance, rec.token_hash) && bridge_agent_exit_observer != nil {
			bridge_agent_exit_observer(instance, run, false)
		}
	}
	agent_hosted_forget(instance, run)
}

// agent_hosted_acp_outage_exit: the startup ACP reconcile found the current run's child dead (a
// tombstone of its generation, or confirmed gone with its daemon) while the bridge was away. A death
// during the outage is reported exited, as a PTY agent's is (REQ-HP-4, drill step 3), not recovered
// in place: with the tombstone's exit code, bound to the run (bridge_agent_publish_exit_bound), or
// without one through the Hub's own probe (agent_hosted_report_lost). The Hub accepts a terminal
// status only with that evidence, so a bare "stopped" would never reach it. The run's record is
// dropped, so no pass decides it again. The caller holds the instance's lifecycle lock (before the
// kind lock) and not acp_runtime_mu.
agent_hosted_acp_outage_exit :: proc(instance: string, run: int, exit: Hosted_Exit) -> bool {
	if run <= 0 do return false
	decided := Agent_Hosted_Pass{exits = make([dynamic]Agent_Hosted_Exit, context.temp_allocator)}
	adapter := agent_hosted_adapter(&decided)
	reported: bool
	{
		sync.mutex_guard(hosted_kind_lock(AGENT_HOSTED_KIND))
		reported, _ = agent_hosted_exited(&adapter, instance, run, exit)
	}
	agent_hosted_forget(instance, run)
	for e in decided.exits {
		if !agent_hosted_still_current(e.key, e.run, e.rec.token_hash) do continue
		agent_hosted_restore(e.key, e.run, e.pid, e.rec, e.launch, e.has_launch, alive = false)
		_ = bridge_agent_publish_exit_bound(e.key, e.pid, e.code, e.run)
	}
	return reported
}

// agent_hosted_env is where agents run: this bridge's data dir and daemon. Temp.
agent_hosted_env :: proc() -> Hosted_Env {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	return {strings.clone(data_dir, context.temp_allocator), hosted_daemon_provider()}
}

// ── Start ───────────────────────────────────────────────────────────────────

// agent_hosted_spawn is the one way an agent child starts. The caller holds the instance's lifecycle
// lock (taken before the kind lock). replace_live: a PTY launch has already rotated the run's token,
// so a live child of the same run is replaced, as before this core. pipe_generation is a heap clone
// for a pipe child, "" otherwise.
agent_hosted_spawn :: proc(instance: string, run_count: int, req: ^Pty_Host_Spawn_Request, launch: Agent_Hosted_Launch, replace_live: bool) -> (pid: i32, pipe_generation: string, reused: bool, code: string) {
	env := agent_hosted_env()
	adapter := agent_hosted_adapter()
	spec := Hosted_Spawn {
		key = instance, generation = run_count, spec_digest = launch.transport, request = req,
		launch = agent_hosted_launch_json(launch), replace_live = replace_live,
	}
	// An ACP child is spawned through the pipe protocol, which binds its pipe generation; a PTY child
	// through the plain Spawn, as before.
	if req.mode == .Pipe do spec.pipe_generation = &pipe_generation
	pid, reused, code = hosted_spawn(&env, &adapter, spec)
	return
}

// acp_hosted_spawn_pipe is an ACP child's spawn (launch and recovery), with the signature of
// pty_host_spawn_pipe so it stays the acp_runtime_io seam. The run is the instance's current token
// record (a recovery re-issues the token under the same run_count). A live child of the same run is
// never replaced here: the daemon refused that before this core too. The reply's generation is the
// daemon's pipe generation, which the ACP journal binds to.
acp_hosted_spawn_pipe :: proc(socket: string, req: Pty_Host_Spawn_Request) -> (Pty_Host_Reply, bool) {
	request := req
	rec, has_rec := acp_runtime_current_record(req.instance)
	defer if has_rec { delete(rec.token_hash); delete(rec.agent_instance_id); delete(rec.instance_token) }
	epoch := extract_json_string(req.meta_json, "launch_epoch", "", context.temp_allocator) if req.has_meta else ""
	launch := Agent_Hosted_Launch {
		transport = "acp", launch_epoch = epoch, launched_at_unix_ms = bridge_local_now_unix_ms(),
		token_hash = rec.token_hash if has_rec else "",
	}
	run := rec.run_count if has_rec else bridge_agent_instance_run_count(req.instance)
	pid, generation, reused, code := agent_hosted_spawn(req.instance, run, &request, launch, replace_live = false)
	if code != "" || reused || generation == "" {
		delete(generation)
		return {}, false
	}
	return Pty_Host_Reply{kind = .Spawned, pid = pid, generation = generation}, true
}

// agent_hosted_note_running records a child whose spawn reply was lost but whose launch was then
// confirmed (bridge_pty_host_startup_launch): hosted_spawn dropped its record on the failed reply.
agent_hosted_note_running :: proc(instance: string, run_count: int, pid: i32, launch: Agent_Hosted_Launch) {
	env := agent_hosted_env()
	sync.mutex_guard(hosted_kind_lock(AGENT_HOSTED_KIND))
	daemon_id, _ := env.daemon.identity(env.daemon.data)
	record := Hosted_Record{AGENT_HOSTED_KIND, instance, run_count, launch.transport, hosted_identity_of(pid), daemon_id, .Running, agent_hosted_launch_json(launch)}
	_ = hosted_ledger_save(env.data_dir, record)
}

// agent_hosted_forget drops the ledger record of a run whose exit or stop was handed on elsewhere.
// The caller may hold the instance's lifecycle lock.
agent_hosted_forget :: proc(instance: string, run_count: int) {
	env := agent_hosted_env()
	hosted_forget_run(env.data_dir, AGENT_HOSTED_KIND, instance, run_count)
}

// agent_hosted_forget_all: a confirmed stop ends every run of the instance.
agent_hosted_forget_all :: proc(instance: string) {
	agent_hosted_forget(instance, max(int))
}

// ── Gate ────────────────────────────────────────────────────────────────────

@(private = "file")
bridge_agent_gate_armed: bool

// bridge_agent_gate_arm: the Hub connection is up, so agent commands may arrive; from now on they
// wait for the first hosted pass. Nothing arms it in a process that never connects (tests that drive
// launch paths directly), so they are not gated.
bridge_agent_gate_arm :: proc() {
	sync.atomic_store(&bridge_agent_gate_armed, true)
}

bridge_agent_gate_disarm :: proc() { // tests only
	sync.atomic_store(&bridge_agent_gate_armed, false)
}

// bridge_agent_gate answers an agent launch, wake or input: "" to go ahead, or the retriable
// bridge_reconciling / pty_host_unreachable (hosted_gate). It never blocks.
bridge_agent_gate :: proc(kick: proc() = bridge_shell_session_reconcile_now) -> string {
	if !sync.atomic_load(&bridge_agent_gate_armed) do return ""
	return hosted_gate(kick = kick)
}

// bridge_agent_gate_error is the launch error for a gate refusal: bridge_reconciling or
// pty_host_unreachable, both retriable infrastructure refusals the Hub does not count against an
// agent (REQ-HP-7).
bridge_agent_gate_error :: proc(refusal: string) -> (detail: string, err: Bridge_Error) {
	code := contracts.Bridge_Log_Code.bridge_reconciling if refusal == "bridge_reconciling" else .pty_host_unreachable
	return refusal, bridge_error(code, retry_after_ms = 2_000)
}

// ── Pass ────────────────────────────────────────────────────────────────────

// bridge_hosted_reconcile_agents runs the core's pass for agents. false when the roster could not be
// read (nothing was touched).
bridge_hosted_reconcile_agents :: proc(data_dir: string) -> bool {
	decided := Agent_Hosted_Pass{exits = make([dynamic]Agent_Hosted_Exit, context.temp_allocator)}
	adapter := agent_hosted_adapter(&decided)
	env := Hosted_Env{data_dir, hosted_daemon_provider()}
	pass, ok := hosted_reconcile_pass(&env, &adapter)
	if ok && pass != {} do fmt.println("hosted: agent pass —", pass)
	if agent_hosted_before_publish != nil do agent_hosted_before_publish()
	// The kind lock is released: publish under each instance's lifecycle lock, as ChildExited does.
	// A launch may have landed in between: only a run that is still the instance's current launch is
	// restored and published; a newer one is never overwritten with the dead run's state.
	for e in decided.exits {
		lifecycle := bridge_agent_lifecycle_enter(e.key)
		if agent_hosted_still_current(e.key, e.run, e.rec.token_hash) {
			agent_hosted_restore(e.key, e.run, e.pid, e.rec, e.launch, e.has_launch, alive = false)
			_ = bridge_agent_publish_exit_bound(e.key, e.pid, e.code, e.run)
		} else {
			fmt.println("hosted: agent exit superseded before it was published —", e.key, "run", e.run)
		}
		bridge_agent_lifecycle_leave(lifecycle)
	}
	return ok
}

// agent_hosted_before_publish runs between a pass and its publishing. Tests only.
agent_hosted_before_publish: proc()

// agent_hosted_still_current: the run is the instance's current one and its launch is the same,
// still valid and not yet handed on.
@(private = "file")
agent_hosted_still_current :: proc(key: string, run: int, token_hash: string) -> bool {
	if bridge_agent_instance_run_count(key) != run do return false
	rec, found := bridge_agent_run_record(key, run, context.temp_allocator)
	return found && rec.token_hash == token_hash && rec.invalidated_at_unix_ms == 0 && !rec.exit_reported
}

// What the Hub wants running here, as this bridge knows it without asking: the current run of every
// instance the daemon holds a child for, whose launch is still valid and whose exit was not handed on.
// A child absent from the roster is the ledger's to decide; legacy children (spawned before the
// ledger, without meta) are found through this intent.
@(private = "file")
agent_hosted_intents :: proc(a: ^Hosted_Adapter, roster: []Hosted_Roster_Entry) -> []Hosted_Intent {
	out := make([dynamic]Hosted_Intent, context.temp_allocator)
	for e in roster {
		if e.has_meta && e.kind != AGENT_HOSTED_KIND do continue
		if !bridge_runtime_instance_id_safe(e.key) do continue
		run := bridge_agent_instance_run_count(e.key)
		if run <= 0 do continue
		rec, found := bridge_agent_run_record(e.key, run, context.temp_allocator)
		if !found || rec.invalidated_at_unix_ms != 0 || rec.exit_reported do continue
		append(&out, Hosted_Intent{key = rec.agent_instance_id, generation = run, pid = rec.process_identity.pid, identity = rec.process_identity})
	}
	return out[:]
}

@(private = "file")
agent_hosted_claim :: proc(a: ^Hosted_Adapter, key: string) -> (rawptr, bool) {
	entry := bridge_agent_lifecycle_try_enter(key)
	return entry, entry != nil
}

@(private = "file")
agent_hosted_release :: proc(a: ^Hosted_Adapter, handle: rawptr) {
	bridge_agent_lifecycle_leave((^Bridge_Agent_Lifecycle)(handle))
}

@(private = "file")
agent_hosted_health :: proc(a: ^Hosted_Adapter, key: string) -> Hosted_Health {
	return .Alive // an agent's liveness is its roster row and its own start-success; no probe
}

// The run's launch record from the ledger, when the record is of that run. Temp.
@(private = "file")
agent_hosted_launch_of :: proc(key: string, run_count: int) -> (launch: Agent_Hosted_Launch, pid: i32, found: bool) {
	env := agent_hosted_env()
	r, had := hosted_ledger_get(env.data_dir, AGENT_HOSTED_KIND, key)
	if !had || r.generation != run_count do return
	launch, found = agent_hosted_launch_parse(r.launch)
	return launch, r.identity.pid, found
}

@(private = "file")
agent_hosted_adopt :: proc(a: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool {
	rec, found := bridge_agent_run_record(key, generation, context.temp_allocator)
	if !found || rec.invalidated_at_unix_ms != 0 do return false // not a launch this bridge may own
	sync.mutex_lock(&bridge_runtime_mutex)
	stopping := bridge_runtime_stop_intent_active_locked(key, bridge_runtime_now_ms())
	sync.mutex_unlock(&bridge_runtime_mutex)
	if stopping do return true // a stop is finishing it; leave its state alone
	launch, _, has_launch := agent_hosted_launch_of(key, generation)
	agent_hosted_restore(key, generation, pid, rec, launch, has_launch, alive = true)
	return true
}

@(private = "file")
agent_hosted_exited :: proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (bool, int) {
	run := generation if generation >= 0 else bridge_agent_instance_run_count(key)
	if run <= 0 do return false, 0
	rec, found := bridge_agent_run_record(key, run, context.temp_allocator)
	if !found || rec.exit_reported do return false, 0
	if rec.invalidated_at_unix_ms != 0 {
		// Stopped (or replaced) here: the stop reported its own status. Nothing more to say.
		_ = bridge_agent_launch_mark_exit_reported(key, rec.token_hash)
		return false, 0
	}
	launch, ledger_pid, has_launch := agent_hosted_launch_of(key, run)
	pid := ledger_pid if ledger_pid > 0 else rec.process_identity.pid
	if exit.lost || !exit.code_set || pid <= 0 {
		sync.mutex_lock(&bridge_runtime_mutex)
		for &inst in bridge_runtime_instances {
			if inst.agent_instance_id == key && inst.startup.rec.run_count == run do bridge_runtime_set_pty_process_alive_locked(key, false)
		}
		sync.mutex_unlock(&bridge_runtime_mutex)
		_ = bridge_agent_launch_mark_exit_reported(key, rec.token_hash)
		agent_hosted_report_lost(key, run)
		if bridge_agent_exit_observer != nil do bridge_agent_exit_observer(key, run, true)
		return true, run
	}
	decided := (^Agent_Hosted_Pass)(a.data)
	if decided == nil do return false, 0 // only a pass reports outage exits
	append(&decided.exits, Agent_Hosted_Exit{key = strings.clone(key, context.temp_allocator), run = run, pid = pid, code = i32(exit.code), rec = rec, launch = launch, has_launch = has_launch})
	return true, run
}

// agent_hosted_report_lost is where an exit with no tombstone (no exit code) goes: the Hub accepts a
// terminal status only with a child's exit evidence, so it resolves these with its own
// generation-bound probe (missing_from_pty_roster), which this bridge answers. The agent_roster_loss
// hint asks the Hub to run that probe now (agent_roster_loss.odin); it is not evidence. The caller
// has already set the run's exit_reported fence, so each lost run is hinted once.
agent_hosted_report_lost :: proc(instance: string, run_count: int) {
	fmt.println("hosted: agent child gone without a tombstone —", instance, "run", run_count, "(hinting the Hub to probe)")
	bridge_agent_roster_loss_note(instance, run_count)
}

// agent_hosted_restore gives an adopted (or outage-dead) child back the runtime state its exit,
// activity and wake paths read. The caller holds the instance's lifecycle lock.
@(private = "file")
agent_hosted_restore :: proc(key: string, run: int, pid: i32, rec: Bridge_Local_Agent_Token_Record, launch: Agent_Hosted_Launch, has_launch, alive: bool) {
	heap := runtime.heap_allocator()
	now := bridge_runtime_now_ms()
	{
		sync.mutex_lock(&bridge_runtime_mutex)
		defer sync.mutex_unlock(&bridge_runtime_mutex)
		snap, known := bridge_runtime_instance_snapshot_locked(key)
		// A roster sighting repairs lost or terminal state, but never promotes a child that is still
		// starting or overwrites current activity. An ACP child is only "starting" here: its session
		// readiness is acp_runtime_reconcile's to restore. A dead child is never shown running first.
		if !known || !bridge_runtime_status_active(snap.runtime_status) {
			acp := has_launch && contracts.runtime_transport_capabilities(launch.transport).session_ready_gate
			status := "unreachable" if !alive else ("starting" if acp else "running")
			bridge_runtime_set_status_locked(key, status, "idle", now, true, .pty_reconcile_live_child if alive else .pty_reconcile_no_live_child)
		}
		for &inst in bridge_runtime_instances {
			if inst.agent_instance_id != key do continue
			if inst.startup.rec.token_hash != rec.token_hash || inst.startup.pty_pid != pid || inst.startup.rec.run_count != run {
				old := inst.startup.rec
				delete(old.token_hash, heap); delete(old.agent_instance_id, heap); delete(old.instance_token, heap)
				delete(inst.startup.launch_key, heap)
				bridge_startup_generation += 1
				// Readiness was settled before the restart: nothing to relay again.
				inst.startup = Bridge_Startup_State {
					generation = bridge_startup_generation, rec = bridge_startup_clone_rec(rec, heap),
					launch_key = strings.clone(rec.token_hash, heap), pty_pid = pid, ready_delivered = true,
				}
				if inst.process_exit.run_count != run || inst.process_exit.pid != pid do inst.process_exit = {}
			}
			transport := launch.transport if has_launch && launch.transport != "" else inst.runtime_transport
			if transport == "" do transport = pty_agent_runtime.transport
			if inst.runtime_transport != transport do inst.runtime_transport = strings.clone(transport, heap)
			if alive do bridge_runtime_set_pty_process_alive_locked(key, true)
			break
		}
	}
	if _, recorded := bridge_runtime_get_launch(key); !recorded {
		launched_at_ns: i64
		if has_launch && launch.launched_at_unix_ms > 0 {
			launched_at_ns = time.tick_now()._nsec - (time.to_unix_nanoseconds(time.now()) - launch.launched_at_unix_ms * 1_000_000)
		}
		transport := launch.transport if has_launch else ""
		bridge_runtime_record_launch(Bridge_Runtime_Launch {
			agent_instance_id = strings.clone(key, heap), run_dir = bridge_runtime_default_run_dir(key),
			project_path = strings.clone(launch.project_path, heap), pane_id = fmt.aprintf("pty-host:%d", pid, allocator = heap),
			effective_transport = strings.clone(transport, heap), launch_epoch = strings.clone(launch.launch_epoch, heap),
			provider_sym = contracts.bridge_log_provider_sym(launch.provider), launched_at_ns = launched_at_ns,
		})
	}
	if alive do bridge_agent_remember_process(key, rec.token_hash, pid)
}
