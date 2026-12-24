#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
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
		for l in leases {
			if l.owner_user_id != owner || l.kind != domain.LEASE_KIND_WORK do continue
			if x, ok := mcp_work_pending_external(g, principal, &externals, l.holder_instance_id); ok do held_external[l.task_id] = x.instance.agent_instance_id
		}
		if len(external_agents) == 0 && len(held_external) == 0 do continue
		tasks, terr := iface.taskchain_list_tasks_by_chain(&g.repos.taskchains, c.chain_id, owner)
		if terr.code != .None do return {}, "request_failed"
		for task in tasks {
			if task.owner_user_id != owner || task.chain_id != c.chain_id do return {}, "request_failed"
			if task.kind != .Task || task.publish_state != .Published || task.workflow_run_id != "" do continue
			if _, _, structured := tv2.brief_output_schema(task.brief_json);structured do continue
			assignee := tv2.brief_assignee(task.brief_json)
			holder, held_by_external := held_external[task.task_id]
			if !held_by_external && !external_agents[assignee] do continue
			if args.agent_id != "" && assignee != args.agent_id do continue
			events, eerr := iface.taskchain_list_events_by_task(&g.repos.taskchains, task.task_id, owner)
			if eerr.code != .None do return {}, "request_failed"
			folded := tv2.fold_task(events, tv2.fold_input_for_task(task, true))
			status := mcp.work_pending_status(domain.task_state_string(task.state), folded.has_work_lease, folded.last_release == .Changes_Requested, folded.blocked_on_json != "" || folded.held)
			if status == "" do continue
			if args.unclaimed_only && status != mcp.WORK_PENDING_UNCLAIMED do continue
			// The session that holds the claim, else the external session that
			// made the last attempt: rework goes back to it (12.7 R8).
			if !held_by_external && folded.has_work_lease do holder = "" // a bridge agent holds it
			if holder == "" && !folded.has_work_lease do holder = mcp_work_pending_last_holder(g, principal, &externals, task)
			if args.agent_instance_id != "" && holder != args.agent_instance_id do continue
			label, link: string
			if x, ok := externals[holder]; ok && holder != "" {label = x.external.label;link = x.external.conversation_url}
			append(&rows, json.Object{
				"owner_user_id" = json.String(view.owner), "task_id" = json.String(string(task.task_id)), "chain_id" = json.String(string(c.chain_id)),
				"chain_title" = json.String(c.title), "project_id" = json.String(project), "title" = json.String(task.title),
				"state" = json.String(domain.task_state_string(task.state)), "status" = json.String(status), "assignee_agent_id" = json.String(assignee),
				"holder_agent_instance_id" = json.String(holder), "holder_label" = json.String(label), "holder_conversation_url" = json.String(link),
				"attempt_no" = json.Integer(task.attempt_no), "requirements_revision" = json.Integer(tv2.requirements_state(events).revision),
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
