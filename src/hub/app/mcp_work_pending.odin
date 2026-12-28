#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import mcp "odin_test:hub/service/mcp"
import tv2 "odin_test:hub/service/taskv2"
import vault "odin_test:lib/vault"

// work.pending (docs/plans/external-agents.md 12.7 R3): the open tasks of the
// owner's live chains that wait for an external agent. A task is listed when
// its assignee's fleet row in the chain runs external agents only, or when an
// external instance holds its work claim. Workflow stages, output-contract
// tasks, gates and drafts are left out: work.start refuses them. Read-only.
mcp_work_pending :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, args: mcp.Work_Pending_Arguments) -> (mcp.Control_Data, string) {
	g := (^App_Graph)(ctx)
	context.allocator = context.temp_allocator
	owner := domain.User_ID(view.owner);principal := mcp.control_auth(view.owner)
	control := mcp.Control_Service{agents = &g.agents}
	chains: []domain.Task_Chain
	if args.chain_id != "" {
		c, found, err := iface.taskchain_get_chain(&g.repos.taskchains, domain.Task_Chain_ID(args.chain_id))
		if !found && (err.code == .None || err.code == .Not_Found) || found && c.owner_user_id != owner do return {}, "not_found"
		if err.code != .None do return {}, "request_failed"
		chains = []domain.Task_Chain{c}
	} else {
		all, err := iface.taskchain_list_chains_by_owner(&g.repos.taskchains, owner)
		if err.code != .None do return {}, "request_failed"
		chains = all
	}
	rows := make([dynamic]json.Object)
	// The external rows already read, by instance id: one lookup each.
	externals := make(map[string]agent.External_Instance)
	for c in chains {
		if c.owner_user_id != owner do return {}, "request_failed"
		if c.status != .Active || c.publish_state != .Published do continue
		project := mcp.control_chain_project(&control, c)
		if args.project_id != "" && project != args.project_id do continue
		fleets, ferr := iface.taskchain_list_fleets_by_chain(&g.repos.taskchains, c.chain_id, owner)
		if ferr.code != .None do return {}, "request_failed"
		external_agents := make(map[string]bool)
		for f in fleets do if domain.fleet_is_external(f) do external_agents[f.agent_id] = true
		leases, lerr := iface.taskchain_list_leases_by_chain(&g.repos.taskchains, c.chain_id)
		if lerr.code != .None do return {}, "request_failed"
		held_external := make(map[domain.Task_ID]string)
		// Any work claim, active or waiting: work.start can take none of them.
		leased := make(map[domain.Task_ID]bool)
		for l in leases {
			if l.owner_user_id != owner || l.kind != domain.LEASE_KIND_WORK do continue
			leased[l.task_id] = true
			if x, ok := mcp_work_pending_external(g, principal, &externals, l.holder_instance_id); ok do held_external[l.task_id] = x.instance.agent_instance_id
		}
		if len(external_agents) == 0 && len(held_external) == 0 do continue
		busy, berr := mcp_work_pending_busy(g, view, c)
		if berr do return {}, "request_failed"
		tasks, terr := iface.taskchain_list_tasks_by_chain(&g.repos.taskchains, c.chain_id, owner)
		if terr.code != .None do return {}, "request_failed"
		for task in tasks {
			if task.owner_user_id != owner || task.chain_id != c.chain_id do return {}, "request_failed"
			if task.kind != .Task || task.publish_state != .Published || task.workflow_run_id != "" do continue
			if task.state == .Done || task.state == .Cancelled do continue
			if _, _, structured := tv2.brief_output_schema(task.brief_json);structured do continue
			assignee := tv2.brief_assignee(task.brief_json)
			holder, held_by_external := held_external[task.task_id]
			if !held_by_external && !external_agents[assignee] do continue
			if args.agent_id != "" && assignee != args.agent_id do continue
			events, eerr := iface.taskchain_list_events_by_task(&g.repos.taskchains, task.task_id, owner)
			if eerr.code != .None do return {}, "request_failed"
			folded := tv2.fold_task(events, tv2.fold_input_for_task(task, true))
			// rework_open, not last_release: rework stays rework after a recovery
			// or an answered block (N4).
			status := mcp.work_pending_status(domain.task_state_string(task.state), folded.has_work_lease, folded.rework_open, folded.blocked_on_json != "" || folded.held)
			if status == "" do continue
			claimed := leased[task.task_id] || folded.has_work_lease
			// A waiting claim (kept through review or a lifted block) still holds it.
			if status == mcp.WORK_PENDING_UNCLAIMED && claimed do status = mcp.WORK_PENDING_CLAIMED
			// The session that holds the claim, else (rework or a block) the
			// external session that made the last attempt (12.7 R8). Unclaimed
			// work names nobody; a bridge agent's claim names nobody either.
			if !held_by_external do holder = ""
			if holder == "" && !claimed && (status == mcp.WORK_PENDING_CHANGES_REQUESTED || status == mcp.WORK_PENDING_BLOCKED || status == mcp.WORK_PENDING_IN_REVIEW) do holder = mcp_work_pending_last_holder(g, principal, &externals, task)
			// Held by a session of this connection: a later run resumes it.
			// The same test work.start resumes by: in progress, active claim.
			if status == mcp.WORK_PENDING_CLAIMED && held_by_external && task.state == .In_Progress {
				if side, _, mine := mcp_work_holder(g, view, task.task_id); mine && side.agent_instance_id == holder do status = mcp.WORK_PENDING_YOURS
			}
			// Rework whose session is gone (detached, or never external) is
			// anyone's to start (12.7 R8); the review text stays on tasks.get.
			rework := status == mcp.WORK_PENDING_CHANGES_REQUESTED
			if rework && !claimed && !mcp_work_pending_attached(externals[holder]) do status = mcp.WORK_PENDING_UNCLAIMED
			// A takeover revoked a bridge agent's claim and its fenced stop is not
			// confirmed yet (it waits while that bridge is offline): work.start
			// refuses it with takeover_pending until then, so it is not free (N4).
			if !claimed && (status == mcp.WORK_PENDING_UNCLAIMED || status == mcp.WORK_PENDING_CHANGES_REQUESTED) {
				if stops := tv2.ownership_pending_stops(&g.task_engine, task); len(stops) > 0 {
					for stop in stops do if stop.instance_id == "unknown" && stop.bridge_id == "" do return {}, "request_failed"
					status = mcp.WORK_PENDING_TAKEOVER_PENDING;holder = ""
				}
			}
			// work.start attaches one external session per agent and chain: while
			// another is attached, unclaimed work and rework whose session has
			// left wait for it (queued), naming it.
			if !claimed && (status == mcp.WORK_PENDING_UNCLAIMED || status == mcp.WORK_PENDING_CHANGES_REQUESTED) {
				if other, waits := busy[assignee]; waits && other != holder {status = mcp.WORK_PENDING_QUEUED;holder = other}
			}
			if args.unclaimed_only && status != mcp.WORK_PENDING_UNCLAIMED && status != mcp.WORK_PENDING_YOURS do continue
			if holder != "" do _, _ = mcp_work_pending_external(g, principal, &externals, holder)
			if args.agent_instance_id != "" && holder != args.agent_instance_id do continue
			// seen: the named session's last call to Ninjy. Ninjy cannot tell a
			// session that ended from one still busy in an overlapping run (N6).
			label, link, seen: string
			if x, ok := externals[holder]; ok && holder != "" {label = x.external.label;link = x.external.conversation_url;seen = x.external.last_seen_at}
			append(&rows, json.Object{
				"owner_user_id" = json.String(view.owner), "task_id" = json.String(string(task.task_id)), "chain_id" = json.String(string(c.chain_id)),
				"chain_title" = json.String(c.title), "project_id" = json.String(project), "title" = json.String(task.title),
				"state" = json.String(domain.task_state_string(task.state)), "status" = json.String(status), "assignee_agent_id" = json.String(assignee),
				"holder_agent_instance_id" = json.String(holder), "holder_label" = json.String(label), "holder_conversation_url" = json.String(link),
				"holder_last_seen_at" = json.String(seen),
				"rework" = json.Boolean(rework), "attempt_no" = json.Integer(task.attempt_no), "requirements_revision" = json.Integer(tv2.requirements_state(events).revision),
				"updated_at" = json.String(task.updated_at),
			})
		}
	}
	start := 0
	if args.cursor != "" {
		n, ok := strconv.parse_int(args.cursor, 10)
		if !ok || n < 0 || n > len(rows) do return {}, "invalid_arguments: cursor is invalid"
		start = n
	}
	limit := args.limit if args.limit > 0 else mcp.WORK_PENDING_LIMIT_DEFAULT
	stop := min(len(rows), start + limit)
	data := mcp.Control_Data{records_kind = "pending_work", records = rows[start:stop]}
	if stop < len(rows) do data.next_cursor = fmt.tprintf("%d", stop)
	if !vault.control_catalog_data_ok("work.pending", data) do return {}, "request_failed"
	return data, ""
}

