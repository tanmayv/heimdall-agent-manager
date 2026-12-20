#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"

// Box lifecycle audit (docs/specs/sandboxed-agents.md §5.10; M1.9). The launcher
// already emits spawn and launch_failed; this file adds:
//   ready      the box's channel attached (the CLI is about to start)
//   stop       the box ended: its wrapper record (exit code, OOM, wall clock,
//              stopped by the bridge), reported exactly once per box
//   limit_hit  the box was killed by its memory limit or wall clock
// Every lifecycle event is also appended, in plaintext, to the bridge-local
// sandbox-logs/events-<YYYY-MM-DD>.jsonl (sandbox_events.odin), so "why did it
// die" is answerable with the hub unreachable or the vault locked. Those files
// share the sandbox-logs retention (14 days, 200 MB).

// Ctl_Sandbox_Record's JSONL line (src/ctl/sandbox_launch.odin), as read back.
Sandbox_Box_Record :: struct {
	instance:         string,
	container:        string,
	started_ms:       i64,
	duration_ms:      i64,
	exit_code:        Maybe(int),
	client_exit_code: Maybe(int),
	oom_killed:       bool,
	timed_out:        bool,
	stopped:          bool,
	reaped:           bool,
	log_file:         string,
}

@(private = "file")
sandbox_reported_mutex: sync.Mutex
// instance -> log_file of the last box already reported (heap strings).
@(private = "file")
sandbox_reported: map[string]string

// sandbox_box_record_last reads the last record of <log_dir>/<instance>.jsonl.
sandbox_box_record_last :: proc(log_dir, instance_id: string) -> (rec: Sandbox_Box_Record, ok: bool) {
	if log_dir == "" || instance_id == "" || strings.contains_any(instance_id, "/\x00") do return {}, false
	path, _ := filepath.join({log_dir, strings.concatenate({instance_id, ".jsonl"}, context.temp_allocator)}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return {}, false
	lines := strings.split_lines(strings.trim_right(string(data), "\n"), context.temp_allocator)
	if len(lines) == 0 do return {}, false
	if json.unmarshal_string(lines[len(lines) - 1], &rec, allocator = context.temp_allocator) != nil do return {}, false
	return rec, rec.log_file != "" && rec.instance == instance_id
}

// bridge_sandbox_report_box_end emits stop (and limit_hit when a limit killed
// the box) for the instance's latest box record, once per box: the agent stop,
// PTY exit and orphan-reap paths all call it. since_ms binds the record to the
// current launch: a record whose box started before it is an earlier launch's
// (say the new wrapper died before podman ran) and is never re-reported.
bridge_sandbox_report_box_end :: proc(instance_id, chain_id, project_id: string, log_dir := "", since_ms: i64 = 0) -> bool {
	dir := log_dir if log_dir != "" else bridge_sandbox_state_dir("sandbox-logs")
	rec, ok := sandbox_box_record_last(dir, instance_id)
	if !ok do return false
	if rec.started_ms < since_ms do return false
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_reported_mutex)
	if sandbox_reported == nil do sandbox_reported = make(map[string]string, heap)
	if prev, seen := sandbox_reported[instance_id]; seen {
		if prev == rec.log_file {
			sync.mutex_unlock(&sandbox_reported_mutex)
			return false
		}
		delete(prev, heap)
		sandbox_reported[instance_id] = strings.clone(rec.log_file, heap)
	} else {
		sandbox_reported[strings.clone(instance_id, heap)] = strings.clone(rec.log_file, heap)
	}
	sync.mutex_unlock(&sandbox_reported_mutex)

	exit_code, has_exit := rec.exit_code.?
	decision := "ok"
	switch {
	case rec.oom_killed:                     decision = "killed"
	case rec.timed_out:                      decision = "timeout"
	case rec.stopped:                        decision = "ok"
	case !has_exit || exit_code != 0:        decision = "failed"
	}
	Stop_Detail :: struct {
		type:        string,
		exit_code:   Maybe(int),
		oom_killed, timed_out, stopped, reaped: bool,
		duration_ms: i64,
		log_file:    string,
	}
	detail, _ := json.marshal(Stop_Detail{
		type = "box_stop", exit_code = rec.exit_code, oom_killed = rec.oom_killed, timed_out = rec.timed_out,
		stopped = rec.stopped, reaped = rec.reaped, duration_ms = rec.duration_ms, log_file = filepath.base(rec.log_file),
	}, allocator = context.temp_allocator)
	bridge_sandbox_event_emit("stop", instance_id, chain_id, project_id, decision, string(detail))
	if rec.oom_killed {
		bridge_sandbox_event_emit("limit_hit", instance_id, chain_id, project_id, "killed", `{"type":"box_limit","limit":"memory"}`)
	}
	if rec.timed_out {
		bridge_sandbox_event_emit("limit_hit", instance_id, chain_id, project_id, "timeout", fmt.tprintf(`{{"type":"box_limit","limit":"wall_clock","duration_ms":%d}}`, rec.duration_ms))
	}
	return true
}

// bridge_sandbox_on_box_exit: the instance's PTY child (the sandbox wrapper)
// exited. A sandbox launch reports its box's end; host launches do nothing.
bridge_sandbox_on_box_exit :: proc(instance_id: string) {
	if !bridge_sandbox_launch_active(instance_id) do return
	chain_id, project_id := bridge_sandbox_launch_scope(instance_id)
	_ = bridge_sandbox_report_box_end(instance_id, chain_id, project_id, since_ms = bridge_sandbox_launch_since_ms(instance_id))
}

// sandbox_ready_detail: typed detail for the ready event, with the runtime the
// box runs in and why that runtime was chosen (REQ-SBX-APL-1).
sandbox_ready_detail :: proc(image_ref: string) -> string {
	rt, reason := bridge_sandbox_runtime_current()
	out, _ := json.marshal(struct{type, image, runtime, runtime_reason: string}{"box_ready", image_ref, bridge_sandbox_runtime_name(rt), reason}, allocator = context.temp_allocator)
	return string(out)
}
