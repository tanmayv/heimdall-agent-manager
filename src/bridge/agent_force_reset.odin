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
// per-instance lifecycle lock, so it cannot interleave with a launch, and it
// reports success only when the process is proven gone. An unproven reset
// clears no record. It is not ordered behind queued commands for the agent, which
// may be stuck; a launch it overtakes is refused by the revoked-run floor.

Bridge_Force_Reset :: struct {
	ok: bool,
	outcome: string,       // contracts.FORCE_RESET_* when ok
	pid: i32,              // the process killed, or the one that blocks the reset
	local_run_count: int,  // newest run this Bridge has recorded
	cause, message: string, // failure, when !ok (static or temp strings)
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
	prior_runtime, prior_activity, had_prior := bridge_runtime_status_snapshot(instance_id)
	defer { delete(prior_runtime); delete(prior_activity) }
	// Fence late wrapper signals and the runtime owner before touching the process.
	bridge_runtime_mark_stop_intent(instance_id)
	bridge_runtime_set_status(instance_id, "stopping", "idle")
	owned := bridge_runtime_owner(instance_id) != nil
	bridge_runtime_stop(instance_id)

	result := bridge_agent_force_reset_process(instance_id, ops)
	result.local_run_count = bridge_agent_instance_run_count(instance_id)
	if !result.ok {
		// Nothing was proven: put the projection back and keep every record.
		runtime_status, activity := "unreachable", "idle"
		// A runtime owner (ACP) that stopped has let go of its input: until the
		// reconcile pass adopts the child again, "running" would be untrue.
		still_owned := !owned || bridge_runtime_owner(instance_id) != nil
		if still_owned && had_prior && prior_runtime != "" && prior_runtime != "stopping" do runtime_status, activity = prior_runtime, prior_activity
		bridge_runtime_restore_status(instance_id, runtime_status, activity)
		return result
	}
	// The stop intent stays: it keeps a late signal from reviving the row, and
	// the next launch clears it. Every run known so far is revoked, so a launch
	// still queued here cannot start it; the Hub opens its next run above.
	// An earlier floor counts too, or a Hub behind it would open a refused run.
	result.local_run_count = max(result.local_run_count, hub_run, bridge_agent_revoked_through(instance_id))
	_ = bridge_agent_token_invalidate_instance(instance_id)
	bridge_agent_revoke_runs(instance_id, result.local_run_count)
	bridge_runtime_remove_launch(instance_id)
	bridge_runtime_release(instance_id)
	bridge_task_wake_forget(instance_id)
	bridge_runtime_set_status(instance_id, "stopped", "idle", .pty_stop_confirmed)
	return result
}

// Call with the lifecycle lock held. Proof is, in order: the daemon reaped the
// child it lists; the OS identity recorded for a run is gone; no process on the
// host carries the instance id.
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
	if listed {
		// The roster proves ownership, so this identity may be signalled even
		// when no launch record names it.
		view: Bridge_Agent_Process_View
		if listed_alive && pid > 0 do view = ops.read(pid)
		if listed_alive do _ = ops.kill(socket, instance_id) // close escalates to SIGKILL as well
		closed := ops.close(socket, instance_id)
		if view.state == .Alive && !bridge_force_reset_wait_gone(view.identity, ops) {
			_ = ops.reap(view.identity)
			if bridge_agent_process_match(view.identity, ops.read(pid)) != .Gone {
				return {pid = pid, cause = "force_stop_failed", message = "the agent process did not exit"}
			}
		}
		if !closed do return {pid = pid, cause = "force_stop_failed", message = "the pty host did not release the agent"}
		roster := ops.roster(socket)
		defer pty_host_reply_delete(roster)
		if roster.kind != .Agent_List do return {pid = pid, cause = "pty_host_unreachable", message = "cannot confirm that the pty host released the agent"}
		for agent in roster.agents do if agent.instance_id == instance_id {
			return {pid = pid, cause = "force_stop_failed", message = "the pty host still lists the agent"}
		}
		killed = listed_alive
	}
	// A process left from any recorded run is ours to end: pid, start time and
	// boot id are checked again before the signal.
	current_run := bridge_agent_instance_run_count(instance_id)
	current_proven := listed
	identities := bridge_agent_recorded_processes(instance_id, context.temp_allocator)
	for recorded in identities {
		switch bridge_agent_process_match(recorded.identity, ops.read(recorded.identity.pid)) {
		case .Gone:
			if recorded.run_count == current_run do current_proven = true
		case .Alive:
			if !ops.reap(recorded.identity) do return {pid = recorded.identity.pid, cause = "force_stop_failed", message = "the agent process did not exit"}
			killed = true
			pid = recorded.identity.pid
			if recorded.run_count == current_run do current_proven = true
		case .Unknown: // not evidence either way: the scan below decides
		}
	}
	// Without the daemon's roster a recorded identity proves only its own process,
	// not that the daemon hosts no other child of this instance.
	if !current_proven || !roster_complete {
		found, view, scanned := ops.scan(instance_id)
		if !scanned {
			if !roster_complete do return {cause = "pty_host_unreachable", message = "the pty host is unreachable and the agent process cannot be verified"}
			return {cause = "force_stop_unverified", message = "the agent process cannot be verified on this host"}
		}
		// Descendants inherit the instance id, so a match alone is never killed.
		if found do return {pid = view.identity.pid, cause = "force_stop_unverified", message = fmt.tprintf("process %d still carries this agent's id but is not a recorded agent process; stop it on the host, then retry", view.identity.pid)}
	}
	return {ok = true, outcome = contracts.FORCE_RESET_KILLED if killed else contracts.FORCE_RESET_ALREADY_ABSENT, pid = pid}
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
	result := bridge_agent_force_reset(instance_id, extract_json_int(text, "run_count", 0))
	if result.ok do _ = bridge_ext_token_capture_final(instance_id, bridge_agent_instance_run_count(instance_id))
	fmt.println("bridge force reset", "instance=", instance_id, "ok=", result.ok, "outcome=", result.outcome, "pid=", result.pid, "cause=", result.cause)
	final := bridge_force_reset_json(command_id, instance_id, result)
	defer delete(final)
	bridge_runtime_cache_command(command_id, final)
	_ = bridge_hub_send(conn, final)
}
