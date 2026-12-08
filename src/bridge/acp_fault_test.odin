package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// REQ-DET-4: ACP / Codex App-Server error signals become sanitized provider
// faults (driver hook -> descriptor acp_rules -> DEFAULT_ACP_FAULT_RULES) and
// reach the Hub on agent_instance_status as a structured Wire_Error.

// A runtime shell for the pure classifier: no client, no I/O.
fault_test_runtime :: proc(provider: string, driver: ^ACP_Protocol_Driver, phase: string = "new") -> ACP_Runtime {
    return ACP_Runtime{provider = provider, driver = driver, d = {phase = phase}}
}

@(test)
acp_fault_future_provider_uses_generic_defaults :: proc(t: ^testing.T) {
    // A provider with no descriptor and no driver hook (a future ACP agent).
    r := fault_test_runtime("future-acp-agent", &acp_protocol_acp_driver)

    fault, ok := acp_classify_fault(&r, .Rpc_Error, -32000, "", "Authentication required. Run future login.", "")
    testing.expect(t, ok)
    testing.expect(t, fault.kind == .Auth_Required && fault.scope == .Profile && fault.phase == .Startup)
    testing.expect_value(t, fault.reason_code, "auth_required")

    // retryAfter (seconds) in error.data overrides the rule's cooldown.
    fault, ok = acp_classify_fault(&r, .Rpc_Error, -32603, "", "Too Many Requests", `{"httpStatus":429,"retryAfter":42}`)
    testing.expect(t, ok && fault.kind == .Rate_Limited && fault.scope == .Entry)
    testing.expect_value(t, fault.retry_after_ms, i64(42_000))
    testing.expect_value(t, fault.reason_code, "rate_limited")

    // retryAfterMs and a nested error type.
    fault, ok = acp_classify_fault(&r, .Rpc_Error, -32603, "", "x", `{"type":"error","error":{"type":"rate_limit_error"},"retryAfterMs":1500}`)
    testing.expect(t, ok && fault.kind == .Rate_Limited)
    testing.expect_value(t, fault.retry_after_ms, i64(1500))

    // A quota message wins over ACP's -32000 auth code.
    fault, ok = acp_classify_fault(&r, .Rpc_Error, -32000, "", "You exceeded your current quota, please check your plan", "")
    testing.expect(t, ok && fault.kind == .Quota_Exhausted && fault.scope == .Profile)
    testing.expect_value(t, fault.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)

    fault, ok = acp_classify_fault(&r, .Rpc_Error, -32602, "", "unknown model: gpt-imaginary", "")
    testing.expect(t, ok && fault.kind == .Model_Unavailable && fault.scope == .Entry)

    // A prompt turn is the Runtime phase.
    p := fault_test_runtime("future-acp-agent", &acp_protocol_acp_driver, "prompt")
    fault, ok = acp_classify_fault(&p, .Rpc_Error, -32603, "", "", `{"error_type":"insufficient_quota"}`)
    testing.expect(t, ok && fault.kind == .Quota_Exhausted && fault.phase == .Runtime)

    // Anything else stays unclassified (generic acp_rpc_failed).
    _, ok = acp_classify_fault(&r, .Rpc_Error, -32603, "", "Internal error: tool crashed", "")
    testing.expect(t, !ok)
    _, ok = acp_classify_fault(&r, .Rpc_Error, -32601, "", "Method not found", "")
    testing.expect(t, !ok)
}

@(test)
acp_fault_provider_rules_override_generic_defaults :: proc(t: ^testing.T) {
    // Observed claude-agent-acp weekly cap: -32603 + data.errorKind=rate_limit.
    // Generically that reads as a short rate limit; claude's own rule makes it
    // a profile-wide quota.
    message :: "Internal error: You've hit your weekly limit · resets 10:30pm (Asia/Kolkata)"
    data :: `{"errorKind":"rate_limit"}`
    generic := fault_test_runtime("future-acp-agent", &acp_protocol_acp_driver, "prompt")
    fault, ok := acp_classify_fault(&generic, .Rpc_Error, -32603, "", message, data)
    testing.expect(t, ok && fault.kind == .Rate_Limited)

    claude := fault_test_runtime("claude", &acp_protocol_acp_driver, "prompt")
    fault, ok = acp_classify_fault(&claude, .Rpc_Error, -32603, "", message, data)
    testing.expect(t, ok && fault.kind == .Quota_Exhausted && fault.scope == .Profile && fault.phase == .Runtime)
    testing.expect_value(t, fault.reason_code, "claude_usage_limit")
}

