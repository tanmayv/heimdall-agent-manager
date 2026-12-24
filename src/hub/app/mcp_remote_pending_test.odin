#+feature dynamic-literals
package app

// C4.2a (plan docs/plans/c4-placement-increments.md rev 3 §3.3): the MCP tools
// chains.create and instances.create on the user's sleeping remote bridge: the
// remote bridge is started (one kick) and the tool returns the instance with
// pending_start "remote_start" instead of a launch.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import mcp "odin_test:hub/service/mcp"
import agent "odin_test:hub/service/agent"
import provider "odin_test:hub/service/provider"
import project "odin_test:hub/service/project"
import rb "odin_test:hub/service/remote_bridge"
import http "odin_test:hub/transport/http"
import httpc "odin_test:lib/httpc"

@(test)
test_mcp_instances_create_and_chains_create_handle_a_pending_remote_start :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_runtime_v2.json",string),true,remote_pending=true)
}

@(private="file")
Remote_Pending_Kicks :: struct {jobs:[dynamic]^rb.Start_Job}

@(private="file")
remote_pending_spawn :: proc(ctx:rawptr,job:^rb.Start_Job) {k:=(^Remote_Pending_Kicks)(ctx);append(&k.jobs,job)}

@(private="file")
remote_pending_worker :: proc(ctx:rawptr,req:httpc.Request)->(int,string,bool,httpc.Error) {
	return 200,`{"state":"running","start_id":"s1","boot_verifier":"v1"}`,true,.None
}

