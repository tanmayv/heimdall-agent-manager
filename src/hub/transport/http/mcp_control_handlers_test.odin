package http

import "base:runtime"
import "core:encoding/json"
import "core:mem/virtual"
import "core:net"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"
import auth "odin_test:hub/service/auth"
import events "odin_test:hub/service/events"
import eventinbox "odin_test:hub/service/eventinbox"
import eventrelay "odin_test:hub/service/eventrelay"
import nats "odin_test:lib/nats"
import natstest "odin_test:lib/natstest"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import vd "odin_test:hub/service/vault_directory"
import vault "odin_test:lib/vault"

MCP_Control_Fixture :: struct {
	base:^MCP_Test_Fixture,
	state:MCP_HTTP_State,
	impl:sqlite.MCP_Repo_SQLite,
	repo:iface.MCP_Repository,
	keys:[1]mcp.Envelope_Key,
	service:mcp.Delegation_Service,
	vrepo:iface.Vault_Directory_Repository,
	directory:vd.Service,
	timpl:sqlite.Taskchain_Repo_SQLite,
	trepo:iface.Taskchain_Repository,
	chains:tc.Taskchain_Service,
	ids:platform.ID_Generator,
	delegation:MCP_Delegation_Handlers,
	h:MCP_Control_Handlers,
	bus:events.User_Event_Bus,
	token:string,
}
mcp_control_fixture :: proc(t:^testing.T,use_device:=false,worker_fixture:=#load("../../../../tests/fixtures/mcp_worker_v1.json",string))->^MCP_Control_Fixture {
	f:=new(MCP_Control_Fixture,context.temp_allocator)
	f.base=mcp_test_fixture(t)
	vectors:struct {alice:struct {initial:MCP_HTTP_Vector,content:json.Object}}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_hosted_v1.json",string),&vectors,.JSON,context.temp_allocator)==nil)
	f.state.vector=vectors.alice.initial
	if use_device {
		device:struct {initial:MCP_HTTP_Vector,job:vault.Control_Job}
		testing.expect(t,json.unmarshal_string(worker_fixture,&device,.JSON,context.temp_allocator)==nil)
		f.state.vector=device.initial
		payload:mcp.Control_Data
		testing.expect(t,json.unmarshal_string(device.job.payload,&payload,.JSON,context.temp_allocator)==nil)
		vectors.alice.content=payload.chain
	}
	v:=&f.state.vector
	_,saved,_:=iface.user_save(&f.base.user_repo,domain.User{user_id=domain.User_ID(v.request.owner),name=v.request.owner,status=.Active,created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
	testing.expect(t,saved)
	repo,err:=sqlite.open_mcp_repository(&f.impl,":memory:");f.repo=repo
	testing.expect(t,err.code==.None)
	migrated,_:=sqlite.run_migrations(&f.impl.conn);testing.expect(t,migrated)
	ui:sqlite.User_Repo_SQLite
	ur:=sqlite.new_user_repository(&ui,&f.impl.conn)
	for owner in ([]string{v.request.owner,"alice"}) {
		_,user_ok,_:=iface.user_save(&ur,{user_id=domain.User_ID(owner),name=owner,status=.Active,created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
		testing.expect(t,user_ok)
	}
	testing.expect(t,iface.mcp_transaction(&f.repo,mcp_http_seed,&f.state).code==.None)
	f.keys[0].id="control-test";f.keys[0].bytes[0]=7
	f.service={repo=&f.repo,keys=f.keys[:],issuer="https://hub.example",resource=v.request.resource,clock=&f.base.clock,authority=proc(ctx:rawptr,g:domain.MCP_Record)->(bool,domain.Domain_Error){return true,{}}}
	f.vrepo={ctx=&f.state,get_directory=mcp_http_directory,list_devices=mcp_http_devices,list_log=mcp_http_log}
	f.directory=vd.new_service(&f.vrepo,&f.base.clock)
	f.delegation={auth=&f.base.auth,directory=&f.directory,grant_directory=&f.directory,service=&f.service,origin=f.service.issuer}
	code,_,_,cerr:=mcp.delegation_consent(&f.service,&f.directory,v.request.owner,v.directory.root_device_id,v.hosted,v.now_ms)
	testing.expect(t,cerr.code==.None)
	token_result:=mcp.delegation_redeem(&f.service,code,"code",v.request.client,v.request.redirect,"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",v.now_ms)
	tokens:mcp.Tokens
	testing.expect(t,token_result.error=="" && json.unmarshal_string(token_result.response,&tokens,.JSON,context.temp_allocator)==nil)
	f.token=tokens.access_token
	f.trepo=sqlite.new_taskchain_repository(&f.timpl,&f.impl.conn)
	f.ids=platform.real_id_generator()
	f.chains=tc.new_taskchain_service(&f.trepo,nil,&f.base.clock,&f.ids)
	f.h={delegation=&f.delegation,control={chains=&f.chains},bus=&f.bus}
	title,_:=vectors.alice.content["title"].(json.String);description,_:=vectors.alice.content["description"].(json.String)
	_,chain_ok,chain_err:=iface.taskchain_save_chain(&f.trepo,{chain_id="chain_fixture",owner_user_id=domain.User_ID(v.request.owner),title=string(title),description=string(description),status=.Active,kind="mixed_work",defaults_json="{}",created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
	testing.expectf(t,chain_ok && chain_err.code==.None,"seed chain: %s",chain_err.message)
	_,task_ok,task_err:=iface.taskchain_save_task(&f.trepo,{task_id="task_fixture",chain_id="chain_fixture",owner_user_id=domain.User_ID(v.request.owner),title=string(title),description=string(description),state=.In_Review,brief_json=`{"goal":"never disclose this private nested brief"}`,created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
	testing.expectf(t,task_ok && task_err.code==.None,"seed task: %s",task_err.message)
	_,comment_ok,comment_err:=iface.taskchain_save_comment(&f.trepo,{comment_id="cmt_fixture",task_id="task_fixture",chain_id="chain_fixture",owner_user_id=domain.User_ID(v.request.owner),body=string(title),created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
	testing.expectf(t,comment_ok && comment_err.code==.None,"seed comment: %s",comment_err.message)
	return f
}
mcp_control_close :: proc(f:^MCP_Control_Fixture) {mcp.worker_registrations_free(&f.h.registrations);vd.service_free(&f.directory);sqlite.close(&f.impl.conn);sqlite.close(&f.base.conn)}
mcp_control_request :: proc(h:^MCP_Control_Handlers,token,body:string)->Response {
	headers:=[]contracts.HTTP_Header{{"Authorization",mcp_join("Bearer ",token)},{"Content-Type","application/json"}}
	return mcp_control_handler(h,{method="POST",path=MCP_PATH,body=strings.clone(body,context.temp_allocator),headers=headers})
}
@(test)
test_mcp_control_hosted_four_tools_ownership_creation_and_stateless_restart :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	mcp_resource_legacy_assertions(t,f)
	init:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	testing.expect(t,init.status==200 && strings.contains(init.body,"2025-06-18"))
	list:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	testing.expect(t,strings.contains(list.body,"chains.list") && strings.contains(list.body,"chains.get") && !strings.contains(list.body,"chains.create") && strings.contains(list.body,"events.wait") && !strings.contains(list.body,"lease.next"))
	// Tool names, not mentions: chains.get's text points to tasks.get (U5).
	for hidden in ([]string{"tasks.get","tasks.create","chains.configure","chains.update"}) do testing.expectf(t,!strings.contains(list.body,fmt.tprintf(`"name":"%s"`,hidden)),"%s is listed",hidden)
	testing.expect(t,strings.contains(list.body,`"name":"chains.get"`),"tool names are matched as listed")
	for name in ([]string{"agents.list","instances.list","bridges.list","providers.list","instances.create","instances.start","instances.stop","instances.reconfigure","instances.operations"}) do testing.expect(t,!strings.contains(list.body,name))
	for call in ([]string{
		`{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"tasks.get","arguments":{"chain_id":"chain_fixture","task_id":"task_fixture"}}}`,
		`{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"tasks.comment","arguments":{"chain_id":"chain_fixture","task_id":"task_fixture","request_id":"legacy_denied","body":"Never write"}}}`,
		`{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"tasks.create","arguments":{"chain_id":"chain_fixture","request_id":"legacy_denied","title":"Never write","goal":"Never write","acceptance":["Never write"]}}}`,
		`{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"agents.list","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"agents.get","arguments":{"agent_id":"agt_fixture"}}}`,
		`{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"agents.create","arguments":{"request_id":"legacy_denied","name":"Never write"}}}`,
		`{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"agents.update","arguments":{"agent_id":"agt_fixture","request_id":"legacy_denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000","instructions":"Never write"}}}`,
		`{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"agents.archive","arguments":{"agent_id":"agt_fixture","request_id":"legacy_denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000"}}}`,
		`{"jsonrpc":"2.0","id":28,"method":"tools/call","params":{"name":"instances.list","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":29,"method":"tools/call","params":{"name":"instances.get","arguments":{"agent_instance_id":"inst_fixture"}}}`,
		`{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"bridges.list","arguments":{}}}`,
		`{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"providers.list","arguments":{"bridge_id":"brg_fixture"}}}`,
		`{"jsonrpc":"2.0","id":32,"method":"tools/call","params":{"name":"instances.start","arguments":{"agent_instance_id":"inst_fixture","request_id":"denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000"}}}`,
		`{"jsonrpc":"2.0","id":33,"method":"tools/call","params":{"name":"instances.stop","arguments":{"agent_instance_id":"inst_fixture","request_id":"denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000"}}}`,
		`{"jsonrpc":"2.0","id":34,"method":"tools/call","params":{"name":"instances.operations","arguments":{"operation_tool":"instances.create","request_id":"denied"}}}`,
		`{"jsonrpc":"2.0","id":35,"method":"tools/call","params":{"name":"instances.create","arguments":{"agent_id":"agt_fixture","chain_id":"chain_fixture","bridge_id":"brg_fixture","project_id":"","provider":"codex","provider_profile":"codex","model":"model","request_id":"denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000"}}}`,
		`{"jsonrpc":"2.0","id":36,"method":"tools/call","params":{"name":"instances.reconfigure","arguments":{"agent_instance_id":"inst_fixture","bridge_id":"brg_fixture","project_id":"","provider":"codex","provider_profile":"codex","model":"model","request_id":"denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000"}}}`,
		`{"jsonrpc":"2.0","id":37,"method":"tools/call","params":{"name":"chains.update","arguments":{"chain_id":"chain_fixture","request_id":"denied","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000","action":"cancel"}}}`,
	}) {
		testing.expect(t,strings.contains(mcp_control_request(&f.h,f.token,call).body,"scope_missing"))
	}
	// Comments are opt-in since U5 (REQ-NMU-7).
	read:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture","include_comments":true}}}`)
	testing.expectf(t,read.status==200 && strings.contains(read.body,"usr_alice_fixture secret") && strings.contains(read.body,"embedded secret") && strings.contains(read.body,"comments") && !strings.contains(read.body,"vault:v2:") && !strings.contains(read.body,"private nested brief"),"read response: %s",read.body)
	// Real foreign-owner row exists: still indistinguishable from missing.
	_,_,_=iface.taskchain_save_chain(&f.trepo,{chain_id="chain_foreign",owner_user_id="alice",title="other owner secret",description="",kind="mixed_work",defaults_json="{}",created_at=mcp_test_now(nil),updated_at=mcp_test_now(nil)})
	other_owner:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_foreign"}}}`)
	testing.expect(t,strings.contains(other_owner.body,"not_found") && !strings.contains(other_owner.body,"other owner secret"))
	listing:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"chains.list","arguments":{"limit":1}}}`)
	testing.expect(t,strings.contains(listing.body,"chain_fixture") && !strings.contains(listing.body,"other owner secret"))
	created:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"chains.create","arguments":{"title":"new private chain","coordinator_agent_id":"agt_fixture","bridge_id":"brg_fixture"}}}`)
	testing.expect(t,strings.contains(created.body,"scope_missing"))
	rows,rerr:=iface.taskchain_list_chains_by_owner(&f.trepo,domain.User_ID(f.state.vector.request.owner))
	testing.expect(t,rerr.code==.None && len(rows)==1,"legacy delegation cannot launch coordinators")
	// Fresh handler process state requires neither pairing nor an initialize/session cache.
	restarted:=MCP_Control_Handlers{delegation=&f.delegation,control={chains=&f.chains},bus=&f.bus}
	again:=mcp_control_request(&restarted,f.token,`{"jsonrpc":"2.0","id":"new-conversation","method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`)
	testing.expect(t,strings.contains(again.body,"usr_alice_fixture secret"))
	unauthorized:=mcp_control_request(&f.h,"hut_wrong",`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t,unauthorized.status==401)
	// The challenge advertises every supported scope so spec-following clients
	// request (and the consent page offers) all capabilities.
	testing.expect_value(t,header_value(unauthorized.headers,"WWW-Authenticate"),mcp_join("Bearer resource_metadata=\"",f.delegation.origin,"/.well-known/oauth-protected-resource/api/v1/mcp\", scope=\"",strings.join(mcp.supported_scopes()," ",context.temp_allocator),"\""))
	testing.expect(t,strings.contains(header_value(unauthorized.headers,"WWW-Authenticate"),"scope=\"mcp:chains mcp:tasks:read "))
}
MCP_Wait_Run :: struct {h:^MCP_Control_Handlers,token,body,result:string,status:int}
mcp_wait_run :: proc(ctx:rawptr) {
	op:=(^MCP_Wait_Run)(ctx)
	arena:virtual.Arena
	if virtual.arena_init_growing(&arena,256*1024)!=nil do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena);context.temp_allocator=context.allocator
	resp:=mcp_control_request(op.h,op.token,op.body)
	op.result=strings.clone(resp.body,runtime.heap_allocator());op.status=resp.status
}
mcp_wait_attached :: proc(h:^MCP_Control_Handlers)->bool {
	started:=time.tick_now()
	for time.tick_since(started)<2*time.Second {
		sync.mutex_lock(&h.bus.poll_mutex)
		attached:=false
		for slot in h.bus.poll_slots do if slot.active do attached=true
		sync.mutex_unlock(&h.bus.poll_mutex)
		if attached do return true
		time.sleep(time.Millisecond)
	}
	return false
}
@(test)
test_mcp_control_wait_hint_cancel_and_revocation :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	body:=`{"jsonrpc":"2.0","id":42,"method":"tools/call","params":{"name":"events.wait","arguments":{"chain_id":"chain_fixture","timeout_ms":1000}}}`
	for mode in 0..<3 {
		op:=MCP_Wait_Run{h=&f.h,token=f.token,body=body}
		worker:=thread.create_and_start_with_data(&op,mcp_wait_run)
		testing.expect(t,mcp_wait_attached(&f.h))
		if mode==0 {
			c,_,_:=iface.taskchain_get_chain(&f.trepo,"chain_fixture");c.updated_at="2026-10-31T07:00:01Z";_,_,_=iface.taskchain_save_chain(&f.trepo,c)
			events.publish_resource_changed(&f.bus,f.state.vector.request.owner,"task_chain","chain_fixture","updated","")
		} else if mode==1 {
			cancel:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":42}}`)
			testing.expect_value(t,cancel.status,202)
		} else {
			testing.expect(t,mcp.delegation_revoke(&f.service,f.state.vector.request.owner,f.state.vector.request.grant).code==.None)
			events.publish_resource_changed(&f.bus,f.state.vector.request.owner,"task_chain","chain_fixture","updated","")
		}
		thread.join(worker);thread.destroy(worker)
		if mode==0 do testing.expect(t,op.status==200 && strings.contains(op.result,"07:00:01Z") && strings.contains(op.result,"usr_alice_fixture secret"))
		if mode==1 do testing.expect(t,strings.contains(op.result,"cancelled"))
		if mode==2 do testing.expect_value(t,op.status,401)
		delete(op.result,runtime.heap_allocator())
		for slot in f.bus.poll_slots do testing.expect(t,!slot.active)
		for slot in f.h.requests.slots do testing.expect(t,!slot.active)
	}
}
@(test)
test_mcp_control_rpc_grammar_and_device_reply_binding :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	for raw in ([]string{
		`{"chain_id":"chain_a","request_id":"r","title":"x","goal":"g","acceptance":[{}]}`,
		`{"chain_id":"chain_a","request_id":"r","title":"x","goal":"g","acceptance":["a"],"owner_user_id":"foreign"}`,
		`{"chain_id":"chain_a","title":"x","goal":"g","acceptance":["a"]}`,
	}) {
		value,err:=json.parse_string(raw,parse_integers=true,allocator=context.temp_allocator)
		testing.expect(t,err==nil)
		_,valid:=mcp_arguments("tasks.create",value)
		testing.expect(t,!valid)
	}
	for raw in ([]string{
		`{"chain_id":"chain_a","task_id":"task_a","request_id":"r","expected_revision":"old","goal":"g"}`,
		`{"chain_id":"chain_a","task_id":"task_a","request_id":"r","expected_revision":"0000000000000000000000000000000000000000000000000000000000000000","state":"done"}`,
	}) {
		value,_:=json.parse_string(raw,parse_integers=true,allocator=context.temp_allocator)
		_,valid:=mcp_arguments("tasks.update",value)
		testing.expect(t,!valid)
	}
	disabled:MCP_Control_Handlers
	mcp_bridge_result(&Bridge_Handlers{mcp_control=&disabled},"brg_disabled",strings.clone("{}",context.temp_allocator),1)
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	for body in ([]string{`[]`,`{"jsonrpc":"2.0","id":true,"method":"tools/list"}`,`{"jsonrpc":"2.0","id":1,"method":"tools/list"} trailing`,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"events.wait","arguments":{"chain_id":"chain_fixture","timeout_ms":25001}}}`,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.create","arguments":{"title":"x","owner":"bob"}}}`}) {
		resp:=mcp_control_request(&f.h,f.token,body);testing.expect(t,strings.contains(resp.body,"error"))
	}
	v:struct {now_ms:i64,device_id,bridge_device_id:string,job:vault.Control_Job,reply,bridge_reply:vault.Control_Reply}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON,context.temp_allocator)==nil)
	testing.expect(t,mcp_verify_reply(v.job,v.reply,v.device_id,v.now_ms))
	testing.expect(t,mcp_verify_reply(v.job,v.bridge_reply,v.bridge_device_id,v.now_ms))
	bad:=v.reply;bad.result="tampered";testing.expect(t,!mcp_verify_reply(v.job,bad,v.device_id,v.now_ms))
	bad=v.reply;bad.generation="late";testing.expect(t,!mcp_verify_reply(v.job,bad,v.device_id,v.now_ms))
	testing.expect(t,!mcp_verify_reply(v.job,v.reply,v.bridge_device_id,v.now_ms))
	testing.expect(t,!mcp_verify_reply(v.job,v.reply,v.device_id,v.job.deadline_ms))
}

