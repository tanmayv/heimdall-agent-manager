#+build !windows
package main

import contracts "odin_test:contracts"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"

// REQ-DET-3 Bridge side: the fault rules a PTY launch sends to ham-pty-host,
// the fault-carrying frames it decodes (byte layout of dproto.rs put_fault),
// and the structured, text-free Wire_Error on agent_instance_status.

pty_fault_test_put_fault :: proc(p: ^[dynamic]byte, kind, scope, phase, reason: string, retry: u64) {
	pty_host_put_str(p, kind)
	pty_host_put_str(p, scope)
	pty_host_put_str(p, phase)
	pty_host_put_str(p, reason)
	pty_host_put_u64(p, retry)
}

// ---- decode ------------------------------------------------------------------

@(test)
test_pty_fault_decode_startup_blocked_with_and_without_fault :: proc(t: ^testing.T) {
	p := make([dynamic]byte); defer delete(p)
	append(&p, PTY_HOST_T_STARTUP_BLOCKED)
	pty_host_put_str(&p, "inst_f")
	pty_host_put_str(&p, "claude_auth_required")
	pty_host_put_str(&p, "Provider login required")
	legacy_len := len(p)
	append(&p, 1)
	pty_fault_test_put_fault(&p, "auth_required", "profile", "startup", "claude_auth_required", 0)

	r, ok := pty_host_decode_reply(p[:])
	defer pty_host_reply_delete(r)
	testing.expect(t, ok)
	testing.expect_value(t, r.kind, Pty_Host_Reply_Kind.Startup_Blocked)
	testing.expect(t, r.has_fault, "trailing fault block decodes")
	testing.expect_value(t, r.fault.kind, contracts.Provider_Fault_Kind.Auth_Required)
	testing.expect_value(t, r.fault.scope, contracts.Provider_Fault_Scope.Profile)
	testing.expect_value(t, r.fault.phase, contracts.Provider_Fault_Phase.Startup)
	testing.expect_value(t, r.fault.reason_code, "claude_auth_required")

	// An older daemon sends no block: same event, no fault.
	old, old_ok := pty_host_decode_reply(p[:legacy_len])
	defer pty_host_reply_delete(old)
	testing.expect(t, old_ok)
	testing.expect(t, !old.has_fault)
	testing.expect_value(t, old.reason_code, "claude_auth_required")
}

@(test)
test_pty_fault_decode_rejects_unsafe_fault_but_keeps_event :: proc(t: ^testing.T) {
	// A reason code that is not a [a-z0-9_] token could smuggle text: the
	// fault is dropped, the blocked event itself still applies.
	p := make([dynamic]byte); defer delete(p)
	append(&p, PTY_HOST_T_STARTUP_BLOCKED)
	pty_host_put_str(&p, "inst_f")
	pty_host_put_str(&p, "blocked_0x")
	pty_host_put_str(&p, "diag")
	append(&p, 1)
	pty_fault_test_put_fault(&p, "quota_exhausted", "profile", "startup", "You've hit your limit", 0)
	r, ok := pty_host_decode_reply(p[:])
	defer pty_host_reply_delete(r)
	testing.expect(t, ok)
	testing.expect(t, !r.has_fault, "unsafe reason code must drop the fault")
	testing.expect_value(t, r.fault.reason_code, "")
}

@(test)
test_pty_fault_decode_fault_detected :: proc(t: ^testing.T) {
	testing.expect(t, pty_host_reply_is_async(.Fault_Detected), "FaultDetected is an async event")
	{
		p := make([dynamic]byte); defer delete(p)
		append(&p, PTY_HOST_T_FAULT_DETECTED)
		pty_host_put_str(&p, "inst_rt")
		pty_fault_test_put_fault(&p, "quota_exhausted", "profile", "runtime", "claude_usage_limit", 900_000)
		append(&p, 0)
		r, ok := pty_host_decode_reply(p[:])
		defer pty_host_reply_delete(r)
		testing.expect(t, ok)
		testing.expect_value(t, r.kind, Pty_Host_Reply_Kind.Fault_Detected)
		testing.expect_value(t, r.instance, "inst_rt")
		testing.expect(t, r.has_fault && !r.has_code, "runtime fault has no exit code")
		testing.expect_value(t, r.fault.phase, contracts.Provider_Fault_Phase.Runtime)
		testing.expect_value(t, r.fault.retry_after_ms, i64(900_000))
	}
	{
		p := make([dynamic]byte); defer delete(p)
		append(&p, PTY_HOST_T_FAULT_DETECTED)
		pty_host_put_str(&p, "inst_ex")
		pty_fault_test_put_fault(&p, "auth_required", "galaxy", "startup", "auth_required", 0)
		append(&p, 1)
		pty_host_put_i32(&p, 3)
		r, ok := pty_host_decode_reply(p[:])
		defer pty_host_reply_delete(r)
		testing.expect(t, ok)
		testing.expect(t, r.has_code)
		testing.expect_value(t, r.code, i32(3))
		testing.expect_value(t, r.fault.scope, contracts.Provider_Fault_Scope.Entry) // unknown scope narrows
	}
	{
		p := make([dynamic]byte); defer delete(p)
		append(&p, PTY_HOST_T_FAULT_DETECTED)
		pty_host_put_str(&p, "inst_bad")
		pty_fault_test_put_fault(&p, "not_a_kind", "profile", "runtime", "x", 0)
		append(&p, 0)
		r, ok := pty_host_decode_reply(p[:])
		defer pty_host_reply_delete(r)
		testing.expect(t, !ok, "unknown fault kind rejects the frame")
	}
}

