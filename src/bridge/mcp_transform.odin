package main

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

// The reason goes to the bridge's own log (fixed words only) and, when this bridge
// can sign for the job, to the hub as a signed mcp_transform_refused frame
// (REQ-NMU-5/6), so the user is told why instead of waiting for a timeout.
bridge_mcp_refused :: proc(reason:string) {
	fmt.eprintln("mcp: connector request refused:",reason)
}
bridge_mcp_refuse :: proc(conn:^ws.Connection,command_id:string,job:vault.Control_Job,device:string,reason:vault.Control_Refusal_Reason) {
	bridge_mcp_refused(vault.CONTROL_REFUSAL_REASON_TEXT[reason])
	if device=="" do return
	statement:=vault.control_refusal_statement(job,device,reason)
	signature,signed:=bridge_mcp_sign_refusal(bridge_config.daemon_id,statement)
	if !signed do return
	frame,ok:=bridge_mcp_refusal_frame(command_id,job,device,reason,signature)
	if ok do _ = bridge_hub_send(conn,frame)
}
// bridge_mcp_refusal_frame builds the frame: public job ids, the device, the fixed
// word and the signature, nothing else. Only id-shaped job ids are echoed (a
// malformed job gets no frame); the hub still checks every field against its job.
bridge_mcp_refusal_frame :: proc(command_id:string,job:vault.Control_Job,device:string,reason:vault.Control_Refusal_Reason,signature:string)->(string,bool) {
	if command_id!=job.request_id || job.request_id=="" || job.generation=="" || !vault.valid_id_value(job.request_id) || !vault.valid_id_value(job.generation) || len(job.request_id)>128 || len(job.generation)>128 || len(job.digest)>128 do return "",false
	refusal:=vault.Control_Refusal{request_id=job.request_id,generation=job.generation,digest=job.digest,device_id=device,reason=vault.CONTROL_REFUSAL_REASON_TEXT[reason],signature=signature,deadline_ms=job.deadline_ms}
	frame,err:=json.marshal(struct {type,command_id:string,refusal:vault.Control_Refusal}{"mcp_transform_refused",command_id,refusal},allocator=context.temp_allocator)
	if err!=nil do return "",false
	return string(frame),true
}

// bridge_mcp_job_refusal names why this bridge must not run job, or "" to run it.
// The connector's address (<ui_origin>/api/v1/mcp) can be on another host than the
// hub API this bridge connects to, and neither can be derived from the other. What
// binds the address is the consent: an approved device of the pinned account root
// signed it, and control_job_verify checks that it names exactly job.resource.
bridge_mcp_job_refusal :: proc(job:vault.Control_Job,owner,device,hub_url:string,kr:^vault.Vault_Keyring,root:^vault.Root_Pin,now:i64,dir_cache:^vault.Directory_Verify_Cache=nil,cache_binding:u64=0)->string {
	resource,resource_ok:=bridge_hub_canonical_base(job.resource,context.temp_allocator)
	if !resource_ok do return "resource_address"
	resource_origin,origin_ok:=bridge_hub_pair_origin(job.resource,context.temp_allocator)
	if !origin_ok || resource!=strings.concatenate({resource_origin,"/api/v1/mcp"},context.temp_allocator) do return "resource_address"
	if !strings.has_prefix(resource,"https://") {
		// Plain HTTP only for a development hub that serves both.
		hub_origin,hub_ok:=bridge_hub_pair_origin(hub_url,context.temp_allocator)
		if !hub_ok || hub_origin!=resource_origin do return "resource_address"
	}
	// Said apart from not_verified: a job that waited past its signed deadline is a
	// timing problem the user can retry, not a consent problem (incident U1).
	if job.deadline_ms<=now do return "deadline_passed"
	if !vault.control_job_verify(job,owner,job.resource,device,kr,now,root,dir_cache,cache_binding) do return "not_verified"
	return ""
}