fault_test_hook_bad :: proc(r: ^ACP_Runtime, src: ACP_Error_Source, code: int, error_type, message, data_json: string) -> (contracts.Provider_Fault, bool) {
    if code == 1 do return {kind = .Quota_Exhausted, scope = .Provider, reason_code = "Not A Token!", retry_after_ms = 999 * contracts.PROVIDER_FAULT_DAY_MS}, true
    if code == 2 do return {kind = .None, reason_code = "ignored"}, true
    return {}, false
}

@(test)
acp_fault_driver_hook_runs_first_and_is_sanitized :: proc(t: ^testing.T) {
    driver := acp_protocol_acp_driver
    driver.classify_error = fault_test_hook_bad
    r := fault_test_runtime("claude", &driver)
    fault, ok := acp_classify_fault(&r, .Rpc_Error, 1, "", "", "")
    testing.expect(t, ok && fault.kind == .Quota_Exhausted && fault.scope == .Provider)
    testing.expect_value(t, fault.reason_code, "quota_exhausted")
    testing.expect_value(t, fault.retry_after_ms, contracts.PROVIDER_FAULT_MAX_RETRY_MS)
    // A hook that declines (or returns .None) defers to rules and defaults.
    fault, ok = acp_classify_fault(&r, .Rpc_Error, 2, "", "not logged in", "")
    testing.expect(t, ok && fault.kind == .Auth_Required)
    fault, ok = acp_classify_fault(&r, .Rpc_Error, -32000, "", "", "")
    testing.expect(t, ok && fault.kind == .Auth_Required)
}

@(test)
acp_fault_codex_hook_maps_codex_error_info :: proc(t: ^testing.T) {
    r := fault_test_runtime("codex", &acp_protocol_codex_driver, "prompt")
    Case :: struct { data: string, kind: contracts.Provider_Fault_Kind, scope: contracts.Provider_Fault_Scope, reason: string }
    cases := []Case{
        // Observed app-server shape (probe 2026-12-07).
        {`{"message":"You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage or try again at Dec 10th, 2026 1:27 PM.","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}`, .Quota_Exhausted, .Profile, "codex_usage_limit"},
        {`{"message":"m","codexErrorInfo":"organizationSpendLimitExceeded"}`, .Quota_Exhausted, .Profile, "codex_spend_limit"},
        {`{"message":"m","codexErrorInfo":"rateLimitExceeded"}`, .Rate_Limited, .Entry, "codex_rate_limited"},
        {`{"message":"m","codexErrorInfo":"modelNotFound"}`, .Model_Unavailable, .Entry, "codex_model_unavailable"},
        {`{"message":"m","codexErrorInfo":"unauthorized"}`, .Auth_Required, .Profile, "codex_auth_required"},
        {`{"message":"m","codexErrorInfo":{"httpConnectionFailed":{"httpStatusCode":429}}}`, .Rate_Limited, .Entry, "codex_rate_limited"},
        {`{"message":"m","codexErrorInfo":{"responseStreamConnectionFailed":{"httpStatusCode":401}}}`, .Auth_Required, .Profile, "codex_auth_required"},
        // An ErrorNotification's params (the TurnError under "error").
        {`{"error":{"message":"m","codexErrorInfo":"usageLimitExceeded"},"willRetry":false}`, .Quota_Exhausted, .Profile, "codex_usage_limit"},
    }
    for c in cases {
        fault, ok := acp_classify_fault(&r, .Turn_Failed, 0, "", "m", c.data)
        testing.expectf(t, ok && fault.kind == c.kind && fault.scope == c.scope && fault.reason_code == c.reason && fault.phase == .Runtime,
            "%s -> %v %v %s", c.data, fault.kind, fault.scope, fault.reason_code)
    }
    fault, ok := acp_classify_fault(&r, .Rpc_Error, 0, ACP_CODEX_ACCOUNT_MISSING, "", "")
    testing.expect(t, ok && fault.kind == .Auth_Required && fault.scope == .Profile)
    testing.expect_value(t, fault.reason_code, "codex_auth_required")
    // Unmapped variants defer to rules/defaults; a plain failure is no fault.
    _, ok = acp_classify_fault(&r, .Turn_Failed, 0, "", "sandbox denied", `{"message":"sandbox denied","codexErrorInfo":"sandboxError"}`)
    testing.expect(t, !ok)
    _, ok = acp_classify_fault(&r, .Turn_Failed, 0, "", "boom", `{"message":"boom","codexErrorInfo":{"httpConnectionFailed":{"httpStatusCode":null}}}`)
    testing.expect(t, !ok)
}