// ---- spawn rules ---------------------------------------------------------------

@(test)
test_pty_fault_detect_blob_carries_provider_then_default_rules :: proc(t: ^testing.T) {
	blob := bridge_runtime_startup_detection_arg({enabled = true, startup_probe_seconds = 15, blocked_patterns = {"Select login method:"}}, "claude")
	defer delete(blob)
	root, err := json.parse_string(blob, parse_integers = true)
	defer json.destroy_value(root)
	testing.expect_value(t, err, json.Error.None)
	obj := root.(json.Object)
	testing.expect_value(t, obj["enabled"].(json.Boolean), true)
	testing.expect_value(t, len(obj["blocked_patterns"].(json.Array)), 1)

	rules := obj["fault_rules"].(json.Array)
	claude, known := contracts.provider_descriptor("claude")
	testing.expect(t, known)
	own := len(claude.fault_rules.pty_rules)
	testing.expect_value(t, len(rules), own + len(contracts.DEFAULT_PTY_FAULT_RULES))
	first := rules[0].(json.Object)
	testing.expect_value(t, first["reason_code"].(json.String), "claude_auth_required")
	testing.expect_value(t, first["phase"].(json.String), "both")
	testing.expect_value(t, first["scope"].(json.String), "profile")
	quota := rules[1].(json.Object)
	testing.expect_value(t, quota["kind"].(json.String), "quota_exhausted")
	testing.expect_value(t, quota["default_cooldown_ms"].(json.Integer), i64(contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS))
	generic := rules[own].(json.Object)
	testing.expect_value(t, generic["reason_code"].(json.String), "auth_required")
	testing.expect_value(t, generic["phase"].(json.String), "startup")

	// An unknown provider still gets the generic defaults.
	bare := bridge_runtime_startup_detection_arg({}, "no_such_provider")
	defer delete(bare)
	broot, berr := json.parse_string(bare)
	defer json.destroy_value(broot)
	testing.expect_value(t, berr, json.Error.None)
	testing.expect_value(t, len(broot.(json.Object)["fault_rules"].(json.Array)), len(contracts.DEFAULT_PTY_FAULT_RULES))
}

// ---- status error --------------------------------------------------------------

pty_fault_test_seed :: proc(id, status: string, pid: i32 = 0) {
	bridge_runtime_set_status(id, status, "idle")
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	for &inst in bridge_runtime_instances do if inst.agent_instance_id == id {
		bridge_runtime_clear_provider_fault_locked(&inst)
		inst.startup.rec.run_count = 1
		inst.startup.pty_pid = pid
	}
}

pty_fault_test_frame_error :: proc(t: ^testing.T, id: string) -> (frame: string, werr: contracts.Wire_Error, found: bool) {
	frame = bridge_instance_status_json(id)
	werr, found = contracts.wire_error_parse(frame, context.temp_allocator)
	return
}

