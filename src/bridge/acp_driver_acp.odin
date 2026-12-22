package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"

ACP_INITIALIZE_PARAMS :: `{"protocolVersion":1,"clientInfo":{"name":"heimdall","version":"`+contracts.APP_VERSION+`"},"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}`

acp_runtime_session_params :: proc(r: ^ACP_Runtime) -> string {
    raw, _ := json.marshal(struct{cwd: string, mcpServers: []string}{r.run_dir, {}} , allocator = context.temp_allocator)
    return string(raw)
}

acp_runtime_configure :: proc(r: ^ACP_Runtime, category, value, failure: string) {
    if category == "mode" && r.descriptor.permission_policy == .Once_Only {
        if !contracts.acp_descriptor_effective_mode_valid(r.descriptor, value) {
            acp_runtime_config_error(r, failure); return
        }
        // Once-only policy is enforced by the bridge for each inbound request.
        // Provider session/reasoning modes are unrelated to tool approval.
        acp_runtime_ready(r)
        return
    }
    id: string
    ok: bool
    value := value
    if category == "model" {
        // A catalog id the agent does not list falls back to its family alias.
        chosen := acp_config_model_value(r.d.config_json, r.descriptor, value)
        if chosen == "" { acp_runtime_config_error(r, failure); return }
        if chosen != value {
            fmt.eprintfln("ACP_MODEL_ALIAS instance=%q provider=%q requested=%q selected=%q", r.instance, r.provider, value, chosen)
        }
        acp_runtime_replace(&r.d.model_value, chosen)
        value = r.d.model_value
        id, ok = acp_config_model_selection(r.d.config_json, r.descriptor, value)
    } else do id, ok = acp_config_selection(r.d.config_json, r.descriptor.permission_category, value)
    defer delete(id)
    if !ok { acp_runtime_config_error(r, failure); return }
    acp_runtime_replace(&r.d.phase, category)
    raw, _ := json.marshal(struct{sessionId, configId, value: string}{r.session, id, value}, allocator = context.temp_allocator)
    acp_runtime_request(r, "session/set_config_option", string(raw))
}

// A configuration the agent does not offer. An unavailable model is an
// entry-scoped provider fault (failover tries another model or provider).
acp_runtime_config_error :: proc(r: ^ACP_Runtime, failure: string) {
    if failure == "acp_model_unavailable" { acp_runtime_error(r, failure, fault = ACP_MODEL_UNAVAILABLE_FAULT); return }
    acp_runtime_error(r, failure)
}

// Embedded resources are optional in ACP; resource_link is baseline. Only a
// descriptor that opts in may fall back to linking the bootstrap file.
acp_runtime_bootstrap_supported :: proc(r: ^ACP_Runtime) -> bool {
    return r.d.embedded_context || r.descriptor.bootstrap_resource_link
}

// The model value the session was asked to select: the family alias when the
// catalog id fell back to one, else the catalog id (also for journals that
// predate model_value).
acp_runtime_model_value :: proc(r: ^ACP_Runtime) -> string {
    return r.d.model_value if r.d.model_value != "" else r.model
}

// The descriptor's agent-default model keeps the agent's own model choice.
acp_runtime_model_selected :: proc(r: ^ACP_Runtime) -> bool {
    return r.model != "" && (r.descriptor.agent_default_model == "" || r.model != r.descriptor.agent_default_model)
}

acp_driver_acp_ready :: proc(r: ^ACP_Runtime) {
    if !r.d.starter_sent && !acp_runtime_bootstrap_supported(r) { acp_runtime_error(r, "acp_bootstrap_unsupported"); return }
    // Without embedded context the starter refers to the linked bootstrap file.
    acp_runtime_session_ready(r, starter_links_bootstrap = !r.d.embedded_context)
}

