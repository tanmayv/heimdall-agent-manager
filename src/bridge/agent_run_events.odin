package main

import "base:runtime"
import json "core:encoding/json"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// Best-effort agent_run lifecycle display (Phase 6, contracts.AGENT_RUN_EVENT_FRAME).
//
// A LOCAL run's start and end are queued here and sent on the next Hub runtime loop
// tick, only while that loop runs and only to a Hub whose bridge_ready advertised
// contracts.BRIDGE_READY_AGENT_RUN_EVENTS. Nothing is persisted, acked or retried: a frame
// produced while the Hub link is down is dropped at once, a queue that is full drops
// the new frame, and a failed send drops the rest of the batch. The Hub turns them
// into UI rows only; the agent's own notice/wait paths never depend on them.
//
// A relayed run (Agent_Run.remote) is never reported here: its command was sealed
// for this bridge by the caller, and the Hub emits that run's events itself from the
// relay and the durable agent_run_exited report, with the label only.

AGENT_RUN_EVENTS_QUEUE_MAX :: 64

@(private = "file")
_agent_run_events_mu: sync.Mutex
@(private = "file")
_agent_run_events_connected: bool
@(private = "file")
_agent_run_events_queue: [dynamic]string // heap frames, owned by the queue

@(private = "file")
_agent_run_events_heap :: proc() -> runtime.Allocator { return runtime.heap_allocator() }

// bridge_agent_run_events_connection is called by the Hub runtime loop when a
// connection starts (true) and ends (false). Ending drops whatever is queued.
bridge_agent_run_events_connection :: proc(connected: bool) {
	sync.mutex_lock(&_agent_run_events_mu)
	defer sync.mutex_unlock(&_agent_run_events_mu)
	_agent_run_events_connected = connected
	if !connected do _agent_run_events_clear_locked()
}

@(private = "file")
_agent_run_events_clear_locked :: proc() {
	for frame in _agent_run_events_queue do delete(frame, _agent_run_events_heap())
	clear(&_agent_run_events_queue)
}

// agent_run_event_frame builds the lifecycle frame for r (allocated in `allocator`;
// "" when it cannot be encoded). summary is the label, else the registered command,
// bounded like a tool-activity summary.
agent_run_event_frame :: proc(r: Agent_Run, phase: string, allocator := context.allocator) -> string {
	summary, truncated := contracts.agent_run_event_summary(r.label if strings.trim_space(r.label) != "" else r.cmd)
	ev := contracts.Agent_Run_Event_Wire{
		type = contracts.AGENT_RUN_EVENT_FRAME, phase = phase, run_id = r.run_id,
		agent_instance_id = r.agent_instance_id, bridge_id = r.target_bridge_id,
		status = agent_run_status_str(r.status), summary = summary, summary_truncated = truncated,
		started_unix_ms = r.started_unix_ms,
	}
	if phase == contracts.AGENT_RUN_EVENT_EXITED {
		ev.finished_unix_ms = r.finished_unix_ms
		if r.exit_code_set do ev.exit_code = r.exit_code
	}
	payload, err := json.marshal(ev, allocator = allocator)
	if err != nil do return ""
	return string(payload)
}

// agent_run_event_emit queues r's lifecycle frame when the Hub link is up. Returns
// whether it was queued (tests); callers ignore it.
agent_run_event_emit :: proc(r: Agent_Run, phase: string) -> bool {
	if r.remote || r.agent_instance_id == "" do return false
	// An older Hub refuses unknown frames out loud: send only where bridge_ready said yes.
	if !sync.atomic_load(&bridge_hub_agent_run_events_supported) do return false
	sync.mutex_lock(&_agent_run_events_mu)
	defer sync.mutex_unlock(&_agent_run_events_mu)
	if !_agent_run_events_connected || len(_agent_run_events_queue) >= AGENT_RUN_EVENTS_QUEUE_MAX do return false
	frame := agent_run_event_frame(r, phase, _agent_run_events_heap())
	if frame == "" do return false
	if _agent_run_events_queue == nil do _agent_run_events_queue = make([dynamic]string, _agent_run_events_heap())
	append(&_agent_run_events_queue, frame)
	return true
}

// bridge_agent_run_events_drain sends every queued frame on the Hub runtime socket.
bridge_agent_run_events_drain :: proc(conn: ^ws.Connection) {
	bridge_agent_run_events_drain_via(conn, bridge_hub_send)
}

// bridge_agent_run_events_drain_via takes the whole queue and sends it in order; after
// a failed send the rest is dropped, never re-queued (fire-and-forget).
bridge_agent_run_events_drain_via :: proc(conn: ^ws.Connection, send: proc(conn: ^ws.Connection, text: string) -> bool) {
	sync.mutex_lock(&_agent_run_events_mu)
	if len(_agent_run_events_queue) == 0 {
		sync.mutex_unlock(&_agent_run_events_mu)
		return
	}
	frames := make([]string, len(_agent_run_events_queue), context.temp_allocator)
	copy(frames, _agent_run_events_queue[:])
	clear(&_agent_run_events_queue)
	sync.mutex_unlock(&_agent_run_events_mu)
	sending := true
	for frame in frames {
		if sending && !send(conn, frame) do sending = false
		delete(frame, _agent_run_events_heap())
	}
}

// bridge_agent_run_events_queued reports the queue length (tests).
bridge_agent_run_events_queued :: proc() -> int {
	sync.mutex_lock(&_agent_run_events_mu)
	defer sync.mutex_unlock(&_agent_run_events_mu)
	return len(_agent_run_events_queue)
}
