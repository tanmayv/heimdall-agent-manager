package taskv2

import "base:runtime"
import json "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import agent "odin_test:hub/service/agent"
import jsonx "odin_test:lib/jsonx"

// ---- recovery tasks for system problems (attention cards plan A4) ---------------
//
// A ticket that is stuck in review, out of attempts, without a running agent or
// unplaceable is the coordinator's problem first, not the user's. The hub opens
// one recovery task for the chain's coordinator; the ticket depends on it and
// shows "waiting on recovery" until it is done.
//
//   oscillation, budget_exhausted -> recovery task at once
//   agent_not_running             -> 2 min grace, one automatic restart, grace
//                                    again, then a recovery task
//   ... of a SANDBOXED agent      -> up to 3 restarts in 30 min (30 s / 2 min /
//                                    10 min backoff); none for a refused launch
//                                    or a repeated OOM (recovery_sandbox.odin)
//   unplaceable                   -> 2 min grace, then a recovery task
//   the machine is offline        -> never: its reconnect clears the block
//
// Everything is durable: the recovery edge (work_dependencies.edge_kind), the
// recovery_* events of the ticket and the recovery task itself. recovery_step
// re-reads them inside the unit of work, so a hub restart at any point resumes
// where it stopped: after_chain_change(.Boot) runs it for every chain and
// rebuild_timers re-arms the pending checks.
//
// Loops are impossible: a ticket gets at most one recovery edge (unique index),
// a recovery task never gets one (insert trigger), and every other outcome is
// an escalation, which parks the ticket on the user.
//
// No gate is touched. A resolved ticket goes back to ready or in_review, never
// to done; posted reviews and user approval stay as they are.

RECOVERY_GRACE_SECONDS :: 120
// A refused grant is retried by the rematch timers (up to 10 min); only a
// refusal that outlives them counts as unplaceable.
RECOVERY_GRANT_GRACE_SECONDS :: 11 * 60

RECOVERY_BLOCK_KIND :: "recovery"
RECOVERY_ESCALATED :: "recovery_escalated"

Recovery_Cause :: enum {
	None,
	Oscillation,
	Budget_Exhausted,
	Agent_Not_Running,
	Unplaceable,
}

// Recovery_Problem is one system problem as currently recorded.
Recovery_Problem :: struct {
	cause:     Recovery_Cause,
	agent_id:  string,
	bridge_id: string,
	detail:    string,
	phase:     string, // work | review
	since_ms:  i64,
	grace_ms:  i64,
}

// Recovery_Step: Waiting = nothing to do yet (a timer is armed when one is
// needed); Changed = events were written, the caller re-plans the chain.
Recovery_Step :: enum { Waiting, Changed, Failed }

recovery_enabled :: proc(svc: ^Service) -> bool {
	return svc != nil && svc.recovery_tasks
}

recovery_cause_string :: proc(cause: Recovery_Cause) -> string {
	switch cause {
	case .None: return ""
	case .Oscillation: return "oscillation"
	case .Budget_Exhausted: return "budget_exhausted"
	case .Agent_Not_Running: return "agent_not_running"
	case .Unplaceable: return "unplaceable"
	}
	return ""
}

recovery_cause_label :: proc(cause: Recovery_Cause) -> string {
	switch cause {
	case .None: return ""
	case .Oscillation: return "stuck in review rounds"
	case .Budget_Exhausted: return "out of attempts"
	case .Agent_Not_Running: return "its agent is not running"
	case .Unplaceable: return "it cannot be placed on a machine"
	}
	return ""
}

// ---- blocked_on shapes -----------------------------------------------------------

is_recovery_block :: proc(raw: string) -> bool {
	return raw != "" && jsonx.extract_string(raw, "kind", "", true, context.temp_allocator) == RECOVERY_BLOCK_KIND
}

is_recovery_escalated_block :: proc(raw: string) -> bool {
	if raw == "" do return false
	if jsonx.extract_string(raw, "reason", "", true, context.temp_allocator) == RECOVERY_ESCALATED do return true
	return jsonx.extract_string(raw, RECOVERY_ESCALATED, "", true, context.temp_allocator) != ""
}

// recovery_block is the blocked_on of a ticket waiting for its recovery task.
@(private = "package")
recovery_block :: proc(payload: string, since_ms: i64) -> string {
	p := json_begin()
	json_str(&p, "kind", RECOVERY_BLOCK_KIND)
	json_str(&p, "ref", jsonx.extract_string(payload, "recovery_task_id", "", true, context.temp_allocator))
	json_str(&p, "cause", jsonx.extract_string(payload, "cause", "", true, context.temp_allocator))
	json_int(&p, "since_ms", since_ms)
	return json_end(&p)
}

// recovery_escalated_block keeps a live agent_not_running block (its Start
// action stays valid) and marks it; every other problem becomes one user block.
@(private = "package")
recovery_escalated_block :: proc(current, payload: string, since_ms: i64) -> string {
	reason := jsonx.extract_string(payload, "reason", "", true, context.temp_allocator)
	if is_agent_not_running_block(current) {
		if is_recovery_escalated_block(current) do return current
		if marked, ok := json_with_string(current, RECOVERY_ESCALATED, reason); ok do return marked
	}
	p := json_begin()
	json_str(&p, "kind", "human")
	json_str(&p, "reason", RECOVERY_ESCALATED)
	json_str(&p, "cause", jsonx.extract_string(payload, "cause", "", true, context.temp_allocator))
	json_str(&p, "escalation", reason)
	if id := jsonx.extract_string(payload, "recovery_task_id", "", true, context.temp_allocator); id != "" do json_str(&p, "recovery_task_id", id)
	json_int(&p, "since_ms", since_ms)
	return json_end(&p)
}

// json_with_string re-marshals a JSON object with one string member set. Keys
// are sorted: the fold must give the same bytes every time.
@(private = "file")
json_with_string :: proc(object, key, value: string) -> (string, bool) {
	parsed, perr := json.parse_string(object, .JSON, true, context.temp_allocator)
	if perr != nil do return "", false
	members, is_object := parsed.(json.Object)
	if !is_object do return "", false
	members[key] = json.String(value)
	out, merr := json.marshal(json.Value(members), {sort_maps_by_key = true}, context.temp_allocator)
	return string(out), merr == nil
}

