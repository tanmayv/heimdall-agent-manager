package http

import "base:runtime"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import browser "odin_test:hub/service/browser"
import project "odin_test:hub/service/project"

// Shared-browser frames between bridges and viewers (docs/shared-browser.md).
// The bridge announces each live session; its frame pieces are reassembled
// into per-viewer queues by the relay (hub/service/browser). The viewer
// WebSocket (browser_sessions.odin) calls the browser_viewer_* procs below to
// join, drain frames, ack and leave.

browser_send_to_bridge :: proc(h: ^Bridge_Handlers, bridge: string, generation: int, message: contracts.Browser_Message) -> bool {
	c := project.bridge_runtime_connection_acquire(h.bridge_runtime_registry, bridge, generation)
	if c == nil do return false
	defer project.bridge_runtime_connection_release(h.bridge_runtime_registry, c)
	bytes := contracts.browser_encode(message)
	defer delete(bytes)
	return len(bytes) != 0 && write_ws_text_frame_locked(h, bridge, c.socket, string(bytes))
}

// Every browser_* report from a bridge: announce, ended, command results,
// tab and control state and the agent cursor. Reports for a session bound to
// another bridge connection are ignored.
browser_bridge_text :: proc(h: ^Bridge_Handlers, bridge: string, generation: int, raw: string) {
	message, ok := contracts.browser_decode(raw)
	if !ok do return
	context.allocator = runtime.heap_allocator() // Relays outlive this frame.
	#partial switch m in message {
	case contracts.Browser_Session_Announce:
		c := project.bridge_runtime_connection_acquire(h.bridge_runtime_registry, bridge, generation)
		if c == nil do return
		owner_ok := m.owner == c.owner_id
		project.bridge_runtime_connection_release(h.bridge_runtime_registry, c)
		if !owner_ok do return
		// The bridge drops its viewers with the Hub connection. Viewers still
		// joined on a rebind need a fresh attach, or frames never resume.
		reattach := false
		attach: contracts.Browser_Attach
		sync.lock(&h.browser_frames.mu)
		if browser.announce(&h.browser_frames, m.session_id, m.owner, bridge, generation) {
			r := browser.lookup_bridge(&h.browser_frames, m.session_id, bridge, generation)
			if r != nil {
				browser.set_instance(r, m.instance)
				browser.set_backing(r, m.backing)
			}
			if r != nil && len(r.viewers) > 0 do reattach, attach = true, browser.attach_message(r)
		}
		sync.unlock(&h.browser_frames.mu)
		attach.session_id = m.session_id // Relay strings stay under the lock.
		if reattach do _ = browser_send_to_bridge(h, bridge, generation, attach)
	case contracts.Browser_Session_Ended:
		sync.lock(&h.browser_frames.mu)
		if browser.lookup_bridge(&h.browser_frames, m.session_id, bridge, generation) != nil {
			browser.end_session(&h.browser_frames, m.session_id, m.reason)
		}
		sync.unlock(&h.browser_frames.mu)
	case contracts.Browser_Command_Result:
		sync.lock(&h.browser_frames.mu)
		_ = browser.command_result(&h.browser_frames, m, bridge, generation)
		sync.unlock(&h.browser_frames.mu)
	case contracts.Browser_Tab_State:
		sync.lock(&h.browser_frames.mu)
		if r := browser.lookup_bridge(&h.browser_frames, m.session_id, bridge, generation); r != nil do browser.set_tab_state(r, m)
		sync.unlock(&h.browser_frames.mu)
	case contracts.Browser_Control_State:
		sync.lock(&h.browser_frames.mu)
		if r := browser.lookup_bridge(&h.browser_frames, m.session_id, bridge, generation); r != nil do browser.set_control_state(r, m.holder)
		sync.unlock(&h.browser_frames.mu)
	case contracts.Browser_Cursor:
		sync.lock(&h.browser_frames.mu)
		if r := browser.lookup_bridge(&h.browser_frames, m.session_id, bridge, generation); r != nil do browser.set_cursor(r, m)
		sync.unlock(&h.browser_frames.mu)
	}
}

