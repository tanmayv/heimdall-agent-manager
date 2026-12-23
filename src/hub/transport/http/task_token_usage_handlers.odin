package http

// Task-level token usage reads (chain "Task-level token usage", REQ-TTU-3;
// plan section 6). Wire shapes: src/contracts/task_token_usage.odin, mirrored in
// src/ui/api/taskTokenUsage.ts. Nothing is stored here: the buckets written by
// agent_apply_token_frame (REQ-TTU-2) are folded by the pure domain functions.
//
//   GET /api/v1/tasks/{task_id}/token-usage -> contracts.Task_Token_Usage_Wire
//     Same read scope as the task (get_task_for_read: owner only). Reads the
//     task's buckets by task_id, so it shows the task's full usage whichever
//     chain paid for it.
//   GET /api/v1/task-chains/{id}/token-usage?include=tasks
//     adds the member by_task: contracts.Chain_Task_Token_Usage_Wire to the
//     chain response (chain_token_usage_handlers.odin). Without the parameter
//     the response is unchanged.
//
// Work and review are always separate objects; the task total is work + review.
// There is no waiting figure. Usage on no task is the derived no_task figure.

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskchain_service "odin_test:hub/service/taskchain"

task_token_usage_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth_ctx, ok, auth_resp := require_auth_any(h.auth, req)
	if !ok do return auth_resp
	task_id := path_part(req.path, 4)
	// READ (REQ-SEC-3): owner-scoped, the same authorizer as the task read.
	task, got, err := taskchain_service.get_task_for_read(h.taskchains, auth_ctx, domain.Task_ID(task_id))
	if !got do return respond_error(err, req.request_id)
	if h.agents == nil || h.agents.agents == nil do return respond_error(domain.domain_error(.Internal_Error, "agent service is not configured"), req.request_id)

	// Everything below is request-scoped.
	context.allocator = context.temp_allocator
	buckets, list_err := iface.agent_list_task_token_buckets_by_task(h.agents.agents, task.owner_user_id, string(task.task_id))
	if list_err.code != .None do return respond_error(list_err, req.request_id)
	usage := domain.task_token_usage_aggregate(string(task.task_id), buckets)
	names := task_token_usage_names(h.agents.agents, task.owner_user_id, buckets)
	b := strings.builder_make()
	write_task_token_usage_json(&b, string(task.task_id), string(task.chain_id), usage, names)
	return respond_success(strings.to_string(b), req.request_id, auth_ctx_server_time(req))
}

// task_token_usage_include_tasks: include= is a comma list; "tasks" adds by_task.
task_token_usage_include_tasks :: proc(query: string) -> bool {
	include := query_value(query, "include")
	for part in strings.split_iterator(&include, ",") {
		if strings.trim_space(part) == contracts.TASK_TOKEN_USAGE_INCLUDE_TASKS do return true
	}
	return false
}

// Task_Token_Usage_Names resolves the display data the buckets do not carry:
// agent names by agent_id and instance display name / liveness by instance id.
// Only rows of the same owner are used.
Task_Token_Usage_Names :: struct {
	agents:    map[string]string,
	instances: map[string]Task_Token_Usage_Instance_Name,
}

Task_Token_Usage_Instance_Name :: struct {
	display_name: string,
	live:         bool,
}

task_token_usage_names :: proc(repo: ^iface.Agent_Repository, owner: domain.User_ID, buckets: []domain.Task_Token_Bucket) -> Task_Token_Usage_Names {
	out := Task_Token_Usage_Names{agents = make(map[string]string, 8), instances = make(map[string]Task_Token_Usage_Instance_Name, 8)}
	for bk in buckets {
		if bk.agent_id != "" {
			if _, seen := out.agents[bk.agent_id]; !seen {
				out.agents[bk.agent_id] = ""
				if agent, agent_ok, _ := iface.agent_get(repo, bk.agent_id); agent_ok && agent.owner_user_id == owner do out.agents[bk.agent_id] = agent.name
			}
		}
		if _, seen := out.instances[bk.agent_instance_id]; !seen {
			out.instances[bk.agent_instance_id] = {}
			if inst, inst_ok, _ := iface.agent_get_instance(repo, bk.agent_instance_id); inst_ok && inst.owner_user_id == owner {
				out.instances[bk.agent_instance_id] = {display_name = inst.display_name, live = domain.agent_runtime_status_live(inst.runtime_status)}
			}
		}
	}
	return out
}