@(test)
acp_fault_record_journal_round_trip_and_validation :: proc(t: ^testing.T) {
    d: ACP_Runtime_Durable
    d.phase = "ready"
    testing.expect(t, acp_driver_acp_durable_valid(&d))
    rec: ACP_Fault_Record
    acp_fault_record_set(&rec, {kind = .Rate_Limited, scope = .Entry, reason_code = "rate_limited", retry_after_ms = 1000})
    defer acp_fault_record_delete(&rec)
    raw := acp_event_json(rec)
    back: ACP_Fault_Record
    testing.expect(t, json.unmarshal_string(raw, &back, allocator = context.temp_allocator) == nil)
    fault, ok := acp_fault_record_get(back)
    testing.expect(t, ok && fault.kind == .Rate_Limited && fault.scope == .Entry && fault.reason_code == "rate_limited" && fault.retry_after_ms == 1000 && !fault.reset_known)
    // REQ-AGYQ-8: reset_known survives the journal; a journal written before
    // it (no member) reads as a default duration.
    known: ACP_Fault_Record
    acp_fault_record_set(&known, {kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted", retry_after_ms = 7200_000, reset_known = true})
    defer acp_fault_record_delete(&known)
    known_back: ACP_Fault_Record
    testing.expect(t, json.unmarshal_string(acp_event_json(known), &known_back, allocator = context.temp_allocator) == nil)
    fault, ok = acp_fault_record_get(known_back)
    testing.expect(t, ok && fault.reset_known && fault.retry_after_ms == 7200_000)
    old: ACP_Fault_Record
    testing.expect(t, json.unmarshal_string(`{"kind":"quota_exhausted","scope":"entry","reason":"antigravity_quota_exhausted","retry_after_ms":7200000}`, &old, allocator = context.temp_allocator) == nil)
    testing.expect(t, !old.reset_known)

    d.fault = back
    testing.expect(t, !acp_driver_acp_durable_valid(&d), "a fault never stands without its error")
    d.error = "acp_rate_limited"
    testing.expect(t, acp_driver_acp_durable_valid(&d))
    d.fault.reason = "Too Many Requests"
    testing.expect(t, !acp_driver_acp_durable_valid(&d), "a raw provider string is not a reason code")
    d.fault.reason = "rate_limited"; d.fault.kind = "throttled"
    testing.expect(t, !acp_driver_acp_durable_valid(&d))
    d.fault.kind = "rate_limited"; d.fault.retry_after_ms = -1
    testing.expect(t, !acp_driver_acp_durable_valid(&d))
    d.fault.retry_after_ms = 0; d.fault.reset_known = true
    testing.expect(t, !acp_driver_acp_durable_valid(&d), "a stated reset needs a hint")
    d.fault.reset_known = false
    d.fault = {}; d.error = "acp_quota_exhausted"
    testing.expect(t, acp_driver_acp_durable_valid(&d))
}

fault_test_cleanup :: proc(f: ^T4_Runtime_Test, instance: string) {
    f.r.d.stopped = true; acp_runtime_destroy(f.r); acp_test_delete(&f.f)
    bridge_permission_test_reset(instance)
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do bridge_runtime_replace_acp_error(&inst, "")
    sync.mutex_unlock(&bridge_runtime_mutex)
    bridge_runtime_set_status(instance, "stopped", "idle")
}

fault_test_status :: proc(instance: string) -> string {
    raw := bridge_instance_status_json(instance)
    defer delete(raw)
    return strings.clone(raw, context.temp_allocator)
}

@(test)
acp_fault_acp_prompt_rate_limit_reaches_instance_status :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    previous := bridge_local_token_records
    bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = previous }
    instance :: "inst_t4_fault_rate"
    f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
    defer fault_test_cleanup(&f, instance)
    // A future provider: only the generic defaults know its errors.
    acp_runtime_replace(&f.r.provider, "future-acp-agent")
    acp_runtime_replace(&f.r.session, "s"); acp_runtime_replace(&f.r.d.phase, "prompt")
    testing.expect(t, acp_runtime_request(f.r, "session/prompt", `{"sessionId":"s","prompt":[]}`))
    if !acp_test_wait(t, &f.f, .Writes, 1) do return
    testing.expect(t, f.r.client.io.feed(f.r.client, `{"jsonrpc":"2.0","id":"ham:t4_epoch:1","error":{"code":-32603,"message":"Too Many Requests from upstream secret-org","data":{"httpStatus":429,"retryAfter":12}}}`+"\n", 1))
    acp_test_wait(t, &f.f, .Acks, 1)

    testing.expect_value(t, f.r.d.error, "acp_rate_limited")
    testing.expect(t, !f.r.d.auth_required && !f.r.d.ready)
    testing.expect(t, f.r.d.fault.kind == "rate_limited" && f.r.d.fault.scope == "entry" && f.r.d.fault.reason == "rate_limited" && f.r.d.fault.retry_after_ms == 12_000)
    snap, _ := bridge_runtime_instance_snapshot(instance)
    testing.expect(t, snap.runtime_status == "stopped" && snap.acp_error_code == "acp_rate_limited")
    testing.expect(t, snap.acp_fault.kind == .Rate_Limited && snap.acp_fault.retry_after_ms == 12_000)

    status := fault_test_status(instance)
    werr, found := contracts.wire_error_parse(status, context.temp_allocator)
    testing.expect(t, found)
    testing.expect(t, werr.fault_kind == .Rate_Limited && werr.fault_scope == .Entry && werr.retry_after_ms == 12_000)
    testing.expect_value(t, werr.cause, "rate_limited")
    testing.expect(t, strings.contains(status, `"acp_error_code":"acp_rate_limited"`))
    testing.expect(t, !strings.contains(status, "Too Many Requests") && !strings.contains(status, "secret-org"), "provider text never leaves the bridge")

    // The terminal checkpoint keeps the fault for restore.
    sync.mutex_lock(&f.f.mu); saved := strings.clone(f.f.snapshot, context.temp_allocator); sync.mutex_unlock(&f.f.mu)
    state, valid := acp_state_decode(saved); defer acp_state_delete(&state)
    testing.expect(t, valid)
    restored: ACP_Runtime_Durable
    testing.expect(t, json.unmarshal_string(state.runtime_json, &restored, allocator = context.temp_allocator) == nil)
    testing.expect(t, restored.fault.kind == "rate_limited" && restored.fault.reason == "rate_limited" && acp_driver_acp_durable_valid(&restored))
}

