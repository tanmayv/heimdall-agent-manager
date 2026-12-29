package app

import "core:crypto"
import "core:encoding/json"
import "core:time"
import contracts "odin_test:contracts"
import bridge "odin_test:hub/service/bridge"
import br "odin_test:hub/service/bridge_runtime"
import mcp "odin_test:hub/service/mcp"
import project "odin_test:hub/service/project"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import remote_bridge_service "odin_test:hub/service/remote_bridge"
import vault "odin_test:lib/vault"
import jsonx "odin_test:lib/jsonx"

// mcp_bridge_transform sends a device job to ONE eligible bridge, the owner's own
// (local) bridges first and the remote bridge last (C7b, plan
// docs/plans/c7-mcp-remote-increments.md §3.2). With no eligible bridge and a remote
// bridge record, it asks C7a's ensure_started (a sleeping bridge is started) and returns
// at once with a fixed hint phrase (§3.3): it never waits, so the device fallback keeps
// its full window. The device job then waits for a waking bridge through
// mcp_bridge_wait (P-cloud4 M0) and sends it a fresh job. Verification of the result
// is the caller's, unchanged.
mcp_bridge_transform :: proc(ctx:rawptr,job:vault.Control_Job)->(string,bool,string) {
	g:=(^App_Graph)(ctx)
	result,ok,found,has_remote,listed:=mcp_bridge_scan(g,job,true)
	if !listed do return "",false,""
	if found do return result,ok,""
	if !has_remote do return "",false,""
	// No eligible bridge: tell the user why, and start a sleeping remote bridge.
	st,serr:=remote_bridge_ensure_started(g,domain.User_ID(job.owner))
	if serr.code!=.None do return "",false,""
	return "",false,mcp_bridge_hint(st.kind, st.failure)
}

// mcp_bridge_wait is the device job's wake probe (P-cloud4 M0, REQ-CLD-20). It has no
// side effect: no dispatch, no start (the transform above already asked for one) and
// never a hold cleared. ready = some bridge is eligible for job now; waiting = the
// owner's cloud bridge is starting or connected but not yet eligible (worth waiting
// for); hint = the fixed phrase for its current status.
mcp_bridge_wait :: proc(ctx:rawptr,job:vault.Control_Job)->(ready:bool,waiting:bool,hint:string) {
	g:=(^App_Graph)(ctx)
	_,_,found,has_remote,listed:=mcp_bridge_scan(g,job,false)
	if !listed do return false,false,""
	if found do return true,false,""
	if !has_remote do return false,false,""
	st,serr:=remote_bridge_service.start_preview(&g.remote_bridges,domain.User_ID(job.owner),&g.remote_worker,.After_Backoff)
	if serr.code!=.None do return false,false,""
	return false,st.kind==.Starting || st.kind==.Ready,mcp_bridge_hint(st.kind, st.failure)
}

// mcp_bridge_scan walks the owner's bridges, local first and the remote one last, and
// stops at the first eligible one: with dispatch it sends job there and answers its
// result. found = an eligible bridge exists; has_remote = the owner has a remote
// bridge record; listed = false if the bridge list could not be read.
@(private="file")
mcp_bridge_scan :: proc(g:^App_Graph,job:vault.Control_Job,dispatch:bool)->(result:string,ok,found,has_remote,listed:bool) {
	all,err:=bridge.list_bridges(&g.bridges,mcp.control_auth(job.owner))
	if err.code!=.None do return "",false,false,false,false
	defer {for &b in all do domain.bridge_destroy(&b);delete(all)}
	// The remote bridge is the one the owner's lifecycle record names.
	listed=true
	rec,rfound,rerr:=iface.remote_bridge_get(g.remote_bridges.repo,domain.User_ID(job.owner))
	has_remote=rfound && rerr.code==.None
	remote_id:=rec.bridge_id if has_remote else ""
	for pass in 0..<2 {
		for b in all {
			// Remote: the bridge the record names, or any bridge whose bridges.kind is
			// remote (plan §3.2: local means kind = local), e.g. an older remote
			// bridge the record no longer names after a re-enrolment.
			is_remote:=remote_id!="" && b.bridge_id==remote_id
			if !is_remote {
				kind,kfound,kerr:=iface.remote_bridge_bridge_kind(g.remote_bridges.repo,b.bridge_id)
				is_remote=kerr.code==.None && kfound && kind=="remote"
			}
			if is_remote!=(pass==1) do continue // pass 0: local bridges; pass 1: the remote one
			// The device and generation the trust check verified are the ones dispatched
			// to: a reconnect in between (a new generation) is refused before the send.
			device,generation,eligible:=mcp_bridge_eligible(g,job,b)
			if !eligible do continue
			if !dispatch do return "",false,true,has_remote,true
			// A connected remote bridge is used here without ensure_started, so C4/C5's
			// admission (shared rules §3: every new remote placement, connected
			// included) must be checked on this path too once it exists: C5.2 wires it
			// (holds), until then admission (C4.1) allows everything.
			send:=mcp_bridge_dispatch_hook if mcp_bridge_dispatch_hook!=nil else mcp_bridge_dispatch
			result,ok=send(g,job,b,device,generation)
			// One candidate only: leave the remaining budget for an unlocked browser.
			return result,ok,true,has_remote,true
		}
	}
	return "",false,false,has_remote,true
}