// One BROWSER_WIRE_KIND_FRAME piece. Frames the relay drops are acked to the
// bridge on the viewers' behalf, so pacing never waits for a lost frame.
browser_bridge_frame_piece :: proc(h: ^Bridge_Handlers, bridge: string, generation: int, raw: []byte) {
	p, valid := contracts.browser_decode_frame_piece(raw)
	if !valid do return
	context.allocator = runtime.heap_allocator()
	ack: i64
	sync.lock(&h.browser_frames.mu)
	if r := browser.lookup_bridge(&h.browser_frames, p.stream_id, bridge, generation); r != nil {
		ack = browser.accept_piece(r, p)
	}
	sync.unlock(&h.browser_frames.mu)
	if ack > 0 do _ = browser_send_to_bridge(h, bridge, generation, contracts.Browser_Frame_Ack{p.stream_id, ack})
}

browser_bridge_disconnected :: proc(h: ^Bridge_Handlers, bridge: string, generation: int) {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	defer sync.unlock(&h.browser_frames.mu)
	browser.prune_bridge(&h.browser_frames, bridge, generation)
}

browser_frames_destroy :: proc(h: ^Bridge_Handlers) {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	defer sync.unlock(&h.browser_frames.mu)
	browser.destroy(&h.browser_frames)
}

// A viewer of owner's session connected (or became visible) with its viewport
// in device pixels (0 for the default). Sends browser_attach to the bridge.
// When that send fails the join is rolled back, so the caller may retry with
// the same viewer id.
browser_viewer_join :: proc(h: ^Bridge_Handlers, owner, session_id, viewer: string, max_width, max_height: int) -> bool {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, session_id, owner)
	joined := r != nil && browser.viewer_join(r, viewer, max_width, max_height)
	attach: contracts.Browser_Attach
	bridge: string
	generation: int
	if joined do attach, bridge, generation = browser.attach_message(r), strings.clone(r.bridge, context.temp_allocator), r.generation
	sync.unlock(&h.browser_frames.mu)
	// Relay strings stay under the lock: use the caller's copies.
	attach.session_id = session_id
	if !joined do return false
	if browser_send_to_bridge(h, bridge, generation, attach) do return true
	sync.lock(&h.browser_frames.mu)
	if r := browser.lookup_owner(&h.browser_frames, session_id, owner); r != nil do _, _ = browser.viewer_leave(r, viewer)
	sync.unlock(&h.browser_frames.mu)
	return false
}

// A viewer disconnected or was hidden. The last one sends browser_detach;
// otherwise the bridge gets the remaining viewers' size.
browser_viewer_leave :: proc(h: ^Bridge_Handlers, owner, session_id, viewer: string) {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, session_id, owner)
	found, last: bool
	message: contracts.Browser_Message
	bridge: string
	generation: int
	if r != nil {
		found, last = browser.viewer_leave(r, viewer)
		if last {
			message = contracts.Browser_Detach{session_id}
		} else {
			attach := browser.attach_message(r)
			attach.session_id = session_id
			message = attach
		}
		bridge, generation = strings.clone(r.bridge, context.temp_allocator), r.generation
	}
	sync.unlock(&h.browser_frames.mu)
	if found do _ = browser_send_to_bridge(h, bridge, generation, message)
}

// The viewer's next frame (oldest queued); the caller owns frame.data.
browser_viewer_next_frame :: proc(h: ^Bridge_Handlers, owner, session_id, viewer: string) -> (browser.Frame, bool) {
	sync.lock(&h.browser_frames.mu)
	defer sync.unlock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, session_id, owner)
	if r == nil do return {}, false
	context.allocator = runtime.heap_allocator()
	return browser.viewer_next(r, viewer)
}

// The viewer drew frame seq. Forwards an ack when the newest ack advances.
browser_viewer_ack :: proc(h: ^Bridge_Handlers, owner, session_id, viewer: string, seq: i64) {
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, session_id, owner)
	forward: i64
	bridge: string
	generation: int
	if r != nil do forward, bridge, generation = browser.viewer_ack(r, viewer, seq), strings.clone(r.bridge, context.temp_allocator), r.generation
	sync.unlock(&h.browser_frames.mu)
	if forward > 0 do _ = browser_send_to_bridge(h, bridge, generation, contracts.Browser_Frame_Ack{session_id, forward})
}
