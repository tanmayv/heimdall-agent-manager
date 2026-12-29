package http

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import auth "odin_test:hub/service/auth"
import mcp "odin_test:hub/service/mcp"
import vault "odin_test:lib/vault"

// messages.answer request_id, conversation_id, message_id and either answers
// (a grouped question) or option (a quick-reply question), with optional body.
// Structure is checked here with the same rules as the UI answer form
// (contracts.multi_question_parse_submission); the question itself is checked
// by the app, against the stored message.
mcp_answer_arguments :: proc(value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, typed := mcp_arguments_object(value);if !typed do return mcp_not_object()
	args: mcp.Control_Arguments;a := &args.answer
	for key, v in obj {
		switch key {
		case "answers":
			rows, rows_ok := v.(json.Array)
			if !rows_ok || len(rows) < 1 || len(rows) > contracts.MULTI_QUESTION_MAX_QUESTIONS do return mcp_bad_field(key)
			a.answers = make([]mcp.Answer_Choice, len(rows), context.temp_allocator)
			for row, i in rows {
				choice, ok := mcp_answer_choice(row)
				if !ok do return mcp_bad_field(key)
				for previous in a.answers[:i] do if previous.question_id == choice.question_id do return mcp_bad_field(key)
				a.answers[i] = choice
			}
			continue
		}
		s, text := v.(json.String);if !text do return mcp_bad_field(key)
		switch key {
		case "request_id": if len(s) < 1 || len(s) > 128 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.request_id = string(s)
		case "conversation_id": if s == "" || len(s) > 256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.conversation_id = string(s)
		case "message_id": if s == "" || len(s) > 256 || !vault.valid_id_value(string(s)) do return mcp_bad_field(key);a.message_id = string(s)
		case "option": if strings.trim_space(string(s)) == "" || len(s) > 200 || !utf8.valid_string(string(s)) do return mcp_bad_field(key);a.option = string(s)
		case "body": if strings.trim_space(string(s)) == "" || len(s) > mcp.MESSAGES_ANSWER_BODY_MAX || !utf8.valid_string(string(s)) do return mcp_bad_field(key);a.body = string(s)
		case: return mcp_extra_field(key)
		}
	}
	if field, missing := mcp_missing_field(obj, "request_id", "conversation_id", "message_id");missing do return mcp_need_field(obj, field)
	// Exactly one of answers and option.
	if a.option != "" && len(a.answers) > 0 do return mcp_extra_field("option")
	if a.option == "" && len(a.answers) == 0 do return mcp_need_field(obj, "answers")
	return args, true
}

@(private = "file")
mcp_answer_choice :: proc(value: json.Value) -> (mcp.Answer_Choice, bool) {
	o, typed := value.(json.Object)
	if !typed do return {}, false
	out: mcp.Answer_Choice
	for key, v in o {
		switch key {
		case "question_id":
			s, ok := v.(json.String);if !ok || !contracts.multi_question_valid_id(string(s)) do return {}, false
			out.question_id = string(s)
		case "custom_text":
			s, ok := v.(json.String)
			if !ok || strings.trim_space(string(s)) == "" || len(s) > mcp.MESSAGES_ANSWER_CUSTOM_MAX || !utf8.valid_string(string(s)) do return {}, false
			out.custom_text = string(s)
		case "option_ids":
			ids, ok := v.(json.Array)
			if !ok || len(ids) < 1 || len(ids) > contracts.MULTI_QUESTION_MAX_OPTIONS do return {}, false
			out.option_ids = make([]string, len(ids), context.temp_allocator)
			for item, j in ids {
				id, is_text := item.(json.String)
				if !is_text || !contracts.multi_question_valid_id(string(id)) do return {}, false
				for previous in out.option_ids[:j] do if previous == string(id) do return {}, false
				out.option_ids[j] = string(id)
			}
		case: return {}, false
		}
	}
	// Each answer picks options or writes text, never both (as in the UI form).
	if out.question_id == "" || (len(out.option_ids) == 0) == (out.custom_text == "") do return {}, false
	return out, true
}

MCP_Answer_Seal :: struct {
	h: ^MCP_Control_Handlers,
	view: mcp.Access_View,
	raw: string,
	handle: mcp.Request_Handle,
	started: time.Tick,
}

// One seal_message job (device) or hosted seal per text; the token is checked
// against the grant's vault and epoch before it is returned.
mcp_answer_seal :: proc(ctx: rawptr, plain: string) -> (string, string) {
	s := (^MCP_Answer_Seal)(ctx);h := s.h
	op := mcp.Control_Transform{tool = mcp.MESSAGES_ANSWER_SEAL_TOOL, body = plain}
	result: mcp.Delegation_Result
	if s.view.mode == "hosted" {result = mcp.hosted_with_access(h.delegation.service, h.delegation.grant_directory, s.raw, s.view.client, mcp.control_hosted_transform, &op)} else {result = mcp_device_transform(h, s.view, &op, s.handle, s.started)}
	defer if result.response != "" do crypto.zero_explicit(raw_data(result.response), len(result.response))
	if result.error != "" do return "", result.error
	if time.tick_since(s.started) >= 30 * time.Second || mcp.request_cancelled(&h.requests, s.handle) do return "", "cancelled"
	obj, parsed := mcp_parse_object(result.response);body, typed := obj["body"].(json.String)
	if !parsed || len(obj) != 1 || !typed do return "", "decryption_unavailable"
	vid, epoch, _, status := vault.envelope_parse(string(body), context.temp_allocator);buf: [16]byte
	if status != .Ok || epoch != s.view.epoch || vault.vault_id_hex(vid, buf[:]) != s.view.vault_id do return "", "decryption_unavailable"
	return strings.clone(string(body), context.temp_allocator), ""
}

mcp_answer_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, a: mcp.Answer_Arguments, handle: mcp.Request_Handle, started: time.Tick) -> Response {
	defer {
		for text in ([]string{a.body, a.option}) do if text != "" do crypto.zero_explicit(raw_data(text), len(text))
		for c in a.answers do if c.custom_text != "" do crypto.zero_explicit(raw_data(c.custom_text), len(c.custom_text))
	}
	if h.answer == nil do return mcp_tool_result(id, "request_failed", true)
	// The receipt digest covers every argument but request_id.
	encoded, eerr := json.marshal(struct {
		conversation_id, message_id, option, body: string,
		answers: []mcp.Answer_Choice,
	}{a.conversation_id, a.message_id, a.option, a.body, a.answers}, allocator = context.temp_allocator)
	if eerr != nil do return mcp_tool_result(id, "request_failed", true)
	digest := auth.sha256_hex(string(encoded))
	crypto.zero_explicit(raw_data(encoded), len(encoded))
	seal := MCP_Answer_Seal{h = h, view = view, raw = raw, handle = handle, started = started}
	output, code := h.answer(h.create_ctx, raw, view, a, digest, &seal, mcp_answer_seal)
	if code == "invalid_token" do return mcp_unauthorized(h)
	if code != "" do return mcp_tool_error(id, mcp.MESSAGES_ANSWER_TOOL, code)
	return mcp_tool_result(id, output, false)
}
