package app

import "core:encoding/json"
import "core:strings"
import sqlite "odin_test:hub/repository/sqlite"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"
import mcp "odin_test:hub/service/mcp"
import vd "odin_test:hub/service/vault_directory"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import agent "odin_test:hub/service/agent"
import fleet_settings "odin_test:hub/service/fleet_settings"
import contracts "odin_test:contracts"

mcp_task_write_check :: proc(g:^App_Graph,raw:string,view:mcp.Access_View,tool:string)->string {
	impl:sqlite.Vault_Directory_Repo_SQLite
	repo:=sqlite.new_vault_directory_repository(&impl,&g.db)
	directory:=vd.Service{repo=&repo,clock=&g.clock}
	authority:=MCP_Task_Authority{conn=&g.db,directory=&directory}
	service:=g.mcp_delegation
	service.authority_ctx=&authority;service.authority=mcp_task_authority
	return mcp.control_write_authorized(sqlite.mcp_transaction_view(&g.db),&service,&directory,raw,view,tool)
}
mcp_task_error :: proc(err:domain.Domain_Error)->string {
	#partial switch err.code {
	case .None:return ""
	case .Not_Found,.Forbidden:return "not_found"
	case .Conflict:
		// Chain completion refusals name what to refresh or resolve; a managed
		// runtime names where it is edited (fleet.apply).
		for code in ([]string{"work_changed","chain_incomplete","fleet_runtime_managed"}) {
			if mcp_error_has_code(err.details_json,code) do return code
		}
		return mcp_conflict(err.details_json)
	case .Bridge_Offline:return "bridge_offline"
	case .Provider_Unavailable:return "provider_unavailable"
	case .Validation_Failed,.Unprocessable_Entity:
		// Agent-id assignment refusals name their fix (REQ-SCHED-3/4/8).
		for code in ([]string{"assignee_required","reviewer_is_assignee","review_roles_removed","fleet_roles_removed","brief_incomplete","memory_not_editable"}) {
			if mcp_error_has_code(err.details_json,code) do return code
		}
		if mcp_error_has_code(err.details_json,"dependency_cycle") do return "conflict: dependency_cycle"
		return "invalid_arguments"
	case:return "request_failed"
	}
}
mcp_error_has_code :: proc(details,code:string)->bool {
	return strings.contains(details,strings.concatenate({`"code":"`,code,`"`},context.temp_allocator))
}
// Why native refused a conflicting edit, as fixed codes only: native messages and
// details can hold titles, ids or other private text and are never forwarded.
MCP_CONFLICT_REASONS := [?]string{
	"task_leased","task_draft","chain_draft","chain_inactive","already_published","invalid_transition","dependency_cycle",
	"work_already_started","output_already_consumed","task_terminal","task_not_terminal","task_not_blocked","task_held","workflow_task_managed","recovery_managed",
}
// Only finishing the recovery task frees the ticket. Cancelling it parks the
// ticket on the user instead (recovery_cancelled escalation, N5), and an answer
// then frees it; the text never claims that cancelling does.
MCP_RECOVERY_MANAGED_TEXT :: "conflict: recovery_managed: the task waits for its recovery task (blocked_ref); finishing that task lifts the block. Cancelling it does not: the task then waits for the user's answer (in Ninjy, or tasks.control action answer when the user asks for it)"
mcp_conflict :: proc(details:string)->string {
	for code in MCP_CONFLICT_REASONS do if mcp_error_has_code(details,code) {
		if code=="recovery_managed" do return MCP_RECOVERY_MANAGED_TEXT
		if code!="task_leased" do return strings.concatenate({"conflict: ",code},context.temp_allocator)
		out:=strings.builder_make(context.temp_allocator)
		strings.write_string(&out,"conflict: task_leased")
		leased:struct {fields:[]string}
		_=json.unmarshal_string(details,&leased,.JSON,context.temp_allocator)
		// Native field names, as this tool's argument names.
		separator:=" ("
		for pair in ([][2]string{{"title","title"},{"description","description"},{"brief.assignee","assignee_agent_id"},{"brief.reviewers","reviewers"},{"bridge_id","bridge_id"}}) {
			for field in leased.fields do if field==pair[0] {
				strings.write_string(&out,separator);strings.write_string(&out,pair[1]);separator=", "
				break
			}
		}
		if separator==", " do strings.write_byte(&out,')')
		return strings.to_string(out)
	}
	return "conflict"
}

