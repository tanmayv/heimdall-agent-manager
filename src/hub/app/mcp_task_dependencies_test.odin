#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"

MCP_DEPS_CHAIN :: "chain_dependencies"

MCP_Deps :: struct {
	t:^testing.T,
	g:^App_Graph,
	h:^http.MCP_Control_Handlers,
	headers:[]contracts.HTTP_Header,
	calls:int,
}
mcp_deps_request :: proc(d:^MCP_Deps)->json.String {d.calls+=1;return json.String(fmt.tprintf("deps_%d",d.calls))}
mcp_deps_ids :: proc(value:json.Value)->[]string {
	items,_:=value.(json.Array)
	out:=make([dynamic]string,context.temp_allocator)
	for item in items do append(&out,string(item.(json.String) or_else ""))
	slice.sort(out[:])
	return out[:]
}
// The same task read through tasks.get and tasks.list, which must agree.
mcp_deps_expect :: proc(d:^MCP_Deps,id:domain.Task_ID,want:[]string,loc:=#caller_location)->(revision:string) {
	get:=mcp_task_test_output(d.t,mcp_task_test_call(d.h,d.headers,"tasks.get",json.Object{"chain_id"=json.String(MCP_DEPS_CHAIN),"task_id"=json.String(id)}));if get==nil do return
	list:=mcp_task_test_output(d.t,mcp_task_test_call(d.h,d.headers,"tasks.list",json.Object{"chain_id"=json.String(MCP_DEPS_CHAIN)}));if list==nil do return
	sorted:=slice.clone(want,context.temp_allocator);slice.sort(sorted)
	listed:=false
	for output in ([]json.Object{get,list}) {
		rows,_:=output["tasks"].(json.Array)
		for item in rows {
			row,_:=item.(json.Object)
			if string(row["task_id"].(json.String) or_else "")!=string(id) do continue
			found:=string(row["revision"].(json.String) or_else "")
			got:=mcp_deps_ids(row["depends_on"])
			testing.expectf(d.t,slice.equal(got,sorted),"depends_on of %s: want %v, got %v",id,sorted,got,loc=loc)
			if revision!="" {listed=true;testing.expect_value(d.t,found,revision,loc=loc)}
			revision=found
		}
	}
	testing.expect(d.t,revision!="" && listed,"the task is in tasks.get and tasks.list",loc=loc)
	return
}
mcp_deps_update :: proc(d:^MCP_Deps,id:domain.Task_ID,revision:string,key:string,value:json.Value)->http.Response {
	return mcp_task_test_call(d.h,d.headers,"tasks.update",json.Object{"chain_id"=json.String(MCP_DEPS_CHAIN),"task_id"=json.String(id),"request_id"=mcp_deps_request(d),"expected_revision"=json.String(revision),key=value})
}
mcp_deps_refs :: proc(ids:..domain.Task_ID)->json.Array {
	out:=make(json.Array,0,len(ids),context.temp_allocator)
	for id in ids do append(&out,json.String(id))
	return out
}
// Every stored edge, removed ones included: an edit that was refused leaves no trace.
mcp_deps_stored :: proc(d:^MCP_Deps,owner:domain.User_ID)->string {
	edges,err:=iface.taskchain_list_work_dependencies(&d.g.repos.taskchains,MCP_DEPS_CHAIN,owner)
	testing.expect(d.t,err.code==.None)
	return fmt.tprintf("%v",edges)
}