// The agents of a chain whose external session work.start would refuse to
// attach again (one attached session per agent and chain): any attached
// session, except an idle one this connection opened, which work.start
// detaches first (mcp_work_clear_idle). Maps the agent to that session.
@(private = "file")
mcp_work_pending_busy :: proc(g: ^App_Graph, view: mcp.Access_View, c: domain.Task_Chain) -> (map[string]string, bool) {
	busy := make(map[string]string)
	repo := g.agents.externals;if repo == nil do return busy, true
	rows, err := repo.list_by_chain(repo.ctx, view.owner, string(c.chain_id));if err.code != .None do return busy, true
	for row in rows {
		if row.state != domain.EXTERNAL_STATE_ATTACHED || row.owner_user_id != "" && row.owner_user_id != view.owner do continue
		_, holds, _ := iface.taskchain_get_lease_by_holder(&g.repos.taskchains, row.agent_instance_id)
		if !holds && row.mcp_connection_id == view.grant {
			ours, rerr := sqlite.mcp_work_receipt_attached(&g.db, view.owner, row.agent_instance_id);if rerr.code != .None do return busy, true
			if ours do continue
		}
		busy[row.agent_id] = row.agent_instance_id
	}
	return busy, false
}

@(private = "file")
mcp_work_pending_attached :: proc(x: agent.External_Instance) -> bool {
	return x.instance.agent_instance_id != "" && x.external.state == domain.EXTERNAL_STATE_ATTACHED
}

