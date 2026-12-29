package mcp

import "base:runtime"
import "core:fmt"
import "core:testing"
import "core:thread"
import vault "odin_test:lib/vault"

@(test)
test_worker_broker_isolation_claim_generation_deadline_and_cleanup :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:Worker_Broker
	job:=vault.Control_Job{owner="alice",request_id="req_a",generation="gen_a",payload="private request",deadline_ms=1000}
	testing.expect(t,worker_begin(&b,job))
	_,wrong:=worker_take(&b,"bob","dev_b",1);testing.expect(t,!wrong)
	_,claimed:=worker_take(&b,"alice","dev_a",1);testing.expect(t,claimed)
	_,twice:=worker_take(&b,"alice","dev_a2",1);testing.expect(t,!twice)
	r:=vault.Control_Reply{request_id=job.request_id,generation=job.generation,device_id="dev_a",deadline_ms=1000,result="private result"}
	testing.expect(t,!worker_complete(&b,"bob","dev_a",r,1))
	testing.expect(t,!worker_complete(&b,"alice","dev_b",r,1))
	bad:=r;bad.generation="wrong";testing.expect(t,!worker_complete(&b,"alice","dev_a",bad,1))
	testing.expect(t,!worker_complete(&b,"alice","dev_a",r,1000))
	testing.expect(t,worker_complete(&b,"alice","dev_a",r,999))
	text,done:=worker_result(&b,job.request_id,job.generation);testing.expect(t,done && text=="private result")
	worker_end(&b,job.request_id,job.generation)
	testing.expect(t,!worker_complete(&b,"alice","dev_a",r,999))
	for slot in b.slots do testing.expect(t,!slot.active && slot.result=="" && slot.job=="")
	testing.expect(t,worker_begin(&b,job))
	testing.expect(t,worker_assign(&b,job.request_id,job.generation,"dev_a",7))
	_,stale:=worker_job(&b,"alice","dev_a",job.request_id,job.generation,1,connection_generation=6)
	_,current:=worker_job(&b,"alice","dev_a",job.request_id,job.generation,1,connection_generation=7)
	testing.expect(t,!stale && current)
	testing.expect(t,!worker_complete(&b,"alice","dev_a",r,1,connection_generation=6))
	testing.expect(t,worker_complete(&b,"alice","dev_a",r,1,connection_generation=7))
	worker_end(&b,job.request_id,job.generation)
}
@(test)
test_mcp_request_cancellation_scoped_and_reused_slot_is_safe :: proc(t:^testing.T) {
	r:Request_Registry
	a,ok:=request_begin(&r,"token_a","1");testing.expect(t,ok)
	_,duplicate:=request_begin(&r,"token_a","1");testing.expect(t,!duplicate)
	b,bok:=request_begin(&r,"token_b","1");testing.expect(t,bok)
	request_cancel(&r,"token_a","1")
	testing.expect(t,request_cancelled(&r,a) && !request_cancelled(&r,b))
	request_end(&r,a)
	c,cok:=request_begin(&r,"token_c","1");testing.expect(t,cok && c.slot==a.slot && c.generation!=a.generation)
	request_end(&r,a);testing.expect(t,!request_cancelled(&r,c))
	request_end(&r,b);request_end(&r,c)
}

@(test)
test_mcp_worker_registration_is_owner_device_generation_bound_and_expires :: proc(t:^testing.T) {
	r:Worker_Registrations
	defer worker_registrations_free(&r)
	testing.expect(t,worker_register(&r,"alice","dev_a","tab_1",true,50000,1))
	testing.expect(t,worker_registered(&r,"alice","dev_a","tab_1",49999))
	testing.expect(t,!worker_registered(&r,"bob","dev_a","tab_1",1))
	testing.expect(t,!worker_registered(&r,"alice","dev_b","tab_1",1))
	testing.expect(t,!worker_registered(&r,"alice","dev_a","tab_2",1))
	testing.expect(t,!worker_registered(&r,"alice","dev_a","tab_1",50000))
	testing.expect(t,!worker_register(&r,"alice","dev_a","tab_2",true,60002,1))
	testing.expect(t,worker_register(&r,"alice","dev_a","tab_1",false,50000,2))
	testing.expect(t,!worker_registered(&r,"alice","dev_a","tab_1",2))
	for slot in r.slots do testing.expect(t,!slot.active)
}

