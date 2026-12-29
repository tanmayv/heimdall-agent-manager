package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

// MCP work.start and work.finish (docs/plans/mcp-work-recording.md, scope
// mcp:claims). Each is one unit of work with its request_id receipt. No path
// here launches an agent: the external instance holds the work claim, and a
// record's own chain pauses its fleet row, so the matcher has nothing to start.

// work.start's answer while a Bridge holder's waiting claim is being revoked.
@(private = "file")
MCP_WORK_TAKEOVER_PENDING :: "takeover_pending"
@(private = "file")
MCP_WORK_TAKEOVER_PENDING_TEXT :: "conflict: takeover_pending: a Ninjy agent on a bridge held this task and is being stopped; call work.start again once it has stopped (seconds while its bridge is online; it waits while the bridge is offline)"

// The durable agent new records are filed under when the caller names none.
WORK_AGENT_SLUG :: "external-agent"
WORK_AGENT_NAME :: "External agent"
WORK_AGENT_INSTRUCTIONS :: "Stands for AI agents that run outside Ninjy and record their own work over MCP."

// The durable agent of external coordinators. It is not the workers' agent: one
// attached session per agent and chain, so a coordinator sharing theirs would
// keep every work.start out of its own chain.
COORDINATOR_AGENT_SLUG :: "external-coordinator"
COORDINATOR_AGENT_NAME :: "External coordinator"
COORDINATOR_AGENT_INSTRUCTIONS :: "Stands for AI agents that run outside Ninjy and coordinate a chain over MCP."

@(private = "file")
mcp_work_text :: proc(sealed: json.Object, key: string) -> string {
	text, _ := sealed[key].(json.String)
	return string(text)
}

@(private = "file")
mcp_work_receipt :: proc(g: ^App_Graph, view: mcp.Access_View, command: mcp.Work_Command) -> (result, code: string, found: bool) {
	digest, _, seen, err := sqlite.mcp_receipt_get(&g.db, view.owner, view.grant, command.tool, command.args.request_id)
	if err.code != .None do return "", "request_failed", true
	if !seen do return "", "", false
	if digest != command.digest do return "", "idempotency_conflict", true
	stored, ok := sqlite.mcp_receipt_result(&g.db, view.owner, view.grant, command.tool, command.args.request_id)
	if !ok || stored == "" do return "", "request_failed", true
	return stored, "", true
}

