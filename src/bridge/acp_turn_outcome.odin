package main

import "base:runtime"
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
	}
	return {}, false
}

// Clears the per-turn baseline; the resolved home and warning flag stay.
acp_turn_outcome_reset :: proc(t: ^ACP_Turn_Outcome) {
	context.allocator = runtime.heap_allocator()
	delete(t.input_id); t.input_id = ""
	acp_agy_log_baseline_delete(&t.agy)
}

acp_turn_outcome_destroy :: proc(t: ^ACP_Turn_Outcome) {
	context.allocator = runtime.heap_allocator()
	acp_turn_outcome_reset(t)
	delete(t.home)
	t^ = {}
}