// The shared runtime of an agent on a bridge with Fleet settings; found=false on
// a bridge without them. Reads only local settings, inside the caller's write
// transaction. The caller owns the runtime strings.
mcp_shared_runtime :: proc(g:^App_Graph,owner:domain.User_ID,agent_id,bridge_id:string)->(runtime:domain.Fleet_Runtime,found:bool,code:string) {
	if g.taskchains.agent_service==nil do return {},false,"provider_unavailable"
	s:=agent.fleet_service(g.taskchains.agent_service)
	resolved,err:=fleet_settings.resolve(&s,owner,bridge_id,agent_id,{},catalog_fallback=false)
	if err.code!=.None do return {},false,"request_failed"
	if resolved.revision==0 {domain.fleet_runtime_destroy(resolved.runtime);return {},false,""}
	return resolved.runtime,true,""
}

mcp_runtime_launchable :: proc(g:^App_Graph,owner:domain.User_ID,agent_id,bridge_id:string,r:domain.Fleet_Runtime)->bool {
	_,valid,_:=agent.resolve_provider_model(g.taskchains.agent_service,mcp.control_auth(string(owner)),agent_id,bridge_id,{provider=r.provider,model=r.model,provider_profile=r.provider_profile})
	return valid
}

// Action fleet: staff an agent on an explicit bridge. A bridge with Fleet
// settings takes staffing only and launches its shared runtime; any other bridge
// needs its own provider and model.
mcp_configure_fleet :: proc(g:^App_Graph,chains:^tc.Taskchain_Service,principal:contracts.Auth_Context,chain:domain.Task_Chain,input:tc.Upsert_Fleet_Input)->string {
	owner:=chain.owner_user_id
	a,exists,aerr:=iface.agent_get(&g.repos.agents,input.agent_id)
	if !exists || aerr.code!=.None || a.owner_user_id!=owner do return mcp.not_found("agent_id","agents.list")
	if a.state!=.Active do return "agent_archived"
	// runner external without a bridge (12.7 R1): switch the row to external
	// agents, keeping its bridge, runtime and staffing for a later switch back.
	if input.runner!=nil && input.runner^==domain.FLEET_RUNNER_EXTERNAL && (input.bridge_id==nil || input.bridge_id^=="") do return mcp_configure_fleet_runner(chains,principal,chain,input)
	if input.bridge_id==nil do return "placement_required"
	b,bridge_exists,berr:=iface.bridge_get_bridge(&g.repos.bridges,input.bridge_id^)
	if !bridge_exists || berr.code!=.None || b.owner_user_id!=owner do return mcp.not_found("bridge_id","bridges.list")
	if b.status!=.Online || b.plan_disabled_at!="" || b.enrollment_pending_until!="" do return "bridge_offline"
	settings:=agent.fleet_service(g.taskchains.agent_service)
	runtime,managed,code:=mcp_shared_runtime(g,owner,input.agent_id,b.bridge_id)
	if code!="" do return code
	defer if managed do domain.fleet_runtime_destroy(runtime)
	if managed && input.has_runtime do return "fleet_runtime_managed"
	// REQ-PG-5: a Provider Group stands in for provider/model; its
	// representative entry must be launchable here, and no per-bridge
	// selection is pinned (a selection would win over the group).
	grouped:=input.provider_group_id!=nil && input.provider_group_id^!=""
	if !managed {
		if grouped {
			r,e:=fleet_settings.group_runtime_resolve(&settings,owner,b.bridge_id,input.agent_id,{provider_group_id=input.provider_group_id^,provider_group_strategy=input.provider_group_strategy})
			if e.code!=.None do return mcp_task_error(e)
			runtime=r
		} else {
			if input.provider=="" || input.model=="" do return "placement_configuration_required"
			runtime={input.provider,input.provider_profile,input.model, "", ""}
		}
	}
	if !mcp_runtime_launchable(g,owner,input.agent_id,b.bridge_id,runtime) do return "provider_unavailable"
	prior,perr:=iface.taskchain_list_fleets_by_chain(&g.repos.taskchains,chain.chain_id,owner)
	if perr.code!=.None do return "request_failed"
	selections:=make(map[string]domain.Fleet_Bridge_Model,context.temp_allocator)
	pinned:=false
	for row in prior do if row.agent_id==input.agent_id {
		if row.bridge_models_json!="" && json.unmarshal_string(row.bridge_models_json,&selections,.JSON,context.temp_allocator)!=nil do return "request_failed"
		// The row moves to another bridge: keep the one it leaves selected. A
		// managed bridge needs no selection of its own.
		if row.bridge_id!="" && row.bridge_id!=b.bridge_id && row.provider!="" && row.model!="" {
			if _,present:=selections[row.bridge_id];!present {
				left_managed,serr:=fleet_settings.bridge_managed(&settings,owner,row.bridge_id)
				// A bridge that no longer exists leaves no selection to keep.
				if serr.code==.Not_Found do continue
				if serr.code!=.None do return "request_failed"
				if !left_managed {selections[row.bridge_id]={provider=row.provider,model=row.model,provider_profile=row.provider_profile};pinned=true}
			}
		}
	}
	fleet:=input
	if !managed && !grouped {selections[b.bridge_id]={provider=runtime.provider,model=runtime.model,provider_profile=runtime.provider_profile};pinned=true}
	if !managed && grouped && b.bridge_id in selections {delete_key(&selections,b.bridge_id);pinned=true}
	if pinned {
		encoded,eerr:=json.marshal(selections,allocator=context.temp_allocator)
		if eerr!=nil do return "request_failed"
		fleet.bridge_models_json=string(encoded)
	}
	// The row's own runtime reaches every bridge without a selection, so native
	// refuses to change it once any owned bridge is managed. Send none: native
	// keeps the stored one and this bridge's selection carries the new runtime.
	shared,oerr:=fleet_settings.owner_has_managed_bridge(&settings,owner)
	if oerr.code!=.None do return "request_failed"
	if shared {
		fleet.provider="";fleet.model="";fleet.provider_profile=""
		fleet.has_runtime=false;fleet.has_provider_profile=false
		fleet.provider_group_id=nil;fleet.provider_group_strategy=""
	}
	_,err:=tc.upsert_fleet(chains,principal,fleet)
	return mcp_task_error(err)
}