// Runs inside mcp_task_test_placement, on its agent and online bridge.
mcp_task_test_dependencies :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,model:string) {
	now:=mcp_task_test_now(nil);owner:=domain.User_ID(view.owner)
	principal:=mcp.control_auth(view.owner)
	service:=mcp.Control_Service{chains=&g.taskchains}
	d:=MCP_Deps{t=t,g=g,h=h,headers=headers}
	_,chain_ok,_:=iface.taskchain_save_chain(&g.repos.taskchains,{chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,title="Synthetic",kind="mixed_work",status=.Active,created_at=now,updated_at=now})
	if !testing.expect(t,chain_ok) do return
	draft,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,MCP_DEPS_CHAIN)
	configuration,_,_:=mcp.control_configuration(&service,draft)
	if mcp_task_test_output(t,mcp_task_test_call(h,headers,"chains.configure",json.Object{"chain_id"=json.String(MCP_DEPS_CHAIN),"request_id"=mcp_deps_request(&d),"expected_revision"=json.String(configuration),"action"=json.String("fleet"),"agent_id"=json.String("agt_placement"),"bridge_id"=json.String("brg_placement_b"),"provider"=json.String("codex"),"model"=json.String(model)}))==nil do return
	ids:[4]domain.Task_ID
	for i in 0..<4 {
		create:=json.Object{"chain_id"=json.String(MCP_DEPS_CHAIN),"request_id"=mcp_deps_request(&d),"title"=json.String("Synthetic"),"goal"=json.String("Synthetic"),"acceptance"=json.Array{json.String("Synthetic")},"assignee_agent_id"=json.String("agt_placement"),"bridge_id"=json.String("brg_placement_b")}
		if i==3 do create["depends_on"]=mcp_deps_refs(ids[0],ids[1])
		made:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"tasks.create",create));if made==nil do return
		ids[i]=domain.Task_ID(made["resource_id"].(json.String))
	}
	a,b,c,task:=ids[0],ids[1],ids[2],ids[3]

	// Set on create, replaced, and cleared through MCP.
	other:=mcp_deps_expect(&d,a,{})
	revision:=mcp_deps_expect(&d,task,{string(a),string(b)})
	if mcp_task_test_output(t,mcp_deps_update(&d,task,revision,"depends_on",mcp_deps_refs(c,b)))==nil do return
	revision=mcp_deps_expect(&d,task,{string(b),string(c)})
	if mcp_task_test_output(t,mcp_deps_update(&d,task,revision,"depends_on",json.Array{}))==nil do return
	revision=mcp_deps_expect(&d,task,{})
	if mcp_task_test_output(t,mcp_deps_update(&d,task,revision,"depends_on",mcp_deps_refs(a)))==nil do return
	revision=mcp_deps_expect(&d,task,{string(a)})

	// A native edit changes nothing on the task row, so only the edges can move
	// the revision. Each stale update, of any field, is refused and keeps the edges.
	native_row,_,_:=iface.taskchain_get_task(&g.repos.taskchains,task)
	stale :: proc(d:^MCP_Deps,owner:domain.User_ID,task:domain.Task_ID,old:string,refs:json.Array,loc:=#caller_location) {
		stored:=mcp_deps_stored(d,owner)
		mcp_reason_expect(d.t,mcp_deps_update(d,task,old,"depends_on",refs),"revision_conflict: read tasks.get again and review what changed, then send its revision as expected_revision",loc=loc)
		mcp_reason_expect(d.t,mcp_deps_update(d,task,old,"depends_on",json.Array{}),"revision_conflict: read tasks.get again and review what changed, then send its revision as expected_revision",loc=loc)
		mcp_reason_expect(d.t,mcp_deps_update(d,task,old,"title",json.String("Synthetic stale")),"revision_conflict: read tasks.get again and review what changed, then send its revision as expected_revision",loc=loc)
		testing.expect_value(d.t,mcp_deps_stored(d,owner),stored,loc=loc)
	}
	edge :: proc(d:^MCP_Deps,principal:contracts.Auth_Context,task,on:domain.Task_ID,add:bool,loc:=#caller_location) {
		ok:bool
		if add {_,ok,_=tc.add_task_dependency(&d.g.taskchains,principal,task,on)} else {ok,_=tc.remove_task_dependency(&d.g.taskchains,principal,task,on)}
		testing.expect(d.t,ok,loc=loc)
	}
	edge(&d,principal,task,b,true)
	added:=mcp_deps_expect(&d,task,{string(a),string(b)})
	testing.expect(t,added!=revision,"a native add changes the revision")
	stale(&d,owner,task,revision,mcp_deps_refs(c))
	edge(&d,principal,task,b,false)
	removed:=mcp_deps_expect(&d,task,{string(a)})
	testing.expect(t,removed!=added,"a native remove changes the revision")
	stale(&d,owner,task,added,mcp_deps_refs(c))
	// Removed and added again: the same ids, yet another edge.
	edge(&d,principal,task,a,false);edge(&d,principal,task,a,true)
	readded:=mcp_deps_expect(&d,task,{string(a)})
	testing.expect(t,readded!=removed,"a replaced edge changes the revision")
	stale(&d,owner,task,removed,mcp_deps_refs(c))

	// A workflow run is not a task id, but the task still waits for it.
	run:=mcp_deps_run(&d,owner,"run_dependency",domain.WORKFLOW_EXECUTION_PENDING);if run.id=="" do return
	_,waits,_:=tv2.work_dependency_add(&g.task_engine,owner,tv2.Actor{kind=tv2.ACTOR_USER,id=view.owner},MCP_DEPS_CHAIN,tv2.task_item_ref(task),run,reconcile=false)
	testing.expect(t,waits)
	with_run:=mcp_deps_expect(&d,task,{string(a)})
	testing.expect(t,with_run!=readded,"a workflow run prerequisite changes the revision")
	stale(&d,owner,task,readded,mcp_deps_refs(c))
	// The refused and the native edits never reached another task.
	testing.expect_value(t,mcp_deps_expect(&d,a,{}),other)
	row,_,_:=iface.taskchain_get_task(&g.repos.taskchains,task)
	testing.expect_value(t,row.title,native_row.title)
	if mcp_task_test_output(t,mcp_deps_update(&d,task,with_run,"depends_on",mcp_deps_refs(b,a)))==nil do return
	mcp_deps_expect(&d,task,{string(a),string(b)})

	// Workflow stages keep their edges in the legacy table.
	stage_run:=mcp_deps_run(&d,owner,"run_stages",domain.WORKFLOW_EXECUTION_RUNNING);if stage_run.id=="" do return
	for key in ([]string{"first","second"}) {
		_,saved,err:=iface.taskchain_save_task(&g.repos.taskchains,{task_id=domain.Task_ID(fmt.tprintf("task_stage_%s",key)),chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,title="Synthetic",state=.Backlog,kind=.Task,stage_key=key,workflow_run_id="run_stages",workflow_execution_no=1,brief_json="{}",created_at=now,updated_at=now})
		testing.expect(t,saved,err.message)
	}
	before:=mcp_deps_expect(&d,"task_stage_second",{})
	_,legacy,lerr:=iface.taskchain_save_dependency(&g.repos.taskchains,{task_id="task_stage_second",depends_on_task_id="task_stage_first",chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,created_at=now})
	testing.expect(t,legacy,lerr.message)
	after:=mcp_deps_expect(&d,"task_stage_second",{"task_stage_first"})
	testing.expect(t,after!=before,"a stage edge changes the revision")
	// The schema keeps one pair out of both tables; a read still lists it once.
	testing.expect(t,sqlite.exec(&g.db,"DROP TRIGGER task_dependencies_internal_only;"))
	_,legacy,lerr=iface.taskchain_save_dependency(&g.repos.taskchains,{task_id=task,depends_on_task_id=a,chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,created_at=now})
	testing.expect(t,legacy,lerr.message)
	mcp_deps_expect(&d,task,{string(a),string(b)})
}

