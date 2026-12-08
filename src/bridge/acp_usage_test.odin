package main

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// ACP runtimes report token usage through their protocol driver into the same
// per-instance accumulator as ham.ext.v1 extensions (extension_token_usage.odin).

Usage_Test_Snapshot :: struct {
    found, has_context, has_output, pushed: bool,
    context_tokens, reported_window, output_tokens_total, pushed_context: i64,
    source, session: string,
}
usage_test_snapshot :: proc(instance: string) -> (s: Usage_Test_Snapshot) {
    sync.mutex_lock(&bridge_ext_mutex); defer sync.mutex_unlock(&bridge_ext_mutex)
    for e in bridge_ext_states {
        if e.agent_instance_id != instance do continue
        u := e.token_usage
        return {true, u.has_context, u.has_output_total, u.has_pushed, u.context_tokens, u.reported_window, u.output_tokens_total, u.last_push_context,
            strings.clone(u.context_source, context.temp_allocator), strings.clone(u.session_id, context.temp_allocator)}
    }
    return
}

usage_test_open :: proc(f: ^T4_Runtime_Test, instance: string, provider: string = "claude") {
    t4_runtime_open(f, instance, "/unused/bootstrap", provider)
    acp_rpc_close(f.r.client); acp_test_delete(&f.f); f.f = {}
    sync.atomic_store(&f.f.clock, 1000000)
    f.r.client, _ = acp_rpc_open({data = &f.f, instance = f.r.instance, launch_epoch = f.r.epoch,
        write = acp_test_write, ack = acp_test_ack, close = acp_test_close, now_ms = acp_test_clock},
        {data = f, checkpoint = t4_runtime_checkpoint, notification = codex_test_notification, restore_completion = t4_runtime_restore_completion},
        acp_runtime_driver(f.r).rpc)
    acp_runtime_replace(&f.r.session, "s")
}
usage_test_close :: proc(f: ^T4_Runtime_Test, instance: string) {
    f.r.d.stopped = true
    acp_runtime_destroy(f.r); acp_test_delete(&f.f)
    bridge_runtime_set_status(instance, "stopped", "idle")
}
usage_test_replay :: proc(data: rawptr, c: ^ACP_RPC_Client, argument: string) -> bool {
    f := cast(^T4_Runtime_Test)data
    f.r.d.replay_only = argument == "on"
    return true
}

@(test)
acp_usage_update_reaches_token_accumulator :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    instance := "inst_acp_usage_claude"
    f: T4_Runtime_Test; usage_test_open(&f, instance); defer usage_test_close(&f, instance)
    testing.expect(t, f.r.driver == &acp_protocol_acp_driver)
    // Shape from @agentclientprotocol/claude-agent-acp: used/size plus cost and _meta.
    codex_test_frame(t, &f, 1, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":53000,"size":200000,"cost":{"amount":0.42,"currency":"USD"},"_meta":{"_claude/model":"m"}}}}`)
    s := usage_test_snapshot(instance)
    testing.expect(t, s.found && s.has_context && !s.has_output)
    testing.expect_value(t, s.context_tokens, i64(53000))
    testing.expect_value(t, s.reported_window, i64(200000))
    testing.expect_value(t, s.source, ACP_USAGE_SOURCE)
    testing.expect_value(t, s.session, "s")
    // The first snapshot goes to the hub at once (throttled push).
    testing.expect(t, s.pushed && s.pushed_context == 53000)
    // Another session's update and replayed history do not move the snapshot.
    codex_test_frame(t, &f, 2, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"usage_update","used":1,"size":2}}}`)
    cmd := ACP_RPC_Command{kind = .Runtime, a = "on", runtime_work = usage_test_replay, runtime_data = &f}
    acp_rpc_call(f.r.client, &cmd)
    codex_test_frame(t, &f, 3, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":7,"size":200000}}}`)
    testing.expect_value(t, usage_test_snapshot(instance).context_tokens, i64(53000))
    cmd = {kind = .Runtime, a = "off", runtime_work = usage_test_replay, runtime_data = &f}
    acp_rpc_call(f.r.client, &cmd)
    codex_test_frame(t, &f, 4, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":61000,"size":1000000}}}`)
    s = usage_test_snapshot(instance)
    testing.expect_value(t, s.context_tokens, i64(61000))
    testing.expect_value(t, s.reported_window, i64(1000000))
    // R7 (replaces R4's ACP-stays-Normal pin): protocol usage past
    // rollover_pct feeds the ACP runtime's context policy. Mid-turn it only
    // marks the compaction pending: no handoff request, no restart.
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do inst.runtime_transport = acp_agent_runtime.transport
    sync.mutex_unlock(&bridge_runtime_mutex)
    defer bridge_rollover_forget(instance)
    codex_test_frame(t, &f, 5, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":950000,"size":1000000}}}`)
    testing.expect_value(t, usage_test_snapshot(instance).context_tokens, i64(950000))
    testing.expect_value(t, bridge_rollover_phase_of(instance), Bridge_Rollover_Phase.Pending)
    testing.expect(t, bridge_runtime_can_compact(instance), "the ACP runtime compacts instead of rolling over")
}

@(test)
acp_codex_token_usage_reaches_token_accumulator :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
    codex_test_active(&f)
    // Shape from `codex app-server generate-json-schema`
    // (v2/ThreadTokenUsageUpdatedNotification.json); it arrives outside a prompt too.
    codex_test_frame(t, &f, 1, `{"method":"thread/tokenUsage/updated","params":{"threadId":"s","turnId":"t1","tokenUsage":{`+
        `"total":{"totalTokens":90000,"inputTokens":80000,"cachedInputTokens":40000,"outputTokens":10000,"reasoningOutputTokens":2000},`+
        `"last":{"totalTokens":31000,"inputTokens":29000,"cachedInputTokens":20000,"outputTokens":2000,"reasoningOutputTokens":500},"modelContextWindow":258400}}}`)
    s := usage_test_snapshot(f.r.instance)
    testing.expect(t, s.found && s.has_context && s.has_output)
    // Same formula as the PTY rollout reader: last total minus reasoning output.
    testing.expect_value(t, s.context_tokens, i64(30500))
    testing.expect_value(t, s.context_tokens, contracts.codex_context_tokens(31000, 500))
    testing.expect_value(t, s.output_tokens_total, i64(10000))
    testing.expect_value(t, s.reported_window, i64(258400))
    testing.expect_value(t, s.source, ACP_CODEX_USAGE_SOURCE)
    // A null window keeps the last reported one; another thread is ignored.
    codex_test_frame(t, &f, 2, `{"method":"thread/tokenUsage/updated","params":{"threadId":"s","turnId":"t2","tokenUsage":{`+
        `"total":{"totalTokens":95000,"inputTokens":84000,"cachedInputTokens":40000,"outputTokens":11000,"reasoningOutputTokens":2000},`+
        `"last":{"totalTokens":36000,"inputTokens":35000,"cachedInputTokens":20000,"outputTokens":1000,"reasoningOutputTokens":0},"modelContextWindow":null}}}`)
    codex_test_frame(t, &f, 3, `{"method":"thread/tokenUsage/updated","params":{"threadId":"other","turnId":"t","tokenUsage":{"total":{"totalTokens":1,"outputTokens":1},"last":{"totalTokens":1},"modelContextWindow":5}}}`)
    s = usage_test_snapshot(f.r.instance)
    testing.expect_value(t, s.context_tokens, i64(36000))
    testing.expect_value(t, s.output_tokens_total, i64(11000))
    testing.expect_value(t, s.reported_window, i64(258400))
}