// Explicit fleet placement prevents a selected agent/machine from silently
// inheriting another provider or falling back to the coordinator's machine.
mcp_task_target :: proc(g:^App_Graph,owner:domain.User_ID,chain:domain.Task_Chain_ID,agent_id,bridge_id:string)->string {
	if agent_id=="" && bridge_id=="" do return ""
	// A task always keeps an assignee: clearing it (bridge kept) names that, not placement.
	if agent_id=="" do return "assignee_required"
	if !strings.has_prefix(agent_id,"agt_") do return "placement_required"
	a,found,err:=iface.agent_get(&g.repos.agents,agent_id)
	if !found || err.code!=.None || a.owner_user_id!=owner do return mcp.not_found("assignee_agent_id","agents.list")
	if a.state!=.Active do return "agent_archived"
	// An agent that works in this chain only as an external agent is never
	// launched, so its task needs no bridge, provider or model (12.7 R1).
	// A bridge_id sent anyway is still checked for ownership by the task
	// service (validate_task_bridge) when the task is saved.
	{
		rows,rerr:=iface.taskchain_list_fleets_by_chain(&g.repos.taskchains,chain,owner)
		if rerr.code!=.None do return "request_failed"
		for row in rows do if row.agent_id==agent_id && domain.fleet_is_external(row) do return ""
	}
	if bridge_id=="" do return "placement_required"
	b,owned,berr:=iface.bridge_get_bridge(&g.repos.bridges,bridge_id)
	if !owned || berr.code!=.None || b.owner_user_id!=owner do return mcp.not_found("bridge_id","bridges.list")
	if b.status!=.Online || b.plan_disabled_at!="" || b.enrollment_pending_until!="" do return "bridge_offline"
	rows,rerr:=iface.taskchain_list_fleets_by_chain(&g.repos.taskchains,chain,owner)
	if rerr.code!=.None do return "request_failed"
	for row in rows do if row.agent_id==agent_id {
		// With Fleet settings, staffing on the chain is enough: the shared policy
		// names the runtime on that bridge.
		shared,managed,code:=mcp_shared_runtime(g,owner,agent_id,bridge_id)
		if code!="" do return code
		if managed {
			defer domain.fleet_runtime_destroy(shared)
			if !mcp_runtime_launchable(g,owner,agent_id,bridge_id,shared) do return "provider_unavailable"
			return ""
		}
		explicit:=row.bridge_id==bridge_id
		if row.bridge_models_json!="" {
			entries:map[string]domain.Fleet_Bridge_Model
			if json.unmarshal_string(row.bridge_models_json,&entries,.JSON,context.temp_allocator)!=nil do return "request_failed"
			if _,present:=entries[bridge_id];present do explicit=true
		}
		provider,model:=tc.fleet_model_on_bridge(row,bridge_id)
		profile:=tc.fleet_profile_on_bridge(row,bridge_id)
		if !explicit || provider=="" || model=="" do return "placement_configuration_required"
		if !mcp_runtime_launchable(g,owner,agent_id,bridge_id,{provider,profile,model, "", ""}) do return "provider_unavailable"
		return ""
	}
	return "placement_configuration_required"
}