mcp_work_write :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, command: mcp.Work_Command) -> (string, string) {
	g := (^App_Graph)(ctx)
	uow, begun, err := iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code != .None do return "", "request_failed"
	finished := false;defer if !finished do iface.unit_of_work_rollback(&uow)
	if code := mcp_task_write_check(g, raw, view, command.tool);code != "" do return "", code
	if stored, code, found := mcp_work_receipt(g, view, command);found do return stored, code
	if command.replay_only do return "", "receipt_missing"
	chains := g.taskchains
	chains.attention = nil // refresh cards after commit, never under the outer UOW
	if command.tool == mcp.WORK_CHAIN_CREATE {
		created, inst_id, code := mcp_work_chain_create(g, &chains, view, command);if code != "" do return "", code
		encoded, merr := json.marshal(created, allocator = context.temp_allocator);if merr != nil do return "", "request_failed"
		if perr := sqlite.mcp_receipt_put(&g.db, view.owner, view.grant, command.tool, command.args.request_id, command.digest, created.chain_id, string(encoded));perr.code != .None do return "", "request_failed"
		committed, commit_err := iface.unit_of_work_commit(&uow);finished = true
		if !committed || commit_err.code != .None do return "", "request_failed"
		if inst, found, _ := iface.agent_get_instance(&g.repos.agents, inst_id); found {
			http.publish_instance_created(&g.event_bus, inst)
			domain.agent_instance_destroy(&inst)
		}
		http.publish_chain_event(&g.event_bus, view.owner, created.chain_id, "created")
		return string(encoded), ""
	}
	result: mcp.Work_Result;code: string
	switch command.tool {
	case "work.start": result, code = mcp_work_start(g, &chains, view, command)
	case "work.finish": result, code = mcp_work_finish(g, &chains, view, command)
	case: return "", "unknown_tool"
	}
	if code == MCP_WORK_TAKEOVER_PENDING {
		// Commit the revocation (no receipt: a retry runs again), then refuse.
		committed, commit_err := iface.unit_of_work_commit(&uow);finished = true
		if !committed || commit_err.code != .None do return "", "request_failed"
		return "", MCP_WORK_TAKEOVER_PENDING_TEXT
	}
	if code != "" do return "", code
	task, task_ok, terr := iface.taskchain_get_task(&g.repos.taskchains, domain.Task_ID(result.task_id))
	chain, chain_ok, cerr := iface.taskchain_get_chain(&g.repos.taskchains, domain.Task_Chain_ID(result.chain_id))
	if !task_ok || terr.code != .None || !chain_ok || cerr.code != .None do return "", "request_failed"
	result.task_state = domain.task_state_string(task.state)
	result.chain_status = mcp.control_chain_status(chain)
	result.reported_by = tv2.SUBMIT_REPORTED_EXTERNAL
	encoded, merr := json.marshal(result, allocator = context.temp_allocator);if merr != nil do return "", "request_failed"
	if perr := sqlite.mcp_receipt_put(&g.db, view.owner, view.grant, command.tool, command.args.request_id, command.digest, result.task_id, string(encoded));perr.code != .None do return "", "request_failed"
	committed, commit_err := iface.unit_of_work_commit(&uow);finished = true
	if !committed || commit_err.code != .None do return "", "request_failed"
	// The committed attachment (and a new chain) reach the owner's live clients,
	// as they do from POST /task-chains.
	if command.tool == "work.start" && !result.resumed {
		if inst, found, _ := iface.agent_get_instance(&g.repos.agents, result.agent_instance_id); found {
			http.publish_instance_created(&g.event_bus, inst)
			domain.agent_instance_destroy(&inst)
		}
	}
	// A resumed session called in: later work.pending rows show it as active.
	if command.tool == "work.start" && result.resumed do agent.touch_external_instance(&g.agents, domain.User_ID(view.owner), result.agent_instance_id)
	if result.taken_over_agent_instance_id != "" {
		if inst, found, _ := iface.agent_get_instance(&g.repos.agents, result.taken_over_agent_instance_id); found {
			http.publish_instance_changed(&g.event_bus, inst, "status_changed")
			domain.agent_instance_destroy(&inst)
		}
	}
	http.publish_chain_event(&g.event_bus, view.owner, result.chain_id, "created" if result.new_record else "updated")
	contracts.attention_notify(g.taskchains.attention, view.owner, contracts.ATTENTION_SOURCE_TASK, result.task_id)
	return string(encoded), ""
}

// mcp_work_error is a fixed code for an engine refusal, never its message.
@(private = "file")
mcp_work_error :: proc(err: domain.Domain_Error) -> string {
	if err.details_json == domain.EXTERNAL_ERR_ALREADY_ATTACHED do return "conflict: external_already_attached: an external agent is already attached as this task's agent in this chain; detach it first if it is yours"
	if err.details_json == domain.EXTERNAL_ERR_REF_INVALID do return "invalid_arguments"
	for code in ([]string{"transfer_required", "sandbox_required", "prerequisite_unsatisfied"}) {
		if mcp_error_has_code(err.details_json, code) do return strings.concatenate({"conflict: ", code}, context.temp_allocator)
	}
	code := mcp_task_error(err)
	return code if code != "" else "request_failed"
}

// The engine acts for the external instance itself. Callers build this only
// for an instance they attached in this unit of work, or found attached and
// bound to the calling connection (mcp_work_holder).
@(private = "file")
mcp_work_instance_auth :: proc(owner, instance_id: string) -> contracts.Auth_Context {
	return {user_id = owner, kind = .Instance_Token, agent_instance_id = instance_id}
}