usage_test_samples :: proc(r: ^ACP_Runtime, usage: proc(r: ^ACP_Runtime, method, params: string, out: ^[dynamic]contracts.Usage_Sample), method, params: string) -> []contracts.Usage_Sample {
    out := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
    usage(r, method, params, &out)
    return out[:]
}

@(test)
acp_driver_usage_rejects_malformed_reports :: proc(t: ^testing.T) {
    r := ACP_Runtime{session = "s"}
    for params in ([]string{
        `{"sessionId":"s","update":{"sessionUpdate":"usage_update","size":200000}}`,
        `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":-1,"size":200000}}`,
        `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":"10","size":200000}}`,
        `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":10.5,"size":200000}}`,
        `{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","used":10}}`,
    }) {
        testing.expectf(t, len(usage_test_samples(&r, acp_driver_acp_usage, "session/update", params)) == 0, "%s rejected", params)
    }
    testing.expect(t, len(usage_test_samples(&r, acp_driver_acp_usage, "session/other", `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":1}}`)) == 0)
    // A missing or zero size reports context without a window.
    got := usage_test_samples(&r, acp_driver_acp_usage, "session/update", `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":12,"size":0}}`)
    testing.expect(t, len(got) == 1 && got[0].kind == .Occupancy && got[0].has_context && got[0].context_tokens == 12 && got[0].context_window == 0)
    testing.expect(t, len(usage_test_samples(&r, acp_codex_usage, "thread/tokenUsage/updated", `{"threadId":"s","tokenUsage":{"total":{"outputTokens":3},"last":{}}}`)) == 0)
    // Without a usable total the update still reports context, as occupancy.
    got = usage_test_samples(&r, acp_codex_usage, "thread/tokenUsage/updated", `{"threadId":"s","tokenUsage":{"total":{},"last":{"totalTokens":5}}}`)
    testing.expect(t, len(got) == 1 && got[0].kind == .Occupancy && got[0].context_tokens == 5 && got[0].context_window == 0)
}

// REQ-USE-5: a Codex thread/tokenUsage/updated is one Cumulative sample per
// thread; channels from total (inputTokens includes the cached reads), last
// from last, the window from modelContextWindow, the price from the model
// thread/start answered with.
@(test)
acp_codex_usage_emits_cumulative_sample :: proc(t: ^testing.T) {
    r := ACP_Runtime{session = "s", usage_model = "gpt-5.1-codex"}
    got := usage_test_samples(&r, acp_codex_usage, "thread/tokenUsage/updated", `{"threadId":"s","turnId":"t1","tokenUsage":{`+
        `"total":{"totalTokens":90000,"inputTokens":80000,"cachedInputTokens":40000,"outputTokens":10000,"reasoningOutputTokens":2000},`+
        `"last":{"totalTokens":31000,"inputTokens":29000,"cachedInputTokens":20000,"outputTokens":2000,"reasoningOutputTokens":500},"modelContextWindow":258400}}`)
    if !testing.expect_value(t, len(got), 1) do return
    s := got[0]
    testing.expect_value(t, s.kind, contracts.Usage_Sample_Kind.Cumulative)
    testing.expect_value(t, s.stream, "s")
    testing.expect_value(t, s.model, "gpt-5.1-codex")
    testing.expect_value(t, s.channels, contracts.Usage_Channels{input_uncached = 40000, cache_read = 40000, output = 10000, reasoning = 2000})
    testing.expect(t, s.has_last)
    testing.expect_value(t, s.last, contracts.Usage_Channels{input_uncached = 9000, cache_read = 20000, output = 2000, reasoning = 500})
    testing.expect(t, s.has_context && s.context_tokens == 30500 && s.context_window == 258400)
    testing.expect_value(t, s.cost_kind, contracts.Usage_Cost_Kind.None)
    // Another thread is ignored.
    testing.expect(t, len(usage_test_samples(&r, acp_codex_usage, "thread/tokenUsage/updated", `{"threadId":"x","tokenUsage":{"total":{"inputTokens":1,"outputTokens":1},"last":{"totalTokens":1}}}`)) == 0)
}

