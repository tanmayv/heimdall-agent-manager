package main

import contracts "odin_test:contracts"

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"

// The model values claude-agent-acp 0.108.0 advertised on session/new (values
// as captured on 2026-12-09; no 5.5 ids), plus its permission modes.
CLAUDE_ALIAS_TEST_MODELS :: `{"value":"default"},{"value":"opus"},{"value":"fable"},{"value":"sonnet"},{"value":"haiku"},` +
    `{"value":"claude-fable-5-1"},{"value":"claude-haiku-4-5-20251001"},{"value":"claude-sonnet-5"},{"value":"claude-opus-5"},` +
    `{"value":"claude-fable-5"},{"value":"claude-opus-4-8"},{"value":"claude-opus-4-7"},{"value":"claude-opus-4-6"},{"value":"claude-sonnet-4-6"}`
CLAUDE_ALIAS_TEST_MODES :: `{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default"},{"value":"bypassPermissions"}]}`

claude_alias_test_config :: proc(current: string) -> string {
    return strings.concatenate({`{"sessionId":"claude-session","configOptions":[{"id":"model","category":"model","type":"select","currentValue":"`, current,
        `","options":[`, CLAUDE_ALIAS_TEST_MODELS, `]},`, CLAUDE_ALIAS_TEST_MODES, `]}`}, context.temp_allocator)
}

@(test)
acp_model_alias_value_prefers_exact_then_family_alias :: proc(t: ^testing.T) {
    d := contracts.ACP_CLAUDE_DESCRIPTOR
    raw := claude_alias_test_config("sonnet")
    cases := [][2]string{
        {"claude-opus-5-5", "opus"},
        {"claude-sonnet-5-5", "sonnet"},
        {"claude-haiku-5-5", "haiku"},
        {"claude-fable-5-2", "fable"},
        // An advertised id is used as is, never swapped for its alias.
        {"claude-fable-5-1", "claude-fable-5-1"},
        {"claude-opus-5", "claude-opus-5"},
        {"opus", "opus"},
        // Neither the id nor a family alias is offered.
        {"claude-zeta-9", ""},
        {"gpt-5", ""},
        {"claude-opusx-5", ""},
        {"", ""},
    }
    for c in cases do testing.expectf(t, acp_config_model_value(raw, d, c[0]) == c[1], "%q -> %q, want %q", c[0], acp_config_model_value(raw, d, c[0]), c[1])

    // An alias the agent does not advertise is no fallback.
    no_opus, _ := strings.replace_all(raw, `{"value":"opus"},`, "", context.temp_allocator)
    testing.expect_value(t, acp_config_model_value(no_opus, d, "claude-opus-5-5"), "")
    // A descriptor without aliases keeps exact-only selection.
    plain := d; plain.model_family_aliases = nil
    testing.expect_value(t, acp_config_model_value(raw, plain, "claude-opus-5-5"), "")
}

@(test)
acp_model_alias_stop_reason_names_who_closed_the_child :: proc(t: ^testing.T) {
    testing.expect_value(t, acp_runtime_stop_reason("acp_adapter_exited"), Bridge_Runtime_Reason.acp_error_child_closed)
    for code in ([]string{"acp_model_unavailable", "acp_protocol_error", "acp_rpc_timeout", "acp_quota_exhausted", "acp_bootstrap_unsupported"}) {
        testing.expectf(t, acp_runtime_stop_reason(code) == .acp_runtime_failed, "%s", code)
    }
}