mcp_remote_pending_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View) {
	g.agents.clock=&g.clock;g.agents.ids=&g.ids;g.agents.taskchains=&g.repos.taskchains
	g.repos.content=sqlite.new_content_repository(&g.sqlite_content,&g.db);g.agents.content=&g.repos.content
	g.repos.projects=sqlite.new_project_repository(&g.sqlite_projects,&g.db);g.agents.projects=&g.repos.projects
	g.providers=provider.new_provider_service(&g.provider_repo)
	g.agents.bridge_runtime_registry=&g.bridge_runtime_registry
	defer project.bridge_runtime_registry_destroy(&g.bridge_runtime_registry)
	sink:=MCP_Runtime_Test_Sink{g=g,view=view}
	defer mcp_runtime_test_sink_destroy(&sink)
	g.agents.bridge_command_sink={ctx=&sink,send_runtime_command=mcp_runtime_test_send,send_runtime_command_wait=mcp_runtime_test_send_wait,validate_project_path=mcp_runtime_test_validate}
	// The user's remote bridge sleeps: brg_placement_offline becomes it.
	g.remote_bridge_repo=sqlite.new_remote_bridge_repository(&g.sqlite_remote_bridge,&g.db)
	g.remote_bridges=rb.new_service(&g.remote_bridge_repo,&g.clock)
	kicks:=Remote_Pending_Kicks{jobs=make([dynamic]^rb.Start_Job,0,4,runtime.heap_allocator())}
	rb.with_start_spawn(&g.remote_bridges,remote_pending_spawn,&kicks)
	g.remote_worker=rb.new_worker_client("https://rb.example.test","hubkey-0123456789abcdef0123456789abcdef")
	g.remote_worker.send=remote_pending_worker
	g.agents.remote_bridges=&g.remote_bridges;g.agents.remote_worker=&g.remote_worker
	testing.expect(t,sqlite.exec(&g.db,"UPDATE bridges SET kind = 'remote' WHERE bridge_id = 'brg_placement_offline';"))
	testing.expect(t,sqlite.exec(&g.db,fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('%s', 'brg_placement_offline', 'sleeping', 't', 't', 't');",view.owner)))
	// A remote bridge runs Claude only (C6.1 remote_claude_only), so the launches here use claude.
	pnow:=platform.clock_now(&g.clock)
	cst,_:=iface.bridge_provider_status_upsert(&g.provider_repo,{bridge_id="brg_placement_offline",provider="claude",state="present",checked_at=pnow})
	cse,_:=iface.bridge_provider_setting_upsert(&g.provider_repo,{bridge_id="brg_placement_offline",provider="claude",enabled=true,updated_at=pnow})
	testing.expect(t,cst && cse)
	entry,_,_:=iface.provider_catalog_get(&g.provider_repo,"claude");model:string
	for candidate in entry.models do if candidate.state=="active" {model=candidate.model_id;break}
	// chains.create names the sleeping remote bridge: the chain and its coordinator
	// exist, the bridge is started once, and the coordinator waits (pending_start).
	args:=json.Object{"title"=json.String("Remote coordinator"),"description"=json.String("Waits for the cloud bridge"),"coordinator_agent_id"=json.String("agt_placement"),"bridge_id"=json.String("brg_placement_offline"),"provider"=json.String("claude"),"provider_profile"=json.String("claude"),"model"=json.String(model)}
	result:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"chains.create",args));if result==nil do return
	pending,_:=result["pending_start"].(json.String)
	testing.expectf(t,pending=="remote_start","chains.create pending_start: %v",result)
	coordinator:=string(result["coordinator_agent_instance_id"].(json.String))
	reason,_:=iface.agent_pending_start_get(&g.repos.agents,coordinator)
	testing.expect_value(t,reason,"remote_start")
	testing.expect_value(t,len(kicks.jobs),1)
	testing.expect_value(t,len(sink.commands),0)
	// instances.create on the same bridge: pending too, no second kick (it is starting).
	definition:=mcp_task_test_output(t,mcp_runtime_heap_call(h,headers,"agents.create",json.Object{"request_id"=json.String("remote_pending_definition"),"name"=json.String("Remote worker"),"permission_mode"=json.String("ask")}));if definition==nil do return
	create:=json.Object{"agent_id"=definition["agent_id"],"chain_id"=json.String("chain_placement"),"bridge_id"=json.String("brg_placement_offline"),"project_id"=json.String(""),"provider"=json.String("claude"),"provider_profile"=json.String("claude"),"model"=json.String(model),"request_id"=json.String("remote_pending_create"),"expected_revision"=definition["revision"]}
	created:=mcp_task_test_output(t,mcp_runtime_heap_call(h,headers,"instances.create",create));if created==nil do return
	cp,_:=created["pending_start"].(json.String)
	status,_:=created["status"].(json.String)
	testing.expectf(t,cp=="remote_start" && status=="pending","instances.create: %v",created)
	id:=string(created["agent_instance_id"].(json.String))
	reason,_=iface.agent_pending_start_get(&g.repos.agents,id)
	testing.expect_value(t,reason,"remote_start")
	testing.expect_value(t,len(kicks.jobs),1)
	testing.expect_value(t,len(sink.commands),0)
	// The operation poll keeps reporting the pending start (no confirmation timeout).
	polled:=mcp_runtime_test_poll(t,h,headers,"instances.create","remote_pending_create")
	pp,_:=polled["pending_start"].(json.String)
	testing.expectf(t,pp=="remote_start","poll: %v",polled)
	// instances.start of a stopped instance on the sleeping bridge: pending as well.
	stopped,made,merr:=agent.create_instance_stopped(&g.agents,mcp.delegated_auth(view.owner,view.grant),{agent_id=string(definition["agent_id"].(json.String)),bridge_id="brg_placement_offline",chain_id="chain_placement",provider="claude",provider_profile="claude",model=model})
	if !testing.expectf(t,made,"stopped instance: %s",merr.message) do return
	start:=json.Object{"agent_instance_id"=json.String(stopped.agent_instance_id),"request_id"=json.String("remote_pending_start"),"expected_revision"=mcp_runtime_test_revision(g,stopped.agent_instance_id)}
	started:=mcp_task_test_output(t,mcp_runtime_heap_call(h,headers,"instances.start",start));if started==nil do return
	sp,_:=started["pending_start"].(json.String)
	testing.expectf(t,sp=="remote_start","instances.start: %v",started)
	reason,_=iface.agent_pending_start_get(&g.repos.agents,stopped.agent_instance_id)
	testing.expect_value(t,reason,"remote_start")
	testing.expect_value(t,len(sink.commands),0)
	// The bridge starts, connects and reports its catalogue: the pending starts launch.
	for j in kicks.jobs do rb.run_start_job(j)
	clear(&kicks.jobs)
	b,_,_:=iface.bridge_get_bridge(&g.repos.bridges,"brg_placement_offline");b.status=.Online;_,_,_=iface.bridge_save_bridge(&g.repos.bridges,b)
	_,gen,live:=project.bridge_runtime_registry_accept_live(&g.bridge_runtime_registry,"brg_placement_offline",false,"",view.owner)
	testing.expect(t,live)
	cur,_,_:=iface.remote_bridge_get(&g.remote_bridge_repo,domain.User_ID(view.owner))
	_,terr:=rb.transition(&g.remote_bridges,rb.Transition_Request{owner=domain.User_ID(view.owner),to=.Connected,reason="hello",actor_kind=.Bridge,expected_version=cur.state_version})
	testing.expect_value(t,terr.code,domain.Error_Code.None)
	testing.expect(t,project.bridge_runtime_registry_mark_catalogue_seen(&g.bridge_runtime_registry,"brg_placement_offline",gen))
	testing.expect_value(t,agent.launch_pending_starts(&g.agents,"brg_placement_offline"),3)
	// Each launched process reports start-success; the operations complete (never
	// repair_required: the launched generation is the one they follow).
	for op in ([]struct {tool,key,id:string}{{"instances.create","remote_pending_create",id},{"instances.start","remote_pending_start",stopped.agent_instance_id}}) {
		i,_,_:=iface.agent_get_instance(&g.repos.agents,op.id)
		_,ready,rerr:=agent.mark_instance_start_success(&g.agents,{kind=.Instance_Token,user_id=view.owner,agent_instance_id=op.id},i.run_count)
		testing.expectf(t,ready,"%s ready: %s",op.tool,rerr.message)
		after:=mcp_runtime_test_poll(t,h,headers,op.tool,op.key)
		st,_:=after["status"].(json.String);ph,_:=after["phase"].(json.String)
		testing.expectf(t,st=="completed" && ph=="ready","%s after the launch: %v",op.tool,after)
	}
	delete(kicks.jobs)
}