MCP_Device_Test :: struct {keyring:vault.Vault_Keyring,device_id:string,calls:int,revoke:^mcp.Delegation_Service,tamper:bool}
// The bridge_transform seam returns a hint too (C7b); these fakes give none.
mcp_device_test_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	r,ok:=mcp_device_test_transform_inner(ctx,job)
	return r,ok,""
}
mcp_device_test_transform_inner :: proc(ctx:rawptr,job:vault.Control_Job)->(string,bool) {
	op:=(^MCP_Device_Test)(ctx);op.calls+=1
	if !vault.control_job_verify(job,"usr_mcp_worker_fixture","https://hub.example/api/v1/mcp",op.device_id,&op.keyring,1793430000000) do return "",false
	result,ok:=vault.control_job_transform(job,&op.keyring)
	if op.revoke!=nil do _=mcp.delegation_revoke(op.revoke,job.owner,job.grant)
	if op.tamper do result=strings.concatenate({result," trailing private data"},context.temp_allocator)
	return result,ok
}
@(test)
test_mcp_control_default_worker_route_unavailable_and_revoke :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	v:struct {keyring_hex,bridge_device_id:string}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON,context.temp_allocator)==nil)
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);testing.expect(t,vault.hex_decode_into(bytes,v.keyring_hex))
	kr,ok:=vault.keyring_parse(bytes,f.state.vector.request.owner);testing.expect(t,ok);defer vault.keyring_wipe(&kr)
	op:=MCP_Device_Test{keyring=kr,device_id=v.bridge_device_id};defer vault.keyring_wipe(&op.keyring)
	f.h.bridge_ctx=&op;f.h.bridge_transform=mcp_device_test_transform
	body:=`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`
	read:=mcp_control_request(&f.h,f.token,body)
	testing.expectf(t,op.calls==1 && strings.contains(read.body,"worker secret title") && !strings.contains(read.body,"vault:v2:"),"default read: %s",read.body)
	op.tamper=true
	tampered:=mcp_control_request(&f.h,f.token,body)
	testing.expect(t,strings.contains(tampered.body,"decryption_unavailable") && !strings.contains(tampered.body,"trailing private data"))
	op.tamper=false
	f.h.bridge_transform=nil
	started:=time.tick_now()
	missing:=mcp_control_request(&f.h,f.token,body)
	// No bridge and no browser: said as such (REQ-NMU-5), no longer a bare decryption_unavailable.
	testing.expectf(t,strings.contains(missing.body,mcp.MCP_NO_ELIGIBLE_DEVICE) && !strings.contains(missing.body,"pairing") && time.tick_since(started)<5*time.Second,"missing: %s",missing.body)
	for slot in f.h.workers.slots do testing.expect(t,!slot.active && slot.job=="" && slot.result=="")
	f.h.bridge_transform=mcp_device_test_transform;op.revoke=&f.service
	revoked:=mcp_control_request(&f.h,f.token,body)
	testing.expect(t,revoked.status==401 && !strings.contains(revoked.body,"worker secret title"))
}
@(test)
test_mcp_control_browser_worker_requires_signed_device_and_bound_reply :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	v:struct {job:vault.Control_Job,reply:vault.Control_Reply,get_jobs_headers,post_jobs_headers:map[string]string,post_body:string}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON,context.temp_allocator)==nil)
	testing.expect(t,mcp.worker_begin(&f.h.workers,v.job));defer mcp.worker_end(&f.h.workers,v.job.request_id,v.job.generation)
	cookie:=http_test_login_cookie(t,&f.base.auth,v.job.owner)
	testing.expect(t,mcp.worker_register(&f.h.registrations,v.job.owner,v.reply.device_id,"tab_fixture",true,v.job.deadline_ms+1000,1793430000000))
	unsigned:=mcp_worker_handler(&f.h,{method="GET",path=MCP_OAUTH+"/jobs",headers=mcp_http_headers(cookie,nil,f.delegation.origin)})
	testing.expect(t,unsigned.status!=200)
	get:=mcp_worker_handler(&f.h,{method="GET",path=MCP_OAUTH+"/jobs",query="generation=tab_fixture",headers=mcp_http_headers(cookie,v.get_jobs_headers,f.delegation.origin)})
	testing.expect(t,get.status==200 && get.sensitive && strings.contains(get.body,v.job.request_id) && !strings.contains(get.body,"private_capability") && !strings.contains(get.body,"mcp1."))
	post:=mcp_worker_handler(&f.h,{method="POST",path=MCP_OAUTH+"/jobs",query="generation=tab_fixture",body=strings.clone(v.post_body,context.temp_allocator),headers=mcp_http_headers(cookie,v.post_jobs_headers,f.delegation.origin)})
	testing.expectf(t,post.status==200,"signed worker reply status %d",post.status)
	result,done:=mcp.worker_result(&f.h.workers,v.job.request_id,v.job.generation)
	testing.expect(t,done && strings.contains(result,"worker secret title"))
	testing.expect(t,mcp.public_job_live(&f.service,&f.directory,v.job))
	testing.expect(t,mcp.delegation_revoke(&f.service,v.job.owner,v.job.grant).code==.None)
	testing.expect(t,!mcp.public_job_live(&f.service,&f.directory,v.job))
}

