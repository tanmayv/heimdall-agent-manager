package http

import "core:strings"
import "core:testing"
import mcp "odin_test:hub/service/mcp"

// Every tool's bare refusal names an argument it takes and tools that exist.
@(test)
test_mcp_tool_errors_name_an_argument_and_a_tool :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	tools:=mcp_argument_tools(t)
	known :: proc(tools:[]MCP_Tool_Schema,name:string)->bool {for tool in tools do if tool.name==name do return true;return false}
	words :: proc(text:string)->[]string {s,_:=strings.replace_all(text,",","");return strings.fields(s)}
	// A tool of several operations answers as the operation called.
	Case :: struct {tool:MCP_Tool_Schema,operation:string}
	cases:=make([dynamic]Case)
	next: for tool in tools {
		for group in mcp.TOOL_GROUPS do if group.name==tool.name {
			for operation in group.operations do append(&cases,Case{tool,operation.tool})
			continue next
		}
		append(&cases,Case{tool,tool.name})
	}
	for item in cases {
		tool:=item.tool
		text:=mcp.tool_error(item.operation,"not_found")
		rest,_:=strings.replace_all(strings.trim_prefix(text,"not_found: check "),",","")
		halves:=strings.split(rest," with ")
		if !testing.expectf(t,strings.has_prefix(text,"not_found: check ") && len(halves)==2,"%s: %s",tool.name,text) do continue
		arguments:=0
		for word in words(halves[0]) do if word!="and" && word!="or" {
			testing.expectf(t,word in tool.inputSchema.properties,"%s takes no %s",tool.name,word)
			arguments+=1
		}
		reads:=0
		for word in words(halves[1]) do if word!="and" && word!="or" {testing.expectf(t,known(tools,word),"%s: unknown tool %s",tool.name,word);reads+=1}
		testing.expect(t,arguments>0 && reads>0)
		if "expected_revision" not_in tool.inputSchema.properties do continue
		text=mcp.tool_error(item.operation,"revision_conflict")
		read:=strings.trim_prefix(text,"revision_conflict: read ")
		read=read[:max(strings.index(read," again"),0)]
		testing.expectf(t,known(tools,read) && strings.has_suffix(text," as expected_revision"),"%s: %s",tool.name,text)
	}
	// Only the two bare codes are extended.
	for code in ([]string{"conflict: task_draft","idempotency_conflict","request_failed","not_found: check bridge_id with bridges.list"}) do testing.expect_value(t,mcp.tool_error("tasks.update",code),code)
	testing.expect_value(t,mcp.tool_error("chains.update","revision_conflict"),"revision_conflict: read chains.get again and review what changed, then send its configuration_revision as expected_revision")
	testing.expect_value(t,mcp.tool_error("instances.create","revision_conflict"),"revision_conflict: read agents.get again and review what changed, then send its revision as expected_revision")
}