@(test)
test_pty_fault_startup_blocked_reports_structured_error :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	id := "inst_det3_startup"
	pty_fault_test_seed(id, "starting")
	fault := contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile, phase = .Startup, reason_code = "claude_auth_required"}
	bridge_pty_host_apply_startup_blocked(id, "claude_auth_required", "Provider login required", fault)

	frame, werr, found := pty_fault_test_frame_error(t, id)
	defer delete(frame)
	testing.expect(t, strings.contains(frame, `"runtime_status":"blocked"`), frame)
	testing.expect(t, found, "blocked status carries the fault error")
	testing.expect_value(t, werr.code, contracts.Error_Code.Provider_Unavailable)
	testing.expect_value(t, werr.fault_kind, contracts.Provider_Fault_Kind.Auth_Required)
	testing.expect_value(t, werr.fault_scope, contracts.Provider_Fault_Scope.Profile)
	testing.expect_value(t, werr.cause, "claude_auth_required")
	testing.expect(t, !strings.contains(frame, "Select login method"), "no screen text on the wire")

	// An unclassified (legacy) block keeps its old shape: blocked, no error.
	legacy := "inst_det3_legacy"
	pty_fault_test_seed(legacy, "starting")
	bridge_pty_host_apply_startup_blocked(legacy, "blocked_0trust", "prompt")
	lframe, _, lfound := pty_fault_test_frame_error(t, legacy)
	defer delete(lframe)
	testing.expect(t, strings.contains(lframe, `"runtime_status":"blocked"`), lframe)
	testing.expect(t, !lfound, "legacy blocked status has no error")
}

@(test)
test_pty_fault_runtime_fault_latches_and_pushes :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	id := "inst_det3_runtime"
	pty_fault_test_seed(id, "running")
	before, _ := bridge_runtime_instance_snapshot(id)

	quota := contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Profile, phase = .Runtime, reason_code = "claude_usage_limit", retry_after_ms = 900_000}
	bridge_pty_host_apply_fault_detected(id, quota)
	after, _ := bridge_runtime_instance_snapshot(id)
	testing.expect(t, after.state_seq > before.state_seq, "a recorded fault bumps state_seq for an immediate push")

	// Latched: a second fault in the same run is ignored.
	testing.expect(t, !bridge_runtime_record_provider_fault(id, {kind = .Auth_Required, scope = .Profile, phase = .Runtime, reason_code = "auth_required"}))

	frame, werr, found := pty_fault_test_frame_error(t, id)
	defer delete(frame)
	testing.expect(t, strings.contains(frame, `"runtime_status":"running"`), "a runtime fault leaves the status alone")
	testing.expect(t, found)
	testing.expect_value(t, werr.fault_kind, contracts.Provider_Fault_Kind.Quota_Exhausted)
	testing.expect_value(t, werr.cause, "claude_usage_limit")
	testing.expect_value(t, werr.retry_after_ms, i64(900_000))

	// Bad input never latches.
	other := "inst_det3_runtime_bad"
	pty_fault_test_seed(other, "running")
	testing.expect(t, !bridge_runtime_record_provider_fault(other, {kind = .Quota_Exhausted, reason_code = "Has Spaces"}))
	testing.expect(t, !bridge_runtime_record_provider_fault(other, {kind = .None, reason_code = "x"}))
	testing.expect(t, !bridge_runtime_record_provider_fault("inst_det3_unknown", quota))
}

@(test)
test_pty_fault_exit_fault_rides_the_failed_status_and_new_run_clears_it :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	id := "inst_det3_exit"
	pty_fault_test_seed(id, "running", pid = 77)
	// dproto order: FaultDetected(exit_code) first, then ChildExited.
	bridge_pty_host_apply_fault_detected(id, {kind = .Quota_Exhausted, scope = .Profile, phase = .Startup, reason_code = "claude_usage_limit", retry_after_ms = 900_000}, i32(1))
	bridge_pty_host_apply_child_exited(id, 1, proc(instance: string) -> Bridge_Instance_Probe_Result {
		return {agent_instance_id = instance, state = "exited", pid = 77, exit_code = i32(1)}
	})
	frame, werr, found := pty_fault_test_frame_error(t, id)
	defer delete(frame)
	testing.expect(t, strings.contains(frame, `"runtime_status":"failed"`), frame)
	testing.expect(t, found)
	testing.expect_value(t, werr.fault_kind, contracts.Provider_Fault_Kind.Quota_Exhausted)
	testing.expect_value(t, werr.cause, "claude_usage_limit")

	// The next launch starts clean.
	sync.mutex_lock(&bridge_runtime_mutex)
	bridge_startup_begin_locked({agent_instance_id = id, token_hash = "det3_next_run"}, bridge_runtime_now_ms())
	sync.mutex_unlock(&bridge_runtime_mutex)
	next, _, next_found := pty_fault_test_frame_error(t, id)
	defer delete(next)
	testing.expect(t, !next_found, "a new run carries no fault from the previous one")
}