acp_driver_acp_prompt :: proc(r: ^ACP_Runtime, input: Bridge_Inbox_Input, bootstrap := false) {
    r.d.cancelling = false
    acp_runtime_replace(&r.d.phase, "prompt")
    acp_runtime_replace(&r.d.current_input, input.id)
    blocks := make([dynamic]json.Value, allocator = context.temp_allocator)
    text := make(json.Object, allocator = context.temp_allocator)
    text["type"] = json.String("text"); text["text"] = json.String(input.text); append(&blocks, text)
    if bootstrap {
        if !acp_runtime_bootstrap_supported(r) { acp_runtime_error(r, "acp_bootstrap_unsupported"); return }
        path := strings.concatenate({r.run_dir, "/", r.binding.bootstrap_filename}, context.temp_allocator)
        uri := strings.concatenate({"file://", path}, context.temp_allocator)
        block := make(json.Object, allocator = context.temp_allocator)
        if r.d.embedded_context {
            content, err := os.read_entire_file(path, context.temp_allocator)
            if err != nil { acp_runtime_error(r, "acp_bootstrap_unsupported"); return }
            resource := make(json.Object, allocator = context.temp_allocator)
            resource["uri"] = json.String(uri)
            resource["mimeType"] = json.String("text/markdown"); resource["text"] = json.String(string(content))
            block["type"] = json.String("resource"); block["resource"] = resource
        } else {
            if !os.exists(path) { acp_runtime_error(r, "acp_bootstrap_unsupported"); return }
            block["type"] = json.String("resource_link"); block["uri"] = json.String(uri)
            block["name"] = json.String(r.binding.bootstrap_filename); block["mimeType"] = json.String("text/markdown")
        }
        append(&blocks, block)
    }
    raw, _ := json.marshal(struct{sessionId: string, prompt: []json.Value}{r.session, blocks[:]}, allocator = context.temp_allocator)
    // Before the prompt leaves: the provider's post-turn evidence baseline.
    acp_turn_outcome_begin(r, input.id)
    if acp_runtime_events.prompt_started != nil do acp_runtime_events.prompt_started(r, input.id, input.voice_input_id)
    if acp_runtime_request(r, "session/prompt", string(raw)) {
        bridge_runtime_note_agent_activity(r.instance, "active", "acp")
    }
}

// claude-agent-acp runs slash commands sent as a prompt; /compact compacts
// the session's context in that turn.
ACP_CLAUDE_COMPACT_PROMPT :: "/compact"

acp_driver_acp_compact :: proc(r: ^ACP_Runtime) -> bool {
    if r.session == "" do return false
    id := fmt.tprintf("%s%d", ACP_COMPACT_INPUT_PREFIX, r.client.state.next_rpc_id)
    acp_driver_acp_prompt(r, Bridge_Inbox_Input{id = id, text = ACP_CLAUDE_COMPACT_PROMPT})
    return r.d.phase == "prompt" && r.d.error == ""
}