mcp_deps_run :: proc(d:^MCP_Deps,owner:domain.User_ID,id,state:string)->domain.Work_Item_Ref {
	now:=mcp_task_test_now(nil)
	// The run and its execution reference each other, so both go in one commit.
	u,begun,_:=tv2.begin_uow(&d.g.task_engine)
	if !testing.expect(d.t,begun) do return {}
	_,run,rerr:=iface.taskchain_insert_workflow_run(&d.g.repos.taskchains,{run_id=domain.Workflow_Run_ID(id),chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,title="Synthetic",definition_ref="audit@1",spec_json=`{"schema":"workflow.v1","name":"audit","stages":[{"key":"review","kind":"gate","approver":"user"}]}`,inputs_json="{}",current_execution_no=1,request_id=id,request_hash="hash",created_by_kind="user",created_by_id=string(owner),created_at=now,updated_at=now,revision=1})
	execution:=domain.Workflow_Run_Execution{run_id=domain.Workflow_Run_ID(id),execution_no=1,chain_id=MCP_DEPS_CHAIN,owner_user_id=owner,state=domain.WORKFLOW_EXECUTION_PENDING,resolved_inputs_json="{}",output_manifest_json="{}",revision=1}
	_,made,eerr:=iface.taskchain_insert_workflow_execution(&d.g.repos.taskchains,execution)
	_,cerr:=tv2.end_uow(&d.g.task_engine,&u,run && made)
	if !testing.expectf(d.t,run && made && cerr.code==.None,"run: %s / %s / %s",rerr.message,eerr.message,cerr.message) do return {}
	if state!=domain.WORKFLOW_EXECUTION_PENDING {
		execution.state=state;execution.started_at=now;execution.revision=2
		_,moved,merr:=iface.taskchain_update_workflow_execution(&d.g.repos.taskchains,execution)
		if !testing.expect(d.t,moved,merr.message) do return {}
	}
	return {kind=domain.WORK_ITEM_WORKFLOW_RUN,id=id}
}