// REQ-USE-6: usage_update's USD cost becomes a Cumulative cost sample next to
// the occupancy; other currencies and bad amounts are ignored. PromptResponse
// usage becomes a Request sample keyed by session, input and request id.
@(test)
acp_driver_acp_usage_cost_and_prompt_samples :: proc(t: ^testing.T) {
    r := ACP_Runtime{session = "s", provider = "claude"}
    r.d.current_input = "msg_1"
    got := usage_test_samples(&r, acp_driver_acp_usage, "session/update", `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":53000,"size":200000,"cost":{"amount":0.42,"currency":"usd"}}}`)
    if !testing.expect_value(t, len(got), 2) do return
    testing.expect(t, got[0].kind == .Occupancy && got[0].context_tokens == 53000 && got[0].context_window == 200000 && got[0].cost_kind == .None)
    testing.expect(t, got[1].kind == .Cumulative && !got[1].has_context && got[1].stream == "s" && contracts.usage_channels_is_zero(got[1].channels))
    testing.expect_value(t, got[1].cost_kind, contracts.Usage_Cost_Kind.Cumulative)
    testing.expect_value(t, got[1].cost_micros, i64(420000))
    testing.expect(t, r.usage_cost_reported)
    for cost in ([]string{`{"amount":1,"currency":"EUR"}`, `{"amount":-1,"currency":"USD"}`, `{"amount":"1","currency":"USD"}`, `{"currency":"USD"}`, `null`}) {
        r2 := ACP_Runtime{session = "s", provider = "claude"}
        got = usage_test_samples(&r2, acp_driver_acp_usage, "session/update", strings.concatenate({`{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":1,"cost":`, cost, `}}`}, context.temp_allocator))
        testing.expectf(t, len(got) == 1 && got[0].kind == .Occupancy && !r2.usage_cost_reported, "%s ignored", cost)
    }

    out := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
    usage := acp_event_object(`{"stopReason":"end_turn","usage":{"totalTokens":3000,"inputTokens":2500,"outputTokens":500,"thoughtTokens":40,"cachedReadTokens":2000,"cachedWriteTokens":100}}`)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("7"), usage, &out)
    if !testing.expect_value(t, len(out), 1) do return
    testing.expect_value(t, out[0].kind, contracts.Usage_Sample_Kind.Request)
    testing.expect_value(t, out[0].key, "s:msg_1:7")
    // Claude's inputTokens excludes the cache (usage_input_excludes_cache):
    // the cache counters are kept whole, on top of the uncached input.
    testing.expect_value(t, out[0].channels, contracts.Usage_Channels{input_uncached = 2500, cache_read = 2000, cache_write = 100, output = 500, reasoning = 40})
    // The session reports its own cost: a zero reported delta keeps the estimate out.
    testing.expect(t, out[0].cost_kind == .Delta && out[0].cost_micros == 0)
    // Without a reported cost the prompt is estimated; a response without usage adds nothing.
    clear(&out)
    r.usage_cost_reported = false
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("8"), usage, &out)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("9"), acp_event_object(`{"stopReason":"end_turn"}`), &out)
    testing.expect(t, len(out) == 1 && out[0].cost_kind == .None)
    // A provider with the ACP schema reading (inputTokens includes the cache)
    // carves the cache out of the input, clamped to it.
    generic := ACP_Runtime{session = "s", provider = "opencode"}
    generic.d.current_input = "msg_1"
    clear(&out)
    acp_driver_acp_prompt_usage(&generic, ACP_RPC_ID("2"), usage, &out)
    if testing.expect_value(t, len(out), 1) {
        testing.expect_value(t, out[0].channels, contracts.Usage_Channels{input_uncached = 400, cache_read = 2000, cache_write = 100, output = 500, reasoning = 40})
    }
    clear(&out)
    acp_driver_acp_prompt_usage(&generic, ACP_RPC_ID("3"), acp_event_object(`{"usage":{"inputTokens":100,"outputTokens":5,"cachedReadTokens":80,"cachedWriteTokens":50}}`), &out)
    if testing.expect_value(t, len(out), 1) {
        testing.expect_value(t, out[0].channels, contracts.Usage_Channels{input_uncached = 0, cache_read = 80, cache_write = 20, output = 5})
    }
    // Claude with cache counters larger than inputTokens (a ~190K-context
    // turn: 3 uncached, 189K read, 1.2K written) keeps every cache token.
    clear(&out)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("10"), acp_event_object(`{"usage":{"inputTokens":3,"outputTokens":900,"cachedReadTokens":189000,"cachedWriteTokens":1200}}`), &out)
    if testing.expect_value(t, len(out), 1) {
        testing.expect_value(t, out[0].channels, contracts.Usage_Channels{input_uncached = 3, cache_read = 189000, cache_write = 1200, output = 900})
    }
    // Antigravity stays context-only: no cost, no prompt samples.
    ag := ACP_Runtime{session = "s", provider = "antigravity"}
    clear(&out)
    acp_driver_acp_prompt_usage(&ag, ACP_RPC_ID("1"), usage, &out)
    testing.expect_value(t, len(out), 0)
    got = usage_test_samples(&ag, acp_driver_acp_usage, "session/update", `{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":5,"cost":{"amount":0.1,"currency":"USD"}}}`)
    testing.expect(t, len(got) == 1 && got[0].kind == .Occupancy && !ag.usage_cost_reported)
}