@(test)
acp_fault_acp_quota_message_beats_auth_code_and_auth_still_blocks :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    previous := bridge_local_token_records
    bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = previous }
    {
        instance :: "inst_t4_fault_quota"
        f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
        defer fault_test_cleanup(&f, instance)
        testing.expect(t, acp_runtime_request(f.r, "session/new", "{}"))
        if !acp_test_wait(t, &f.f, .Writes, 1) do return
        f.r.client.io.feed(f.r.client, `{"jsonrpc":"2.0","id":"ham:t4_epoch:1","error":{"code":-32000,"message":"insufficient_quota: credit balance is too low"}}`+"\n", 1)
        acp_test_wait(t, &f.f, .Acks, 1)
        testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
        testing.expect(t, !f.r.d.auth_required)
        testing.expect_value(t, len(bridge_blockers_list(instance)), 0)
        werr, _ := contracts.wire_error_parse(fault_test_status(instance), context.temp_allocator)
        testing.expect(t, werr.fault_kind == .Quota_Exhausted && werr.fault_scope == .Profile && werr.retry_after_ms == contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
    }
    {
        // Observed kiro session/new: -32000 with no data -> auth, blocker kept.
        instance :: "inst_t4_fault_auth"
        f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
        defer fault_test_cleanup(&f, instance)
        acp_runtime_replace(&f.r.provider, "future-acp-agent")
        testing.expect(t, acp_runtime_request(f.r, "session/new", "{}"))
        if !acp_test_wait(t, &f.f, .Writes, 1) do return
        f.r.client.io.feed(f.r.client, `{"jsonrpc":"2.0","id":"ham:t4_epoch:1","error":{"code":-32000,"message":"Authentication required. Not logged in. Set the KIRO_API_KEY environment variable"}}`+"\n", 1)
        acp_test_wait(t, &f.f, .Acks, 1)
        testing.expect(t, f.r.d.error == "acp_auth_required" && f.r.d.auth_required)
        snap, _ := bridge_runtime_instance_snapshot(instance)
        testing.expect_value(t, snap.runtime_status, "blocked")
        status := fault_test_status(instance)
        werr, _ := contracts.wire_error_parse(status, context.temp_allocator)
        testing.expect(t, werr.fault_kind == .Auth_Required && werr.fault_scope == .Profile)
        testing.expect_value(t, werr.cause, "auth_required")
        testing.expect(t, !strings.contains(status, "KIRO_API_KEY"))
    }
    {
        // Local transport failures are never classified, even as -32000.
        instance :: "inst_t4_fault_local"
        f: T4_Runtime_Test; t4_runtime_open(&f, instance, "/unused")
        defer fault_test_cleanup(&f, instance)
        testing.expect(t, acp_runtime_request(f.r, "session/new", "{}"))
        if !acp_test_wait(t, &f.f, .Writes, 1) do return
        // On the dispatcher, as the RPC client delivers a local timeout.
        cmd := ACP_RPC_Command{kind = .Runtime, runtime_data = f.r, runtime_work = proc(data: rawptr, c: ^ACP_RPC_Client, _: string) -> bool {
            acp_runtime_result(data, {method = strings.clone("session/new", runtime.heap_allocator()), error = {code = -32000, message = strings.clone("acp_rpc_timeout", runtime.heap_allocator())}})
            return true
        }}
        acp_rpc_call(f.r.client, &cmd)
        testing.expect(t, f.r.d.error == "acp_rpc_timeout" && f.r.d.fault.kind == "")
        status := fault_test_status(instance)
        testing.expect(t, !strings.contains(status, "fault_kind"))
    }
}

