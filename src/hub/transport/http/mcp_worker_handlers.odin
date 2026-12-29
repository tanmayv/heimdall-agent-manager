package http

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"
import auth "odin_test:hub/service/auth"
import events "odin_test:hub/service/events"
import mcp "odin_test:hub/service/mcp"
import vd "odin_test:hub/service/vault_directory"
import iface "odin_test:hub/repository/iface"
import project "odin_test:hub/service/project"
import vault "odin_test:lib/vault"

// Called only from the live enrolled bridge connection's generation-checked
// frame dispatcher. Never add this frame to the generic command-result cache.
mcp_bridge_result :: proc(h:^Bridge_Handlers,bridge_id,text:string,connection_generation:int) {
	defer if text!="" do crypto.zero_explicit(raw_data(text),len(text))
	if h.mcp_control==nil || h.mcp_control.delegation==nil || len(text)>MCP_WORKER_MAX_REPLY_BYTES do return
	if project.bridge_runtime_registry_generation(h.bridge_runtime_registry,bridge_id)!=connection_generation do return
	c:=h.mcp_control
	bridge,found,err:=iface.bridge_get_bridge(h.bridges.repo,bridge_id)
	if !found || err.code!=.None do return
	defer domain.bridge_destroy(&bridge)
	if bridge.status!=.Online || bridge.plan_disabled_at!="" || bridge.enrollment_pending_until!="" do return
	identity,live:=project.bridge_runtime_registry_unseal_identity(h.bridge_runtime_registry,bridge_id,context.temp_allocator)
	if !live do return
	device,valid:=vault.device_id_from_sign_pub(identity.identity_public_key,context.temp_allocator)
	if !valid do return
	frame:struct {reply:vault.Control_Reply}
	if json.unmarshal_string(text,&frame,.JSON,context.temp_allocator)!=nil do return
	defer if frame.reply.result!="" do crypto.zero_explicit(raw_data(frame.reply.result),len(frame.reply.result))
	now,clock_ok:=auth.now_unix_ms(c.delegation.auth)
	if !clock_ok do return
	job,has_job:=mcp.worker_job(&c.workers,string(bridge.owner_user_id),device,frame.reply.request_id,frame.reply.generation,now,connection_generation=connection_generation)
	defer if job.payload!="" do crypto.zero_explicit(raw_data(job.payload),len(job.payload))
	if !has_job {mcp_log_late_reply(&c.workers,bridge_id,frame.reply,now);return}
	if !mcp_verify_reply(job,frame.reply,device,now,mcp_verify_cache(c.delegation)) || !mcp.public_job_live(c.delegation.service,c.delegation.grant_directory,job) do return
	// The job can be given up or expire between the lookup and the completion.
	if !mcp.worker_complete(&c.workers,string(bridge.owner_user_id),device,frame.reply,now,connection_generation=connection_generation) do mcp_log_late_reply(&c.workers,bridge_id,frame.reply,now)
}

