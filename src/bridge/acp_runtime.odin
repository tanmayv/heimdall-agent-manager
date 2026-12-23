package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import agent_runtime "odin_test:lib/agent_runtime"
import contracts "odin_test:contracts"

ACP_Runtime_Durable :: struct {
    phase, config_json, plan_json, starter, current_input, error: string,
    starter_sent, ready, stopped, auth_required, replay_only, embedded_context: bool,
    token_reissued: bool,
    exit_pending: bool,
    cancelling: bool,
    stream_retries: int,
    steering_supported, steering_pending: bool,
    steering_input: Bridge_Inbox_Input,
    // Inputs the outgoing prompt or steer carries. They left the inbox in
    // memory; this journal write commits that, and restore drops them from an
    // inbox file written before it (the inbox is saved after the journal).
    dispatched: [dynamic]string,
    // Owned by the protocol driver and opaque here; see the driver state procs.
    driver_state: rawptr `json:"-"`,
    // Delivery evidence sequence for this launch epoch (strictly increasing).
    report_seq: i64,
    // The classified provider fault behind `error` (REQ-DET-4), if any. Kept
    // in the journal so a restored terminal checkpoint reports it again.
    fault: ACP_Fault_Record,
    // The advertised model value set on the session: the catalog model id, or
    // the family alias it fell back to (acp_config_model_value). Empty until
    // the model is configured and in journals written before it.
    model_value: string,
}

// A Provider_Fault as journal JSON: wire names and the rule's reason code, all
// heap-owned (acp_runtime_replace). Empty kind: no fault.
ACP_Fault_Record :: struct {
    kind, scope, reason: string,
    retry_after_ms: i64,
    // Provider_Fault.reset_known; absent in journals written before it (false).
    reset_known: bool,
}

acp_fault_record_set :: proc(rec: ^ACP_Fault_Record, fault: contracts.Provider_Fault) {
    if fault.kind == .None { acp_fault_record_delete(rec); return }
    acp_runtime_replace(&rec.kind, contracts.provider_fault_kind_name(fault.kind))
    acp_runtime_replace(&rec.scope, contracts.provider_fault_scope_name(fault.scope))
    acp_runtime_replace(&rec.reason, fault.reason_code)
    rec.retry_after_ms = fault.retry_after_ms
    rec.reset_known = fault.reset_known && fault.retry_after_ms > 0
}

// The record as a fault; reason_code borrows rec.reason.
acp_fault_record_get :: proc(rec: ACP_Fault_Record) -> (contracts.Provider_Fault, bool) {
    kind, ok := contracts.provider_fault_kind_parse(rec.kind)
    if !ok do return {}, false
    scope, _ := contracts.provider_fault_scope_parse(rec.scope)
    return contracts.Provider_Fault{kind = kind, scope = scope, reason_code = rec.reason, retry_after_ms = rec.retry_after_ms, reset_known = rec.reset_known}, true
}

acp_fault_record_valid :: proc(rec: ACP_Fault_Record) -> bool {
    if rec.kind == "" do return rec.scope == "" && rec.reason == "" && rec.retry_after_ms == 0 && !rec.reset_known
    if rec.reset_known && rec.retry_after_ms <= 0 do return false
    if _, ok := contracts.provider_fault_kind_parse(rec.kind); !ok do return false
    if _, ok := contracts.provider_fault_scope_parse(rec.scope); !ok do return false
    return contracts.provider_fault_reason_code_valid(rec.reason) &&
        rec.retry_after_ms >= 0 && rec.retry_after_ms <= contracts.PROVIDER_FAULT_MAX_RETRY_MS
}

acp_fault_record_delete :: proc(rec: ^ACP_Fault_Record) {
    context.allocator = runtime.heap_allocator()
    delete(rec.kind); delete(rec.scope); delete(rec.reason)
    rec^ = {}
}

// T5 attaches telemetry/chat handling here. Hooks execute only on the instance
// dispatcher and must honor replay_only. No RPC pointer escapes in a launch copy.
ACP_Runtime_Events :: struct {
    notification: proc(r: ^ACP_Runtime, method, params: string),
    prompt_started: proc(r: ^ACP_Runtime, input_id, voice_input_id: string),
    prompt_finished: proc(r: ^ACP_Runtime, input_id, result, error: string),
}
acp_runtime_events := ACP_Runtime_Events{acp_events_notification, acp_events_prompt_started, acp_events_prompt_finished}

ACP_Runtime :: struct {
    descriptor: contracts.ACP_Provider_Descriptor,
    driver: ^ACP_Protocol_Driver,
    binding: ACP_Runtime_Binding,
    client: ^ACP_RPC_Client,
    chat: ^ACP_Chat,
    tools:ACP_Tool_Cache,
    permissions: [dynamic]^ACP_Permission_Worker,
    instance, epoch, generation, run_dir, state_path, provider, profile, etag, model, mode, session: string,
    initialized, load_session, recovering: bool,
    quiescing, reconnect_queued: bool,
    next_rpc_id, next_delivery_id: u64,
    saved_tools, saved_outbox: string,
    rec: Bridge_Local_Agent_Token_Record,
    d: ACP_Runtime_Durable,
    // The instance's durable inbox (bridge_inbox.odin), claimed for the life
    // of this runtime; only the dispatcher touches it.
    inbox: ^Bridge_Inbox,
    inbox_unreadable: bool,
    notice_interval_ms: i64,
    inbox_started: bool, // dispatcher enables ticks only after begin/restore
    hint_dispatch_pending: []string, // borrowed within one synchronous prompt call
    // Bounded join (acp_inbox_hint_hold): the front user input held for its
    // own recall hint, and since when (dispatcher clock). In memory only.
    hint_hold_id: string,
    hint_hold_since_ms: i64,
    // Hint notices riding the steer in flight. They stay queued (armored)
    // until the steer resolves: injected removes them, rejected keeps them
    // for the prompt that then carries their message.
    steering_hints: [dynamic]string,
    steering_text: string, // borrowed within one synchronous steer call (acp_inbox_steering_text)
    // Usage (acp_runtime_usage_emit). usage_model: the concrete model the
    // protocol named for this session (Codex thread/start|resume `model`,
    // generic ACP usage_update _meta[usage_meta_model_key]), "" = unknown;
    // it prices consumption. usage_cost_reported: the session
    // reported its own USD cost, so its per-prompt usage is no longer
    // estimated on top (a reported cost wins, REQ-USE-6).
    // usage_resume_pending: this session was resumed (thread/resume or
    // session/load) and its stream is marked in the ledger only with its
    // first consumption sample, so a runtime that never reports consumption
    // never gets a ledger. All three are per process: a bridge restart
    // forgets them (the first prompt after a restart can then be estimated
    // until the session reports cost again).
    usage_model: string,
    usage_cost_reported, usage_resume_pending: bool,
    // Per-turn post-turn fault check (acp_turn_outcome.odin); in memory only.
    turn_outcome: ACP_Turn_Outcome,
}

