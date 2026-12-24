package http

import "core:crypto"
import "core:encoding/json"
import "core:strconv"
import "core:time"
import mcp "odin_test:hub/service/mcp"

// work.pending [chain_id] [project_id] [agent_id] [agent_instance_id]
// [unclaimed_only] [limit] [cursor] (docs/plans/external-agents.md 12.7 R3),
// scope mcp:tasks:read. The work waiting for an external agent, opened by the
// device or hosted keyring. Read-only: nothing is claimed or marked.
mcp_work_pending_arguments :: proc(value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.pending
	for key, v in obj {
		switch key {
		case "unclaimed_only":
			b, ok := v.(json.Boolean);if !ok do return mcp_bad_field(key)
			a.unclaimed_only = bool(b)
		case "limit":
			n, ok := v.(json.Integer);if !ok || n < 1 || n > mcp.WORK_PENDING_LIMIT_MAX do return mcp_bad_field(key)
			a.limit = int(n)
		case "chain_id", "project_id", "agent_id", "agent_instance_id", "cursor":
			text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
			s := string(text)
			switch key {
			case "chain_id": if !mcp_runtime_id(s, "chain_") do return mcp_bad_field(key);a.chain_id = s
			case "project_id": if !mcp_runtime_id(s, "proj_") do return mcp_bad_field(key);a.project_id = s
			case "agent_id": if !mcp_runtime_id(s, "agt_") do return mcp_bad_field(key);a.agent_id = s
			case "agent_instance_id": if !mcp_runtime_id(s, "inst_") do return mcp_bad_field(key);a.agent_instance_id = s
			case "cursor":
				n, parsed := strconv.parse_int(s, 10)
				if !parsed || n < 1 || len(s) > 9 do return mcp_bad_field(key)
				a.cursor = s
			}
		case: return mcp_extra_field(key)
		}
	}
	if a.limit == 0 do a.limit = mcp.WORK_PENDING_LIMIT_DEFAULT
	return args, true
}

// An empty list is answered directly: a scheduled poll with nothing to do
// needs no unlocked device.
MCP_WORK_PENDING_EMPTY :: `{"records_kind":"pending_work","records":[]}`

mcp_work_pending_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, a: mcp.Work_Pending_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	if h.work_pending == nil do return mcp_tool_result(id, "request_failed", true)
	data, code := h.work_pending(h.create_ctx, raw, view, a)
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, "work.pending", code)
	if len(data.records) == 0 && data.next_cursor == "" do return mcp_tool_result(id, MCP_WORK_PENDING_EMPTY, false)
	if !mcp.control_payload_ok(data) do return mcp_tool_result(id, "result_too_large", true)
	op := mcp.Control_Transform{tool = "work.pending", data = data};result: mcp.Delegation_Result
	if view.mode == "hosted" {result = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, raw, view.client, mcp.control_hosted_transform, &op)} else {result = mcp_device_transform(h, view, &op, handle, started)}
	defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
	if result.error == "invalid_token" do return mcp_unauthorized(h)
	if result.error != "" do return mcp_tool_result(id, result.error, true)
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	final, final_ok := mcp.access_view(h.delegation.service, h.delegation.grant_directory, raw)
	if !final_ok do return mcp_unauthorized(h)
	if !mcp.access_same(view, final) do return mcp_tool_result(id, "decryption_unavailable", true)
	if !mcp.control_result_ok(data, result.response) do return mcp_tool_result(id, "decryption_unavailable", true)
	return mcp_tool_result(id, result.response, false)
}