@(test)
acp_fault_codex_usage_limit_turn_fails_runtime_with_fault :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
    defer { sync.mutex_lock(&bridge_runtime_mutex); for &inst in bridge_runtime_instances do if inst.agent_instance_id == "inst_t2_codex" do bridge_runtime_replace_acp_error(&inst, ""); sync.mutex_unlock(&bridge_runtime_mutex) }
    codex_test_active(&f); codex_test_start(t, &f, "msg_quota")
    codex_test_reply(t, &f, 0, 1, `{"turn":{"id":"t","status":"inProgress"}}`)
    // Observed (codex-cli 0.174.0): a terminal error notification, then a
    // failed turn/completed. A retried error is only activity.
    codex_test_frame(t, &f, 2, `{"method":"error","params":{"threadId":"s","turnId":"t","willRetry":true,"error":{"message":"stream hiccup","codexErrorInfo":"serverOverloaded"}}}`)
    testing.expect(t, f.r.d.error == "" && acp_codex(f.r).turn_fault.kind == "")
    codex_test_frame(t, &f, 3, `{"method":"error","params":{"threadId":"s","turnId":"t","willRetry":false,"error":{"message":"You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}}}`)
    testing.expect(t, f.r.d.error == "" && f.r.d.phase == "prompt", "the error notification never finalizes the turn")
    testing.expect_value(t, acp_codex(f.r).turn_fault.reason, "codex_usage_limit")
    // turn.error without codexErrorInfo: the notification's fault applies.
    codex_test_frame(t, &f, 4, `{"method":"turn/completed","params":{"threadId":"s","turn":{"id":"t","status":"failed","error":{"message":"You’ve hit your usage limit."}}}}`)
    testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
    testing.expect(t, f.r.d.fault.kind == "quota_exhausted" && f.r.d.fault.scope == "profile" && f.r.d.fault.reason == "codex_usage_limit")
    status := fault_test_status("inst_t2_codex")
    werr, found := contracts.wire_error_parse(status, context.temp_allocator)
    testing.expect(t, found && werr.fault_kind == .Quota_Exhausted && werr.fault_scope == .Profile)
    testing.expect_value(t, werr.cause, "codex_usage_limit")
    testing.expect_value(t, werr.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
    testing.expect(t, !strings.contains(status, "usage limit") && !strings.contains(status, "chatgpt.com"))
}

