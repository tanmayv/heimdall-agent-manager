package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

// The hub gets no answer to a refused job and only reports that decryption is
// unavailable, so the reason goes to the bridge's own log. Fixed words only.
bridge_mcp_refused :: proc(reason:string) {
	fmt.eprintln("mcp: connector request refused:",reason)
}

// bridge_mcp_job_refusal names why this bridge must not run job, or "" to run it.
// The connector's address (<ui_origin>/api/v1/mcp) can be on another host than the
// hub API this bridge connects to, and neither can be derived from the other. What
// binds the address is the consent: an approved device of the pinned account root
// signed it, and control_job_verify checks that it names exactly job.resource.
bridge_mcp_job_refusal :: proc(job:vault.Control_Job,owner,device,hub_url:string,kr:^vault.Vault_Keyring,root:^vault.Root_Pin,now:i64)->string {
	resource,resource_ok:=bridge_hub_canonical_base(job.resource,context.temp_allocator)
	if !resource_ok do return "resource_address"
	resource_origin,origin_ok:=bridge_hub_pair_origin(job.resource,context.temp_allocator)
	if !origin_ok || resource!=strings.concatenate({resource_origin,"/api/v1/mcp"},context.temp_allocator) do return "resource_address"
	if !strings.has_prefix(resource,"https://") {
		// Plain HTTP only for a development hub that serves both.
		hub_origin,hub_ok:=bridge_hub_pair_origin(hub_url,context.temp_allocator)
		if !hub_ok || hub_origin!=resource_origin do return "resource_address"
	}
	if !vault.control_job_verify(job,owner,job.resource,device,kr,now,root) do return "not_verified"
	return ""
}

bridge_mcp_transform :: proc(conn:^ws.Connection,text:string) {
	input:struct {command_id:string,job:vault.Control_Job}
	// Same bound as the dispatcher: 1 MiB for every job except artifact bundle
	// seal/download jobs (BRIDGE_DISPATCH_MCP_LARGE_BYTES_LIMIT, checked again per
	// operation/tool by control_job_verify).
	if len(text)>BRIDGE_DISPATCH_MCP_LARGE_BYTES_LIMIT || json.unmarshal_string(text,&input,.JSON,context.temp_allocator)!=nil do return
	// Decode creates a second copy of a create payload; wipe both request copies.
	defer if input.job.payload!="" do crypto.zero_explicit(raw_data(input.job.payload),len(input.job.payload))
	if input.command_id!=input.job.request_id do return
	kr,unlocked:=bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked {bridge_mcp_refused("vault_locked");return}
	floor,floor_status:=keystore_read_epoch_floor(bridge_config.daemon_id)
	if floor_status!=.Found || !floor.root.set || epoch_floor_check(&floor,bridge_config.daemon_id,&kr)!=.None {bridge_mcp_refused("epoch_floor");return}
	owner:=bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	public:=bridge_identity_public_key_hex(bridge_config.daemon_id)
	device,valid:=vault.device_id_from_sign_pub(public,context.temp_allocator)
	if !valid {bridge_mcp_refused("bridge_identity");return}
	now:=time.to_unix_nanoseconds(time.now())/1_000_000
	if refusal:=bridge_mcp_job_refusal(input.job,owner,device,bridge_config.daemon_url,&kr,&floor.root,now);refusal!="" {bridge_mcp_refused(refusal);return}
	result:string
	ok:bool
	if input.job.operation==vault.CONTROL_RECALL_OPERATION {result,ok=bridge_mcp_recall(input.job,owner,&bridge_task_chain_search_state)} else {result,ok=vault.control_job_transform(input.job,&kr)}
	defer if result!="" do crypto.zero_explicit(raw_data(result),len(result))
	if !ok {bridge_mcp_refused("transform_failed");return}
	if time.to_unix_nanoseconds(time.now())/1_000_000>=input.job.deadline_ms {bridge_mcp_refused("deadline_passed");return}
	// Identity belongs to this enrolled bridge; sign only this domain-separated
	// request/digest/generation/deadline/result binding, never caller arbitrary text.
	statement:=vault.control_reply_statement(input.job,device,result)
	signature,encoded:=bridge_mcp_sign_result(bridge_config.daemon_id,statement)
	if !encoded do return
	reply:=vault.Control_Reply{request_id=input.job.request_id,generation=input.job.generation,digest=input.job.digest,device_id=device,result=result,signature=signature,deadline_ms=input.job.deadline_ms}
	frame,err:=json.marshal(struct {type,command_id:string,reply:vault.Control_Reply}{"mcp_transform_result",input.command_id,reply},allocator=context.temp_allocator)
	if err!=nil do return
	defer crypto.zero_explicit(raw_data(frame),len(frame))
	_ = bridge_hub_send(conn,string(frame))
}
