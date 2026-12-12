package main

// Launch resume (make-before-break context handoff).
//
// The Hub marks a launch that continues an earlier run of the same instance
// (restart, context rollover, provider/model switch, provider failover) with a
// "resume" block in the launch_agent payload. The new process's starter prompt
// then gets one line telling it to catch up first with `ham-ctl chat catchup`
// (handoff note, recent conversation, current task), and that the previous
// run's note may still arrive as a message. The line works whether or not the
// previous run ever wrote a note: out of quota, an offline Bridge and a forced
// switch all leave the new run with the conversation and task to go on.
//
// The block is read once per launch and kept here, keyed by instance, until the
// next launch of that instance replaces or clears it. PTY launches read it in
// bridge_runtime_agent_argv_for_profile; ACP launches in acp_runtime_launch.

import "base:runtime"
import "core:strings"
import "core:sync"
import jsonx "odin_test:lib/jsonx"
import agent_runtime "odin_test:lib/agent_runtime"

BRIDGE_LAUNCH_RESUME_FIELD_MAX :: 80

Bridge_Launch_Resume :: struct {
	reason, previous_provider, previous_model: string,
	previous_run_count: int,
	// The Hub already fenced the previous run (offline, out of quota, forced
	// switch): close it instead of moving it aside to write a note.
	source_fenced: bool,
}

// What the bridge keeps per instance from its latest launch's resume block.
@(private = "file")
Bridge_Launch_Resume_Entry :: struct {
	line, reason: string, // heap-owned
	previous_run_count: int,
	source_fenced: bool,
}

@(private = "file")
bridge_launch_resume_mutex: sync.Mutex
@(private = "file")
bridge_launch_resume_lines: map[string]Bridge_Launch_Resume_Entry

// bridge_launch_resume_parse reads payload.resume from a launch_agent command.
// Borrowed from allocator; ok is false when the launch starts fresh.
bridge_launch_resume_parse :: proc(command_json: string, allocator := context.temp_allocator) -> (r: Bridge_Launch_Resume, ok: bool) {
	payload, has_payload := jsonx.extract_raw_object(command_json, "payload", true, allocator)
	if !has_payload do return {}, false
	block, has_block := jsonx.extract_raw_object(payload, "resume", true, allocator)
	if !has_block do return {}, false
	r.reason = jsonx.extract_string(block, "reason", "", true, allocator)
	if strings.trim_space(r.reason) == "" do return {}, false
	r.previous_provider = jsonx.extract_string(block, "previous_provider", "", true, allocator)
	r.previous_model = jsonx.extract_string(block, "previous_model", "", true, allocator)
	r.previous_run_count = jsonx.extract_int(block, "previous_run_count", 0, true)
	r.source_fenced = jsonx.extract_bool(block, "source_fenced", false, true)
	return r, true
}

// A provider or model name shown inside the prompt: one short plain line.
@(private = "file")
bridge_launch_resume_field :: proc(value: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for ch in strings.trim_space(value) {
		if strings.builder_len(b) >= BRIDGE_LAUNCH_RESUME_FIELD_MAX do break
		switch ch {
		case '\n', '\r', '\t', '`': strings.write_byte(&b, ' ')
		case: if ch >= ' ' do strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}

// bridge_launch_resume_prompt_line is the starter-prompt line for r.
bridge_launch_resume_prompt_line :: proc(r: Bridge_Launch_Resume, allocator := context.allocator) -> string {
	model := bridge_launch_resume_field(r.previous_model)
	provider := bridge_launch_resume_field(r.previous_provider)
	previous := model
	if provider != "" {
		previous = provider if model == "" else strings.concatenate({model, " (", provider, ")"}, context.temp_allocator)
	}
	opening: string
	switch r.reason {
	case "context_rollover": opening = "Your context was rolled over."
	case "reconfiguration":
		opening = "This agent was switched to a new provider or model." if previous == "" else strings.concatenate({"This agent was switched from ", previous, "."}, context.temp_allocator)
	case "provider_failover":
		opening = "This agent was moved to another provider after an error." if previous == "" else strings.concatenate({"This agent was moved off ", previous, " after a provider error."}, context.temp_allocator)
	case: opening = "This agent was restarted."
	}
	return strings.concatenate({
		opening, " You are continuing its earlier run. Run `", agent_runtime.CTL_SHIM_INVOCATION, " chat catchup` first: it shows the previous run's handoff note if one was saved, the recent conversation and your current task. ",
		"The previous run may still send its note as a message; read it when it arrives. Then run `", agent_runtime.CTL_SHIM_INVOCATION, " lease next` if you held a task.",
	}, allocator)
}

// bridge_launch_resume_note records (or clears) the resume line for the launch
// of instance_id that command_json describes.
bridge_launch_resume_note :: proc(instance_id, command_json: string) {
	r, ok := bridge_launch_resume_parse(command_json)
	heap := runtime.heap_allocator()
	sync.mutex_lock(&bridge_launch_resume_mutex)
	defer sync.mutex_unlock(&bridge_launch_resume_mutex)
	if instance_id in bridge_launch_resume_lines {
		key, old := delete_key(&bridge_launch_resume_lines, instance_id)
		delete(key, heap)
		delete(old.line, heap)
		delete(old.reason, heap)
	}
	if !ok do return
	if bridge_launch_resume_lines == nil do bridge_launch_resume_lines = make(map[string]Bridge_Launch_Resume_Entry, heap)
	bridge_launch_resume_lines[strings.clone(instance_id, heap)] = Bridge_Launch_Resume_Entry{
		line = bridge_launch_resume_prompt_line(r, heap), reason = strings.clone(r.reason, heap),
		previous_run_count = r.previous_run_count, source_fenced = r.source_fenced,
	}
}

// bridge_launch_resume_drain_wanted: the instance's latest launch continues an
// earlier run whose process may be moved aside to hand off (run_drain.odin).
// reason is temp-allocated.
bridge_launch_resume_drain_wanted :: proc(instance_id: string, allocator := context.temp_allocator) -> (reason: string, wanted: bool) {
	sync.mutex_lock(&bridge_launch_resume_mutex)
	defer sync.mutex_unlock(&bridge_launch_resume_mutex)
	entry, found := bridge_launch_resume_lines[instance_id]
	if !found || entry.source_fenced do return "", false
	return strings.clone(entry.reason, allocator), true
}

// bridge_launch_resume_line returns the instance's resume line ("" for a fresh launch).
bridge_launch_resume_line :: proc(instance_id: string, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&bridge_launch_resume_mutex)
	defer sync.mutex_unlock(&bridge_launch_resume_mutex)
	entry, found := bridge_launch_resume_lines[instance_id]
	if !found do return ""
	return strings.clone(entry.line, allocator)
}

// bridge_launch_starter_suffix is the extra starter-prompt text for a launch of
// instance_id: the Hub's resume line, else the bridge's own rollover line.
bridge_launch_starter_suffix :: proc(instance_id: string, allocator := context.temp_allocator) -> string {
	if line := bridge_launch_resume_line(instance_id, allocator); line != "" do return line
	return bridge_rollover_launch_prompt_line(instance_id)
}

// bridge_launch_starter_with_suffix appends the suffix to a starter prompt.
bridge_launch_starter_with_suffix :: proc(starter, instance_id: string, allocator := context.allocator) -> string {
	suffix := strings.trim_space(bridge_launch_starter_suffix(instance_id))
	if suffix == "" || strings.trim_space(starter) == "" do return strings.clone(starter, allocator)
	return strings.concatenate({starter, "\n\n", suffix}, allocator)
}
