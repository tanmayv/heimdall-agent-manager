package agent

import "core:fmt"
import "core:strings"

// Launch_Resume tells the Bridge that a launch continues an earlier run of the
// same instance, so the new process catches up (`ham-ctl chat catchup`) before
// anything else. It is written into launch_agent as "resume" (absent when the
// launch starts fresh). A zero reason means no resume block.
//
// Make-before-break context handoff: the previous run may still be draining,
// or may never write a note at all (out of quota, offline Bridge, forced
// switch). The resume block holds only facts the Hub already knows, so the new
// run starts usefully either way.
Launch_Resume :: struct {
	reason: Start_Reason,
	previous_run_count: int,
	previous_provider, previous_model: string,
}

// launch_resume_reason_continues reports whether a start for reason carries
// the earlier run's work forward. Wakes (a stopped agent getting a message or a
// lease) start a new conversation and use their own prompt.
launch_resume_reason_continues :: proc(reason: Start_Reason) -> bool {
	#partial switch reason {
	case .User_Restart, .Context_Rollover, .Reconfiguration, .Provider_Failover: return true
	}
	return false
}

// launch_resume_for builds the resume block from the row as it stood before
// this launch. Borrowed strings: the caller clones them with the ticket.
launch_resume_for :: proc(reason: Start_Reason, previous_run_count: int, previous_provider, previous_model: string) -> Launch_Resume {
	if previous_run_count <= 0 || !launch_resume_reason_continues(reason) do return {}
	return {reason = reason, previous_run_count = previous_run_count, previous_provider = previous_provider, previous_model = previous_model}
}

launch_resume_clone :: proc(r: Launch_Resume, allocator := context.allocator) -> Launch_Resume {
	if r.reason == .Unspecified do return {}
	return {reason = r.reason, previous_run_count = r.previous_run_count, previous_provider = strings.clone(r.previous_provider, allocator), previous_model = strings.clone(r.previous_model, allocator)}
}

launch_resume_destroy :: proc(r: ^Launch_Resume) {
	if r == nil do return
	if r.reason != .Unspecified {
		delete(r.previous_provider)
		delete(r.previous_model)
	}
	r^ = {}
}

// write_launch_resume_json appends `,"resume":{...}` to an open payload object.
write_launch_resume_json :: proc(b: ^strings.Builder, r: Launch_Resume) {
	if r.reason == .Unspecified do return
	strings.write_string(b, ",\"resume\":{\"reason\":\""); write_service_json_string(b, start_reason_wire(r.reason))
	strings.write_string(b, "\",\"previous_run_count\":"); strings.write_string(b, fmt.tprintf("%d", r.previous_run_count))
	strings.write_string(b, ",\"previous_provider\":\""); write_service_json_string(b, r.previous_provider)
	strings.write_string(b, "\",\"previous_model\":\""); write_service_json_string(b, r.previous_model)
	strings.write_string(b, "\"}")
}
