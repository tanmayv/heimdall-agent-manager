#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "base:runtime"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import content "odin_test:hub/service/content"
import project "odin_test:hub/service/project"
import http "odin_test:hub/transport/http"

mcp_contract_text :: proc(response:http.Response)->string {
	outer:struct {result:struct {content:[]struct {text:string}}}
	_=json.unmarshal_string(response.body,&outer,.JSON,context.temp_allocator)
	return outer.result.content[0].text if len(outer.result.content)==1 else ""
}
// A repeated create answers the first result as it was plus replayed: true. The
// first call carries no flag at all.
mcp_contract_replayed :: proc(t:^testing.T,first,retry:http.Response,loc:=#caller_location) {
	was,now:=mcp_contract_text(first),mcp_contract_text(retry)
	if !testing.expectf(t,strings.has_suffix(was,"}") && !strings.contains(was,"replayed"),"first: %s",was,loc=loc) do return
	testing.expect_value(t,now,strings.concatenate({was[:len(was)-1],`,"replayed":true}`},context.temp_allocator),loc=loc)
}
// The flag is added on the way out, so the stored receipt stays the first result.
mcp_contract_stored :: proc(t:^testing.T,g:^App_Graph,view:mcp.Access_View,tool,request_id:string,first:http.Response,loc:=#caller_location) {
	stored,found:=sqlite.mcp_receipt_result(&g.db,view.owner,view.grant,tool,request_id)
	testing.expect(t,found,loc=loc)
	testing.expect_value(t,stored,mcp_contract_text(first),loc=loc)
}

// Runs inside mcp_resource_test.
mcp_contract_resources :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,memory:json.Object) {
	issue:=json.Object{"request_id"=json.String("contract_issue"),"title"=json.String("Private contract issue")}
	for call in ([]struct {tool:string,args:json.Object}{{"memories.create",memory},{"issues.create",issue}}) {
		first:=mcp_resource_heap_call(h,headers,call.tool,call.args)
		if call.tool=="memories.create" {
			// The caller already sent this one: both answers are repeats.
			again:=mcp_resource_heap_call(h,headers,call.tool,call.args)
			testing.expect(t,first.body==again.body && strings.has_suffix(mcp_contract_text(first),`,"replayed":true}`))
			continue
		}
		mcp_contract_replayed(t,first,mcp_resource_heap_call(h,headers,call.tool,call.args))
		mcp_contract_stored(t,g,view,call.tool,"contract_issue",first)
	}
	// Slugs: the last default_path segment, made unique as native create does. A
	// repeat keeps the first one, and an explicit slug is stored as sent.
	for step in ([]struct {request,path,slug,want:string}{
		{"slug_path","/home/synthetic/My Cool_App/","","my-cool-app"},
		{"slug_taken","/elsewhere/my-cool-app","","my-cool-app-2"},
		{"slug_windows",`C:\Users\synthetic\Heimdall.Hub`,"","heimdall-hub"},
		{"slug_none","/","","project"},
		{"slug_explicit","/home/synthetic/ignored","Kept_As Sent","Kept_As Sent"},
	}) {
		args:=json.Object{"request_id"=json.String(step.request),"name"=json.String("Private slug name"),"default_path"=json.String(step.path)}
		if step.slug!="" do args["slug"]=json.String(step.slug)
		first:=mcp_resource_heap_call(h,headers,"projects.create",args)
		result:=mcp_task_test_output(t,first);if result==nil do return
		id:=domain.Project_ID(result["resource_id"].(json.String))
		mcp_contract_replayed(t,first,mcp_resource_heap_call(h,headers,"projects.create",args))
		mcp_contract_stored(t,g,view,"projects.create",step.request,first)
		row,_,_:=iface.project_get(&g.repos.projects,id)
		testing.expect_value(t,row.slug,step.want)
	}
	// A name that is not sealed is refused: native would copy it into the slug.
	context.allocator=runtime.heap_allocator()
	raw_call:=mcp.Resource_Command{tool="projects.create",args={default_path="/synthetic/unsealed"},sealed=json.Object{"name"=json.String("Plain name")}}
	defer delete(raw_call.sealed)
	_,_,code:=mcp_resource_project(g,view,raw_call)
	testing.expect_value(t,code,"request_failed")
}