@(private = "file")
mcp_work_start :: proc(g: ^App_Graph, chains: ^tc.Taskchain_Service, view: mcp.Access_View, command: mcp.Work_Command) -> (mcp.Work_Result, string) {
	a := command.args;principal := mcp.control_auth(view.owner)
	agent_id, chain_id: string
	task: domain.Task
	new_record := a.task_id == "" && a.chain_id == ""
	taken_from: string
	if code := mcp_external_project(g, view.owner, a.project_id);code != "" do return {}, code
	if a.chain_id != "" {
		chain, owned, cerr := tc.get_chain_for_read(chains, principal, domain.Task_Chain_ID(a.chain_id))
		if !owned || cerr.code != .None do return {}, mcp.not_found("chain_id", "chains.list")
		if chain.status != .Active do return {}, "conflict: chain_inactive"
		if chain.publish_state != .Published do return {}, "conflict: chain_draft"
		code: string
		agent_id, code = mcp_work_agent(g, principal, a.agent_id);if code != "" do return {}, code
		if code = mcp_external_staff(g, chain, agent_id);code != "" do return {}, code
		chain_id = string(chain.chain_id)
		task, code = mcp_work_new_task(chains, principal, chain.chain_id, agent_id, command);if code != "" do return {}, code
	} else if new_record {
		code: string
		agent_id, code = mcp_work_agent(g, principal, a.agent_id);if code != "" do return {}, code
		chain, created, cerr := tc.create_chain(chains, principal, {title = mcp_work_text(command.sealed, "title")})
		if !created || cerr.code != .None do return {}, mcp_work_error(cerr)
		chain.title_source = "user" // the caller named it; never ask for a rename
		if _, stamped, serr := iface.taskchain_save_chain(&g.repos.taskchains, chain);!stamped || serr.code != .None do return {}, "request_failed"
		chain_id = string(chain.chain_id)
		// Saved before the task, so create_task keeps it: an external-runner row
		// (12.7 R1) is never launched and raises no "start agent" card. Switching
		// it to "Run on a bridge" is the user's way to hand the record to a Ninjy agent.
		if code = mcp_external_staff(g, chain, agent_id);code != "" do return {}, code
		task, code = mcp_work_new_task(chains, principal, chain.chain_id, agent_id, command);if code != "" do return {}, code
		if _, published, perr := tc.publish_chain(chains, principal, chain.chain_id);!published || perr.code != .None do return {}, mcp_work_error(perr)
	} else {
		owned: bool;terr: domain.Domain_Error
		task, owned, terr = tc.get_task_for_read(chains, principal, domain.Task_ID(a.task_id))
		if !owned || terr.code != .None do return {}, "not_found"
		// A session of this connection holds it (an earlier run that did not
		// finish). One connection serves many conversations, so only a caller
		// naming that session resumes it; the edit check is not acknowledged
		// for it: work.finish still asks for the new revision.
		if task.state == .In_Progress && a.take_over {
			code: string
			taken_from, code = mcp_work_take_over(g, principal, task);if code != "" do return {}, code
			fresh, ok, ferr := iface.taskchain_get_task(&g.repos.taskchains, task.task_id)
			if !ok || ferr.code != .None do return {}, "request_failed"
			task = fresh
		} else if task.state == .In_Progress {
			if side, lease, mine := mcp_work_holder(g, view, task.task_id); mine {
				if a.agent_instance_id != side.agent_instance_id do return {}, "conflict: task_in_progress: an unfinished session of this connection holds it; to continue that work, call work.start again with agent_instance_id set to the holder_agent_instance_id work.pending lists for this task, or the id an earlier work.start returned; if its holder_last_seen_at is recent, another run may still be working on it: leave it"
				current, known, rerr := tv2.requirements_acknowledged(&g.task_engine, task, lease);if rerr.code != .None do return {}, "request_failed"
				// session_last_seen_at: that session's last call before this one, so
				// a run that found it in work.pending can tell an overlapping run
				// that is still busy from one that ended (N6).
				return {task_id = string(task.task_id), chain_id = string(task.chain_id), agent_id = side.agent_id, agent_instance_id = side.agent_instance_id, resumed = true, requirements_changed = !known, requirements_revision = current, session_last_seen_at = side.last_seen_at}, ""
			}
			if _, external := mcp_work_external_holder(g, view.owner, task.task_id); external do return {}, "conflict: task_in_progress: an external agent in another conversation or provider holds it; only if the user wants you to continue that work here, call work.start again with take_over true"
		}
		if code := mcp_work_startable(task);code != "" do return {}, code
		// A takeover already asked the Bridge holder to stop: a retry before it
		// confirms gets the same answer, not a bare conflict.
		// A read failure shows as an "unknown" stop: that is request_failed.
		if stops := tv2.ownership_pending_stops(&g.task_engine, task); len(stops) > 0 {
			for stop in stops do if stop.instance_id == "unknown" && stop.bridge_id == "" do return {}, "request_failed"
			return {}, MCP_WORK_TAKEOVER_PENDING_TEXT
		}
		chain_id = string(task.chain_id);agent_id = tv2.brief_assignee(task.brief_json)
		if agent_id == "" do return {}, "conflict: assignee_required"
	}
	if !new_record do if code := mcp_work_clear_idle(g, principal, view, chain_id, agent_id);code != "" do return {}, code
	out, attached, aerr := agent.attach_external_instance(&g.agents, principal, {
		agent_id = agent_id, chain_id = chain_id, kind = a.kind, member_role = "worker",
		label = mcp_work_text(command.sealed, "label"), conversation_url = mcp_work_text(command.sealed, "conversation_url"),
		mcp_connection_id = view.grant, project_id = domain.Project_ID(a.project_id),
	})
	if !attached do return {}, mcp_work_error(aerr)
	defer domain.agent_instance_destroy(&out.instance)
	instance_id := strings.clone(out.instance.agent_instance_id, context.temp_allocator)
	claim, claimed, lerr := tv2.lease_claim(&g.task_engine, mcp_work_instance_auth(view.owner, instance_id), {task_id = task.task_id})
	if !claimed do return {}, mcp_work_error(lerr)
	// Taking over a Bridge holder's waiting claim revokes it with a fenced stop
	// first (12.7 R1). That revocation is kept; this session's attachment is
	// undone, so a retry once the stop is confirmed attaches and claims again.
	if claim.status == "stop_pending" {
		if gone, detached, derr := agent.detach_external_instance(&g.agents, principal, instance_id, out.external.revision, domain.EXTERNAL_DETACH_CLIENT); !detached do return {}, mcp_external_error(derr)
		else do domain.agent_instance_destroy(&gone.instance)
		return {}, MCP_WORK_TAKEOVER_PENDING
	}
	if claim.status != "granted" || claim.role != domain.LEASE_KIND_WORK do return {}, "request_failed"
	// The caller starts from the task as it is now. A later edit is not
	// acknowledged for it: work.finish refuses until the caller has read it.
	revision, code := mcp_work_acknowledge(g, view.owner, claim.task, claim.lease);if code != "" do return {}, code
	return {task_id = string(task.task_id), chain_id = chain_id, agent_id = agent_id, agent_instance_id = instance_id, new_record = new_record, taken_over_agent_instance_id = taken_from, requirements_revision = revision}, ""
}