// task_is_recovery: the task was opened by the hub to recover another ticket.
// generated_by_json is written only by the hub.
task_is_recovery :: proc(task: domain.Task) -> bool {
	return strings.contains(task.generated_by_json, `"recovery"`) && jsonx.extract_string(task.generated_by_json, "kind", "", true, context.temp_allocator) == RECOVERY_BLOCK_KIND
}

recovery_of_task :: proc(task: domain.Task) -> domain.Task_ID {
	return domain.Task_ID(jsonx.extract_string(task.generated_by_json, "task_id", "", true, context.temp_allocator))
}

// recovery_block_problem reads a system problem from blocked_on. Agent
// questions, merge conflicts, recoveries and escalations are none.
@(private = "file")
recovery_block_problem :: proc(task: domain.Task) -> Recovery_Problem {
	raw := blocked_on_without_hold(task.blocked_on_json)
	if raw == "" || is_recovery_escalated_block(raw) do return {}
	out := Recovery_Problem{phase = "work", since_ms = i64(jsonx.extract_int(raw, "since_ms", 0, true))}
	if is_agent_not_running_block(raw) {
		out.cause = .Agent_Not_Running
		out.agent_id = jsonx.extract_string(raw, "agent_id", "", true, context.temp_allocator)
		out.bridge_id = jsonx.extract_string(raw, "bridge_id", "", true, context.temp_allocator)
		out.detail = jsonx.extract_string(raw, "reason", "", true, context.temp_allocator)
		out.grace_ms = RECOVERY_GRACE_SECONDS * 1000
		return out
	}
	if jsonx.extract_string(raw, "kind", "", true, context.temp_allocator) != "human" do return {}
	switch jsonx.extract_string(raw, "reason", "", true, context.temp_allocator) {
	case "oscillation": out.cause = .Oscillation
	case "budget_exhausted": out.cause = .Budget_Exhausted
	case: return {}
	}
	return out
}

// recovery_placement_problem: the first current placement failure another
// machine, agent or brief could fix. An offline machine clears by itself.
@(private = "file")
recovery_placement_problem :: proc(svc: ^Service, task: domain.Task) -> Recovery_Problem {
	if task.state != .Ready && task.state != .In_Review do return {}
	if ownership_cleanup_pending(svc, task) do return {} // waits for a fenced stop
	failures, err := placement_failures(svc, task)
	if err.code != .None do return {}
	facet, found := get_facet(svc, task, task.attempt_no, FACET_PLACEMENT)
	if !found do return {}
	for f in failures {
		// A waiting machine clears by itself; a disabled or needs-re-enrolment remote
		// bridge is the user's (its card), never a recovery task.
		if placement_reason_remote_user(f.reason) do continue
		if placement_reason_waits(f.reason) || (f.bridge_id != "" && recovery_bridge_offline(svc, f.bridge_id)) do continue
		return Recovery_Problem{
			cause = .Unplaceable, agent_id = f.agent_id, bridge_id = f.bridge_id, detail = f.message, phase = f.phase, since_ms = to_ms(facet.written_at),
			grace_ms = (RECOVERY_GRANT_GRACE_SECONDS if f.source == "grant" else RECOVERY_GRACE_SECONDS) * 1000,
		}
	}
	return {}
}

// A bridge that exists but is away. A missing or unnamed one is a placement
// problem, not an outage.
@(private = "package")
recovery_bridge_offline :: proc(svc: ^Service, bridge_id: string) -> bool {
	if bridge_id == "" || svc.bridges == nil do return false
	bridge, found, err := iface.bridge_get_bridge(svc.bridges, bridge_id)
	if !found || err.code != .None || bridge.revoked_at != "" do return false
	// A stored status that still reads online after a restart is not presence.
	return bridge.status == .Offline || (bridge.status == .Online && !bridge_connected(svc, bridge_id))
}

@(private = "file")
recovery_chain_live :: proc(svc: ^Service, task: domain.Task) -> (domain.Task_Chain, bool) {
	chain, ok, _ := iface.taskchain_get_chain(svc.repo, task.chain_id)
	return chain, ok && chain.status == .Active && chain.publish_state == .Published
}

@(private = "file")
recovery_eligible :: proc(task: domain.Task) -> bool {
	return task.kind == .Task && task.publish_state == .Published && !domain.task_state_is_terminal(task.state) && !task_is_held(task)
}

// ---- cards: what the user sees while recovery is pending --------------------------

// recovery_hides_block: the hub is handling this block (grace, restart, or a
// step it has yet to take), so it raises no card. Escalated blocks and every
// block of a chain that is not running are shown as before; a machine that
// stays offline past the grace is too (it never becomes a recovery task).
recovery_hides_block :: proc(svc: ^Service, task: domain.Task) -> bool {
	if !recovery_enabled(svc) || !recovery_eligible(task) do return false
	problem := recovery_block_problem(task)
	if problem.cause == .None do return false
	if _, live := recovery_chain_live(svc, task); !live do return false
	if problem.cause == .Agent_Not_Running && recovery_bridge_offline(svc, problem.bridge_id) {
		return now_ms(svc.clock) < problem.since_ms + problem.grace_ms
	}
	return true
}

// recovery_hides_placement: the same for the placement card.
recovery_hides_placement :: proc(svc: ^Service, task: domain.Task) -> bool {
	if !recovery_enabled(svc) || !recovery_eligible(task) do return false
	if is_recovery_block(task.blocked_on_json) || is_recovery_escalated_block(task.blocked_on_json) do return true
	if _, live := recovery_chain_live(svc, task); !live do return false
	if recovery_placement_problem(svc, task).cause != .None do return true
	// Only offline machines are left: a brief outage shows nothing, a longer one
	// is the user's (it never becomes a recovery task).
	facet, found := get_facet(svc, task, task.attempt_no, FACET_PLACEMENT)
	return found && now_ms(svc.clock) < to_ms(facet.written_at) + RECOVERY_GRACE_SECONDS * 1000
}