// mcp_bridge_refusal takes the bridge's signed mcp_transform_refused frame
// (REQ-NMU-5/6) under the same gates as a result: the live enrolled connection at
// its generation, the job assigned to this bridge's verified device, and a
// signature by that device over the hub's own copy of the job and one fixed word.
// It only records the word, so the waiting request ends early and says why.
// Called only from the generation-checked frame dispatcher.
mcp_bridge_refusal :: proc(h:^Bridge_Handlers,bridge_id,text:string,connection_generation:int) {
	if h.mcp_control==nil || h.mcp_control.delegation==nil || len(text)>MCP_REFUSAL_MAX_BYTES do return
	if project.bridge_runtime_registry_generation(h.bridge_runtime_registry,bridge_id)!=connection_generation do return
	c:=h.mcp_control
	bridge,found,err:=iface.bridge_get_bridge(h.bridges.repo,bridge_id)
	if !found || err.code!=.None do return
	defer domain.bridge_destroy(&bridge)
	if bridge.status!=.Online || bridge.plan_disabled_at!="" || bridge.enrollment_pending_until!="" do return
	identity,live:=project.bridge_runtime_registry_unseal_identity(h.bridge_runtime_registry,bridge_id,context.temp_allocator)
	if !live do return
	device,valid:=vault.device_id_from_sign_pub(identity.identity_public_key,context.temp_allocator)
	if !valid do return
	frame:struct {refusal:vault.Control_Refusal}
	if json.unmarshal_string(text,&frame,.JSON,context.temp_allocator)!=nil do return
	now,clock_ok:=auth.now_unix_ms(c.delegation.auth)
	if !clock_ok do return
	job,has_job:=mcp.worker_job(&c.workers,string(bridge.owner_user_id),device,frame.refusal.request_id,frame.refusal.generation,now,connection_generation=connection_generation)
	defer if job.payload!="" do crypto.zero_explicit(raw_data(job.payload),len(job.payload))
	if !has_job do return
	reason,verified:=mcp_verify_refusal(job,frame.refusal,device,mcp_verify_cache(c.delegation))
	if !verified do return
	_ = mcp.worker_refuse(&c.workers,string(bridge.owner_user_id),device,job.request_id,job.generation,job.deadline_ms,reason,now,connection_generation=connection_generation)
}
// A refusal frame is ids, one word and a signature; anything larger is not one.
MCP_REFUSAL_MAX_BYTES :: 4096
// mcp_verify_refusal: the refusal names this job and device, its word is in the
// fixed vocabulary, and the device is a trusted bridge in the job's directory
// snapshot whose key signed it (same trust rule as mcp_verify_reply).
mcp_verify_refusal :: proc(job:vault.Control_Job,refusal:vault.Control_Refusal,expected_device:string,cache:^mcp.Grant_Directory_Cache=nil)->(vault.Control_Refusal_Reason,bool) {
	if refusal.device_id!=expected_device do return {},false
	dir,verified:=mcp.grant_directory_verify(cache,job.directory)
	if !verified do return {},false
	device,trusted:=dir.trusted[expected_device]
	if !trusted || device.kind!="bridge" do return {},false
	return vault.control_refusal_verify(job,refusal,expected_device,device.sign_alg,device.sign_public_key)
}

// mcp_log_late_reply records a bridge reply the hub dropped because its job was no
// longer open to that bridge (REQ-NMU-3/5): fixed words, the public request id and
// how late it was, never the payload, result or job.
@(private)
mcp_log_late_reply :: proc(workers:^mcp.Worker_Broker,bridge_id:string,reply:vault.Control_Reply,now:i64) {
	reason,late_ms:=mcp.worker_late(workers,reply.request_id,reply.generation,reply.deadline_ms,now)
	// Any online bridge can send unmatched reply frames, so the line is rate-limited.
	mcp.diag_limited_line(&mcp.diag_late_reply_limit,.Warning,"mcp: late bridge reply",mcp_late_reply_line(bridge_id,reply.request_id,reason,late_ms),now)
}
// Only id-shaped values are echoed; anything else is logged as "invalid".
mcp_late_reply_line :: proc(bridge_id,request_id:string,reason:mcp.Worker_Late_Reason,late_ms:i64)->string {
	id:=request_id if request_id!="" && len(request_id)<=128 && vault.valid_id_value(request_id) else "invalid"
	bid:=bridge_id if bridge_id!="" && len(bridge_id)<=128 && vault.valid_id_value(bridge_id) else "invalid"
	return fmt.tprintf("mcp: late bridge reply dropped bridge=%s request_id=%s reason=%s late_ms=%d",bid,id,mcp.WORKER_LATE_REASON_TEXT[reason],late_ms)
}