// The ownership mutex quiesces external producers before closing a client.
// Callbacks never take it. PTY routing reads the runtime transport flag instead
// of taking this mutex, so ACP I/O cannot stall unrelated PTY deliveries.
acp_runtime_mu: sync.Mutex
acp_runtimes: map[string]^ACP_Runtime

acp_runtime_owned :: proc(instance: string) -> bool {
    sync.mutex_lock(&acp_runtime_mu); defer sync.mutex_unlock(&acp_runtime_mu)
    return acp_runtimes[instance] != nil
}

acp_runtime_current :: proc(r: ^ACP_Runtime) -> bool {
    if r.quiescing || r.d.stopped || !bridge_startup_rec_current(r.rec) do return false
    snap, exists := bridge_runtime_instance_snapshot(r.instance)
    return !exists || snap.stopped_intent_unix_ms == 0
}

acp_runtime_replace :: proc(target: ^string, value: string) {
    context.allocator = runtime.heap_allocator()
    if target^ == value do return
    delete(target^); target^ = strings.clone(value)
}

acp_runtime_checkpoint :: proc(data: rawptr, state: ^ACP_State) -> bool {
    r := cast(^ACP_Runtime)data
    if !acp_tools_checkpoint(r,state) do return false
    acp_runtime_replace(&state.bridge, bridge_config.daemon_id)
    acp_runtime_replace(&state.provider, r.provider); acp_runtime_replace(&state.profile, r.profile)
    acp_runtime_replace(&state.run_dir, r.run_dir); acp_runtime_replace(&state.catalog_etag, r.etag)
    state.schema_version = 3
    state.runtime_binding_version = 1
    acp_provider_binding_delete(&state.binding)
    state.binding = acp_provider_binding_copy(r.binding)
    acp_runtime_replace(&state.adapter_version, r.descriptor.pkg.version); acp_runtime_replace(&state.pipe_generation, r.generation)
    acp_runtime_replace(&state.sessionId, r.session); acp_runtime_replace(&state.selected_model, r.model)
    acp_runtime_replace(&state.selected_mode, r.mode)
    state.initialized = r.initialized; state.loadSession = r.load_session
    sync.mutex_lock(&bridge_runtime_mutex)
    for &launch in bridge_runtime_launches {
        if launch.agent_instance_id == r.instance && launch.launch_epoch == r.epoch {
            acp_runtime_replace(&launch.acp_session_id, r.session)
            launch.acp_load_session = r.load_session
        }
    }
    sync.mutex_unlock(&bridge_runtime_mutex)
    if r.chat != nil {
        state.seal_journal = true
        acp_runtime_replace(&state.chat_outbox_json, acp_event_json(r.chat.d))
    }
    raw, ok := acp_runtime_durable_json(r)
    if !ok do return false
    delete(state.runtime_json); state.runtime_json = raw
    return true
}

// The journal holds the outgoing prompt; only now may the inbox file drop
// the inputs it carries. A crash between the two writes leaves them in the
// file, and restore removes them again (acp_runtime_inbox_restore).
acp_runtime_committed :: proc(data: rawptr) -> bool {
    r := cast(^ACP_Runtime)data
    if r.inbox_unreadable do return true
    r.inbox.sealed = r.inbox.sealed || r.chat != nil
    if !bridge_inbox_save(r.inbox) do return false
    acp_inbox_dispatched_clear(r)
    return true
}

// Shared durable fields plus the driver's opaque state under its key.
acp_runtime_durable_json :: proc(r: ^ACP_Runtime) -> (string, bool) {
    raw, err := json.marshal(r.d, allocator = context.temp_allocator)
    if err != nil do return "", false
    out := string(raw)
    driver := acp_runtime_driver(r)
    if driver != nil && driver.state_save != nil && r.d.driver_state != nil {
        state, saved := driver.state_save(r.d.driver_state)
        // A marshalled struct is a non-empty object ending in '}'.
        if !saved || len(out) < 3 || out[len(out)-1] != '}' do return "", false
        out = strings.concatenate({out[:len(out)-1], ",", acp_rpc_quote(driver.state_key), ":", state, "}"}, context.temp_allocator)
    }
    return strings.clone(out), true
}

// Inverse of acp_runtime_durable_json. On failure the caller still owns and
// deletes d (acp_runtime_durable_free_driver_state releases driver state).
// Shared fields use allocator; driver state is always heap-owned.
acp_runtime_durable_load :: proc(driver: ^ACP_Protocol_Driver, raw: string, d: ^ACP_Runtime_Durable, allocator := context.allocator) -> bool {
    if json.unmarshal_string(raw, d, allocator = allocator) != nil do return false
    d.driver_state = nil
    if driver == nil || driver.state_load == nil do return true
    state_json, present, extracted := acp_runtime_durable_driver_json(raw, driver.state_key)
    if !extracted do return false
    if !present do return true // no state saved yet; the driver allocates on first use
    state, ok := driver.state_load(state_json)
    d.driver_state = state
    return ok
}

// The JSON value (temp-allocated) a journal holds under the driver's
// state_key. present is false when the key is absent or null.
acp_runtime_durable_driver_json :: proc(raw, key: string) -> (state_json: string, present, ok: bool) {
    value, err := json.parse_string(raw, .JSON, true, context.temp_allocator)
    if err != nil do return "", false, false
    root, is_object := value.(json.Object)
    if !is_object do return "", false, false
    sub, found := root[key]
    if !found do return "", false, true
    if _, is_null := sub.(json.Null); is_null do return "", false, true
    // Keys sorted so the extracted text is deterministic.
    out, merr := json.marshal(sub, {sort_maps_by_key = true}, context.temp_allocator)
    if merr != nil do return "", false, false
    return string(out), true, true
}