MCP_Socket_Run :: struct {socket:net.TCP_Socket,router:^Router}
mcp_socket_run :: proc(ctx:rawptr) {
	op:=(^MCP_Socket_Run)(ctx)
	handle_client(op.socket,net.Endpoint{address=net.IP4_Loopback},op.router,{ui_origin="https://hub.example"})
}
@(test)
test_mcp_control_url_only_http_forwarding_and_sensitive_response :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	r:=new_router();defer router_free(&r)
	mcp_control_register_routes(&r,&f.h);mcp_delegation_register_routes(&r,&f.delegation)
	listener,lerr:=net.listen_tcp({address=net.IP4_Loopback,port=0});testing.expect(t,lerr==nil);defer net.close(listener)
	bound,berr:=net.bound_endpoint(listener);testing.expect(t,berr==nil)
	peer,perr:=net.dial_tcp(net.Endpoint{address=net.IP4_Loopback,port=bound.port});testing.expect(t,perr==nil);defer net.close(peer)
	_ = net.set_option(peer,.Receive_Timeout,5*time.Second)
	server,_,serr:=net.accept_tcp(listener);testing.expect(t,serr==nil)
	op:=MCP_Socket_Run{socket=server,router=&r}
	worker:=thread.create_and_start_with_data(&op,mcp_socket_run)
	body:=`{"jsonrpc":"2.0","id":"real-http","method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`
	request:=fmt.tprintf("POST /api/v1/mcp HTTP/1.1\r\nHost: hub.example\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nAccept: application/json, text/event-stream\r\nContent-Length: %d\r\n\r\n%s",f.token,len(body),body)
	_,send_err:=net.send_tcp(peer,transmute([]byte)request);testing.expect(t,send_err==nil)
	response:strings.Builder;strings.builder_init(&response,context.temp_allocator)
	buffer:[8192]byte
	for {count,err:=net.recv_tcp(peer,buffer[:]);if count>0 do strings.write_string(&response,string(buffer[:count]));if err!=nil || count<=0 do break}
	thread.join(worker);thread.destroy(worker)
	wire:=strings.to_string(response)
	testing.expect(t,strings.has_prefix(wire,"HTTP/1.1 200") && strings.contains(wire,"Cache-Control: no-store") && strings.contains(wire,"usr_alice_fixture secret") && !strings.contains(wire,"vault:v2:"))
}