// Who works one task, as the caller's runner asks. external: an external agent
// (the one named, else the task's own when it already is one, else "External
// agent"), staffed as such with no bridge. bridge: the named agent on a bridge,
// staffed there when the bridge has Fleet settings. It moves only this task: an
// agent already staffed the other way in the chain is refused by name.
mcp_task_runner :: proc(g:^App_Graph,chains:^tc.Taskchain_Service,principal:contracts.Auth_Context,chain:domain.Task_Chain,runner,named,stored,bridge_id:string)->(agent_id,code:string) {
	rows,err:=iface.taskchain_list_fleets_by_chain(&g.repos.taskchains,chain.chain_id,chain.owner_user_id)
	if err.code!=.None do return "","request_failed"
	external_row,bridge_row:=false,false
	agent_id=named if named!="" else stored
	for row in rows do if row.agent_id==agent_id {external_row=domain.fleet_is_external(row);bridge_row=!external_row}
	if runner==domain.FLEET_RUNNER_EXTERNAL {
		if named=="" && !external_row do agent_id=""
		agent_id,code=mcp_work_agent(g,principal,agent_id)
		if code=="not_found" do code=mcp.not_found("assignee_agent_id","agents.list")
		if code!="" do return "",code
		return agent_id,mcp_external_staff(g,chain,agent_id)
	}
	if agent_id=="" do return "","assignee_required"
	if external_row {
		if named=="" do return "","assignee_required: runner bridge needs the assignee_agent_id of the Ninjy agent that takes the task over"
		return "",MCP_RUNNER_IS_EXTERNAL
	}
	if bridge_id=="" do return "","placement_required"
	if !bridge_row {
		bridge:=bridge_id
		if code=mcp_configure_fleet(g,chains,principal,chain,{chain_id=chain.chain_id,agent_id=agent_id,bridge_id=&bridge,capacity=1});code!="" do return "",code
	}
	return agent_id,""
}

mcp_task_stored_target :: proc(g:^App_Graph,task:domain.Task)->string {
	if task.workflow_run_id!="" do return "" // engine-managed placement
	value,err:=json.parse_string(task.brief_json if task.brief_json!="" else "{}",parse_integers=true,allocator=context.temp_allocator)
	obj,typed:=value.(json.Object)
	if err!=nil || !typed do return "request_failed"
	assignee,_:=obj["assignee"].(json.String)
	return mcp_task_target(g,task.owner_user_id,task.chain_id,string(assignee),task.bridge_id)
}

