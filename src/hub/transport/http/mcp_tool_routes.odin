package http

import "core:encoding/json"
import mcp "odin_test:hub/service/mcp"

// mcp_tool_route turns a call of a listed tool into the operation it names: a
// group tool (mcp.TOOL_GROUPS) by its action or type, fleet.read of one
// application, and chains.create by runner. Everything after it, arguments,
// permission, receipt and sealing, belongs to the operation. Any other name
// passes unchanged. A refusal is "" when the call can go on.
mcp_tool_route :: proc(name: string, value: json.Value) -> (tool: string, arguments: json.Value, refusal: string) {
	obj, typed := mcp_arguments_object(value)
	if !typed {
		// The operation is unknown, so nothing later can say what is wrong.
		for group in mcp.TOOL_GROUPS do if group.name == name {args, _ := mcp_not_object();return name, value, args.refusal}
		return name, value, ""
	}
	without :: proc(obj: json.Object, keys: ..string) -> json.Object {
		out := make(json.Object, context.temp_allocator)
		next: for key, v in obj {
			for k in keys do if k == key do continue next
			out[key] = v
		}
		return out
	}
	refused :: proc(name: string, value: json.Value, args: mcp.Control_Arguments, _: bool) -> (string, json.Value, string) {return name, value, args.refusal}
	switch name {
	case "chains.create":
		if _, sent := obj["runner"]; !sent do return name, value, ""
		runner, _ := obj["runner"].(json.String)
		switch string(runner) {
		case "bridge": return name, without(obj, "runner"), ""
		case "external": return mcp.WORK_CHAIN_CREATE, without(obj, "runner"), ""
		}
		return refused(name, value, mcp_bad_field("runner"))
	case "fleet.read":
		if _, sent := obj["application_id"]; sent do return "fleet.status", value, ""
		return name, value, ""
	}
	for group in mcp.TOOL_GROUPS do if group.name == name {
		chosen, _ := obj[group.selector].(json.String)
		for operation in group.operations do if operation.value == string(chosen) {
			if operation.id_field == "" do return operation.tool, without(obj, group.selector), ""
			// The operation's own id field is not one of this tool's.
			if _, own := obj[operation.id_field]; own do return refused(name, value, mcp_extra_field(operation.id_field))
			id, _ := obj["id"].(json.String)
			if !mcp_runtime_id(string(id), operation.id_prefix) do return refused(name, value, mcp_need_field(obj, "id"))
			out := without(obj, group.selector, "id")
			out[operation.id_field] = json.String(id)
			return operation.tool, out, ""
		}
		return refused(name, value, mcp_need_field(obj, group.selector))
	}
	return name, value, ""
}
