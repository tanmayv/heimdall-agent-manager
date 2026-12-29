package app

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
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
// docs/plans/c7-mcp-remote-increments.md §3.2), never to a bridge route already
// tried for this request. With no eligible bridge and a remote bridge record, it asks
// C7a's ensure_started (a sleeping bridge is started) and returns at once with a fixed
// hint phrase (§3.3): it never waits, so the device fallback keeps its full window.
// The device job then waits for a waking bridge through mcp_bridge_wait (P-cloud4 M0)
// and sends it a fresh job. Verification of the result is the caller's, unchanged.
//
// REQ-NMU-4 (incident U2): a REAL failure of the owner's own bridge (sent, no answer
// in time) with a remote record falls through the same way: ensure_started (admission
// first, so a user_stop hold refuses and nothing wakes) and its hint, so the caller
// waits and sends a FRESH job, which skips the failed bridge, to the cloud bridge. The
// failed job itself is never re-sent (its id, generation and signed deadline are spent).
// A slow bridge handing over to an unlocked browser is not a failure: no fall-through.
mcp_bridge_transform :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	g:=(^App_Graph)(ctx)
	s:=mcp_bridge_scan(g,job,true,route)
	if !s.listed {mcp_route_set(route,.None,.List_Failed);return "",false,""}
	if s.found {
		reason:=mcp.Bridge_Route_Reason.Answered if s.ok else (.Handed_Over if s.handed_over else (.Refused if route!=nil && route.refused else .Failed))
		mcp_route_set(route,.Remote if s.remote else .Local,reason)
		// Answered, handed over, the cloud bridge itself failed, or no cloud bridge to
		// fall through to: unchanged (no hint, no start).
		if s.ok || s.handed_over || s.remote || !s.has_remote do return s.result,s.ok,""
	} else {
		mcp_route_set(route,.None,.No_Bridge)
		if !s.has_remote do return "",false,""
	}
	// No eligible bridge, or the own bridge failed: tell the user why, and start a
	// sleeping remote bridge (one kick per owner, reserve_kick).
	st,serr:=remote_bridge_ensure_started(g,domain.User_ID(job.owner))
	if serr.code!=.None {
		if route!=nil do route.start="error"
		mcp.diag_line(.Warning,mcp_cloud_check_failed_line("start",serr.code))
		return "",false,""
	}
	if route!=nil do route.start=MCP_START_KIND_TEXT[st.kind]
	outdated:=s.remote_outdated
	// The own bridge's dispatch ended the scan before the cloud bridge was looked at.
	if s.found && st.kind==.Ready do outdated=mcp_bridge_scan(g,job,false,route).remote_outdated
	if st.kind==.Ready && outdated {
		if !s.found && route!=nil do route.reason=.Outdated
		return "",false,MCP_HINT_OUTDATED
	}
	return "",false,mcp_bridge_hint(st.kind, st.failure)
}

// mcp_bridge_wait is the device job's wake probe (P-cloud4 M0, REQ-CLD-20). It has no
// side effect: no dispatch, no start (the transform above already asked for one) and
// never a hold cleared. ready = some bridge not yet tried for this request is eligible
// now; waiting = the owner's cloud bridge is starting or connected but not yet
// eligible (worth waiting for); hint = the fixed phrase for its current status. A
// connected cloud bridge that lacks the job's feature, or that this request already
// tried, is not worth waiting for (REQ-NMU-4).
mcp_bridge_wait :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(ready:bool,waiting:bool,hint:string) {
	g:=(^App_Graph)(ctx)
	s:=mcp_bridge_scan(g,job,false,route)
	if !s.listed do return false,false,""
	if s.found do return true,false,""
	if !s.has_remote do return false,false,""
	st,serr:=remote_bridge_service.start_preview(&g.remote_bridges,domain.User_ID(job.owner),&g.remote_worker,.After_Backoff)
	if serr.code!=.None {
		mcp.diag_line(.Warning,mcp_cloud_check_failed_line("wait",serr.code))
		return false,false,""
	}
	if st.kind==.Ready && s.remote_outdated {
		if route!=nil do route.reason=.Outdated
		return false,false,MCP_HINT_OUTDATED
	}
	if st.kind==.Ready && s.remote_tried do return false,false,mcp_bridge_hint(st.kind, st.failure)
	return false,st.kind==.Starting || st.kind==.Ready,mcp_bridge_hint(st.kind, st.failure)
}