// Test seam: replaces the send-and-wait step (tests record which bridge was chosen).
// nil in production.
mcp_bridge_dispatch_hook: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge,device:string,generation:int)->(string,bool)

// Fixed hint phrases (plan §3.3): never last_error or Worker text, never "pairing".
MCP_HINT_STARTING :: "your cloud bridge is starting; retry in a few seconds"
MCP_HINT_NOT_READY :: "your cloud bridge is connected but not ready to decrypt yet; retry shortly"
MCP_HINT_DRAINING :: "your cloud bridge is stopping; retry in about a minute"
MCP_HINT_OFF :: "your cloud bridge is turned off; turn it on in Settings"
MCP_HINT_REENROLL :: "your cloud bridge must be set up again in Settings"
MCP_HINT_NOT_CONFIGURED :: "cloud bridges are not available on this hub"
MCP_HINT_START_FAILED :: "your cloud bridge could not start; retry in a minute"
// C4.1's admission refusal (limit, pause, a hold): fixed text, never the reason's detail.
MCP_HINT_REFUSED :: "your cloud bridge cannot take new work right now"
// The owner's plan lacks the cloud bridge (admission plan_required).
MCP_HINT_PLAN_REQUIRED :: "the cloud bridge is part of the Hobbyist plan; upgrade in Settings › Account to use it"

mcp_bridge_hint :: proc(kind:remote_bridge_service.Start_Status_Kind, failure := "")->string {
	if kind == .Refused && failure == remote_bridge_service.ADMISSION_PLAN_REQUIRED do return MCP_HINT_PLAN_REQUIRED
	switch kind {
	case .Off:            return MCP_HINT_OFF
	case .Reenroll:       return MCP_HINT_REENROLL
	case .Not_Configured: return MCP_HINT_NOT_CONFIGURED
	case .Draining:       return MCP_HINT_DRAINING
	case .Ready:          return MCP_HINT_NOT_READY // connected, but not eligible above
	case .Starting:       return MCP_HINT_STARTING
	case .Start_Failed:   return MCP_HINT_START_FAILED
	case .Refused:        return MCP_HINT_REFUSED
	}
	return ""
}

// mcp_bridge_eligible: online, not plan-disabled or pending, advertising
// mcp_transform_v1, with a live generation and unseal identity, and approved as a
// bridge in the job's directory snapshot (unchanged rules).
// Answers the verified device and connection generation (one read feeds both).
@(private="file")
mcp_bridge_eligible :: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge)->(device:string,generation:int,ok:bool) {
	if b.status!=.Online || b.plan_disabled_at!="" || b.enrollment_pending_until!="" do return "",0,false
	features:=jsonx.extract_string_array(b.capabilities_json,"features")
	// A bridge without recall is passed over, so a newer one can still answer.
	needed:=contracts.BRIDGE_FEATURE_MCP_RECALL_V1 if job.operation==vault.CONTROL_RECALL_OPERATION else "mcp_transform_v1"
	supported:=false
	for f in features do if f==needed do supported=true
	for f in features do delete(f)
	delete(features)
	if !supported do return "",0,false
	generation=project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)
	identity,live:=project.bridge_runtime_registry_unseal_identity(&g.bridge_runtime_registry,b.bridge_id,context.temp_allocator)
	if !live || generation==0 do return "",0,false
	// The identity must belong to the generation read above (a reconnect in between
	// would pair an old generation with a new identity).
	if project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)!=generation do return "",0,false
	valid:bool
	device,valid=vault.device_id_from_sign_pub(identity.identity_public_key,context.temp_allocator)
	if !valid do return "",0,false
	// Only a currently approved bridge directory identity may receive the job.
	for d in job.directory.devices do if d.id==device && vault.device_kind_id_is_bridge(d.kind) && d.approved do return device,generation,true
	return "",0,false
}

