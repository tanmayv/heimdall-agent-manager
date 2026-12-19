package taskv2

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

// ---- bounded auto-relaunch for sandboxed agents (REQ-SBX-RES-1, R2) -------------
//
// A host-mode agent that stops gets the one automatic restart of recovery.odin.
// A SANDBOXED agent mostly stops for infrastructure reasons the user cannot act
// on (box crash, OOM, the wall clock, a Podman VM or bridge restart), so it gets
// up to SANDBOX_RESTARTS_MAX restarts inside SANDBOX_RESTART_WINDOW_MS, each
// after its own backoff. The cause comes from the box's own audit events
// (sandbox_events: stop / limit_hit / launch_failed, plaintext kind+decision):
//   - launch_failed (refused): deterministic (image, VM, helper, credential,
//     policy). Retrying cannot help; no automatic restart.
//   - a second OOM kill inside the window: the task itself needs more memory;
//     no further restart.
//   - anything else (crash, one OOM, wall clock, reap after a bridge/VM
//     restart, unknown): restart with backoff.
// When the budget is spent, or no restart is allowed, the ticket continues on
// the normal recovery path (recovery task / escalation).
//
// Everything is derived from durable state (task events, sandbox events, the
// launch-mode row), so a hub restart resumes the same decision.

SANDBOX_RESTARTS_MAX      :: 3
SANDBOX_RESTART_WINDOW_MS :: 30 * 60_000
SANDBOX_RESTART_BACKOFF_MS :: [SANDBOX_RESTARTS_MAX]i64{30_000, 120_000, 600_000}
// Box exit events can be written a little before the block records since_ms.
SANDBOX_EXIT_EVENT_SLACK_MS :: 5 * 60_000
SANDBOX_EXIT_EVENTS_SCAN :: 200

Sandbox_Exit_Cause :: enum {
	Unknown,
	Crash,      // stop/failed: non-zero exit
	Oom,        // limit_hit/killed
	Wall_Clock, // limit_hit/timeout
	Refused,    // launch_failed/refused
}

// Precedence when several exit signals are present.
SANDBOX_EXIT_CAUSE_RANK := [Sandbox_Exit_Cause]int{.Unknown = 0, .Crash = 1, .Wall_Clock = 2, .Oom = 3, .Refused = 4}

SANDBOX_EXIT_CAUSE_NAMES := [Sandbox_Exit_Cause]string{
	.Unknown    = "unknown",
	.Crash      = "crash",
	.Oom        = "oom",
	.Wall_Clock = "wall_clock",
	.Refused    = "launch_refused",
}

Sandbox_Restart_Decision :: struct {
	sandboxed: bool,
	cause:     Sandbox_Exit_Cause,
	used:      int,  // automatic restarts inside the window
	allowed:   bool, // another restart may happen
	due_ms:    i64,  // when it may happen
	reason:    string,
}

// recovery_sandbox_instance: the instance whose stop the block records: the
// holder of a retained claim, else an instance of the agent on that bridge.
recovery_sandbox_instance :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem) -> (domain.Agent_Instance, bool) {
	instances, ierr := iface.agent_list_instances_by_chain(svc.agents, task.owner_user_id, string(task.chain_id))
	if ierr.code != .None do return {}, false
	if claims, cerr := iface.taskchain_list_leases_by_task(svc.repo, task.task_id); cerr.code == .None {
		for claim in claims {
			if claim.phase != domain.LEASE_PHASE_WAITING do continue
			for inst in instances do if inst.agent_instance_id == claim.holder_instance_id && inst.agent_id == problem.agent_id do return inst, true
		}
	}
	// No retained claim: the agent's sandboxed instance on that bridge. A
	// soloist's host coordinating instance of the same agent is not the one
	// that stopped.
	fallback: domain.Agent_Instance
	have := false
	for inst in instances {
		if inst.agent_id != problem.agent_id || (problem.bridge_id != "" && inst.bridge_id != problem.bridge_id) do continue
		if iface.agent_instance_launch_mode(svc.agents, inst) == domain.EXECUTION_MODE_SANDBOX do return inst, true
		if !have do fallback, have = inst, true
	}
	return fallback, have
}