// The server instructions lead with Ninjy's purpose so a model reaches for it on
// questions about the user's work and records its own, then keep every safety rule.
@(test)
test_mcp_control_instructions_lead_with_purpose_and_keep_rules :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	init:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}`)
	parsed,err:=json.parse_string(init.body,allocator=context.temp_allocator)
	if !testing.expect(t,init.status==200 && err==nil,init.body) do return
	root,_:=parsed.(json.Object)
	result,_:=root["result"].(json.Object)
	text,_:=result["instructions"].(json.String)
	instructions:=string(text)
	testing.expectf(t,strings.has_prefix(instructions,"Ninjy is the user's system of record"),"%s",instructions)
	for phrase in ([]string{"what am I working on","this week","status of X","what did we decide","remember","chains.list","memories.list","memories.create","stays pending","recall.search finds earlier work, decisions and dead ends","if search is unavailable","Use only the tools in tools/list","a review or document","tasks.comment","ask if several fit","Tell the user","If work.start is not in tools/list","ham-ctl instead","another provider sees only Ninjy","next step","tasks.get with include_comments","external agent permission"}) do testing.expectf(t,strings.contains(instructions,phrase),"missing %q",phrase)
	testing.expect(t,strings.has_suffix(instructions,strings.concatenate({"Rules: ",MCP_CONTROL_RULES})))
	testing.expect(t,strings.index(instructions,"Rules: ")>strings.index(instructions,"chains.list"))
	for rule in ([]string{"Act as the connected user","Task and runtime writes can dispatch work","Reuse a stable request_id","configuration_revision","Runtime acceptance is not readiness","Hold and checkpoint active task leases","Coordinator messages appear as the connected user","No review approval authority","stopping condition and budget","Never automatically retry an ambiguous chains.create result","Default decryption requires an approved unlocked device","hosted decryption requires explicit connection consent"}) do testing.expectf(t,strings.contains(MCP_CONTROL_RULES,rule),"rule %q missing",rule)
	// What a client that cuts the text still shows.
	testing.expectf(t,len(instructions)<=MCP_CLIENT_TEXT_MAX,"instructions are %d bytes, over %d",len(instructions),MCP_CLIENT_TEXT_MAX)
	opening:=instructions[:min(len(instructions),MCP_CLIENT_LEAD_MAX)]
	for phrase in ([]string{"even if the user does not ask","recall.search before substantial work","work.start","work.finish before your last reply","load them first (tool search)","any provider can continue it","Never log your own work with tasks.create or chains.create"}) do testing.expectf(t,strings.contains(opening,phrase),"%q is not in the first %d bytes",phrase,MCP_CLIENT_LEAD_MAX)
}

mcp_large_body :: proc(prefix,suffix:string)->string {
	pad:=strings.repeat("x",MCP_CONTROL_MAX_BODY_BYTES+1024,context.temp_allocator)
	return strings.concatenate({prefix,pad,suffix},context.temp_allocator)
}
// Bodies over 512 KiB that are not an artifacts.create bundle are refused with
// -32602 and never reach a single-value type assertion (which would panic the Hub).
@(test)
test_mcp_control_large_body_non_bundle_shapes_are_refused_without_panic :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	bodies:=[]string{
		// (a) no arguments at all (passes the substring pre-gate via params.files)
		mcp_large_body(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"artifacts.create","files":{},"pad":"`,`"}}`),
		// (b) arguments is a string
		mcp_large_body(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"artifacts.create","arguments":"x","files":{},"pad":"`,`"}}`),
		// (c) another tool carrying a files object
		mcp_large_body(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"tasks.get","arguments":{"files":{}},"tag":"artifacts.create","pad":"`,`"}}`),
		// (d) artifacts.create without files in arguments
		mcp_large_body(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"artifacts.create","arguments":{"request_id":"r","name":"n"},"files":0,"pad":"`,`"}}`),
		// (e) arguments.files is not an object
		mcp_large_body(`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"artifacts.create","arguments":{"files":"x"},"pad":"`,`"}}`),
		// (f) name is a huge string: refused by the pre-parse gate
		mcp_large_body(`{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"`,`"}}`),
		// (g) non-call method over 512 KiB: refused by the pre-parse gate
		mcp_large_body(`{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{"pad":"`,`"}}`),
	}
	for body,i in bodies {
		resp:=mcp_control_request(&f.h,f.token,body)
		testing.expectf(t,resp.status==200 && strings.contains(resp.body,"-32602") && strings.contains(resp.body,"request_too_large"),"case %d: %d %s",i,resp.status,resp.body)
	}
	// A small call with non-object arguments is still the ordinary invalid-arguments error.
	small:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"artifacts.create","arguments":"x"}}`)
	testing.expectf(t,strings.contains(small.body,"-32602"),"small: %s",small.body)
}
// The Anthropic Messages API rejects input_schema with oneOf/allOf/anyOf (and not)
// at the top level; claude.ai passes MCP tool schemas through to it.
@(test)
test_mcp_tools_catalog_has_no_top_level_schema_combinators :: proc(t:^testing.T) {
	tools,err:=json.parse_string(#load("mcp_tools.json",string),parse_integers=true,allocator=context.temp_allocator)
	testing.expect(t,err==nil)
	catalog,_:=tools.(json.Array)
	testing.expect(t,len(catalog)>0)
	for value in catalog {
		tool,_:=value.(json.Object)
		name,_:=tool["name"].(json.String)
		schema,typed:=tool["inputSchema"].(json.Object)
		testing.expectf(t,typed,"%s: inputSchema missing",name)
		for key in ([]string{"oneOf","anyOf","allOf","not","if","then","else"}) {
			_,present:=schema[key]
			testing.expectf(t,!present,"%s: top-level %s in inputSchema",name,key)
		}
		kind,_:=schema["type"].(json.String)
		testing.expectf(t,string(kind)=="object","%s: inputSchema type %s",name,kind)
	}
}

// Clients that list tools by name only must still show the two that begin a piece
// of work, or agents never open them. Each one costs context, so keep it to these.
@(test)
test_mcp_tools_that_begin_work_load_upfront :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	catalog:[]struct {name,description:string,_meta:struct {always:bool `json:"anthropic/alwaysLoad"`}}
	if !testing.expect(t,json.unmarshal_string(#load("mcp_tools.json",string),&catalog,.JSON)==nil) do return
	for tool in catalog {
		testing.expectf(t,tool._meta.always==(tool.name=="work.start" || tool.name=="recall.search"),"%s",tool.name)
		if tool._meta.always do testing.expectf(t,len(tool.description)<=MCP_CLIENT_TEXT_MAX,"%s is cut",tool.name)
	}
}

@(test)
test_mcp_events_wait_replays_disconnected_catalog :: proc(t: ^testing.T) {
	http_nats_test_lock(); defer http_nats_test_unlock()
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	server, started:=natstest.start();defer natstest.destroy(&server)
	if !testing.expect(t,started) do return
	conn,err:=nats.connect({url=server.url,timeout_ms=1000})
	if !testing.expect_value(t,err.status,i32(0)) do return
	defer nats.destroy(conn)
	_,err=nats.stream_add(conn,eventrelay.stream_config())
	if !testing.expect_value(t,err.status,i32(0)) do return
	inbox:=eventinbox.Service{options={url=server.url,timeout_ms=1000}}
	f.h.inbox=&inbox
	baseline,be:=eventinbox.catalog_replay(&inbox,f.state.vector.request.owner,"chain_fixture","")
	testing.expect(t,be.code==.None)
	defer eventinbox.catalog_page_destroy(&baseline)
	envelope,_:=json.marshal(struct {
		event_id,owner_user_id,type:string,
		entity:struct {kind,id:string},
		data:struct {chain_id:string},
	}{"evt_missed",f.state.vector.request.owner,"task.review_verdict",{"task","task_fixture"},{"chain_fixture"}})
	_,err=nats.publish(conn,fmt.tprintf("ev.%s.chain.chain_fixture.task.task_fixture.task.review_verdict",f.state.vector.request.owner),envelope)
	testing.expect_value(t,err.status,i32(0))
	call:=fmt.tprintf(`{{"jsonrpc":"2.0","id":71,"method":"tools/call","params":{{"name":"events.wait","arguments":{{"chain_id":"chain_fixture","catalog_cursor":"%s","timeout_ms":1}}}}}}`,baseline.catalog_cursor)
	response:=mcp_catalog_tracked_request(t,&f.h,f.token,call)
	testing.expectf(t,response.status==200 && strings.contains(response.body,"evt_missed") && strings.contains(response.body,"catalog_cursor") && strings.contains(response.body,"usr_alice_fixture secret"),"%s",response.body)
	denied:=mcp_catalog_tracked_request(t,&f.h,f.token,`{"jsonrpc":"2.0","id":72,"method":"tools/call","params":{"name":"events.wait","arguments":{"chain_id":"chain_foreign","catalog_cursor":"0","timeout_ms":1}}}`)
	testing.expect(t,!strings.contains(denied.body,"evt_missed") && strings.contains(denied.body,"not_found"))
	before,_,_:=nats.api_stats(conn)
	timeout_response:=mcp_catalog_tracked_request(t,&f.h,f.token,`{"jsonrpc":"2.0","id":73,"method":"tools/call","params":{"name":"events.wait","arguments":{"chain_id":"chain_fixture","catalog_cursor":"1","timeout_ms":1000}}}`)
	after,_,_:=nats.api_stats(conn)
	testing.expect(t,strings.contains(timeout_response.body,"timeout"))
	testing.expectf(t,after-before<=4,"idle wait uses initial/timeout reads only, got %d APIs",after-before)
	natstest.stop(&server)
	started_at:=time.tick_now()
	legacy:=mcp_catalog_tracked_request(t,&f.h,f.token,`{"jsonrpc":"2.0","id":74,"method":"tools/call","params":{"name":"events.wait","arguments":{"chain_id":"chain_fixture","timeout_ms":1}}}`)
	testing.expect(t,legacy.status==200 && strings.contains(legacy.body,"usr_alice_fixture secret"))
	testing.expect(t,time.tick_since(started_at)<600*time.Millisecond,"legacy queue outage remains bounded")

}

mcp_catalog_tracked_request :: proc(t:^testing.T,h:^MCP_Control_Handlers,token,body:string)->Response {
	headers:=[]contracts.HTTP_Header{{"Authorization",mcp_join("Bearer ",token)},{"Content-Type","application/json"}}
	return tracked_catalog_handler_request(t,mcp_control_handler,h,{method="POST",path=MCP_PATH,body=body,headers=headers})
}

// mcp_test_register_browser registers dev_browser_fixture as a live browser worker,
// as a real tab does before it can take jobs. N2: the hub holds the browser window
// open only while such a registration exists.
mcp_test_register_browser :: proc(t:^testing.T,f:^MCP_Control_Fixture) {
	now,clock_ok:=auth.now_unix_ms(f.h.delegation.auth)
	testing.expect(t,clock_ok && mcp.worker_register(&f.h.registrations,f.state.vector.request.owner,"dev_browser_fixture","tab_browser_fixture",true,now+30000,now))
}

// C7b: a bridge hint is shown only after the device fallback also failed; it never
// replaces the 401 answer; with no hint the error names what happened (REQ-NMU-5).
MCP_Hint_Test :: struct {revoke:^mcp.Delegation_Service,calls:int}
mcp_hint_test_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	p:=(^MCP_Hint_Test)(ctx);p.calls+=1
	if p.revoke!=nil do _=mcp.delegation_revoke(p.revoke,job.owner,job.grant)
	return "",false,"your cloud bridge is starting; retry in about 30 seconds"
}
@(test)
test_mcp_control_bridge_hint_after_the_device_fallback_and_401_unchanged :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Hint_Test{}
	f.h.bridge_ctx=&p;f.h.bridge_transform=mcp_hint_test_transform
	body:=`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`
	// No browser registered (N2): the device fallback cannot answer, so the hint comes at once.
	started:=time.tick_now()
	resp:=mcp_control_request(&f.h,f.token,body)
	testing.expectf(t,p.calls==1 && strings.contains(resp.body,"decryption_unavailable: your cloud bridge is starting; retry in about 30 seconds"),"hinted: %s",resp.body)
	testing.expect(t,time.tick_since(started)<time.Second,"no browser: no device window to wait out")
	// With a registered browser the hint still comes only after its full window.
	mcp_test_register_browser(t,f)
	started=time.tick_now()
	resp=mcp_control_request(&f.h,f.token,body)
	testing.expectf(t,p.calls==2 && strings.contains(resp.body,"decryption_unavailable: your cloud bridge is starting; retry in about 30 seconds"),"hinted: %s",resp.body)
	testing.expect(t,time.tick_since(started)>=3*time.Second,"after the full device window, not instead of it")
	testing.expect(t,!strings.contains(resp.body,"pairing"))
	// The 401 path wins over a pending hint.
	p.revoke=&f.service
	revoked:=mcp_control_request(&f.h,f.token,body)
	testing.expect(t,revoked.status==401 && !strings.contains(revoked.body,"cloud bridge"),revoked.body)
}

