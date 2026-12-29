package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// recall.search query [kinds] [project_id] [chain_id] [limit], scope mcp:tasks:read.
// Text search over the owner's earlier work, answered by one of the owner's bridges
// from its own index (docs/recall.md). The hub keeps neither the query nor the
// excerpts, but both pass through it, as the text of every MCP tool does.
mcp_recall_arguments :: proc(value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.recall
	for key, v in obj {
		switch key {
		case "query", "project_id", "chain_id":
			text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
			s := string(text)
			switch key {
			case "query":
				if len(strings.trim_space(s)) < 2 || len(s) > vault.CONTROL_RECALL_QUERY_MAX do return mcp_bad_field(key)
				a.query = s
			case "project_id": if !mcp_runtime_id(s, "proj_") do return mcp_bad_field(key);a.project_id = s
			case "chain_id": if !mcp_runtime_id(s, "chain_") do return mcp_bad_field(key);a.chain_id = s
			}
		case "limit":
			n, ok := v.(json.Integer);if !ok || n < 1 || n > vault.CONTROL_RECALL_LIMIT_MAX do return mcp_bad_field(key)
			a.limit = int(n)
		case "kinds":
			list, ok := v.(json.Array);if !ok || len(list) < 1 || len(list) > len(vault.CONTROL_RECALL_KINDS) do return mcp_bad_field(key)
			kinds := make([dynamic]string, 0, len(list), context.temp_allocator)
			for item in list {
				kind, is_text := item.(json.String);if !is_text do return mcp_bad_field(key)
				known := false
				for k in vault.CONTROL_RECALL_KINDS do if k == string(kind) do known = true
				for k in kinds do if k == string(kind) do known = false
				if !known do return mcp_bad_field(key)
				append(&kinds, string(kind))
			}
			a.kinds = kinds[:]
		case: return mcp_extra_field(key)
		}
	}
	if a.query == "" do return mcp_need_field(obj, "query")
	if a.limit == 0 do a.limit = vault.CONTROL_RECALL_LIMIT_DEFAULT
	return args, true
}

MCP_RECALL_FALLBACK :: "; use chains.list, tasks.list and tasks.get instead"
// Each says what happened and one next step (REQ-NMU-5/6, incidents U1/U3).
// Hosted grants stay refused by design (the recall index lives only on bridges and
// a bridge only serves a device-mode consent); the text says how to get search back.
MCP_RECALL_HOSTED :: "recall_unavailable: this connection uses hosted decryption; search needs device decryption: reconnect without 'Allow hosted decryption'"
// Only when no bridge that can search was found at all.
MCP_RECALL_NO_BRIDGE :: "recall_unavailable: no unlocked Ninjy bridge that can search is online" + MCP_RECALL_FALLBACK
// The bridge was sent the search but did not answer before its deadline, or got it late.
MCP_RECALL_TIMEOUT :: "recall_unavailable: your bridge did not answer in time; retry"
MCP_RECALL_UNAVAILABLE :: "recall_unavailable: search is not available right now; retry"
MCP_RECALL_CHANGED :: "recall_unavailable: this connection changed during the search; retry"
MCP_RECALL_BAD_RESULT :: "recall_unavailable: your bridge's answer did not match the search; retry"
MCP_RECALL_NOT_GRANTED :: "permission_denied: this connection may not read every kind asked for; leave out kinds to search all it may read"

mcp_recall_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, asked: vault.Control_Recall_Request, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	request := asked
	if len(request.kinds) == 0 {
		kinds := make([dynamic]string, 0, len(vault.CONTROL_RECALL_KINDS), context.temp_allocator)
		for kind in vault.CONTROL_RECALL_KINDS do if vault.control_recall_kind_ok(view.scope, kind) do append(&kinds, kind)
		request.kinds = kinds[:]
	}
	if !vault.control_recall_request_ok(view.scope, request) do return mcp_tool_result(id, MCP_RECALL_NOT_GRANTED, true)
	if view.mode != "device" do return mcp_tool_result(id, MCP_RECALL_HOSTED, true)
	op := mcp.Control_Transform{tool = vault.CONTROL_RECALL_TOOL, recall = &request}
	result := mcp_device_transform(h, view, &op, handle, started)
	defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
	if result.error == "invalid_token" do return mcp_unauthorized(h)
	if result.error != "" do return mcp_tool_result(id, mcp_recall_error(result.error), true)
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	final, final_ok := mcp.access_view(h.delegation.service, h.delegation.grant_directory, raw)
	if !final_ok do return mcp_unauthorized(h)
	if !mcp.access_same(view, final) do return mcp_tool_result(id, MCP_RECALL_CHANGED, true)
	if !mcp_recall_result_ok(request, result.response) do return mcp_tool_result(id, MCP_RECALL_BAD_RESULT, true)
	return mcp_tool_result(id, result.response, false)
}

// mcp_recall_error words a device-job error for recall (code recall_unavailable).
// "No unlocked bridge online" is said only when no bridge was found at all; a bridge
// that was asked and stayed silent, or got the search late, is a retryable timeout.
mcp_recall_error :: proc(error: string) -> string {
	switch {
	case error == mcp.MCP_NO_ELIGIBLE_DEVICE:
		return MCP_RECALL_NO_BRIDGE
	case error == "decryption_unavailable":
		// Nothing more is known (the bridge list or directory could not be read).
		return MCP_RECALL_UNAVAILABLE
	case mcp.device_error_timed_out(error):
		return MCP_RECALL_TIMEOUT
	}
	// A waking cloud bridge's fixed hint.
	if hint := strings.trim_prefix(error, "decryption_unavailable: "); hint != error {
		return strings.concatenate({"recall_unavailable: ", hint, MCP_RECALL_FALLBACK}, context.temp_allocator)
	}
	// A bridge's signed refusal, or a job limit: the same plain words.
	if message := mcp.device_error_message(error); message != "" do return strings.concatenate({"recall_unavailable: ", message}, context.temp_allocator)
	return error
}

// The bridge signed the result; hold it to the kinds and chain asked for as well.
mcp_recall_result_ok :: proc(request: vault.Control_Recall_Request, text: string) -> bool {
	result: vault.Control_Recall_Result
	if json.unmarshal_string(text, &result, .JSON, context.temp_allocator) != nil || len(result.items) > request.limit do return false
	ok := true
	for item in result.items {
		if !vault.control_recall_kind_requested(request, vault.control_recall_item_kind(item.kind)) do ok = false
		if request.chain_id != "" && item.chain_id != request.chain_id do ok = false
		crypto.zero_explicit(raw_data(item.title), len(item.title))
		crypto.zero_explicit(raw_data(item.excerpt), len(item.excerpt))
	}
	return ok
}
