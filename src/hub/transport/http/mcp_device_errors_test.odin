package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import auth "odin_test:hub/service/auth"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// A bridge seam that "sends" the job to one bridge and gets no answer, or a signed
// refusal (the app records it in route, as mcp_bridge_scan does).
@(private="file")
Silent_Bridge :: struct {refusal:vault.Control_Refusal_Reason,refuse:bool,calls:int}
@(private="file")
silent_bridge :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	b:=(^Silent_Bridge)(ctx);b.calls+=1
	_ = mcp.bridge_route_add(route,"brg_silent")
	route.kind,route.reason=.Local,.Failed
	route.refused=b.refuse
	if b.refuse do route.refusal,route.reason=b.refusal,.Refused
	return "",false,""
}
@(private="file")
device_call :: proc(f:^MCP_Control_Fixture,tool,arguments:string)->string {
	return mcp_control_request(&f.h,f.token,strings.concatenate({`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"`,tool,`","arguments":`,arguments,`}}`},context.temp_allocator)).body
}

// REQ-NMU-5/6 (incident U1): a device read names what happened.
@(test)
test_nmu5_device_read_names_timeout_refusal_and_job_limit :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	b:Silent_Bridge
	f.h.bridge_ctx=&b;f.h.bridge_transform=silent_bridge
	chain:=`{"chain_id":"chain_fixture"}`
	body:=device_call(f,"chains.get",chain)
	testing.expectf(t,strings.contains(body,mcp.MCP_DEVICE_TIMEOUT) && b.calls==1,"timeout: %s",body)
	b.refuse,b.refusal=true,.Vault_Locked
	body=device_call(f,"chains.get",chain)
	testing.expectf(t,strings.contains(body,"bridge_refused:vault_locked: your Ninjy bridge's vault is locked; unlock Ninjy on that machine, then retry"),"refused: %s",body)
	// No bridge and no browser: no_eligible_device (not a bare decryption_unavailable).
	f.h.bridge_transform=nil
	body=device_call(f,"chains.get",chain)
	testing.expectf(t,strings.contains(body,mcp.MCP_NO_ELIGIBLE_DEVICE),"none: %s",body)
	// Every slot this owner may hold is taken: owner_job_limit at once.
	owner:=f.state.vector.request.owner
	for i in 0..<mcp.WORKER_OWNER_JOB_MAX do testing.expect(t,mcp.worker_begin(&f.h.workers,{owner=owner,request_id=strings.concatenate({"req_busy_",string([]u8{'a'+u8(i)})}),generation="gen",deadline_ms=max(i64)}))
	started:=time.tick_now()
	body=device_call(f,"chains.get",chain)
	testing.expectf(t,strings.contains(body,mcp.MCP_OWNER_JOB_LIMIT) && time.tick_since(started)<time.Second,"limit: %s",body)
	for i in 0..<mcp.WORKER_OWNER_JOB_MAX do mcp.worker_end(&f.h.workers,strings.concatenate({"req_busy_",string([]u8{'a'+u8(i)})}),"gen")
	for slot in f.h.workers.slots do testing.expect(t,!slot.active)
}

// N2 (F6 observation): with no live browser registration, a failed non-recall
// device read ends at once instead of holding the 4 s browser window open.
@(test)
test_nmu_n2_failed_device_read_without_a_browser_fails_at_once :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	b:Silent_Bridge
	chain:=`{"chain_id":"chain_fixture"}`
	// No bridge online at all.
	started:=time.tick_now()
	body:=device_call(f,"chains.get",chain)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(body,mcp.MCP_NO_ELIGIBLE_DEVICE) && elapsed<500*time.Millisecond,"no bridge: %v %s",elapsed,body)
	// The only bridge refuses (signed refusal).
	f.h.bridge_ctx=&b;f.h.bridge_transform=silent_bridge
	b.refuse,b.refusal=true,.Not_Verified
	started=time.tick_now()
	body=device_call(f,"chains.get",chain)
	elapsed=time.tick_since(started)
	testing.expectf(t,strings.contains(body,"bridge_refused:not_verified") && b.calls==1 && elapsed<500*time.Millisecond,"refused: %v %s",elapsed,body)
	// The only bridge stays silent (its own dispatch wait is the seam's, here none).
	b.refuse=false
	started=time.tick_now()
	body=device_call(f,"chains.get",chain)
	elapsed=time.tick_since(started)
	testing.expectf(t,strings.contains(body,mcp.MCP_DEVICE_TIMEOUT) && elapsed<500*time.Millisecond,"silent: %v %s",elapsed,body)
	for slot in f.h.workers.slots do testing.expect(t,!slot.active)
}