acp_driver_acp_result :: proc(data: rawptr, result: ACP_RPC_Result) {
    defer acp_rpc_result_delete(result)
    r := cast(^ACP_Runtime)data
    if !acp_runtime_current(r) || r.d.error != "" do return
    if !result.ok {
        // A failed attachment does not prove process death. The owner replaces
        // the RPC connection from its last checkpoint after this callback exits.
        if result.error.message == "acp_pipe_lost" || result.error.message == "acp_pipe_gap" do return
        // Local RPC shutdown/timeouts use -32000 too; they are never auth.
        local := strings.has_prefix(result.error.message, "acp_")
        safe_reason := "acp_rpc_failed"
        switch result.error.message {
        case "acp_pipe_lost", "acp_pipe_write_failed", "acp_adapter_exited", "acp_rpc_timeout", "acp_protocol_error", "acp_state_write_failed": safe_reason = result.error.message
        }
        if local { acp_runtime_error(r, safe_reason); return }
        // An agent's error: auth (-32000 by default), quota, rate limit or an
        // unavailable model becomes a classified fault; anything else stays
        // the generic acp_rpc_failed. The provider's message never leaves.
        acp_runtime_classified_error(r, .Rpc_Error, result.error.code, result.error.message, result.error.data_json, safe_reason)
        return
    }
    root, err := json.parse(result.result_json, parse_integers = true)
    if err != nil { acp_runtime_error(r, "acp_protocol_error"); return }
    defer json.destroy_value(root)
    obj, valid := root.(json.Object)
    if !valid { acp_runtime_error(r, "acp_protocol_error"); return }
    switch r.d.phase {
    case "initialize":
        version, _ := obj["protocolVersion"].(json.Integer)
        if version != 1 { acp_runtime_error(r, "acp_protocol_error"); return }
        r.initialized = true
        caps, _ := obj["agentCapabilities"].(json.Object)
        load, _ := caps["loadSession"].(json.Boolean); r.load_session = bool(load)
        prompts, _ := caps["promptCapabilities"].(json.Object)
        embedded, _ := prompts["embeddedContext"].(json.Boolean); r.d.embedded_context = bool(embedded)
        meta, _ := obj["_meta"].(json.Object)
        steering, _ := meta["steering"].(json.Object)
        supported, _ := steering["supported"].(json.Boolean); r.d.steering_supported = bool(supported)
        if r.recovering && !r.load_session { acp_runtime_error(r, "acp_pipe_lost"); return }
        if !r.recovering && !acp_runtime_bootstrap_supported(r) { acp_runtime_error(r, "acp_bootstrap_unsupported"); return }
        if method := acp_driver_acp_env_auth_method(r, obj); method != "" {
            acp_runtime_replace(&r.d.phase, "authenticate")
            raw, _ := json.marshal(struct{methodId: string}{method}, allocator = context.temp_allocator)
            acp_runtime_request(r, "authenticate", string(raw))
            return
        }
        acp_driver_acp_open_session(r)
    case "authenticate":
        acp_driver_acp_open_session(r)
    case "new", "load":
        if r.d.phase == "new" {
            session, _ := obj["sessionId"].(json.String)
            if session == "" { acp_runtime_error(r, "acp_protocol_error"); return }
            acp_runtime_replace(&r.session, string(session))
            // A new session has not reported a cost or its model yet.
            r.usage_cost_reported = false; r.usage_resume_pending = false
            acp_runtime_replace(&r.usage_model, "")
        }
        r.d.replay_only = false
        acp_runtime_replace(&r.d.config_json, result.result_json)
        if acp_runtime_model_selected(r) { acp_runtime_configure(r, "model", r.model, "acp_model_unavailable") }
        else { acp_runtime_configure(r, "mode", r.mode, "acp_permission_mode_unsupported") }
    case "model", "mode":
        category := r.d.phase
        value := acp_runtime_model_value(r) if category == "model" else r.mode
        id: string
        selected: bool
        if category == "model" do id, selected = acp_config_model_selection(result.result_json, r.descriptor, value, selected = true)
        else do id, selected = acp_config_selection(result.result_json, r.descriptor.permission_category, value, selected = true)
        delete(id)
        if !selected { acp_runtime_config_error(r, "acp_model_unavailable" if category == "model" else "acp_permission_mode_unsupported"); return }
        acp_runtime_replace(&r.d.config_json, result.result_json)
        if category == "model" { acp_runtime_configure(r, "mode", r.mode, "acp_permission_mode_unsupported") }
        else { acp_runtime_ready(r) }
    case "prompt":
        reason, _ := obj["stopReason"].(json.String)
        switch string(reason) {
        case "end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled":
        case: acp_runtime_error(r, "acp_protocol_error"); return
        }
        acp_permissions_cancel(r)
        usage := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
        acp_driver_acp_prompt_usage(r, result.id, obj, &usage)
        acp_runtime_usage_emit(r, usage[:])
        // A provider that reports an upstream failure as a normal turn end
        // (Antigravity's quota error with end_turn) fails the runtime with the
        // classified fault, like a failed session/prompt, so the Hub fails over.
        if fault, failed := acp_turn_outcome_classify(r, string(reason)); failed {
            acp_runtime_fault_error(r, fault)
            return
        }
        if acp_runtime_events.prompt_finished != nil do acp_runtime_events.prompt_finished(r, r.d.current_input, result.result_json, "")
        bridge_inbox_remember(r.inbox, r.d.current_input)
        acp_runtime_replace(&r.d.current_input, ""); acp_runtime_replace(&r.d.phase, "ready")
        acp_runtime_turn_idle(r)
        acp_runtime_drain(r)
    }
}

