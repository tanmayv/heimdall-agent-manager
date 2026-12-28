package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:time"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

@(private="file")
Recall_Bridge :: struct {keyring:vault.Vault_Keyring,device_id:string,calls:int,result,hint:string,kinds:string,browser_got_it:bool,h:^MCP_Control_Handlers}
@(private="file")
recall_bridge :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	b:=(^Recall_Bridge)(ctx);b.calls+=1
	if !vault.control_job_verify(job,"usr_mcp_worker_fixture","https://hub.example/api/v1/mcp",b.device_id,&b.keyring,1793430000000) do return "",false,""
	request,ok:=vault.control_recall_request(job)
	if !ok do return "",false,""
	b.kinds=strings.join(request.kinds,",",context.temp_allocator)
	// A polling browser is never handed a recall job.
	_,b.browser_got_it=mcp.worker_take(&b.h.workers,job.owner,"dev_browser",1793430000000)
	return b.result,b.result!="",b.hint
}
@(private="file")
recall_call :: proc(f:^MCP_Control_Fixture,arguments:string)->string {
	return mcp_control_request(&f.h,f.token,strings.concatenate({`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"recall.search","arguments":`,arguments,`}}`},context.temp_allocator)).body
}

@(test)
test_mcp_recall_search_asks_a_bridge_within_the_grant :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	// Its grant reads tasks and artifacts, not memories.
	vector:=#load("../../../../tests/fixtures/mcp_worker_v2.json",string)
	f:=mcp_control_fixture(t,true,vector);defer mcp_control_close(f)
	v:struct {keyring_hex,bridge_device_id:string}
	testing.expect(t,json.unmarshal_string(vector,&v,.JSON,context.temp_allocator)==nil)
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);testing.expect(t,vault.hex_decode_into(bytes,v.keyring_hex))
	kr,ok:=vault.keyring_parse(bytes,f.state.vector.request.owner);testing.expect(t,ok);defer vault.keyring_wipe(&kr)
	b:=Recall_Bridge{keyring=kr,device_id=v.bridge_device_id,h=&f.h};defer vault.keyring_wipe(&b.keyring)
	f.h.bridge_ctx=&b;f.h.bridge_transform=recall_bridge
	listed:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	testing.expect(t,strings.contains(listed.body,`"anthropic/alwaysLoad":true`),"tools/list keeps _meta")
	testing.expect(t,strings.contains(listed.body,`"recall.search"`))

	b.result=strings.clone(`{"items":[{"kind":"decision","id":"dec_1","title":"Timeout","excerpt":"rejected 30 seconds","chain_id":"chain_a","task_id":"task_a"}],"warnings":["semantic_unavailable"]}`)
	body:=recall_call(f,`{"query":"why did we reject the timeout"}`)
	testing.expect(t,strings.contains(body,"rejected 30 seconds") && strings.contains(body,"semantic_unavailable"),body)
	testing.expect_value(t,b.kinds,"chain,task,comment")
	testing.expect(t,!b.browser_got_it,"a browser took a recall job")

	// Not granted, and malformed: refused before any bridge is asked.
	calls:=b.calls
	body=recall_call(f,`{"query":"timeout","kinds":["memory"]}`)
	testing.expect(t,strings.contains(body,"permission_denied"),body)
	for kind in ([]string{"message","topic"}) do testing.expect(t,strings.contains(recall_call(f,strings.concatenate({`{"query":"timeout","kinds":["`,kind,`"]}`})),"permission_denied"),kind)
	for bad in ([]string{`{}`,`{"query":" x "}`,`{"query":"timeout","kinds":["shell"]}`,`{"query":"timeout","kinds":["task","task"]}`,`{"query":"timeout","kinds":[]}`,`{"query":"timeout","limit":21}`,`{"query":"timeout","chain_id":"task_a"}`,`{"query":"timeout","scopes":"all"}`}) {
		body=recall_call(f,bad)
		testing.expect(t,strings.contains(body,"-32602") && strings.contains(body,"invalid_arguments"),body)
	}
	testing.expect_value(t,b.calls,calls)

	// A result outside what was asked is not passed on.
	b.result=strings.clone(`{"items":[{"kind":"memory","id":"mem_1","title":"Private","excerpt":"private memory"}],"warnings":[]}`)
	body=recall_call(f,`{"query":"timeout"}`)
	testing.expect(t,strings.contains(body,"recall_unavailable") && !strings.contains(body,"private memory"),body)

	// No bridge can answer: say so at once with the way on; no browser is waited for.
	b.result=""
	started:=time.tick_now()
	body=recall_call(f,`{"query":"timeout"}`)
	testing.expect(t,strings.contains(body,"recall_unavailable") && strings.contains(body,"use chains.list, tasks.list and tasks.get instead"),body)
	testing.expect(t,time.tick_since(started)<2*time.Second)
	b.hint="your cloud bridge is starting; retry in about 30 seconds"
	body=recall_call(f,`{"query":"timeout"}`)
	testing.expect(t,strings.contains(body,"recall_unavailable: your cloud bridge is starting"),body)
	for slot in f.h.workers.slots do testing.expect(t,!slot.active)
}

// REQ-NMU-4: the connected cloud bridge lacks mcp_recall_v1 (an older image): the
// probe says so, and the recall answers at once with the update phrase instead of
// waiting up to MCP_WAKE_WAIT for a bridge that can never search.
@(private="file")
recall_outdated_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	(^Recall_Bridge)(ctx).calls+=1
	return "",false,(^Recall_Bridge)(ctx).hint
}
@(private="file")
recall_outdated_wait :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(bool,bool,string) {
	(^Recall_Bridge)(ctx).calls+=100
	return false,false,"your cloud bridge needs an update before it can do this"
}
@(test)
test_nmu4_recall_with_an_outdated_cloud_bridge_answers_at_once :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	vector:=#load("../../../../tests/fixtures/mcp_worker_v2.json",string)
	f:=mcp_control_fixture(t,true,vector);defer mcp_control_close(f)
	b:=Recall_Bridge{h=&f.h,hint="your cloud bridge is connected but not ready to decrypt yet; retry shortly"}
	f.h.bridge_ctx=&b;f.h.bridge_transform=recall_outdated_transform;f.h.bridge_wait=recall_outdated_wait
	started:=time.tick_now()
	body:=recall_call(f,`{"query":"timeout"}`)
	testing.expect(t,strings.contains(body,"recall_unavailable: your cloud bridge needs an update before it can do this"),body)
	testing.expect(t,b.calls==101,"one transform, one probe")
	testing.expect(t,time.tick_since(started)<2*time.Second,"no wake wait")
	for slot in f.h.workers.slots do testing.expect(t,!slot.active)
}