// mcp_bridge_dispatch sends the job to b's VERIFIED device at the verified connection
// generation (from mcp_bridge_eligible) and waits for its reply. A connection that
// changed since the check (another generation) gets nothing.
mcp_bridge_dispatch :: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge,device:string,generation:int)->(string,bool) {
	if device=="" || generation==0 || project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)!=generation do return "",false
	if !mcp.worker_assign(&g.mcp_control_handlers.workers,job.request_id,job.generation,device,generation) do return "",false
	defer mcp.worker_unclaim(&g.mcp_control_handlers.workers,job.request_id,job.generation,device,mcp_bridge_now_ms())
	command,enc_err:=json.marshal(struct {type,command_id:string,job:vault.Control_Job}{"mcp_transform",job.request_id,job},allocator=context.temp_allocator)
	// 1 MiB for every job except artifact bundle seal/download jobs, which carry
	// base64 of <=15 MiB (vault.control_job_payload_max) plus the job envelope.
	if enc_err!=nil || len(command)>mcp_bridge_command_max(job) do return "",false
	defer crypto.zero_explicit(raw_data(command),len(command))
	if !mcp.public_job_live(&g.mcp_delegation,&g.mcp_vault_view,job) do return "",false
	if project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)!=generation do return "",false
	// No generic result registry: plaintext replies go to the request broker.
	sent,_:=br.send_runtime_command(&g.bridge_runtime_registry,{bridge_id=b.bridge_id,command_id=job.request_id,body_json=string(command)})
	if !sent do return "",false
	return mcp_bridge_await(g,job,b.bridge_id,generation,time.tick_now())
}

// How long a small job is the bridge's alone while a browser could also answer it.
MCP_BRIDGE_SPLIT :: 1500*time.Millisecond

mcp_bridge_now_ms :: proc()->i64 {return time.to_unix_nanoseconds(time.now())/1_000_000}

// mcp_bridge_await polls the broker for the bridge's reply to job (sent at started).
// Every job may wait up to its own signed deadline, which is never widened here.
// Bundle jobs move ~21 MiB each way, and no browser can answer a recall (which may
// also have to embed its query first), so those always use the deadline. A small job
// hands over to an unlocked browser after MCP_BRIDGE_SPLIT, but only while one of the
// owner's devices holds a live worker registration: with none, giving up would drop
// a late bridge reply that nothing else can replace (REQ-NMU-3, incident U1). The
// check is repeated each poll, so a browser that registers late still gets the rest.
mcp_bridge_await :: proc(g:^App_Graph,job:vault.Control_Job,bridge_id:string,generation:int,started:time.Tick)->(string,bool) {
	long:=mcp_bridge_command_max(job)>MCP_BRIDGE_COMMAND_MAX || job.operation==vault.CONTROL_RECALL_OPERATION
	wait:=MCP_BRIDGE_SPLIT
	if remaining:=job.deadline_ms-mcp_bridge_now_ms();remaining>0 do wait=time.Duration(remaining)*time.Millisecond
	for time.tick_since(started)<wait {
		if project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,bridge_id)!=generation do return "",false
		result,done:=mcp.worker_result(&g.mcp_control_handlers.workers,job.request_id,job.generation)
		if done do return result,true
		if !long && time.tick_since(started)>=MCP_BRIDGE_SPLIT && mcp.worker_owner_registered(&g.mcp_control_handlers.registrations,job.owner,mcp_bridge_now_ms()) do return "",false
		time.sleep(20*time.Millisecond)
	}
	return "",false
}

MCP_BRIDGE_COMMAND_MAX :: 1024*1024
// A full bundle job must fit one chunked hub->bridge message.
#assert(vault.CONTROL_JOB_ARTIFACT_PAYLOAD_MAX+2*1024*1024<=contracts.BRIDGE_WS_MAX_REASSEMBLY_BYTES)
// Hub->bridge mcp_transform command bound; mirrors the bridge dispatcher's
// BRIDGE_DISPATCH_MCP_LARGE_BYTES_LIMIT (payload max + 2 MiB envelope).
mcp_bridge_command_max :: proc(job:vault.Control_Job)->int {
	max:=vault.control_job_payload_max(job.operation,job.tool)
	if max<=vault.CONTROL_JOB_PAYLOAD_MAX do return MCP_BRIDGE_COMMAND_MAX
	return max+2*1024*1024
}
