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
//   - launch_failed (unavailable): the bridge cannot sandbox right now (the
//     Podman VM is down, the helper is missing). The ticket WAITS, like an
//     offline bridge, without spending the budget, and restarts once the
//     bridge advertises sandbox.podman again (it withdraws it meanwhile).
//   - launch_failed (refused): deterministic (credential, policy, mounts).
//     Retrying cannot help: the ticket goes to the user with a fix card.
//   - a second OOM kill inside the window: the task itself needs more memory:
//     to the user with a fix card.
//   - anything else (crash, one OOM, wall clock, reap after a bridge/VM
//     restart, unknown): restart with backoff. A spent budget goes to the
//     user with a fix card.
// The exit cause is read only from the run that ended: events since the later
// of that run's spawn and the last automatic restart (never an earlier run's).
//
// Everything is derived from durable state (task events, sandbox events, the
// launch-mode row), so a hub restart resumes the same decision.

SANDBOX_RESTARTS_MAX      :: 3
SANDBOX_RESTART_WINDOW_MS :: 30 * 60_000
SANDBOX_RESTART_BACKOFF_MS :: [SANDBOX_RESTARTS_MAX]i64{30_000, 120_000, 600_000}
// Box exit events can be written a little before the block records since_ms.
SANDBOX_EXIT_EVENT_SLACK_MS :: 5 * 60_000
SANDBOX_EXIT_EVENTS_PAGE :: 200
SANDBOX_EXIT_EVENTS_PAGES_MAX :: 50
// A capability wait re-checks the bridge's advertised features this often.
SANDBOX_UNAVAILABLE_RECHECK_MS :: 30_000

// Escalation reasons (fix card sentences in fix_card.odin).
SANDBOX_ESCALATE_REFUSED :: "sandbox_launch_refused"
SANDBOX_ESCALATE_OOM     :: "sandbox_repeated_oom"
SANDBOX_ESCALATE_BUDGET  :: "sandbox_restarts_spent"

Sandbox_Exit_Cause :: enum {
	Unknown,
	Crash,       // stop/failed: non-zero exit
	Oom,         // limit_hit/killed
	Wall_Clock,  // limit_hit/timeout
	Unavailable, // launch_failed/unavailable: VM down, helper missing
	Refused,     // launch_failed/refused: credential, policy, mounts
}

// Precedence when several exit signals of the same run are present.
SANDBOX_EXIT_CAUSE_RANK := [Sandbox_Exit_Cause]int{.Unknown = 0, .Crash = 1, .Wall_Clock = 2, .Oom = 3, .Unavailable = 4, .Refused = 5}

SANDBOX_EXIT_CAUSE_NAMES := [Sandbox_Exit_Cause]string{
	.Unknown     = "unknown",
	.Crash       = "crash",
	.Oom         = "oom",
	.Wall_Clock  = "wall_clock",
	.Unavailable = "sandbox_unavailable",
	.Refused     = "launch_refused",
}

Sandbox_Restart_Decision :: struct {
	sandboxed: bool,
	cause:     Sandbox_Exit_Cause,
	used:      int,    // counted automatic restarts inside the window
	allowed:   bool,   // a counted restart may happen at due_ms
	waiting:   bool,   // capability wait: restart (uncounted) once the bridge can sandbox
	escalate:  string, // to the user with a fix card (reason)
	due_ms:    i64,
	bridge_id: string,
}

// recovery_sandbox_instance: the instance whose stop the block records: the
// holder of a retained claim, else the agent's sandboxed instance on that
// bridge (a soloist's host coordinating instance is not the one that stopped).
recovery_sandbox_instance :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem) -> (domain.Agent_Instance, bool) {
	instances, ierr := iface.agent_list_instances_by_chain(svc.agents, task.owner_user_id, string(task.chain_id))
	if ierr.code != .None do return {}, false
	if claims, cerr := iface.taskchain_list_leases_by_task(svc.repo, task.task_id); cerr.code == .None {
		for claim in claims {
			if claim.phase != domain.LEASE_PHASE_WAITING do continue
			for inst in instances do if inst.agent_instance_id == claim.holder_instance_id && inst.agent_id == problem.agent_id do return inst, true
		}
	}
	fallback: domain.Agent_Instance
	have := false
	for inst in instances {
		if inst.agent_id != problem.agent_id || (problem.bridge_id != "" && inst.bridge_id != problem.bridge_id) do continue
		if iface.agent_instance_launch_mode(svc.agents, inst) == domain.EXECUTION_MODE_SANDBOX do return inst, true
		if !have do fallback, have = inst, true
	}
	return fallback, have
}

// sandbox_exit_relevant: the kinds that describe a box's start and end.
@(private = "file")
sandbox_exit_relevant :: proc(kind: string) -> bool {
	return kind == "stop" || kind == "limit_hit" || kind == "launch_failed" || kind == "spawn"
}