// Without an explicitly selected model, Claude's usage is priced as the model
// claude-agent-acp names in usage_update _meta["_claude/model"]: the cost
// sample and later prompt samples carry it. A priced selected model wins; an
// unpriced selection (a catalog alias such as "sonnet") yields to the
// reported model; a missing, empty or non-string _meta model changes nothing;
// a provider without a usage_meta_model_key ignores the key.
@(test)
acp_driver_acp_usage_model_from_meta :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    saved_dir, scratch := usage_test_scratch_begin("acp-meta-unit"); defer usage_test_scratch_end(saved_dir, scratch)
    update :: proc(meta: string) -> string {
        return strings.concatenate({`{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":10,"size":200000,"cost":{"amount":0.1,"currency":"USD"}`, meta, `}}`}, context.temp_allocator)
    }
    prompt := acp_event_object(`{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5}}`)
    out := make([dynamic]contracts.Usage_Sample, context.temp_allocator)

    // No selection: the _meta model prices the cost and the prompt samples.
    r := ACP_Runtime{session = "s", provider = "claude"}
    defer delete(r.usage_model, runtime.heap_allocator())
    r.d.current_input = "msg_1"
    got := usage_test_samples(&r, acp_driver_acp_usage, "session/update", update(`,"_meta":{"_claude/model":"claude-sonnet-5-5"}`))
    if testing.expect_value(t, len(got), 2) do testing.expect_value(t, got[1].model, "claude-sonnet-5-5")
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("1"), prompt, &out)
    if testing.expect_value(t, len(out), 1) do testing.expect_value(t, out[0].model, "claude-sonnet-5-5")
    _, priced := pricing_cost(r.provider, out[0].model if len(out) == 1 else "", {input_uncached = 10, output = 5})
    testing.expect(t, priced, "the reported model is priced")
    // A later update without a usable model keeps the one already reported;
    // a new one replaces it.
    for meta in ([]string{``, `,"_meta":null`, `,"_meta":{}`, `,"_meta":{"_claude/model":""}`, `,"_meta":{"_claude/model":"  "}`, `,"_meta":{"_claude/model":5}`}) {
        got = usage_test_samples(&r, acp_driver_acp_usage, "session/update", update(meta))
        testing.expectf(t, len(got) == 2 && got[1].model == "claude-sonnet-5-5", "%s keeps the reported model", meta)
    }
    got = usage_test_samples(&r, acp_driver_acp_usage, "session/update", update(`,"_meta":{"_claude/model":"claude-opus-5-5"}`))
    if testing.expect_value(t, len(got), 2) do testing.expect_value(t, got[1].model, "claude-opus-5-5")

    // An explicitly selected, priced model is not overridden by the reported one.
    acp_runtime_replace(&r.model, "claude-haiku-4-5"); defer delete(r.model, runtime.heap_allocator())
    _, priced = pricing_lookup(r.provider, r.model)
    testing.expect(t, priced, "the selected model is priced")
    got = usage_test_samples(&r, acp_driver_acp_usage, "session/update", update(`,"_meta":{"_claude/model":"claude-sonnet-5-5"}`))
    if testing.expect_value(t, len(got), 2) do testing.expect_value(t, got[1].model, "claude-haiku-4-5")
    clear(&out)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("2"), prompt, &out)
    if testing.expect_value(t, len(out), 1) do testing.expect_value(t, out[0].model, "claude-haiku-4-5")
    // An unpriced selection (an alias) is priced as the reported model, and
    // stays as it was while none is reported.
    acp_runtime_replace(&r.model, "sonnet")
    got = usage_test_samples(&r, acp_driver_acp_usage, "session/update", update(``))
    if testing.expect_value(t, len(got), 2) do testing.expect_value(t, got[1].model, "claude-sonnet-5-5")
    alias := ACP_Runtime{session = "s", provider = "claude", model = "sonnet"}
    got = usage_test_samples(&alias, acp_driver_acp_usage, "session/update", update(``))
    if testing.expect_value(t, len(got), 2) do testing.expect_value(t, got[1].model, "sonnet")

    // Without any _meta model the samples stay unpriced, as before.
    bare := ACP_Runtime{session = "s", provider = "claude"}
    defer delete(bare.usage_model, runtime.heap_allocator())
    for meta in ([]string{``, `,"_meta":{}`, `,"_meta":{"_claude/model":""}`, `,"_meta":{"other":"claude-sonnet-5-5"}`}) {
        got = usage_test_samples(&bare, acp_driver_acp_usage, "session/update", update(meta))
        testing.expectf(t, len(got) == 2 && got[1].model == "" && bare.usage_model == "", "%s leaves the model unknown", meta)
    }
    clear(&out)
    acp_driver_acp_prompt_usage(&bare, ACP_RPC_ID("3"), prompt, &out)
    if testing.expect_value(t, len(out), 1) do testing.expect_value(t, out[0].model, "")

    // A provider without a usage_meta_model_key ignores Claude's key.
    generic := ACP_Runtime{session = "s", provider = "opencode"}
    defer delete(generic.usage_model, runtime.heap_allocator())
    got = usage_test_samples(&generic, acp_driver_acp_usage, "session/update", update(`,"_meta":{"_claude/model":"claude-sonnet-5-5"}`))
    testing.expect(t, len(got) == 2 && got[1].model == "" && generic.usage_model == "")
}

// Through the runtime: a Claude session whose selection is an unpriced alias
// (the harness selects "sonnet") gets a non-zero estimate from the _meta
// model, while its reported cost still wins.
@(test)
acp_usage_meta_model_prices_estimate :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    saved_dir, scratch := usage_test_scratch_begin("acp-meta-model"); defer usage_test_scratch_end(saved_dir, scratch)
    instance := "inst_acp_usage_meta_model"
    f: T4_Runtime_Test; usage_test_open(&f, instance); defer usage_test_close(&f, instance)
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do inst.runtime_transport = acp_agent_runtime.transport
    sync.mutex_unlock(&bridge_runtime_mutex)
    defer bridge_rollover_forget(instance)
    _, priced := pricing_lookup(f.r.provider, f.r.model)
    testing.expect(t, !priced, "the selection is an unpriced alias")
    codex_test_frame(t, &f, 1, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":53000,"size":200000,"cost":{"amount":0.42,"currency":"USD"},"_meta":{"_claude/model":"claude-sonnet-5-5"}}}}`)
    f.r.initialized = true; f.r.d.ready = true; acp_runtime_replace(&f.r.d.phase, "ready")
    testing.expect(t, t4_runtime_call(&f, "compact"))
    t4_runtime_reply(t, &f, 0, `{"stopReason":"end_turn","usage":{"totalTokens":5100,"inputTokens":2500,"outputTokens":500,"cachedReadTokens":2000,"cachedWriteTokens":100}}`, 2)
    l := usage_test_ledger(instance)
    testing.expect_value(t, l.requests, i64(1))
    testing.expect(t, l.cost_estimate_micros > 0, "the prompt is priced as the reported model")
    testing.expect_value(t, l.cost_micros, i64(420000))
    testing.expect_value(t, l.source, Usage_Cost_Source.Reported)
}

// A Claude PromptResponse whose usage (main loop: 10 uncached, 1000 read,
// 100 written, 5 out) sits inside _meta.quota.model_usage, the turn's spend
// per model including subagents and side calls.
ACP_SIDE_USAGE_PROMPT :: `{"stopReason":"end_turn","usage":{"totalTokens":1115,"inputTokens":10,"outputTokens":5,"cachedReadTokens":1000,"cachedWriteTokens":100},` +
    `"_meta":{"quota":{"token_count":{"totalTokens":1115,"inputTokens":10,"cachedInputTokens":1000,"cachedWriteTokens":100,"outputTokens":5,"reasoningOutputTokens":0},` +
    `"model_usage":[{"model":"claude-opus-5-5[1m]","token_count":{"totalTokens":3395,"inputTokens":30,"cachedInputTokens":3000,"cachedWriteTokens":300,"outputTokens":65,"reasoningOutputTokens":0}},` +
    `{"model":"claude-haiku-4-5","token_count":{"totalTokens":220,"inputTokens":200,"cachedInputTokens":0,"cachedWriteTokens":0,"outputTokens":20,"reasoningOutputTokens":0}}]}}}`

