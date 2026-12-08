package contracts

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_error_code_table_names_round_trip :: proc(t: ^testing.T) {
	table := ERROR_CODE_TABLE
	for info, code in table {
		if code == .None {
			testing.expect_value(t, info.name, "")
			continue
		}
		testing.expectf(t, info.name != "", "%v has no wire name", code)
		testing.expectf(t, info.http_status >= 400, "%v http %d", code, info.http_status)
		got, ok := error_code_parse(info.name)
		testing.expectf(t, ok && got == code, "%s parses to %v", info.name, got)
	}
	_, ok := error_code_parse("no_such_code")
	testing.expect(t, !ok)
}

@(test)
test_error_code_table_keeps_existing_http_statuses :: proc(t: ^testing.T) {
	testing.expect_value(t, error_code_http_status(.Vault_Locked), 423)
	testing.expect_value(t, error_code_http_status(.Bridge_Busy), 503)
	testing.expect_value(t, error_code_http_status(.Bridge_Offline), 409)
	testing.expect_value(t, error_code_class(.Bridge_Busy), Bridge_Error_Class.retriable)
	testing.expect_value(t, error_code_class(.Vault_Locked), Bridge_Error_Class.recoverable)
	testing.expect_value(t, error_code_class(.Validation_Failed), Bridge_Error_Class.fatal)
}

@(test)
test_wire_error_round_trip :: proc(t: ^testing.T) {
	w := wire_error_from_bridge(.provider_not_logged_in, .recoverable, "claude: \"login\" required", 1500, "agent")
	body := strings.concatenate({"{\"type\":\"command_result\",\"ok\":false,\"error\":", wire_error_json(w, context.temp_allocator), "}"}, context.temp_allocator)
	got, found := wire_error_parse(body, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, got.code, Error_Code.Provider_Unavailable)
	testing.expect_value(t, got.class, Bridge_Error_Class.recoverable)
	testing.expect_value(t, got.cause, "provider_not_logged_in")
	testing.expect_value(t, got.message, "claude: \"login\" required")
	testing.expect_value(t, got.retry_after_ms, i64(1500))
	testing.expect_value(t, got.scope, "agent")
}

@(test)
test_wire_error_parse_reads_top_level_only :: proc(t: ^testing.T) {
	// A failed batch item must not fail the whole frame.
	_, found := wire_error_parse(`{"ok":true,"result":{"errors":[{"error":{"code":"bridge_timeout"}}]}}`, context.temp_allocator)
	testing.expect(t, !found)
	_, found = wire_error_parse(`{"ok":true,"error":{"code":""}}`, context.temp_allocator)
	testing.expect(t, !found)
	_, found = wire_error_parse(`not json`, context.temp_allocator)
	testing.expect(t, !found)
}

@(test)
test_wire_error_parse_unknown_code_and_class :: proc(t: ^testing.T) {
	got, found := wire_error_parse(`{"error":{"code":"from_the_future","class":"sideways"}}`, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, got.code, Error_Code.Internal_Error)
	testing.expect_value(t, got.class, error_code_class(.Internal_Error))
	got, _ = wire_error_parse(`{"error":{"code":"internal_error","class":"fatal"}}`, context.temp_allocator)
	testing.expect_value(t, got.class, Bridge_Error_Class.fatal)
}

@(test)
test_api_error_json_carries_class_and_cause :: proc(t: ^testing.T) {
	body := api_error_json(API_Error{code = "vault_locked", message = "m", class = "recoverable", cause = "vault_locked"}, api_meta("req", ""))
	defer delete(body)
	got, found := wire_error_parse(body, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, got.code, Error_Code.Vault_Locked)
	testing.expect_value(t, got.class, Bridge_Error_Class.recoverable)
	testing.expect_value(t, got.cause, "vault_locked")
}

@(test)
test_plan_limit_error_contract :: proc(t: ^testing.T) {
	testing.expect_value(t, error_code_http_status(.Plan_Limit_Reached), 402)
	testing.expect_value(t, error_code_class(.Plan_Limit_Reached), Bridge_Error_Class.recoverable)
	code, ok := error_code_parse("plan_limit_reached")
	testing.expect(t, ok)
	testing.expect_value(t, code, Error_Code.Plan_Limit_Reached)
}

