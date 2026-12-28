package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// messages.read conversation_id [message_id | cursor] [limit], scope mcp:messages:read,
// and topics.read topic_id, scope mcp:topics:open: what recall.search finds in chats
// and knowledge topics, opened by the device or hosted keyring.
mcp_history_arguments :: proc(name: string, value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.history
	for key, v in obj {
		if (key == "topic_id") != (name == "topics.read") do return mcp_extra_field(key)
		if key == "limit" {
			n, ok := v.(json.Integer);if !ok || n < 1 || n > mcp.MESSAGES_READ_LIMIT_MAX do return mcp_bad_field(key)
			a.limit = int(n)
			continue
		}
		text, ok := v.(json.String);if !ok do return mcp_bad_field(key)
		s := string(text)
		switch key {
		case "topic_id": if !contracts.topic_id_valid(s) do return mcp_bad_field(key);a.topic_id = s
		case "conversation_id": if s == "" || len(s) > 256 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.conversation_id = s
		case "message_id": if s == "" || len(s) > 256 || !vault.valid_id_value(s) do return mcp_bad_field(key);a.message_id = s
		case "cursor":
			at := strings.index_byte(s, '|')
			if at < 1 || len(s) > 320 || !vault.valid_id_value(s[:at]) || !vault.valid_id_value(s[at + 1:]) || at + 1 == len(s) do return mcp_bad_field(key)
			a.cursor = s
		case: return mcp_extra_field(key)
		}
	}
	if name == "topics.read" && a.topic_id == "" do return mcp_need_field(obj, "topic_id")
	if name == "messages.read" && a.conversation_id == "" do return mcp_need_field(obj, "conversation_id")
	if a.message_id != "" && a.cursor != "" do return mcp_extra_field("cursor")
	return args, true
}

mcp_history_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, tool: string, a: mcp.History_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	if h.history == nil do return mcp_tool_result(id, "request_failed", true)
	data, extras, code := h.history(h.create_ctx, view, tool, a)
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
	if !mcp.access_same(view, final) || !mcp.control_result_ok(data, result.response) do return mcp_tool_result(id, "decryption_unavailable", true)
	if tool == "messages.read" {
		// Questions and action cards go back on their messages (N9).
		readable, readable_ok := mcp.history_messages_readable(result.response, extras)
		if !readable_ok do return mcp_tool_result(id, "decryption_unavailable", true)
		defer crypto.zero_explicit(raw_data(readable), len(readable))
		return mcp_tool_result(id, readable, false)
	}
	text, ok := mcp_topic_readable(result.response)
	if !ok do return mcp_tool_result(id, "decryption_unavailable", true)
	defer crypto.zero_explicit(raw_data(text), len(text))
	return mcp_tool_result(id, text, false)
}

// A topic's header and sections are each sealed as JSON text. Send them as objects.
@(private = "file")
mcp_topic_readable :: proc(opened: string) -> (string, bool) {
	Record :: struct {topic_id, project_id: string, revision: i64, header: string, sections: []string}
	input: struct {records: []Record}
	if json.unmarshal_string(opened, &input, .JSON, context.temp_allocator) != nil || len(input.records) != 1 do return "", false
	row := input.records[0]
	defer {
		crypto.zero_explicit(raw_data(row.header), len(row.header))
		for section in row.sections do crypto.zero_explicit(raw_data(section), len(section))
	}
	header: contracts.Topic_Header
	if json.unmarshal_string(row.header, &header, .JSON, context.temp_allocator) != nil do return "", false
	sections := make([]contracts.Topic_Section, len(row.sections), context.temp_allocator)
	for section, i in row.sections do if json.unmarshal_string(section, &sections[i], .JSON, context.temp_allocator) != nil do return "", false
	out, err := json.marshal(struct {
		topic_id: string, project_id: string `json:"project_id,omitempty"`, revision: i64,
		header: contracts.Topic_Header, sections: []contracts.Topic_Section,
	}{row.topic_id, row.project_id, row.revision, header, sections}, allocator = context.temp_allocator)
	return string(out), err == nil
}