// placement_offline: every failure is a machine that is away.
placement_offline :: proc(svc: ^Service, failures: []Placement_Failure) -> bool {
	for f in failures {
		if placement_reason_remote_user(f.reason) do return false
		if !placement_reason_waits(f.reason) && !recovery_bridge_offline(svc, f.bridge_id) do return false
	}
	return len(failures) > 0
}

// ---- timers --------------------------------------------------------------------------

// arm_recovery_check schedules the first look at a runtime failure. The other
// causes are handled in the transaction that raises them; the timer also covers
// them so nothing hidden can be forgotten.
@(private = "package")
arm_recovery_check :: proc(svc: ^Service, task: domain.Task) {
	if !recovery_enabled(svc) || !recovery_eligible(task) do return
	problem := recovery_block_problem(task)
	if problem.cause == .None do return
	recovery_arm_at(svc, task, problem.since_ms + max(problem.grace_ms, 1000))
}

@(private = "file")
recovery_arm_at :: proc(svc: ^Service, task: domain.Task, due_ms: i64) {
	timers_arm(svc, .Recovery_Check, string(task.task_id), max(due_ms, now_ms(svc.clock) + 1000), "")
}

@(private = "package")
fire_recovery_check :: proc(svc: ^Service, u: ^Uow, t: Timer) -> Fire_Result {
	task, ok, _ := iface.taskchain_get_task(svc.repo, domain.Task_ID(t.key))
	if !ok || !recovery_enabled(svc) || !recovery_eligible(task) do return .Noop
	chain, live := recovery_chain_live(svc, task)
	if !live do return .Noop
	problem := recovery_block_problem(task)
	if problem.cause == .None && task.blocked_on_json == "" {
		// Diagnose afresh: the stored snapshot may be older than a repair.
		if rok, _ := reconcile_placement_for_task_in_uow(svc, u, chain, task); !rok do return .Failed
		problem = recovery_placement_problem(svc, task)
	}
	// Visibility can change with time alone (a machine offline past the grace).
	effect_attention(u, task)
	if problem.cause == .None do return .Acted
	switch recovery_step(svc, u, chain, task, problem) {
	case .Failed: return .Failed
	case .Waiting: return .Acted
	case .Changed:
		if aok, _ := after_chain_change(svc, u, task.chain_id, task.owner_user_id, .Task_Updated); !aok do return .Failed
		// Parked now: its placement snapshot no longer describes a candidate.
		if fresh, found, _ := iface.taskchain_get_task(svc.repo, task.task_id); found {
			if rok, _ := reconcile_placement_for_task_in_uow(svc, u, chain, fresh); !rok do return .Failed
		}
	}
	return .Acted
}

// ---- reconciliation (after_chain_change) -------------------------------------------

// recovery_reconcile_in_uow settles finished recovery tasks and starts the ones
// now due. It runs before the workflow reconcile, inside the transaction that
// recorded the problem, so a run never fails on a ticket being recovered.
recovery_reconcile_in_uow :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, tasks: []domain.Task) -> (changed: bool, ok: bool, err: domain.Domain_Error) {
	if chain.status != .Active || chain.publish_state != .Published do return false, true, {}
	edges: []domain.Work_Dependency
	loaded := false
	for t in tasks {
		if !domain.task_state_is_terminal(t.state) || !task_is_recovery(t) do continue
		if !loaded {
			edges, err = iface.taskchain_list_work_dependencies(svc.repo, chain.chain_id, chain.owner_user_id)
			if err.code != .None do return changed, false, err
			loaded = true
		}
		for edge in edges {
			if edge.edge_kind != domain.WORK_EDGE_RECOVERY || edge.removed_at != "" || edge.prerequisite != task_item_ref(t.task_id) do continue
			settled, sok, serr := recovery_settle_in_uow(svc, u, t, edge)
			if !sok do return changed, false, serr
			changed = changed || settled
		}
	}
	if !recovery_enabled(svc) do return changed, true, {}
	for t in tasks {
		if t.blocked_on_json == "" || !recovery_eligible(t) || recovery_block_problem(t).cause == .None do continue
		fresh, found, ferr := iface.taskchain_get_task(svc.repo, t.task_id)
		if !found do return changed, false, ferr
		if !recovery_eligible(fresh) do continue
		problem := recovery_block_problem(fresh)
		if problem.cause == .None do continue
		switch recovery_step(svc, u, chain, fresh, problem) {
		case .Failed: return changed, false, domain.domain_error(.Internal_Error, "failed to start a recovery")
		case .Changed: changed = true
		case .Waiting:
		}
	}
	return changed, true, {}
}

// recovery_settle_in_uow: done clears the ticket's old block (the dependency is
// met and stays as provenance); cancelled parks the ticket on the user and ends
// the dependency. Both are idempotent: a ticket that is no longer waiting on
// this recovery is left alone.
@(private = "file")
recovery_settle_in_uow :: proc(svc: ^Service, u: ^Uow, recovery: domain.Task, edge: domain.Work_Dependency) -> (bool, bool, domain.Domain_Error) {
	task, found, err := iface.taskchain_get_task(svc.repo, domain.Task_ID(edge.dependent.id))
	if !found do return false, false, err
	waiting := !domain.task_state_is_terminal(task.state) && is_recovery_block(blocked_on_without_hold(task.blocked_on_json)) &&
		jsonx.extract_string(task.blocked_on_json, "ref", "", true, context.temp_allocator) == string(recovery.task_id)
	if recovery.state == .Done {
		// Like any prerequisite, it counts once its branch is merged.
		if !waiting || !task_unblocks_dependents(svc, recovery) do return false, true, {}
		if recovery_weakens_gate(svc, task) {
			if eok, eerr := recovery_escalate_in_uow(svc, u, task, recovery_open_cause(svc, task), "review_gate_weakened", recovery.task_id); !eok do return false, false, eerr
			return recovery_edge_end(svc, u, edge, "review_gate_weakened")
		}
		p := json_begin()
		json_str(&p, "recovery_task_id", string(recovery.task_id))
		json_str(&p, "cause", recovery_open_cause(svc, task))
		fresh, _, rok, rerr := record_event(svc, u, task, hub_actor(), EV_RECOVERY_RESOLVED, json_end(&p))
		if !rok do return false, false, rerr
		gok, gerr := recovery_regate_in_uow(svc, u, fresh, hub_actor())
		return true, gok, gerr
	}
	if waiting {
		if eok, eerr := recovery_escalate_in_uow(svc, u, task, recovery_open_cause(svc, task), "recovery_cancelled", recovery.task_id); !eok do return false, false, eerr
	}
	return recovery_edge_end(svc, u, edge, "recovery_cancelled")
}