// Subagent and side-call usage (_meta.quota.model_usage beyond the main
// loop) becomes sidechain Request samples: the main model's row minus the
// main loop, every other row whole, priced as the row's model; a reported
// cost keeps them at a zero cost delta. Rows that only hold the main loop,
// missing or malformed rows, and rows none of which holds the main loop add
// nothing; a provider without usage_quota_model_usage ignores them.
@(test)
acp_driver_acp_side_usage_counts_quota_excess :: proc(t: ^testing.T) {
    r := ACP_Runtime{session = "s", provider = "claude", usage_model = "claude-opus-5-5", usage_cost_reported = true}
    r.d.current_input = "msg_1"
    out := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("7"), acp_event_object(ACP_SIDE_USAGE_PROMPT), &out)
    if !testing.expect_value(t, len(out), 3) do return
    main_loop := contracts.Usage_Channels{input_uncached = 10, cache_read = 1000, cache_write = 100, output = 5}
    testing.expect(t, out[0].key == "s:msg_1:7" && !out[0].sidechain && out[0].model == "claude-opus-5-5")
    testing.expect_value(t, out[0].channels, main_loop)
    testing.expect(t, out[1].kind == .Request && out[1].sidechain && !out[1].has_context && out[1].model == "claude-opus-5-5[1m]")
    testing.expect_value(t, out[1].key, "s:msg_1:7:side:claude-opus-5-5[1m]")
    testing.expect_value(t, out[1].channels, contracts.Usage_Channels{input_uncached = 20, cache_read = 2000, cache_write = 200, output = 60})
    testing.expect(t, out[2].sidechain && out[2].model == "claude-haiku-4-5" && out[2].key == "s:msg_1:7:side:claude-haiku-4-5")
    testing.expect_value(t, out[2].channels, contracts.Usage_Channels{input_uncached = 200, output = 20})
    for s in out[1:] do testing.expect(t, s.cost_kind == .Delta && s.cost_micros == 0, "a reported cost stays as reported")
    // Main loop + side calls = every model_usage row once.
    total: contracts.Usage_Channels
    for s in out do total = contracts.usage_channels_add(total, s.channels)
    testing.expect_value(t, total, contracts.Usage_Channels{input_uncached = 230, cache_read = 3000, cache_write = 300, output = 85})
    // Without a reported cost the side calls are estimated like the main loop.
    r.usage_cost_reported = false
    clear(&out)
    acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("8"), acp_event_object(ACP_SIDE_USAGE_PROMPT), &out)
    if testing.expect_value(t, len(out), 3) do for s in out do testing.expect_value(t, s.cost_kind, contracts.Usage_Cost_Kind.None)

    // An alias model with no matching row: the largest row covering the
    // main loop holds it.
    alias := ACP_Runtime{session = "s", provider = "claude", model = "opus"}
    alias.d.current_input = "msg_1"
    clear(&out)
    acp_driver_acp_prompt_usage(&alias, ACP_RPC_ID("9"), acp_event_object(ACP_SIDE_USAGE_PROMPT), &out)
    if testing.expect_value(t, len(out), 3) {
        testing.expect_value(t, out[1].channels, contracts.Usage_Channels{input_uncached = 20, cache_read = 2000, cache_write = 200, output = 60})
        testing.expect_value(t, out[2].channels, contracts.Usage_Channels{input_uncached = 200, output = 20})
    }

    prompt :: proc(rows: string) -> json.Object {
        return acp_event_object(strings.concatenate({`{"stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5,"cachedReadTokens":1000,"cachedWriteTokens":100}`, rows, `}`}, context.temp_allocator))
    }
    for rows in ([]string{
        // Only the main loop ran (also a resumed session's first turn).
        `,"_meta":{"quota":{"model_usage":[{"model":"claude-opus-5-5","token_count":{"inputTokens":10,"cachedInputTokens":1000,"cachedWriteTokens":100,"outputTokens":5}}]}}`,
        // Missing or malformed sources.
        ``, `,"_meta":null`, `,"_meta":{}`, `,"_meta":{"quota":{}}`, `,"_meta":{"quota":{"model_usage":[]}}`, `,"_meta":{"quota":{"model_usage":{"a":1}}}`,
        `,"_meta":{"quota":{"model_usage":[{"model":"claude-haiku-4-5"},{"token_count":{"inputTokens":5,"outputTokens":5}},{"model":"","token_count":{"inputTokens":5,"outputTokens":5}}]}}`,
        // No row holds the main loop: nothing is counted rather than counted twice.
        `,"_meta":{"quota":{"model_usage":[{"model":"claude-haiku-4-5","token_count":{"inputTokens":200,"cachedInputTokens":0,"cachedWriteTokens":0,"outputTokens":20}}]}}`,
    }) {
        clear(&out)
        acp_driver_acp_prompt_usage(&r, ACP_RPC_ID("10"), prompt(rows), &out)
        testing.expectf(t, len(out) == 1 && !out[0].sidechain && out[0].channels == main_loop, "%s adds no side usage", rows)
    }
    // A provider without usage_quota_model_usage ignores the rows.
    generic := ACP_Runtime{session = "s", provider = "opencode"}
    generic.d.current_input = "msg_1"
    clear(&out)
    acp_driver_acp_prompt_usage(&generic, ACP_RPC_ID("11"), acp_event_object(ACP_SIDE_USAGE_PROMPT), &out)
    testing.expect(t, len(out) == 1 && !out[0].sidechain)
}

// Through the runtime: side-call tokens add to the ledger's consumed totals
// and its estimate, while the context gauge keeps the usage_update's `used`
// and the effective cost stays the reported one.
@(test)
acp_usage_side_calls_count_in_consumption_not_context :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    saved_dir, scratch := usage_test_scratch_begin("acp-side-usage"); defer usage_test_scratch_end(saved_dir, scratch)
    instance := "inst_acp_usage_side_calls"
    f: T4_Runtime_Test; usage_test_open(&f, instance); defer usage_test_close(&f, instance)
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do inst.runtime_transport = acp_agent_runtime.transport
    sync.mutex_unlock(&bridge_runtime_mutex)
    defer bridge_rollover_forget(instance)
    codex_test_frame(t, &f, 1, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":53000,"size":200000,"cost":{"amount":0.42,"currency":"USD"},"_meta":{"_claude/model":"claude-opus-5-5"}}}}`)
    f.r.initialized = true; f.r.d.ready = true; acp_runtime_replace(&f.r.d.phase, "ready")
    testing.expect(t, t4_runtime_call(&f, "compact"))
    t4_runtime_reply(t, &f, 0, ACP_SIDE_USAGE_PROMPT, 2)
    l := usage_test_ledger(instance)
    testing.expect_value(t, l.totals, contracts.Usage_Channels{input_uncached = 230, cache_read = 3000, cache_write = 300, output = 85})
    main_cost, main_priced := pricing_cost("claude", "claude-opus-5-5", {input_uncached = 10, cache_read = 1000, cache_write = 100, output = 5})
    opus_cost, _ := pricing_cost("claude", "claude-opus-5-5[1m]", {input_uncached = 20, cache_read = 2000, cache_write = 200, output = 60})
    haiku_cost, haiku_priced := pricing_cost("claude", "claude-haiku-4-5", {input_uncached = 200, output = 20})
    testing.expect(t, main_priced && haiku_priced)
    testing.expect_value(t, l.cost_estimate_micros, main_cost + opus_cost + haiku_cost)
    testing.expect(t, l.cost_estimate_micros > main_cost, "side calls are priced into the estimate")
    testing.expect_value(t, l.cost_micros, i64(420000))
    testing.expect_value(t, l.cost_reported_micros, i64(420000))
    testing.expect_value(t, l.source, Usage_Cost_Source.Reported)
    s := usage_test_snapshot(instance)
    testing.expect(t, s.has_context && s.context_tokens == 53000, "side calls do not move the context gauge")
}