mcp_worker_directory :: proc(h:^MCP_Control_Handlers,view:mcp.Access_View)->(vault.Directory_Verification_Input,bool) {
	snapshot,err:=vd.get_directory(h.delegation.directory,view.owner)
	if err.code!=.None || snapshot.directory.head_hash!=view.head || snapshot.directory.current_epoch!=i64(view.epoch) do return {},false
	c:vault.Control_Consent
	if json.unmarshal_string(view.consent,&c,.JSON,context.temp_allocator)!=nil do return {},false
	d:=vault.Directory_Verification_Input{owner=view.owner,root_device_id=snapshot.directory.root_device_id,head_hash=view.head,version=view.version,current_epoch=i64(view.epoch),pin_seq=c.directory_version,pin_hash=c.directory_head,vault_id=c.vault_id}
	d.log=make([]vault.Directory_Log_Item,len(snapshot.log),context.temp_allocator)
	for entry,i in snapshot.log do d.log[i]={entry.seq,entry.statement,entry.signature}
	d.devices=make([]vault.Directory_Device_Item,len(snapshot.devices),context.temp_allocator)
	for device,i in snapshot.devices do d.devices[i]={device.device_id,device.kind,device.sign_alg,device.wrap_alg,device.sign_public_key,device.ecdh_public_key,device.status==.Approved,device.status==.Pending}
	_,verified:=mcp.grant_directory_verify(mcp_verify_cache(h.delegation),d)
	return d,verified
}
// The service's verified-directory cache (P2d), or nil (verify in full).
mcp_verify_cache :: proc(d:^MCP_Delegation_Handlers)->^mcp.Grant_Directory_Cache {
	if d==nil || d.service==nil do return nil
	return d.service.verify_cache
}
mcp_verify_reply :: proc(job:vault.Control_Job,reply:vault.Control_Reply,expected_device:string,now:i64,cache:^mcp.Grant_Directory_Cache=nil)->bool {
	if reply.request_id!=job.request_id || reply.generation!=job.generation || reply.digest!=job.digest || reply.deadline_ms!=job.deadline_ms || reply.deadline_ms<=now || reply.device_id!=expected_device || reply.result=="" || len(reply.result)>vault.control_reply_max(job.operation,job.tool) do return false
	dir,verified:=mcp.grant_directory_verify(cache,job.directory)
	if !verified do return false
	device,trusted:=dir.trusted[expected_device]
	if !trusted || (device.kind!="bridge" && !vault.kind_policy(vault.device_kind_from_id(device.kind)).receives_wrap) do return false
	statement:=vault.control_reply_statement(job,expected_device,reply.result)
	return vault.verify(device.sign_alg,device.sign_public_key,transmute([]byte)statement,reply.signature)
}
// Worker/bridge reply envelope: largest result (artifact bundle seal) + 1 MiB of
// reply metadata. Every result is still bounded per job by control_reply_max.
MCP_WORKER_MAX_REPLY_BYTES :: vault.CONTROL_JOB_ARTIFACT_PAYLOAD_MAX+1024*1024
// A bundle job carries html-bundle bytes: a seal_resource payload with
// content_base64, or a read of one artifact record with content_base64.
mcp_device_job_is_bundle :: proc(op:^mcp.Control_Transform,operation:string)->bool {
	if vault.control_job_payload_max(operation,op.tool)<=vault.CONTROL_JOB_PAYLOAD_MAX do return false
	if op.resource_fields!=nil {_,bundle:=op.resource_fields["content_base64"];return bundle}
	return operation=="read" && vault.control_data_payload_max(op.data)>vault.CONTROL_JOB_PAYLOAD_MAX
}
mcp_device_transform :: proc(h:^MCP_Control_Handlers,view:mcp.Access_View,op:^mcp.Control_Transform,handle:mcp.Request_Handle,started:time.Tick)->mcp.Delegation_Result {
	device_started:=time.tick_now()
	// One route line per device job (REQ-NMU-4), whichever way it ends.
	route:mcp.Bridge_Route
	route.kind=.Early
	defer mcp.diag_line(.Info,mcp.bridge_route_line(&route))
	if view.mode!="device" {route.reason=.Not_Device;return {error="decryption_unavailable"}}
	d,verified:=mcp_worker_directory(h,view)
	if !verified {route.reason=.Directory;return {error="decryption_unavailable"}}
	job:=vault.Control_Job{owner=view.owner,resource=h.delegation.service.resource,grant=view.grant,revision=view.revision,head=view.head,epoch=view.epoch,consent=view.consent,signature=view.signature,directory=d,operation="read"}
	job.tool=op.tool
	now,clock_ok:=auth.now_unix_ms(h.delegation.auth)
	if !clock_ok {route.reason=.Clock;return {error="decryption_unavailable"}}
	job.request_id,_=auth.random_token();job.generation,_=auth.random_token()
	if job.request_id=="" || job.generation=="" {route.reason=.Token;return {error="decryption_unavailable"}}
	encoded:[]byte
	err:json.Marshal_Error
	if op.recall!=nil {job.operation=vault.CONTROL_RECALL_OPERATION;encoded,err=json.marshal(op.recall^,allocator=context.temp_allocator)} else if op.resource_fields!=nil {job.operation="seal_resource";encoded,err=json.marshal(op.resource_fields,allocator=context.temp_allocator)} else if op.agent_fields!=nil {job.operation="seal_agent";encoded,err=json.marshal(op.agent_fields,allocator=context.temp_allocator)} else if op.task_fields!=nil {job.operation="seal_task";encoded,err=json.marshal(op.task_fields,allocator=context.temp_allocator)} else if op.tool=="tasks.comment" || op.tool=="chains.message" || op.tool=="inbox.send" {job.operation="seal_comment";if op.tool!="tasks.comment" do job.operation="seal_message";encoded,err=json.marshal(struct {body:string}{op.body},allocator=context.temp_allocator)} else if op.seal {job.operation="seal";encoded,err=json.marshal(struct {title,description:string}{op.title,op.description},allocator=context.temp_allocator)} else {encoded,err=json.marshal(op.data,allocator=context.temp_allocator)}
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	if err!=nil || len(encoded)>vault.control_job_payload_max(job.operation,job.tool) {route.reason=.Too_Large;return {error="result_too_large"}}
	// Bundle jobs (html-bundle seal or download) get a longer, still bounded
	// device window: up to 20 s and never past 24 s into the 30 s request, so
	// the ~21 MiB MCP response keeps time to be written. Others keep 4 s.
	window:=i64(4000)
	if mcp_device_job_is_bundle(op,job.operation) {
		left:=i64((24*time.Second-time.tick_since(started))/time.Millisecond)
		window=max(i64(4000),min(vault.control_job_deadline_max_ms(job.operation,job.tool)-1000,left))
	}
	job.deadline_ms=min(now+window,view.expires_ms)
	job.payload=string(encoded);job.digest=vault.control_job_digest(job)
	if status:=mcp.worker_begin_status(&h.workers,job);status!=.Ok {route.reason=.Busy;return {error=mcp.device_begin_error(status)}}
	defer mcp.worker_end(&h.workers,job.request_id,job.generation)
	route.kind=.None
	hint:=""
	if h.bridge_transform!=nil && !mcp.request_cancelled(&h.requests,handle) {
		result,ok,bridge_hint:=h.bridge_transform(h.bridge_ctx,job,&route)
		hint=bridge_hint
		if ok {
			device,registration:=mcp.worker_receiver(&h.workers,job.request_id,job.generation)
			if registration!="" && !mcp.worker_registered(&h.registrations,view.owner,device,registration,now) {if result!="" do crypto.zero_explicit(raw_data(result),len(result));return {error="decryption_unavailable"}}
			return {response=result}
		}
	}
	if mcp.request_cancelled(&h.requests,handle) || time.tick_since(started)>=29*time.Second do return {error="cancelled"}
	// Only a bounded hint is broadcast. The approved device fetches the bound job
	// using its normal session/OIDC + approved-device request proof.
	// A browser holds no recall index, so a recall waits only for a waking bridge.
	browser_can:=job.operation!=vault.CONTROL_RECALL_OPERATION
	if browser_can do events.publish_mcp_worker_hint(h.bus,view.owner)
	// Wake (P-cloud4 M0, REQ-CLD-20): when the cloud bridge is starting (or connected
	// but not yet eligible), wait for it until MCP_WAKE_WAIT into the request. The job
	// above stays open to the browser for its own window; once the bridge is eligible a
	// FRESH job (new request id, generation, deadline and digest) goes to it, because a
	// signed deadline is never widened (CONTROL_JOB_DEADLINE_MAX_MS) and the first job
	// expires long before a cold start ends. The 30 s request cap is unchanged.
	waiting:=hint!="" && h.bridge_wait!=nil
	next_probe:=time.tick_now()
	for {
		if mcp.request_cancelled(&h.requests,handle) do return {error="cancelled"}
		now,clock_ok=auth.now_unix_ms(h.delegation.auth)
		if !clock_ok do return {error="decryption_unavailable"}
		// The browser window (N2) stays open only while some device of the owner holds a
		// live worker registration: a browser takes jobs only after it registers (an
		// explicit opt-in, renewed while the tab is up), so with none the wait cannot be
		// answered and the read fails at once. Re-checked on every poll, so a
		// registration that ends mid-window closes it; the signed deadline still bounds it.
		browser_open:=browser_can && now<job.deadline_ms && time.tick_since(device_started)<time.Duration(window)*time.Millisecond && mcp.worker_owner_registered(&h.registrations,view.owner,now)
		if waiting && time.tick_since(started)>=mcp_wake_wait do waiting=false
		if (!browser_open && !waiting) || time.tick_since(started)>=29*time.Second {
			// The cloud bridge's hint (C7b), only once the device fallback also failed;
			// otherwise what happened to the job (REQ-NMU-5).
			browser_registered:=browser_can && mcp.worker_owner_registered(&h.registrations,view.owner,now)
			return {error=mcp.device_failure_error(&route,hint,browser_registered)}
		}
		if browser_open {
			result,ok:=mcp.worker_result(&h.workers,job.request_id,job.generation)
			if ok {
				device,registration:=mcp.worker_receiver(&h.workers,job.request_id,job.generation)
				if registration!="" && !mcp.worker_registered(&h.registrations,view.owner,device,registration,now) {if result!="" do crypto.zero_explicit(raw_data(result),len(result));return {error="decryption_unavailable"}}
				return {response=result}
			}
		}
		if waiting && time.tick_since(next_probe)>=0 {
			next_probe=time.tick_add(time.tick_now(),MCP_WAKE_PROBE)
			ready,keep,probe_hint:=h.bridge_wait(h.bridge_ctx,job,&route)
			if probe_hint!="" do hint=probe_hint
			if ready {
				if resp,done:=mcp_device_fresh_bridge_job(h,view,op,job,&hint,started,&route);done do return resp
			} else if !keep {
				waiting=false // start failed, refused (a hold) or turned off: stop waiting
			}
		}
		time.sleep(20*time.Millisecond)
	}
}
// How long a device job waits for a waking cloud bridge (REQ-CLD-20), and how often
// it asks whether the bridge is eligible yet. A fresh job sent at the bound still
// has its dispatch wait (at most its 4 s deadline) inside the 29 s cap. A variable only so tests can
// shorten it; production never changes it.
MCP_WAKE_WAIT :: 24*time.Second
#assert(MCP_WAKE_WAIT<29*time.Second)
mcp_wake_wait:=MCP_WAKE_WAIT
MCP_WAKE_PROBE :: 250*time.Millisecond