// After initialize (and any authenticate): load the saved session when
// recovering, else open a new one.
acp_driver_acp_open_session :: proc(r: ^ACP_Runtime) {
    if r.recovering {
        r.d.replay_only = true; acp_runtime_replace(&r.d.phase, "load")
        acp_runtime_usage_resume(r)
        raw, _ := json.marshal(struct{sessionId, cwd: string, mcpServers: []string}{r.session, r.run_dir, {}}, allocator = context.temp_allocator)
        acp_runtime_request(r, "session/load", string(raw))
    } else {
        acp_runtime_replace(&r.d.phase, "new")
        acp_runtime_request(r, "session/new", acp_runtime_session_params(r))
    }
}

// The auth method to request explicitly: the profile's auth_method when the
// descriptor lists it as environment-backed and the agent advertises it in
// initialize authMethods; "" otherwise (cached CLI credentials apply).
acp_driver_acp_env_auth_method :: proc(r: ^ACP_Runtime, initialize: json.Object) -> string {
    if len(r.descriptor.env_auth_methods) == 0 do return ""
    pp, perr := profile_lookup(r.provider, r.profile)
    if perr != .None do return ""
    return acp_env_auth_method(r.descriptor, pp.config.auth_method, initialize)
}

acp_env_auth_method :: proc(d: contracts.ACP_Provider_Descriptor, selected: string, initialize: json.Object) -> string {
    if selected == "" do return ""
    listed := false
    for method in d.env_auth_methods do if method == selected do listed = true
    if !listed do return ""
    methods, _ := initialize["authMethods"].(json.Array)
    for item in methods {
        method, _ := item.(json.Object)
        if id, _ := method["id"].(json.String); string(id) == selected do return selected
    }
    return ""
}

acp_driver_acp_notification :: proc(r: ^ACP_Runtime, method, params: string) {
    if acp_runtime_events.notification != nil do acp_runtime_events.notification(r, method, params)
}
acp_driver_acp_inbound :: proc(r: ^ACP_Runtime, id, method, params: string) -> bool {
    if method != "session/request_permission" do return false
    obj := acp_event_object(params)
    if r.session == "" || acp_event_string(obj, "sessionId") != r.session { acp_rpc_reply_error(r.client,id,{code=-32602,message="wrong ACP session"}); return true }
    acp_permission_start(r, id, params)
    return true
}

acp_driver_acp_steer :: proc(r: ^ACP_Runtime) -> bool {
    raw, _ := json.marshal(struct{
        sessionId: string,
        prompt: [1]struct{type, text: string},
        _meta: struct{steering: struct{idleBehavior: string}},
    }{sessionId = r.session, prompt = {{"text", acp_inbox_steering_text(r)}}, _meta = {steering = {idleBehavior = "promptRequired"}}}, allocator = context.temp_allocator)
    id, sent := acp_rpc_request(r.client, "_session/steering", string(raw), 0, {acp_inbox_steering_result, r})
    delete(string(id))
    return sent
}