@(private = "file")
recovery_edge_end :: proc(svc: ^Service, u: ^Uow, edge: domain.Work_Dependency, reason: string) -> (bool, bool, domain.Domain_Error) {
	ok, err := work_dependency_remove_in_uow(svc, u, edge.owner_user_id, hub_actor(), edge.chain_id, edge.dependency_id, reason)
	return ok, ok, err
}

// recovery_regate_in_uow decides verdicts posted while the ticket was parked:
// the gate ignores a ticket that is not in review. The gate itself is unchanged.
@(private = "package")
recovery_regate_in_uow :: proc(svc: ^Service, u: ^Uow, task: domain.Task, actor: Actor) -> (bool, domain.Domain_Error) {
	if task.state != .In_Review do return true, {}
	chain, cok, cerr := iface.taskchain_get_chain(svc.repo, task.chain_id)
	if !cok do return false, cerr
	gate, gok, gerr := evaluate_gate_in_uow(svc, u, chain, task, actor)
	if gok && gate == .Rejected do gok, gerr = gate_replan_in_uow(svc, u, chain, task, actor)
	return gok, gerr
}

@(private = "file")
recovery_open_event :: proc(svc: ^Service, task: domain.Task) -> string {
	evs, err := task_fold_events(svc, task)
	if err.code != .None do return ""
	#reverse for ev in evs do if ev.kind == EV_RECOVERY_OPENED do return ev.payload_json
	return ""
}

@(private = "file")
recovery_open_cause :: proc(svc: ^Service, task: domain.Task) -> string {
	return jsonx.extract_string(recovery_open_event(svc, task), "cause", "", true, context.temp_allocator)
}

// recovery_weakens_gate: the ticket now needs fewer reviewers, or no longer the
// user, than when its recovery opened, or the coordinator's agent was made one
// of its reviewers. A reviewer may be replaced by someone else, not dropped: a
// recovery cannot be a way round the review, so this goes to the user.
@(private = "file")
recovery_weakens_gate :: proc(svc: ^Service, task: domain.Task) -> bool {
	opened := recovery_open_event(svc, task)
	if opened == "" do return true
	before := jsonx.extract_string_array(opened, "reviewers", true, context.temp_allocator)
	now := brief_reviewer_agents(task.brief_json, context.temp_allocator)
	if len(now) < len(before) do return true
	// The coordinator may have changed meanwhile: neither may review.
	coordinators := [2]string{jsonx.extract_string(opened, "coordinator_agent_id", "", true, context.temp_allocator), ""}
	if chain, found, _ := iface.taskchain_get_chain(svc.repo, task.chain_id); found {
		if current, has := recovery_coordinator(svc, chain); has do coordinators[1] = current.agent_id
	}
	for id in now do if slice.contains(coordinators[:], id) && !slice.contains(before[:], id) do return true
	needed, _ := jsonx.extract_bool_literal(opened, "user_approval", true)
	return needed && !task_requires_user(task)
}

// ---- one step ------------------------------------------------------------------------

@(private = "file")
recovery_step :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, task: domain.Task, problem_in: Recovery_Problem) -> Recovery_Step {
	problem := problem_in
	now := now_ms(svc.clock)
	evs, eerr := task_fold_events(svc, task)
	if eerr.code != .None do return .Failed
	view := fold_task(evs, fold_input_for_task(task, true))
	// A runtime failure of a submitted ticket is a reviewer's.
	if problem.cause == .Agent_Not_Running && view.in_review do problem.phase = "review"

	coordinator, has_coordinator := recovery_coordinator(svc, chain)
	for_coordinator := has_coordinator && problem.agent_id != "" && problem.agent_id == coordinator.agent_id

	due := problem.since_ms + problem.grace_ms
	// A restart gets its own grace before anything follows it.
	if at := recovery_restarted_at(evs, problem.agent_id); problem.cause == .Agent_Not_Running && at >= 0 do due = max(due, at + problem.grace_ms)
	// A sandboxed agent restarts on its own backoff, waits for a bridge that
	// can sandbox, or goes to the user (recovery_sandbox.odin).
	sbx := recovery_sandbox_decision(svc, task, problem, evs, now)
	if sbx.sandboxed && sbx.waiting {
		// Like an offline bridge: no budget is spent. The bridge withdraws
		// sandbox.podman while its VM is down; restart once it is back.
		if !recovery_sandbox_bridge_ready(svc, sbx.bridge_id) {
			recovery_arm_at(svc, task, now + SANDBOX_UNAVAILABLE_RECHECK_MS)
			return .Waiting
		}
		restarted := recovery_restart_in_uow(svc, u, chain, task, problem, coordinator_of(svc, chain), false, sandbox_exit_cause_name(sbx.cause), 0)
		if restarted != .Waiting do return restarted
	}
	if sbx.sandboxed && sbx.allowed do due = sbx.due_ms
	if sbx.sandboxed && sbx.escalate != "" do due = problem.since_ms
	if now < due {
		recovery_arm_at(svc, task, due)
		return .Waiting
	}
	if problem.cause == .Agent_Not_Running {
		// An absent machine never becomes a recovery task; its reconnect
		// answers the block. Look again in case the reconnect was missed.
		if recovery_bridge_offline(svc, problem.bridge_id) {
			recovery_arm_at(svc, task, now + problem.grace_ms)
			return .Waiting
		}
		if jsonx.extract_string(task.blocked_on_json, "cause", "", true, context.temp_allocator) == "bridge_offline" {
			return recovery_answer_in_uow(svc, u, task, problem.agent_id, "recovery_bridge_online")
		}
		if sbx.sandboxed {
			// A refused launch, a repeated OOM or a spent budget needs a person:
			// park on the user with a fix card naming why.
			if sbx.escalate != "" do return recovery_escalate_step(svc, u, task, recovery_cause_string(problem.cause), sbx.escalate)
			if sbx.allowed {
				// The failed instance is the sandboxed WORK instance, even when the
				// same durable agent also coordinates the chain (a soloist: the
				// coordinating instance runs on the host). Restart that instance;
				// never treat it as the coordinator's own outage.
				restarted := recovery_restart_in_uow(svc, u, chain, task, problem, coordinator, false, sandbox_exit_cause_name(sbx.cause), sbx.used + 1)
				if restarted != .Waiting do return restarted
			}
		} else if !recovery_restarted(evs, problem.agent_id) {
			restarted := recovery_restart_in_uow(svc, u, chain, task, problem, coordinator, for_coordinator)
			if restarted != .Waiting do return restarted
			// Not restartable (a person stopped it): the coordinator decides.
		}
	}
	cause := recovery_cause_string(problem.cause)
	if task_is_recovery(task) do return recovery_escalate_step(svc, u, task, cause, "recovery_stuck")
	if recovery_used(svc, task) do return recovery_escalate_step(svc, u, task, cause, "failed_again")
	if !has_coordinator do return recovery_escalate_step(svc, u, task, cause, "no_coordinator")
	if for_coordinator || recovery_coordinator_holds(svc, task, problem, coordinator) do return recovery_escalate_step(svc, u, task, cause, "coordinator_holds_ticket")
	if !recovery_coordinator_available(svc, u, chain, coordinator) {
		// A coordinator that is only down for a moment is woken once first.
		if now < problem.since_ms + RECOVERY_GRACE_SECONDS * 1000 {
			recovery_arm_at(svc, task, problem.since_ms + RECOVERY_GRACE_SECONDS * 1000)
			return .Waiting
		}
		wakeable := coordinator.stopped_by != agent.STOPPED_BY_USER && bridge_online(svc, coordinator.bridge_id)
		woken := recovery_restarted_at(evs, coordinator.agent_id)
		if wakeable && woken < 0 {
			if !recovery_record_restart(svc, u, task, coordinator.agent_id, "coordinator") do return .Failed
			queue_coordinator_wake(svc, coordinator.agent_instance_id, string(chain.owner_user_id))
			recovery_arm_at(svc, task, now + RECOVERY_GRACE_SECONDS * 1000)
			return .Changed
		}
		if wakeable && now < woken + RECOVERY_GRACE_SECONDS * 1000 {
			recovery_arm_at(svc, task, woken + RECOVERY_GRACE_SECONDS * 1000)
			return .Waiting
		}
		return recovery_escalate_step(svc, u, task, cause, "coordinator_down")
	}
	return recovery_open_step(svc, u, chain, task, problem, coordinator, view)
}

