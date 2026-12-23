package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// Force reset (force stop / force restart): end an instance's process by its
// id and forget every local record of it, so the next launch starts clean.
//
// The run and pid fences of stop_agent protect a newer run from an old command.
// They also refuse the one child an operator needs gone: a process whose run the
// Hub and the Bridge disagree about. A force reset names no run. It holds the
// per-instance lifecycle lock, so it cannot interleave with a launch.
//
// Force is the operator's last resort and must always recover the instance: it
// kills every process it can find (the daemon's child, any recorded OS identity,
// any process carrying the instance id) and then, whatever it could verify,
// clears every local marker and ends stopped. What it could not verify is
// reported as a warning, never as a refusal. It is not ordered behind queued
// commands for the agent, which may be stuck; a launch it overtakes is refused
// by the revoked-run floor.

Bridge_Force_Reset :: struct {
	ok: bool,
	outcome: string,       // contracts.FORCE_RESET_* when ok
	pid: i32,              // the process killed, or the one that blocks the reset
	local_run_count: int,  // newest run this Bridge has recorded
	cause, message: string, // failure, when !ok (static or temp strings)
	warning: string,       // what could not be verified, when ok (static or temp)
}

// The OS and daemon operations, replaceable in tests.
Bridge_Force_Reset_Ops :: struct {
	roster: proc(socket: string) -> Pty_Host_Reply,
	kill, close: proc(socket, id: string) -> bool,
	read: proc(pid: i32) -> Bridge_Agent_Process_View,
	reap: proc(identity: Bridge_Agent_Process_Identity) -> bool,
	scan: proc(id: string) -> (found: bool, view: Bridge_Agent_Process_View, scanned: bool),
}

BRIDGE_FORCE_RESET_OPS := Bridge_Force_Reset_Ops {
	roster = bridge_pty_liveness_roster_at,
	// A daemon that stops answering must not hold the instance's lifecycle lock.
	kill = proc(socket, id: string) -> bool {
		frame := pty_host_encode_signal(id, 9)
		defer delete(frame)
		reply, ok := pty_host_request_deadline(socket, frame, BRIDGE_FORCE_RESET_DAEMON_MS)
		defer pty_host_reply_delete(reply)
		return ok && (reply.kind == .Closed || reply.kind == .Already_Exited)
	},
	close = proc(socket, id: string) -> bool {
		frame := pty_host_encode_close(id)
		defer delete(frame)
		reply, ok := pty_host_request_deadline(socket, frame, BRIDGE_FORCE_RESET_DAEMON_MS)
		defer pty_host_reply_delete(reply)
		closed := ok && reply.kind == .Closed
		if closed do bridge_pty_host_untrack_instance_provider(id)
		return closed
	},
	read = bridge_agent_process_os_read,
	reap = bridge_agent_process_kill_orphan,
	scan = bridge_agent_process_find_by_instance,
}

BRIDGE_FORCE_RESET_DAEMON_MS :: 10_000
BRIDGE_FORCE_RESET_EXIT_POLLS :: 80
BRIDGE_FORCE_RESET_EXIT_POLL :: 25 * time.Millisecond

bridge_agent_force_reset :: proc(instance_id: string, hub_run: int) -> Bridge_Force_Reset {
	return bridge_agent_force_reset_with(instance_id, hub_run, BRIDGE_FORCE_RESET_OPS)
}