acp_driver_acp_steering_result :: proc(data: rawptr, result: ACP_RPC_Result) {
    defer acp_rpc_result_delete(result)
    r := cast(^ACP_Runtime)data
    if !acp_runtime_current(r) || r.d.error != "" do return
    // A lost connection restores this pending RPC and its exact completion;
    // it must not consume or resubmit an ambiguous steering input.
    if !result.ok && (result.error.message == "acp_pipe_lost" || result.error.message == "acp_pipe_gap") do return
    outcome := ""
    if result.ok {
        obj := acp_event_object(result.result_json)
        outcome = acp_event_string(obj, "outcome")
    }
    if outcome != "injected" && outcome != "promptRequired" && (result.ok || result.error.code != -32601) {
        acp_runtime_error(r, "acp_rpc_failed"); return
    }
    input := r.d.steering_input; r.d.steering_input = {}; r.d.steering_pending = false
    if outcome == "injected" {
        if input.id!="" && r.d.phase=="prompt" do acp_chat_boundary(r)
        acp_delivery_steer_injected(r, input)
        bridge_inbox_remember(r.inbox, input.id); bridge_inbox_input_delete(input)
    } else {
        if !result.ok do r.d.steering_supported = false
        // Front reinsertion keeps FIFO; the input is never steered again.
        acp_delivery_steer_rejected(r, input)
    }
    if !acp_rpc_checkpoint(r.client) { acp_runtime_error(r, "acp_state_write_failed"); return }
    acp_runtime_drain(r)
}

acp_driver_acp_probe_result :: proc(data: rawptr, result: ACP_RPC_Result) {
    defer acp_rpc_result_delete(result)
    p := cast(^ACP_Adapter_Probe)data
    value, err := json.parse(result.result_json, parse_integers = true)
    valid := false
    if err == nil {
        if obj, ok := value.(json.Object); ok { v, _ := obj["protocolVersion"].(json.Integer); valid = v == 1 }
        json.destroy_value(value)
    }
    sync.mutex_lock(&p.mu); p.ok = result.ok && valid; p.done = true; sync.cond_broadcast(&p.cond); sync.mutex_unlock(&p.mu)
}

acp_driver_acp_begin :: proc(r: ^ACP_Runtime) -> bool {
    return acp_runtime_request(r, "initialize", ACP_INITIALIZE_PARAMS)
}
acp_driver_acp_cancel :: proc(r: ^ACP_Runtime) -> bool {
    raw, _ := json.marshal(struct{sessionId: string}{r.session}, allocator = context.temp_allocator)
    return acp_rpc_notify(r.client, "session/cancel", string(raw))
}
acp_driver_acp_probe :: proc(c: ^ACP_RPC_Client, p: ^ACP_Adapter_Probe) -> bool {
    id, sent := acp_rpc_request(c, "initialize", ACP_INITIALIZE_PARAMS, 15000, {acp_driver_acp_probe_result, p})
    delete(string(id))
    return sent
}

acp_driver_acp_rpc_role :: proc(method: string) -> ACP_RPC_Role {
    switch method {
    case "initialize": return .Initialize
    case "authenticate": return .Config
    case "session/new": return .New
    case "session/load": return .Load
    case "session/set_config_option": return .Config
    case "session/prompt": return .Prompt
    case "_session/steering": return .Steering
    }
    return .Other
}

acp_driver_acp_rpc_timeout :: proc(method: string) -> i64 {
    if method == "session/prompt" do return 0
    if method == "session/new" || method == "session/load" do return 60000
    return 15000
}
acp_driver_acp_inbound_timeout :: proc(method: string) -> i64 {
    return 300000 if method == "session/request_permission" else 0
}
acp_driver_acp_cancel_timeout :: proc(method: string) -> i64 {
    return 10000 if method == "session/cancel" else 0
}