// Runs inside mcp_resource_test: a missing record and one of another owner answer
// the same fixed text, which names the argument and holds nothing that was sent.
mcp_contract_errors :: proc(t:^testing.T,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,pid:json.String) {
	revision:=json.String(strings.repeat("0",64,context.temp_allocator))
	for step in ([]struct {tool,key,missing,other,want:string,args:json.Object}{
		{"projects.get","project_id","proj_missing","proj_resource_foreign","not_found: check project_id with projects.list",json.Object{}},
		{"issues.create","target_id","proj_missing","proj_resource_foreign","not_found: check target_id with projects.list",json.Object{"request_id"=json.String("contract_target"),"title"=json.String("x"),"scope_type"=json.String("project")}},
		{"issues.create","target_id","brg_missing","brg_placement_foreign","not_found: check target_id with bridges.list",json.Object{"request_id"=json.String("contract_target"),"title"=json.String("x"),"scope_type"=json.String("bridge_id")}},
		{"issues.create","chain_id","chain_missing","chain_absent","not_found: check chain_id with chains.list",json.Object{"request_id"=json.String("contract_chain"),"title"=json.String("x")}},
		{"memories.get","memory_id","mem_missing","mem_absent","not_found: check memory_id with memories.list",json.Object{}},
		{"issues.get","issue_id","iss_missing","iss_absent","not_found: check issue_id with issues.list",json.Object{}},
		{"projects.update","project_id","proj_missing","proj_resource_foreign","not_found: check project_id with projects.list",json.Object{"request_id"=json.String("contract_update"),"expected_revision"=revision,"description"=json.String("x")}},
	}) {
		for id in ([]string{step.missing,step.other}) {
			args:=step.args;args[step.key]=json.String(id)
			mcp_reason_expect(t,mcp_resource_heap_call(h,headers,step.tool,args),step.want)
		}
	}
	stale:=json.Object{"project_id"=pid,"request_id"=json.String("contract_stale"),"expected_revision"=revision,"description"=json.String("x")}
	mcp_reason_expect(t,mcp_resource_heap_call(h,headers,"projects.update",stale),"revision_conflict: read projects.get again and review what changed, then send its revision as expected_revision")
}

MCP_Contract_Nudges :: struct {count:int}
mcp_contract_nudge_send :: proc(ctx:rawptr,cmd:project.Runtime_Command)->(bool,domain.Domain_Error) {
	if strings.contains(cmd.body_json,`"notify_title_nudge"`) do (^MCP_Contract_Nudges)(ctx).count+=1
	return true,{}
}
// Runs inside mcp_chain_create_test: real activity in the coordinator's conversation
// asks for no title. The control row, with the default source, does get asked, so
// the source is what decides.
mcp_contract_title_nudge :: proc(t:^testing.T,g:^App_Graph,chain:domain.Task_Chain,inst:domain.Agent_Instance) {
	testing.expect_value(t,chain.title_source,"user")
	nudges:MCP_Contract_Nudges
	service:=content.new_content_service(&g.repos.content,&g.repos.agents,&g.repos.bridges,&g.repos.projects,&g.repos.taskchains,&g.clock,&g.ids)
	service.bridge_command_sink={ctx=&nudges,send_runtime_command=mcp_contract_nudge_send}
	live:=inst;live.runtime_status="running"
	_,saved,_:=iface.agent_save_instance(&g.repos.agents,live)
	_,sent,_:=iface.content_save_message(&g.repos.content,{message_id="msg_contract_nudge",conversation_id=inst.conversation_id,owner_user_id=inst.owner_user_id,direction="user_to_agent",body="hi",message_type="text",created_at="2026-10-31T07:00:00Z"})
	if !testing.expect(t,saved && sent) do return
	content.record_activity_and_maybe_nudge(&service,inst.conversation_id,"2026-10-31T07:00:00Z")
	testing.expect_value(t,nudges.count,0)
	control,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,chain.chain_id)
	testing.expect_value(t,control.title_source,"user")
	control.title_source="default"
	_,_,_=iface.taskchain_save_chain(&g.repos.taskchains,control)
	content.record_activity_and_maybe_nudge(&service,inst.conversation_id,"2026-10-31T07:00:01Z")
	testing.expect_value(t,nudges.count,1)
	_,_,_=iface.agent_save_instance(&g.repos.agents,inst)
}
// Concurrent identical creates: one is the first call, the others repeat it.
mcp_contract_race :: proc(t:^testing.T,jobs:[]MCP_Resource_Race,loc:=#caller_location) {
	first:="";firsts:=0
	for &job in jobs {
		text:=string(job.result[:job.len])
		testing.expect(t,job.ok,loc=loc)
		if !strings.contains(text,`"replayed"`) {first=text;firsts+=1}
	}
	if !testing.expect_value(t,firsts,1,loc=loc) do return
	for &job in jobs {
		text:=string(job.result[:job.len])
		testing.expect(t,text==first || text==strings.concatenate({first[:len(first)-1],`,"replayed":true}`},context.temp_allocator),loc=loc)
	}
}
