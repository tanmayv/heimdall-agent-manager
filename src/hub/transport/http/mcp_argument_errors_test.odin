#+feature dynamic-literals
package http

import "core:encoding/json"
import "core:strings"
import "core:testing"

MCP_ARGUMENT_SECRET :: "Private caller text"
MCP_Tool_Schema :: struct {name,description:string,inputSchema:struct {required:[]string,properties:json.Object}}
mcp_argument_tools :: proc(t:^testing.T)->[]MCP_Tool_Schema {
	tools:[]MCP_Tool_Schema
	testing.expect(t,json.unmarshal_string(#load("mcp_tools.json",string),&tools,.JSON,context.temp_allocator)==nil && len(tools)>50)
	return tools
}
mcp_argument_sample :: proc(tool,field:string)->json.Value {
	runtime:=json.Object{"provider"=json.String("codex"),"model"=json.String("default")}
	if tool=="fleet.apply" do switch field {
	case "expected_revision":return json.Integer(0)
	case "default_runtime":return runtime
	case "overrides":return json.Array{}
	}
	if tool=="topics.read" && field=="topic_id" do return json.String("ktop_a")
	if mcp_topic_tool(tool) do switch field {
	case "expected_revision": return json.Integer(1)
	case "key_tag": return json.String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	case "topic_id": return json.String("ktop_a")
	case "sections": return json.Array{json.String(mq_http_seal("sample section"))}
	case "header", "review_text", "sealed_key", "freshness": return json.String(mq_http_seal("sample token"))
	}
	if tool=="instances.attach_external" || tool=="instances.update_external" || tool=="instances.detach_external" || tool=="work.start" do switch field {
	case "expected_revision":return json.Integer(1)
	case "kind":return json.String("claude_cloud")
	case "conversation_url":return json.String("https://claude.ai/code/session_a")
	}
	switch field {
	case "expected_revision":return json.String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	case "acceptance":return json.Array{json.String("ok")}
	case "agent_id","assignee_agent_id","coordinator_agent_id":return json.String("agt_a")
	case "agent_instance_id":return json.String("inst_a")
	case "outcome":return json.String("done")
	case "application_id":return json.String("fleet_apply_a")
	case "artifact_id":return json.String("art_a")
	case "thread_id":return json.String("ath_a")
	case "bridge_id":return json.String("brg_a")
	case "chain_id":return json.String("chain_a")
	case "issue_id":return json.String("iss_a")
	case "memory_id":return json.String("mem_a")
	case "project_id":return json.String("proj_a")
	case "task_id":return json.String("task_a")
	case "app_id":return json.String("app_a")
	case "run_id":return json.String("apprun_a")
	case "env":return json.String("prod")
	case "action":
		if tool=="apps.configure" do return json.String("check")
		if tool=="apps.control" do return json.String("stop")
		return json.String("recheck") if tool=="tasks.control" else json.String("caps")
	case "manifest_path":return json.String(".ninjy/apps/a.json")
	case "scope_kind":return json.String("global")
	case "release":return json.Object{"kind"=json.String("branch"),"ref"=json.String("main")}
	case "content_type":return json.String("text/plain")
	case "max_parallel":return json.Integer(2)
	case "operation_tool":return json.String("instances.start")
	}
	return json.String("sample")
}
// The smallest accepted call: the schema's required fields plus what a
// conditional rule of that tool needs.
mcp_argument_minimum :: proc(tool:MCP_Tool_Schema)->json.Object {
	args:=make(json.Object)
	for field in tool.inputSchema.required do args[field]=mcp_argument_sample(tool.name,field)
	extra:[]string
	switch tool.name {
	case "tasks.update","chains.update","memories.update","issues.update":extra=[]string{"title"}
	case "projects.update","agents.update","apps.update":extra=[]string{"name"}
	// The rename mode; a new version (content + base_version) needs no revision.
	case "artifacts.update":extra=[]string{"name","expected_revision"}
	case "chains.configure":extra=[]string{"max_parallel"}
	// provider, provider_profile and model, unless provider_group_id stands in.
	case "instances.create","instances.reconfigure":extra=[]string{"provider","provider_profile","model"}
	case "work.start":extra=[]string{"title","goal"} // or task_id
	case "artifacts.create":extra=[]string{"content","content_type"}
	case "apps.runs":extra=[]string{"run_id"}
	}
	for field in extra do args[field]=mcp_argument_sample(tool.name,field)
	return args
}
mcp_argument_copy :: proc(args:json.Object)->json.Object {
	out:=make(json.Object)
	for key,value in args do out[key]=value
	return out
}
mcp_argument_refused :: proc(t:^testing.T,tool:string,args:json.Object,want:string,loc:=#caller_location) {
	parsed,ok:=mcp_arguments(tool,args)
	testing.expectf(t,!ok && parsed.refusal==want,"%s: want %q, got ok=%v %q",tool,want,ok,parsed.refusal,loc=loc)
}

// Every tool names the field that is missing, unusable or not its own, and never
// repeats what was sent.
@(test)
test_mcp_argument_refusals_name_the_schema_field :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	for tool in mcp_argument_tools(t) {
		minimum:=mcp_argument_minimum(tool)
		parsed,ok:=mcp_arguments(tool.name,minimum)
		testing.expectf(t,ok,"%s minimum: %s",tool.name,parsed.refusal)
		for field in tool.inputSchema.required {
			// The mutation itself answers assignee_required (REQ-SCHED-3).
			if tool.name=="tasks.create" && field=="assignee_agent_id" do continue
			args:=mcp_argument_copy(minimum);delete_key(&args,field)
			mcp_argument_refused(t,tool.name,args,strings.concatenate({"invalid_arguments: ",field," is required"}))
		}
		for field in tool.inputSchema.properties {
			args:=mcp_argument_copy(minimum)
			args[field]=json.Array{json.Object{MCP_ARGUMENT_SECRET=json.String(MCP_ARGUMENT_SECRET)}}
			mcp_argument_refused(t,tool.name,args,strings.concatenate({"invalid_arguments: ",field," is invalid"}))
		}
		args:=mcp_argument_copy(minimum);args[MCP_ARGUMENT_SECRET]=json.String(MCP_ARGUMENT_SECRET)
		mcp_argument_refused(t,tool.name,args,"invalid_arguments: unknown field; see the tool's inputSchema")
		for other in ([]string{"retry_request_id","vcs_kind","timeout_ms","priority"}) {
			if _,own:=tool.inputSchema.properties[other];own do continue
			extra:=mcp_argument_copy(minimum);extra[other]=json.String(MCP_ARGUMENT_SECRET)
			mcp_argument_refused(t,tool.name,extra,strings.concatenate({"invalid_arguments: ",other," is not accepted"}))
		}
		text,_:=mcp_arguments(tool.name,json.String(MCP_ARGUMENT_SECRET))
		testing.expect_value(t,text.refusal,"invalid_arguments: arguments must be an object")
	}
}

@(test)
test_mcp_argument_refusals_for_combinations_and_wire :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	revision:=`"expected_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"`
	chain:=strings.concatenate({`"chain_id":"chain_a","request_id":"r",`,revision})
	task:=strings.concatenate({chain,`,"task_id":"task_a"`})
	move:=strings.concatenate({`"request_id":"r",`,revision,`,"agent_instance_id":"inst_a","bridge_id":"brg_a","project_id":"","provider":"codex","provider_profile":"codex","model":"m"`})
	for step in ([]struct {tool,args,want:string}{
		{"tasks.update",task,"at least one field to change is required"},
		{"tasks.update",strings.concatenate({task,`,"goal":"g"`}),"reason is required"},
		{"tasks.update",strings.concatenate({task,`,"priority":"p9"`}),"priority is invalid"},
		{"tasks.control",strings.concatenate({task,`,"action":"hold"`}),"reason is required"},
		{"tasks.control",strings.concatenate({task,`,"action":"approve"`}),"action is invalid"},
		{"chains.configure",strings.concatenate({chain,`,"action":"caps"`}),"max_parallel or review_reserve is required"},
		{"chains.configure",strings.concatenate({chain,`,"action":"caps","max_parallel":2,"capacity":1`}),"capacity is not accepted"},
		{"chains.configure",strings.concatenate({chain,`,"action":"publish","agent_id":"agt_a"`}),"agent_id is not accepted"},
		{"chains.configure",strings.concatenate({chain,`,"action":"fleet","agent_id":"agt_a"`}),"bridge_id is required"},
		{"chains.configure",strings.concatenate({chain,`,"action":"publish","review_reserve":1`}),"review_reserve is not accepted"},
		{"chains.update",chain,"title, description or action is required"},
		{"chains.update",strings.concatenate({chain,`,"title":"t","action":"cancel"`}),"title is not accepted"},
		{"chains.update",strings.concatenate({chain,`,"action":"cancel","summary":"s"`}),"summary is not accepted"},
		{"chains.update",strings.concatenate({chain,`,"action":"complete","summary":"s"`}),"work_revision is required"},
		{"chains.update",strings.concatenate({chain,`,"action":"complete","work_revision":1`}),"summary is required"},
		{"chains.create",`"title":"t","coordinator_agent_id":"agt_a","bridge_id":"brg_a","request_id":"r"`,"request_id is not accepted"},
		{"chains.list",`"limit":101`,"limit is invalid"},
		{"events.wait",`"chain_id":"chain_a","limit":201`,"limit is invalid"},
		{"tasks.get",`"chain_id":"chain_a","task_id":"task_a","comment_limit":5`,"comment_limit is not accepted"},
		{"issues.get",`"issue_id":"iss_a","comment_cursor":"c"`,"comment_cursor is not accepted"},
		{"memories.update",strings.concatenate({`"memory_id":"mem_a","request_id":"r",`,revision}),"at least one field to change is required"},
		{"artifacts.create",`"request_id":"r","name":"n","entry":"i.html"`,"files is required"},
		{"artifacts.create",`"request_id":"r","name":"n","content":"{broken","content_type":"application/json"`,"content is invalid"},
		{"artifacts.create",`"request_id":"r","name":"n","content":"x","entry":"i.html"`,"content is not accepted"},
		{"providers.list",`"bridge_id":"brg_a","model_cursor":"c"`,"provider_profile is required"},
		{"instances.reconfigure",strings.concatenate({move,`,"retry_request_id":"old"`}),"expected_operation_revision is required"},
		{"instances.reconfigure",strings.concatenate({move,`,"expected_operation_revision":2`}),"retry_request_id is required"},
		{"instances.reconfigure",strings.concatenate({move,`,"retry_request_id":"r","expected_operation_revision":2`}),"retry_request_id is invalid"},
		{"fleet.read",`"bridge_id":"brg_a","application_id":"fleet_apply_a"`,"application_id is not accepted"},
		{"skills.install",`"slug":"notes","scope_kind":"project"`,"scope_id is required"},
		{"skills.install",`"slug":"notes","scope_kind":"global","scope_id":"proj_a"`,"scope_id is not accepted"},
		{"skills.install",`"slug":"notes","scope_kind":"everyone"`,"scope_kind is invalid"},
		{"skills.install",`"slug":"notes","scope_kind":"global","pinned_revision":-1`,"pinned_revision is invalid"},
		{"skills.get",`"slug":"Not A Slug"`,"slug is invalid"},
		{"skills.get",`"slug":"notes","revision":0`,"revision is invalid"},
		{"skills.list",`"limit":101`,"limit is invalid"},
		{"skills.list",`"source":"gallery"`,"source is invalid"},
		{"skills.usage",`"events":true,"group_by":"day"`,"group_by is not accepted"},
		{"skills.usage",`"cursor":"5"`,"cursor is not accepted"},
		{"skills.usage",`"events":true,"limit":201`,"limit is invalid"},
		{"skills.usage",`"group_by":"week"`,"group_by is invalid"},
	}) {
		value,err:=json.parse_string(strings.concatenate({"{",step.args,"}"}),parse_integers=true)
		obj,_:=value.(json.Object)
		testing.expectf(t,err==nil,"%s",step.args)
		mcp_argument_refused(t,step.tool,obj,strings.concatenate({"invalid_arguments: ",step.want}))
	}
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	for step in ([]struct {params,want:string}{
		{`{"name":"chains.get","arguments":{"chain_id":"Private caller text"}}`,`"message":"invalid_arguments: chain_id is invalid"`},
		{`{"name":"chains.get"}`,`"message":"invalid_arguments: chain_id is required"`},
		{`{"name":"Private caller text","arguments":{}}`,`"message":"unknown_tool"`},
		{`{"arguments":{}}`,`"message":"unknown_tool"`},
	}) {
		response:=mcp_control_request(&f.h,f.token,strings.concatenate({`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":`,step.params,`}`}))
		testing.expectf(t,strings.contains(response.body,"-32602") && strings.contains(response.body,step.want) && !strings.contains(response.body,MCP_ARGUMENT_SECRET),"%s",response.body)
	}
	// A cursor past the end is this read's only argument error after parsing.
	past:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"chains.list","arguments":{"cursor":"999"}}}`)
	testing.expectf(t,strings.contains(past.body,"invalid_arguments: cursor is invalid"),"%s",past.body)
}

// Field names in refusals are the schema's, and no two tools share a description.
@(test)
test_mcp_tools_have_own_descriptions_and_known_fields :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	seen:=make(map[string]string)
	fields:=make(map[string]bool)
	for tool in mcp_argument_tools(t) {
		other,shared:=seen[tool.description]
		testing.expectf(t,tool.description!="" && !shared,"%s shares the description of %s",tool.name,other)
		seen[tool.description]=tool.name
		testing.expectf(t,len(tool.description)<=MCP_CLIENT_TEXT_MAX,"%s: description is %d bytes, over %d",tool.name,len(tool.description),MCP_CLIENT_TEXT_MAX)
		for field in tool.inputSchema.properties do fields[field]=true
	}
	for name in MCP_FIELD_NAMES {
		legacy := name=="roles" || name=="agent_ids" || name=="bridge_ids" || name=="project_ids" || name=="template_ids"
		testing.expectf(t,fields[name] || legacy,"%s is no tool's field",name)
	}
	known:=make(map[string]bool)
	for name in MCP_FIELD_NAMES do known[name]=true
	for field in fields do testing.expectf(t,known[field],"%s is missing from MCP_FIELD_NAMES",field)
}

// The tools that start agents point a caller logging its own work to the one that does not.
@(test)
test_mcp_dispatching_tools_send_self_logging_to_work_records :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	tools:[]MCP_Tool_Schema
	if !testing.expect(t,json.unmarshal_string(#load("mcp_tools.json",string),&tools,.JSON,context.temp_allocator)==nil) do return
	want:=[?][2]string{
		{"tasks.create","Not for logging work you are doing yourself, because the assignee would be launched to do it again; use work.start"},
		{"chains.create","Not for logging work you are doing yourself, because the coordinator starts running at once; use work.start"},
		{"tasks.comment","it starts no agent"},
		{"instances.attach_external","to record your own work use work.start"},
		{"work.start","It launches no Ninjy agent"},
		{"work.finish","not checked by Ninjy"},
		// Moving work to another provider: what is written must stand on its own.
		{"work.start","an agent without this chat could do the work"},
		{"work.start","pass task_id with take_over true"},
		{"work.start","Never take over on your own"},
		{"work.finish","use handoff when the work goes on in another conversation or provider"},
		{"work.finish","another provider can continue from it alone"},
		{"tasks.comment","never only a local path"},
		{"tasks.get","set include_comments true"},
		{"chains.list","began in another AI tool"},
		{"artifacts.create","any provider can open it later"},
	}
	for pair in want {
		found:=false
		for tool in tools do if tool.name==pair[0] {found=true;testing.expectf(t,strings.contains(tool.description,pair[1]),"%s lost %q",pair[0],pair[1])}
		testing.expectf(t,found,"%s is not in the catalog",pair[0])
	}
}