acp_driver_acp_durable_valid :: proc(d: ^ACP_Runtime_Durable) -> bool {
    switch d.phase {
    case "initialize", "authenticate", "new", "load", "model", "mode", "ready", "prompt":
    case: return false
    }
    switch d.error {
    case "", "acp_auth_required", "acp_pipe_lost", "acp_pipe_write_failed", "acp_adapter_exited", "acp_rpc_timeout", "acp_rpc_failed", "acp_protocol_error", "acp_state_write_failed", "acp_bootstrap_unsupported", "acp_model_unavailable", "acp_permission_mode_unsupported", "acp_chat_publish_rejected",
         "acp_quota_exhausted", "acp_rate_limited":
    case: return false
    }
    // A fault only ever accompanies an error, and is sanitized (static code,
    // bounded retry hint).
    if !acp_fault_record_valid(d.fault) || (d.fault.kind != "" && d.error == "") do return false
    if len(d.config_json) > ACP_RPC_MAX_LINE || len(d.plan_json)>64*1024 || len(d.starter) > ACP_RPC_MAX_LINE || len(d.current_input) > 1024 || len(d.model_value) > 1024 || d.stream_retries < 0 || d.stream_retries > 4 do return false
    // The queue itself is the inbox's (bridge_inbox_valid); here only the
    // input in flight and the receipts of the outgoing RPC.
    if d.steering_pending != (d.steering_input.id != "") || (d.steering_pending && !bridge_inbox_input_valid(d.steering_input)) do return false
    if len(d.dispatched) > 512 do return false
    for id in d.dispatched do if id == "" || len(id) > 1024 do return false
    if d.report_seq < 0 do return false
    return true
}

acp_driver_acp_permission_request :: proc(method: string) -> bool {
    return method == "session/request_permission"
}

acp_driver_acp_permission_result :: proc(method, params, decision: string) -> string {
    return acp_permission_result(params, decision)
}
acp_driver_acp_permission_relay :: proc(method, params, blocker, provider: string, timeout_ms: int) -> Bridge_Ext_Permission_Request {
    return acp_permission_request(params, blocker, provider, timeout_ms)
}

// ACP `session/update` with sessionUpdate "usage_update" (UsageUpdate in the
// ACP schema: used = tokens currently in context, size = context window,
// optional cost {amount, currency}, the session's cumulative cost). The
// context becomes an Occupancy sample. A USD cost becomes a Cumulative cost
// sample for the session stream with no tokens, so the ledger counts the
// growth of the reported cost (REQ-USE-6); other currencies are ignored.
// The model the descriptor's usage_meta_model_key names in the update's
// _meta (Claude: "_claude/model") is remembered for the session; it prices
// this and later samples (acp_driver_acp_usage_model).
acp_driver_acp_usage :: proc(r: ^ACP_Runtime, method, params: string, out: ^[dynamic]contracts.Usage_Sample) {
    if method != "session/update" do return
    obj := acp_event_object(params)
    if acp_event_string(obj, "sessionId") != r.session do return
    update, _ := obj["update"].(json.Object)
    if acp_event_string(update, "sessionUpdate") != "usage_update" do return
    acp_driver_acp_usage_meta_model(r, update)
    used, used_ok := acp_event_integer(update, "used")
    if !used_ok || used < 0 do return
    occupancy := contracts.Usage_Sample{kind = .Occupancy, stream = r.session, context_tokens = used, has_context = true}
    if size, size_ok := acp_event_integer(update, "size"); size_ok && size > 0 do occupancy.context_window = size
    append(out, occupancy)
    cost, _ := update["cost"].(json.Object)
    if micros, ok := acp_usd_micros(cost); ok && acp_driver_acp_counts_consumption(r) {
        // From now on this session's prompt usage is not estimated on top.
        r.usage_cost_reported = true
        append(out, contracts.Usage_Sample{kind = .Cumulative, stream = r.session, model = acp_driver_acp_usage_model(r),
            cost_micros = micros, cost_kind = .Cumulative})
    }
}

// ACP Cost {amount: number, currency: string} as USD micros; ok=false for
// another currency, a missing, negative or absurd amount.
acp_usd_micros :: proc(cost: json.Object) -> (micros: i64, ok: bool) {
    if cost == nil || !strings.equal_fold(strings.trim_space(acp_event_string(cost, "currency")), "USD") do return
    amount: f64
    #partial switch v in cost["amount"] {
    case json.Integer: amount = f64(v)
    case json.Float:   amount = f64(v)
    case: return
    }
    // amount == amount rejects NaN; a million dollars bounds a session.
    if !(amount == amount) || amount < 0 || amount > 1e6 do return
    return i64(amount * 1e6 + 0.5), true
}

