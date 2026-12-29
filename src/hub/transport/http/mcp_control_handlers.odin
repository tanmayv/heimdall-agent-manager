#+feature dynamic-literals
package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import auth "odin_test:hub/service/auth"
import card "odin_test:hub/service/card"
import events "odin_test:hub/service/events"
import eventinbox "odin_test:hub/service/eventinbox"
import nats "odin_test:lib/nats"
import mcp "odin_test:hub/service/mcp"
import tc "odin_test:hub/service/taskchain"
import vault "odin_test:lib/vault"

MCP_Control_Handlers :: struct {
	delegation:^MCP_Delegation_Handlers,
	topic_cards:^card.Card_Service,
	control:mcp.Control_Service,
	bus:^events.User_Event_Bus,
	inbox:^eventinbox.Service,
	workers:mcp.Worker_Broker,
	registrations:mcp.Worker_Registrations,
	requests:mcp.Request_Registry,
	create_ctx:rawptr,
	create:mcp.Control_Create_Proc,
	comment:mcp.Control_Comment_Proc,
	message:mcp.Control_Message_Proc,
	mutate_task:mcp.Control_Task_Mutate_Proc,
	mutate_catalog:mcp.Catalog_Mutate_Proc,
	runtime:mcp.Runtime_Proc,
	fleet:mcp.Fleet_Proc,
	mutate_resource:mcp.Resource_Mutate_Proc,
	apps:mcp.Apps_Proc,
	mutate_apps:mcp.Apps_Write_Proc,
	skills:mcp.Skills_Proc,
	mutate_skills:mcp.Skills_Write_Proc,
	mutate_external:mcp.External_Write_Proc,
	work:mcp.Work_Write_Proc,
	work_pending:mcp.Work_Pending_Proc,
	history:mcp.History_Proc,
	answer:mcp.Answer_Proc,
	inbox_read:mcp.External_Inbox_Read_Proc,
	inbox_ack:mcp.External_Inbox_Ack_Proc,
	inbox_send:mcp.External_Inbox_Send_Proc,
	// Optional approved enrolled-bridge transport. It receives no client token.
	bridge_ctx:rawptr,
	// result, ok, and a fixed hint phrase (C7b) shown after the device fallback fails.
	// route is this request's routing record (REQ-NMU-4): the transform never sends to
	// a bridge it lists as tried, adds the one it sends to, and notes what happened.
	bridge_transform:proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(string,bool,string),
	// Optional wake probe (P-cloud4 M0): ready = a bridge not tried in route is
	// eligible for job now; waiting = the owner's cloud bridge is starting or
	// connected-but-not-eligible, so the device job keeps waiting; hint = its current
	// fixed phrase. No side effect.
	bridge_wait:proc(ctx:rawptr,job:vault.Control_Job,route:^mcp.Bridge_Route)->(ready:bool,waiting:bool,hint:string),
}
// 64KiB agent instructions may expand sixfold when JSON-escaped; typed tool
// field limits remain stricter than this bounded transport envelope.
MCP_CONTROL_MAX_BODY_BYTES :: 512*1024
// artifacts.create with entry/files only: 15 MiB of decoded bundle content as
// base64 (x4/3) or JSON-escaped text, plus metadata. Every other method/tool is
// still refused above MCP_CONTROL_MAX_BODY_BYTES after the parse.
MCP_CONTROL_MAX_ARTIFACT_BODY_BYTES :: 48*1024*1024
#assert(MCP_CONTROL_MAX_ARTIFACT_BODY_BYTES<=MAX_HTTP_REQUEST_BYTES)
mcp_control_register_routes :: proc(r:^Router,h:^MCP_Control_Handlers) {
	router_add(r,"ANY",MCP_PATH,h,mcp_control_handler)
	router_add(r,"GET",MCP_OAUTH+"/jobs",h,mcp_worker_handler)
	router_add(r,"POST",MCP_OAUTH+"/jobs",h,mcp_worker_handler)
	router_add(r,"POST",MCP_OAUTH+"/worker",h,mcp_worker_registration_handler)
}
mcp_parse_object :: proc(text:string)->(json.Object,bool) {
	if !utf8.valid_string(text) do return nil,false
	parser:=json.make_parser_from_string(text,.JSON,true,context.temp_allocator)
	value,err:=json.parse_value(&parser)
	obj,ok:=value.(json.Object)
	return obj,err==nil && ok && parser.curr_token.kind==.EOF
}
mcp_rpc_error :: proc(id:json.Value,code:int,message:string)->Response {
	return mcp_json(struct {jsonrpc:string,id:json.Value,error:struct {code:int,message:string}}{"2.0",id,{code,message}})
}
mcp_rpc_result :: proc(id,result:json.Value)->Response {
	return mcp_json(struct {jsonrpc:string,id:json.Value,result:json.Value}{"2.0",id,result})
}
mcp_id_ok :: proc(id:json.Value)->bool {
	#partial switch v in id {
	case json.String:return len(v)>0 && len(v)<=128
	case json.Integer:return v>=-9007199254740991 && v<=9007199254740991
	}
	return false
}
mcp_arguments :: proc(name:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	if mcp_topic_tool(name) do return mcp_topic_arguments(name,value)
	if mcp.fleet_tool(name) do return mcp_fleet_arguments(name,value)
	if name=="chains.message" do return mcp_message_arguments(value)
	if mcp.resource_tool(name) do return mcp_resource_arguments(name,value)
	if mcp.apps_tool(name) || mcp.apps_write(name) do return mcp_apps_arguments(name,value)
	if mcp.skills_tool(name) || mcp.skills_write(name) do return mcp_skills_arguments(name,value)
	if mcp.external_tool(name) do return mcp_external_arguments(name,value)
	if mcp.work_tool(name) do return mcp_work_arguments(name,value)
	if name=="work.pending" do return mcp_work_pending_arguments(value)
	if mcp.history_tool(name) do return mcp_history_arguments(name,value)
	if name==mcp.MESSAGES_ANSWER_TOOL do return mcp_answer_arguments(value)
	if name=="recall.search" do return mcp_recall_arguments(value)
	if mcp.inbox_tool(name) do return mcp_inbox_arguments(name,value)
	if mcp.runtime_tool(name) do return mcp_runtime_arguments(name,value)
	if mcp.catalog_tool(name) do return mcp_catalog_arguments(name,value)
	if name=="tasks.create" || name=="tasks.update" || name=="tasks.control" || name=="chains.configure" || name=="chains.update" do return mcp_task_write_arguments(name,value)
	args:mcp.Control_Arguments
	allowed,required:[]string
	switch name {
	case "chains.list":allowed=[]string{"cursor","limit","full_descriptions"}
	case "chains.get":allowed=[]string{"chain_id","task_limit","task_cursor","include_comments","full_descriptions"};required=[]string{"chain_id"}
	case "chains.create":
		allowed=[]string{"title","description","coordinator_agent_id","bridge_id","project_id","provider","provider_profile","model","provider_group_id","provider_group_strategy"}
		required=[]string{"title","coordinator_agent_id","bridge_id"}
	case "events.wait":allowed=[]string{"chain_id","timeout_ms","catalog_cursor","limit"};required=[]string{"chain_id"}
	case "tasks.list":allowed=[]string{"chain_id","limit","cursor","state","assignee_agent_id"};required=[]string{"chain_id"}
	case "tasks.get":allowed=[]string{"chain_id","task_id","include_comments","comment_limit","comment_cursor","comment_id","body_offset"};required=[]string{"chain_id","task_id"}
	case "tasks.comment":allowed=[]string{"chain_id","task_id","request_id","body"};required=allowed
	case:return {refusal="unknown_tool"},false
	}
	obj,ok:=mcp_arguments_object(value)
	if !ok do return mcp_not_object()
	for key,v in obj {
		known:=false;for k in allowed do if key==k do known=true
		if !known do return mcp_extra_field(key)
		switch key {
		case "chain_id":
			s,typed:=v.(json.String);if !typed || !mcp.control_id_ok(string(s)) do return mcp_bad_field(key)
			args.chain_id=string(s)
		case "title":
			s,typed:=v.(json.String);if !typed || len(s)<1 || len(s)>500 || strings.trim_space(string(s))=="" do return mcp_bad_field(key)
			args.title=string(s)
		case "coordinator_agent_id","bridge_id","provider","provider_profile","model":
			s,typed:=v.(json.String);if !typed || len(s)>256 || strings.trim_space(string(s))!=string(s) do return mcp_bad_field(key)
			switch key {
			case "coordinator_agent_id":args.coordinator_agent_id=string(s)
			case "bridge_id":args.bridge_id=string(s)
			case "provider":args.provider=string(s)
			case "provider_profile":args.provider_profile=string(s)
			case "model":args.model=string(s)
			}
		case "provider_group_id":
			s,typed:=v.(json.String);if !typed || !mcp_runtime_id(string(s),"pg_") do return mcp_bad_field(key)
			args.provider_group_id=string(s)
		case "provider_group_strategy":
			s,typed:=v.(json.String);if !typed || (s!="round_robin" && s!="lru" && s!="mru" && s!="ordered") do return mcp_bad_field(key)
			args.provider_group_strategy=string(s)
		case "project_id":
			s,typed:=v.(json.String);if !typed || len(s)<=5 || len(s)>256 || !strings.has_prefix(string(s),"proj_") || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			args.project_id=string(s)
		case "task_id":
			s,typed:=v.(json.String);if !typed || len(s)<=5 || len(s)>256 || !strings.has_prefix(string(s),"task_") || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			args.task_id=string(s)
		case "request_id":
			s,typed:=v.(json.String);if !typed || len(s)<1 || len(s)>256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			args.request_id=string(s)
		case "body":
			s,typed:=v.(json.String);if !typed || len(s)<1 || len(s)>20000 || strings.trim_space(string(s))=="" do return mcp_bad_field(key)
			args.body=string(s)
		case "description":
			s,typed:=v.(json.String);if !typed || len(s)>20000 do return mcp_bad_field(key)
			args.description=string(s)
		case "catalog_cursor":
			s,typed:=v.(json.String); if !typed do return mcp_bad_field(key)
			if _,valid:=eventinbox.catalog_cursor_parse(string(s)); !valid do return mcp_bad_field(key)
			args.catalog_cursor=string(s)
		case "cursor":
			s,typed:=v.(json.String);if !typed || len(s)>2048 || name=="chains.list" && len(s)>20 do return mcp_bad_field(key)
			args.cursor=string(s)
		case "state":
			s,typed:=v.(json.String);if !typed do return mcp_bad_field(key)
			state,valid:=domain.task_state_from_string(string(s));if !valid || domain.task_state_string(state)!=string(s) do return mcp_bad_field(key)
			args.state=string(s)
		case "assignee_agent_id":
			s,typed:=v.(json.String);if !typed || len(s)<5 || len(s)>256 || !strings.has_prefix(string(s),"agt_") || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			args.assignee_agent_id=string(s)
		case "include_comments":
			b,typed:=v.(json.Boolean);if !typed do return mcp_bad_field(key)
			args.include_comments=bool(b)
		case "full_descriptions":
			b,typed:=v.(json.Boolean);if !typed do return mcp_bad_field(key)
			args.full_descriptions=bool(b)
		case "task_limit":
			// chains.get pages its tasks with the shared limit/cursor fields.
			n,typed:=v.(json.Integer);if !typed || n<1 || n>mcp.CHAIN_TASK_PAGE_MAX do return mcp_bad_field(key)
			args.limit=int(n)
		case "task_cursor":
			s,typed:=v.(json.String);if !typed || len(s)>20 do return mcp_bad_field(key)
			args.cursor=string(s)
		case "comment_limit":
			n,typed:=v.(json.Integer);if !typed || n<1 || n>100 do return mcp_bad_field(key)
			args.comment_limit=int(n)
		case "comment_cursor":
			s,typed:=v.(json.String);if !typed || len(s)>2048 do return mcp_bad_field(key)
			args.comment_cursor=string(s)
		case "comment_id":
			s,typed:=v.(json.String);if !typed || len(s)<1 || len(s)>256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key)
			args.comment_id=string(s)
		case "body_offset":
			// A plaintext byte offset; a chunked read never goes past the read limit.
			n,typed:=v.(json.Integer);if !typed || n<0 || n>mcp.CONTROL_COMMENT_READ_MAX_BYTES do return mcp_bad_field(key)
			args.body_offset=int(n)
		case "limit":
			n,typed:=v.(json.Integer);if !typed || n<1 || n>200 || name!="events.wait" && n>100 do return mcp_bad_field(key)
			args.limit=int(n)
		case "timeout_ms":
			n,typed:=v.(json.Integer);if !typed || n<1 || n>25000 do return mcp_bad_field(key)
			args.timeout_ms=int(n)
		}
	}
	if field,missing:=mcp_missing_field(obj,..required);missing do return mcp_need_field(obj,field)
	if name=="tasks.get" && (!args.include_comments || args.comment_id!="") {
		// A chunked read (comment_id) reads one comment, never a page.
		if args.comment_cursor!="" do return mcp_extra_field("comment_cursor")
		if args.comment_limit!=0 do return mcp_extra_field("comment_limit")
	}
	if name=="tasks.get" && args.comment_id=="" {
		if _,present:=obj["body_offset"];present do return mcp_need_field(obj,"comment_id")
	}
	if name=="chains.create" && !mcp.control_coordinator_id_ok(args.coordinator_agent_id) do return mcp_bad_field("coordinator_agent_id")
	if name=="chains.create" && !mcp.control_bridge_id_ok(args.bridge_id) do return mcp_bad_field("bridge_id")
	return args,true
}
mcp_tool_result :: proc(id:json.Value,text:string,is_error:bool)->Response {
	resp:=mcp_json(struct {jsonrpc:string,id:json.Value,result:struct {content:[]struct {type,text:string},isError:bool}}{"2.0",id,{[]struct {type,text:string}{{"text",text}},is_error}})
	resp.sensitive=true
	return resp
}
// U6: what a draft chain runs. Matches publish_chain_impl: publishing is the
// kickoff that makes tasks ready; a draft task cannot be dispatched.
MCP_CHAIN_DRAFT_NOTE :: "draft: the coordinator is running now and plans the work; no task is dispatched to a worker until the coordinator publishes the chain, and then publish_state is published"
MCP_CHAIN_DRAFT_PENDING_NOTE :: "draft: the coordinator starts as soon as its cloud bridge is up (pending_start) and then plans the work; no task is dispatched to a worker until the coordinator publishes the chain, and then publish_state is published"
MCP_CHAIN_DRAFT_NOT_LAUNCHED_NOTE :: "draft: the chain exists but its coordinator was not started (see error); nothing runs and no task is dispatched. Check coordinator_agent_instance_id with instances.get before starting it again; never re-create the chain"
MCP_CHAIN_DRAFT_UNCONFIRMED_NOTE :: "draft: the coordinator's start was not confirmed (see error), so it may or may not be running. Check coordinator_agent_instance_id with instances.get before starting it again; no task is dispatched until the coordinator publishes the chain"
// The note follows the launch outcome (mcp_chain_create.odin): a launch error
// never comes with a note that says the coordinator runs.
mcp_chain_create_state_note :: proc(created:mcp.Control_Created_Chain,code:string)->string {
	if created.chain_id=="" || created.publish_state!="draft" do return ""
	switch code {
	case "":return MCP_CHAIN_DRAFT_PENDING_NOTE if created.pending_start!="" else MCP_CHAIN_DRAFT_NOTE
	case "coordinator_launch_not_dispatched":return MCP_CHAIN_DRAFT_NOT_LAUNCHED_NOTE
	case "coordinator_launch_unconfirmed":return MCP_CHAIN_DRAFT_UNCONFIRMED_NOTE
	}
	return ""
}
// A successful read, held to the result budget (U5, REQ-NMU-7): an oversized
// text becomes a truncation marker with the result size and the next step.
mcp_read_result :: proc(id:json.Value,tool,text:string)->Response {
	bounded,allocated:=mcp.result_budget_text(tool,text)
	defer if allocated do crypto.zero_explicit(raw_data(bounded),len(bounded))
	return mcp_tool_result(id,bounded,false)
}
// A refused call: the codes that need it name the argument or read tool to use.
mcp_tool_error :: proc(id:json.Value,tool,code:string)->Response {return mcp_tool_result(id,mcp.tool_error(tool,code),true)}
mcp_unauthorized :: proc(h:^MCP_Control_Handlers)->Response {
	resp:=mcp_oauth_error("invalid_token",401)
	headers:=make([]contracts.HTTP_Header,len(resp.headers)+1,context.temp_allocator);copy(headers,resp.headers)
	headers[len(resp.headers)]={"WWW-Authenticate",mcp_join("Bearer resource_metadata=\"",h.delegation.origin,"/.well-known/oauth-protected-resource/api/v1/mcp\", scope=\"",mcp.supported_scope_string(),"\"")}
	resp.headers=headers;return resp
}
// Cheap substring screen run before parsing a body over MCP_CONTROL_MAX_BODY_BYTES.
// It only rejects; the parsed-tree check after it stays authoritative.
mcp_large_body_plausible :: proc(body:string)->bool {
	return strings.contains(body,"\"artifacts.create\"") && strings.contains(body,"\"files\"") && strings.contains(body,"\"tools/call\"")
}

