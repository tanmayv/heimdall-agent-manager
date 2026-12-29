package http

import "core:encoding/json"
import "core:strings"
import mcp "odin_test:hub/service/mcp"

// Argument refusals name one offending tool field and a fixed problem. They never
// carry a caller's value, nor a key that is not a known tool field.
MCP_INVALID_ARGUMENTS :: "invalid_arguments"
// Fields from mcp_tools.json and legacy targeting fields with explicit refusals.
MCP_FIELD_NAMES := [?]string{
	"acceptance","action","agent_id","agent_ids","agent_instance_id","app_id","application_id","artifact_id","assignee_agent_id",
	"body","bridge_id","bridge_ids","bridge_paths","capacity","catalog_cursor","chain_id","comment_cursor","comment_limit","commit",
	"content","content_type","coordinator_agent_id","cursor","default_path","default_runtime","depends_on","description",
	"entry","env","evidence","expected_operation_revision","expected_revision","expires_at","files","goal","include_comments",
	"include_content","inputs","instructions","issue_id","limit","manifest_path","max_parallel","memory_id","model","model_cursor","model_limit",
	"name","operation_tool","overrides","paused","permission_mode","priority","project_id","project_ids","provider",
	"provider_profile","reason","release","repo_url","request_id","requires_user_approval","retry_request_id","review_reserve",
	"reviewers","role","roles","run_id","scope","scope_type","script","slug","state","status","summary","supports","target_id","task_id","template_id",
	"template_ids","timeout_ms","title","type","vcs_kind","version","work_revision",
	"after_id","header","review_text","key_tag","sealed_key","freshness","sections","topic_id","supersedes",
	"provider_group_id","provider_group_strategy",
	"base_version","change_summary","thread_id","artifact_version","anchor_kind","anchor","mentions","resolved_in_version","reopen",
	"text_quote","prefix","suffix",
	"source","installed","revision","scope_kind","scope_id","enabled","pinned_revision","from","to","group_by","events",
	"kind","label","conversation_url","member_role","unread_only","unclaimed_only","runner","query","kinds","conversation_id","message_id",
	"id","user_review","take_over","outcome","checked","not_checked","links","requirements_revision",
	"task_limit","task_cursor","full_descriptions","comment_id","body_offset",
	"answers","option",
}
mcp_refuse :: proc(refusal:string)->(mcp.Control_Arguments,bool) {
	return {refusal=strings.concatenate({MCP_INVALID_ARGUMENTS,": ",refusal},context.temp_allocator)},false
}
mcp_refuse_field :: proc(field,problem:string)->(mcp.Control_Arguments,bool) {
	for known in MCP_FIELD_NAMES do if known==field do return mcp_refuse(strings.concatenate({known," ",problem},context.temp_allocator))
	return mcp_refuse("unknown field; see the tool's inputSchema")
}
mcp_bad_field :: proc(field:string)->(mcp.Control_Arguments,bool) {return mcp_refuse_field(field,"is invalid")}
// A field this tool does not take, or not together with the others sent.
mcp_extra_field :: proc(field:string)->(mcp.Control_Arguments,bool) {return mcp_refuse_field(field,"is not accepted")}
// A required field: absent, or present with a value the parser could not use.
mcp_need_field :: proc(obj:json.Object,field:string)->(mcp.Control_Arguments,bool) {
	if _,present:=obj[field];present do return mcp_bad_field(field)
	return mcp_refuse_field(field,"is required")
}
// The first listed field that is absent.
mcp_missing_field :: proc(obj:json.Object,fields:..string)->(string,bool) {
	for field in fields do if _,present:=obj[field];!present do return field,true
	return "",false
}
mcp_no_change :: proc()->(mcp.Control_Arguments,bool) {return mcp_refuse("at least one field to change is required")}
// Omitted arguments are an empty object.
mcp_arguments_object :: proc(value:json.Value)->(json.Object,bool) {
	if value==nil do return make(json.Object,context.temp_allocator),true
	obj,ok:=value.(json.Object)
	return obj,ok
}
mcp_not_object :: proc()->(mcp.Control_Arguments,bool) {return mcp_refuse("arguments must be an object")}