// claude-opus-5-5 is not advertised: the session selects the opus alias, the
// next step (mode) follows, and the selection is remembered for the checks
// that run once the model is set.
@(test)
acp_model_alias_session_selects_family_alias :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    previous_records := bridge_local_token_records
    bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = previous_records }
    instance := "inst_acp_model_alias"
    f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
    defer { f.r.d.stopped = true; acp_runtime_destroy(f.r); acp_test_delete(&f.f); bridge_runtime_set_status(instance, "stopped", "idle") }
    acp_runtime_replace(&f.r.model, "claude-opus-5-5")
    testing.expect(t, t4_runtime_call(&f, "begin"))
    t4_runtime_reply(t, &f, 0, `{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"embeddedContext":true}}}`, 1)
    t4_runtime_reply(t, &f, 1, claude_alias_test_config("sonnet"), 2)
    if !acp_test_wait(t, &f.f, .Writes, 3) do return
    sync.mutex_lock(&f.f.mu)
    set_model := strings.clone(f.f.writes[2].bytes, context.temp_allocator)
    sync.mutex_unlock(&f.f.mu)
    testing.expect(t, strings.contains(set_model, `"session/set_config_option"`), set_model)
    testing.expect(t, strings.contains(set_model, `"configId":"model"`) && strings.contains(set_model, `"value":"opus"`), set_model)
    testing.expect_value(t, f.r.d.error, "")
    testing.expect_value(t, f.r.d.model_value, "opus")
    testing.expect_value(t, acp_runtime_model_value(f.r), "opus")
    // The agent reports opus as current: the model is accepted and the mode follows.
    t4_runtime_reply(t, &f, 2, claude_alias_test_config("opus"), 3)
    if !acp_test_wait(t, &f.f, .Writes, 4) do return
    sync.mutex_lock(&f.f.mu)
    set_mode := strings.clone(f.f.writes[3].bytes, context.temp_allocator)
    sync.mutex_unlock(&f.f.mu)
    testing.expect(t, strings.contains(set_mode, `"configId":"mode"`), set_mode)
    testing.expect_value(t, f.r.d.error, "")
}

// Neither claude-zeta-9 nor a family alias is advertised: the runtime fails
// with acp_model_unavailable, and the stopped status names that cause and the
// model fault (the Bridge closed the child, it did not exit on its own).
@(test)
acp_model_alias_no_match_stops_with_real_reason :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    previous_records := bridge_local_token_records
    bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = previous_records }
    instance := "inst_acp_model_no_alias"
    f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
    defer {
        f.r.d.stopped = true; acp_runtime_destroy(f.r); acp_test_delete(&f.f)
        sync.mutex_lock(&bridge_runtime_mutex)
        for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do bridge_runtime_replace_acp_error(&inst, "")
        sync.mutex_unlock(&bridge_runtime_mutex)
        bridge_runtime_set_status(instance, "stopped", "idle")
    }
    acp_runtime_replace(&f.r.model, "claude-zeta-9")
    testing.expect(t, t4_runtime_call(&f, "begin"))
    t4_runtime_reply(t, &f, 0, `{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"embeddedContext":true}}}`, 1)
    t4_runtime_reply(t, &f, 1, claude_alias_test_config("sonnet"), 2)
    testing.expect_value(t, f.r.d.error, "acp_model_unavailable")
    testing.expect_value(t, f.r.d.fault.kind, "model_unavailable")
    sync.mutex_lock(&f.f.mu)
    testing.expect_value(t, len(f.f.writes), 2)
    for write in f.f.writes do testing.expect(t, !strings.contains(write.bytes, "set_config_option"))
    sync.mutex_unlock(&f.f.mu)
    snap, _ := bridge_runtime_instance_snapshot(instance)
    testing.expect_value(t, snap.runtime_status, "stopped")
    testing.expect_value(t, snap.runtime_reason, Bridge_Runtime_Reason.acp_runtime_failed)
    testing.expect_value(t, snap.acp_error_code, "acp_model_unavailable")
    status := fault_test_status(instance)
    testing.expect(t, strings.contains(status, `"runtime_reason":"acp_runtime_failed"`), status)
    werr, found := contracts.wire_error_parse(status, context.temp_allocator)
    testing.expect(t, found && werr.fault_kind == .Model_Unavailable && werr.fault_scope == .Entry, status)
    testing.expect_value(t, werr.message, "acp_model_unavailable")
}