// The instance's usage ledger (T3's Bridge_Ext_Token_Usage.ledger), copied
// out without its maps.
Usage_Test_Ledger :: struct {
    totals: contracts.Usage_Channels,
    requests, cost_micros, cost_reported_micros, cost_estimate_micros: i64,
    source: Usage_Cost_Source,
}
usage_test_ledger :: proc(instance: string) -> (l: Usage_Test_Ledger) {
    sync.mutex_lock(&bridge_ext_mutex); defer sync.mutex_unlock(&bridge_ext_mutex)
    for &e in bridge_ext_states {
        if e.agent_instance_id != instance do continue
        u := &e.token_usage.ledger
        return {u.totals, u.requests, u.cost_micros, u.cost_reported_micros, u.cost_estimate_micros, usage_ledger_cost_source(u)}
    }
    return
}
// codex_test_open on an instance of the caller's own.
usage_test_codex_open :: proc(f: ^T4_Runtime_Test, instance: string) {
    t4_runtime_open(f, instance, "/unused/bootstrap")
    acp_rpc_close(f.r.client); acp_test_delete(&f.f); f.f = {}
    f.r.descriptor.protocol = .Codex_App_Server
    f.r.descriptor.permission_policy = .Once_Only
    f.r.descriptor.permission_category = ""
    f.r.driver = &acp_protocol_codex_driver
    acp_runtime_replace(&f.r.mode, "ask")
    codex_test_connect(f)
}
usage_test_codex_update :: proc(t: ^testing.T, f: ^T4_Runtime_Test, seq: u64, thread, total, last: string) {
    codex_test_frame(t, f, seq, strings.concatenate({`{"method":"thread/tokenUsage/updated","params":{"threadId":"`, thread,
        `","turnId":"t","tokenUsage":{"total":`, total, `,"last":`, last, `,"modelContextWindow":258400}}}`}, context.temp_allocator))
}

