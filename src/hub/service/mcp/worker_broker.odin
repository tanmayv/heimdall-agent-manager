package mcp

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import vault "odin_test:lib/vault"

// bridge_only: a job no browser can answer, so a polling browser never takes it.
// released_ms: when a bridge last gave the job up (worker_unclaim), 0 if never; it
// only measures how late a dropped bridge reply was.
// refused/refusal: the bridge it was assigned to sent a verified signed refusal
// (REQ-NMU-5); kept after the unclaim so the request can say why.
Worker_Slot :: struct {active,claimed,done,bridge_only,refused:bool,refusal:vault.Control_Refusal_Reason,owner,id,generation,device,registration,job,result:string,deadline_ms,released_ms:i64,connection_generation,max_result:int}
WORKER_BROKER_SLOTS :: 64
Worker_Broker :: struct {mutex:sync.Mutex,slots:[WORKER_BROKER_SLOTS]Worker_Slot}
// Open device jobs per owner. One MCP client fans out several reads at once (the
// 2026-12-28 incident sent 4 list calls together plus a recall), so the cap covers
// that burst; the 64-slot table still bounds the hub (REQ-NMU-3).
WORKER_OWNER_JOB_MAX :: 8
#assert(WORKER_OWNER_JOB_MAX<WORKER_BROKER_SLOTS)
worker_assign :: proc(b:^Worker_Broker,id,generation,device:string,connection_generation:=0)->bool {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && !slot.claimed && slot.id==id && slot.generation==generation {
		slot.claimed=true;slot.device=strings.clone(device,runtime.heap_allocator());slot.connection_generation=connection_generation;return true
	}
	return false
}
worker_unclaim :: proc(b:^Worker_Broker,id,generation,device:string,now:i64=0) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && slot.id==id && slot.generation==generation && slot.device==device {
		delete(slot.device,runtime.heap_allocator());slot.device="";slot.claimed=false;slot.done=false
		delete(slot.registration,runtime.heap_allocator());slot.registration=""
		slot.connection_generation=0;slot.released_ms=now
		if slot.result!="" {crypto.zero_explicit(raw_data(slot.result),len(slot.result));delete(slot.result,runtime.heap_allocator());slot.result=""}
		return
	}
}
// Why worker_begin_status could not open a job (REQ-NMU-5): the owner already has
// WORKER_OWNER_JOB_MAX open, every hub slot is in use, or the job does not encode.
Worker_Begin_Status :: enum u8 {Ok,Owner_Limit,Hub_Full,Invalid}
worker_begin :: proc(b:^Worker_Broker,job:vault.Control_Job)->bool {return worker_begin_status(b,job)==.Ok}
worker_begin_status :: proc(b:^Worker_Broker,job:vault.Control_Job)->Worker_Begin_Status {
	encoded,err:=json.marshal(job,allocator=context.temp_allocator)
	// Job envelope = payload bound (artifact-specific for bundle seals) + 1 MiB of
	// consent/directory/signature metadata.
	if err!=nil || len(encoded)>vault.control_job_payload_max(job.operation,job.tool)+1024*1024 do return .Invalid
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	count:=0
	for slot in b.slots do if slot.active && slot.owner==job.owner do count+=1
	if count>=WORKER_OWNER_JOB_MAX do return .Owner_Limit
	for &slot in b.slots do if !slot.active {
		a:=runtime.heap_allocator()
		slot={active=true,owner=strings.clone(job.owner,a),id=strings.clone(job.request_id,a),generation=strings.clone(job.generation,a),job=strings.clone(string(encoded),a),deadline_ms=job.deadline_ms,max_result=vault.control_reply_max(job.operation,job.tool),bridge_only=job.operation==vault.CONTROL_RECALL_OPERATION}
		return .Ok
	}
	return .Hub_Full
}
// worker_refuse records a verified refusal from the device the job is assigned to
// (same match as worker_complete: owner, device, connection, ids, deadline). The
// caller verified the signature against worker_job's copy of the job first.
worker_refuse :: proc(b:^Worker_Broker,owner,device:string,id,generation:string,deadline_ms:i64,reason:vault.Control_Refusal_Reason,now:i64,connection_generation:=0)->bool {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && slot.claimed && !slot.done && slot.owner==owner && slot.device==device && slot.registration=="" && slot.connection_generation==connection_generation && slot.id==id && slot.generation==generation && slot.deadline_ms==deadline_ms && slot.deadline_ms>now {
		slot.refused,slot.refusal=true,reason
		return true
	}
	return false
}
// worker_refused answers the refusal recorded for the job, if any.
worker_refused :: proc(b:^Worker_Broker,id,generation:string)->(vault.Control_Refusal_Reason,bool) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for slot in b.slots do if slot.active && slot.id==id && slot.generation==generation && slot.refused do return slot.refusal,true
	return {},false
}
worker_take :: proc(b:^Worker_Broker,owner,device:string,now:i64,registration:="")->(string,bool) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && !slot.claimed && !slot.bridge_only && slot.owner==owner && slot.deadline_ms>now {
		slot.claimed=true;slot.device=strings.clone(device,runtime.heap_allocator())
		slot.registration=strings.clone(registration,runtime.heap_allocator())
		return strings.clone(slot.job,context.temp_allocator),true
	}
	return "",false
}
worker_job :: proc(b:^Worker_Broker,owner,device,id,generation:string,now:i64,registration:="",connection_generation:=0)->(vault.Control_Job,bool) {
	text:=""
	sync.mutex_lock(&b.mutex)
	for slot in b.slots do if slot.active && slot.claimed && !slot.done && slot.owner==owner && slot.device==device && slot.registration==registration && slot.connection_generation==connection_generation && slot.id==id && slot.generation==generation && slot.deadline_ms>now {text=strings.clone(slot.job,context.temp_allocator);break}
	sync.mutex_unlock(&b.mutex)
	if text=="" do return {},false
	defer crypto.zero_explicit(raw_data(text),len(text))
	job:vault.Control_Job
	err:=json.unmarshal_string(text,&job,.JSON,context.temp_allocator)
	return job,err==nil
}
worker_complete :: proc(b:^Worker_Broker,owner,device:string,reply:vault.Control_Reply,now:i64,registration:="",connection_generation:=0)->bool {
	if len(reply.result)>vault.CONTROL_JOB_ARTIFACT_PAYLOAD_MAX do return false
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && slot.claimed && !slot.done && len(reply.result)<=slot.max_result && slot.owner==owner && slot.device==device && slot.registration==registration && slot.connection_generation==connection_generation && slot.id==reply.request_id && slot.generation==reply.generation && slot.deadline_ms==reply.deadline_ms && slot.deadline_ms>now {
		slot.result=strings.clone(reply.result,runtime.heap_allocator());slot.done=true
		return true
	}
	return false
}
// Why a bridge reply found no open job to complete (fixed words, logged by the hub).
Worker_Late_Reason :: enum {Past_Deadline,Released,Ended}
WORKER_LATE_REASON_TEXT := [Worker_Late_Reason]string{.Past_Deadline="past_deadline",.Released="released",.Ended="ended"}
// worker_late classifies a dropped bridge reply for the log. late_ms is how long
// after the signed deadline (past_deadline) or after the hub gave the job up
// (released) it came; -1 when unknown (ended: the request already finished and freed
// its slot). Reads only public slot fields, never the job or result.
worker_late :: proc(b:^Worker_Broker,id,generation:string,deadline_ms,now:i64)->(reason:Worker_Late_Reason,late_ms:i64) {
	if deadline_ms>0 && now>=deadline_ms do return .Past_Deadline,now-deadline_ms
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for slot in b.slots do if slot.active && slot.id==id && slot.generation==generation {
		if slot.deadline_ms>0 && now>=slot.deadline_ms do return .Past_Deadline,now-slot.deadline_ms
		if slot.released_ms>0 && now>=slot.released_ms do return .Released,now-slot.released_ms
		return .Released,-1
	}
	return .Ended,-1
}
worker_receiver :: proc(b:^Worker_Broker,id,generation:string)->(device,registration:string) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for slot in b.slots do if slot.active && slot.id==id && slot.generation==generation do return strings.clone(slot.device,context.temp_allocator),strings.clone(slot.registration,context.temp_allocator)
	return "",""
}
worker_result :: proc(b:^Worker_Broker,id,generation:string)->(string,bool) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for slot in b.slots do if slot.active && slot.id==id && slot.generation==generation && slot.done do return strings.clone(slot.result,context.temp_allocator),true
	return "",false
}
worker_end :: proc(b:^Worker_Broker,id,generation:string) {
	sync.mutex_lock(&b.mutex);defer sync.mutex_unlock(&b.mutex)
	for &slot in b.slots do if slot.active && slot.id==id && slot.generation==generation {
		for text in ([]string{slot.owner,slot.id,slot.generation,slot.device,slot.registration,slot.job,slot.result}) do if text!="" {crypto.zero_explicit(raw_data(text),len(text));delete(text,runtime.heap_allocator())}
		slot={};return
	}
}