// PromptResponse.usage (ACP schema Usage: totalTokens, inputTokens,
// outputTokens, thoughtTokens?, cachedReadTokens?, cachedWriteTokens?) is
// the prompt's own usage, so it becomes a Request sample keyed by the
// session, the input and the prompt's request id (unique across reconnects,
// which restart request ids). inputTokens includes the cache reads and
// writes unless the descriptor sets usage_input_excludes_cache (Claude: then
// inputTokens is the uncached input and the cache counters stand on their
// own); thoughts are part of the output. Once the session reported its own
// cost the sample carries a zero reported cost delta, so the estimate is not
// added to the reported cost.
acp_driver_acp_prompt_usage :: proc(r: ^ACP_Runtime, id: ACP_RPC_ID, result: json.Object, out: ^[dynamic]contracts.Usage_Sample) {
    if !acp_driver_acp_counts_consumption(r) || r.session == "" do return
    usage, _ := result["usage"].(json.Object)
    if usage == nil do return
    input, input_ok := acp_event_integer(usage, "inputTokens")
    output, output_ok := acp_event_integer(usage, "outputTokens")
    if !input_ok || !output_ok || input < 0 || output < 0 do return
    read, _ := acp_event_integer(usage, "cachedReadTokens")
    write, _ := acp_event_integer(usage, "cachedWriteTokens")
    thought, _ := acp_event_integer(usage, "thoughtTokens")
    uncached: i64
    if d, _ := contracts.provider_descriptor(r.provider); d.usage_input_excludes_cache {
        read, write = max(read, 0), max(write, 0)
        uncached = input
    } else {
        read = clamp(read, 0, input)
        write = clamp(write, 0, input - read)
        uncached = input - read - write
    }
    sample := contracts.Usage_Sample{kind = .Request, model = acp_driver_acp_usage_model(r),
        key = strings.concatenate({r.session, ":", r.d.current_input, ":", string(id)}, context.temp_allocator),
        channels = {input_uncached = uncached, cache_read = read, cache_write = write, output = output, reasoning = clamp(thought, 0, output)}}
    if r.usage_cost_reported do sample.cost_kind = .Delta
    append(out, sample)
    acp_driver_acp_side_usage(r, result, sample, out)
}

// The turn's usage beyond its main loop: subagents, compaction and side
// calls such as title generation, which PromptResponse.usage leaves out but
// the reported cost includes. A descriptor with usage_quota_model_usage reads
// `_meta.quota.model_usage` ([{model, token_count: {inputTokens,
// cachedInputTokens (reads), cachedWriteTokens, outputTokens}}], the turn's
// spend per model, main loop included). The main loop's own counts come off
// the row of its model (acp_driver_acp_main_quota_row), so they are not
// counted twice; every row's remainder becomes a sidechain Request sample
// priced as that row's model and keyed by the prompt's key plus the model.
// Sidechain samples count as consumption, never as context, and follow the
// main sample's cost kind, so a reported cost stays as reported. Missing or
// malformed rows, or rows none of which holds the main loop, add nothing.
// The rows have no 1-hour cache-write split, so cache_write_1h stays 0.
acp_driver_acp_side_usage :: proc(r: ^ACP_Runtime, result: json.Object, main: contracts.Usage_Sample, out: ^[dynamic]contracts.Usage_Sample) {
    if d, _ := contracts.provider_descriptor(r.provider); !d.usage_quota_model_usage do return
    meta, _ := result["_meta"].(json.Object)
    quota, _ := meta["quota"].(json.Object)
    rows, _ := quota["model_usage"].(json.Array)
    if len(rows) == 0 do return
    models := make([dynamic]string, context.temp_allocator)
    counts := make([dynamic]contracts.Usage_Channels, context.temp_allocator)
    for row in rows {
        obj, _ := row.(json.Object)
        model := strings.trim_space(acp_event_string(obj, "model"))
        count, _ := obj["token_count"].(json.Object)
        input, input_ok := acp_event_integer(count, "inputTokens")
        output, output_ok := acp_event_integer(count, "outputTokens")
        if model == "" || len(model) > 256 || !input_ok || !output_ok do continue
        read, _ := acp_event_integer(count, "cachedInputTokens")
        write, _ := acp_event_integer(count, "cachedWriteTokens")
        append(&models, model)
        append(&counts, contracts.Usage_Channels{input_uncached = max(input, 0), cache_read = max(read, 0), cache_write = max(write, 0), output = max(output, 0)})
    }
    m := acp_driver_acp_main_quota_row(models[:], counts[:], main.model, main.channels)
    if m < 0 do return
    for model, i in models {
        side := counts[i]
        if i == m {
            c := main.channels
            side = {input_uncached = max(side.input_uncached - c.input_uncached, 0), cache_read = max(side.cache_read - c.cache_read, 0),
                cache_write = max(side.cache_write - c.cache_write, 0), output = max(side.output - c.output, 0)}
        }
        if contracts.usage_channels_is_zero(side) do continue
        append(out, contracts.Usage_Sample{kind = .Request, model = model, sidechain = true, channels = side, cost_kind = main.cost_kind,
            key = strings.concatenate({main.key, ":side:", model}, context.temp_allocator)})
    }
}