acp_runtime_durable_free_driver_state :: proc(driver: ^ACP_Protocol_Driver, d: ^ACP_Runtime_Durable) {
    if d.driver_state != nil && driver != nil && driver.state_delete != nil do driver.state_delete(d.driver_state)
    d.driver_state = nil
}

acp_runtime_close_child :: proc(r: ^ACP_Runtime) -> bool {
    if r.generation == "" do return true // no owned child before successful SpawnPipe
    socket, ok := acp_runtime_io.ensure_daemon(); if !ok do return false
    frame := pty_host_encode_pipe_request({kind = .List}); defer delete(frame)
    reply, received := acp_runtime_io.request(socket, frame, 2000)
    defer pty_host_reply_delete(reply)
    if !received || reply.kind != .Pipe_List do return false
    for pipe in reply.pipes {
        if pipe.instance != r.instance do continue
        if pipe.generation != r.generation do return false
        return acp_runtime_io.close_child(socket, r.instance)
    }
    return true
}

// ---- provider faults (REQ-DET-4) ---------------------------------------------

// acp_classify_fault classifies one protocol error signal: (1) the driver's
// classify_error hook, (2) the provider descriptor's fault_rules.acp_rules,
// (3) contracts.DEFAULT_ACP_FAULT_RULES. The phase is Runtime during a prompt
// turn and Startup during session setup. The result is sanitized: a static
// reason code (a hook's invalid code becomes the kind's name) and a retry hint
// within [0, PROVIDER_FAULT_MAX_RETRY_MS]. Matching allocates only on
// context.temp_allocator, which the RPC dispatcher frees per iteration.
acp_classify_fault :: proc(r: ^ACP_Runtime, src: ACP_Error_Source, code: int, error_type, message, data_json: string) -> (fault: contracts.Provider_Fault, ok: bool) {
    phase: contracts.Provider_Fault_Phase = .Runtime if r.d.phase == "prompt" else .Startup
    driver := acp_runtime_driver(r)
    if driver != nil && driver.classify_error != nil {
        fault, ok = driver.classify_error(r, src, code, error_type, message, data_json)
        ok = ok && fault.kind != .None
    }
    if !ok {
        fault, ok = contracts.provider_match_acp_fault(r.provider, {code = code, error_type = error_type, message = message, data_json = data_json}, phase)
    }
    if !ok do return {}, false
    fault.phase = phase
    if !contracts.provider_fault_reason_code_valid(fault.reason_code) do fault.reason_code = contracts.provider_fault_kind_name(fault.kind)
    fault.retry_after_ms = clamp(fault.retry_after_ms, 0, contracts.PROVIDER_FAULT_MAX_RETRY_MS)
    fault.reset_known = fault.reset_known && fault.retry_after_ms > 0
    return fault, true
}

// The durable runtime error code for a fault kind. Auth keeps the existing
// waiting_user blocker path; every other kind closes the child so the Hub can
// fail over (Transient/Fatal keep the generic acp_rpc_failed code).
acp_fault_error_code :: proc(kind: contracts.Provider_Fault_Kind) -> string {
    #partial switch kind {
    case .Auth_Required:     return "acp_auth_required"
    case .Quota_Exhausted:   return "acp_quota_exhausted"
    case .Rate_Limited:      return "acp_rate_limited"
    case .Model_Unavailable: return "acp_model_unavailable"
    }
    return "acp_rpc_failed"
}

// acp_runtime_fault_error fails the runtime with a classified fault.
acp_runtime_fault_error :: proc(r: ^ACP_Runtime, fault: contracts.Provider_Fault) {
    acp_runtime_error(r, acp_fault_error_code(fault.kind), auth = fault.kind == .Auth_Required, fault = fault)
}

// acp_runtime_classified_error classifies an error signal and fails the
// runtime with the fault, or with `fallback` (unclassified) when no rule
// matches. Returns whether a fault was found.
acp_runtime_classified_error :: proc(r: ^ACP_Runtime, src: ACP_Error_Source, code: int, message, data_json, fallback: string) -> bool {
    if fault, ok := acp_classify_fault(r, src, code, "", message, data_json); ok {
        acp_runtime_fault_error(r, fault)
        return true
    }
    acp_runtime_error(r, fallback)
    return false
}

// The selected model is not served by the agent (its config options lack it):
// an entry-scoped fault, so failover tries the next model or provider.
ACP_MODEL_UNAVAILABLE_FAULT :: contracts.Provider_Fault{
    kind = .Model_Unavailable, scope = .Entry, phase = .Startup, reason_code = "model_unavailable",
    retry_after_ms = contracts.PROVIDER_FAULT_MODEL_COOLDOWN_MS,
}

acp_runtime_error :: proc(r: ^ACP_Runtime, reason: string, auth := false, fault := contracts.Provider_Fault{}) {
    if r.d.stopped || r.d.error != "" do return
    current := acp_runtime_current(r)
    acp_delivery_runtime_failed(r, reason)
    acp_runtime_replace(&r.d.error, reason)
    acp_fault_record_set(&r.d.fault, fault)
    r.d.auth_required = auth; r.d.ready = false
    // Persist before closing the child or publishing failure. Result callbacks
    // can return without sending another RPC, so no later checkpoint is implied.
    if r.client != nil do acp_rpc_checkpoint(r.client)
    if !current do return
    if acp_runtime_events.prompt_finished != nil && r.d.current_input != "" {
        acp_runtime_events.prompt_finished(r, r.d.current_input, "", reason)
    }
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances {
        if inst.agent_instance_id == r.instance { bridge_runtime_replace_acp_error(&inst, reason, fault); inst.acp_session_ready = false }
    }
    sync.mutex_unlock(&bridge_runtime_mutex)
    if auth {
        bridge_runtime_set_status(r.instance, "blocked", "waiting_user", .waiting_user)
        acp_runtime_auth_blocker(r)
    } else {
        if !acp_runtime_close_child(r) {
            // A failed close is not a death receipt. Preserve launch ownership
            // for a later stop or reconciliation of the still-hosted process.
            bridge_runtime_set_status(r.instance, "blocked", "idle", .acp_close_unconfirmed)
            return
        }
        bridge_runtime_set_pty_process_alive(r.instance, false)
        bridge_runtime_set_status(r.instance, "stopped", "idle", acp_runtime_stop_reason(reason))
        // The child is gone: a dead agent must not keep a launch record (it would
        // hold the auto-update quiet window forever, T16d). A relaunch records anew.
        bridge_runtime_remove_launch(r.instance)
    }
}

