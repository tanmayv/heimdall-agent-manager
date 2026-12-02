#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import events "odin_test:hub/service/events"
import mcp "odin_test:hub/service/mcp"
import shell_session "odin_test:hub/service/shell_session"
import tv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"
import vault "odin_test:lib/vault"

@(test)
test_mcp_chain_update_hosted :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_messages_v2.json",string),false,chain_updates=true)
}
@(test)
test_mcp_chain_update_device :: proc(t:^testing.T) {
	mcp_task_test_fixture(t,#load("../../../tests/fixtures/mcp_messages_v2.json",string),false,message_device=true,chain_updates=true)
}

MCP_Chain_Update_Fixture :: struct {t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,owner:domain.User_ID}

mcp_chain_update_revision :: proc(f:^MCP_Chain_Update_Fixture,id:string)->string {
	chain,found,_:=iface.taskchain_get_chain(&f.g.repos.taskchains,domain.Task_Chain_ID(id))
	revision,ok:=mcp.control_configuration_revision(&mcp.Control_Service{chains=&f.g.taskchains},chain)
	testing.expect(f.t,found && ok)
	return revision
}
mcp_chain_update_args :: proc(f:^MCP_Chain_Update_Fixture,id,request,action:string)->json.Object {
	args:=json.Object{"chain_id"=json.String(id),"request_id"=json.String(request),"expected_revision"=json.String(mcp_chain_update_revision(f,id))}
	if action!="" do args["action"]=json.String(action)
	return args
}
mcp_chain_update_call :: proc(f:^MCP_Chain_Update_Fixture,args:json.Object)->http.Response {return mcp_task_test_call(f.h,f.headers,"chains.update",args)}
mcp_chain_update_chain :: proc(f:^MCP_Chain_Update_Fixture,id:string,publish:domain.Publish_State=.Published) {
	now:=mcp_task_test_now(nil)
	_,saved,_:=iface.taskchain_save_chain(&f.g.repos.taskchains,{chain_id=domain.Task_Chain_ID(id),owner_user_id=f.owner,title="Synthetic",description="Synthetic",kind="mixed_work",publish_state=publish,status=.Active,created_at=now,updated_at=now})
	testing.expect(f.t,saved)
}
// A chain with a server, a member on a bridge and (leased) one held task.
mcp_chain_update_live_chain :: proc(f:^MCP_Chain_Update_Fixture,id,state:string,leased:bool) {
	now:=mcp_task_test_now(nil)
	chain:=domain.Task_Chain_ID(id)
	mcp_chain_update_chain(f,id)
	task:=domain.Task_ID(strings.concatenate({"task_",id}))
	_,task_ok,_:=iface.taskchain_save_task(&f.g.repos.taskchains,{task_id=task,chain_id=chain,owner_user_id=f.owner,title="Synthetic",publish_state=.Published,state=.Done if state=="done" else .In_Progress,attempt_no=1,brief_json="{}",created_at=now,updated_at=now})
	payload:=strings.concatenate({`{"state":"`,state,`","published":true,"attempt_no":1}`})
	_,_,eerr:=iface.taskchain_append_event(&f.g.repos.taskchains,{task_id=task,chain_id=chain,owner_user_id=f.owner,kind=tv2.EV_MIGRATED,payload_json=payload})
	instance:=strings.concatenate({"inst_",id})
	_,instance_ok,_:=iface.agent_save_instance(&f.g.repos.agents,{agent_instance_id=instance,owner_user_id=f.owner,agent_id="agt_chain_update",bridge_id="brg_chain_update",chain_id=id,kind="agent",provider="codex",runtime_status="running",created_at=now,updated_at=now})
	_,member_ok,_:=iface.taskchain_save_member(&f.g.repos.taskchains,{chain_id=chain,owner_user_id=f.owner,agent_instance_id=instance,agent_id="agt_chain_update",role="worker" if leased else "coordinator",created_at=now})
	testing.expect(f.t,task_ok && eerr.code==.None && instance_ok && member_ok)
	if leased {
		_,lease_ok,lerr:=iface.taskchain_save_lease(&f.g.repos.taskchains,{phase=domain.LEASE_PHASE_ACTIVE,lease_id=strings.concatenate({"lease_",id}),task_id=task,chain_id=chain,owner_user_id=f.owner,attempt_no=1,holder_instance_id=instance,kind="work",bridge_id="brg_chain_update",granted_at=now,confirmed_at=now})
		testing.expectf(f.t,lease_ok,"lease: %s",lerr.message)
	}
	_,serr:=iface.shell_session_upsert(&f.g.shell_session_repo,{session_id=strings.concatenate({"srv_",id}),owner_user_id=string(f.owner),bridge_id="brg_chain_update",chain_id=id,kind=domain.Shell_Session_Kind_Server,cmd="serve",status=domain.Shell_Session_Status_Running,started_at=now,created_at=now})
	testing.expect(f.t,serr.code==.None)
}
mcp_chain_update_reaped :: proc(f:^MCP_Chain_Update_Fixture,id:string)->bool {
	s,found,_:=iface.shell_session_get(&f.g.shell_session_repo,string(f.owner),strings.concatenate({"srv_",id}))
	testing.expect(f.t,found)
	return s.kill_requested_at!=""
}

mcp_chain_update_test :: proc(t:^testing.T,g:^App_Graph,h:^http.MCP_Control_Handlers,headers:[]contracts.HTTP_Header,view:mcp.Access_View,raw:string) {
	f:=MCP_Chain_Update_Fixture{t,g,h,headers,domain.User_ID(view.owner)}
	now:=mcp_task_test_now(nil)
	g.repos.agents=sqlite.new_agent_repository(&g.sqlite_agents,&g.db)
	g.repos.bridges=sqlite.new_bridge_repository(&g.sqlite_bridges,&g.db)
	sink:=MCP_Runtime_Test_Sink{g=g};defer mcp_runtime_test_sink_destroy(&sink)
	g.taskchains.bridge_command_sink={ctx=&sink,send_runtime_command=mcp_runtime_test_send}
	g.task_engine.bridge_command_sink=g.taskchains.bridge_command_sink
	g.taskchains.agents=&g.repos.agents;g.task_engine.agents=&g.repos.agents;g.task_engine.bridges=&g.repos.bridges
	g.task_engine.coordinator_idle_seconds=3600
	g.shell_session_repo=sqlite.new_shell_session_repository(&g.sqlite_shell_sessions,&g.db)
	g.shell_session_service=shell_session.new_shell_session_service(repo=&g.shell_session_repo,ids=&g.ids,clock=&g.clock)
	defer shell_session.shell_session_service_free(&g.shell_session_service)
	g.taskchains.shell_sessions=&g.shell_session_service
	h.bus=&g.event_bus
	_,agent_ok,_:=iface.agent_save(&g.repos.agents,{agent_id="agt_chain_update",owner_user_id=f.owner,name="Synthetic",slug="synthetic-chain-update",template_id=domain.TEMPLATE_EMPTY_ID,state=.Active,created_at=now,updated_at=now})
	_,bridge_ok,_:=iface.bridge_save_bridge(&g.repos.bridges,{bridge_id="brg_chain_update",owner_user_id=f.owner,label="Synthetic",status=.Online,created_at=now,updated_at=now})
	testing.expect(t,agent_ok && bridge_ok)
	vector:struct {worker_keyring_hex:string,now_ms:i64,directory:struct {root_device_id:string}}
	json.unmarshal_string(#load("../../../tests/fixtures/mcp_messages_v2.json",string),&vector,.JSON,context.temp_allocator)
	bytes:=make([]byte,len(vector.worker_keyring_hex)/2,context.temp_allocator);testing.expect(t,vault.hex_decode_into(bytes,vector.worker_keyring_hex))
	kr,valid:=vault.keyring_parse(bytes,view.owner);if !testing.expect(t,valid) do return
	defer vault.keyring_wipe(&kr)
	worker:=MCP_Message_Test_Worker{kr=kr,device=vector.directory.root_device_id,owner=view.owner,resource=g.mcp_delegation.resource,now=vector.now_ms}
	if view.mode=="device" {h.bridge_ctx=&worker;h.bridge_transform=mcp_message_test_transform}
	get :: proc(id:string)->json.Object {return json.Object{"chain_id"=json.String(id)}}

	// Edit: sealed at rest, readable through MCP, replayable, CAS protected.
	mcp_chain_update_chain(&f,"chain_edit",.Draft)
	hint,attached:=events.poll_attach(&g.event_bus,view.owner,"chain_edit");testing.expect(t,attached)
	defer events.poll_detach(&g.event_bus,hint)
	edit:=mcp_chain_update_args(&f,"chain_edit","edit_once","")
	edit["title"]=json.String("Private new title");edit["description"]=json.String("Private new description")
	first:=mcp_chain_update_call(&f,edit)
	result:=mcp_task_test_output(t,first);if result==nil do return
	stored,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_edit")
	testing.expect(t,strings.has_prefix(stored.title,"vault:v2:") && strings.has_prefix(stored.description,"vault:v2:") && stored.title_source=="user")
	testing.expect(t,view.mode!="device" || worker.verified>0,"device mode seals through the verified device job")
	testing.expect(t,result["state"].(json.String)=="active" && result["publish_state"].(json.String)=="draft" && string(result["revision"].(json.String))==mcp_chain_update_revision(&f,"chain_edit"))
	testing.expect(t,!strings.contains(first.body,"Private new") && events.poll_revision(&g.event_bus,hint)>0,"open clients are told to refresh")
	read:=mcp_task_test_output(t,mcp_task_test_call(h,headers,"chains.get",get("chain_edit")));if read==nil do return
	chain_row,_:=read["chain"].(json.Object)
	testing.expect(t,chain_row["title"].(json.String)=="Private new title" && chain_row["description"].(json.String)=="Private new description" && chain_row["publish_state"].(json.String)=="draft")
	testing.expect(t,mcp_chain_update_call(&f,edit).body==first.body,"identical retry replays before its stale revision is checked")
	after_replay,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_edit")
	testing.expect(t,after_replay.title==stored.title,"a replay does not write again")
	edit["title"]=json.String("Different title")
	testing.expect(t,strings.contains(mcp_chain_update_call(&f,edit).body,"idempotency_conflict"))
	edit["request_id"]=json.String("edit_stale")
	mcp_reason_expect(t,mcp_chain_update_call(&f,edit),"revision_conflict: read chains.get again and review what changed, then send its configuration_revision as expected_revision")
	_,_,stale_receipt,_:=sqlite.mcp_receipt_get(&g.db,view.owner,view.grant,"chains.update","edit_stale")
	testing.expect(t,!stale_receipt)
	// The revision covers native title, description and status edits.
	for field in ([]string{"title","description","status"}) {
		held:=mcp_chain_update_args(&f,"chain_edit",strings.concatenate({"edit_native_",field}),"")
		held["title"]=json.String("Never stored")
		native,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_edit");before:=native
		switch field {case "title":native.title="Native";case "description":native.description="Native";case:native.status=.Archived}
		_,_,_=iface.taskchain_save_chain(&g.repos.taskchains,native)
		testing.expectf(t,strings.contains(mcp_chain_update_call(&f,held).body,"revision_conflict"),"native %s edit must conflict",field)
		_,_,_=iface.taskchain_save_chain(&g.repos.taskchains,before)
	}
	clear:=mcp_chain_update_args(&f,"chain_edit","edit_clear","");clear["description"]=json.String("")
	if mcp_task_test_output(t,mcp_chain_update_call(&f,clear))==nil do return
	cleared,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_edit")
	testing.expect(t,cleared.description=="" && cleared.title==stored.title)

	// A draft cannot be completed or reopened; other owners and missing chains look the same.
	for action in ([]string{"complete","reopen"}) {
		args:=mcp_chain_update_args(&f,"chain_edit",strings.concatenate({"draft_",action}),action)
		if action=="complete" {args["summary"]=json.String("Private final summary");args["work_revision"]=json.Integer(0)}
		testing.expectf(t,strings.contains(mcp_chain_update_call(&f,args).body,"conflict: chain_draft"),"draft %s",action)
	}
	// A draft can be cancelled or archived: its open draft tasks are cancelled,
	// nothing is leased or sent, it stays a draft, and a repeat is a noop.
	for action in ([]string{"cancel","archive"}) {
		id:=strings.concatenate({"chain_draft_",action})
		mcp_chain_update_chain(&f,id,.Draft)
		for state in ([]string{"backlog","cancelled"}) {
			task:=domain.Task_ID(strings.concatenate({"task_",id,"_",state}))
			_,task_ok,_:=iface.taskchain_save_task(&g.repos.taskchains,{task_id=task,chain_id=domain.Task_Chain_ID(id),owner_user_id=f.owner,title="Synthetic",kind=.Task,publish_state=.Draft,state=.Cancelled if state=="cancelled" else .Backlog,attempt_no=1,brief_json="{}",created_at=now,updated_at=now})
			_,_,eerr:=iface.taskchain_append_event(&g.repos.taskchains,{task_id=task,chain_id=domain.Task_Chain_ID(id),owner_user_id=f.owner,kind=tv2.EV_MIGRATED,payload_json=strings.concatenate({`{"state":"`,state,`","published":false,"attempt_no":1}`})})
			testing.expect(t,task_ok && eerr.code==.None)
		}
		sent:=len(sink.commands)
		out:=mcp_task_test_output(t,mcp_chain_update_call(&f,mcp_chain_update_args(&f,id,strings.concatenate({"close_",id}),action)));if out==nil do return
		status:="cancelled" if action=="cancel" else "archived"
		testing.expectf(t,string(out["state"].(json.String))==status && out["publish_state"].(json.String)=="draft","draft %s: %v",action,out)
		closed,_,_:=iface.taskchain_get_task(&g.repos.taskchains,domain.Task_ID(strings.concatenate({"task_",id,"_backlog"})))
		leases,_:=iface.taskchain_list_leases_by_chain(&g.repos.taskchains,domain.Task_Chain_ID(id))
		testing.expectf(t,closed.state==.Cancelled && closed.publish_state==.Draft && len(leases)==0 && len(sink.commands)==sent,"draft %s cancels open tasks and starts nothing: commands %d",action,len(sink.commands)-sent)
		again:=mcp_task_test_output(t,mcp_chain_update_call(&f,mcp_chain_update_args(&f,id,strings.concatenate({"again_",id}),action)));if again==nil do return
		testing.expectf(t,again["status"].(json.String)=="noop","draft %s repeat is a noop",action)
		testing.expectf(t,strings.contains(mcp_chain_update_call(&f,mcp_chain_update_args(&f,id,strings.concatenate({"reopen_",id}),"reopen")).body,"conflict: chain_draft"),"closed draft %s cannot be reopened",action)
	}
	_,_,_=iface.user_save(&g.repos.users,{user_id="foreign_chain_owner",name="Foreign",status=.Active})
	_,_,_=iface.taskchain_save_chain(&g.repos.taskchains,{chain_id="chain_update_foreign",owner_user_id="foreign_chain_owner",title="Foreign",kind="mixed_work",publish_state=.Published,status=.Active})
	for id in ([]string{"chain_update_foreign","chain_update_missing"}) {
		args:=mcp_chain_update_args(&f,"chain_edit","foreign","cancel");args["chain_id"]=json.String(id)
		testing.expect(t,strings.contains(mcp_chain_update_call(&f,args).body,"not_found"))
	}
	other,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_update_foreign")
	testing.expect(t,other.status==.Active)
	listed:=mcp_task_test_call(h,headers,"chains.list",json.Object{})
	list:=mcp_task_test_output(t,listed);if list==nil do return
	rows,_:=list["chains"].(json.Array);states:=make(map[string]string)
	for row in rows {obj,_:=row.(json.Object);state,_:=obj["publish_state"].(json.String);states[string(obj["chain_id"].(json.String))]=string(state)}
	testing.expect(t,states["chain_edit"]=="draft")

	// A failed COMMIT leaves no status, lease, stop, reap, notice or coordinator idle
	// timer. (Releasing a lease arms the native idle-TTL timer inside the engine; it
	// re-reads the instance when it fires, so it is not asserted.)
	testing.expect(t,sqlite.exec(&g.db,"PRAGMA foreign_keys=ON; CREATE TABLE mcp_commit_parent(id INTEGER PRIMARY KEY); CREATE TABLE mcp_commit_child(id INTEGER REFERENCES mcp_commit_parent(id) DEFERRABLE INITIALLY DEFERRED); CREATE TRIGGER mcp_fail_commit AFTER INSERT ON mcp_mutation_receipts WHEN NEW.request_id LIKE 'commit_%' BEGIN INSERT INTO mcp_commit_child(id) VALUES(999); END;"))
	for action in ([]string{"cancel","archive","complete"}) {
		id:=strings.concatenate({"chain_close_",action});request:=strings.concatenate({"commit_",action})
		leased:=action!="complete"
		mcp_chain_update_live_chain(&f,id,"in_progress" if leased else "done",leased)
		args:=mcp_chain_update_args(&f,id,request,action)
		if !leased {
			chain,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,domain.Task_Chain_ID(id))
			args["summary"]=json.String("Private final summary");args["work_revision"]=json.Integer(chain.work_revision+1)
			args["request_id"]=json.String("stale_work")
			testing.expect(t,strings.contains(mcp_chain_update_call(&f,args).body,"work_changed"))
			args["work_revision"]=json.Integer(chain.work_revision);args["request_id"]=json.String(request)
		}
		sent:=len(sink.commands);timers:=tv2.timers_armed_count(&g.task_engine)
		revision:=mcp_chain_update_revision(&f,id)
		testing.expectf(t,strings.contains(mcp_chain_update_call(&f,args).body,"request_failed"),"%s failed commit",action)
		leases,_:=iface.taskchain_list_leases_by_chain(&g.repos.taskchains,domain.Task_Chain_ID(id))
		_,_,receipt,_:=sqlite.mcp_receipt_get(&g.db,view.owner,view.grant,"chains.update",request)
		testing.expectf(t,mcp_chain_update_revision(&f,id)==revision && !receipt && len(leases)==(1 if leased else 0),"%s rolled back",action)
		testing.expectf(t,len(sink.commands)==sent && !mcp_chain_update_reaped(&f,id) && (leased || tv2.timers_armed_count(&g.task_engine)==timers),"%s failed commit must leave no side effect: commands %d timers %d",action,len(sink.commands)-sent,tv2.timers_armed_count(&g.task_engine)-timers)
		// The same arguments succeed once the commit can; effects run outside it.
		testing.expect(t,sqlite.exec(&g.db,"INSERT INTO mcp_commit_parent(id) VALUES(999);"))
		done:=mcp_chain_update_call(&f,args)
		out:=mcp_task_test_output(t,done);if out==nil do return
		testing.expect(t,sqlite.exec(&g.db,"DELETE FROM mcp_commit_child; DELETE FROM mcp_commit_parent;"))
		status:="completed";switch action {case "cancel":status="cancelled";case "archive":status="archived"}
		testing.expectf(t,string(out["state"].(json.String))==status,"%s state",action)
		leases,_=iface.taskchain_list_leases_by_chain(&g.repos.taskchains,domain.Task_Chain_ID(id))
		stops,notices:=0,0
		for c in sink.commands[sent:] {
			if strings.contains(c.body_json,"[Chain Closed]") do notices+=1
			else if strings.contains(c.body_json,strings.concatenate({"inst_",id})) do stops+=1
		}
		testing.expectf(t,len(leases)==0 && notices==1 && (stops>0)==leased && mcp_chain_update_reaped(&f,id),"%s effects: notices %d stops %d",action,notices,stops)
		testing.expect(t,!sink.inside_transaction,"effects run after the outer commit")
		if !leased do testing.expect(t,tv2.timers_armed_count(&g.task_engine)>timers,"completion arms the coordinator idle timer")
		after:=len(sink.commands)
		testing.expect(t,mcp_chain_update_call(&f,args).body==done.body && len(sink.commands)==after,"replay repeats no effect")
		noop:=mcp_chain_update_args(&f,id,strings.concatenate({"again_",action}),action)
		if leased {
			again:=mcp_task_test_output(t,mcp_chain_update_call(&f,noop));if again==nil do return
			testing.expect(t,again["status"].(json.String)=="noop" && len(sink.commands)==after)
		}
	}
	testing.expect(t,sqlite.exec(&g.db,"DROP TRIGGER mcp_fail_commit; DROP TABLE mcp_commit_child; DROP TABLE mcp_commit_parent;"))
	completed,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_close_complete")
	testing.expect(t,strings.has_prefix(completed.completion_summary,"vault:v2:") && completed.completed_at!="")
	cancelled_task,_,_:=iface.taskchain_get_task(&g.repos.taskchains,"task_chain_close_cancel")
	testing.expect(t,cancelled_task.state==.Cancelled)

	// Native transition rules: cancelled is final except for archive.
	unfinished:="chain_unfinished";mcp_chain_update_live_chain(&f,unfinished,"in_progress",false)
	early:=mcp_chain_update_args(&f,unfinished,"complete_early","complete");early["summary"]=json.String("Too early");early["work_revision"]=json.Integer(0)
	current,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,domain.Task_Chain_ID(unfinished));early["work_revision"]=json.Integer(current.work_revision)
	testing.expect(t,strings.contains(mcp_chain_update_call(&f,early).body,"chain_incomplete"))
	for step in ([]struct {id,request,action,expect:string}{
		{"chain_close_cancel","reopen_cancelled","reopen","conflict: invalid_transition"},
		{"chain_close_complete","cancel_completed","cancel","conflict: invalid_transition"},
		{"chain_close_complete","reopen_completed","reopen","active"},
		{"chain_close_archive","cancel_archived","cancel","conflict: invalid_transition"},
		{"chain_close_archive","reopen_archived","reopen","active"},
		{"chain_close_cancel","archive_cancelled","archive","archived"},
	}) {
		response:=mcp_chain_update_call(&f,mcp_chain_update_args(&f,step.id,step.request,step.action))
		testing.expectf(t,strings.contains(response.body,step.expect),"%s: %s",step.request,response.body)
		if step.expect=="active" do testing.expect(t,strings.contains(sink.commands[len(sink.commands)-1].body_json,"[Chain Reopened]"))
	}
	reopened,_,_:=iface.taskchain_get_chain(&g.repos.taskchains,"chain_close_complete")
	testing.expect(t,reopened.status==.Active && reopened.completed_at=="" && !sink.inside_transaction)
}