@(test)
acp_fault_codex_plain_failed_turn_and_account_auth :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    {
        f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
        codex_test_active(&f); codex_test_start(t, &f, "msg_fail")
        codex_test_reply(t, &f, 0, 1, `{"turn":{"id":"t","status":"inProgress"}}`)
        // A turn's own structured error is classified on turn/completed.
        codex_test_frame(t, &f, 2, `{"method":"turn/completed","params":{"threadId":"s","turn":{"id":"t","status":"failed","error":{"message":"sandbox","codexErrorInfo":"sandboxError"}}}}`)
        testing.expect(t, f.r.d.error == "" && f.r.d.phase == "ready", "an unclassified failed turn keeps the session")
        codex_test_start(t, &f, "msg_model")
        codex_test_reply(t, &f, 1, 3, `{"turn":{"id":"t2","status":"inProgress"}}`)
        codex_test_frame(t, &f, 4, `{"method":"turn/completed","params":{"threadId":"s","turn":{"id":"t2","status":"failed","error":{"message":"m","codexErrorInfo":"modelNotFound"}}}}`)
        testing.expect_value(t, f.r.d.error, "acp_model_unavailable")
        testing.expect_value(t, f.r.d.fault.reason, "codex_model_unavailable")
    }
    {
        f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
        testing.expect(t, t4_runtime_call(&f, "begin"))
        codex_test_reply(t, &f, 0, 1, `{"userAgent":"codex/0.174.0"}`)
        codex_test_reply(t, &f, 2, 2, `{"account":null,"requiresOpenaiAuth":true}`)
        testing.expect(t, f.r.d.auth_required && f.r.d.error == "acp_auth_required")
        testing.expect(t, f.r.d.fault.kind == "auth_required" && f.r.d.fault.scope == "profile" && f.r.d.fault.reason == "codex_auth_required")
        werr, _ := contracts.wire_error_parse(fault_test_status("inst_t2_codex"), context.temp_allocator)
        testing.expect(t, werr.fault_kind == .Auth_Required && werr.fault_scope == .Profile)
        sync.mutex_lock(&bridge_runtime_mutex)
        for &inst in bridge_runtime_instances do if inst.agent_instance_id == "inst_t2_codex" do bridge_runtime_replace_acp_error(&inst, "")
        sync.mutex_unlock(&bridge_runtime_mutex)
    }
}