// Why a failed ACP runtime stopped. acp_error_child_closed means the child
// exited on its own (acp_adapter_exited); any other error is the Bridge closing
// a live child (acp_runtime_failed). Either way the status frame's error names
// the real cause (acp_error_code, and the classified fault if any).
acp_runtime_stop_reason :: proc(error_code: string) -> Bridge_Runtime_Reason {
    return .acp_error_child_closed if error_code == "acp_adapter_exited" else .acp_runtime_failed
}

acp_runtime_auth_blocker :: proc(r: ^ACP_Runtime) {
    // A profile with a private home signs in there, not in the bridge's own one.
    sign_in := ""
    // The stored record is enough (names and paths only), so no runtime prepare.
    if records, perr := profile_list(); perr == .None {
        for &rec in records do if rec.profile_id == r.profile && rec.provider == r.provider {
            if env := profile_sign_in_env(&rec); env != "" do sign_in = strings.concatenate({" Sign this profile in with ", env, " set."}, context.temp_allocator)
        }
    }
    context.allocator = runtime.heap_allocator()
    hash := bridge_local_hash_token(r.epoch); defer delete(hash)
    id := strings.concatenate({"acpauth_", strings.trim_prefix(hash, "sha1:")})
    sync.mutex_lock(&bridge_permission_mutex)
    defer sync.mutex_unlock(&bridge_permission_mutex)
    for p in bridge_permission_pending { if p.agent_instance_id == r.instance && p.request_id == id { delete(id); return } }
    append(&bridge_permission_pending, Bridge_Permission_Pending{
        request_id = id, agent_instance_id = strings.clone(r.instance), provider = strings.clone(r.provider),
        kind = "startup", summary = strings.concatenate({"ACP authentication required for profile ", r.profile, ". ", bridge_provider_traits(r.provider).auth_guidance, sign_in}),
        input = `{"reason":"acp_auth_required","actions":[]}`, created_unix_ms = bridge_runtime_now_ms(), generation = 1,
    })
    bridge_blockers_touch_locked(r.instance)
}

acp_runtime_fault :: proc(data: rawptr, reason: string) {
    defer delete(reason)
    r := cast(^ACP_Runtime)data
    if r.quiescing do return
    if (reason == "acp_pipe_lost" || reason == "acp_pipe_gap") && !r.d.stopped && !r.quiescing && r.d.error == "" {
        acp_runtime_schedule_recovery(r, reason == "acp_pipe_gap")
        return
    }
    acp_runtime_error(r, reason)
    acp_rpc_checkpoint(r.client)
}

acp_runtime_notification :: proc(data: rawptr, method, params: string) {
    defer { delete(method); delete(params) }
    r := cast(^ACP_Runtime)data
    if !acp_runtime_current(r) || r.d.error != "" do return
    driver := acp_runtime_driver(r)
    acp_runtime_usage(r, driver, method, params)
    driver.notification(r, method, params)
}

// Every driver's usage report reaches the extension token accumulator (one
// usage path for PTY and ACP runtimes). Replayed history is not current usage.
acp_runtime_usage :: proc(r: ^ACP_Runtime, driver: ^ACP_Protocol_Driver, method, params: string) {
    if driver.usage == nil || r.d.replay_only || r.session == "" do return
    samples := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
    driver.usage(r, method, params, &samples)
    acp_runtime_usage_emit(r, samples[:])
}

// acp_runtime_usage_emit routes a driver's Usage_Samples (borrowed): a
// sample's context (has_context, never a sidechain's) goes to the token
// snapshot and the context policy as before (bridge_ext_usage_observe), and
// every non-Occupancy sample, or one carrying a reported cost, goes to the
// instance's usage ledger (bridge_ext_usage_samples_observe), which counts
// consumption and cost. Like context, consumption counts only for a runtime
// whose usage comes from its protocol.
acp_runtime_usage_emit :: proc(r: ^ACP_Runtime, samples: []contracts.Usage_Sample) {
    if len(samples) == 0 || r.d.replay_only || r.session == "" do return
    now := bridge_runtime_now_ms()
    source := acp_runtime_driver(r).usage_source
    consumption := make([dynamic]contracts.Usage_Sample, context.temp_allocator)
    for s in samples {
        if s.kind != .Occupancy || s.cost_kind != .None do append(&consumption, s)
        if !s.has_context || s.sidechain do continue
        usage := contracts.Ext_Usage{context_tokens = s.context_tokens, source = source}
        if s.context_window > 0 do usage.context_window, usage.has_context_window = s.context_window, true
        // A running total's output is the thread's cumulative output, which
        // old hubs still read as output_tokens_total.
        if s.kind == .Cumulative do usage.output_tokens_total, usage.has_output_tokens_total = s.channels.output, true
        ev := contracts.Ext_Event{kind = .Notification, provider = r.provider, session_id = r.session, has_usage = true, usage = usage}
        bridge_ext_usage_observe(r.instance, ev, now)
    }
    if len(consumption) == 0 || !bridge_runtime_context_accepts(r.instance, .Protocol) do return
    if r.usage_resume_pending {
        r.usage_resume_pending = false
        bridge_ext_usage_mark_resume(r.instance, r.session)
    }
    bridge_ext_usage_samples_observe(r.instance, r.provider, consumption[:], now)
}

// acp_runtime_usage_resume notes, before a thread/resume or session/load,
// that this session's usage stream is resumed. acp_runtime_usage_emit marks
// it in the ledger with the session's first consumption sample, which then
// only sets the baseline, so history the agent already reported is not
// counted twice. A stream the ledger already follows (an in-process
// reconnect, or a ledger reloaded after a bridge restart) is unaffected.
// Marking is deferred so a resume alone never creates a ledger: a runtime
// without consumption keeps omitting it.
acp_runtime_usage_resume :: proc(r: ^ACP_Runtime) {
    r.usage_resume_pending = r.session != ""
}