// Purpose first, so a model looks work up in Ninjy and records its own there; the
// safety rules follow. Clients cut this text: Claude Code at 4096 characters, at
// 2048 before v2.1.296, and Codex asks for a self-contained first 512. Tests hold both budgets.
MCP_CLIENT_TEXT_MAX :: 2048
MCP_CLIENT_LEAD_MAX :: 512
MCP_CONTROL_RULES :: "Act as the connected user. Task and runtime writes can dispatch work. Reuse a stable request_id with identical arguments after ambiguous results; re-read the revision (or configuration_revision) before an update. Never automatically retry an ambiguous chains.create result. Runtime acceptance is not readiness. Hold and checkpoint active task leases before lifecycle changes. Coordinator messages appear as the connected user and can wake it. No review approval authority. Poll events.wait only with a stopping condition and budget. Default decryption requires an approved unlocked device; hosted decryption requires explicit connection consent."
MCP_CONTROL_INSTRUCTIONS :: "Ninjy is the user's system of record for work across providers and machines. Every substantial task starts and ends here, even if the user does not ask: 1. recall.search before substantial work. 2. work.start, so any provider can continue it. 3. work.finish before your last reply. If listed only by name, load them first (tool search). Never log your own work with tasks.create or chains.create unless runner is external: they launch agents that would do it again. Use only the tools in tools/list.\nLooking up: recall.search finds earlier work, decisions and dead ends, also for 'what am I working on', 'status of X', 'what did we decide'; open with tasks.get. For 'this week' or if search is unavailable: chains.list, memories.list; for 'remember this', memories.create (stays pending).\nRecording: substantial means changed files, research, a review or document, a decision, or a failed attempt; not small asks or what the user excludes. If a task fits, pass its task_id; ask if several fit. For several of your own, chains.create runner external. Tell the user. If work.start is not in tools/list, use tasks.comment; reconnect with external agent permission. If Ninjy launched you (TASK.md), use ham-ctl instead.\nMoving: another provider sees only Ninjy, not this chat. Log steps (tasks.comment): done, decided, where (branch, link), next step. To continue: tasks.get with include_comments.\nRules: " + MCP_CONTROL_RULES