// mcp_work_new_task creates the caller's own task: its goal is its acceptance.
@(private = "file")
mcp_work_new_task :: proc(chains: ^tc.Taskchain_Service, principal: contracts.Auth_Context, chain_id: domain.Task_Chain_ID, agent_id: string, command: mcp.Work_Command) -> (domain.Task, string) {
	goal := mcp_work_text(command.sealed, "goal")
	brief, berr := json.marshal(struct {goal: string, acceptance: []string, assignee: string}{goal, {goal}, agent_id}, allocator = context.temp_allocator)
	if berr != nil do return {}, "request_failed"
	task, ok, err := tc.create_task(chains, principal, {chain_id = chain_id, title = mcp_work_text(command.sealed, "title"), brief_json = string(brief), requires_user_approval = command.args.user_review, has_requires_user_approval = true})
	if !ok || err.code != .None do return {}, mcp_work_error(err)
	return task, ""
}

// chains.create with runner external: a live chain the caller coordinates. It is
// published at once, because a chain with no task dispatches nothing, and tasks
// added to it are then ready for whoever they are for.
@(private = "file")
mcp_work_chain_create :: proc(g: ^App_Graph, chains: ^tc.Taskchain_Service, view: mcp.Access_View, command: mcp.Work_Command) -> (mcp.Work_Chain_Result, string, string) {
	a := command.args;principal := mcp.control_auth(view.owner)
	if code := mcp_external_project(g, view.owner, a.project_id);code != "" do return {}, "", code
	agent_id, code := mcp_coordinator_agent(g, principal);if code != "" do return {}, "", code
	chain, created, cerr := tc.create_chain(chains, principal, {title = mcp_work_text(command.sealed, "title"), description = mcp_work_text(command.sealed, "goal")})
	if !created || cerr.code != .None do return {}, "", mcp_work_error(cerr)
	chain.title_source = "user" // the caller named it; never ask for a rename
	if _, stamped, serr := iface.taskchain_save_chain(&g.repos.taskchains, chain);!stamped || serr.code != .None do return {}, "", "request_failed"
	if _, published, perr := tc.publish_chain(chains, principal, chain.chain_id);!published || perr.code != .None do return {}, "", mcp_work_error(perr)
	out, attached, aerr := agent.attach_external_instance(&g.agents, principal, {
		agent_id = agent_id, chain_id = string(chain.chain_id), kind = a.kind, member_role = "coordinator",
		label = mcp_work_text(command.sealed, "label"), conversation_url = mcp_work_text(command.sealed, "conversation_url"),
		mcp_connection_id = view.grant, project_id = domain.Project_ID(a.project_id),
	})
	if !attached do return {}, "", mcp_work_error(aerr)
	defer domain.agent_instance_destroy(&out.instance)
	saved, found, rerr := iface.taskchain_get_chain(&g.repos.taskchains, chain.chain_id)
	if !found || rerr.code != .None || saved.coordinator_agent_instance_id != out.instance.agent_instance_id do return {}, "", "request_failed"
	instance_id := strings.clone(out.instance.agent_instance_id, context.temp_allocator)
	return {
		chain_id = string(chain.chain_id), status = mcp.control_chain_status(saved), publish_state = mcp.control_publish_state(saved.publish_state),
		runner = domain.FLEET_RUNNER_EXTERNAL, project_id = a.project_id, coordinator_agent_id = agent_id,
		coordinator_agent_instance_id = instance_id, conversation_id = strings.clone(out.instance.conversation_id, context.temp_allocator),
	}, instance_id, ""
}