// mcp_cloud_check_failed_line names a failed cloud bridge start/wait check: the
// fixed check word and the error code enum only, never the Worker's text.
mcp_cloud_check_failed_line :: proc(check:string,code:domain.Error_Code)->string {
	return fmt.tprintf("mcp: cloud bridge %s check failed code=%v",check,code)
}

@(private="file")
mcp_route_set :: proc(route:^mcp.Bridge_Route,kind:mcp.Bridge_Route_Kind,reason:mcp.Bridge_Route_Reason) {
	if route==nil do return
	route.kind,route.reason=kind,reason
}

// Fixed start status words for the route log (never Worker text).
MCP_START_KIND_TEXT := [remote_bridge_service.Start_Status_Kind]string {
	.Off = "off", .Reenroll = "reenroll", .Not_Configured = "not_configured", .Draining = "draining",
	.Ready = "ready", .Starting = "starting", .Start_Failed = "start_failed", .Refused = "refused",
}

// Mcp_Bridge_Scan is mcp_bridge_scan's answer. found = an eligible bridge not yet
// tried exists (with dispatch: it was sent the job, and result/ok/handed_over are its
// answer; remote = it is the cloud bridge); has_remote = the owner has a remote
// bridge record; remote_outdated = that bridge is connected and has reported its
// features, but not the one job needs; remote_tried = this request already sent it a
// job; listed = false if the bridge list could not be read.
@(private="file")
Mcp_Bridge_Scan :: struct {
	result:string,
	ok,handed_over,found,remote,has_remote,remote_outdated,remote_tried,listed:bool,
}

// mcp_bridge_scan walks the owner's bridges, local first and the remote one last,
// skipping those route already tried, and stops at the first eligible one: with
// dispatch it records it in route, sends job there and answers its result. New work
// for the cloud bridge needs admission (shared rules §3: every new remote placement,
// connected included), so a held (user_stop, limit, paused) or plan-refused cloud
// bridge is not eligible here; ensure_started/start_preview then give the refusal.
@(private="file")
mcp_bridge_scan :: proc(g:^App_Graph,job:vault.Control_Job,dispatch:bool,route:^mcp.Bridge_Route)->(s:Mcp_Bridge_Scan) {
	all,err:=bridge.list_bridges(&g.bridges,mcp.control_auth(job.owner))
	if err.code!=.None do return
	defer {for &b in all do domain.bridge_destroy(&b);delete(all)}
	// The remote bridge is the one the owner's lifecycle record names.
	s.listed=true
	rec,rfound,rerr:=iface.remote_bridge_get(g.remote_bridges.repo,domain.User_ID(job.owner))
	s.has_remote=rfound && rerr.code==.None
	remote_id:=rec.bridge_id if s.has_remote else ""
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
			if mcp.bridge_route_tried(route,b.bridge_id) {
				if is_remote do s.remote_tried=true
				continue
			}
			// The device and generation the trust check verified are the ones dispatched
			// to: a reconnect in between (a new generation) is refused before the send.
			device,generation,eligible:=mcp_bridge_eligible(g,job,b)
			if !eligible {
				if is_remote && mcp_bridge_outdated(g,job,b) do s.remote_outdated=true
				continue
			}
			if is_remote {
				adm,aerr:=remote_bridge_service.admission(&g.remote_bridges,domain.User_ID(job.owner))
				if aerr.code!=.None || !adm.ok do continue
			}
			s.found,s.remote=true,is_remote
			if !dispatch do return
			// One attempt per bridge per request: a full record sends nothing.
			if !mcp.bridge_route_add(route,b.bridge_id) {s.found=false;return}
			send:=mcp_bridge_dispatch_hook if mcp_bridge_dispatch_hook!=nil else mcp_bridge_dispatch
			s.result,s.ok,s.handed_over=send(g,job,b,device,generation)
			// The latest attempt's signed refusal, if it sent one (REQ-NMU-5): the request
			// says why, and a refusal is a real failure (REQ-NMU-4 falls through).
			if route!=nil {
				route.refused=false
				if !s.ok && !s.handed_over {
					if reason,refused:=mcp.worker_refused(&g.mcp_control_handlers.workers,job.request_id,job.generation);refused do route.refused,route.refusal=true,reason
				}
			}
			// One candidate per job: leave the remaining budget for an unlocked browser.
			return
		}
	}
	return
}