bridge_agent_force_reset_with :: proc(instance_id: string, hub_run: int, ops: Bridge_Force_Reset_Ops) -> Bridge_Force_Reset {
	if strings.trim_space(instance_id) == "" do return {cause = "missing_fields", message = "missing agent instance id"}
	lifecycle := bridge_agent_lifecycle_enter(instance_id)
	defer bridge_agent_lifecycle_leave(lifecycle)
	// Fence late wrapper signals and the runtime owner while the process ends;
	// bridge_agent_force_clear lifts the fence once it is gone.
	bridge_runtime_mark_stop_intent(instance_id)
	bridge_runtime_set_status(instance_id, "stopping", "idle")
	bridge_runtime_stop(instance_id)
	result := bridge_agent_force_reset_process(instance_id, ops)
	// Every run known so far is revoked, so a launch still queued here cannot
	// start it; the Hub opens its next run above. An earlier floor counts too,
	// or a Hub behind it would open a refused run.
	result.local_run_count = max(bridge_agent_instance_run_count(instance_id), hub_run, bridge_agent_revoked_through(instance_id))
	bridge_agent_revoke_runs(instance_id, result.local_run_count)
	bridge_agent_force_clear(instance_id)
	return result
}

// bridge_agent_force_clear forgets every local marker of an instance after a
// force stop: credentials, launch record, runtime owner, wake state, daemon
// tracking and stop intent. It ends stopped. Call with the lifecycle lock held.
bridge_agent_force_clear :: proc(instance_id: string, bot_idle := false) {
	invalidated := bridge_agent_token_invalidate_instance(instance_id, bot_idle)
	if invalidated > 0 do fmt.println("bridge force stop: invalidated local tokens for instance", instance_id, "count", invalidated)
	bridge_runtime_remove_launch(instance_id)
	bridge_runtime_release(instance_id)
	bridge_task_wake_forget(instance_id)
	bridge_pty_host_untrack_instance_provider(instance_id)
	bridge_runtime_set_pty_process_alive(instance_id, false)
	bridge_runtime_clear_stop_intent(instance_id)
	bridge_runtime_set_status(instance_id, "stopped", "idle", .pty_stop_confirmed)
}

// Call with the lifecycle lock held. Kills, in order: the child the daemon
// lists; any live process recorded for any run; any process on the host that
// still carries the instance id. Always ok: what cannot be verified becomes a
// warning so the caller still clears every record.
BRIDGE_FORCE_RESET_SCAN_KILLS :: 16

bridge_agent_force_reset_process :: proc(instance_id: string, ops: Bridge_Force_Reset_Ops) -> Bridge_Force_Reset {
	// Never start a replacement daemon here: its empty roster proves nothing.
	socket := bridge_pty_liveness_socket()
	defer delete(socket)
	listed, listed_alive, roster_complete := false, false, false
	pid: i32
	{
		roster := ops.roster(socket)
		defer pty_host_reply_delete(roster)
		roster_complete = roster.kind == .Agent_List
		if roster_complete do for agent in roster.agents do if agent.instance_id == instance_id {
			listed, listed_alive, pid = true, agent.alive, agent.pid
			break
		}
	}
	killed := false
	warning := ""
	if listed {
		// The roster proves ownership, so this identity may be signalled even
		// when no launch record names it.
		view: Bridge_Agent_Process_View
		if listed_alive && pid > 0 do view = ops.read(pid)
		if listed_alive do _ = ops.kill(socket, instance_id) // close escalates to SIGKILL as well
		closed := ops.close(socket, instance_id)
		survived := false
		if view.state == .Alive && !bridge_force_reset_wait_gone(view.identity, ops) {
			_ = ops.reap(view.identity)
			if bridge_agent_process_match(view.identity, ops.read(pid)) != .Gone {
				survived = true
				warning = fmt.tprintf("agent process %d did not exit", pid)
			}
		}
		if !closed && warning == "" do warning = "the pty host did not release the agent"
		killed = listed_alive && !survived
	}
	// A process left from any recorded run is ours to end: pid, start time and
	// boot id are checked again before the signal.
	identities := bridge_agent_recorded_processes(instance_id, context.temp_allocator)
	for recorded in identities {
		if bridge_agent_process_match(recorded.identity, ops.read(recorded.identity.pid)) != .Alive do continue
		if ops.reap(recorded.identity) {
			killed = true
			pid = recorded.identity.pid
		} else {
			warning = fmt.tprintf("recorded agent process %d did not exit", recorded.identity.pid)
		}
	}
	// Any process still carrying the instance id belongs to this agent (its
	// child or a descendant). Force ends it too.
	last: i32
	for _ in 0 ..< BRIDGE_FORCE_RESET_SCAN_KILLS {
		found, view, scanned := ops.scan(instance_id)
		// Without the daemon's roster only the scan can show nothing else runs.
		if !scanned {
			if !roster_complete do warning = "the pty host is unreachable and host processes could not be scanned"
			else if warning == "" do warning = "host processes could not be scanned for this agent"
			break
		}
		if !found do break
		if view.identity.pid == last || !ops.reap(view.identity) {
			warning = fmt.tprintf("process %d still carries this agent's id and could not be stopped", view.identity.pid)
			break
		}
		killed = true
		pid = view.identity.pid
		last = view.identity.pid
	}
	outcome := contracts.FORCE_RESET_KILLED if killed else contracts.FORCE_RESET_ALREADY_ABSENT
	if warning != "" do outcome = contracts.FORCE_RESET_CLEARED_UNVERIFIED
	return {ok = true, outcome = outcome, pid = pid, warning = warning}
}