acp_runtime_inbound :: proc(data: rawptr, id, method, params: string) -> bool {
    defer { delete(id); delete(method); delete(params) }
    r := cast(^ACP_Runtime)data
    return acp_runtime_driver(r).inbound(r, id, method, params)
}

acp_runtime_request :: proc(r: ^ACP_Runtime, method, params: string) -> bool {
    if !acp_runtime_current(r) || r.d.error != "" do return false
    id, sent := acp_rpc_request(r.client, method, params, 0, {acp_runtime_result, r})
    delete(string(id), runtime.heap_allocator())
    if sent && (method == "session/prompt" || method == "turn/start") {
        for notice_id in r.hint_dispatch_pending do bridge_hint_notice_resolved(r.instance,notice_id,true)
        r.hint_dispatch_pending = nil
    }
    if !sent do acp_runtime_error(r, "acp_pipe_write_failed")
    return sent
}

acp_runtime_restore_completion :: proc(data: rawptr, role: ACP_RPC_Role, id: ACP_RPC_ID) -> ACP_RPC_Completion {
    delete(string(id))
    if role == .Steering do return {acp_inbox_steering_result, data}
    return {acp_runtime_result, data}
}

acp_runtime_work :: proc(data: rawptr, c: ^ACP_RPC_Client, argument: string) -> bool {
    r := cast(^ACP_Runtime)data
    if strings.has_prefix(argument,"chat_") do return acp_chat_work(r,argument)
    if argument == "can_steer" {
        // Steering capability of the current turn (CONTRACT-15): the session
        // must support it and the driver must not rule it out.
        if !acp_runtime_current(r) || !r.d.ready || r.d.error != "" || !r.d.steering_supported do return false
        driver := acp_runtime_driver(r)
        return driver.can_steer == nil || driver.can_steer(r) != .Never
    }
    if strings.has_prefix(argument, "send_now_batch:") {
        if !acp_runtime_current(r) || !r.d.ready || r.d.error != "" || r.d.exit_pending do return false
        req: ACP_Send_Now_Request
        if json.unmarshal_string(argument[len("send_now_batch:"):], &req, allocator = context.temp_allocator) != nil do return false
        return acp_send_now_apply(r, req)
    }
    if strings.has_prefix(argument, "inputs_read:") {
        if !acp_runtime_current(r) || r.d.error != "" do return false
        ids: []string
        if json.unmarshal_string(argument[len("inputs_read:"):], &ids, allocator = context.temp_allocator) != nil || len(ids) > 100 do return false
        if acp_delivery_inputs_read(r, ids) && !acp_rpc_checkpoint(r.client) { acp_runtime_error(r, "acp_state_write_failed"); return false }
        return true
    }
    switch argument {
    case "begin":
        r.inbox_started = true
        c.state.next_rpc_id = max(c.state.next_rpc_id, r.next_rpc_id)
        c.state.next_delivery_id = max(c.state.next_delivery_id, r.next_delivery_id)
        acp_runtime_replace(&c.state.tool_map_json, r.saved_tools)
        acp_runtime_replace(&c.state.chat_outbox_json, r.saved_outbox)
        return acp_runtime_driver(r).begin(r)
    case "resume":
        if !acp_runtime_current(r) || r.d.error != "" do return false
        r.inbox_started = true
        if r.d.ready && len(c.state.pending_outbound) == 0 {
            if !r.d.starter_sent { acp_runtime_ready(r) } else { acp_runtime_drain(r) }
        }
        return true
    case "inbox_tick":
        acp_runtime_drain(r)
        return true
    case "exit":
        // Through the daemon seam (acp_runtime_io), as reconcile and recovery list pipes.
        socket, ok := acp_runtime_io.ensure_daemon(); if !ok do return false
        frame := pty_host_encode_pipe_request({kind = .List}); defer delete(frame)
        reply, got := acp_runtime_io.request(socket, frame, 2000); defer pty_host_reply_delete(reply)
        if !got || reply.kind != .Pipe_List do return false
        for pipe in reply.pipes {
            if pipe.instance == r.instance && (pipe.generation != r.generation || pipe.alive) do return true
        }
        r.d.exit_pending = true
        return acp_pipe_io_child_exited(cast(^ACP_Pipe_IO)c.io.data)
    case "stop":
        if r.d.current_input!="" && acp_runtime_events.prompt_finished!=nil do acp_runtime_events.prompt_finished(r,r.d.current_input,`{"stopReason":"cancelled"}`,"")
        if acp_send_now_active(r) { acp_send_now_set_state(r, "failed"); acp_delivery_report(r, nil, "failed", "agent_stopped") }
        r.d.stopped = true
        acp_runtime_driver(r).permissions_cancel(r)
        // Cancel is a notification and the original prompt owns the response.
        acp_runtime_driver(r).cancel(r)
        return acp_rpc_checkpoint(c)
    case "compact":
        // Never mid-turn: only an idle, ready session with nothing exiting.
        if !acp_runtime_current(r) || !r.d.ready || r.d.error != "" || r.d.exit_pending || r.d.stopped || r.d.phase != "ready" || acp_send_now_active(r) do return false
        driver := acp_runtime_driver(r)
        if driver.compact == nil || !driver.compact(r) do return false
        return acp_rpc_checkpoint(c)
    case "interrupt":
        if acp_send_now_active(r) && !r.d.cancelling do acp_send_now_set_state(r, "cancelling")
        if !acp_runtime_current(r) || !r.d.ready || r.d.error != "" do return false
        r.d.cancelling = true
        acp_runtime_driver(r).permissions_cancel(r)
        return acp_runtime_driver(r).cancel(r)
    }
    return acp_inbox_accept(r, c, argument)
}

// A finished turn is the runtime's trusted idle: report it, and feed the
// instance's context policy with the runtime's own signal source.
acp_runtime_turn_idle :: proc(r: ^ACP_Runtime) {
    bridge_runtime_note_agent_activity(r.instance, "idle", "acp")
    bridge_context_observe(r.instance, .Protocol, true, bridge_runtime_now_ms())
}

acp_runtime_command :: proc(instance, argument: string) -> bool {
    sync.mutex_lock(&acp_runtime_mu); defer sync.mutex_unlock(&acp_runtime_mu)
    r := acp_runtimes[instance]; if r == nil do return false
    cmd := ACP_RPC_Command{kind = .Runtime, a = argument, runtime_work = acp_runtime_work, runtime_data = r}
    acp_rpc_call(r.client, &cmd); return cmd.ok
}