// task_token_signed_usd: like agent_token_cost_usd_string, but a (buggy,
// reported) negative no_task cost keeps its sign instead of reading as 0.
@(private = "file")
task_token_signed_usd :: proc(micros: i64) -> string {
	if micros >= 0 do return domain.agent_token_cost_usd_string(micros)
	return fmt.tprintf("-%s", domain.agent_token_cost_usd_string(-micros))
}

write_task_token_figures_json :: proc(b: ^strings.Builder, f: domain.Task_Token_Figures) {
	strings.write_string(b, fmt.tprintf("{{\"total_tokens\":%d,\"tool_calls\":%d", domain.task_token_figures_total(f), f.tool_calls))
	strings.write_string(b, fmt.tprintf(",\"consumed\":{{\"input\":%d,\"cache_read\":%d,\"cache_write\":%d,\"output\":%d,\"reasoning\":%d}}",
		f.consumed_input, f.consumed_cache_read, f.consumed_cache_write, f.consumed_output, f.consumed_reasoning))
	strings.write_string(b, fmt.tprintf(",\"cost_usd\":%s,\"cost_source\":\"%s\",\"priced_all\":%v,\"partial\":%v,\"cache_share\":%.6f}}",
		task_token_signed_usd(f.cost_usd_micros), domain.agent_token_cost_source_from_flags(f.cost_flags),
		f.cost_flags & domain.AGENT_TOKEN_COST_UNPRICED == 0, domain.task_token_figures_partial(f), domain.task_token_figures_cache_share(f)))
}

@(private = "file")
ttu_str :: proc(b: ^strings.Builder, key, value: string, first := false) {
	if !first do strings.write_byte(b, ',')
	strings.write_byte(b, '"'); strings.write_string(b, key); strings.write_string(b, "\":\"")
	write_handler_json_string(b, value)
	strings.write_byte(b, '"')
}

@(private = "file")
ttu_figures :: proc(b: ^strings.Builder, key: string, f: domain.Task_Token_Figures) {
	strings.write_string(b, fmt.tprintf(",\"%s\":", key))
	write_task_token_figures_json(b, f)
}

@(private = "file")
ttu_holders :: proc(b: ^strings.Builder, holders: []domain.Task_Token_Holder, names: Task_Token_Usage_Names) {
	strings.write_string(b, ",\"holders\":[")
	for hd, i in holders {
		if i > 0 do strings.write_byte(b, ',')
		inst := names.instances[hd.agent_instance_id]
		strings.write_byte(b, '{')
		ttu_str(b, "agent_instance_id", hd.agent_instance_id, true)
		ttu_str(b, "display_name", inst.display_name)
		ttu_figures(b, "figures", hd.figures)
		ttu_str(b, "first_at", hd.first_at)
		ttu_str(b, "last_at", hd.last_at)
		strings.write_string(b, fmt.tprintf(",\"live\":%v}}", inst.live))
	}
	strings.write_byte(b, ']')
}

write_task_token_usage_json :: proc(b: ^strings.Builder, task_id, chain_id: string, usage: domain.Task_Token_Usage, names: Task_Token_Usage_Names) {
	strings.write_byte(b, '{')
	ttu_str(b, "task_id", task_id, true)
	ttu_str(b, "chain_id", chain_id)
	ttu_figures(b, "total", usage.total)
	ttu_figures(b, "work", usage.work)
	ttu_figures(b, "review", usage.review)
	strings.write_string(b, ",\"reviewers\":[")
	for rv, i in usage.reviewers {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '{')
		ttu_str(b, "agent_id", rv.agent_id, true)
		ttu_str(b, "agent_name", names.agents[rv.agent_id])
		ttu_figures(b, "figures", rv.figures)
		strings.write_string(b, ",\"rounds\":[")
		for rd, j in rv.rounds {
			if j > 0 do strings.write_byte(b, ',')
			strings.write_string(b, fmt.tprintf("{{\"attempt_no\":%d", rd.attempt_no))
			ttu_figures(b, "figures", rd.figures)
			strings.write_byte(b, '}')
		}
		strings.write_string(b, "]}")
	}
	strings.write_string(b, "],\"attempts\":[")
	for at, i in usage.attempts {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_string(b, fmt.tprintf("{{\"attempt_no\":%d,\"work\":{{\"figures\":", at.attempt_no))
		write_task_token_figures_json(b, at.work)
		ttu_holders(b, at.work_holders[:], names)
		strings.write_string(b, "},\"review\":{\"figures\":")
		write_task_token_figures_json(b, at.review)
		strings.write_string(b, ",\"reviewers\":[")
		for rv, j in at.review_by {
			if j > 0 do strings.write_byte(b, ',')
			strings.write_byte(b, '{')
			ttu_str(b, "agent_id", rv.agent_id, true)
			ttu_str(b, "agent_name", names.agents[rv.agent_id])
			ttu_figures(b, "figures", rv.figures)
			ttu_holders(b, rv.holders[:], names)
			strings.write_byte(b, '}')
		}
		strings.write_string(b, "]}}")
	}
	strings.write_string(b, "]}")
}