mcp_mutate_task :: proc(ctx:rawptr,raw:string,view:mcp.Access_View,command:mcp.Control_Task_Command)->(string,string) {
	g:=(^App_Graph)(ctx)
	uow,begun,err:=iface.unit_of_work_begin(&g.uow_factory)
	if !begun || err.code!=.None do return "","request_failed"
	finished:=false
	defer if !finished do iface.unit_of_work_rollback(&uow)
	if code:=mcp_task_write_check(g,raw,view,command.tool);code!="" do return "",code
	if command.tool=="tasks.update" || command.tool=="tasks.control" {
		bound,owned,berr:=tc.get_task_for_read(&g.taskchains,mcp.control_auth(view.owner),command.task_id)
		if !owned || berr.code!=.None || bound.chain_id!=command.chain_id do return "",mcp.not_found("chain_id and task_id","tasks.list")
	} else {
		_,owned,berr:=tc.get_chain_for_read(&g.taskchains,mcp.control_auth(view.owner),command.chain_id)
		if !owned || berr.code!=.None do return "",mcp.not_found("chain_id","chains.list")
	}
	prior,result,found,rerr:=sqlite.mcp_receipt_get(&g.db,view.owner,view.grant,command.tool,command.request_id)
	if rerr.code!=.None do return "","request_failed"
	if found {
		if prior!=command.digest do return "","idempotency_conflict"
		encoded,loaded:=sqlite.mcp_receipt_result(&g.db,view.owner,view.grant,command.tool,command.request_id)
		if !loaded || encoded=="" do return "","request_failed"
		return mcp_replay(command.tool,encoded),""
	}
	principal:=mcp.control_auth(view.owner)
	reviewers:=command.create.reviewer_agent_ids
	if command.tool=="tasks.update" do reviewers=command.update.reviewer_agent_ids
	for reviewer in reviewers {
		// The connected user as reviewer; native turns on requires_user_approval.
		if reviewer==tv2.REVIEWER_USER do continue
		a,exists,aerr:=iface.agent_get(&g.repos.agents,reviewer)
		if !strings.has_prefix(reviewer,"agt_") || !exists || aerr.code!=.None || string(a.owner_user_id)!=view.owner do return "",mcp.not_found("reviewers","agents.list")
	}
	chains:=g.taskchains
	chains.attention=nil // refresh cards after commit, never under the outer UOW
	service:=mcp.Control_Service{chains=&chains}
	task:domain.Task
	chain_id:=command.chain_id
	if command.tool=="tasks.update" || command.tool=="tasks.control" {
		var_ok:bool
		task,var_ok,err=tc.get_task_for_read(&g.taskchains,principal,command.task_id)
		if !var_ok || err.code!=.None || task.chain_id!=command.chain_id do return "",mcp.not_found("chain_id and task_id","tasks.list")
		chain_id=task.chain_id
		revision,ok:=mcp.control_task_revision(&service,task)
		if !ok do return "","request_failed"
		if revision!=command.expected_revision do return "","revision_conflict"
	}
	chain,owned,cerr:=tc.get_chain_for_read(&g.taskchains,principal,chain_id)
	if !owned || cerr.code!=.None do return "",mcp.not_found("chain_id","chains.list")
	id:string
	operation_err:domain.Domain_Error
	ok:=false
	outcome:=mcp.Control_Mutation_Result{changed=true,applied_fields=command.applied_fields}
	switch command.tool {
	case "tasks.create":
		create_input:=command.create
		if command.runner!="" {
			code:string
			create_input.assignee_agent_id,code=mcp_task_runner(g,&chains,principal,chain,command.runner,command.create.assignee_agent_id,"",command.create.bridge_id)
			if code!="" do return "",code
		}
		if code:=mcp_task_target(g,chain.owner_user_id,chain_id,create_input.assignee_agent_id,create_input.bridge_id);code!="" do return "",code
		created,created_ok,create_err:=tc.create_task(&chains,principal,create_input)
		id=string(created.task_id);ok=created_ok;operation_err=create_err
	case "tasks.update":
        // The mandatory whole-record revision was checked in this transaction.
        // Bind the native requirement revision to that same read; MCP callers
        // cannot silently bypass its optimistic concurrency check.
        req_state, req_err := tv2.requirements_read(g.taskchains.repo,task)
        if req_err.code!=.None do return "","request_failed"
        update_input:=command.update
        update_input.expected_requirements_revision=req_state.revision
        update_input.require_requirements_context=true
		no_bridge:=""
		if command.runner!="" {
			if task.workflow_run_id!="" do return "","conflict: workflow_task_managed"
			if command.runner==domain.FLEET_RUNNER_EXTERNAL && task.bridge_id!="" do update_input.bridge_id=&no_bridge
			bridge:=update_input.bridge_id^ if update_input.bridge_id!=nil else task.bridge_id
			stored:=tv2.brief_assignee(task.brief_json)
			assignee,code:=mcp_task_runner(g,&chains,principal,chain,command.runner,command.update.assignee_agent_id,stored,bridge)
			if code!="" do return "",code
			if assignee!=stored {update_input.assignee_agent_id=assignee;update_input.has_assignee=true}
		}
		if update_input.has_assignee || update_input.bridge_id!=nil {
			brief,_:=json.parse_string(task.brief_json,parse_integers=true,allocator=context.temp_allocator)
			obj,_:=brief.(json.Object);assignee,_:=obj["assignee"].(json.String)
			a:=string(assignee);b:=task.bridge_id
			if update_input.has_assignee do a=update_input.assignee_agent_id
			if update_input.bridge_id!=nil do b=update_input.bridge_id^
			if code:=mcp_task_target(g,chain.owner_user_id,chain_id,a,b);code!="" do return "",code
		}
		updated,updated_ok,update_err:=tc.update_task(&chains,principal,task.task_id,update_input)
		id=string(updated.task_id);ok=updated_ok;operation_err=update_err
	case "tasks.control":
		if command.action=="publish" {if code:=mcp_task_stored_target(g,task);code!="" do return "",code}
		actor:=tv2.Actor{kind=tv2.ACTOR_USER,id=view.owner}
		switch command.action {
		case "publish":_,ok,operation_err=tc.publish_task(&chains,principal,task.task_id)
		case "cancel":_,ok,operation_err=tc.cancel_task(&chains,principal,task.task_id,command.reason)
		case "reopen":_,ok,operation_err=tv2.task_reopen(&g.task_engine,task,actor)
		case "answer":_,ok,operation_err=tv2.task_answer(&g.task_engine,task,actor,command.reason)
		case "hold":
			res:tv2.Hold_Result;res,ok,operation_err=tv2.task_hold(&g.task_engine,task,actor,command.reason)
			outcome.changed=res.changed;outcome.checkpoint_requested=res.checkpoint_requested
		case "release":
			res:tv2.Hold_Result;res,ok,operation_err=tv2.task_release(&g.task_engine,task,actor)
			outcome.changed=res.changed
		case "recheck":
			res:tv2.Recheck_Result;res,ok,operation_err=tv2.task_recheck(&g.task_engine,task,actor)
			outcome.changed=res.changed
			outcome.actions=mcp.control_outcome_codes(res.actions,true)
			outcome.reasons=mcp.control_outcome_codes(res.reasons,false)
		case:return "","invalid_arguments"
		}
		id=string(task.task_id)
	case "chains.configure":
		revision,_,valid:=mcp.control_configuration(&service,chain)
		if !valid do return "","request_failed"
		if revision!=command.expected_revision do return "","revision_conflict"
		switch command.action {
		case "publish":
			tasks,terr:=tc.list_tasks(&g.taskchains,principal,chain.chain_id)
			if terr.code!=.None do return "","request_failed"
			for task in tasks do if code:=mcp_task_stored_target(g,task);code!="" do return "",code
			_,ok,operation_err=tc.publish_chain(&chains,principal,chain.chain_id)
		case "fleet":
			if code:=mcp_configure_fleet(g,&chains,principal,chain,command.fleet);code!="" do return "",code
			ok=true
		case "caps":
			// Chain cap (REQ-SCHED-34); the service validates the ranges.
			if !command.caps.has_max_parallel && !command.caps.has_review_reserve do return "","invalid_arguments: max_parallel or review_reserve is required"
			_,ok,operation_err=tc.update_chain(&chains,principal,chain.chain_id,command.caps)
			if operation_err.code==.Validation_Failed do return "","invalid_arguments: max_parallel or review_reserve is invalid"
		case:return "","invalid_arguments"
		}
		id=string(chain.chain_id)
	case "chains.update":
		revision,valid:=mcp.control_configuration_revision(&service,chain)
		if !valid do return "","request_failed"
		if revision!=command.expected_revision do return "","revision_conflict"
		next:domain.Task_Chain_Status
		switch command.action {
		case "":_,ok,operation_err=tc.update_chain(&chains,principal,chain.chain_id,command.edit)
		case "complete":_,ok,operation_err=tc.complete_chain(&chains,principal,chain.chain_id,command.work_revision,command.summary)
		case "cancel","archive","reopen":
			switch command.action {case "cancel":next=.Cancelled;case "archive":next=.Archived;case:next=.Active}
			// A chain already in that status repeats no stop or notice; reopen of
			// a draft still goes native so it gets chain_draft.
			if chain.status==next && (chain.publish_state==.Published || next!=.Active) {ok=true;outcome.changed=false}
			else {_,ok,operation_err=tc.change_chain_status(&chains,principal,chain.chain_id,next)}
		case:return "","invalid_arguments"
		}
		id=string(chain.chain_id)
	case:return "","invalid_arguments"
	}
	if !ok || operation_err.code!=.None {code:=mcp_task_error(operation_err);if code=="" do code="request_failed";return "",code}
	outcome.resource_id=id;outcome.chain_id=string(chain_id)
	outcome.status="completed";if !outcome.changed do outcome.status="noop";if outcome.checkpoint_requested do outcome.status="accepted"
	chain_tool:=command.tool=="chains.configure" || command.tool=="chains.update"
	if chain_tool {
		fresh,exists,ferr:=iface.taskchain_get_chain(&g.repos.taskchains,chain_id)
		if !exists || ferr.code!=.None do return "","request_failed"
		outcome.revision,ok=mcp.control_configuration_revision(&service,fresh)
		outcome.state=mcp.control_chain_status(fresh);outcome.publish_state=mcp.control_publish_state(fresh.publish_state)
	} else {
		fresh,exists,ferr:=iface.taskchain_get_task(&g.repos.taskchains,domain.Task_ID(id))
		if !exists || ferr.code!=.None do return "","request_failed"
		outcome.task_id=id;outcome.state=domain.task_state_string(fresh.state);outcome.publish_state=mcp.control_publish_state(fresh.publish_state)
		outcome.blocked=strings.trim_space(fresh.blocked_on_json)!=""
		outcome.revision,ok=mcp.control_task_revision(&service,fresh)
		outcome.assignee_agent_id=tv2.brief_assignee(fresh.brief_json)
		rows,ferr2:=iface.taskchain_list_fleets_by_chain(&g.repos.taskchains,chain_id,fresh.owner_user_id)
		if ferr2.code!=.None do return "","request_failed"
		outcome.runner=domain.FLEET_RUNNER_BRIDGE
		for row in rows do if row.agent_id==outcome.assignee_agent_id && domain.fleet_is_external(row) do outcome.runner=domain.FLEET_RUNNER_EXTERNAL
	}
	if !ok do return "","request_failed"
	encoded,eerr:=json.marshal(outcome,allocator=context.temp_allocator)
	if eerr!=nil do return "","request_failed"
	if perr:=sqlite.mcp_receipt_put(&g.db,view.owner,view.grant,command.tool,command.request_id,command.digest,id,string(encoded));perr.code!=.None do return "","request_failed"
	commit_ok,commit_err:=iface.unit_of_work_commit(&uow)
	// COMMIT consumes the UOW even on failure (SQLite rolls back and frees it).
	finished=true
	if !commit_ok || commit_err.code!=.None do return "","request_failed"
	if !chain_tool do contracts.attention_notify(g.taskchains.attention,view.owner,contracts.ATTENTION_SOURCE_TASK,id)
	return string(encoded),""
}