// A device (browser) answer that arrives inside the window wins over a pending bridge
// hint; a cancel with a hint pending still answers "cancelled" (plan §3.3).
MCP_Hint_Race :: struct {op:MCP_Device_Test,h:^MCP_Control_Handlers,cancel_key:string,cancel:bool,calls:int}
mcp_hint_race_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	p:=(^MCP_Hint_Race)(ctx);p.calls+=1
	if p.cancel {
		mcp.request_cancel(&p.h.requests,p.cancel_key,"1")
	} else {
		// Play the browser: take the job as another device and complete it with the
		// real transform result, as a verified worker reply would.
		result,ok:=mcp_device_test_transform_inner(&p.op,job)
		if ok {
			_,took:=mcp.worker_take(&p.h.workers,job.owner,"dev_browser_fixture",job.deadline_ms-1)
			if took do _=mcp.worker_complete(&p.h.workers,job.owner,"dev_browser_fixture",{request_id=job.request_id,generation=job.generation,deadline_ms=job.deadline_ms,result=result},job.deadline_ms-1)
		}
	}
	return "",false,"your cloud bridge is starting; retry in about 30 seconds"
}
@(test)
test_mcp_control_device_answer_wins_over_a_hint_and_cancelled_is_unchanged :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	v:struct {keyring_hex,bridge_device_id:string}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON,context.temp_allocator)==nil)
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);testing.expect(t,vault.hex_decode_into(bytes,v.keyring_hex))
	kr,ok:=vault.keyring_parse(bytes,f.state.vector.request.owner);testing.expect(t,ok);defer vault.keyring_wipe(&kr)
	p:=MCP_Hint_Race{op={keyring=kr,device_id=v.bridge_device_id},h=&f.h,cancel_key=auth.sha256_hex(f.token)}
	f.h.bridge_ctx=&p;f.h.bridge_transform=mcp_hint_race_transform
	mcp_test_register_browser(t,f)
	body:=`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`
	served:=mcp_control_request(&f.h,f.token,body)
	testing.expectf(t,p.calls==1 && strings.contains(served.body,"worker secret title") && !strings.contains(served.body,"decryption_unavailable"),"device answer wins: %s",served.body)
	p.cancel=true
	cancelled:=mcp_control_request(&f.h,f.token,body)
	testing.expectf(t,strings.contains(cancelled.body,"cancelled") && !strings.contains(cancelled.body,"cloud bridge"),"cancelled unchanged: %s",cancelled.body)
}

