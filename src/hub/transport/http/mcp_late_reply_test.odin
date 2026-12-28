package http

import "core:strings"
import "core:testing"
import mcp "odin_test:hub/service/mcp"

// REQ-NMU-3: a dropped late bridge reply is logged with fixed words, the request id
// and its lateness; ids that are not id-shaped are never echoed, and no payload is.
@(test)
test_nmu3_late_reply_log_line_is_fixed_words_id_and_lateness :: proc(t:^testing.T) {
	line:=mcp_late_reply_line("brg_a","req_1",mcp.Worker_Late_Reason.Released,640)
	testing.expect_value(t,line,"mcp: late bridge reply dropped bridge=brg_a request_id=req_1 reason=released late_ms=640")
	line=mcp_late_reply_line("brg_a","req_2",.Past_Deadline,12)
	testing.expect(t,strings.contains(line,"reason=past_deadline late_ms=12"),line)
	line=mcp_late_reply_line("brg_a","secret payload\n{\"x\":1}",.Ended,-1)
	testing.expect_value(t,line,"mcp: late bridge reply dropped bridge=brg_a request_id=invalid reason=ended late_ms=-1")
	testing.expect(t,strings.contains(mcp_late_reply_line("brg_a",strings.repeat("a",129,context.temp_allocator),.Ended,-1),"request_id=invalid"))
}
