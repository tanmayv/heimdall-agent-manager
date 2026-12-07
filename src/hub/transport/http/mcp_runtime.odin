package http

import "core:encoding/json"
import "core:strings"
import "core:time"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

MCP_Runtime_Cancellation :: struct {h:^MCP_Control_Handlers,handle:mcp.Request_Handle,started:time.Tick}
mcp_runtime_cancelled :: proc(ctx:rawptr)->bool {p:=(^MCP_Runtime_Cancellation)(ctx);return time.tick_since(p.started)>=30*time.Second || mcp.request_cancelled(&p.h.requests,p.handle)}

mcp_runtime_arguments :: proc(tool:string,value:json.Value)->(mcp.Control_Arguments,bool) {
	obj,typed:=mcp_arguments_object(value);if !typed do return mcp_not_object()
	a:mcp.Runtime_Arguments
	for key,value in obj {
		if !mcp_runtime_allowed(tool,key) do return mcp_extra_field(key)
		if key=="expected_operation_revision" {n,ok:=value.(json.Integer);if !ok || n<1 || n>2147483647 do return mcp_bad_field(key);a.expected_operation_revision=int(n);continue}
		text,ok:=value.(json.String);if !ok do return mcp_bad_field(key)
		s:=string(text)
		switch key {
		case "agent_id":if !mcp_runtime_id(s,"agt_") do return mcp_bad_field(key);a.agent_id=s
		case "agent_instance_id":if !mcp_runtime_id(s,"inst_") do return mcp_bad_field(key);a.agent_instance_id=s
		case "bridge_id":if !mcp_runtime_id(s,"brg_") do return mcp_bad_field(key);a.bridge_id=s
		case "project_id":if s!="" && !mcp_runtime_id(s,"proj_") do return mcp_bad_field(key);a.project_id=s
		case "chain_id":if !mcp.control_id_ok(s) do return mcp_bad_field(key);a.chain_id=s
		case "provider","provider_profile","model":
			if len(s)<1 || len(s)>256 || strings.trim_space(s)!=s do return mcp_bad_field(key)
			if key=="provider_profile" && !catalog_profile_valid(s) do return mcp_bad_field(key)
			if key=="provider" {a.provider=s} else if key=="provider_profile" {a.provider_profile=s} else {a.model=s}
		case "provider_group_id":if s!="" && !mcp_runtime_id(s,"pg_") do return mcp_bad_field(key);a.provider_group_id=s;a.has_provider_group=true
		case "provider_group_strategy":if s!="round_robin" && s!="lru" && s!="mru" && s!="ordered" do return mcp_bad_field(key);a.provider_group_strategy=s
		case "request_id":if len(s)<1 || len(s)>128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.request_id=s
		case "expected_revision":if len(s)!=64 do return mcp_bad_field(key);for c in s do if !(c>='0' && c<='9' || c>='a' && c<='f') do return mcp_bad_field(key);a.expected_revision=s
		case "operation_tool":if !mcp.runtime_write(s) do return mcp_bad_field(key);a.operation_tool=s
		case "retry_request_id":if len(s)<1 || len(s)>128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.retry_request_id=s
		case:return mcp_extra_field(key)
		}
	}
	if a.request_id=="" do return mcp_need_field(obj,"request_id")
	if a.retry_request_id!="" && a.expected_operation_revision==0 do return mcp_need_field(obj,"expected_operation_revision")
	if a.retry_request_id=="" && a.expected_operation_revision!=0 do return mcp_need_field(obj,"retry_request_id")
	if a.retry_request_id!="" && a.retry_request_id==a.request_id do return mcp_bad_field("retry_request_id")
	if tool=="instances.operations" {
		if a.operation_tool=="" do return mcp_need_field(obj,"operation_tool")
		return mcp.Control_Arguments{runtime=a},true
	}
	if a.expected_revision=="" do return mcp_need_field(obj,"expected_revision")
	if tool=="instances.create" {
		if field,missing:=mcp_missing_field(obj,"agent_id","chain_id");missing do return mcp_need_field(obj,field)
	} else if a.agent_instance_id=="" do return mcp_need_field(obj,"agent_instance_id")
	// project_id may be empty (no project) but is never left to a default.
	if a.provider_group_strategy!="" && a.provider_group_id=="" do return mcp_need_field(obj,"provider_group_id")
	if tool=="instances.create" && a.has_provider_group && a.provider_group_id=="" do return mcp_bad_field("provider_group_id")
	if tool=="instances.create" || tool=="instances.reconfigure" {
		// A Provider Group stands in for provider, provider_profile and model.
		if a.provider_group_id!="" {
			if field,missing:=mcp_missing_field(obj,"project_id","bridge_id");missing do return mcp_need_field(obj,field)
		} else if field,missing:=mcp_missing_field(obj,"project_id","bridge_id","provider","provider_profile","model");missing do return mcp_need_field(obj,field)
	}
	return mcp.Control_Arguments{runtime=a},true
}
mcp_runtime_allowed :: proc(tool,key:string)->bool {
	allowed:string
	switch tool {
	case "instances.create":allowed="|request_id|expected_revision|agent_id|chain_id|bridge_id|project_id|provider|provider_profile|model|provider_group_id|provider_group_strategy|"
	case "instances.start","instances.stop":allowed="|request_id|expected_revision|agent_instance_id|"
	case "instances.reconfigure":allowed="|request_id|expected_revision|agent_instance_id|bridge_id|project_id|provider|provider_profile|model|provider_group_id|provider_group_strategy|retry_request_id|expected_operation_revision|"
	case "instances.operations":allowed="|request_id|operation_tool|agent_instance_id|"
	}
	return strings.contains(allowed,strings.concatenate({"|",key,"|"},context.temp_allocator))
}
mcp_runtime_id :: proc(s,prefix:string)->bool {return len(s)>len(prefix) && len(s)<=256 && strings.has_prefix(s,prefix) && vault.valid_id_value(s)}