// REQ-NMU-3 (incident U1): one client's parallel fan-out (4 list calls plus a recall,
// 5 here) opens one job each and none is refused by the per-owner cap; the cap
// still bounds an owner, and another owner keeps its own room.
@(test)
test_worker_broker_parallel_fan_out_of_five_is_admitted_and_the_cap_still_bounds :: proc(t:^testing.T) {
	context.allocator=runtime.heap_allocator() // threads are created from here
	b:Worker_Broker
	Begin_Job :: struct {b:^Worker_Broker,job:vault.Control_Job,ok:bool}
	jobs:[5]Begin_Job
	threads:[5]^thread.Thread
	for i in 0..<len(jobs) {
		jobs[i]={b=&b,job=vault.Control_Job{owner="alice",request_id=fmt.aprintf("req_%d",i),generation="g",payload="p",deadline_ms=1000}}
		threads[i]=thread.create_and_start_with_poly_data(&jobs[i],proc(j:^Begin_Job) {j.ok=worker_begin(j.b,j.job)})
	}
	for th in threads {thread.join(th);thread.destroy(th)}
	for j in jobs do testing.expect(t,j.ok,"every call of the fan-out gets a job slot")
	for i in len(jobs)..<WORKER_OWNER_JOB_MAX do testing.expect(t,worker_begin(&b,vault.Control_Job{owner="alice",request_id=fmt.tprintf("req_%d",i),generation="g",payload="p",deadline_ms=1000}))
	testing.expect(t,!worker_begin(&b,vault.Control_Job{owner="alice",request_id="req_over",generation="g",payload="p",deadline_ms=1000}),"the per-owner cap still holds")
	testing.expect(t,worker_begin(&b,vault.Control_Job{owner="bob",request_id="req_bob",generation="g",payload="p",deadline_ms=1000}))
	for i in 0..<WORKER_OWNER_JOB_MAX do worker_end(&b,fmt.tprintf("req_%d",i),"g")
	worker_end(&b,"req_bob","g")
	for j in jobs do delete(j.job.request_id)
	for slot in b.slots do testing.expect(t,!slot.active)
}

// The same fan-out is not refused "busy" by the per-token request registry first.
@(test)
test_mcp_request_registry_admits_a_parallel_fan_out_per_token :: proc(t:^testing.T) {
	r:Request_Registry
	handles:[REQUEST_KEY_MAX]Request_Handle
	for i in 0..<REQUEST_KEY_MAX {
		h,ok:=request_begin(&r,"token_a",fmt.tprintf("%d",i));testing.expect(t,ok);handles[i]=h
	}
	_,over:=request_begin(&r,"token_a","over");testing.expect(t,!over)
	testing.expect(t,REQUEST_KEY_MAX>=5)
	for h in handles do request_end(&r,h)
}

// A bridge reply that found no open job is classified for the hub log with how late
// it came; nothing but public slot fields is read.
@(test)
test_worker_late_reply_is_classified_with_its_lateness :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:Worker_Broker
	job:=vault.Control_Job{owner="alice",request_id="req_l",generation="gen_l",payload="private",deadline_ms=4000}
	testing.expect(t,worker_begin(&b,job))
	testing.expect(t,worker_assign(&b,job.request_id,job.generation,"dev_b",3))
	worker_unclaim(&b,job.request_id,job.generation,"dev_b",1500)
	reason,late:=worker_late(&b,job.request_id,job.generation,job.deadline_ms,2100)
	testing.expect_value(t,reason,Worker_Late_Reason.Released);testing.expect_value(t,late,i64(600))
	reason,late=worker_late(&b,job.request_id,job.generation,job.deadline_ms,4250)
	testing.expect_value(t,reason,Worker_Late_Reason.Past_Deadline);testing.expect_value(t,late,i64(250))
	worker_end(&b,job.request_id,job.generation)
	reason,late=worker_late(&b,job.request_id,job.generation,job.deadline_ms,3000)
	testing.expect_value(t,reason,Worker_Late_Reason.Ended);testing.expect_value(t,late,i64(-1))
	testing.expect_value(t,WORKER_LATE_REASON_TEXT[.Released],"released")
}

@(test)
test_worker_owner_registered_sees_only_live_registrations_of_that_owner :: proc(t:^testing.T) {
	r:Worker_Registrations
	defer worker_registrations_free(&r)
	testing.expect(t,!worker_owner_registered(&r,"alice",1))
	testing.expect(t,worker_register(&r,"alice","dev_a","tab_1",true,50000,1))
	testing.expect(t,worker_owner_registered(&r,"alice",49999))
	testing.expect(t,!worker_owner_registered(&r,"bob",2))
	testing.expect(t,!worker_owner_registered(&r,"alice",50000))
}
