package http

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// F7 (REQ-NMU-3/4): the standalone hub runs with Odin's no-op logger, so the MCP
// diagnostic lines must go to stderr like the hub's other visible diagnostics.
// These tests install the no-op logger (as ham-hub has) and capture the exact bytes
// the real call sites write.

@(private="file")
Diag_Bridge :: struct {calls:int}
@(private="file")
diag_silent_bridge :: proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string) {
	(^Diag_Bridge)(ctx).calls+=1
	_=mcp.bridge_route_add(route,"brg_diag")
	route.kind,route.reason=.Local,.Failed
	return "",false,""
}

// The emitter itself: no-op logger -> stderr with a journald priority; an installed
// logger gets the line instead and nothing goes to stderr.
@(test)
test_nmu7_diag_line_goes_to_stderr_only_under_the_no_op_logger :: proc(t:^testing.T) {
	captured:=strings.builder_make(context.temp_allocator)
	mcp.diag_capture=&captured;defer mcp.diag_capture=nil
	{
		context.logger=runtime.default_logger()
		mcp.diag_line(.Warning,"mcp: w")
		mcp.diag_line(.Info,"mcp: i")
	}
	testing.expect_value(t,strings.to_string(captured),"<4>mcp: w\n<6>mcp: i\n")
	// The test runner's logger is a real one: the line goes there, not to stderr.
	strings.builder_reset(&captured)
	testing.expect(t,context.logger.procedure!=runtime.default_logger_proc)
	mcp.diag_line(.Warning,"mcp: w")
	testing.expect_value(t,strings.to_string(captured),"")
}

// The late-reply tests share the hub-wide limiter.
@(private="file")
diag_late_mu: sync.Mutex

// F1's late-reply drop, through the proc mcp_bridge_result calls on both drop paths.
@(test)
test_nmu7_late_reply_drop_reaches_stderr :: proc(t:^testing.T) {
	sync.mutex_lock(&diag_late_mu);defer sync.mutex_unlock(&diag_late_mu)
	mcp.diag_limit_reset_for_test(&mcp.diag_late_reply_limit)
	workers:mcp.Worker_Broker
	job:=vault.Control_Job{owner="usr_diag",request_id="req_diag",generation="gen_diag",operation="read",payload="{}",deadline_ms=1_000_000}
	if !testing.expect(t,mcp.worker_begin(&workers,job)) do return
	defer mcp.worker_end(&workers,job.request_id,job.generation)
	testing.expect(t,mcp.worker_assign(&workers,job.request_id,job.generation,"dev_diag"))
	mcp.worker_unclaim(&workers,job.request_id,job.generation,"dev_diag",1000)
	captured:=strings.builder_make(context.temp_allocator)
	mcp.diag_capture=&captured;defer mcp.diag_capture=nil
	{
		context.logger=runtime.default_logger()
		reply:=vault.Control_Reply{request_id=job.request_id,generation=job.generation,deadline_ms=job.deadline_ms,result="sealed secret result"}
		mcp_log_late_reply(&workers,"brg_diag",reply,1640)
	}
	out:=strings.to_string(captured)
	testing.expect_value(t,out,"<4>mcp: late bridge reply dropped bridge=brg_diag request_id=req_diag reason=released late_ms=640\n")
	testing.expect(t,!strings.contains(out,"secret"),"no payload")
}

// A bridge flooding unmatched reply frames gets DIAG_LATE_REPLY_PER_WINDOW lines a
// window; the rest are counted in one suppressed line when the next window opens.
@(test)
test_nmu7_late_reply_flood_is_rate_limited_with_a_suppressed_count :: proc(t:^testing.T) {
	sync.mutex_lock(&diag_late_mu);defer sync.mutex_unlock(&diag_late_mu)
	mcp.diag_limit_reset_for_test(&mcp.diag_late_reply_limit)
	defer mcp.diag_limit_reset_for_test(&mcp.diag_late_reply_limit)
	workers:mcp.Worker_Broker // no open jobs: every reply is reason=ended
	captured:=strings.builder_make(context.temp_allocator)
	mcp.diag_capture=&captured;defer mcp.diag_capture=nil
	N::mcp.DIAG_LATE_REPLY_PER_WINDOW
	K::7
	reply:=vault.Control_Reply{request_id="req_flood",generation="gen_flood"}
	{
		context.logger=runtime.default_logger()
		for i in 0..<N+K do mcp_log_late_reply(&workers,"brg_flood",reply,10_000+i64(i))
	}
	out:=strings.to_string(captured)
	testing.expect_value(t,strings.count(out,"\n"),N)
	testing.expect_value(t,strings.count(out,"<4>mcp: late bridge reply dropped bridge=brg_flood request_id=req_flood reason=ended late_ms=-1\n"),N)
	testing.expect(t,!strings.contains(out,"suppressed"))
	strings.builder_reset(&captured)
	{
		context.logger=runtime.default_logger()
		mcp_log_late_reply(&workers,"brg_flood",reply,10_000+mcp.DIAG_LATE_REPLY_WINDOW_MS)
	}
	testing.expect_value(t,strings.to_string(captured),
		"<4>mcp: late bridge reply lines suppressed count=7\n<4>mcp: late bridge reply dropped bridge=brg_flood request_id=req_flood reason=ended late_ms=-1\n")
}

// F3's route line, through the whole MCP request path (handler -> device transform).
@(test)
test_nmu7_device_job_route_line_reaches_stderr :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t,true);defer mcp_control_close(f)
	b:Diag_Bridge
	f.h.bridge_ctx=&b;f.h.bridge_transform=diag_silent_bridge
	captured:=strings.builder_make(context.temp_allocator)
	mcp.diag_capture=&captured;defer mcp.diag_capture=nil
	body:string
	{
		context.logger=runtime.default_logger()
		body=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture"}}}`).body
	}
	testing.expectf(t,strings.contains(body,mcp.MCP_DEVICE_TIMEOUT) && b.calls==1,"timeout: %s",body)
	testing.expect_value(t,strings.to_string(captured),"<6>mcp device_job route=local reason=failed start=- bridge=brg_diag tried=1\n")
}
