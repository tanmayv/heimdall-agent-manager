package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import project "odin_test:hub/service/project"
import http "odin_test:hub/transport/http"

// An owner with one bridge under Fleet settings (brg_placement_b, codex) and one
// without (brg_placement_a, claude): each bridge keeps its own rule.
@(test)
test_mcp_fleet_staffing_managed_and_mixed_bridges :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_runtime_v2.json",string),true,fleet_staffing=true)
}

MCP_Fleet_Staffing :: struct {
	t:^testing.T,
	g:^App_Graph,
	h:^http.MCP_Control_Handlers,
	headers:[]contracts.HTTP_Header,
	view:mcp.Access_View,
}
MCP_FLEET_STAFFING_CHAIN :: "chain_staffing"

// chains.configure action fleet at the chain's current revision.
mcp_fleet_staffing_configure :: proc(s:^MCP_Fleet_Staffing,request_id,agent_id,bridge_id:string,provider:="",model:="",profile:="")->http.Response {
	service:=mcp.Control_Service{chains=&s.g.taskchains}
	chain,_,_:=iface.taskchain_get_chain(&s.g.repos.taskchains,MCP_FLEET_STAFFING_CHAIN)
	revision,_,_:=mcp.control_configuration(&service,chain)
	args:=make(json.Object,context.temp_allocator)
	args["chain_id"]=json.String(MCP_FLEET_STAFFING_CHAIN);args["request_id"]=json.String(request_id)
	args["expected_revision"]=json.String(revision);args["action"]=json.String("fleet")
	args["agent_id"]=json.String(agent_id);args["bridge_id"]=json.String(bridge_id)
	if provider!="" do args["provider"]=json.String(provider)
	if model!="" do args["model"]=json.String(model)
	if profile!="" do args["provider_profile"]=json.String(profile)
	return mcp_task_test_call(s.h,s.headers,"chains.configure",args)
}
mcp_fleet_staffing_create :: proc(s:^MCP_Fleet_Staffing,request_id,agent_id,bridge_id:string)->http.Response {
	args:=make(json.Object,context.temp_allocator)
	args["chain_id"]=json.String(MCP_FLEET_STAFFING_CHAIN);args["request_id"]=json.String(request_id)
	args["title"]=json.String("Synthetic");args["goal"]=json.String("Synthetic")
	criteria:=make(json.Array,0,1,context.temp_allocator);append(&criteria,json.String("Synthetic"));args["acceptance"]=criteria
	args["assignee_agent_id"]=json.String(agent_id);args["bridge_id"]=json.String(bridge_id)
	return mcp_task_test_call(s.h,s.headers,"tasks.create",args)
}
mcp_fleet_staffing_row :: proc(s:^MCP_Fleet_Staffing,agent_id:string)->(domain.Task_Chain_Fleet,bool) {
	rows,_:=iface.taskchain_list_fleets_by_chain(&s.g.repos.taskchains,MCP_FLEET_STAFFING_CHAIN,domain.User_ID(s.view.owner))
	for row in rows do if row.agent_id==agent_id do return row,true
	return {},false
}
mcp_fleet_staffing_models :: proc(row:domain.Task_Chain_Fleet)->map[string]domain.Fleet_Bridge_Model {
	entries:map[string]domain.Fleet_Bridge_Model
	if row.bridge_models_json!="" do _=json.unmarshal_string(row.bridge_models_json,&entries,.JSON,context.temp_allocator)
	return entries
}
mcp_fleet_staffing_refused :: proc(s:^MCP_Fleet_Staffing,response:http.Response,code:string,loc:=#caller_location) {
	outer:struct {result:struct {content:[]struct {text:string},isError:bool}}
	_=json.unmarshal_string(response.body,&outer,.JSON,context.temp_allocator)
	testing.expectf(s.t,outer.result.isError && len(outer.result.content)==1 && strings.contains(outer.result.content[0].text,code),"want %s: %s",code,response.body,loc=loc)
}

