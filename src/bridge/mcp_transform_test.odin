package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

@(test)
test_mcp_dispatch_never_caches_plaintext_worker_results :: proc(t:^testing.T) {
	old_worker:=bridge_dispatch_workers[0]
	old_outputs,old_claims:=bridge_dispatch_outputs,bridge_dispatch_claims
	old_bytes,old_cost,old_owned:=bridge_dispatch_outbox_bytes,bridge_dispatch_queued_cost,bridge_dispatch_owned_bytes
	old_metrics:=bridge_dispatch_metrics
	defer {
		for output in bridge_dispatch_outputs do delete(output.text,runtime.default_allocator())
		delete(bridge_dispatch_outputs)
		for claim in bridge_dispatch_claims {delete(claim.command_id,runtime.default_allocator());delete(claim.result_json,runtime.default_allocator())}
		delete(bridge_dispatch_claims)
		bridge_dispatch_workers[0]=old_worker;bridge_dispatch_outputs=old_outputs;bridge_dispatch_claims=old_claims
		bridge_dispatch_outbox_bytes=old_bytes;bridge_dispatch_queued_cost=old_cost;bridge_dispatch_owned_bytes=old_owned;bridge_dispatch_metrics=old_metrics
	}
	bridge_dispatch_outputs=make([dynamic]Bridge_Dispatch_Output,runtime.default_allocator())
	bridge_dispatch_claims=make([dynamic]Bridge_Dispatch_Claim,runtime.default_allocator())
	bridge_dispatch_outbox_bytes=0;bridge_dispatch_queued_cost=0;bridge_dispatch_owned_bytes=0
	worker:=&bridge_dispatch_workers[0]
	worker^={current_command_id=strings.clone("mcp_fixture",runtime.default_allocator()),current_generation=3}
	append(&bridge_dispatch_claims,Bridge_Dispatch_Claim{command_id=strings.clone("mcp_fixture",runtime.default_allocator()),state=.Running})
	testing.expect(t,bridge_command_worker_capture_send(&worker.sink_conn,`{"type":"mcp_transform_result","reply":{"result":"private reply"}}`))
	testing.expect(t,worker.last_result=="" && len(bridge_dispatch_outputs)==1 && bridge_dispatch_outputs[0].sensitive)
	job:=Bridge_Dispatch_Job{text=strings.clone("private request",runtime.default_allocator()),command_id=strings.clone("mcp_fixture",runtime.default_allocator()),command_type=strings.clone("mcp_transform",runtime.default_allocator())}
	bridge_command_dispatch_finish(worker,&job)
	testing.expect(t,bridge_dispatch_claims[0].state==.Completed && bridge_dispatch_claims[0].result_json=="")
	closed:ws.Connection
	bridge_command_dispatch_drain(&closed,3)
	testing.expect_value(t,len(bridge_dispatch_outputs),0)
	testing.expect_value(t,bridge_dispatch_outbox_bytes,0)
}

// A hub serves its API and its UI, which names the connector, on different hosts.
@(test)
test_mcp_job_names_the_connector_address_not_the_hub_api :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {now_ms:i64,keyring_hex,bridge_device_id:string,job:vault.Control_Job}
	if !testing.expect(t,json.unmarshal_string(#load("../../tests/fixtures/mcp_worker_v2.json",string),&v,.JSON)==nil) do return
	raw:=make([]byte,len(v.keyring_hex)/2)
	testing.expect(t,vault.hex_decode_into(raw,v.keyring_hex))
	kr,parsed:=vault.keyring_parse(raw,v.job.owner)
	defer vault.keyring_wipe(&kr)
	dir,verified:=vault.directory_verify(v.job.directory)
	if !testing.expect(t,parsed && verified) do return
	root:=dir.ever_approved[dir.root_device_id]
	pin,pinned:=vault.root_pin_from_hex(dir.root_device_id,root.sign_alg,dir.root_public_key)
	testing.expect(t,pinned)

	for hub in ([]string{"https://hub.example","https://api.other.example","http://127.0.0.1:8081"}) {
		testing.expect_value(t,bridge_mcp_job_refusal(v.job,v.job.owner,v.bridge_device_id,hub,&kr,&pin,v.now_ms),"")
	}
	// Another address than the one the user's device signed is refused, even with a
	// digest the hub recomputed.
	bad:=v.job;bad.resource="https://api.other.example/api/v1/mcp";bad.digest=vault.control_job_digest(bad)
	testing.expect_value(t,bridge_mcp_job_refusal(bad,bad.owner,v.bridge_device_id,"https://api.other.example",&kr,&pin,v.now_ms),"not_verified")
	for resource in ([]string{"","http://hub.example/api/v1/mcp","https://hub.example/api/v1/other","https://hub.example/x/api/v1/mcp","https://hub.example/api/v1/mcp?a=b"}) {
		bad.resource=resource;bad.digest=vault.control_job_digest(bad)
		testing.expect_value(t,bridge_mcp_job_refusal(bad,bad.owner,v.bridge_device_id,"https://api.other.example",&kr,&pin,v.now_ms),"resource_address")
	}
	pin.sign_pub[1]~=1
	testing.expect_value(t,bridge_mcp_job_refusal(v.job,v.job.owner,v.bridge_device_id,"https://hub.example",&kr,&pin,v.now_ms),"not_verified")
}