// account/rateLimits/updated params (codex app-server generate-json-schema,
// 0.174.0: {rateLimits: RateLimitSnapshot}, windows {usedPercent, resetsAt
// epoch seconds, windowDurationMins}); no threadId.
@(private = "file")
codex_rate_limits_frame :: proc(primary_used: int, primary_reset: i64, secondary: string = "null") -> string {
    return fmt.tprintf(`{{"method":"account/rateLimits/updated","params":{{"rateLimits":{{"limitId":"codex","primary":{{"usedPercent":%d,"windowDurationMins":300,"resetsAt":%d}},"secondary":%s,"credits":null,"planType":"plus","rateLimitReachedType":"rate_limit_reached"}}}}}}`,
        primary_used, primary_reset, secondary)
}

@(test)
acp_fault_codex_rate_limit_reset_picks_the_exhausted_window :: proc(t: ^testing.T) {
    now := time.unix(1_800_000_000, 0)
    in_ :: proc(now: time.Time, d: time.Duration) -> i64 { return time.to_unix_seconds(time.time_add(now, d)) }
    limits: ACP_Codex_Rate_Limits
    update :: proc(limits: ^ACP_Codex_Rate_Limits, params: string) {
        obj := acp_event_object(params)
        acp_codex_rate_limits_update(limits, obj)
    }
    // A 5h window at 100% resetting in 3h; the weekly window is not exhausted.
    update(&limits, fmt.tprintf(`{{"rateLimits":{{"primary":{{"usedPercent":100,"resetsAt":%d}},"secondary":{{"usedPercent":40,"resetsAt":%d}}}}}}`, in_(now, 3 * time.Hour), in_(now, 100 * time.Hour)))
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(limits, now, false), 3 * contracts.PROVIDER_FAULT_HOUR_MS)
    // A sparse update with only the weekly window, now exhausted: both are
    // exhausted, so the later reset decides; a null primary keeps the old one.
    update(&limits, fmt.tprintf(`{{"rateLimits":{{"primary":null,"secondary":{{"usedPercent":100,"resetsAt":%d}}}}}}`, in_(now, 50 * time.Hour)))
    testing.expect(t, limits.primary.known && limits.primary.used_percent == 100)
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(limits, now, false), 50 * contracts.PROVIDER_FAULT_HOUR_MS)
    // Far future is capped; a reset already past gives no hint.
    update(&limits, fmt.tprintf(`{{"rateLimits":{{"secondary":{{"usedPercent":100,"resetsAt":%d}}}}}}`, in_(now, 30 * 24 * time.Hour)))
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(limits, now, false), contracts.PROVIDER_FAULT_MAX_RETRY_MS)
    past: ACP_Codex_Rate_Limits
    update(&past, fmt.tprintf(`{{"rateLimits":{{"primary":{{"usedPercent":100,"resetsAt":%d}}}}}}`, in_(now, -time.Minute)))
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(past, now, false), i64(0))
    // The individual spend-control limit counts only for a spend-limit fault.
    spend: ACP_Codex_Rate_Limits
    update(&spend, fmt.tprintf(`{{"rateLimits":{{"primary":{{"usedPercent":10,"resetsAt":%d}},"individualLimit":{{"limit":"50","used":"50","remainingPercent":0,"resetsAt":%d}}}}}}`, in_(now, time.Hour), in_(now, 20 * time.Hour)))
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(spend, now, false), i64(0))
    testing.expect_value(t, acp_codex_rate_limit_retry_ms(spend, now, true), 20 * contracts.PROVIDER_FAULT_HOUR_MS)
}