@(private = "file")
recovery_coordinator :: proc(svc: ^Service, chain: domain.Task_Chain) -> (domain.Agent_Instance, bool) {
	id := chain_coordinator_instance_id(svc, chain.chain_id, chain.owner_user_id)
	if id == "" do return {}, false
	inst, found, _ := iface.agent_get_instance(svc.agents, id)
	return inst, found && inst.agent_id != ""
}

@(private = "file")
recovery_coordinator_available :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, coordinator: domain.Agent_Instance) -> bool {
	if coordinator.stopped_by == agent.STOPPED_BY_USER || !bridge_online(svc, coordinator.bridge_id) do return false
	fact := match_process_fact(svc, u, coordinator, chain.chain_id)
	return fact.state == .Alive || (fact.state == .Unknown && fact.reason != .never_started)
}

// recovery_coordinator_holds: the failed responsibility is the coordinator's
// own, so it cannot be asked to recover it (and is never stopped for it).
@(private = "file")
recovery_coordinator_holds :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem, coordinator: domain.Agent_Instance) -> bool {
	if problem.phase == "work" && (brief_assignee(task.brief_json) == coordinator.agent_id || task_author_agent(svc, task) == coordinator.agent_id) do return true
	leases, err := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if err.code != .None do return true
	for l in leases do if recovery_revokes(svc, l, problem) && l.holder_instance_id == coordinator.agent_instance_id do return true
	return false
}

// recovery_revokes: which leases a recovery takes. A reviewer failure costs only
// that reviewer's lease; finished work and other reviews stay.
@(private = "file")
recovery_revokes :: proc(svc: ^Service, lease: domain.Task_Lease, problem: Recovery_Problem) -> bool {
	if problem.phase != "review" do return true
	if lease.kind != domain.LEASE_KIND_REVIEW do return false
	inst, found, _ := iface.agent_get_instance(svc.agents, lease.holder_instance_id)
	return found && inst.agent_id == problem.agent_id
}

// recovery_used: the ticket already had its one recovery.
@(private = "file")
recovery_used :: proc(svc: ^Service, task: domain.Task) -> bool {
	edges, err := iface.taskchain_list_work_dependencies_by_dependent(svc.repo, task.chain_id, task.owner_user_id, task_item_ref(task.task_id))
	if err.code != .None do return true
	for edge in edges do if edge.edge_kind == domain.WORK_EDGE_RECOVERY do return true
	return false
}

// ---- the one automatic restart -----------------------------------------------------

// recovery_restarted_at: when this agent was last restarted automatically for
// the ticket since its latest submission (real progress), else -1. Confirming a
// start is not progress: an agent that crashes after each start is not
// restarted forever.
@(private = "file")
recovery_restarted_at :: proc(evs: []domain.Task_Event, agent_id: string) -> i64 {
	#reverse for ev in evs {
		if ev.kind == EV_SUBMITTED do return -1
		if ev.kind == EV_RECOVERY_RESTARTED && jsonx.extract_string(ev.payload_json, "agent_id", "", true, context.temp_allocator) == agent_id do return ev.ts_ms
	}
	return -1
}

@(private = "file")
recovery_restarted :: proc(evs: []domain.Task_Event, agent_id: string) -> bool {
	return recovery_restarted_at(evs, agent_id) >= 0
}

