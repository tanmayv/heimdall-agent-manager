package vault

import "core:strings"
import "core:testing"

@(test)
test_control_recall_stays_inside_the_read_consent :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	tasks:="mcp:chains mcp:tasks:read"
	both:="mcp:chains mcp:tasks:read mcp:memories:read"
	testing.expect(t,control_job_scope_ok(tasks,CONTROL_RECALL_TOOL,"recall"))
	for operation in ([]string{"read","seal","seal_resource"}) do testing.expect(t,!control_job_scope_ok(tasks,CONTROL_RECALL_TOOL,operation))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:memories:read",CONTROL_RECALL_TOOL,"recall"))
	// The operation cannot be borrowed by another tool.
	for tool in ([]string{"","tasks.get","chains.list","memories.list"}) do testing.expect(t,!control_job_scope_ok(both,tool,"recall"))
	for kind in ([]string{"chain","task","comment"}) do testing.expect(t,control_recall_kind_ok(tasks,kind))
	testing.expect(t,!control_recall_kind_ok(tasks,"memory") && control_recall_kind_ok(both,"memory"))
	// Reading sealed topics does not grant searching their text.
	for kind in ([]string{"message","topic","topic-section","all",""}) do testing.expect(t,!control_recall_kind_ok("mcp:chains mcp:tasks:read mcp:memories:read mcp:topics:read",kind),kind)
	open:="mcp:chains mcp:tasks:read mcp:messages:read mcp:topics:open"
	testing.expect(t,control_recall_kind_ok(open,"message") && control_recall_kind_ok(open,"topic") && !control_recall_kind_ok(open,"memory"))
	testing.expect(t,control_job_scope_ok(open,"messages.read","read") && control_job_scope_ok(open,"topics.read","read"))
	testing.expect(t,!control_job_scope_ok(both,"messages.read","read") && !control_job_scope_ok("mcp:chains mcp:topics:read","topics.read","read"))
	// Appended last, so scopes signed before keep their meaning.
	testing.expect(t,control_scopes_valid("mcp:chains mcp:claims mcp:messages:read mcp:topics:open") && !control_scopes_valid("mcp:chains mcp:messages:read mcp:claims"))
	good:=Control_Recall_Request{query="timeout decision",kinds={"task"},limit=5}
	testing.expect(t,control_recall_request_ok(tasks,good))
	bad:=[]Control_Recall_Request{
		{query="t",kinds={"task"},limit=5},
		{query=strings.repeat("x",CONTROL_RECALL_QUERY_MAX+1),kinds={"task"},limit=5},
		{query="timeout",kinds={},limit=5},
		{query="timeout",kinds={"memory"},limit=5},
		{query="timeout",kinds={"task"},limit=0},
		{query="timeout",kinds={"task"},limit=CONTROL_RECALL_LIMIT_MAX+1},
		{query="timeout",kinds={"task"},limit=5,chain_id="chain_a,chain_b"},
	}
	for request in bad do testing.expectf(t,!control_recall_request_ok(tasks,request),"%v",request)
}