// An external session needs no folder, so its project only has to be the
// owner's and active.
mcp_external_project :: proc(g: ^App_Graph, owner, project_id: string) -> string {
	if project_id == "" do return ""
	project, found, err := iface.project_get(&g.repos.projects, domain.Project_ID(project_id))
	if !found && err.code != .None && err.code != .Not_Found do return "request_failed"
	if !found || string(project.owner_user_id) != owner do return mcp.not_found("project_id", "projects.list")
	if project.state != .Active do return "conflict: project_archived: choose an active project_id"
	return ""
}

// mcp_external_staff makes agent_id an external worker of the chain. It never
// changes a row that runs on a bridge: that would move the agent's other tasks.
mcp_external_staff :: proc(g: ^App_Graph, chain: domain.Task_Chain, agent_id: string) -> string {
	if chain.coordinator_agent_instance_id != "" {
		coord, found, _ := iface.agent_get_instance(&g.repos.agents, chain.coordinator_agent_instance_id)
		if found {
			defer domain.agent_instance_destroy(&coord)
			if coord.agent_id == agent_id do return "conflict: coordinator_agent: this agent coordinates the chain; omit the agent to use External agent, or name another one"
		}
	}
	rows, err := iface.taskchain_list_fleets_by_chain(&g.repos.taskchains, chain.chain_id, chain.owner_user_id)
	if err.code != .None do return "request_failed"
	for row in rows do if row.agent_id == agent_id {
		return "" if domain.fleet_is_external(row) else MCP_RUNNER_IS_BRIDGE
	}
	now := g.clock.now(g.clock.ctx)
	ferr := iface.taskchain_ensure_fleet(&g.repos.taskchains, {task_chain_id = chain.chain_id, agent_id = agent_id, capacity = 1, idle_ttl_seconds = 600, runner = domain.FLEET_RUNNER_EXTERNAL, created_at = now, updated_at = now})
	return "" if ferr.code == .None else "request_failed"
}

MCP_RUNNER_IS_BRIDGE :: "conflict: runner_mismatch: this agent works on a bridge in this chain; name another agent, or move the agent and all its tasks here with chains.configure (action fleet, runner external)"
MCP_RUNNER_IS_EXTERNAL :: "conflict: runner_mismatch: this agent works only as an external agent in this chain; name another agent, or move the agent and all its tasks here with chains.configure (action fleet, runner bridge, bridge_id)"

// The attached external instance, of any connection, that holds the task's
// active work claim.
@(private = "file")
mcp_work_external_holder :: proc(g: ^App_Graph, owner: string, task_id: domain.Task_ID) -> (ext: domain.Agent_Instance_External, found: bool) {
	leases, err := iface.taskchain_list_leases_by_task(&g.repos.taskchains, task_id)
	if err.code != .None || g.agents.externals == nil do return
	for row in leases {
		if row.kind != domain.LEASE_KIND_WORK || row.phase != domain.LEASE_PHASE_ACTIVE do continue
		side, exists, xerr := iface.external_agent_get(g.agents.externals, owner, row.holder_instance_id)
		if exists && xerr.code == .None && side.state == domain.EXTERNAL_STATE_ATTACHED do return side, true
	}
	return
}

