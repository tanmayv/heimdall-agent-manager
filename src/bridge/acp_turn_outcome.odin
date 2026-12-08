package main

import "base:runtime"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"

// Post-turn fault check (REQ-AGYQ-1). Some providers report an upstream
// failure (quota, rate limit, account verification) as a normal turn end: the
// prompt result is a valid stopReason such as end_turn, so no JSON-RPC error
// reaches acp_classify_fault. A provider whose registry descriptor names a
// turn_outcome gets a second look at the finished turn here; a fault found
// goes through the usual acp_classify_fault + acp_runtime_fault_error path, so
// the Hub's provider failover moves on exactly as for an RPC error.
//
// The hook is per provider, not per protocol: the standard ACP driver serves
// every ACP provider and calls these procs for each prompt turn.
//
// State is per runtime and in memory only (never journaled): a turn whose
// prompt was sent before a bridge restart has no baseline, so a recovered
// turn is never second-guessed.
ACP_Turn_Outcome :: struct {
	// The prompt input the armed baseline belongs to ("": not armed).
	input_id: string,
	agy:      ACP_Agy_Log_Baseline,
	copilot:  ACP_Copilot_Log_Baseline,
	// The provider home, resolved once per runtime from the instance's own
	// launch environment (a profile change relaunches the runtime).
	home:          string,
	home_resolved: bool,
	// A session log that cannot be read is reported once per runtime.
	warned: bool,
}

acp_turn_outcome_kind :: proc(r: ^ACP_Runtime) -> contracts.Provider_Turn_Outcome {
	d, _ := contracts.provider_descriptor(r.provider)
	return d.turn_outcome
}

// acp_turn_outcome_begin records the per-turn baseline just before a prompt
// is sent. Replayed history and compaction turns are never checked.
acp_turn_outcome_begin :: proc(r: ^ACP_Runtime, input_id: string) {
	acp_turn_outcome_reset(&r.turn_outcome)
	if r.d.replay_only || strings.has_prefix(input_id, ACP_COMPACT_INPUT_PREFIX) do return
	switch acp_turn_outcome_kind(r) {
	case .None:
		return
	case .Antigravity_Session_Log:
		acp_agy_turn_begin(r)
	case .Copilot_Session_Events:
		acp_copilot_turn_begin(r)
	}
	acp_runtime_replace(&r.turn_outcome.input_id, input_id)
}

// acp_turn_outcome_classify runs once on a prompt result with a valid stop
// reason, before the turn is reported finished. ok: the turn failed with a
// classified provider fault. Any evidence that cannot be read leaves the stop
// reason alone to decide; it never fails the turn by itself.
acp_turn_outcome_classify :: proc(r: ^ACP_Runtime, stop_reason: string) -> (fault: contracts.Provider_Fault, ok: bool) {
	defer acp_turn_outcome_reset(&r.turn_outcome)
	armed := r.turn_outcome.input_id
	if armed == "" || armed != r.d.current_input || r.d.replay_only do return {}, false
	switch acp_turn_outcome_kind(r) {
	case .None:
		return {}, false
	case .Antigravity_Session_Log:
		input, failed := acp_agy_turn_check(r, stop_reason)
		if !failed do return {}, false
		return acp_classify_fault(r, .Turn_Failed, 0, input.error_type, input.message, input.data_json)
	case .Copilot_Session_Events:
		input, failed := acp_copilot_turn_check(r)
		if !failed do return {}, false
		return acp_classify_fault(r, .Turn_Failed, 0, input.error_type, input.message, input.data_json)
	}
	return {}, false
}

// Clears the per-turn baseline; the resolved home and warning flag stay.
acp_turn_outcome_reset :: proc(t: ^ACP_Turn_Outcome) {
	context.allocator = runtime.heap_allocator()
	delete(t.input_id); t.input_id = ""
	acp_agy_log_baseline_delete(&t.agy)
	acp_copilot_log_baseline_delete(&t.copilot)
}

acp_turn_outcome_destroy :: proc(t: ^ACP_Turn_Outcome) {
	context.allocator = runtime.heap_allocator()
	acp_turn_outcome_reset(t)
	delete(t.home)
	t^ = {}
}

// ---- shared session-log helpers ------------------------------------------------

ACP_TURN_LOG_SESSION_ID_MAX :: 128

ACP_Turn_Log_Status :: enum u8 {
	Ok,
	Absent,     // no log for this session (not an error)
	Rejected,   // a link, a wrong type or a replaced file: never read
	Unreadable, // SQLite failed
}

// The provider home the instance's child uses: its profile's child
// environment (profile env rows over the bridge env) plus the ACP recipe's
// fixed pairs, resolved like every other config dir (GEMINI_HOME for agy,
// COPILOT_HOME for Copilot). "" when the profile cannot be read (typed-only).
acp_turn_outcome_runtime_home :: proc(r: ^ACP_Runtime) -> string {
	pp, perr := profile_lookup(r.provider, r.profile)
	if perr != .None do return ""
	env, ok := profile_child_env(&pp)
	if !ok do return ""
	d, _ := contracts.provider_descriptor(r.provider)
	return bridge_provider_config_dir(d, &pp, acp_descriptor_child_env(env, r.descriptor, ""))
}

// One warning per runtime for a log that exists but cannot be used.
acp_turn_log_warn :: proc(r: ^ACP_Runtime, status: ACP_Turn_Log_Status, stage: Blog_Sym) {
	if status != .Rejected && status != .Unreadable do return
	if r.turn_outcome.warned do return
	r.turn_outcome.warned = true
	blog_warn(.internal, blog_provider(r.provider), blog_sym(.stage, stage), blog_sym(.reason, .denied if status == .Rejected else .unknown))
}

acp_turn_log_session_id_valid :: proc(id: string) -> bool {
	if id == "" || len(id) > ACP_TURN_LOG_SESSION_ID_MAX do return false
	for i in 0 ..< len(id) {
		ch := id[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') do return false
	}
	return true
}

// acp_turn_log_managed_path proves root/segments is at its literal path: every
// component exists with the expected type (the last a regular file when
// `file`, else directories) and none is a symlink, and realpath(path) == path.
// Absent: a component does not exist. path is temp-allocated.
acp_turn_log_managed_path :: proc(root: string, segments: []string, file: bool) -> (path: string, status: ACP_Turn_Log_Status) {
	path = root
	for seg, i in segments {
		path = profile_join(path, seg)
		fi, err := os.lstat(path, context.temp_allocator)
		if err == .Not_Exist do return path, .Absent
		if err != nil || fi.type == .Symlink do return path, .Rejected
		want: os.File_Type = .Regular if file && i == len(segments) - 1 else .Directory
		if fi.type != want do return path, .Rejected
	}
	real, ok := bridge_os_realpath(path, context.temp_allocator)
	if !ok || real != path do return path, .Rejected
	return path, .Ok
}