@(private = "file")
bridge_force_reset_wait_gone :: proc(identity: Bridge_Agent_Process_Identity, ops: Bridge_Force_Reset_Ops) -> bool {
	for attempt in 0 ..< BRIDGE_FORCE_RESET_EXIT_POLLS {
		if bridge_agent_process_match(identity, ops.read(identity.pid)) == .Gone do return true
		if attempt + 1 < BRIDGE_FORCE_RESET_EXIT_POLLS do time.sleep(BRIDGE_FORCE_RESET_EXIT_POLL)
	}
	return false
}

Bridge_Recorded_Process :: struct { run_count: int, identity: Bridge_Agent_Process_Identity }

// Every distinct OS identity recorded for the instance, across runs.
bridge_agent_recorded_processes :: proc(id: string, allocator := context.allocator) -> []Bridge_Recorded_Process {
	out := make([dynamic]Bridge_Recorded_Process, allocator)
	sync.mutex_lock(&bridge_local_token_mutex)
	defer sync.mutex_unlock(&bridge_local_token_mutex)
	records: for rec in bridge_local_token_records {
		if rec.agent_instance_id != id || rec.role != .Agent || rec.process_identity.pid <= 0 || rec.process_identity.start <= 0 do continue
		for seen in out do if seen.run_count == rec.run_count && seen.identity == rec.process_identity do continue records
		append(&out, Bridge_Recorded_Process{rec.run_count, rec.process_identity})
	}
	return out[:]
}

bridge_hub_cmd_force_reset_agent :: proc(conn: ^ws.Connection, text: string) {
	command_id := extract_json_string(text, "command_id", "")
	defer delete(command_id)
	previous_op := bridge_runtime_transition_op_id
	bridge_runtime_transition_op_id = command_id
	defer bridge_runtime_transition_op_id = previous_op
	// Only a success is a durable receipt. A failure is an observation, so the
	// same command may try again.
	if cached, ok := bridge_runtime_cached_command(command_id); ok && extract_json_string(cached, "status", "", context.temp_allocator) == "succeeded" {
		_ = bridge_hub_send(conn, cached)
		return
	}
	instance_id := extract_json_string(text, "agent_instance_id", "")
	defer delete(instance_id)
	agent_start_hold_drop(instance_id) // the reset came after a start still waiting for the gate
	result := bridge_agent_force_reset(instance_id, extract_json_int(text, "run_count", 0))
	if result.ok do _ = bridge_ext_token_capture_final(instance_id, bridge_agent_instance_run_count(instance_id))
	fmt.println("bridge force reset", "instance=", instance_id, "ok=", result.ok, "outcome=", result.outcome, "pid=", result.pid, "cause=", result.cause, "warning=", result.warning)
	final := bridge_force_reset_json(command_id, instance_id, result)
	defer delete(final)
	bridge_runtime_cache_command(command_id, final)
	_ = bridge_hub_send(conn, final)
}