// The external row of an instance the owner holds, read once per call.
@(private = "file")
mcp_work_pending_external :: proc(g: ^App_Graph, principal: contracts.Auth_Context, externals: ^map[string]agent.External_Instance, instance_id: string) -> (agent.External_Instance, bool) {
	if instance_id == "" do return {}, false
	if x, seen := externals^[instance_id]; seen do return x, x.instance.agent_instance_id != ""
	x, found, err := agent.get_external_instance(&g.agents, principal, instance_id)
	ok := found && err.code == .None && string(x.instance.owner_user_id) == string(principal.user_id) && domain.agent_instance_is_external(x.instance)
	externals^[instance_id] = x if ok else {}
	return x, ok
}

// The external session that made the task's latest attempt, if it was one.
@(private = "file")
mcp_work_pending_last_holder :: proc(g: ^App_Graph, principal: contracts.Auth_Context, externals: ^map[string]agent.External_Instance, task: domain.Task) -> string {
	attempts, err := iface.taskchain_list_attempts_by_task(&g.repos.taskchains, task.task_id, task.owner_user_id)
	if err.code != .None || len(attempts) == 0 do return ""
	latest := attempts[0]
	for a in attempts do if a.attempt_no > latest.attempt_no do latest = a
	if x, ok := mcp_work_pending_external(g, principal, externals, latest.holder_instance_id); ok do return x.instance.agent_instance_id
	return ""
}