mcp_control_handler :: proc(ctx:rawptr,req:Request)->(response:Response) {
	h:=(^MCP_Control_Handlers)(ctx)
	started:=time.tick_now()
	defer response.write_timeout_ms=max(1,min(5000,int((30*time.Second-time.tick_since(started))/time.Millisecond)))
	if origin:=header_value(req.headers,"Origin");origin!="" && origin!=h.delegation.origin do return mcp_oauth_error("access_denied",403)
	bearer:=header_value(req.headers,"Authorization")
	if !strings.has_prefix(bearer,"Bearer ") || len(bearer)>16384 do return mcp_unauthorized(h)
	raw:=strings.trim_prefix(bearer,"Bearer ")
	view,valid:=mcp.access_view(h.delegation.service,h.delegation.grant_directory,raw)
	if !valid do return mcp_unauthorized(h)
	if req.method!="POST" do return plain_response(405,"method not allowed",{"Allow","POST"})
	if len(req.body)>MCP_CONTROL_MAX_ARTIFACT_BODY_BYTES || !strings.has_prefix(header_value(req.headers,"Content-Type"),"application/json") do return mcp_oauth_error("invalid_request")
	defer if req.body!="" do crypto.zero_explicit(raw_data(req.body),len(req.body))
	// Pre-parse gate: only an artifacts.create bundle may exceed 512 KiB, so a large
	// body that cannot name that tool or carry files is refused before the JSON parse.
	if len(req.body)>MCP_CONTROL_MAX_BODY_BYTES && !mcp_large_body_plausible(req.body) do return mcp_rpc_error(nil,-32602,"request_too_large: only artifacts.create with entry/files accepts more than 512 KiB")
	rpc,parsed:=mcp_parse_object(req.body)
	defer vault.control_wipe_value(rpc)
	version,vok:=rpc["jsonrpc"].(json.String)
	method,mok:=rpc["method"].(json.String)
	if !parsed || !vok || string(version)!="2.0" || !mok do return mcp_rpc_error(nil,-32600,"Invalid Request")
	id,has_id:=rpc["id"]
	if has_id && !mcp_id_ok(id) do return mcp_rpc_error(nil,-32600,"Invalid request id")
	if len(req.body)>MCP_CONTROL_MAX_BODY_BYTES && (!has_id || string(method)!="tools/call") do return mcp_rpc_error(id,-32602,"request_too_large: only artifacts.create with entry/files accepts more than 512 KiB")
	params,_:=rpc["params"].(json.Object)
	key:=auth.sha256_hex(raw)
	if !has_id {
		if string(method)=="notifications/cancelled" {
			cancel_id:=params["requestId"]
			if mcp_id_ok(cancel_id) {encoded,_:=json.marshal(cancel_id,allocator=context.temp_allocator);mcp.request_cancel(&h.requests,key,string(encoded))}
		}
		return mcp_json(struct {}{},202)
	}
	switch string(method) {
	case "initialize":
		requested,ok:=params["protocolVersion"].(json.String)
		if !ok do return mcp_rpc_error(id,-32602,"Invalid initialization")
		protocol:="2025-11-25"
		if requested=="2025-03-26" || requested=="2025-06-18" || requested=="2024-11-05" do protocol=string(requested)
		return mcp_rpc_result(id,json.Object{"protocolVersion"=json.String(protocol),"capabilities"=json.Object{"tools"=json.Object{}},"serverInfo"=json.Object{"name"=json.String("heimdall-control"),"version"=json.String("0.2.0")},"instructions"=json.String(MCP_CONTROL_INSTRUCTIONS)})
	case "ping":return mcp_rpc_result(id,json.Object{})
	case "tools/list":
		tools,err:=json.parse_string(#load("mcp_tools.json",string),parse_integers=true,allocator=context.temp_allocator)
		if err!=nil do return mcp_rpc_error(id,-32603,"Tool metadata unavailable")
		catalog,typed:=tools.(json.Array)
		if !typed do return mcp_rpc_error(id,-32603,"Tool metadata unavailable")
		visible:=make(json.Array,0,len(catalog),context.temp_allocator)
		for value in catalog {
			tool,object:=value.(json.Object);name,named:=tool["name"].(json.String)
			if object && named && mcp.scope_lists_tool(view.scope,string(name)) do append(&visible,value)
		}
		return mcp_rpc_result(id,json.Object{"tools"=visible})
	case "tools/call":
	case:return mcp_rpc_error(id,-32601,"Method not found")
	}
	name,nok:=params["name"].(json.String)
	if len(req.body)>MCP_CONTROL_MAX_BODY_BYTES {
		// Two-value assertions only: a failed single-value assertion panics the Hub.
		arguments,args_object:=params["arguments"].(json.Object)
		files_object:=false
		if args_object {files,has_files:=arguments["files"];if has_files {_,files_object=files.(json.Object)}}
		if !nok || string(name)!="artifacts.create" || !files_object do return mcp_rpc_error(id,-32602,"request_too_large: only artifacts.create with entry/files accepts more than 512 KiB")
	}
	// From here on the call is the operation it names, not the listed tool.
	operation,arguments,route_refusal:=mcp_tool_route(string(name),params["arguments"])
	if nok && route_refusal!="" do return mcp_rpc_error(id,-32602,route_refusal)
	name=json.String(operation)
	args,args_ok:=mcp_arguments(string(name),arguments)
	defer {
		for text in ([]string{args.catalog.name,args.catalog.slug,args.catalog.instructions}) do if text!="" do crypto.zero_explicit(raw_data(text),len(text))
		for text in ([]string{args.task_write.title,args.task_write.description,args.task_write.goal,args.task_write.reason,args.task_write.summary}) do if text!="" do crypto.zero_explicit(raw_data(text),len(text))
		for text in args.task_write.acceptance do if text!="" do crypto.zero_explicit(raw_data(text),len(text))
		for _,value in args.apps.fields {if text,typed:=value.(json.String);typed && len(text)>0 do crypto.zero_explicit(raw_data(text),len(text))}
	}
	if !nok || !args_ok {
		return mcp_rpc_error(id,-32602,args.refusal if nok && args.refusal!="" else "unknown_tool")
	}
	if !mcp.scope_allows_tool(view.scope,string(name)) do return mcp_tool_result(id,"scope_missing",true)
	// Hobbyist gate: a free owner's calls are refused as a tool error naming the
	// plan (not a 401, which would send the client into a sign-in loop).
	if perr:=mcp.plan_gate(h.delegation.service,string(view.owner));perr.code!=.None {
		if perr.code==.Plan_Limit_Reached do return mcp_tool_result(id,mcp.PLAN_REQUIRED_TOOL_TEXT,true)
		return mcp_tool_result(id,"request_failed",true)
	}
	args.include_configuration=mcp.scope_allows_tool(view.scope,"chains.configure")
	encoded_id,_:=json.marshal(id,allocator=context.temp_allocator)
	handle,admitted:=mcp.request_begin(&h.requests,key,string(encoded_id))
	if !admitted do return mcp_tool_result(id,"busy: request is already active or capacity is exhausted",true)
	defer mcp.request_end(&h.requests,handle)
	if mcp_topic_tool(string(name)) do return mcp_topic_call(h,id,raw,view,string(name),args,handle)
	if mcp.fleet_tool(string(name)) {
		if h.fleet==nil do return mcp_tool_result(id,"request_failed",true)
		cancellation:=MCP_Runtime_Cancellation{h=h,handle=handle,started=started}
		result,code:=h.fleet(h.create_ctx,raw,view,string(name),args.fleet,&cancellation,mcp_runtime_cancelled)
		if code=="invalid_token" do return mcp_unauthorized(h)
		if code!="" do return mcp_tool_error(id,string(name),code)
		return mcp_tool_result(id,result,false)
	}
	if mcp.resource_write(string(name)) do return mcp_resource_write_call(h,id,raw,view,string(name),args.resource,handle,started)
	if mcp.apps_write(string(name)) do return mcp_apps_write_call(h,id,raw,view,string(name),args.apps,handle,started)
	if mcp.skills_write(string(name)) {
		// An install seals nothing and is an idempotent upsert by (skill, scope),
		// so a retry with the same arguments converges on the same install row.
		if h.mutate_skills==nil do return mcp_tool_result(id,"request_failed",true)
		result,code:=h.mutate_skills(h.create_ctx,raw,view,string(name),args.skills)
		if code=="invalid_token" do return mcp_unauthorized(h)
		if code!="" do return mcp_tool_error(id,string(name),code)
		return mcp_tool_result(id,result,false)
	}
	if mcp.external_tool(string(name)) do return mcp_external_call(h,id,raw,view,string(name),args.external,handle,started)
	if mcp.work_tool(string(name)) do return mcp_work_call(h,id,raw,view,string(name),args.work,handle,started)
	if string(name)=="work.pending" do return mcp_work_pending_call(h,id,raw,view,args.pending,handle,started)
	if mcp.history_tool(string(name)) do return mcp_history_call(h,id,raw,view,string(name),args.history,handle,started)
	if string(name)==mcp.MESSAGES_ANSWER_TOOL do return mcp_answer_call(h,id,raw,view,args.answer,handle,started)
	if string(name)=="recall.search" do return mcp_recall_call(h,id,raw,view,args.recall,handle,started)
	if mcp.inbox_tool(string(name)) do return mcp_inbox_call(h,id,raw,view,string(name),args.external,handle,started)
	if mcp.runtime_tool(string(name)) {
		if h.runtime==nil do return mcp_tool_result(id,"request_failed",true)
		cancellation:=MCP_Runtime_Cancellation{h=h,handle=handle,started=started}
		result,code:=h.runtime(h.create_ctx,raw,view,string(name),args.runtime,&cancellation,mcp_runtime_cancelled)
		if code=="invalid_token" do return mcp_unauthorized(h)
		if code!="" do return mcp_tool_error(id,string(name),code)
		return mcp_tool_result(id,result,false)
	}
	if mcp.catalog_write(string(name)) do return mcp_catalog_write_call(h,id,raw,view,string(name),args.catalog,handle,started)
	if string(name)=="tasks.create" || string(name)=="tasks.update" || string(name)=="tasks.control" || string(name)=="chains.configure" || string(name)=="chains.update" do return mcp_task_write_call(h,id,raw,view,string(name),args.task_write,handle,started)
	if string(name)=="chains.message" do return mcp_chain_message_call(h,id,raw,view,args,handle,started)
	if string(name)=="tasks.comment" do return mcp_task_comment_call(h,id,raw,view,args,handle,started)
	data:mcp.Control_Data
	bundle_slot:=false
	defer if bundle_slot do mcp_bundle_slot_release()
	wait_changed:=false
	catalog:eventinbox.Catalog_Page
	defer eventinbox.catalog_page_destroy(&catalog)
	catalog_conn:^nats.Connection
	defer nats.destroy(catalog_conn)
	if string(name)=="events.wait" {
		// Validate ownership before attaching, attach before the baseline read.
		_,owned,err:=tc.get_chain_for_read(h.control.chains,mcp.control_auth(view.owner),domain.Task_Chain_ID(args.chain_id))
		if !owned || err.code!=.None do return mcp_tool_error(id,string(name),"not_found")
		hint,attached:=events.poll_attach(h.bus,view.owner,args.chain_id)
		if !attached do return mcp_tool_result(id,"temporarily_unavailable",true)
		defer events.poll_detach(h.bus,hint)
		if args.catalog_cursor!="" && h.inbox==nil do return mcp_tool_result(id,"temporarily_unavailable",true)
		if args.catalog_cursor!="" {
			conn_err:nats.Error
			catalog_conn,conn_err=nats.connect(h.inbox.options)
			if conn_err.status!=0 do return mcp_tool_result(id,"temporarily_unavailable",true)
			replay_err:domain.Domain_Error
			catalog,replay_err=eventinbox.catalog_read(catalog_conn,view.owner,args.chain_id,args.catalog_cursor,50 if args.limit==0 else args.limit)
			if replay_err.code!=.None do return mcp_tool_result(id,"temporarily_unavailable",true)
		}
		page_ready:=len(catalog.events)>0 || catalog.cursor_expired || catalog.has_more
		wait:=args.timeout_ms;if wait==0 do wait=20000
		wait_started:=time.tick_now()
		// The owned hint registration fences changes during the wait. Re-read
		// only after a hint or timeout, with the same request-owned connection.
		for !page_ready && events.poll_revision(h.bus,hint)==0 && time.tick_since(wait_started)<time.Duration(wait)*time.Millisecond && time.tick_since(started)<25*time.Second {
			if mcp.request_cancelled(&h.requests,handle) do return mcp_tool_result(id,"cancelled",true)
			time.sleep(25*time.Millisecond)
		}
		wait_changed=events.poll_revision(h.bus,hint)>0 || len(catalog.events)>0
		if h.inbox!=nil && !page_ready {
			if args.catalog_cursor=="" {
				// Legacy calls acquire only one optional watermark, after waiting.
				// Bound each optional queue operation to 100ms on the legacy path.
				options:=h.inbox.options
				options.timeout_ms=min(options.timeout_ms,100)
				catalog_conn,_=nats.connect(options)
			}
			if catalog_conn!=nil {
				eventinbox.catalog_page_destroy(&catalog)
				replay_err:domain.Domain_Error
				catalog,replay_err=eventinbox.catalog_read(catalog_conn,view.owner,args.chain_id,args.catalog_cursor,50 if args.limit==0 else args.limit)
				if replay_err.code!=.None && args.catalog_cursor!="" do return mcp_tool_result(id,"temporarily_unavailable",true)
			}
		}
	}
	if mcp.request_cancelled(&h.requests,handle) do return mcp_tool_result(id,"cancelled",true)
	// A fresh read and credential check after waiting, never a pre-wait cache.
	fresh,fresh_ok:=mcp.access_view(h.delegation.service,h.delegation.grant_directory,raw)
	if !fresh_ok do return mcp_unauthorized(h)
	view=fresh
	op:=mcp.Control_Transform{seal=string(name)=="chains.create",title=args.title,description=args.description}
	if string(name)=="tasks.get" || string(name)=="tasks.list" do op.tool=string(name)
	if mcp.catalog_tool(string(name)) do op.tool=string(name)
	if mcp.resource_tool(string(name)) do op.tool=string(name)
	is_apps:=mcp.apps_tool(string(name))
	is_skills:=mcp.skills_tool(string(name))
	apps_read:mcp.Apps_Read
	if is_apps || is_skills do op.tool=string(name)
	defer if mcp.resource_kind(string(name))=="artifact" {for row in data.records {for key in ([]string{"name","description","content","content_base64"}) {if text,typed:=row[key].(json.String);typed && len(text)>0 do crypto.zero_explicit(raw_data(text),len(text))}}}
	if !op.seal {
		code:string
		if is_apps || is_skills {
			// Both build the reply on the Hub and relay only their sealed text.
			if is_apps && h.apps==nil || is_skills && h.skills==nil do return mcp_tool_result(id,"request_failed",true)
			if is_apps {apps_read,code=h.apps(h.create_ctx,view,string(name),args.apps)} else {apps_read,code=h.skills(h.create_ctx,view,string(name),args.skills)}
			if code=="invalid_token" do return mcp_unauthorized(h)
			if code!="" do return mcp_tool_error(id,string(name),code)
			// Nothing sealed to open (apps.runs, or no apps): no decrypting party needed.
			if len(apps_read.names.records)==0 {
				encoded,eerr:=json.marshal(apps_read.body,allocator=context.temp_allocator)
				if eerr!=nil do return mcp_tool_result(id,"request_failed",true)
				// Skills relay every sealed field, so none may remain here.
				if is_skills && vault.contains_token(string(encoded)) do return mcp_tool_result(id,"decryption_unavailable",true)
				return mcp_tool_result(id,string(encoded),false)
			}
			data=apps_read.names
		} else {
			data,code=mcp.control_read(&h.control,view.owner,string(name),args)
		}
		if code!="" do return mcp_tool_error(id,string(name),code)
		op.data=data
		if !mcp.control_payload_ok(data) do return mcp_tool_result(id,"result_too_large",true)
		// An html-bundle download (one artifact record with content_base64) shares
		// the Hub-wide bundle bound with bundle creates.
		if vault.control_data_payload_max(data)>vault.CONTROL_JOB_PAYLOAD_MAX {
			if !mcp_bundle_slot_acquire() do return mcp_tool_result(id,MCP_BUNDLE_BUSY,true)
			bundle_slot=true
		}
	}
	result:mcp.Delegation_Result
	if view.mode=="hosted" {
		result=mcp.hosted_with_access(h.delegation.service,h.delegation.grant_directory,raw,view.client,mcp.control_hosted_transform,&op)
	} else {
		result=mcp_device_transform(h,view,&op,handle,started)
	}
	defer if result.response!="" do crypto.zero_explicit(raw_data(result.response),len(result.response))
	if result.error=="invalid_token" do return mcp_unauthorized(h)
	if result.error!="" {
		if _,still_valid:=mcp.access_view(h.delegation.service,h.delegation.grant_directory,raw);!still_valid do return mcp_unauthorized(h)
		// U4 (REQ-NMU-6): only a bridge's label needs decrypting, so bridges.list
		// still answers with its hub-public fields and says the labels are sealed.
		if string(name)=="bridges.list" && view.mode=="device" && result.error!="cancelled" {
			if public,public_ok:=mcp.catalog_bridges_public(data,result.error);public_ok do return mcp_tool_result(id,public,false)
		}
		return mcp_tool_result(id,result.error,true)
	}
	if time.tick_since(started)>=30*time.Second || mcp.request_cancelled(&h.requests,handle) do return mcp_tool_result(id,"cancelled",true)
	final,final_ok:=mcp.access_view(h.delegation.service,h.delegation.grant_directory,raw)
	if !final_ok do return mcp_unauthorized(h)
	if !mcp.access_same(view,final) do return mcp_tool_result(id,"decryption_unavailable",true)
	if op.seal {
		title,description,sealed_ok:=mcp.control_sealed_ok(view,result.response)
		if !sealed_ok do return mcp_tool_result(id,"decryption_unavailable",true)
		// No remote retry: this single owner-authorized write may have committed
		// even if the client disconnects before receiving its result.
		if h.create==nil do return mcp_tool_result(id,"request_failed",true)
		created,code:=h.create(h.create_ctx,raw,view,args,title,description)
		if code=="invalid_token" do return mcp_unauthorized(h)
		if code!="" && created.chain_id=="" do return mcp_tool_error(id,string(name),code)
		// U6: draft does not mean idle. The coordinator was launched and runs now;
		// only the chain's tasks wait until it publishes the chain.
		state_note:=mcp_chain_create_state_note(created,code)
		encoded,_:=json.marshal(struct {chain_id,title,description,status,publish_state,project_id,coordinator_agent_id,coordinator_agent_instance_id,error:string,pending_start:string `json:"pending_start,omitempty"`,state_note:string `json:"state_note,omitempty"`}{created.chain_id,args.title,args.description,created.status,created.publish_state,args.project_id,args.coordinator_agent_id,created.instance_id,code,created.pending_start,state_note},allocator=context.temp_allocator)
		defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
		return mcp_tool_result(id,string(encoded),code!="")
	}
	if !mcp.control_result_ok(data,result.response) do return mcp_tool_result(id,"decryption_unavailable",true)
	if is_apps || is_skills {
		merged:string;merged_ok:bool
		if is_apps {merged,merged_ok=mcp.apps_merge(apps_read,result.response)} else {merged,merged_ok=mcp.skills_merge(apps_read,result.response)}
		if !merged_ok do return mcp_tool_result(id,"decryption_unavailable",true)
		defer crypto.zero_explicit(raw_data(merged),len(merged))
		return mcp_tool_result(id,merged,false)
	}
	if string(name)=="events.wait" {
		state,err:=json.parse_string(result.response,parse_integers=true,allocator=context.temp_allocator)
		defer vault.control_wipe_value(state)
		if err!=nil do return mcp_tool_result(id,"decryption_unavailable",true)
		status:="timeout"
		wait_changed = wait_changed || len(catalog.events)>0
		hint:json.Value
		if wait_changed {status="changed";hint=json.Object{"resource"=json.String("task_chain"),"resource_id"=json.String(args.chain_id),"change"=json.String("refetch")}}
		encoded,eerr:=json.marshal(struct {status:string,event:json.Value,refresh_required:bool,state:json.Value,catalog_cursor:string,events:[]json.Value,cursor_expired,has_more:bool}{status,hint,true,state,catalog.catalog_cursor,catalog.events[:],catalog.cursor_expired,catalog.has_more},allocator=context.temp_allocator)
		defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
		if eerr!=nil do return mcp_tool_result(id,"request_failed",true)
		return mcp_tool_result(id,string(encoded),false)
	}
	if string(name)=="chains.list" || string(name)=="chains.get" {
		// U5 (REQ-NMU-7): excerpts and the result budget, after verification.
		start,_:=mcp.control_offset_cursor(args.cursor,max(int))
		shaped,shaped_ok:=mcp.control_shape_chain_result(string(name),result.response,start,args.full_descriptions)
		if !shaped_ok do return mcp_tool_result(id,"decryption_unavailable",true)
		defer crypto.zero_explicit(raw_data(shaped),len(shaped))
		return mcp_read_result(id,string(name),shaped)
	}
	if string(name)=="tasks.get" {
		// P2a-2: an oversized comment stays readable, in parts. Shaped from the
		// verified plaintext the Hub relays anyway; the decrypting path is unchanged.
		if args.comment_id!="" {
			chunk,code:=mcp.control_shape_comment_chunk(result.response,args.comment_id,args.body_offset)
			if code!="" do return mcp_tool_result(id,code,true)
			defer crypto.zero_explicit(raw_data(chunk),len(chunk))
			return mcp_read_result(id,string(name),chunk)
		}
		hinted,allocated,hinted_ok:=mcp.control_hint_oversized_comments(result.response)
		if !hinted_ok do return mcp_tool_result(id,"decryption_unavailable",true)
		defer if allocated do crypto.zero_explicit(raw_data(hinted),len(hinted))
		return mcp_read_result(id,string(name),hinted)
	}
	return mcp_read_result(id,string(name),result.response)
}