@(private = "file")
recovery_record_restart :: proc(svc: ^Service, u: ^Uow, task: domain.Task, agent_id, target: string, sandbox_cause := "", sandbox_restart := 0) -> bool {
	p := json_begin()
	json_str(&p, "agent_id", agent_id)
	json_str(&p, "target", target)
	// A sandboxed agent's restart (recovery_sandbox.odin): its cause, and for a
	// counted restart its number (a capability wait's restart has none).
	if sandbox_cause != "" do json_str(&p, "sandbox_cause", sandbox_cause)
	if sandbox_restart > 0 {
		json_int(&p, "sandbox_restart", i64(sandbox_restart))
		json_int(&p, "sandbox_restarts_max", SANDBOX_RESTARTS_MAX)
	}
	_, _, ok, _ := record_event(svc, u, task, hub_actor(), EV_RECOVERY_RESTARTED, json_end(&p))
	return ok
}

// recovery_restart_in_uow makes the failed agent launchable again and lets the
// matcher dispatch it, as Start agent does. Waiting = nothing may be restarted:
// a person's stop is never overridden.
@(private = "file")
recovery_restart_in_uow :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, task: domain.Task, problem: Recovery_Problem, coordinator: domain.Agent_Instance, for_coordinator: bool, sandbox_cause := "", sandbox_restart := 0) -> Recovery_Step {
	if for_coordinator {
		if coordinator.stopped_by == agent.STOPPED_BY_USER do return .Waiting
		if !recovery_record_restart(svc, u, task, problem.agent_id, "coordinator") do return .Failed
		queue_coordinator_wake(svc, coordinator.agent_instance_id, string(chain.owner_user_id))
		// Its start answers the block (answer_ready_agent_blocks_in_uow).
		recovery_arm_at(svc, task, now_ms(svc.clock) + RECOVERY_GRACE_SECONDS * 1000)
		return .Changed
	}
	target, startable, user_stopped, rerr := recovery_restart_target(svc, task, problem)
	if rerr.code != .None do return .Failed
	if user_stopped do return .Waiting
	if !recovery_record_restart(svc, u, task, problem.agent_id, "agent", sandbox_cause, sandbox_restart) do return .Failed
	if startable {
		queue_recovery_restart(svc, task.task_id, target)
		recovery_arm_at(svc, task, now_ms(svc.clock) + RECOVERY_GRACE_SECONDS * 1000)
		return .Changed
	}
	// Nothing to start: let the matcher place it once more.
	return recovery_answer_in_uow(svc, u, task, problem.agent_id, "recovery_restart")
}

// recovery_restart_target: the one instance to start. A retained claim names
// the holder, and only it may take the work back; otherwise a lease-free
// instance of the agent. An instance a person stopped is never started.
@(private = "package")
recovery_restart_target :: proc(svc: ^Service, task: domain.Task, problem: Recovery_Problem) -> (id: string, startable: bool, user_stopped: bool, err: domain.Domain_Error) {
	instances, ierr := iface.agent_list_instances_by_chain(svc.agents, task.owner_user_id, string(task.chain_id))
	if ierr.code != .None do return "", false, false, ierr
	claims, cerr := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if cerr.code != .None do return "", false, false, cerr
	for inst in instances {
		if inst.agent_id != problem.agent_id do continue
		for claim in claims {
			if claim.phase != domain.LEASE_PHASE_WAITING || claim.holder_instance_id != inst.agent_instance_id do continue
			// A row that runs only external agents never restarts its Bridge
			// holder (12.7 R1); an external agent takes the work over.
			if instance_runner_refusal(svc, task, inst).code != .None do return "", false, false, {}
			return inst.agent_instance_id, inst.stopped_by != agent.STOPPED_BY_USER, inst.stopped_by == agent.STOPPED_BY_USER, {}
		}
	}
	for inst in instances {
		if inst.agent_id != problem.agent_id || (problem.bridge_id != "" && inst.bridge_id != problem.bridge_id) do continue
		// Never restart a Bridge instance for an external-runner row (12.7 R1).
		if instance_runner_refusal(svc, task, inst).code != .None do continue
		if _, held, _ := iface.taskchain_get_lease_by_holder(svc.repo, inst.agent_instance_id); held do continue
		if inst.stopped_by == agent.STOPPED_BY_USER { user_stopped = true; continue }
		return inst.agent_instance_id, true, false, {}
	}
	return "", false, user_stopped, {}
}

// queue_recovery_restart: starting an agent is bridge I/O, so it runs on the
// timer thread after commit (drain_recovery_restarts). A queue lost to a hub
// restart, or left by a rolled-back transaction, is harmless: the drain
// re-checks the durable record, and the next check opens the recovery.
@(private = "file")
queue_recovery_restart :: proc(svc: ^Service, task_id: domain.Task_ID, instance_id: string) {
	held := state_lock(svc)
	defer state_unlock(svc, held)
	heap := runtime.heap_allocator()
	if svc.pending_recovery_restarts == nil do svc.pending_recovery_restarts = make(map[string]string, heap)
	if _, pending := svc.pending_recovery_restarts[string(task_id)]; pending do return
	svc.pending_recovery_restarts[strings.clone(string(task_id), heap)] = strings.clone(instance_id, heap)
}

// drain_recovery_restarts starts ONE queued agent per turn (the wait for its
// confirmation must not starve the other timers), outside every lock and unit
// of work. start_blocked_task_instance answers the block on success and
// records the new failure otherwise.
drain_recovery_restarts :: proc(svc: ^Service) {
	id, instance_id: string
	held := state_lock(svc)
	for key, value in svc.pending_recovery_restarts {
		id, instance_id = key, value
		delete_key(&svc.pending_recovery_restarts, key)
		break
	}
	state_unlock(svc, held)
	if id == "" do return
	heap := runtime.heap_allocator()
	defer { delete(id, heap); delete(instance_id, heap) }
	task, found, _ := iface.taskchain_get_task(svc.repo, domain.Task_ID(id))
	if !found || !recovery_enabled(svc) || !recovery_eligible(task) do return
	if _, live := recovery_chain_live(svc, task); !live do return
	problem := recovery_block_problem(task)
	if problem.cause != .Agent_Not_Running do return
	inst, present, _ := iface.agent_get_instance(svc.agents, instance_id)
	if !present do return
	defer domain.agent_instance_destroy(&inst)
	if inst.agent_id != problem.agent_id do return
	evs, err := iface.taskchain_list_events_by_task(svc.repo, task.task_id, task.owner_user_id)
	if err.code != .None || recovery_restarted_at(evs, problem.agent_id) < 0 do return
	// Never replace a process that came back by itself.
	if match_process_fact(svc, nil, inst, task.chain_id).state == .Alive do return
	// Re-checked under the agent service's lifecycle lock: a person's stop wins.
	Guard :: struct { svc: ^Service, instance_id: string }
	guard := Guard{svc, instance_id}
	not_user_stopped :: proc(ctx: rawptr) -> domain.Domain_Error {
		g := (^Guard)(ctx)
		current, ok, rerr := iface.agent_get_instance(g.svc.agents, g.instance_id)
		if !ok do return rerr
		defer domain.agent_instance_destroy(&current)
		if current.stopped_by == agent.STOPPED_BY_USER do return domain.domain_error(.Conflict, "the instance was stopped by the user")
		return {}
	}
	_, _ = start_blocked_task_instance(svc, contracts.Auth_Context{kind = .Internal_User, user_id = string(task.owner_user_id)}, task, inst, &guard, not_user_stopped)
}