// Which model_usage row holds the main loop: the row named as the main
// sample's model (case and a bracketed variant such as "[1m]" ignored), else
// the largest row that covers the main loop in every channel; -1 when no row
// does, so nothing is counted twice.
acp_driver_acp_main_quota_row :: proc(models: []string, counts: []contracts.Usage_Channels, model: string, main: contracts.Usage_Channels) -> int {
    base :: proc(name: string) -> string {
        name := name
        if i := strings.index_byte(name, '['); i >= 0 do name = name[:i]
        return strings.trim_space(name)
    }
    if want := base(model); want != "" {
        for name, i in models do if strings.equal_fold(base(name), want) do return i
    }
    best, best_total := -1, i64(-1)
    for c, i in counts {
        covers := c.input_uncached >= main.input_uncached && c.cache_read >= main.cache_read && c.cache_write >= main.cache_write && c.output >= main.output
        if total := contracts.usage_channels_sum(c); covers && total > best_total do best, best_total = i, total
    }
    return best
}

// A provider whose descriptor sets usage_context_only (Antigravity) keeps
// reporting context only (no consumption samples): its usage counts inputs
// differently (cached reads outside inputTokens).
acp_driver_acp_counts_consumption :: proc(r: ^ACP_Runtime) -> bool {
    d, _ := contracts.provider_descriptor(r.provider)
    return !d.usage_context_only
}

// The model that prices generic ACP usage. An explicitly selected model the
// pricing table knows wins (the agent was told to run it). A selection the
// table does not price is a catalog alias (claude-agent-acp offers "default",
// "sonnet", "opus", ...), so the concrete model the agent reported in
// usage_update _meta prices it instead; without a reported model the
// selection stays as before. No selection: the reported model, else ""
// (unpriced).
acp_driver_acp_usage_model :: proc(r: ^ACP_Runtime) -> string {
    if !acp_runtime_model_selected(r) do return r.usage_model
    if r.usage_model == "" do return r.model
    if _, priced := pricing_lookup(r.provider, r.model); priced do return r.model
    return r.usage_model
}

// Remembers the model a usage_update's _meta names under the descriptor's
// usage_meta_model_key. A missing, empty, non-string or oversized value
// keeps the model already known.
acp_driver_acp_usage_meta_model :: proc(r: ^ACP_Runtime, update: json.Object) {
    d, _ := contracts.provider_descriptor(r.provider)
    if d.usage_meta_model_key == "" do return
    meta, _ := update["_meta"].(json.Object)
    model := strings.trim_space(acp_event_string(meta, d.usage_meta_model_key))
    if model == "" || len(model) > 256 do return
    acp_runtime_replace(&r.usage_model, model)
}
ACP_USAGE_SOURCE :: "acp_usage_update"