// The ACP dispatcher serializes this check with output, completion and
// prompts. Checking a cached turn in Hub or before enqueuing this work
// would allow a later prompt to slip between the check and native cancel.
ACP_Expected_Interrupt :: struct { r: ^ACP_Runtime, launch_epoch: string, matched: bool }

acp_runtime_interrupt_expected :: proc(instance, launch_epoch, turn_id: string) -> (matched, cancelled: bool) {
    if launch_epoch == "" || turn_id == "" do return false, false
    sync.mutex_lock(&acp_runtime_mu); defer sync.mutex_unlock(&acp_runtime_mu)
    r := acp_runtimes[instance]
    if r == nil do return false, false
    request := ACP_Expected_Interrupt{r = r, launch_epoch = launch_epoch}
    cmd := ACP_RPC_Command{kind = .Runtime, a = turn_id, runtime_data = &request,
        runtime_work = proc(data: rawptr, c: ^ACP_RPC_Client, expected: string) -> bool {
            req := (^ACP_Expected_Interrupt)(data)
            r := req.r
            if r.epoch != req.launch_epoch || r.chat == nil || r.chat.d.turn_id != expected ||
                r.chat.d.status != "pending" || !acp_runtime_current(r) { return false }
            req.matched = true
            return acp_runtime_work(r, c, "interrupt")
        }}
    acp_rpc_call(r.client, &cmd)
    return request.matched, cmd.ok
}

acp_runtime_deliver :: proc(instance, text: string, input_id := "", lane: Bridge_Inbox_Lane = .Steer, key := "", kind := "", task := "", expected_state := "") -> bool {
    // Hub command/message identities survive retries. Local raw user input uses
    // a distinct prefix so legacy notice migration preserves its priority.
    id := input_id
    if id == "" do id = fmt.tprintf("%s_%d", "input" if lane == .Steer else "notice", time.tick_now()._nsec)
    raw, _ := json.marshal(Bridge_Inbox_Input{id = id, text = text, lane = lane, key = key, kind = kind, task = task, expected_state = expected_state}); defer delete(raw)
    return acp_runtime_command(instance, string(raw))
}

acp_runtime_destroy :: proc(r: ^ACP_Runtime) {
    context.allocator = runtime.heap_allocator()
    r.quiescing = true
    acp_chat_stop(r)
    acp_permissions_stop(r)
    // close rejects pending calls; they must not mutate the owner
    acp_rpc_close(r.client)
    acp_chat_destroy(r)
    acp_tools_destroy(r)
    acp_provider_binding_delete(&r.binding)
    delete(r.instance); delete(r.epoch); delete(r.generation); delete(r.run_dir); delete(r.state_path)
    delete(r.provider); delete(r.profile); delete(r.etag); delete(r.model); delete(r.mode); delete(r.session)
    delete(r.saved_tools); delete(r.saved_outbox); delete(r.usage_model)
    delete(r.rec.token_hash); delete(r.rec.agent_instance_id); delete(r.rec.instance_token)
    delete(r.d.phase); delete(r.d.config_json); delete(r.d.model_value); delete(r.d.plan_json); delete(r.d.starter); delete(r.d.current_input); delete(r.d.error)
    acp_fault_record_delete(&r.d.fault)
    acp_turn_outcome_destroy(&r.turn_outcome)
    bridge_inbox_input_delete(r.d.steering_input)
    for id in r.d.dispatched do delete(id); delete(r.d.dispatched)
    delete(r.hint_hold_id)
    for id in r.steering_hints do delete(id); delete(r.steering_hints)
    acp_runtime_durable_free_driver_state(acp_runtime_driver(r), &r.d)
    bridge_inbox_release(r.inbox)
    free(r)
}

acp_runtime_detach :: proc(instance: string) {
    context.allocator = runtime.heap_allocator()
    sync.mutex_lock(&acp_runtime_mu); defer sync.mutex_unlock(&acp_runtime_mu)
    r := acp_runtimes[instance]; if r == nil do return
    delete_key(&acp_runtimes, r.instance)
    acp_runtime_destroy(r)
}

acp_runtime_new :: proc(instance, epoch, run_dir, provider, profile, etag, model, mode: string, rec: Bridge_Local_Agent_Token_Record) -> ^ACP_Runtime {
    context.allocator = runtime.heap_allocator()
    r := new(ACP_Runtime)
    r.descriptor, _ = contracts.acp_provider_descriptor(provider)
    r.driver = acp_protocol_driver(r.descriptor.protocol)
    r.binding = acp_provider_binding_copy(acp_provider_binding(r.descriptor, profile, "", bridge_bootstrap_agents_md_name(provider)))
    r.notice_interval_ms = acp_inbox_interval()
    r.instance = strings.clone(instance); r.epoch = strings.clone(epoch); r.run_dir = strings.clone(run_dir)
    r.provider = strings.clone(provider); r.profile = strings.clone(profile); r.etag = strings.clone(etag)
    r.model = strings.clone(model); r.mode = strings.clone(mode); r.rec = bridge_startup_clone_rec(rec)
    base := bridge_shell_data_dir(); defer delete(base)
    r.state_path, _ = acp_state_path(base, instance, epoch)
    r.inbox = bridge_inbox_claim(instance, acp_agent_runtime.transport)
    if r.inbox == nil {
        // An unreadable inbox file is kept untouched; launch and restore refuse.
        r.inbox = new(Bridge_Inbox)
        r.inbox_unreadable = true
    }
    return r
}

acp_runtime_connect :: proc(r: ^ACP_Runtime, socket: string, after_seq: u64, checkpoint: string = "") -> bool {
    if acp_runtime_driver(r) == nil do return false
    if !acp_tools_prepare(r,r.saved_tools) { acp_runtime_error(r,"acp_protocol_error");return false }
    if !acp_chat_prepare(r) do return false
    io, ok := acp_pipe_io_open(socket, r.instance, r.generation, r.epoch, r.state_path, after_seq)
    if !ok do return false
    r.client, ok = acp_rpc_open(io, {data = r, checkpoint = acp_runtime_checkpoint, committed = acp_runtime_committed, notification = acp_runtime_notification,
        inbound_request = acp_runtime_inbound, inbound_timeout = acp_runtime_inbound_timeout, fault = acp_runtime_fault, restore_completion = acp_runtime_restore_completion, can_process = acp_chat_can_process, tick = acp_inbox_tick}, acp_runtime_driver(r).rpc)
    if !ok { io.close(io.data); io.destroy(io.data); return false }
    if checkpoint != "" {
        if !acp_rpc_restore(r.client, checkpoint) do return false
        acp_chat_run(r)
        return true
    }
    cmd := ACP_RPC_Command{kind = .Runtime, a = "begin", runtime_work = acp_runtime_work, runtime_data = r}
    acp_rpc_call(r.client, &cmd)
    if cmd.ok do acp_chat_run(r)
    return cmd.ok
}