// sandbox_exit_cause_of: the most telling exit signal among the instance's
// events since `since_ms` (newest first): a refusal beats an OOM, beats the
// wall clock, beats a plain crash.
sandbox_exit_cause_of :: proc(events: []domain.Sandbox_Event, since_ms: i64) -> (cause: Sandbox_Exit_Cause, ooms: int) {
	for ev in events {
		if ev.ts_ms < since_ms do continue
		c := Sandbox_Exit_Cause.Unknown
		switch ev.kind {
		case "launch_failed": if ev.decision == "refused" do c = .Refused
		case "limit_hit":
			switch ev.decision {
			case "killed":  c = .Oom; ooms += 1
			case "timeout": c = .Wall_Clock
			}
		case "stop":
			if ev.decision == "failed" do c = .Crash
		}
		if SANDBOX_EXIT_CAUSE_RANK[c] > SANDBOX_EXIT_CAUSE_RANK[cause] do cause = c
	}
	return
}

// sandbox_restarts_since: automatic restarts of `agent_id` for the ticket since
// its latest submission and inside the window; and the newest one's time.
sandbox_restarts_since :: proc(evs: []domain.Task_Event, agent_id: string, window_start_ms: i64) -> (count: int, last_ms: i64) {
	last_ms = -1
	#reverse for ev in evs {
		if ev.kind == EV_SUBMITTED do break
		if ev.kind != EV_RECOVERY_RESTARTED || ev.ts_ms < window_start_ms do continue
		if jsonx.extract_string(ev.payload_json, "agent_id", "", true, context.temp_allocator) != agent_id do continue
		count += 1
		if ev.ts_ms > last_ms do last_ms = ev.ts_ms
	}
	return
}

// recovery_sandbox_decision decides the next automatic restart of a sandboxed
// agent. sandboxed=false: not a sandbox launch (or no audit repository wired),
// so recovery.odin keeps its one-restart rule.
recovery_sandbox_decision :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem, evs: []domain.Task_Event, now: i64) -> Sandbox_Restart_Decision {
	d: Sandbox_Restart_Decision
	if svc.sandbox_events == nil || problem.cause != .Agent_Not_Running do return d
	inst, found := recovery_sandbox_instance(svc, task, problem)
	if !found || iface.agent_instance_launch_mode(svc.agents, inst) != domain.EXECUTION_MODE_SANDBOX do return d
	d.sandboxed = true
	window_start := now - SANDBOX_RESTART_WINDOW_MS
	sbx, err := iface.sandbox_event_list_by_instance(svc.sandbox_events, task.owner_user_id, inst.agent_instance_id, SANDBOX_EXIT_EVENTS_SCAN, 0)
	ooms := 0
	if err.code == .None {
		d.cause, _ = sandbox_exit_cause_of(sbx, problem.since_ms - SANDBOX_EXIT_EVENT_SLACK_MS)
		_, ooms = sandbox_exit_cause_of(sbx, window_start)
	}
	last: i64
	d.used, last = sandbox_restarts_since(evs, problem.agent_id, window_start)
	switch {
	case d.cause == .Refused:
		d.reason = "the box launch was refused (deterministic); retrying cannot help"
	case d.cause == .Oom && ooms >= 2:
		d.reason = "the box was killed for memory again; the task needs a person"
	case d.used >= SANDBOX_RESTARTS_MAX:
		d.reason = "automatic restart budget spent"
	case:
		backoff := SANDBOX_RESTART_BACKOFF_MS
		wait := backoff[d.used]
		d.allowed = true
		d.due_ms = max(problem.since_ms, last) + wait
	}
	return d
}

sandbox_exit_cause_name :: proc(c: Sandbox_Exit_Cause) -> string {
	return SANDBOX_EXIT_CAUSE_NAMES[c]
}