// mcp_work_take_over moves an open task away from the external session that
// holds it, of this or another connection: its claim ends and it is detached,
// so its later work.finish is refused (work_not_held). A Bridge agent's active
// claim is never taken: the caller gets the ordinary task_in_progress.
@(private = "file")
mcp_work_take_over :: proc(g: ^App_Graph, principal: contracts.Auth_Context, task: domain.Task) -> (string, string) {
	side, found := mcp_work_external_holder(g, principal.user_id, task.task_id)
	if !found do return "", ""
	if ok, err := tv2.external_holder_release(&g.task_engine, task.owner_user_id, task.task_id, side.agent_instance_id);!ok do return "", mcp_work_error(err)
	out, ok, derr := agent.detach_taken_over_instance(&g.agents, principal, side.agent_instance_id, side.revision)
	if !ok do return "", mcp_external_error(derr)
	domain.agent_instance_destroy(&out.instance)
	return strings.clone(side.agent_instance_id, context.temp_allocator), ""
}

// Records that the holder works to the current goal and acceptance.
@(private = "file")
mcp_work_acknowledge :: proc(g: ^App_Graph, owner: string, task: domain.Task, lease: domain.Task_Lease) -> (i64, string) {
	current, known, err := tv2.requirements_acknowledged(&g.task_engine, task, lease);if err.code != .None do return 0, "request_failed"
	if known do return current, ""
	if perr := tv2.requirements_present(&g.task_engine, task, lease);perr.code != .None do return 0, "request_failed"
	if _, ok, herr := tv2.lease_heartbeat(&g.task_engine, mcp_work_instance_auth(owner, lease.holder_instance_id), {lease_id = lease.lease_id, acknowledge_requirements_revision = current});!ok do return 0, mcp_work_error(herr)
	return current, ""
}

// An earlier work.start of this connection whose task was cancelled meanwhile
// holds nothing but still occupies the agent's one attachment to the chain (X4).
// An agent attached with instances.attach_external is left alone.
@(private = "file")
mcp_work_clear_idle :: proc(g: ^App_Graph, principal: contracts.Auth_Context, view: mcp.Access_View, chain_id, agent_id: string) -> string {
	repo := g.agents.externals;if repo == nil do return "request_failed"
	rows, err := repo.list_by_chain(repo.ctx, view.owner, chain_id);if err.code != .None do return "request_failed"
	for row in rows {
		if row.agent_id != agent_id || row.state != domain.EXTERNAL_STATE_ATTACHED || row.mcp_connection_id != view.grant do continue
		if _, holds, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, row.agent_instance_id);holds do continue
		ours, rerr := sqlite.mcp_work_receipt_attached(&g.db, view.owner, row.agent_instance_id);if rerr.code != .None do return "request_failed"
		if !ours do continue
		out, ok, derr := agent.detach_external_instance(&g.agents, principal, row.agent_instance_id, row.revision, domain.EXTERNAL_DETACH_CLIENT)
		if !ok do return mcp_external_error(derr)
		domain.agent_instance_destroy(&out.instance)
	}
	return ""
}

// Only a published, unblocked task nobody works on can be started.
@(private = "file")
mcp_work_startable :: proc(task: domain.Task) -> string {
	if task.workflow_run_id != "" do return "conflict: workflow_task_managed"
	// work.finish carries a report, not the structured output such a task needs.
	if _, _, structured := tv2.brief_output_schema(task.brief_json);structured do return "conflict: output_contract: this task needs a structured result only a Ninjy agent can submit"
	if task.publish_state != .Published do return "conflict: task_draft"
	#partial switch task.state {
	case .Ready: return ""
	case .In_Progress: return "conflict: task_in_progress: another agent is working on it; tell the user before doing the same work"
	case .In_Review: return "conflict: task_in_review"
	case .Done, .Cancelled: return "conflict: task_terminal"
	}
	return "conflict: task_not_ready: it waits for its prerequisites"
}

// mcp_work_agent resolves the durable agent of a new record: the named one, or
// the owner's "External agent", created on first use.
mcp_work_agent :: proc(g: ^App_Graph, principal: contracts.Auth_Context, agent_id: string) -> (string, string) {
	if agent_id != "" {
		found, ok, _ := agent.get_agent(&g.agents, principal, agent_id)
		if !ok do return "", "not_found"
		if found.state != .Active do return "", "agent_archived"
		return agent_id, ""
	}
	return mcp_named_agent(g, principal, WORK_AGENT_SLUG, WORK_AGENT_NAME, WORK_AGENT_INSTRUCTIONS)
}