@(test)
test_wire_error_fault_round_trip :: proc(t: ^testing.T) {
	fault := Provider_Fault{kind = .Quota_Exhausted, scope = .Profile, phase = .Runtime, reason_code = "claude_usage_limit", retry_after_ms = 900_000}
	w := wire_error_with_fault(wire_error(.Provider_Unavailable, message = "usage limit"), fault)
	testing.expect_value(t, w.cause, "claude_usage_limit")
	testing.expect_value(t, w.retry_after_ms, i64(900_000))
	text := wire_error_json(w, context.temp_allocator)
	testing.expect(t, strings.contains(text, `"fault_kind":"quota_exhausted","fault_scope":"profile"`))
	got, found := wire_error_parse(strings.concatenate({`{"error":`, text, "}"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, got.fault_kind, Provider_Fault_Kind.Quota_Exhausted)
	testing.expect_value(t, got.fault_scope, Provider_Fault_Scope.Profile)
	testing.expect_value(t, got.cause, "claude_usage_limit")
	testing.expect_value(t, got.retry_after_ms, i64(900_000))
	testing.expect(t, !got.reset_known && !strings.contains(text, "reset_known"), "a default-duration hint sends no reset_known")

	// An existing cause and retry hint are kept.
	kept := wire_error_with_fault(wire_error(.Provider_Unavailable, cause = "provider_not_logged_in", retry_after_ms = 5), fault)
	testing.expect_value(t, kept.cause, "provider_not_logged_in")
	testing.expect_value(t, kept.retry_after_ms, i64(5))
}

// REQ-AGYQ-8: a provider-stated reset round-trips as reset_known, in both
// the writer and the marshal-able shape; it is dropped when the hint is not
// the fault's own or there is no positive hint.
@(test)
test_wire_error_reset_known_round_trip :: proc(t: ^testing.T) {
	fault := Provider_Fault{kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted", retry_after_ms = 444_166_000, reset_known = true}
	w := wire_error_with_fault(wire_error(.Provider_Unavailable, message = "quota"), fault)
	testing.expect(t, w.reset_known)
	text := wire_error_json(w, context.temp_allocator)
	testing.expect(t, strings.contains(text, `"fault_scope":"entry","reset_known":true}`), text)
	got, found := wire_error_parse(strings.concatenate({`{"error":`, text, "}"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, found && got.reset_known && got.retry_after_ms == 444_166_000 && got.fault_kind == .Quota_Exhausted)
	marshaled, merr := json.marshal(wire_error_json_value(w), allocator = context.temp_allocator)
	testing.expect(t, merr == nil && strings.contains(string(marshaled), `"reset_known":true`), string(marshaled))
	got, _ = wire_error_parse(strings.concatenate({`{"error":`, string(marshaled), "}"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, got.reset_known)

	// The error's own hint wins and is not the provider's reset.
	own := wire_error_with_fault(wire_error(.Provider_Unavailable, retry_after_ms = 5), fault)
	testing.expect(t, !own.reset_known && own.retry_after_ms == 5)
	// A flag without a fault or without a positive hint is ignored.
	got, _ = wire_error_parse(`{"error":{"code":"provider_unavailable","retry_after_ms":5000,"reset_known":true}}`, context.temp_allocator)
	testing.expect(t, !got.reset_known, "no fault_kind")
	got, _ = wire_error_parse(`{"error":{"code":"provider_unavailable","fault_kind":"quota_exhausted","fault_scope":"entry","reset_known":true}}`, context.temp_allocator)
	testing.expect(t, !got.reset_known, "no retry_after_ms")
	got, _ = wire_error_parse(`{"error":{"code":"provider_unavailable","fault_kind":"quota_exhausted","fault_scope":"entry","retry_after_ms":5000,"reset_known":false}}`, context.temp_allocator)
	testing.expect(t, !got.reset_known)
}

@(test)
test_wire_error_fault_fields_are_backward_compatible :: proc(t: ^testing.T) {
	// No fault: the object is byte-for-byte the pre-fault shape.
	plain := wire_error(.Bridge_Busy, cause = "pty_host_unreachable", message = "m")
	testing.expect_value(t, wire_error_json(plain, context.temp_allocator), `{"code":"bridge_busy","class":"retriable","cause":"pty_host_unreachable","message":"m"}`)
	// An old peer's object (no fault members) parses with no fault.
	got, found := wire_error_parse(`{"error":{"code":"provider_unavailable","class":"recoverable","cause":"provider_not_logged_in","message":"x"}}`, context.temp_allocator)
	testing.expect(t, found)
	testing.expect_value(t, got.fault_kind, Provider_Fault_Kind.None)
	testing.expect_value(t, got.fault_scope, Provider_Fault_Scope.Entry)
	// A newer peer's unknown kind is ignored; an unknown scope narrows to entry.
	got, _ = wire_error_parse(`{"error":{"code":"provider_unavailable","fault_kind":"cosmic_ray","fault_scope":"provider"}}`, context.temp_allocator)
	testing.expect_value(t, got.fault_kind, Provider_Fault_Kind.None)
	testing.expect_value(t, got.fault_scope, Provider_Fault_Scope.Entry)
	got, _ = wire_error_parse(`{"error":{"code":"rate_limited","fault_kind":"rate_limited","fault_scope":"galaxy"}}`, context.temp_allocator)
	testing.expect_value(t, got.fault_kind, Provider_Fault_Kind.Rate_Limited)
	testing.expect_value(t, got.fault_scope, Provider_Fault_Scope.Entry)
	// The marshal-able shape carries the same members, only when set.
	v := wire_error_json_value(wire_error_with_fault(plain, {kind = .Auth_Required, scope = .Provider, reason_code = "auth_required"}))
	testing.expect_value(t, v.fault_kind, "auth_required")
	testing.expect_value(t, v.fault_scope, "provider")
	testing.expect_value(t, v.cause, "pty_host_unreachable")
	empty := wire_error_json_value(plain)
	testing.expect_value(t, empty.fault_kind, "")
	testing.expect_value(t, empty.fault_scope, "")
}