// Chain_Task_Token_Task_Info is what a By task row shows of its ticket.
// chain_id differs from the paying chain for a "ticket in another chain";
// found is false for a task row that no longer exists (deleted).
Chain_Task_Token_Task_Info :: struct {
	title:    string,
	state:    string,
	chain_id: string,
	found:    bool,
}

// chain_task_token_usage_load reads what by_task needs for a chain: its
// buckets, its instances' reset excess, and the tickets the rows name.
// instances are the chain's instances already listed by the caller.
chain_task_token_usage_load :: proc(h: ^Taskchain_Handlers, chain: domain.Task_Chain, instances: []domain.Agent_Instance) -> (usage: domain.Chain_Task_Token_Usage, tasks: map[string]Chain_Task_Token_Task_Info, err: domain.Domain_Error) {
	buckets: []domain.Task_Token_Bucket
	if buckets, err = iface.agent_list_task_token_buckets_by_chain(h.agents.agents, chain.owner_user_id, string(chain.chain_id)); err.code != .None do return
	excess: map[string]domain.Task_Token_Meter
	if excess, err = iface.agent_list_token_reset_excess_by_chain(h.agents.agents, chain.owner_user_id, string(chain.chain_id)); err.code != .None do return
	usage = domain.task_chain_token_by_task(instances, buckets, excess)
	tasks = make(map[string]Chain_Task_Token_Task_Info, len(usage.tasks))
	if len(usage.tasks) == 0 do return
	own, list_err := iface.taskchain_list_tasks_by_chain(h.taskchains.repo, chain.chain_id, chain.owner_user_id)
	if list_err.code != .None do return usage, tasks, list_err
	for t in own do tasks[string(t.task_id)] = {title = t.title, state = domain.task_state_string(t.state), chain_id = string(t.chain_id), found = true}
	for row in usage.tasks {
		if _, seen := tasks[row.task_id]; seen do continue
		info := Chain_Task_Token_Task_Info{}
		// A ticket of another chain (plan 4.3), only when it is the same owner's.
		if t, t_ok, _ := iface.taskchain_get_task(h.taskchains.repo, domain.Task_ID(row.task_id)); t_ok && t.owner_user_id == chain.owner_user_id {
			info = {title = t.title, state = domain.task_state_string(t.state), chain_id = string(t.chain_id), found = true}
		}
		tasks[row.task_id] = info
	}
	return
}

write_chain_task_token_usage_json :: proc(b: ^strings.Builder, chain_id: string, usage: domain.Chain_Task_Token_Usage, tasks: map[string]Chain_Task_Token_Task_Info) {
	strings.write_string(b, "{\"tasks\":[")
	for row, i in usage.tasks {
		if i > 0 do strings.write_byte(b, ',')
		info := tasks[row.task_id]
		strings.write_byte(b, '{')
		ttu_str(b, "task_id", row.task_id, true)
		ttu_str(b, "title", info.title)
		ttu_str(b, "state", info.state)
		if info.found && info.chain_id != chain_id do ttu_str(b, "task_chain_id", info.chain_id)
		ttu_figures(b, "total", row.total)
		ttu_figures(b, "work", row.work)
		ttu_figures(b, "review", row.review)
		strings.write_string(b, fmt.tprintf(",\"attempts\":%d}}", row.attempts))
	}
	strings.write_byte(b, ']')
	ttu_figures(b, "work", usage.work)
	ttu_figures(b, "review", usage.review)
	ttu_figures(b, "no_task", usage.no_task)
	if usage.has_reconciliation {
		r := usage.reconciliation
		strings.write_string(b, fmt.tprintf(",\"reconciliation\":{{\"chain_total\":%d,\"attributed_total\":%d,\"reset_excess\":%d,\"unexplained\":%d}}",
			r.chain_total, r.attributed_total, r.reset_excess, r.unexplained))
	}
	strings.write_byte(b, '}')
}