// mcp_bridge_outdated: b is connected (online, live) and has reported a non-empty
// feature list that lacks the one job needs, e.g. a v0.5.170 cloud bridge for a recall
// (mcp_recall_v1 shipped in v0.5.172). A bridge with no features yet may still be
// coming up (P-cloud4 M0 keeps waiting for it).
@(private="file")
mcp_bridge_outdated :: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge)->bool {
	if b.status!=.Online || project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)==0 do return false
	features:=jsonx.extract_string_array(b.capabilities_json,"features")
	defer {for f in features do delete(f);delete(features)}
	if len(features)==0 do return false
	needed:=mcp_bridge_needed_feature(job)
	for f in features do if f==needed do return false
	return true
}

@(private="file")
mcp_bridge_needed_feature :: proc(job:vault.Control_Job)->string {
	return contracts.BRIDGE_FEATURE_MCP_RECALL_V1 if job.operation==vault.CONTROL_RECALL_OPERATION else "mcp_transform_v1"
}

// Test seam: replaces the send-and-wait step (tests record which bridge was chosen).
// nil in production. Answers (result, ok, handed_over) like mcp_bridge_dispatch.
mcp_bridge_dispatch_hook: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge,device:string,generation:int)->(string,bool,bool)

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
// The connected cloud bridge runs a version without the job's feature (REQ-NMU-4/6,
// U4): waiting cannot help, so the job stops at once.
MCP_HINT_OUTDATED :: "your cloud bridge needs an update before it can do this"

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
	needed:=mcp_bridge_needed_feature(job)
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
mcp_bridge_dispatch :: proc(g:^App_Graph,job:vault.Control_Job,b:domain.Bridge,device:string,generation:int)->(result:string,ok:bool,handed_over:bool) {
	if device=="" || generation==0 || project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)!=generation do return "",false,false
	if !mcp.worker_assign(&g.mcp_control_handlers.workers,job.request_id,job.generation,device,generation) do return "",false,false
	defer mcp.worker_unclaim(&g.mcp_control_handlers.workers,job.request_id,job.generation,device,mcp_bridge_now_ms())
	command,enc_err:=json.marshal(struct {type,command_id:string,job:vault.Control_Job}{"mcp_transform",job.request_id,job},allocator=context.temp_allocator)
	// 1 MiB for every job except artifact bundle seal/download jobs, which carry
	// base64 of <=15 MiB (vault.control_job_payload_max) plus the job envelope.
	if enc_err!=nil || len(command)>mcp_bridge_command_max(job) do return "",false,false
	defer crypto.zero_explicit(raw_data(command),len(command))
	if !mcp.public_job_live(&g.mcp_delegation,&g.mcp_vault_view,job) do return "",false,false
	if project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,b.bridge_id)!=generation do return "",false,false
	// No generic result registry: plaintext replies go to the request broker.
	sent,_:=br.send_runtime_command(&g.bridge_runtime_registry,{bridge_id=b.bridge_id,command_id=job.request_id,body_json=string(command)})
	if !sent do return "",false,false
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
// handed_over = the wait ended at the split for a registered browser, which may still
// answer the same job: not a failure of the bridge (REQ-NMU-4 does not fall through).
mcp_bridge_await :: proc(g:^App_Graph,job:vault.Control_Job,bridge_id:string,generation:int,started:time.Tick)->(result:string,ok:bool,handed_over:bool) {
	long:=mcp_bridge_command_max(job)>MCP_BRIDGE_COMMAND_MAX || job.operation==vault.CONTROL_RECALL_OPERATION
	wait:=MCP_BRIDGE_SPLIT
	if remaining:=job.deadline_ms-mcp_bridge_now_ms();remaining>0 do wait=time.Duration(remaining)*time.Millisecond
	for time.tick_since(started)<wait {
		if project.bridge_runtime_registry_generation(&g.bridge_runtime_registry,bridge_id)!=generation do return "",false,false
		reply,done:=mcp.worker_result(&g.mcp_control_handlers.workers,job.request_id,job.generation)
		if done do return reply,true,false
		// A signed refusal (REQ-NMU-5): the bridge will not answer, so stop waiting.
		if _,refused:=mcp.worker_refused(&g.mcp_control_handlers.workers,job.request_id,job.generation);refused do return "",false,false
		if !long && time.tick_since(started)>=MCP_BRIDGE_SPLIT && mcp.worker_owner_registered(&g.mcp_control_handlers.registrations,job.owner,mcp_bridge_now_ms()) do return "",false,true
		time.sleep(20*time.Millisecond)
	}
	return "",false,false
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