mcp_coordinator_agent :: proc(g: ^App_Graph, principal: contracts.Auth_Context) -> (string, string) {
	return mcp_named_agent(g, principal, COORDINATOR_AGENT_SLUG, COORDINATOR_AGENT_NAME, COORDINATOR_AGENT_INSTRUCTIONS)
}

// The owner's agent with this slug, created on first use.
@(private = "file")
mcp_named_agent :: proc(g: ^App_Graph, principal: contracts.Auth_Context, slug, name, instructions: string) -> (string, string) {
	cursor := ""
	for {
		page, err := agent.list_agents(&g.agents, principal, 100, cursor)
		if err.code != .None do return "", "request_failed"
		for row in page do if row.slug == slug {
			if row.state != .Active do return "", "agent_archived: pass the agent_id of an active agent"
			return strings.clone(row.agent_id, context.temp_allocator), ""
		}
		if len(page) < 100 || page[len(page) - 1].created_at == cursor do break
		cursor = strings.clone(page[len(page) - 1].created_at, context.temp_allocator)
	}
	created, ok, err := agent.create_agent(&g.agents, principal, {name = name, slug = slug, instructions = instructions})
	if !ok || err.code != .None do return "", "request_failed"
	return strings.clone(created.agent_id, context.temp_allocator), ""
}

// mcp_work_holder is the attached external instance that holds the task's
// active work claim and is bound to the calling connection.
mcp_work_holder :: proc(g: ^App_Graph, view: mcp.Access_View, task_id: domain.Task_ID) -> (ext: domain.Agent_Instance_External, lease: domain.Task_Lease, found: bool) {
	leases, err := iface.taskchain_list_leases_by_task(&g.repos.taskchains, task_id)
	if err.code != .None || g.agents.externals == nil do return
	for row in leases {
		if row.kind != domain.LEASE_KIND_WORK || row.phase != domain.LEASE_PHASE_ACTIVE do continue
		side, exists, xerr := iface.external_agent_get(g.agents.externals, view.owner, row.holder_instance_id)
		if !exists || xerr.code != .None || side.state != domain.EXTERNAL_STATE_ATTACHED do continue
		if view.grant == "" || side.mcp_connection_id != view.grant do continue
		return side, row, true
	}
	return
}

// A chain work.start opened (its receipt says so) that the user has not taken
// over since: still no coordinator, one task, and that task's agent still
// external-only (records opened before 12.7 R1 used a paused row instead).
// Only such a chain is closed together with its record.
@(private = "file")
mcp_work_record_chain :: proc(g: ^App_Graph, chain: domain.Task_Chain, task: domain.Task) -> bool {
	if chain.coordinator_agent_instance_id != "" do return false
	if opened, rerr := sqlite.mcp_work_receipt_opened_record(&g.db, string(chain.owner_user_id), string(task.task_id));!opened || rerr.code != .None do return false
	tasks, terr := iface.taskchain_list_tasks_by_chain(&g.repos.taskchains, chain.chain_id, chain.owner_user_id)
	if terr.code != .None || len(tasks) != 1 || tasks[0].task_id != task.task_id do return false
	fleets, ferr := iface.taskchain_list_fleets_by_chain(&g.repos.taskchains, chain.chain_id, chain.owner_user_id)
	if ferr.code != .None || len(fleets) != 1 do return false
	return (domain.fleet_is_external(fleets[0]) || fleets[0].paused) && fleets[0].agent_id == tv2.brief_assignee(task.brief_json)
}