// Both install probes and managed launches use the provider profile's resolved
// provider executable. An adapter's bundled SDK binary cannot run on every host.
acp_profile_child_env :: proc(pp: ^Provider_Profile) -> ([]string, bool) {
    context.allocator = context.temp_allocator
    env, ok := profile_child_env(pp); if !ok do return nil, false
    d, known := contracts.acp_provider_descriptor(pp.provider)
    if !known do return nil, false
    resolved, found := bridge_provider_resolve_binary(bridge_provider_descriptor(d.provider), pp, env)
    if !found do return nil, false
    defer delete(resolved)
    return acp_descriptor_child_env(env, d, resolved), true
}

// The one ACP child environment: a profile child env plus the descriptor's
// fixed pairs and, for an adapter, the resolved provider CLI under
// executable_env. Managed launches, install probes and ACP model discovery all
// build it here (temp-allocated).
acp_descriptor_child_env :: proc(env: []string, d: contracts.ACP_Provider_Descriptor, binary: string) -> []string {
    plan := Profile_Env_Plan{set = make([dynamic][2]string, context.temp_allocator)}
    for pair in d.env do append(&plan.set, pair)
    if d.executable_env != "" && binary != "" do append(&plan.set, [2]string{d.executable_env, binary})
    return profile_apply_env_plan(env, plan)
}

acp_runtime_build_spawn :: proc(r: ^ACP_Runtime, endpoint, token: string, pp: ^Provider_Profile) -> (Pty_Host_Spawn_Request, bool) {
    context.allocator = context.temp_allocator
    inherited, ok := acp_profile_child_env(pp); if !ok do return {}, false
    // The inherited environment is sent whole, so drop this bridge's own secrets
    // and [bridge].agent_env_deny before the launch's own variables are added.
    env := bridge_agent_env_strip(inherited, bridge_config.agent_env_deny, profile_env_plan(pp).set[:])
    // Use the same authoritative profile and desktop context as the TUI path.
    bootstrap := bridge_prespawn_env(r.run_dir, endpoint, token, r.instance)
    defer { for e in bootstrap do delete(e); delete(bootstrap) }
    plan := Profile_Env_Plan{}
    for entry in bootstrap {
        eq := strings.index_byte(entry, '=')
        append(&plan.set, [2]string{entry[:eq], entry[eq+1:]})
    }
    append(&plan.set, [2]string{"HEIMDALL_STARTUP_KEY", r.rec.token_hash}, [2]string{"HEIMDALL_RUNTIME_TRANSPORT", "acp"})
    // C3.3 remote mode: the owner's sealed Claude credential, refetched for THIS launch
    // (If-None-Match) and set in this agent's env only. No-op on a local bridge.
    // The other Claude credential variable is unset here and removed from what
    // ham-pty-host inherits, so the hub's credential is the one the agent uses.
    cred_other := ""
    if cred, has_cred := bridge_remote_provider_credential_pair(pp.provider); has_cred {
        append(&plan.set, cred)
        cred_other = remote_claude_other_env(cred[0])
        append(&plan.unset, cred_other)
    }
    full := profile_apply_env_plan(env, plan)
    pairs := bridge_pty_host_env_pairs(full)
    // ham-pty-host also starts from its own inherited environment.
    if removals := bridge_agent_env_removals(bridge_agent_env_inherited(), pairs, bridge_remote_credential_deny(bridge_config.agent_env_deny, cred_other)); removals != nil {
        all := make([dynamic][2]string, 0, len(pairs) + len(removals))
        append(&all, ..pairs); append(&all, ..removals)
        pairs = all[:]
    }
    root := acp_adapter_root(pp.provider)
    meta, _ := json.marshal(struct{effective_transport, launch_epoch, state_path: string}{"acp", r.epoch, r.state_path})
    d, known := contracts.acp_provider_descriptor(pp.provider)
    if !known do return {}, false
    resolved := ""
    if d.launch == .System {
        resolved, _ = bridge_provider_resolve_binary(bridge_provider_descriptor(d.provider), pp, full)
    }
    argv, built := acp_provider_launch_argv(d, root, resolved)
    if !built do return {}, false
    return {mode = .Pipe, instance = r.instance, argv = argv, env = pairs, cwd = r.run_dir, has_cwd = true,
        meta_json = string(meta), has_meta = true}, true
}

// acp_runtime_inbox_relaunch: the inbox outlives launches. A Send now batch
// of the replaced launch is over: its members go back to ordinary queued
// inputs.
acp_runtime_inbox_relaunch :: proc(r: ^ACP_Runtime) {
    if !acp_send_now_active(r) do return
    bridge_inbox_send_now_set_state(r.inbox, "failed")
    for &input in r.inbox.queue do if input.kind == BRIDGE_INBOX_SEND_NOW_KIND do acp_runtime_replace(&input.kind, "")
}