@(private = "file")
recovery_answer_in_uow :: proc(svc: ^Service, u: ^Uow, task: domain.Task, agent_id, reason: string) -> Recovery_Step {
	fresh, found, _ := iface.taskchain_get_task(svc.repo, task.task_id)
	if !found do return .Failed
	p := json_begin()
	json_bool(&p, "auto", true)
	json_str(&p, "reason", reason)
	answered, _, ok, _ := record_event(svc, u, fresh, hub_actor(), EV_ANSWERED, json_end(&p))
	if !ok do return .Failed
	if gok, _ := recovery_regate_in_uow(svc, u, answered, hub_actor()); !gok do return .Failed
	match_scope_note_agent(task.chain_id, agent_id)
	return .Changed
}

// ---- escalation ------------------------------------------------------------------------

@(private = "file")
recovery_escalate_step :: proc(svc: ^Service, u: ^Uow, task: domain.Task, cause, reason: string) -> Recovery_Step {
	ok, _ := recovery_escalate_in_uow(svc, u, task, cause, reason)
	return .Changed if ok else .Failed
}

// recovery_escalate_in_uow parks the ticket on the user: one card, no recovery
// task. Claims are kept, so an answer resumes exactly where it stopped.
@(private = "file")
recovery_escalate_in_uow :: proc(svc: ^Service, u: ^Uow, task: domain.Task, cause, reason: string, recovery_task_id: domain.Task_ID = "") -> (bool, domain.Domain_Error) {
	fresh, found, ferr := iface.taskchain_get_task(svc.repo, task.task_id)
	if !found do return false, ferr
	evs, eerr := task_fold_events(svc, fresh)
	if eerr.code != .None do return false, eerr
	p := json_begin()
	json_str(&p, "cause", cause)
	json_str(&p, "reason", reason)
	json_bool(&p, "in_review", fold_task(evs, fold_input_for_task(fresh, true)).in_review)
	if recovery_task_id != "" do json_str(&p, "recovery_task_id", string(recovery_task_id))
	if fresh.blocked_on_json != "" do json_raw(&p, "previous_block", fresh.blocked_on_json)
	_, _, ok, err := record_event(svc, u, fresh, hub_actor(), EV_RECOVERY_ESCALATED, json_end(&p))
	return ok, err
}

// ---- opening a recovery ------------------------------------------------------------------

// recovery_open_step opens the recovery in ONE savepoint: the task, the edge,
// the event and the revocations commit together or not at all. When it cannot
// be opened the ticket escalates instead of staying hidden.
@(private = "file")
recovery_open_step :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, task: domain.Task, problem: Recovery_Problem, coordinator: domain.Agent_Instance, view: Task_View) -> Recovery_Step {
	nested, began, _ := begin_uow(svc)
	if !began do return .Failed
	if ok, err := recovery_open_in_uow(svc, &nested, chain, task, problem, coordinator, view); !ok {
		_, _ = end_uow(svc, &nested, false)
		fmt.eprintfln("[taskv2] recovery for task %s was not opened: %s", task.task_id, err.message)
		return recovery_escalate_step(svc, u, task, recovery_cause_string(problem.cause), "recovery_failed")
	}
	if nested.has_tx {
		committed, _ := iface.unit_of_work_commit(&nested.tx)
		nested.has_tx = false
		if !committed {
			fold_cache_invalidate()
			cancel_reservations(svc, &nested.effects)
			destroy_effects(&nested.effects)
			return .Failed
		}
	}
	move_effects(&u.effects, &nested.effects)
	return .Changed
}

@(private = "file")
recovery_open_in_uow :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, task: domain.Task, problem: Recovery_Problem, coordinator: domain.Agent_Instance, view: Task_View) -> (bool, domain.Domain_Error) {
	leases, lerr := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if lerr.code != .None do return false, lerr
	refund := false
	for l in leases do if l.kind == domain.LEASE_KIND_WORK && recovery_revokes(svc, l, problem) do refund = true

	recovery, rok, rerr := recovery_task_create_in_uow(svc, u, chain, task, problem, coordinator)
	if !rok do return false, rerr
	if _, dok, derr := recovery_dependency_add_in_uow(svc, u, task, recovery); !dok do return false, derr

	p := json_begin()
	json_str(&p, "recovery_task_id", string(recovery.task_id))
	json_str(&p, "cause", recovery_cause_string(problem.cause))
	json_str(&p, "phase", problem.phase)
	json_str(&p, "agent_id", problem.agent_id)
	json_bool(&p, "refund", refund)
	json_bool(&p, "in_review", view.in_review)
	json_str_array(&p, "reviewers", brief_reviewer_agents(task.brief_json, context.temp_allocator)[:])
	json_str(&p, "coordinator_agent_id", coordinator.agent_id)
	json_bool(&p, "user_approval", task_requires_user(task))
	if task.blocked_on_json != "" do json_raw(&p, "previous_block", task.blocked_on_json)
	if _, _, ok, err := record_event(svc, u, task, hub_actor(), EV_RECOVERY_OPENED, json_end(&p)); !ok do return false, err

	for l in leases {
		if !recovery_revokes(svc, l, problem) do continue
		// Every event refolds the row: never record against a stale copy.
		fresh, found, ferr := iface.taskchain_get_task(svc.repo, task.task_id)
		if !found do return false, ferr
		if ok, err := revoke_claim_in_uow(svc, u, fresh, l, hub_actor(), "recovery"); !ok do return false, err
	}
	if refund {
		attempts, aerr := iface.taskchain_list_attempts_by_task(svc.repo, task.task_id, task.owner_user_id)
		if aerr.code != .None do return false, aerr
		for a in attempts {
			if a.attempt_no != view.attempt_no || !a.counts_toward_budget do continue
			refunded := a
			refunded.counts_toward_budget = false
			if _, saved, serr := iface.taskchain_save_attempt(svc.repo, refunded); !saved do return false, serr
		}
	}
	// Announced last, once the ticket is parked: refolding the published task
	// makes it ready and tells the coordinator (nudge_coordinator_item).
	if _, _, ok, err := refold_task(svc, u, recovery); !ok do return false, err
	return true, {}
}

