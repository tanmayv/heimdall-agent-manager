#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

MCP_REASON_SECRET :: "Private refused text"
// The whole refusal text: a fixed code, nothing from the request or the record.
mcp_reason_expect :: proc(t:^testing.T,response:http.Response,code:string,loc:=#caller_location) {
	outer:struct {result:struct {content:[]struct {text:string},isError:bool}}
	_=json.unmarshal_string(response.body,&outer,.JSON,context.temp_allocator)
	testing.expectf(t,outer.result.isError && len(outer.result.content)==1 && outer.result.content[0].text==code,"want %s: %s",code,response.body,loc=loc)
}

// Runs inside mcp_task_test_placement: agt_placement is staffed on
// brg_placement_b, which is online, and `leased` is a task one of its instances
// holds.
mcp_task_test_reasons :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,model:string,leased:domain.Task_ID) {
	now:=mcp_task_test_now(nil);owner:=domain.User_ID(view.owner)
	service:=mcp.Control_Service{chains=&g.taskchains}
	chain_id:=domain.Task_Chain_ID("chain_reasons")
	_,chain_ok,_:=iface.taskchain_save_chain(&g.repos.taskchains,{chain_id=chain_id,owner_user_id=owner,title="Synthetic",kind="mixed_work",status=.Active,created_at=now,updated_at=now})
	_,reviewer_ok,_:=iface.agent_save(&g.repos.agents,{agent_id="agt_reason_reviewer",owner_user_id=owner,name="Reviewer",slug="reason-reviewer",template_id=domain.TEMPLATE_EMPTY_ID,state=.Active,created_at=now,updated_at=now})
	_,foreign_ok,_:=iface.agent_save(&g.repos.agents,{agent_id="agt_reason_foreign",owner_user_id="foreign_owner",name="Foreign",slug="reason-foreign",template_id=domain.TEMPLATE_EMPTY_ID,state=.Active,created_at=now,updated_at=now})
	if !testing.expect(t,chain_ok && reviewer_ok && foreign_ok) do return
	draft,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,chain_id)
	configuration,_,_:=mcp.control_configuration(&service,draft)
	if mcp_task_test_output(t,mcp_task_test_call(h,headers,"chains.configure",json.Object{"chain_id"=json.String(chain_id),"request_id"=json.String("reason_fleet"),"expected_revision"=json.String(configuration),"action"=json.String("fleet"),"agent_id"=json.String("agt_placement"),"bridge_id"=json.String("brg_placement_b"),"provider"=json.String("codex"),"model"=json.String(model)}))==nil do return

	// The literal user is a reviewer: native turns the approval on.
	create:=json.Object{"chain_id"=json.String(chain_id),"request_id"=json.String("reason_user"),"title"=json.String("Synthetic"),"goal"=json.String("Synthetic"),"acceptance"=json.Array{json.String("Synthetic")},"assignee_agent_id"=json.String("agt_placement"),"bridge_id"=json.String("brg_placement_b"),"reviewers"=json.Array{json.String("user")}}
	first:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"tasks.create",create));if first==nil do return
	a:=domain.Task_ID(first["resource_id"].(json.String))
	task,_,_:=iface.taskchain_get_task(&g.repos.taskchains,a)
	testing.expect(t,task.requires_user_approval && tv2.brief_lists_user(task.brief_json) && len(tv2.brief_reviewer_agents(task.brief_json,context.temp_allocator))==0)

	update :: proc(g:^App_Graph,service:^mcp.Control_Service,id:domain.Task_ID,request:string)->json.Object {
		task,_,_:=iface.taskchain_get_task(&g.repos.taskchains,id)
		revision,_:=mcp.control_task_revision(service,task)
		return json.Object{"chain_id"=json.String(task.chain_id),"task_id"=json.String(id),"request_id"=json.String(request),"expected_revision"=json.String(revision)}
	}
	edit:=update(g,&service,a,"reason_agent_only");edit["reviewers"]=json.Array{json.String("agt_reason_reviewer")}
	if mcp_task_test_output(t,mcp_task_test_call(h,headers,"tasks.update",edit))==nil do return
	task,_,_=iface.taskchain_get_task(&g.repos.taskchains,a)
	testing.expect(t,!task.requires_user_approval && !tv2.brief_lists_user(task.brief_json),"removing user turns approval off")
	edit=update(g,&service,a,"reason_both");edit["reviewers"]=json.Array{json.String("agt_reason_reviewer"),json.String("user")}
	if mcp_task_test_output(t,mcp_task_test_call(h,headers,"tasks.update",edit))==nil do return
	task,_,_=iface.taskchain_get_task(&g.repos.taskchains,a)
	testing.expect(t,task.requires_user_approval && tv2.brief_lists_user(task.brief_json) && len(tv2.brief_reviewer_agents(task.brief_json,context.temp_allocator))==1)
	// No other non-agent id, and no other owner's agent.
	stored:=task.brief_json
	for bad in ([]string{"User","users",view.owner,"inst_placement_b","agt_reason_foreign","agt_missing"}) {
		refused:=update(g,&service,a,"reason_bad_reviewer");refused["reviewers"]=json.Array{json.String("user"),json.String(bad)}
		mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.update",refused),"not_found: check reviewers with agents.list")
		create["request_id"]=json.String("reason_bad_create");create["reviewers"]=refused["reviewers"]
		mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.create",create),"not_found: check reviewers with agents.list")
	}
	task,_,_=iface.taskchain_get_task(&g.repos.taskchains,a)
	testing.expect_value(t,task.brief_json,stored)

	// Draft task, draft chain.
	mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.comment",json.Object{"chain_id"=json.String(chain_id),"task_id"=json.String(a),"request_id"=json.String("reason_comment"),"body"=json.String(MCP_REASON_SECRET)}),"conflict: task_draft")
	publish:=update(g,&service,a,"reason_publish");publish["action"]=json.String("publish")
	mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.control",publish),"conflict: chain_draft")

	// Cycles, direct and to itself. Nothing of the refused edit is kept.
	delete_key(&create,"reviewers");create["request_id"]=json.String("reason_dependent");create["depends_on"]=json.Array{json.String(a)}
	second:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"tasks.create",create));if second==nil do return
	b:=domain.Task_ID(second["resource_id"].(json.String))
	for target in ([]domain.Task_ID{b,a}) {
		cycle:=update(g,&service,a,"reason_cycle");cycle["title"]=json.String(MCP_REASON_SECRET);cycle["depends_on"]=json.Array{json.String(target)}
		mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.update",cycle),"conflict: dependency_cycle")
	}
	unchanged,_,_:=iface.taskchain_get_task(&g.repos.taskchains,a)
	testing.expect_value(t,unchanged.title,task.title)
	edges,_:=tc.list_chain_dependencies(&g.taskchains,mcp.control_auth(view.owner),chain_id)
	testing.expect(t,len(edges)==1 && edges[0].task_id==b)

	// A leased task names the arguments that cannot change, as this tool's fields.
	held:=update(g,&service,leased,"reason_leased")
	held["title"]=json.String(MCP_REASON_SECRET);held["reviewers"]=json.Array{json.String("agt_reason_reviewer")}
	mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.update",held),"conflict: task_leased (title, reviewers)")
	held=update(g,&service,leased,"reason_leased_text")
	held["description"]=json.String(MCP_REASON_SECRET);held["bridge_id"]=json.String("brg_placement_a")
	mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.update",held),"conflict: task_leased (description, bridge_id)")
	for step in ([]struct {action,code:string}{{"answer","conflict: task_not_blocked"},{"reopen","conflict: task_not_terminal"}}) {
		control:=update(g,&service,leased,"reason_control");control["action"]=json.String(step.action);control["reason"]=json.String(MCP_REASON_SECRET)
		mcp_reason_expect(t,mcp_task_test_call(h,headers,"tasks.control",control),step.code)
	}
	// A cap the chain rules refuse is an argument error, not a bare refusal.
	draft,_,_=iface.taskchain_get_chain(&g.repos.taskchains,chain_id)
	configuration,_,_=mcp.control_configuration(&service,draft)
	mcp_reason_expect(t,mcp_task_test_call(h,headers,"chains.configure",json.Object{"chain_id"=json.String(chain_id),"request_id"=json.String("reason_caps"),"expected_revision"=json.String(configuration),"action"=json.String("caps"),"max_parallel"=json.Integer(1)}),"invalid_arguments: max_parallel or review_reserve is invalid")
}