// P-cloud4 M0 (REQ-CLD-20): a device job waits for a waking cloud bridge and, once
// the probe says it is eligible, sends it a FRESH job (new request id, generation and
// digest; the signed deadline bound is unchanged). Tests that shorten the wake wait
// hold this lock.
mcp_wake_test_mu: sync.Mutex
MCP_Wake_Test :: struct {
	op:MCP_Device_Test,
	h:^MCP_Control_Handlers,
	calls,probes,ready_after:int,
	waiting:bool, // what the probe answers while not ready
	probe_hint:string,
	browser:bool, // play the browser on the first job instead
	first_id,fresh_id:string,
	saw_tried:bool, // REQ-NMU-4: the fresh attempt's route listed the failed bridge
}
mcp_wake_test_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	p:=(^MCP_Wake_Test)(ctx);p.calls+=1
	if p.calls==1 {
		p.first_id=strings.clone(job.request_id,context.temp_allocator)
		return "",false,"your cloud bridge is starting; retry in a few seconds"
	}
	p.fresh_id=strings.clone(job.request_id,context.temp_allocator)
	r,ok:=mcp_device_test_transform_inner(&p.op,job)
	return r,ok,""
}
mcp_wake_test_wait :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(bool,bool,string) {
	p:=(^MCP_Wake_Test)(ctx);p.probes+=1
	if p.browser && p.probes==1 {
		result,ok:=mcp_device_test_transform_inner(&p.op,job)
		if ok {
			_,took:=mcp.worker_take(&p.h.workers,job.owner,"dev_browser_fixture",job.deadline_ms-1)
			if took do _=mcp.worker_complete(&p.h.workers,job.owner,"dev_browser_fixture",{request_id=job.request_id,generation=job.generation,deadline_ms=job.deadline_ms,result=result},job.deadline_ms-1)
		}
	}
	if p.ready_after>0 && p.probes>=p.ready_after do return true,false,""
	return false,p.waiting,p.probe_hint
}
mcp_wake_fixture :: proc(t:^testing.T,f:^MCP_Control_Fixture,p:^MCP_Wake_Test)->vault.Vault_Keyring {
	v:struct {keyring_hex,bridge_device_id:string}
	testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON,context.temp_allocator)==nil)
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);testing.expect(t,vault.hex_decode_into(bytes,v.keyring_hex))
	kr,ok:=vault.keyring_parse(bytes,f.state.vector.request.owner);testing.expect(t,ok)
	p.op={keyring=kr,device_id=v.bridge_device_id};p.h=&f.h
	f.h.bridge_ctx=p;f.h.bridge_transform=mcp_wake_test_transform;f.h.bridge_wait=mcp_wake_test_wait
	return kr
}
MCP_WAKE_BODY :: `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`