// N2: while a browser of the owner is registered the window is kept (it could
// still answer), and it closes as soon as that registration ends.
@(test)
test_nmu_n2_a_registered_browser_keeps_the_window_until_it_unregisters :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	owner:=f.state.vector.request.owner
	now,clock_ok:=auth.now_unix_ms(f.h.delegation.auth)
	if !testing.expect(t,clock_ok) do return
	testing.expect(t,mcp.worker_register(&f.h.registrations,owner,"dev_browser_tab","tab_n2",true,now+30000,now))
	chain:=`{"chain_id":"chain_fixture"}`
	started:=time.tick_now()
	body:=device_call(f,"chains.get",chain)
	elapsed:=time.tick_since(started)
	testing.expectf(t,strings.contains(body,mcp.MCP_DEVICE_TIMEOUT_BROWSER) && elapsed>=3500*time.Millisecond && elapsed<6*time.Second,"registered: %v %s",elapsed,body)
	// The registration ends 300 ms into the window: the read stops then, not at 4 s.
	Unregister :: struct {r:^mcp.Worker_Registrations,owner:string,now:i64}
	u:=Unregister{&f.h.registrations,owner,now}
	th:=thread.create_and_start_with_data(&u,proc(data:rawptr) {
		u:=(^Unregister)(data)
		time.sleep(300*time.Millisecond)
		_ = mcp.worker_register(u.r,u.owner,"dev_browser_tab","tab_n2",false,0,u.now)
	})
	started=time.tick_now()
	body=device_call(f,"chains.get",chain)
	elapsed=time.tick_since(started)
	thread.join(th);thread.destroy(th)
	testing.expectf(t,strings.contains(body,mcp.MCP_NO_ELIGIBLE_DEVICE) && elapsed>=250*time.Millisecond && elapsed<2*time.Second,"unregistered: %v %s",elapsed,body)
	for slot in f.h.workers.slots do testing.expect(t,!slot.active)
}

// REQ-NMU-5: recall says "did not answer in time" for a silent or late bridge, and
// "no unlocked bridge online" only when none was found.
@(test)
test_nmu5_recall_timeout_refusal_and_no_bridge_words :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true,#load("../../../../tests/fixtures/mcp_worker_v2.json",string));defer mcp_control_close(f)
	b:Silent_Bridge
	f.h.bridge_ctx=&b;f.h.bridge_transform=silent_bridge
	query:=`{"query":"timeout"}`
	body:=device_call(f,"recall.search",query)
	testing.expectf(t,strings.contains(body,MCP_RECALL_TIMEOUT) && !strings.contains(body,"no unlocked"),"timeout: %s",body)
	b.refuse,b.refusal=true,.Deadline_Passed
	body=device_call(f,"recall.search",query)
	testing.expectf(t,strings.contains(body,MCP_RECALL_TIMEOUT),"late: %s",body)
	b.refusal=.Epoch_Floor
	body=device_call(f,"recall.search",query)
	testing.expectf(t,strings.contains(body,"recall_unavailable: your Ninjy bridge has not caught up with a vault key change"),"refused: %s",body)
	f.h.bridge_transform=nil
	body=device_call(f,"recall.search",query)
	testing.expectf(t,strings.contains(body,"no unlocked Ninjy bridge that can search is online"),"none: %s",body)
	// The texts themselves (hosted gating is unchanged: view.mode != "device").
	testing.expect_value(t,MCP_RECALL_HOSTED,"recall_unavailable: this connection uses hosted decryption; search needs device decryption: reconnect without 'Allow hosted decryption'")
	testing.expect_value(t,mcp_recall_error(mcp.MCP_OWNER_JOB_LIMIT),"recall_unavailable: too many of your requests are already waiting for your devices; retry in a few seconds")
	testing.expect_value(t,mcp_recall_error("decryption_unavailable"),MCP_RECALL_UNAVAILABLE)
}

// REQ-NMU-5/6: a refusal is taken only when the job's trusted bridge device signed
// it over the hub's own job; a browser device, another device or a bad signature
// is ignored.
@(test)
test_nmu5_refusal_needs_the_trusted_bridge_signature :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {now_ms:i64,device_id,bridge_device_id:string,job:vault.Control_Job}
	if !testing.expect(t,json.unmarshal_string(#load("../../../../tests/fixtures/mcp_worker_v1.json",string),&v,.JSON)==nil) do return
	r:=vault.Control_Refusal{request_id=v.job.request_id,generation=v.job.generation,digest=v.job.digest,deadline_ms=v.job.deadline_ms,device_id=v.bridge_device_id,reason="vault_locked",signature=`{"alg":"ecdsa-p256-sha256","sig":"`+"00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"+`"}`}
	_,ok:=mcp_verify_refusal(v.job,r,v.bridge_device_id);testing.expect(t,!ok,"forged signature")
	browser:=r;browser.device_id=v.device_id
	_,ok=mcp_verify_refusal(v.job,browser,v.device_id);testing.expect(t,!ok,"a browser device never refuses")
	_,ok=mcp_verify_refusal(v.job,r,v.device_id);testing.expect(t,!ok,"device mismatch")
	word:=r;word.reason="vault locked at /Users/me"
	_,ok=mcp_verify_refusal(v.job,word,v.bridge_device_id);testing.expect(t,!ok,"free text")
}