mcp_fleet_staffing_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View) {
	s:=MCP_Fleet_Staffing{t,g,h,headers,view}
	now:=mcp_task_test_now(nil);owner:=domain.User_ID(view.owner)
	g.agents.bridge_runtime_registry=&g.bridge_runtime_registry
	defer project.bridge_runtime_registry_destroy(&g.bridge_runtime_registry)
	for bridge in ([]string{"brg_placement_a","brg_placement_b"}) {
		_,_,live:=project.bridge_runtime_registry_accept_live(&g.bridge_runtime_registry,bridge,false,"",view.owner)
		testing.expect(t,live)
	}
	for agent_id in ([]string{"agt_staff","agt_legacy","agt_unstaffed"}) {
		_,ok,_:=iface.agent_save(&g.repos.agents,{agent_id=agent_id,owner_user_id=owner,name=agent_id,slug=agent_id,template_id=domain.TEMPLATE_EMPTY_ID,state=.Active,created_at=now,updated_at=now})
		testing.expect(t,ok)
	}
	_,saved,_:=iface.taskchain_save_chain(&g.repos.taskchains,{chain_id=MCP_FLEET_STAFFING_CHAIN,owner_user_id=owner,title="Synthetic staffing",kind="mixed_work",status=.Active,created_at=now,updated_at=now})
	if !testing.expect(t,saved) do return
	codex_entry,_,_:=iface.provider_catalog_get(&g.provider_repo,"codex");defer domain.provider_catalog_entry_destroy(codex_entry)
	codex:=codex_entry.models[0].model_id
	claude_entry,_,_:=iface.provider_catalog_get(&g.provider_repo,"claude");defer domain.provider_catalog_entry_destroy(claude_entry)
	claude:[dynamic]string;claude.allocator=context.temp_allocator
	for candidate in claude_entry.models do if candidate.state=="active" do append(&claude,candidate.model_id)
	if !testing.expect(t,len(claude)>1) do return

	// Another owner's Fleet settings change nothing here: the row keeps its runtime.
	_,_,ferr:=iface.fleet_settings_save(&g.repos.bridges,"foreign_owner","brg_placement_foreign",{default_runtime={"codex","codex",codex, "", ""}})
	testing.expect(t,ferr.code==.None)
	if mcp_task_test_output(t,mcp_fleet_staffing_configure(&s,"unmanaged_owner","agt_legacy","brg_placement_a","claude",claude[0]))==nil do return
	legacy,_:=mcp_fleet_staffing_row(&s,"agt_legacy")
	testing.expect(t,legacy.provider=="claude" && legacy.model==claude[0] && legacy.bridge_id=="brg_placement_a")
	// A native row of the time before per-bridge selections, with a runtime on B
	// that its first Apply turns into audit data.
	legacy.bridge_models_json=`{"brg_placement_b":{"provider":"codex","model":"retired-synthetic-model"}}`
	_,uerr:=iface.taskchain_upsert_fleet(&g.repos.taskchains,legacy)
	testing.expect(t,uerr.code==.None)

	_,applied,serr:=iface.fleet_settings_save(&g.repos.bridges,owner,"brg_placement_b",{default_runtime={"codex","codex",codex, "", ""}})
	if !testing.expect(t,applied && serr.code==.None) do return

	// Managed: staffing only. Any runtime field is refused by name, without effect.
	first:=mcp_fleet_staffing_configure(&s,"managed_staff","agt_staff","brg_placement_b")
	if mcp_task_test_output(t,first)==nil do return
	row,found:=mcp_fleet_staffing_row(&s,"agt_staff")
	testing.expect(t,found && row.bridge_id=="brg_placement_b" && row.provider=="" && row.model=="" && row.provider_profile=="" && len(mcp_fleet_staffing_models(row))==0)
	for step in ([]struct {id,provider,model,profile:string}{{"both","codex",codex,""},{"model","",codex,""},{"provider","codex","",""},{"profile","","","codex"}}) {
		mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,step.id,"agt_staff","brg_placement_b",step.provider,step.model,step.profile),"fleet_runtime_managed")
		_,_,receipt,_:=sqlite.mcp_receipt_get(&g.db,view.owner,view.grant,"chains.configure",step.id)
		testing.expect(t,!receipt)
	}
	after,_:=mcp_fleet_staffing_row(&s,"agt_staff")
	testing.expect_value(t,after,row)
	created:=mcp_task_test_output(t,mcp_fleet_staffing_create(&s,"managed_task","agt_staff","brg_placement_b"))
	if created==nil do return
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_create(&s,"unstaffed_task","agt_unstaffed","brg_placement_b"),"placement_configuration_required")
	// Placement and eligibility checks still apply under shared policy.
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"offline","agt_staff","brg_placement_offline"),"bridge_offline")
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"foreign","agt_staff","brg_placement_foreign"),"not_found")
	support:=domain.Agent_Bridge_Support{agent_id="agt_staff",bridge_id="brg_placement_b",owner_user_id=owner,enabled=false,created_at=now,updated_at=now}
	_,_,_=iface.agent_save_support(&g.repos.agents,support)
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"disabled","agt_staff","brg_placement_b"),"provider_unavailable")
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_create(&s,"disabled_task","agt_staff","brg_placement_b"),"provider_unavailable")
	support.enabled=true
	_,_,_=iface.agent_save_support(&g.repos.agents,support)

	// Unmanaged bridge of the same owner: provider and model stay required and checked.
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_create(&s,"unmanaged_unset","agt_staff","brg_placement_a"),"placement_configuration_required")
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"unmanaged_none","agt_staff","brg_placement_a"),"placement_configuration_required")
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"unmanaged_half","agt_staff","brg_placement_a","claude"),"placement_configuration_required")
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_configure(&s,"unmanaged_bad","agt_staff","brg_placement_a","claude","unsupported-synthetic-model"),"provider_unavailable")
	if mcp_task_test_output(t,mcp_fleet_staffing_configure(&s,"unmanaged_staff","agt_staff","brg_placement_a","claude",claude[0]))==nil do return
	row,_=mcp_fleet_staffing_row(&s,"agt_staff")
	models:=mcp_fleet_staffing_models(row)
	testing.expect(t,row.bridge_id=="brg_placement_a" && row.provider=="" && row.model=="" && len(models)==1 && models["brg_placement_a"].model==claude[0])
	if mcp_task_test_output(t,mcp_fleet_staffing_create(&s,"unmanaged_task","agt_staff","brg_placement_a"))==nil do return
	if mcp_task_test_output(t,mcp_fleet_staffing_create(&s,"managed_again","agt_staff","brg_placement_b"))==nil do return

	// A legacy row moving to the managed bridge keeps the selection it leaves,
	// and its retired audit runtime on B neither launches nor blocks the write.
	if mcp_task_test_output(t,mcp_fleet_staffing_configure(&s,"legacy_to_managed","agt_legacy","brg_placement_b"))==nil do return
	row,_=mcp_fleet_staffing_row(&s,"agt_legacy");models=mcp_fleet_staffing_models(row)
	testing.expect(t,row.bridge_id=="brg_placement_b" && row.provider=="claude" && row.model==claude[0])
	testing.expect(t,models["brg_placement_a"].model==claude[0] && models["brg_placement_b"].model=="retired-synthetic-model")
	for bridge in ([]string{"brg_placement_a","brg_placement_b"}) do testing.expect_value(t,mcp_task_target(g,owner,MCP_FLEET_STAFFING_CHAIN,"agt_legacy",bridge),"")
	if mcp_task_test_output(t,mcp_fleet_staffing_configure(&s,"legacy_unmanaged_edit","agt_legacy","brg_placement_a","claude",claude[1]))==nil do return
	row,_=mcp_fleet_staffing_row(&s,"agt_legacy");models=mcp_fleet_staffing_models(row)
	testing.expect(t,row.model==claude[0] && models["brg_placement_a"].model==claude[1],"only the unmanaged bridge's selection changes")

	// Publish checks every stored draft target, on both bridges.
	service:=mcp.Control_Service{chains=&g.taskchains}
	chain,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,MCP_FLEET_STAFFING_CHAIN)
	revision,_,_:=mcp.control_configuration(&service,chain)
	publish:=make(json.Object,context.temp_allocator)
	publish["chain_id"]=json.String(MCP_FLEET_STAFFING_CHAIN);publish["request_id"]=json.String("staffing_publish");publish["expected_revision"]=json.String(revision);publish["action"]=json.String("publish")
	published:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"chains.configure",publish))
	if published==nil do return
	testing.expect(t,published["publish_state"].(json.String)=="published")
	// The dispatched instance launches the shared runtime, which no row names.
	instances,_:=iface.agent_list_instances_by_chain(&g.repos.agents,owner,MCP_FLEET_STAFFING_CHAIN)
	staffed:=0
	for inst in instances do if inst.agent_id=="agt_staff" && inst.bridge_id=="brg_placement_b" {
		staffed+=1
		testing.expect(t,inst.provider=="codex" && inst.model==codex)
	}
	testing.expect_value(t,staffed,1)

	// The shared policy's agent override, not the row, decides availability on B.
	_,changed,oerr:=iface.fleet_settings_save(&g.repos.bridges,owner,"brg_placement_b",{expected_revision=1,default_runtime={"codex","codex",codex, "", ""},overrides={{"agt_staff",{"codex","codex","retired-synthetic-model", "", ""}}}})
	if !testing.expectf(t,changed && oerr.code==.None,"override: %s",oerr.message) do return
	mcp_fleet_staffing_refused(&s,mcp_fleet_staffing_create(&s,"override_task","agt_staff","brg_placement_b"),"provider_unavailable")
	testing.expect_value(t,mcp_task_target(g,owner,MCP_FLEET_STAFFING_CHAIN,"agt_legacy","brg_placement_b"),"")
}