// mcp_configure_fleet_runner repeats the stored row with only the runner (and
// any capacity or pause sent) changed. An agent with no row gets an external
// row of capacity 1, which needs no bridge, provider or model.
mcp_configure_fleet_runner :: proc(chains:^tc.Taskchain_Service,principal:contracts.Auth_Context,chain:domain.Task_Chain,input:tc.Upsert_Fleet_Input)->string {
	rows,err:=tc.list_fleets(chains,principal,chain.chain_id)
	if err.code!=.None do return mcp_task_error(err)
	fleet:=input
	fleet.bridge_id=nil;fleet.provider="";fleet.model="";fleet.provider_profile=""
	fleet.has_runtime=false;fleet.has_provider_profile=false
	fleet.provider_group_id=nil;fleet.provider_group_strategy=""
	for row in rows do if row.agent_id==input.agent_id {
		fleet.provider,fleet.model,fleet.provider_profile=row.provider,row.model,row.provider_profile
		fleet.has_runtime=row.provider!="" || row.model!=""
		fleet.has_provider_profile=row.provider_profile!=""
		if fleet.capacity==0 do fleet.capacity=row.capacity
		fleet.min_warm,fleet.idle_ttl_seconds=row.min_warm,row.idle_ttl_seconds
		break
	}
	if fleet.capacity==0 do fleet.capacity=1
	_,uerr:=tc.upsert_fleet(chains,principal,fleet)
	return mcp_task_error(uerr)
}