@(private = "file")
mcp_work_finish :: proc(g: ^App_Graph, chains: ^tc.Taskchain_Service, view: mcp.Access_View, command: mcp.Work_Command) -> (mcp.Work_Result, string) {
	a := command.args;principal := mcp.control_auth(view.owner)
	task, owned, terr := tc.get_task_for_read(chains, principal, domain.Task_ID(a.task_id))
	if !owned || terr.code != .None do return {}, "not_found"
	ext, lease, held := mcp_work_holder(g, view, task.task_id)
	if !held do return {}, mcp_work_not_held(task)
	// The named session only (N3): an empty id is never a wildcard for "whichever
	// session of this connection holds it" (the transport already requires it).
	if a.agent_instance_id == "" || a.agent_instance_id != ext.agent_instance_id do return {}, "conflict: work_not_held: another session of this connection holds this task; finish only the session you started or continued"
	chain, found, cerr := iface.taskchain_get_chain(&g.repos.taskchains, task.chain_id)
	if !found || cerr.code != .None do return {}, "request_failed"
	record := mcp_work_record_chain(g, chain, task)
	summary := mcp_work_text(command.sealed, "summary")
	self := mcp_work_instance_auth(view.owner, ext.agent_instance_id)
	current, known, rerr := tv2.requirements_acknowledged(&g.task_engine, task, lease);if rerr.code != .None do return {}, "request_failed"
	switch {
	case a.outcome == mcp.WORK_DONE:
		if !known {
			// Edited while it worked. Naming the revision is the caller's word
			// that it read the new goal and acceptance.
			if a.requirements_revision != current do return {}, fmt.tprintf("conflict: requirements_changed: the task was edited after work.start; read it with tasks.get, finish what changed, then call work.finish with requirements_revision %d", current)
			if _, code := mcp_work_acknowledge(g, view.owner, task, lease);code != "" do return {}, code
		}
		done, ok, serr := tv2.lease_submit(&g.task_engine, self, {lease_id = lease.lease_id, requirements_revision = current, summary = summary, reported_by = tv2.SUBMIT_REPORTED_EXTERNAL, release_claim = true})
		if !ok do return {}, mcp_work_error(serr)
		if record && done.task.state == .Done {
			fresh, fok, _ := iface.taskchain_get_chain(&g.repos.taskchains, chain.chain_id)
			// Left open if the user added something to it meanwhile.
			if fok do if _, closed, xerr := tc.complete_chain(chains, principal, chain.chain_id, fresh.work_revision, summary);!closed {
				fmt.eprintfln("hub: work.finish left record chain %s open: %s", chain.chain_id, xerr.message)
			}
		}
	case:
		// Stopped, failed or handed off: the report is stored as the attempt's handoff, and
		// the user's own task goes back to its assignee with it.
		// Each session's report is its own attempt's, so a later session's
		// report never replaces it.
		if _, ok, herr := tv2.lease_handoff(&g.task_engine, self, {lease_id = lease.lease_id, summary = summary, ends_attempt = true, counting = a.outcome == mcp.WORK_FAILED});!ok do return {}, mcp_work_error(herr)
		// A record of the caller's own closes, unless it is handed off: then it
		// stays ready, and work.pending offers it to any external agent.
		if record && a.outcome == mcp.WORK_HANDOFF do record = false
		if record {
			reason := "the external agent reported that it failed" if a.outcome == mcp.WORK_FAILED else "the external agent stopped before the goal was met"
			if _, ok, xerr := tc.cancel_task(chains, principal, task.task_id, reason);!ok do return {}, mcp_work_error(xerr)
			if _, ok, xerr := tc.change_chain_status(chains, principal, chain.chain_id, .Cancelled);!ok do return {}, mcp_work_error(xerr)
		}
	}
	// A finished session never holds the agent's one attachment to the chain (X4).
	if out, ok, derr := agent.detach_external_instance(&g.agents, principal, ext.agent_instance_id, ext.revision, domain.EXTERNAL_DETACH_CLIENT);ok {
		domain.agent_instance_destroy(&out.instance)
	} else do return {}, mcp_external_error(derr)
	return {task_id = string(task.task_id), chain_id = string(chain.chain_id), agent_id = ext.agent_id, agent_instance_id = ext.agent_instance_id, outcome = a.outcome, new_record = record, requirements_revision = current}, ""
}

// work_not_held names the next step for a finish this connection cannot make.
@(private = "file")
mcp_work_not_held :: proc(task: domain.Task) -> string {
	#partial switch task.state {
	case .In_Review: return "conflict: work_not_held: this task was already finished and waits for review; nothing to do until the review asks for changes"
	case .Done, .Cancelled: return "conflict: work_not_held: this task is closed; nothing to finish"
	case .Ready: return "conflict: work_not_held: nobody works on this task now; call work.start with its task_id first, then work.finish"
	case .In_Progress: return "conflict: work_not_held: another session or agent works on this task; tell the user instead of finishing it"
	}
	return "conflict: work_not_held: this connection holds no open work.start on this task; read it with tasks.get"
}
