package http

import "core:crypto"
import "core:encoding/json"
import "core:time"
import mcp "odin_test:hub/service/mcp"

// apps.create, apps.update, apps.configure and apps.control (docs/mcp-capabilities.md "Apps").
// A request_id already used replays its stored result before anything is sealed.
// A name or description is sealed by the device or hosted party (seal_resource,
// vault.CONTROL_SEAL_APP) before the apps service sees it, as for projects.
mcp_apps_write_call :: proc(h:^MCP_Control_Handlers,id:json.Value,raw:string,view:mcp.Access_View,tool:string,a:mcp.Apps_Arguments,handle:mcp.Request_Handle,started:time.Tick)->Response {
	if h.mutate_apps==nil do return mcp_tool_result(id,"request_failed",true)
	digest:=mcp.apps_write_digest(tool,a);args:=a;args.fields=nil
	prior,prior_code:=h.mutate_apps(h.create_ctx,raw,view,{tool=tool,digest=digest,args=args,replay_only=true})
	if prior_code=="invalid_token" do return mcp_unauthorized(h)
	if prior_code=="" do return mcp_tool_result(id,prior,false)
	if prior_code!="receipt_missing" do return mcp_tool_error(id,tool,prior_code)
	sealed:json.Object
	if len(a.fields)>0 {
		op:=mcp.Control_Transform{tool=tool,resource_fields=a.fields};result:mcp.Delegation_Result
		if view.mode=="hosted" {result=mcp.hosted_with_access(h.delegation.service,h.delegation.grant_directory,raw,view.client,mcp.control_hosted_transform,&op)} else {result=mcp_device_transform(h,view,&op,handle,started)}
		defer if result.response!="" do crypto.zero_explicit(raw_data(result.response),len(result.response))
		if result.error=="invalid_token" do return mcp_unauthorized(h)
		if result.error!="" do return mcp_tool_result(id,result.error,true)
		value,err:=json.parse_string(result.response,parse_integers=true,allocator=context.temp_allocator)
		// Exactly the sent fields, each a vault envelope of this grant's vault and epoch.
		obj,typed:=value.(json.Object);if err!=nil || !typed || !mcp_task_sealed_fields(view,a.fields,obj) do return mcp_tool_result(id,"decryption_unavailable",true)
		sealed=obj
	}
	if time.tick_since(started)>=30*time.Second || mcp.request_cancelled(&h.requests,handle) do return mcp_tool_result(id,"cancelled",true)
	result,code:=h.mutate_apps(h.create_ctx,raw,view,{tool=tool,digest=digest,args=args,sealed=sealed})
	if code=="invalid_token" do return mcp_unauthorized(h)
	if code!="" do return mcp_tool_error(id,tool,code)
	return mcp_tool_result(id,result,false)
}