// mcp_device_fresh_bridge_job copies first (same payload, grant, consent and directory
// snapshot) under a new request id and generation, a fresh device window and a new
// digest, and offers it to the bridge seam, which skips every bridge route lists as
// tried (REQ-NMU-4: after a failed own bridge it goes to the cloud bridge). done=true
// only for an answer (verified as in the first attempt); a miss leaves the caller
// waiting.
@(private="file")
mcp_device_fresh_bridge_job :: proc(h:^MCP_Control_Handlers,view:mcp.Access_View,op:^mcp.Control_Transform,first:vault.Control_Job,hint:^string,started:time.Tick,route:^mcp.Bridge_Route)->(mcp.Delegation_Result,bool) {
	now,clock_ok:=auth.now_unix_ms(h.delegation.auth)
	if !clock_ok do return {},false
	fresh:=first
	fresh.request_id,_=auth.random_token();fresh.generation,_=auth.random_token()
	if fresh.request_id=="" || fresh.generation=="" do return {},false
	window:=i64(4000)
	if mcp_device_job_is_bundle(op,fresh.operation) {
		left:=i64((24*time.Second-time.tick_since(started))/time.Millisecond)
		window=max(i64(4000),min(vault.control_job_deadline_max_ms(fresh.operation,fresh.tool)-1000,left))
	}
	fresh.deadline_ms=min(now+window,view.expires_ms)
	if fresh.deadline_ms<=now do return {},false
	fresh.digest="";fresh.digest=vault.control_job_digest(fresh)
	if !mcp.worker_begin(&h.workers,fresh) do return {},false
	defer mcp.worker_end(&h.workers,fresh.request_id,fresh.generation)
	result,ok,bridge_hint:=h.bridge_transform(h.bridge_ctx,fresh,route)
	if bridge_hint!="" do hint^=bridge_hint
	if !ok do return {},false
	device,registration:=mcp.worker_receiver(&h.workers,fresh.request_id,fresh.generation)
	if registration!="" && !mcp.worker_registered(&h.registrations,view.owner,device,registration,now) {if result!="" do crypto.zero_explicit(raw_data(result),len(result));return {error="decryption_unavailable"},true}
	return {response=result},true
}