// Verified state reused across MCP jobs (REQ-NMU-3). Both caches are tagged with
// the keystore generation (keystore_common.odin), which moves on every lock,
// unlock, key rotation and epoch-floor write, so any of those re-reads and
// re-verifies. The directory cache is also keyed by the snapshot's digest, head
// hash, version and epoch, so a new head always verifies in full. The keyring
// itself is already the mlock'd per-unlock memory copy (keystore_read_vault_keyring);
// it, the epoch-floor check and the directory-keyring check run on every job.
bridge_mcp_directory_cache: vault.Directory_Verify_Cache
Bridge_Mcp_Floor_Cache :: struct {
	mu: sync.Mutex,
	set: bool,
	generation: u64,
	floor: Epoch_Floor,
	hits, misses: u64,
}
bridge_mcp_floor_cache: Bridge_Mcp_Floor_Cache

// bridge_mcp_read_epoch_floor returns the stored epoch floor, from the cache when
// the keystore has not changed since it was read (one OS keystore read per change
// instead of one per job). Only a .Found floor is cached.
bridge_mcp_read_epoch_floor :: proc(cache:^Bridge_Mcp_Floor_Cache,bridge_id:string,generation:u64)->(Epoch_Floor,Keystore_Read_Status) {
	sync.mutex_lock(&cache.mu)
	if cache.set && cache.generation==generation {
		cache.hits+=1
		floor:=cache.floor
		sync.mutex_unlock(&cache.mu)
		return floor,.Found
	}
	cache.misses+=1
	sync.mutex_unlock(&cache.mu)
	floor,status:=keystore_read_epoch_floor(bridge_id)
	if status!=.Found do return floor,status
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	cache.set,cache.generation,cache.floor=true,generation,floor
	return floor,status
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
	// Before any keystore read: see g_keystore_generation.
	// The identity signs refusals too, so it is read first: a locked vault is still
	// reported to the hub. Without an identity nothing can be signed (log only).
	public:=bridge_identity_public_key_hex(bridge_config.daemon_id)
	device,valid:=vault.device_id_from_sign_pub(public,context.temp_allocator)
	if !valid {bridge_mcp_refused("bridge_identity");return}
	generation:=keystore_generation()
	kr,unlocked:=bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	if !unlocked {bridge_mcp_refuse(conn,input.command_id,input.job,device,.Vault_Locked);return}
	floor,floor_status:=bridge_mcp_read_epoch_floor(&bridge_mcp_floor_cache,bridge_config.daemon_id,generation)
	if floor_status!=.Found || !floor.root.set || epoch_floor_check(&floor,bridge_config.daemon_id,&kr)!=.None {bridge_mcp_refuse(conn,input.command_id,input.job,device,.Epoch_Floor);return}
	owner:=bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	now:=time.to_unix_nanoseconds(time.now())/1_000_000
	if refusal:=bridge_mcp_job_refusal(input.job,owner,device,bridge_config.daemon_url,&kr,&floor.root,now,&bridge_mcp_directory_cache,generation);refusal!="" {
		reason,known:=vault.control_refusal_reason(refusal)
		if known {bridge_mcp_refuse(conn,input.command_id,input.job,device,reason)} else {bridge_mcp_refused(refusal)}
		return
	}
	result:string
	ok:bool
	if input.job.operation==vault.CONTROL_RECALL_OPERATION {result,ok=bridge_mcp_recall(input.job,owner,&bridge_task_chain_search_state)} else {result,ok=vault.control_job_transform(input.job,&kr)}
	defer if result!="" do crypto.zero_explicit(raw_data(result),len(result))
	if !ok {bridge_mcp_refuse(conn,input.command_id,input.job,device,.Transform_Failed);return}
	if time.to_unix_nanoseconds(time.now())/1_000_000>=input.job.deadline_ms {bridge_mcp_refuse(conn,input.command_id,input.job,device,.Deadline_Passed);return}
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