// Native text and unlisted codes never reach a caller.
@(test)
test_mcp_task_error_forwards_fixed_codes_only :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	for step in ([]struct {err:domain.Domain_Error,code:string}{
		{domain.domain_error(.Conflict,"task is leased: cannot change Private title",`{"code":"task_leased","fields":["brief.Private key","title","brief.assignee"]}`),"conflict: task_leased (title, assignee_agent_id)"},
		{domain.domain_error(.Conflict,"m",`{"code":"task_leased","fields":["brief.Private key"]}`),"conflict: task_leased"},
		{domain.domain_error(.Conflict,"unresolved work items: Private title",`{"code":"private_code","items":["Private title"]}`),"conflict"},
		{domain.domain_error(.Conflict,"Private title"),"conflict"},
		{domain.domain_error(.Conflict,"Private title",`{"code":"output_already_consumed","consumers":[{"id":"task_private"}]}`),"conflict: output_already_consumed"},
		{domain.domain_error(.Conflict,"m",`{"code":"work_changed"}`),"work_changed"},
		{domain.domain_error(.Validation_Failed,"m",`{"code":"dependency_cycle"}`),"conflict: dependency_cycle"},
		{domain.domain_error(.Validation_Failed,"m",`{"code":"brief_incomplete","tasks":[{"task_id":"task_private","missing":["goal"]}]}`),"brief_incomplete"},
		{domain.domain_error(.Validation_Failed,"Private title"),"invalid_arguments"},
		{domain.domain_error(.Forbidden,"m",`{"code":"workflow_task_managed"}`),"not_found"},
	}) {
		code:=mcp_task_error(step.err)
		testing.expect_value(t,code,step.code)
		testing.expect(t,!strings.contains(code,"rivate"))
	}
}
