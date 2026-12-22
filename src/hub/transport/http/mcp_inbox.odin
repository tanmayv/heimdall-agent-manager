package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// An external agent's inbox (docs/plans/external-agents.md 6.3), scope mcp:claims.
// inbox.read agent_instance_id [unread_only=true] [limit] [cursor]: messages
//   for the agent, oldest first, opened by the device or hosted keyring. The
//   unread incoming ones returned are marked read once the read succeeded.
// inbox.send request_id, agent_instance_id, body: a message from the agent in
//   its own conversation. The body is sealed before the Hub stores it; a reused
//   request_id replays first.
mcp_inbox_arguments :: proc(tool: string, value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.external
	allowed, required: []string
	switch tool {
	case "inbox.read":
		allowed = []string{"agent_instance_id", "unread_only", "limit", "cursor"}
		required = []string{"agent_instance_id"}
	case "inbox.send":
		allowed = []string{"request_id", "agent_instance_id", "body"}
		required = allowed
	case: return {refusal = "unknown_tool"}, false
	}
	for key, v in obj {
		known := false;for k in allowed do if k == key do known = true
		if !known do return mcp_extra_field(key)
		switch key {
		case "unread_only":
			b, ok := v.(json.Boolean);if !ok do return mcp_bad_field(key)
			a.include_read = !bool(b)
		case "limit":
			n, ok := v.(json.Integer);if !ok || n < 1 || n > mcp.INBOX_READ_LIMIT_MAX do return mcp_bad_field(key)
			a.limit = int(n)
		case:
			text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
			s := string(text)
			switch key {
			case "request_id": if len(s) < 1 || len(s) > 128 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.request_id = s
			case "agent_instance_id": if !mcp_runtime_id(s, "inst_") do return mcp_bad_field(key);a.agent_instance_id = s
			case "cursor": if !mcp_inbox_cursor_ok(s) do return mcp_bad_field(key);a.cursor = s
			case "body": if len(s) < 1 || len(s) > 20000 || strings.trim_space(s) == "" || !utf8.valid_string(s) do return mcp_bad_field(key);a.body = s
			}
		}
	}
	for field in required do if _, present := obj[field]; !present do return mcp_need_field(obj, field)
	if a.limit == 0 do a.limit = mcp.INBOX_READ_LIMIT_DEFAULT
	return args, true
}

// A cursor is the created_at of the last message a page returned.
mcp_inbox_cursor_ok :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 64 do return false
	for c in transmute([]byte)s {
		if !(c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '-' || c == ':' || c == '.' || c == '+') do return false
	}
	return true
}

mcp_inbox_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, tool: string, a: mcp.External_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	if tool == "inbox.send" do return mcp_inbox_send_call(h, id, raw, view, a, handle, started)
	if h.inbox_read == nil do return mcp_tool_result(id, "request_failed", true)
	data, unread, code := h.inbox_read(h.create_ctx, raw, view, a)
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, tool, code)
	if !mcp.control_payload_ok(data) do return mcp_tool_result(id, "result_too_large", true)
	op := mcp.Control_Transform{tool = tool, data = data};result: mcp.Delegation_Result
	if view.mode == "hosted" {result = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, raw, view.client, mcp.control_hosted_transform, &op)} else {result = mcp_device_transform(h, view, &op, handle, started)}
	defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
	if result.error == "invalid_token" do return mcp_unauthorized(h)
	if result.error != "" do return mcp_tool_result(id, result.error, true)
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	final, final_ok := mcp.access_view(h.delegation.service, h.delegation.grant_directory, raw)
	if !final_ok do return mcp_unauthorized(h)
	if !mcp.access_same(view, final) do return mcp_tool_result(id, "decryption_unavailable", true)
	if !mcp.control_result_ok(data, result.response) do return mcp_tool_result(id, "decryption_unavailable", true)
	// Only now has the agent seen them. A failed mark leaves them unread, so the
	// next read returns them again: at least once, never lost.
	if len(unread) > 0 && h.inbox_ack != nil do h.inbox_ack(h.create_ctx, view, a.agent_instance_id, unread)
	return mcp_tool_result(id, result.response, false)
}

@(private = "file")
mcp_inbox_send_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, a: mcp.External_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	defer if a.body != "" do crypto.zero_explicit(raw_data(a.body), len(a.body))
	if h.inbox_send == nil do return mcp_tool_result(id, "request_failed", true)
	digest := mcp.inbox_send_digest(a);args := a;args.body = ""
	// Replay before sealing: a retried send needs no decrypting party.
	prior, prior_code := h.inbox_send(h.create_ctx, raw, view, args, digest, "")
	if prior_code == "invalid_token" do return mcp_unauthorized(h)
	if prior_code == "" do return mcp_tool_result(id, prior, false)
	if prior_code != "receipt_missing" do return mcp_tool_error(id, "inbox.send", prior_code)
	op := mcp.Control_Transform{tool = "inbox.send", body = a.body};result: mcp.Delegation_Result
	if view.mode == "hosted" {result = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, raw, view.client, mcp.control_hosted_transform, &op)} else {result = mcp_device_transform(h, view, &op, handle, started)}
	defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
	if result.error == "invalid_token" do return mcp_unauthorized(h)
	if result.error != "" do return mcp_tool_result(id, result.error, true)
	if time.tick_since(started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, handle) do return mcp_tool_result(id, "cancelled", true)
	obj, parsed := mcp_parse_object(result.response);body, typed := obj["body"].(json.String)
	if !parsed || len(obj) != 1 || !typed do return mcp_tool_result(id, "decryption_unavailable", true)
	vid, epoch, _, status := vault.envelope_parse(string(body), context.temp_allocator);buf: [16]byte
	if status != .Ok || epoch != view.epoch || vault.vault_id_hex(vid, buf[:]) != view.vault_id do return mcp_tool_result(id, "decryption_unavailable", true)
	output, code := h.inbox_send(h.create_ctx, raw, view, args, digest, string(body))
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, "inbox.send", code)
	return mcp_tool_result(id, output, false)
}