// recovery_task_create_in_uow writes the recovery task, published. It names the
// ticket by id and points at the evidence instead of copying it: titles, briefs
// and findings may be vault ciphertext and belong to their own records.
@(private = "file")
recovery_task_create_in_uow :: proc(svc: ^Service, u: ^Uow, chain: domain.Task_Chain, task: domain.Task, problem: Recovery_Problem, coordinator: domain.Agent_Instance) -> (domain.Task, bool, domain.Domain_Error) {
	now := platform.clock_now(svc.clock)
	inputs := make([dynamic]string, context.temp_allocator)
	findings := recovery_findings_ref(svc, task)
	if findings != "" do append(&inputs, findings)
	if _, has := get_facet(svc, task, task.attempt_no, FACET_HANDOFF); has do append(&inputs, fmt.tprintf("facet:%s:%d:%s", task.task_id, task.attempt_no, FACET_HANDOFF))

	label := recovery_cause_label(problem.cause)
	brief := json_begin()
	json_str(&brief, "goal", fmt.tprintf("Get task %s moving again: %s. It waits for this task and continues when you submit it.", task.task_id, label))
	json_str_array(&brief, "acceptance", {"The cause is fixed, or the user has been asked one short question", "The ticket can run again: its agent, machine, brief or split was changed as needed", "No reviewer or user approval was dropped"})
	json_str(&brief, "assignee", coordinator.agent_id)
	json_str_array(&brief, "inputs", inputs[:])

	origin := json_begin()
	json_str(&origin, "kind", RECOVERY_BLOCK_KIND)
	json_str(&origin, "task_id", string(task.task_id))
	json_str(&origin, "cause", recovery_cause_string(problem.cause))

	recovery := domain.Task{
		task_id           = domain.Task_ID(platform.generate_id(svc.ids, "task_")),
		chain_id          = chain.chain_id,
		owner_user_id     = chain.owner_user_id,
		title             = fmt.tprintf("Recover a stuck ticket: %s", label),
		description       = recovery_description(task, problem, findings),
		publish_state     = .Published,
		state             = .Backlog,
		kind              = .Task,
		priority          = .P0,
		brief_json        = json_end(&brief),
		generated_by_json = json_end(&origin),
		created_at        = now,
		updated_at        = now,
		published_at      = now,
	}
	saved, ok, err := iface.taskchain_insert_task(svc.repo, recovery)
	if !ok do return {}, false, err
	p := json_begin()
	json_raw(&p, "brief", saved.brief_json)
	json_str(&p, "recovery_of", string(task.task_id))
	if _, eok, eerr := append_event(svc.repo, svc.clock, saved, hub_actor(), EV_CREATED, json_end(&p)); !eok do return {}, false, eerr
	if _, eok, eerr := append_event(svc.repo, svc.clock, saved, hub_actor(), EV_PUBLISHED, "{}"); !eok do return {}, false, eerr
	effect_publish_task(u, saved, "created")
	return saved, true, {}
}

// recovery_findings_ref: the latest changes-requested review, as a `task fetch` ref.
@(private = "file")
recovery_findings_ref :: proc(svc: ^Service, task: domain.Task) -> string {
	evs, err := task_fold_events(svc, task)
	if err.code != .None do return ""
	#reverse for ev in evs {
		if ev.kind == EV_REVIEW_POSTED && jsonx.extract_string(ev.payload_json, "verdict", "", true, context.temp_allocator) == "request_changes" do return fmt.tprintf("#%d", ev.event_id)
	}
	return ""
}

@(private = "file")
recovery_description :: proc(task: domain.Task, problem: Recovery_Problem, findings: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "Task %s stopped: %s.", task.task_id, recovery_cause_label(problem.cause))
	if problem.detail != "" do fmt.sbprintfln(&b, "Cause: %s", first_line_trimmed(problem.detail))
	if findings != "" {
		fmt.sbprintfln(&b, "Latest findings: `ham-ctl task fetch %s \"%s\"`.", task.task_id, findings)
	}
	fmt.sbprintfln(&b, "Its branch and worktree are kept; %s.", "only the failed reviewer's lease was revoked" if problem.phase == "review" else "its leases were revoked")
	strings.write_string(&b, `
You can:
- restart its agent, or move it to another machine
- reassign it, or start a new instance
- sharpen or split its brief
- escalate: block this task on the user with one sentence and two or three options

You cannot approve the ticket for the user, drop a reviewer or become one. Submit this task when the ticket can run; cancelling it asks the user instead.
`)
	return strings.to_string(b)
}

// recovery_sandbox_bridge_ready: the bridge is connected and advertises
// sandbox.podman (it withdraws it while its Podman VM is down).
recovery_sandbox_bridge_ready :: proc(svc: ^Service, bridge_id: string) -> bool {
	if bridge_id == "" || svc.bridges == nil || !bridge_connected(svc, bridge_id) do return false
	bridge, found, err := iface.bridge_get_bridge(svc.bridges, bridge_id)
	if !found || err.code != .None do return false
	defer domain.bridge_destroy(&bridge)
	return placement_bridge_has_sandbox(bridge)
}

@(private = "file")
coordinator_of :: proc(svc: ^Service, chain: domain.Task_Chain) -> domain.Agent_Instance {
	c, _ := recovery_coordinator(svc, chain)
	return c
}