acp_runtime_launch :: proc(command, instance, epoch, etag, run_dir, endpoint, provider, model, token, permission_mode, profile: string) -> (bool, string, Bridge_Error) {
    context.allocator = runtime.heap_allocator()
    if !acp_state_component_ok(epoch) do return false, "invalid_launch_epoch", bridge_error(.agent_launch_failed, .unsupported)
    catalog, supported := acp_adapter_recipe(provider)
    current := bridge_provider_catalog_current_etag(); defer delete(current)
    if !supported || current != etag do return false, "provider_catalog_stale", bridge_error(.agent_launch_failed, .unsupported)
    d, _ := contracts.acp_provider_descriptor(provider)
    mode, mode_ok := contracts.acp_descriptor_permission_mode(d, permission_mode)
    pp, perr := profile_lookup(provider, profile)
    if !mode_ok || perr != .None || (model != "" && !profile_has_model(&pp, provider, model)) do return false, "invalid_acp_configuration", bridge_error(.agent_launch_failed, .unsupported)
    status := acp_adapter_status(provider, pp.profile_id)
    if !status.installed || status.state == "installing" || status.state == "missing_node" do return false, "acp_adapter_unavailable", bridge_error(.agent_launch_failed, .unsupported)
    binding, bound := acp_provider_profile_binding(&pp)
    if !bound || !acp_adapter_ensure_profile(&pp, binding) do return false, "acp_adapter_unavailable", bridge_error(.agent_launch_failed, .unsupported)
    rec, valid := bridge_agent_token_verify(token)
    if !valid do return false, "invalid_agent_token", bridge_error(.agent_launch_failed, .denied)
    socket, daemon := bridge_pty_host_ensure_daemon()
    if !daemon || !pty_host_supports_pipes(socket) do return false, "unsupported_runtime_transport", bridge_error(.agent_launch_failed, .unsupported)
    acp_runtime_detach(instance)
    r := acp_runtime_new(instance, epoch, run_dir, provider, pp.profile_id, etag, model, mode, rec)
    acp_provider_binding_delete(&r.binding); r.binding = acp_provider_binding_copy(binding)
    r.d.phase = strings.clone("initialize"); r.d.starter = strings.clone(catalog.starter_prompt)
    if r.state_path == "" || r.inbox_unreadable { acp_runtime_destroy(r); return false, "acp_state_write_failed", bridge_error(.agent_launch_failed) }
    acp_runtime_inbox_relaunch(r)
    initial := ACP_State{schema_version = 1, instance = strings.clone(instance), launch_epoch = strings.clone(epoch), effective_transport = strings.clone("acp"), next_rpc_id = 1, next_delivery_id = 1}
    acp_runtime_checkpoint(r, &initial)
    written := acp_state_write(r.state_path, &initial); acp_state_delete(&initial)
    if !written { acp_runtime_destroy(r); return false, "acp_state_write_failed", bridge_error(.agent_launch_failed) }
    req, built := acp_runtime_build_spawn(r, endpoint, token, &pp)
    if !built { acp_runtime_destroy(r); return false, "provider_missing", bridge_error(.provider_missing) }
    // This is a genuine new launch; common launch identity handling has already
    // refused unrelated live children before bootstrap/token replacement.
    bridge_startup_begin(token)
    bridge_startup_set_expectation(instance, token, false)
    bridge_startup_arm(instance, token, bridge_runtime_now_ms())
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance { inst.runtime_transport = "acp"; inst.acp_session_ready = false; bridge_runtime_replace_acp_error(&inst, "") }
    sync.mutex_unlock(&bridge_runtime_mutex)
    reply, spawned := acp_hosted_spawn_pipe(socket, req)
    defer pty_host_reply_delete(reply)
    if !spawned || reply.kind != .Spawned || reply.generation == "" { acp_runtime_destroy(r); return false, "acp_spawn_failed", bridge_error(.agent_launch_failed, .spawn) }
    r.generation = strings.clone(reply.generation)
    bridge_runtime_set_pty_process_alive(instance, true)
    bridge_startup_spawned(instance, token, reply.pid)
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == instance do inst.runtime_transport = "acp"
    sync.mutex_unlock(&bridge_runtime_mutex)
    bridge_runtime_record_launch({agent_instance_id = strings.clone(instance), command_id = strings.clone(command), run_dir = strings.clone(run_dir),
        effective_transport = "acp", launch_epoch = strings.clone(epoch), pipe_generation = strings.clone(r.generation), adapter_version = r.descriptor.pkg.version,
        launched_at_ns = time.tick_now()._nsec})
    sync.mutex_lock(&acp_runtime_mu)
    if acp_runtimes == nil do acp_runtimes = make(map[string]^ACP_Runtime)
    acp_runtimes[r.instance] = r
    connected := acp_runtime_connect(r, socket, 0)
    sync.mutex_unlock(&acp_runtime_mu)
    if !connected { acp_runtime_close_child(r); acp_runtime_detach(instance); return false, "acp_pipe_lost", bridge_error(.agent_launch_failed) }
    bridge_pty_host_events_ensure()
    bridge_task_wake_note_launched(instance)
    return true, "", {}
}

// Shared by every driver once its session accepts input: persist, publish
// readiness, then send the one-time starter prompt or drain queued input.
acp_runtime_session_ready :: proc(r: ^ACP_Runtime, starter_links_bootstrap: bool) {
    r.d.ready = true
    acp_events_ready(r)
    acp_runtime_replace(&r.d.phase, "ready")
    if !acp_rpc_checkpoint(r.client) { acp_runtime_error(r, "acp_state_write_failed"); return }
    if !acp_runtime_current(r) do return
    sync.mutex_lock(&bridge_runtime_mutex)
    for &inst in bridge_runtime_instances do if inst.agent_instance_id == r.instance do inst.acp_session_ready = true
    sync.mutex_unlock(&bridge_runtime_mutex)
    bridge_startup_accept(r.rec, bridge_runtime_now_ms())
    bridge_runtime_mark_start_success(r.instance)
    if !r.d.starter_sent {
        r.d.starter_sent = true
        acp_runtime_prompt(r, {id = "starter", text = agent_runtime.render_acp_starter_prompt(r.d.starter, starter_links_bootstrap)}, bootstrap = true)
    } else {
        acp_runtime_drain(r)
    }
}

// Result/steering callbacks transfer their heap-owned result to the driver.
acp_runtime_result :: proc(data: rawptr, result: ACP_RPC_Result) {
    acp_runtime_driver(cast(^ACP_Runtime)data).result(data, result)
}
acp_runtime_prompt :: proc(r: ^ACP_Runtime, input: Bridge_Inbox_Input, bootstrap := false) {
    acp_runtime_driver(r).prompt(r, input, bootstrap)
}
acp_runtime_ready :: proc(r: ^ACP_Runtime) {
    acp_runtime_driver(r).ready(r)
}
acp_runtime_inbound_timeout :: proc(data: rawptr, id: string) {
    acp_runtime_driver(cast(^ACP_Runtime)data).inbound_timeout(data, id)
}