@(test)
acp_fault_codex_quota_cooldown_uses_snapshot_then_message :: proc(t: ^testing.T) {
    r := fault_test_runtime("codex", &acp_protocol_codex_driver, "prompt")
    defer acp_codex_state_delete(r.d.driver_state)
    // No snapshot: the message's "try again at" (far future: the 7-day cap),
    // else the fixed default.
    far := `{"message":"You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage or try again at Dec 10th, 2099 1:27 PM.","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}`
    fault, ok := acp_classify_fault(&r, .Notification_Error, 0, "", "", far)
    testing.expect(t, ok && fault.reason_code == "codex_usage_limit")
    testing.expect_value(t, fault.retry_after_ms, contracts.PROVIDER_FAULT_MAX_RETRY_MS)
    testing.expect(t, fault.reset_known, "try again at is Codex's stated reset")
    fault, ok = acp_classify_fault(&r, .Notification_Error, 0, "", "m", `{"message":"m","codexErrorInfo":"usageLimitExceeded"}`)
    testing.expect_value(t, fault.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
    testing.expect(t, !fault.reset_known, "the fixed default is not a stated reset")
    // An exhausted window from account/rateLimits/updated wins over both.
    reset := time.to_unix_seconds(time.time_add(time.now(), 3 * time.Hour))
    acp_codex_rate_limits_update(&acp_codex(&r).rate_limits, acp_event_object(fmt.tprintf(`{{"rateLimits":{{"primary":{{"usedPercent":100,"resetsAt":%d}}}}}}`, reset)))
    fault, ok = acp_classify_fault(&r, .Notification_Error, 0, "", "", far)
    testing.expect(t, ok)
    testing.expectf(t, fault.retry_after_ms > 3 * contracts.PROVIDER_FAULT_HOUR_MS - 60_000 && fault.retry_after_ms <= 3 * contracts.PROVIDER_FAULT_HOUR_MS, "got %d", fault.retry_after_ms)
    testing.expect(t, fault.reset_known)
    // A rate limit (429) keeps its short fixed cooldown.
    fault, ok = acp_classify_fault(&r, .Notification_Error, 0, "", "m", `{"message":"m","codexErrorInfo":"rateLimitExceeded"}`)
    testing.expect_value(t, fault.retry_after_ms, contracts.PROVIDER_FAULT_RATE_COOLDOWN_MS)
    testing.expect(t, !fault.reset_known)
}

@(test)
acp_fault_codex_late_rate_limit_update_sets_quota_cooldown :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
    defer { sync.mutex_lock(&bridge_runtime_mutex); for &inst in bridge_runtime_instances do if inst.agent_instance_id == "inst_t2_codex" do bridge_runtime_replace_acp_error(&inst, ""); sync.mutex_unlock(&bridge_runtime_mutex) }
    codex_test_active(&f); codex_test_start(t, &f, "msg_quota_reset")
    codex_test_reply(t, &f, 0, 1, `{"turn":{"id":"t","status":"inProgress"}}`)
    // The terminal error first (no reset known yet: the fixed default)...
    codex_test_frame(t, &f, 2, `{"method":"error","params":{"threadId":"s","turnId":"t","willRetry":false,"error":{"message":"You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}}}`)
    testing.expect_value(t, acp_codex(f.r).turn_fault.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
    testing.expect(t, !acp_codex(f.r).turn_fault.reset_known)
    // ...then the account-wide rate-limit update (no threadId), then the
    // failed turn: the cooldown runs until the exhausted window resets.
    reset := time.to_unix_seconds(time.time_add(time.now(), 2 * time.Hour))
    codex_test_frame(t, &f, 3, codex_rate_limits_frame(100, reset, `{"usedPercent":35,"windowDurationMins":10080,"resetsAt":1}`))
    testing.expect(t, acp_codex(f.r).rate_limits.primary.known && acp_codex(f.r).rate_limits.primary.resets_at == reset)
    codex_test_frame(t, &f, 4, `{"method":"turn/completed","params":{"threadId":"s","turn":{"id":"t","status":"failed","error":{"message":"You’ve hit your usage limit."}}}}`)
    testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
    werr, found := contracts.wire_error_parse(fault_test_status("inst_t2_codex"), context.temp_allocator)
    testing.expect(t, found && werr.fault_kind == .Quota_Exhausted && werr.cause == "codex_usage_limit")
    testing.expectf(t, werr.retry_after_ms > 2 * contracts.PROVIDER_FAULT_HOUR_MS - 60_000 && werr.retry_after_ms <= 2 * contracts.PROVIDER_FAULT_HOUR_MS, "got %d", werr.retry_after_ms)
    testing.expect(t, werr.reset_known, "the late window reset reaches the Hub as a stated reset")
}
