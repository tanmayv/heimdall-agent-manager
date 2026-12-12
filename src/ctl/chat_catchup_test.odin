package main

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file")
catchup_read_response :: proc(rows: string, has_more := false) -> string {
	more := "true" if has_more else "false"
	return strings.concatenate({`{"ok":true,"data":{"ok":true,"data":{"conversation":{"conversation_id":"conv_1"},"mode":"history","messages":[`, rows, `],"page":{"limit":200,"next_cursor":"","has_more":`, more, `}}}}`}, context.temp_allocator)
}

@(test)
test_catchup_read_params_observe_only :: proc(t: ^testing.T) {
	params := ctl_catchup_read_params()
	defer delete(params)
	for want in ([]string{`"mark_read":false`, `"unread_only":false`, `"receiver_only":false`, `"include_outgoing":true`, `"include_debug":false`, `"limit":200`}) {
		testing.expectf(t, strings.contains(params, want), "params %s must contain %s", params, want)
	}
}

@(test)
test_catchup_budget_flag_is_clamped :: proc(t: ^testing.T) {
	testing.expect_value(t, ctl_catchup_budget_tokens(nil), CATCHUP_DEFAULT_BUDGET_TOKENS)
	testing.expect_value(t, ctl_catchup_budget_tokens([]string{"--budget-tokens", "4000"}), 4000)
	testing.expect_value(t, ctl_catchup_budget_tokens([]string{"--budget-tokens", "5"}), CATCHUP_MIN_BUDGET_TOKENS)
	testing.expect_value(t, ctl_catchup_budget_tokens([]string{"--budget-tokens", "9999999"}), CATCHUP_MAX_BUDGET_TOKENS)
	testing.expect_value(t, ctl_catchup_budget_tokens([]string{"--budget-tokens", "x"}), CATCHUP_DEFAULT_BUDGET_TOKENS)
}

@(test)
test_catchup_puts_note_first_and_messages_newest_first :: proc(t: ^testing.T) {
	rows := `{"message_id":"m1","direction":"user_to_agent","message_type":"text","created_at":"2026-12-11T10:00:00Z","read_at":"2026-12-11T10:00:05Z","body":"please fix the build"},` +
		`{"message_id":"m3","direction":"user_to_agent","message_type":"text","created_at":"2026-12-11T10:02:00Z","read_at":"","body":"any update?"},` +
		`{"message_id":"pctx","direction":"user_to_agent","message_type":"previous_context","created_at":"2026-12-11T10:01:30Z","read_at":"","body":"I was fixing src/main.odin; tests 3/5 pass."},` +
		`{"message_id":"m2","direction":"agent_to_user","message_type":"text","created_at":"2026-12-11T10:01:00Z","read_at":"","body":"on it"}`
	context_response := `{"ok":true,"data":{"ok":true,"data":{"agent_instance_id":"inst_1","current_task":{"task_id":"task_9","lease_id":"lease_1"}}}}`
	result, ok := ctl_catchup_compose(context_response, catchup_read_response(rows), 16_000, context.temp_allocator)
	testing.expect(t, ok, "compose succeeds")
	note, has_note := result.previous_context.?
	testing.expect(t, has_note, "the previous_context note is surfaced on its own")
	testing.expect_value(t, note.message_id, "pctx")
	testing.expect_value(t, len(result.messages), 3)
	if len(result.messages) == 3 {
		testing.expect_value(t, result.messages[0].message_id, "m3")
		testing.expect_value(t, result.messages[1].message_id, "m2")
		testing.expect_value(t, result.messages[2].message_id, "m1")
		testing.expect(t, result.messages[0].unread, "unread inbound message is flagged")
		testing.expect(t, !result.messages[1].unread, "outgoing rows are never unread")
		testing.expect_value(t, result.messages[1].sender, "you")
	}
	testing.expect_value(t, result.unread_count, 1)
	task, is_obj := result.current_task.(json.Object)
	testing.expect(t, is_obj, "current task is passed through")
	if is_obj do testing.expect_value(t, string(task["task_id"].(json.String)), "task_9")
	testing.expect(t, strings.contains(result.next_step, "chat read"), "unread input points to chat read")
	testing.expect(t, strings.contains(result.next_step, "lease next"), "a held task points to lease next")
}

@(test)
test_catchup_respects_budget_and_truncates_large_bodies :: proc(t: ^testing.T) {
	big := strings.repeat("x", 20_000, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 40 {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"message_id":"m`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","direction":"user_to_agent","message_type":"text","created_at":"2026-12-11T10:`)
		if i < 10 do strings.write_byte(&b, '0')
		strings.write_int(&b, i)
		strings.write_string(&b, `:00Z","read_at":"x","body":"`)
		strings.write_string(&b, big)
		strings.write_string(&b, `"}`)
	}
	result, ok := ctl_catchup_compose("{}", catchup_read_response(strings.to_string(b), has_more = true), 1_000, context.temp_allocator)
	testing.expect(t, ok, "compose succeeds")
	budget := 1_000 * CATCHUP_CHARS_PER_TOKEN
	testing.expectf(t, result.used_chars <= budget, "used %d of %d", result.used_chars, budget)
	testing.expect(t, len(result.messages) > 0, "something is kept")
	testing.expect(t, result.messages[0].truncated, "an oversized body is cut")
	testing.expect_value(t, result.messages[0].message_id, "m39")
	testing.expect(t, result.omitted_messages > 0, "omitted rows are counted")
	_, has_note := result.previous_context.?
	testing.expect(t, !has_note, "no note")
	testing.expect(t, strings.contains(result.next_step, "may still arrive"), "missing note is explained")
}

@(test)
test_catchup_refuses_failed_read :: proc(t: ^testing.T) {
	_, ok := ctl_catchup_compose("{}", `{"ok":false,"message":"nope"}`, 16_000, context.temp_allocator)
	testing.expect(t, !ok, "a failed read is not a catch-up")
}

@(test)
test_catchup_result_encodes_null_note :: proc(t: ^testing.T) {
	result, _ := ctl_catchup_compose("{}", catchup_read_response(""), 16_000, context.temp_allocator)
	data, err := json.marshal(result, {}, context.temp_allocator)
	testing.expect(t, err == nil, "marshal")
	testing.expectf(t, strings.contains(string(data), `"previous_context":null`), "note encodes as null: %s", string(data))
	testing.expectf(t, strings.contains(string(data), `"current_task":null`), "task encodes as null: %s", string(data))
}

@(test)
test_catchup_cut_keeps_utf8_boundary :: proc(t: ^testing.T) {
	body := strings.concatenate({strings.repeat("a", 300, context.temp_allocator), strings.repeat("é", 400, context.temp_allocator)}, context.temp_allocator)
	rows := strings.concatenate({`{"message_id":"m1","direction":"agent_to_user","message_type":"text","created_at":"2026-12-11T10:00:00Z","read_at":"","body":"`, body, `"}`}, context.temp_allocator)
	result, ok := ctl_catchup_compose("{}", catchup_read_response(rows), CATCHUP_MIN_BUDGET_TOKENS, context.temp_allocator)
	testing.expect(t, ok, "compose")
	if len(result.messages) == 1 {
		m := result.messages[0]
		testing.expect(t, m.truncated, "cut")
		for r in m.body do testing.expect(t, r != 0xFFFD, "no broken code point")
	}
}