// sandbox_exit_events: the instance's start/end events since window_start,
// newest first, paging past any amount of egress/model/search noise.
sandbox_exit_events :: proc(svc: ^Service, owner: domain.User_ID, instance_id: string, window_start: i64) -> []domain.Sandbox_Event {
	out := make([dynamic]domain.Sandbox_Event, context.temp_allocator)
	before: i64 = 0
	for _ in 0..<SANDBOX_EXIT_EVENTS_PAGES_MAX {
		page, err := iface.sandbox_event_list_by_instance(svc.sandbox_events, owner, instance_id, SANDBOX_EXIT_EVENTS_PAGE, before)
		if err.code != .None || len(page) == 0 do break
		older := false
		for ev in page {
			if ev.ts_ms < window_start do older = true
			if sandbox_exit_relevant(ev.kind) do append(&out, ev)
			before = ev.id
		}
		if older || len(page) < SANDBOX_EXIT_EVENTS_PAGE do break
	}
	return out[:]
}

// sandbox_exit_cause_of: the most telling exit signal among events at or after
// since_ms; ooms counts OOM kills among them.
sandbox_exit_cause_of :: proc(events: []domain.Sandbox_Event, since_ms: i64) -> (cause: Sandbox_Exit_Cause, ooms: int) {
	for ev in events {
		if ev.ts_ms < since_ms do continue
		c := Sandbox_Exit_Cause.Unknown
		switch ev.kind {
		case "launch_failed":
			switch ev.decision {
			case "refused":     c = .Refused
			case "unavailable": c = .Unavailable
			}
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

// sandbox_run_start: where the run that ended began: the later of the last
// automatic restart and the newest spawn at or before the block; never earlier
// than the block minus the slack.
sandbox_run_start :: proc(events: []domain.Sandbox_Event, since_ms, last_restart_ms: i64) -> i64 {
	start := since_ms - SANDBOX_EXIT_EVENT_SLACK_MS
	if last_restart_ms > start do start = last_restart_ms
	for ev in events do if ev.kind == "spawn" && ev.ts_ms <= since_ms && ev.ts_ms > start do start = ev.ts_ms
	return start
}

// sandbox_restarts_since: COUNTED automatic restarts of agent_id since the
// ticket's latest submission and inside the window (capability waits are not
// counted), and the newest restart of any kind.
sandbox_restarts_since :: proc(evs: []domain.Task_Event, agent_id: string, window_start_ms: i64) -> (count: int, last_ms: i64) {
	last_ms = -1
	#reverse for ev in evs {
		if ev.kind == EV_SUBMITTED do break
		if ev.kind != EV_RECOVERY_RESTARTED do continue
		if jsonx.extract_string(ev.payload_json, "agent_id", "", true, context.temp_allocator) != agent_id do continue
		if ev.ts_ms > last_ms do last_ms = ev.ts_ms
		if ev.ts_ms < window_start_ms do continue
		if jsonx.extract_string(ev.payload_json, "sandbox_cause", "", true, context.temp_allocator) == SANDBOX_EXIT_CAUSE_NAMES[.Unavailable] do continue
		count += 1
	}
	return
}

// recovery_sandbox_decision decides the next step for a sandboxed agent that
// stopped. sandboxed=false: not a sandbox launch (or no audit repository), so
// recovery.odin keeps its one-restart rule.
recovery_sandbox_decision :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem, evs: []domain.Task_Event, now: i64) -> Sandbox_Restart_Decision {
	d: Sandbox_Restart_Decision
	if svc.sandbox_events == nil || problem.cause != .Agent_Not_Running do return d
	inst, found := recovery_sandbox_instance(svc, task, problem)
	if !found || iface.agent_instance_launch_mode(svc.agents, inst) != domain.EXECUTION_MODE_SANDBOX do return d
	d.sandboxed = true
	d.bridge_id = inst.bridge_id
	window_start := now - SANDBOX_RESTART_WINDOW_MS
	last: i64
	d.used, last = sandbox_restarts_since(evs, problem.agent_id, window_start)
	exits := sandbox_exit_events(svc, task.owner_user_id, inst.agent_instance_id, min(window_start, problem.since_ms - SANDBOX_EXIT_EVENT_SLACK_MS))
	run_start := sandbox_run_start(exits, problem.since_ms, last)
	d.cause, _ = sandbox_exit_cause_of(exits, run_start)
	_, ooms := sandbox_exit_cause_of(exits, window_start)
	switch {
	case d.cause == .Unavailable:
		d.waiting = true
		d.due_ms = now
	case d.cause == .Refused:
		d.escalate = SANDBOX_ESCALATE_REFUSED
	case d.cause == .Oom && ooms >= 2:
		d.escalate = SANDBOX_ESCALATE_OOM
	case d.used >= SANDBOX_RESTARTS_MAX:
		d.escalate = SANDBOX_ESCALATE_BUDGET
	case:
		backoff := SANDBOX_RESTART_BACKOFF_MS
		d.allowed = true
		d.due_ms = max(problem.since_ms, last) + backoff[d.used]
	}
	return d
}

sandbox_exit_cause_name :: proc(c: Sandbox_Exit_Cause) -> string {
	return SANDBOX_EXIT_CAUSE_NAMES[c]
}