@(test)
test_m0_waking_bridge_is_sent_a_fresh_job_once_eligible :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Wake_Test{ready_after=8,waiting=true,probe_hint="your cloud bridge is starting; retry in a few seconds"}
	kr:=mcp_wake_fixture(t,f,&p);defer vault.keyring_wipe(&kr)
	started:=time.tick_now()
	resp:=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(resp.body,"worker secret title") && !strings.contains(resp.body,"decryption_unavailable"),"served after the wake: %s",resp.body)
	testing.expect_value(t,p.calls,2)
	testing.expect(t,p.first_id!="" && p.fresh_id!="" && p.first_id!=p.fresh_id,"a fresh request id, not the first job")
	// Served means the fresh job passed control_job_verify: a valid new digest and a
	// deadline inside (now, now+CONTROL_JOB_DEADLINE_MAX_MS].
	// It waited past the browser's 4 s window for the bridge (8 probes, 250 ms apart).
	testing.expect(t,elapsed>=1500*time.Millisecond && elapsed<MCP_WAKE_WAIT,"waited for the wake, inside the bound")
	for slot in f.h.workers.slots do testing.expect(t,!slot.active && slot.job=="" && slot.result=="")
}

@(test)
test_m0_not_eligible_by_the_bound_gives_the_retryable_starting_hint :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	sync.mutex_lock(&mcp_wake_test_mu);defer sync.mutex_unlock(&mcp_wake_test_mu)
	mcp_wake_wait=6*time.Second;defer mcp_wake_wait=MCP_WAKE_WAIT
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Wake_Test{waiting=true,probe_hint="your cloud bridge is starting; retry in a few seconds"}
	kr:=mcp_wake_fixture(t,f,&p);defer vault.keyring_wipe(&kr)
	started:=time.tick_now()
	resp:=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(resp.body,"decryption_unavailable: your cloud bridge is starting; retry in a few seconds"),"retryable: %s",resp.body)
	testing.expect(t,elapsed>=6*time.Second && elapsed<9*time.Second,"waited until the bound, past the 4 s browser window")
	testing.expect(t,p.calls==1 && p.probes>4,"probed while waiting, no fresh job")
}