// REQ-USE-5 through the runtime: thread totals count as total - baseline; a
// counter that goes backwards counts `last`; after thread/resume
// (acp_runtime_usage_resume) the first total only sets the baseline.
@(test)
acp_codex_usage_counts_thread_deltas_resume_and_backwards :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    saved_dir, scratch := usage_test_scratch_begin("acp-codex"); defer usage_test_scratch_end(saved_dir, scratch)
    // Its own instance: the ledger is per instance and outlives a test.
    instance := "inst_acp_usage_codex"
    f: T4_Runtime_Test; usage_test_codex_open(&f, instance)
    defer { usage_test_close(&f, instance); bridge_permission_test_reset(instance) }
    codex_test_active(&f)
    acp_runtime_replace(&f.r.session, "t4-usage-thread-a")
    before := usage_test_ledger(f.r.instance)
    delta :: proc(a, b: Usage_Test_Ledger) -> contracts.Usage_Channels {
        x, y := a.totals, b.totals
        return {y.input_uncached - x.input_uncached, y.cache_read - x.cache_read, y.cache_write - x.cache_write,
            y.cache_write_1h - x.cache_write_1h, y.output - x.output, y.reasoning - x.reasoning}
    }

    usage_test_codex_update(t, &f, 1, "t4-usage-thread-a",
        `{"totalTokens":11000,"inputTokens":10000,"cachedInputTokens":4000,"outputTokens":1000,"reasoningOutputTokens":200}`,
        `{"totalTokens":11000,"inputTokens":10000,"cachedInputTokens":4000,"outputTokens":1000,"reasoningOutputTokens":200}`)
    testing.expect_value(t, delta(before, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{input_uncached = 6000, cache_read = 4000, output = 1000, reasoning = 200})
    // The next total counts only its growth.
    usage_test_codex_update(t, &f, 2, "t4-usage-thread-a",
        `{"totalTokens":23000,"inputTokens":21000,"cachedInputTokens":12000,"outputTokens":2000,"reasoningOutputTokens":300}`,
        `{"totalTokens":12000,"inputTokens":11000,"cachedInputTokens":8000,"outputTokens":1000,"reasoningOutputTokens":100}`)
    testing.expect_value(t, delta(before, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{input_uncached = 9000, cache_read = 12000, output = 2000, reasoning = 300})
    // A total that went backwards (the counter restarted) counts the newest request alone.
    usage_test_codex_update(t, &f, 3, "t4-usage-thread-a",
        `{"totalTokens":5000,"inputTokens":4500,"cachedInputTokens":1000,"outputTokens":500,"reasoningOutputTokens":0}`,
        `{"totalTokens":5000,"inputTokens":4500,"cachedInputTokens":1000,"outputTokens":500,"reasoningOutputTokens":0}`)
    testing.expect_value(t, delta(before, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{input_uncached = 12500, cache_read = 13000, output = 2500, reasoning = 300})
    // Replayed history is never counted.
    cmd := ACP_RPC_Command{kind = .Runtime, a = "on", runtime_work = usage_test_replay, runtime_data = &f}
    acp_rpc_call(f.r.client, &cmd)
    usage_test_codex_update(t, &f, 4, "t4-usage-thread-a", `{"inputTokens":90000,"outputTokens":9000}`, `{"totalTokens":1,"inputTokens":1,"outputTokens":0}`)
    cmd = {kind = .Runtime, a = "off", runtime_work = usage_test_replay, runtime_data = &f}
    acp_rpc_call(f.r.client, &cmd)
    mid := usage_test_ledger(f.r.instance)
    testing.expect_value(t, delta(before, mid), contracts.Usage_Channels{input_uncached = 12500, cache_read = 13000, output = 2500, reasoning = 300})

    // A resumed thread the ledger never followed: its first total (the
    // thread's earlier usage) only sets the baseline; then deltas count.
    acp_runtime_replace(&f.r.session, "t4-usage-thread-b")
    acp_runtime_usage_resume(f.r)
    usage_test_codex_update(t, &f, 5, "t4-usage-thread-b",
        `{"totalTokens":500000,"inputTokens":480000,"cachedInputTokens":300000,"outputTokens":20000,"reasoningOutputTokens":5000}`,
        `{"totalTokens":40000,"inputTokens":39000,"cachedInputTokens":30000,"outputTokens":1000,"reasoningOutputTokens":0}`)
    testing.expect_value(t, delta(mid, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{})
    usage_test_codex_update(t, &f, 6, "t4-usage-thread-b",
        `{"totalTokens":541000,"inputTokens":520000,"cachedInputTokens":330000,"outputTokens":21000,"reasoningOutputTokens":5000}`,
        `{"totalTokens":41000,"inputTokens":40000,"cachedInputTokens":30000,"outputTokens":1000,"reasoningOutputTokens":0}`)
    testing.expect_value(t, delta(mid, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{input_uncached = 10000, cache_read = 30000, output = 1000})
    // Resuming a thread the ledger already follows (an in-process reconnect)
    // keeps counting deltas against the known baseline.
    acp_runtime_usage_resume(f.r)
    usage_test_codex_update(t, &f, 7, "t4-usage-thread-b",
        `{"totalTokens":543000,"inputTokens":521000,"cachedInputTokens":330000,"outputTokens":22000,"reasoningOutputTokens":5000}`,
        `{"totalTokens":2000,"inputTokens":1000,"cachedInputTokens":0,"outputTokens":1000,"reasoningOutputTokens":0}`)
    testing.expect_value(t, delta(mid, usage_test_ledger(f.r.instance)), contracts.Usage_Channels{input_uncached = 11000, cache_read = 30000, output = 2000})
    // The runtime usage read carries the consumption next to the context.
    u, ok := bridge_ext_usage_snapshot(f.r.instance)
    testing.expect(t, ok && u.has_consumption && u.consumption == usage_test_ledger(f.r.instance).totals && u.context_tokens == 2000)
}

// REQ-USE-6 through the runtime: usage_update's cumulative USD cost counts by
// its growth and wins over the estimate of the prompt usage that follows; a
// repeated cost adds nothing.
@(test)
acp_usage_reported_cost_counts_deltas_and_wins :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    saved_dir, scratch := usage_test_scratch_begin("acp-cost"); defer usage_test_scratch_end(saved_dir, scratch)
    instance := "inst_acp_usage_cost"
    f: T4_Runtime_Test; usage_test_open(&f, instance); defer usage_test_close(&f, instance)
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do inst.runtime_transport = acp_agent_runtime.transport
    sync.mutex_unlock(&bridge_runtime_mutex)
    defer bridge_rollover_forget(instance)
    acp_runtime_replace(&f.r.model, "claude-sonnet-4-5") // a priced model, so an estimate would show
    codex_test_frame(t, &f, 1, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":53000,"size":200000,"cost":{"amount":0.42,"currency":"USD"}}}}`)
    l := usage_test_ledger(instance)
    testing.expect(t, l.cost_micros == 420000 && l.cost_reported_micros == 420000 && l.source == .Reported && l.requests == 0)
    testing.expect(t, contracts.usage_channels_is_zero(l.totals), "a cost carries no tokens")
    codex_test_frame(t, &f, 2, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":54000,"size":200000,"cost":{"amount":0.5,"currency":"USD"}}}}`)
    codex_test_frame(t, &f, 3, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":54000,"size":200000,"cost":{"amount":0.5,"currency":"USD"}}}}`)
    codex_test_frame(t, &f, 4, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":54000,"size":200000,"cost":{"amount":9,"currency":"EUR"}}}}`)
    testing.expect_value(t, usage_test_ledger(instance).cost_micros, i64(500000))
    // The prompt's own usage counts its tokens once; its estimate stays out
    // of the effective cost because the session reports cost.
    f.r.initialized = true; f.r.d.ready = true; acp_runtime_replace(&f.r.d.phase, "ready")
    testing.expect(t, t4_runtime_call(&f, "compact"))
    t4_runtime_reply(t, &f, 0, `{"stopReason":"end_turn","usage":{"totalTokens":5100,"inputTokens":2500,"outputTokens":500,"cachedReadTokens":2000,"cachedWriteTokens":100}}`, 5)
    l = usage_test_ledger(instance)
    // Claude's inputTokens excludes the cache (usage_input_excludes_cache).
    testing.expect_value(t, l.totals, contracts.Usage_Channels{input_uncached = 2500, cache_read = 2000, cache_write = 100, output = 500})
    testing.expect_value(t, l.requests, i64(1))
    testing.expect_value(t, l.cost_micros, i64(500000))
    testing.expect(t, l.cost_estimate_micros > 0, "the prompt was priced, but its estimate does not count")
    testing.expect_value(t, l.source, Usage_Cost_Source.Reported)
}

usage_test_load :: proc(data: rawptr, c: ^ACP_RPC_Client, argument: string) -> bool {
    f := cast(^T4_Runtime_Test)data
    f.r.recovering = true
    acp_driver_acp_open_session(f.r)
    return true
}

// Review finding: a session/load alone must not create a usage ledger. An
// agent that reports no consumption (Antigravity, or one without cost or
// prompt usage) keeps omitting consumption after a recovery; one that
// reports cost has its first cost after the load taken as the baseline.
@(test)
acp_usage_resume_without_consumption_creates_no_ledger :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    saved_dir, scratch := usage_test_scratch_begin("acp-load"); defer usage_test_scratch_end(saved_dir, scratch)
    Case :: struct { instance, provider, update: string, consumption: bool }
    for c in ([]Case{
        {"inst_acp_usage_load_agy", "antigravity", `{"sessionUpdate":"usage_update","used":5000,"size":200000,"cost":{"amount":0.3,"currency":"USD"}}`, false},
        {"inst_acp_usage_load_plain", "claude", `{"sessionUpdate":"usage_update","used":5000,"size":200000}`, false},
        {"inst_acp_usage_load_cost", "claude", `{"sessionUpdate":"usage_update","used":5000,"size":200000,"cost":{"amount":0.3,"currency":"USD"}}`, true},
    }) {
        f: T4_Runtime_Test; usage_test_open(&f, c.instance, c.provider)
        sync.mutex_lock(&bridge_runtime_mutex)
        for &inst in bridge_runtime_instances do if inst.agent_instance_id == c.instance do inst.runtime_transport = acp_agent_runtime.transport
        sync.mutex_unlock(&bridge_runtime_mutex)
        cmd := ACP_RPC_Command{kind = .Runtime, runtime_work = usage_test_load, runtime_data = &f}
        acp_rpc_call(f.r.client, &cmd)
        testing.expectf(t, f.r.d.replay_only && f.r.d.phase == "load" && f.r.usage_resume_pending, "%s: session/load sent", c.provider)
        // History replayed by the load is dropped; then the live session reports.
        codex_test_frame(t, &f, 1, strings.concatenate({`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":`, c.update, `}}`}, context.temp_allocator))
        cmd = {kind = .Runtime, a = "off", runtime_work = usage_test_replay, runtime_data = &f}
        acp_rpc_call(f.r.client, &cmd)
        codex_test_frame(t, &f, 2, strings.concatenate({`{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":`, c.update, `}}`}, context.temp_allocator))
        u, ok := bridge_ext_usage_snapshot(c.instance)
        testing.expectf(t, ok && u.context_tokens == 5000, "%s: context still reported", c.provider)
        status := bridge_ext_status_json(c.instance)
        sync.mutex_lock(&bridge_ext_mutex)
        ready := false
        for e in bridge_ext_states do if e.agent_instance_id == c.instance do ready = e.token_usage.ledger_ready
        sync.mutex_unlock(&bridge_ext_mutex)
        if c.consumption {
            // The first cost after the load is the session's earlier cost: baseline only.
            l := usage_test_ledger(c.instance)
            testing.expect(t, ready && l.cost_micros == 0 && !f.r.usage_resume_pending)
            codex_test_frame(t, &f, 3, `{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"usage_update","used":6000,"cost":{"amount":0.35,"currency":"USD"}}}}`)
            testing.expect_value(t, usage_test_ledger(c.instance).cost_micros, i64(50000))
        } else {
            testing.expectf(t, !ready && !u.has_consumption && !strings.contains(status, `"consumption"`), "%s: no ledger, consumption omitted: %s", c.provider, status)
        }
        delete(status)
        usage_test_close(&f, c.instance)
    }
}

// R7: Claude ACP compacts natively with a /compact prompt turn
// (@agentclientprotocol/claude-agent-acp runs slash commands as a turn), only
// on an idle session; the turn ends like any other.
@(test)
acp_claude_compact_is_a_slash_compact_turn_when_idle :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    instance := "inst_acp_compact_claude"
    f: T4_Runtime_Test; usage_test_open(&f, instance); defer usage_test_close(&f, instance)
    testing.expect(t, f.r.driver == &acp_protocol_acp_driver)
    // Not ready yet (no session set up): nothing is sent.
    testing.expect(t, !t4_runtime_call(&f, "compact"))
    f.r.initialized = true; f.r.d.ready = true; acp_runtime_replace(&f.r.d.phase, "ready")
    testing.expect(t, t4_runtime_call(&f, "compact"))
    if !acp_test_wait(t, &f.f, .Writes, 1) do return
    sync.mutex_lock(&f.f.mu)
    line := strings.clone(f.f.writes[0].bytes, context.temp_allocator)
    sync.mutex_unlock(&f.f.mu)
    testing.expect(t, strings.contains(line, `"method":"session/prompt"`) && strings.contains(line, `"text":"/compact"`) && strings.contains(line, `"sessionId":"s"`), line)
    testing.expect(t, f.r.d.phase == "prompt" && strings.has_prefix(f.r.d.current_input, ACP_COMPACT_INPUT_PREFIX))
    // Never mid-turn.
    testing.expect(t, !t4_runtime_call(&f, "compact"))
    sync.mutex_lock(&f.f.mu); writes := len(f.f.writes); sync.mutex_unlock(&f.f.mu)
    testing.expect_value(t, writes, 1)
    t4_runtime_reply(t, &f, 0, `{"stopReason":"end_turn"}`, 1)
    testing.expect(t, f.r.d.phase == "ready" && f.r.d.current_input == "")
}

// R7: Codex app-server compacts with thread/compact/start
// (codex-schema v2 ThreadCompactStartParams {threadId}); the compaction runs
// as a turn and ends through turn/completed. A refusal ends that turn without
// breaking the session. Never mid-turn.
@(test)
acp_codex_compact_sends_thread_compact_start_when_idle :: proc(t: ^testing.T) {
    sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
    old := bridge_local_token_records; bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
    defer { delete(bridge_local_token_records); bridge_local_token_records = old }
    f: T4_Runtime_Test; codex_test_open(&f); defer codex_test_close(&f)
    codex_test_active(&f)
    testing.expect(t, t4_runtime_call(&f, "compact"))
    params := codex_test_write(t, &f, 0, "thread/compact/start")
    testing.expect_value(t, acp_event_string(params, "threadId"), "s")
    testing.expect(t, f.r.d.phase == "prompt")
    testing.expect(t, !t4_runtime_call(&f, "compact"))
    codex_test_reply(t, &f, 0, 1, `{}`)
    codex_test_frame(t, &f, 2, `{"method":"turn/started","params":{"threadId":"s","turn":{"id":"turn-c1","status":"inProgress"}}}`)
    codex_test_frame(t, &f, 3, `{"method":"turn/completed","params":{"threadId":"s","turn":{"id":"turn-c1","status":"completed"}}}`)
    testing.expect(t, f.r.d.phase == "ready" && f.r.d.current_input == "" && f.r.d.error == "")
    // A refused compaction: the session stays usable.
    testing.expect(t, t4_runtime_call(&f, "compact"))
    codex_test_write(t, &f, 1, "thread/compact/start")
    sync.mutex_lock(&f.f.mu)
    id := strings.clone(acp_rpc_raw_id(f.f.writes[1].bytes), context.temp_allocator)
    sync.mutex_unlock(&f.f.mu)
    codex_test_frame(t, &f, 4, strings.concatenate({`{"id":`, id, `,"error":{"code":-32600,"message":"compaction unavailable"}}`}, context.temp_allocator))
    testing.expect(t, f.r.d.phase == "ready" && f.r.d.error == "", f.r.d.error)
    // Mid-turn: a user turn is running, so no compaction is sent.
    codex_test_start(t, &f, "msg_busy")
    codex_test_write(t, &f, 2, "turn/start")
    testing.expect(t, !t4_runtime_call(&f, "compact"))
    sync.mutex_lock(&f.f.mu); writes := len(f.f.writes); sync.mutex_unlock(&f.f.mu)
    testing.expect_value(t, writes, 3)
}