mcp_worker_handler :: proc(ctx:rawptr,req:Request)->Response {
	h:=(^MCP_Control_Handlers)(ctx)
	principal,device,ok,resp:=mcp_delegation_user(h.delegation,req,true)
	if !ok do return resp
	now,clock_ok:=auth.now_unix_ms(h.delegation.auth)
	if !clock_ok do return mcp_oauth_error("temporarily_unavailable",503)
	registration:=query_value(req.query,"generation")
	if !mcp.worker_registered(&h.registrations,principal.user_id,device.device_id,registration,now) do return mcp_oauth_error("access_denied",403)
	if req.method=="GET" {
		text,found:=mcp.worker_take(&h.workers,principal.user_id,device.device_id,now,registration)
		if !found do return mcp_json(struct {}{},204)
		job:vault.Control_Job
		if json.unmarshal_string(text,&job,.JSON,context.temp_allocator)!=nil || !mcp.public_job_live(h.delegation.service,h.delegation.grant_directory,job) {if text!="" do crypto.zero_explicit(raw_data(text),len(text));return mcp_oauth_error("access_denied",403)}
		defer if job.payload!="" do crypto.zero_explicit(raw_data(job.payload),len(job.payload))
		response:=Response{status=200,content_type="application/json",body=text,sensitive=true,write_timeout_ms=1000,headers=mcp_json(struct {}{}).headers}
		return response
	}
	// Device-authenticated above; bundle seal replies carry the armored archive.
	if len(req.body)>MCP_WORKER_MAX_REPLY_BYTES do return mcp_oauth_error("invalid_request")
	defer if req.body!="" do crypto.zero_explicit(raw_data(req.body),len(req.body))
	reply:vault.Control_Reply
	defer if reply.result!="" do crypto.zero_explicit(raw_data(reply.result),len(reply.result))
	if json.unmarshal_string(req.body,&reply,.JSON,context.temp_allocator)!=nil || reply.device_id!=device.device_id do return mcp_oauth_error("invalid_request")
	job,found:=mcp.worker_job(&h.workers,principal.user_id,device.device_id,reply.request_id,reply.generation,now,registration)
	defer if job.payload!="" do crypto.zero_explicit(raw_data(job.payload),len(job.payload))
	if !found || !mcp_verify_reply(job,reply,device.device_id,now,mcp_verify_cache(h.delegation)) || !mcp.public_job_live(h.delegation.service,h.delegation.grant_directory,job) do return mcp_oauth_error("access_denied",403)
	// The outer native proof/session and inner result signature are both required.
	// Final access/head checks still run in the waiting tool request.
	if !mcp.worker_complete(&h.workers,principal.user_id,device.device_id,reply,now,registration) do return mcp_oauth_error("access_denied",403)
	return mcp_json(struct {accepted:bool}{true})
}

mcp_worker_registration_handler :: proc(ctx:rawptr,req:Request)->Response {
	h:=(^MCP_Control_Handlers)(ctx)
	principal,device,ok,resp:=mcp_delegation_user(h.delegation,req,true)
	if !ok do return resp
	if len(req.body)>1024 do return mcp_oauth_error("invalid_request")
	input:struct {generation:string,enabled:bool,expires_ms:i64}
	if json.unmarshal_string(req.body,&input,.JSON,context.temp_allocator)!=nil || !vault.valid_id_value(input.generation) do return mcp_oauth_error("invalid_request")
	now,clock_ok:=auth.now_unix_ms(h.delegation.auth)
	if !clock_ok || !mcp.worker_register(&h.registrations,principal.user_id,device.device_id,input.generation,input.enabled,input.expires_ms,now) do return mcp_oauth_error("temporarily_unavailable",503)
	return mcp_json(struct {registered:bool,generation:string,expires_ms:i64}{input.enabled,input.generation,input.expires_ms})
}