@(test)
test_m0_a_hold_or_failed_start_stops_waiting_with_its_phrase :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Wake_Test{waiting=false,probe_hint="your cloud bridge cannot take new work right now"}
	kr:=mcp_wake_fixture(t,f,&p);defer vault.keyring_wipe(&kr)
	// No browser registered (N2): the hold phrase comes at once.
	started:=time.tick_now()
	resp:=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(resp.body,"decryption_unavailable: your cloud bridge cannot take new work right now"),"hold phrase: %s",resp.body)
	testing.expect(t,p.probes==1 && p.calls==1,"one probe, then no more waiting")
	testing.expect(t,elapsed<time.Second,"no browser: no window to keep")
	// A registered browser keeps its full window, no longer.
	mcp_test_register_browser(t,f)
	p.calls,p.probes=0,0
	started=time.tick_now()
	resp=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	elapsed=time.tick_since(started)
	testing.expectf(t,strings.contains(resp.body,"decryption_unavailable: your cloud bridge cannot take new work right now"),"hold phrase: %s",resp.body)
	testing.expect(t,p.probes==1 && p.calls==1,"one probe, then no more waiting")
	testing.expect(t,elapsed>=3*time.Second && elapsed<6*time.Second,"the browser keeps its full window, no longer")
}

@(test)
test_m0_browser_answer_wins_while_the_bridge_wakes :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Wake_Test{waiting=true,browser=true,probe_hint="your cloud bridge is starting; retry in a few seconds"}
	kr:=mcp_wake_fixture(t,f,&p);defer vault.keyring_wipe(&kr)
	mcp_test_register_browser(t,f)
	resp:=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	testing.expectf(t,strings.contains(resp.body,"worker secret title"),"browser answer: %s",resp.body)
	testing.expect(t,p.calls==1,"no fresh bridge job after the browser answered")
}

// REQ-NMU-4 (incident U2): the own bridge fails, the cloud bridge wakes, and a FRESH
// job (new request id, generation and digest, a valid signed deadline) reaches it. The
// route record carries the failed bridge from the first attempt to the fresh one, so
// the seam can skip it; the reply is the one the fresh job's bridge produced.
mcp_nmu4_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	p:=(^MCP_Wake_Test)(ctx);p.calls+=1
	if p.calls==1 {
		p.first_id=strings.clone(job.request_id,context.temp_allocator)
		_=mcp.bridge_route_add(route,"brg_l") // the own bridge was sent the job and failed
		return "",false,"your cloud bridge is starting; retry in a few seconds"
	}
	p.saw_tried=mcp.bridge_route_tried(route,"brg_l")
	_=mcp.bridge_route_add(route,"brg_r")
	p.fresh_id=strings.clone(job.request_id,context.temp_allocator)
	r,ok:=mcp_device_test_transform_inner(&p.op,job)
	return r,ok,""
}
mcp_nmu4_wait :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(bool,bool,string) {
	p:=(^MCP_Wake_Test)(ctx);p.probes+=1
	if mcp.bridge_route_tried(route,"brg_l") && p.probes>=p.ready_after do return true,false,""
	return false,true,"your cloud bridge is starting; retry in a few seconds"
}
@(test)
test_nmu4_own_bridge_fails_then_the_cloud_bridge_answers_a_fresh_job :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	p:=MCP_Wake_Test{ready_after=4}
	kr:=mcp_wake_fixture(t,f,&p);defer vault.keyring_wipe(&kr)
	f.h.bridge_transform=mcp_nmu4_transform;f.h.bridge_wait=mcp_nmu4_wait
	started:=time.tick_now()
	resp:=mcp_control_request(&f.h,f.token,MCP_WAKE_BODY)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(resp.body,"worker secret title") && !strings.contains(resp.body,"decryption_unavailable"),"served by the cloud bridge: %s",resp.body)
	testing.expect_value(t,p.calls,2)
	testing.expect(t,p.saw_tried,"the fresh attempt knew the own bridge had failed")
	// Served means the fresh job passed control_job_verify (new digest, deadline inside
	// the signed bound) with the bridge's keyring.
	testing.expect(t,p.first_id!="" && p.fresh_id!="" && p.first_id!=p.fresh_id,"a fresh request id, not the failed job")
	testing.expect(t,elapsed<MCP_WAKE_WAIT,"inside the wake bound")
	for slot in f.h.workers.slots do testing.expect(t,!slot.active && slot.job=="" && slot.result=="")
}
