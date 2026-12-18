package main

import "base:runtime"

import "core:math"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// Shared control of browser sessions (docs/shared-browser.md, "Control").
//
// One controller at a time per session tab. A person (Hub viewer) taking
// control always wins; an agent never preempts a person. Every holder change
// bumps the session's control generation and discards viewer input queued
// under the previous holder, so nothing queued before a take is dispatched
// after it. Agents drive tabs through the bridge CDP proxy
// (browser_cdp_proxy.odin), which asks browser_agent_command_check before
// forwarding each command: input to a tab a person controls is refused,
// reads always pass. All state here lives on Browser_Session under browser_mu.

// The error an agent's CDP client receives for input refused while a person
// holds control. Playwright surfaces it as "Protocol error (<method>): ...".
BROWSER_HUMAN_CONTROL_ERROR_CODE :: -32000
BROWSER_HUMAN_CONTROL_ERROR :: "Heimdall shared browser: a person has control of this tab (human has control, wait). Wait until they release control, then retry; reading the page still works."

// Agent cursor events waiting for the Hub, per session. Consecutive moves
// collapse into the newest, so only clicks can fill it; the oldest is dropped.
BROWSER_CURSOR_PENDING :: 16

Browser_Control_Live :: struct {
	holder: contracts.Browser_Holder, // kind is a BROWSER_HOLDER_* constant; id is heap-owned.
	generation: u64, // Bumped on every holder change.
	dirty: bool, // browser_control_state not yet sent.
	input: Stream_Input_Queue, // Controlling viewer's input, valid for this generation only.
	cursors: [dynamic]contracts.Browser_Cursor, // session_id borrows the session ID.
	// CSS pixel size of the tab's viewport, which frames and normalized
	// coordinates (viewer input, agent cursor) are relative to.
	viewport_w, viewport_h: f64,
}

browser_control_init :: proc(c: ^Browser_Control_Live) {
	c.holder = {contracts.BROWSER_HOLDER_NONE, ""}
	c.cursors = make([dynamic]contracts.Browser_Cursor, runtime.heap_allocator())
	// The size the tab is created with (Target.createTarget), until the first
	// Page.getLayoutMetrics reply. Not BROWSER_MAX_*: that only caps frames.
	c.viewport_w, c.viewport_h = contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT
}

browser_control_destroy :: proc(c: ^Browser_Control_Live) {
	delete(c.holder.id, runtime.heap_allocator())
	stream_input_clear(&c.input)
	delete(c.cursors)
	c^ = {}
}

@(private = "file")
browser_holder_kind_constant :: proc(kind: string) -> string {
	switch kind {
	case contracts.BROWSER_HOLDER_VIEWER: return contracts.BROWSER_HOLDER_VIEWER
	case contracts.BROWSER_HOLDER_AGENT: return contracts.BROWSER_HOLDER_AGENT
	}
	return contracts.BROWSER_HOLDER_NONE
}

// Sets the holder. A change bumps the generation and drops queued viewer
// input, which belonged to the previous holder. Returns whether it changed.
browser_control_set_locked :: proc(s: ^Browser_Session, holder: contracts.Browser_Holder) -> bool {
	c := &s.control
	kind := browser_holder_kind_constant(holder.kind)
	id := "" if kind == contracts.BROWSER_HOLDER_NONE else holder.id
	if c.holder.kind == kind && c.holder.id == id do return false
	delete(c.holder.id, runtime.heap_allocator())
	c.holder = {kind, strings.clone(id, runtime.heap_allocator()) if id != "" else ""}
	c.generation += 1
	stream_input_clear(&c.input)
	c.dirty = true
	browser_ledger_mark_dirty_locked() // The holder is on disk for a restart (browser_session_ledger.odin).
	return true
}

// A viewer holder never outlives its presence: the last viewer detaching or
// the Hub connection dropping hands control back. An agent keeps control.
browser_control_drop_viewer_locked :: proc(s: ^Browser_Session) {
	if s.control.holder.kind == contracts.BROWSER_HOLDER_VIEWER {
		_ = browser_control_set_locked(s, {contracts.BROWSER_HOLDER_NONE, ""})
	}
}

// Handles browser_control, browser_detach and browser_input from the Hub.
// Messages for unknown, unopened or ended sessions are dropped.
browser_control_receive_locked :: proc(message: contracts.Browser_Message) {
	#partial switch m in message {
	case contracts.Browser_Control:
		s := browser_find_locked(m.session_id)
		if s == nil || !s.opened || s.ended do return
		next, _ := contracts.browser_control_apply(s.control.holder, m)
		_ = browser_control_set_locked(s, next)
		// Report the outcome even when nothing changed (a refused agent take,
		// a repeated take) so the requester learns the current holder.
		s.control.dirty = true
	case contracts.Browser_Detach:
		s := browser_find_locked(m.session_id)
		if s == nil do return
		browser_control_drop_viewer_locked(s)
	case contracts.Browser_Input:
		s := browser_find_locked(m.session_id)
		if s == nil || !s.opened || s.ended do return
		// A viewer that operates an unclaimed tab takes control with its first
		// input; it never preempts the agent or another viewer this way.
		if s.control.holder.kind == contracts.BROWSER_HOLDER_NONE {
			_ = browser_control_set_locked(s, {contracts.BROWSER_HOLDER_VIEWER, m.viewer})
		}
		if !contracts.browser_input_allowed(s.control.holder, m.viewer) do return
		stream_input_enqueue(&s.control.input, m.events)
	}
}

// Takes the next queued viewer input event for the worker, with the control
// generation it was queued under. The caller owns the event
// (stream_input_release). The queue only ever holds input of the current
// holder: a holder change clears it under the same lock.
browser_control_next_input :: proc(s: ^Browser_Session) -> (event: contracts.Stream_Input_Event, generation: u64, ok: bool) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	q := &s.control.input
	generation = s.control.generation
	if s.ended || q.count == 0 || s.control.holder.kind != contracts.BROWSER_HOLDER_VIEWER do return nil, generation, false
	event = q.events[0]
	q.count -= 1
	copy(q.events[:q.count], q.events[1:q.count + 1])
	q.events[q.count] = nil
	return event, generation, true
}

// Records the tab's CSS viewport, which normalized coordinates refer to.
browser_control_set_viewport_locked :: proc(s: ^Browser_Session, width, height: f64) {
	if !(width >= 1 && height >= 1) || math.is_inf(width) || math.is_inf(height) do return
	s.control.viewport_w, s.control.viewport_h = width, height
}

// Queues an agent cursor event. x and y are CSS pixels in the viewport.
browser_control_cursor_locked :: proc(s: ^Browser_Session, x, y: f64, kind: string) {
	c := &s.control
	if math.is_nan(x) || math.is_nan(y) do return
	nx := clamp(x / c.viewport_w, 0, 1)
	ny := clamp(y / c.viewport_h, 0, 1)
	cursor := contracts.Browser_Cursor{s.id, nx, ny, kind}
	if n := len(c.cursors); n > 0 && kind == contracts.BROWSER_CURSOR_MOVE && c.cursors[n - 1].kind == contracts.BROWSER_CURSOR_MOVE {
		c.cursors[n - 1] = cursor
		return
	}
	if len(c.cursors) >= BROWSER_CURSOR_PENDING do ordered_remove(&c.cursors, 0)
	append(&c.cursors, cursor)
}

// Sends control state (after announce and tab state, so a reconnect
// re-announces in that order) and queued agent cursor events.
browser_control_drain_locked :: proc(s: ^Browser_Session, conn: ^ws.Connection, send: Browser_Send) {
	if !s.opened || s.end_sent || s.announce_pending do return
	c := &s.control
	if c.dirty && !s.state_dirty {
		c.dirty = !send(conn, contracts.Browser_Control_State{s.id, c.holder})
	}
	if c.dirty do return
	for cursor in c.cursors do _ = send(conn, cursor)
	clear(&c.cursors)
}

// ---- Agent commands through the CDP proxy --------------------------------

// Methods that act on a tab rather than read it. While a person holds
// control they are refused for that tab. Every Input.* dispatch counts
// (Input.setInterceptDrags only configures drag interception); navigation
// and closing count too, so an agent cannot move or close a page out from
// under a person. Script that acts on the page (Runtime.evaluate) is not
// told apart from reads and passes.
browser_agent_method_gated :: proc(method: string) -> bool {
	if strings.has_prefix(method, "Input.") do return method != "Input.setInterceptDrags"
	switch method {
	case "Page.navigate", "Page.reload", "Page.navigateToHistoryEntry", "Page.close", "Target.closeTarget":
		return true
	}
	return false
}

// Unshared: a desktop relay page that is not a bound desktop session.
Browser_Agent_Verdict :: enum {Pass, Refuse, Unshared}

// Agent mouse input, for the cursor. type is the Input.dispatchMouseEvent type.
Browser_Agent_Mouse :: struct {type: string, x, y: f64}

// Decides one agent command for the tab with Chromium target ID target ("" when
// the command is not for a page session). Tabs that are not browser sessions
// are not shared and always pass. Allowed mouse input becomes agent cursor
// events. The check runs right before the proxy forwards the command, so a
// command that arrives after a person takes control is refused. desktop: the
// command goes to the desktop relay, whose pages are all people's webviews,
// so one that is not a bound desktop session fails closed (Unshared).
//
// After a bridge restart a tab that was a session's is refused until it is
// taken back or released (browser_session_ledger.odin): its holder before the
// restart is not known here, and a person may have had it.
browser_agent_command_check :: proc(target, method: string, mouse: Maybe(Browser_Agent_Mouse) = nil, desktop := false) -> Browser_Agent_Verdict {
	if !browser_agent_method_gated(method) do return .Pass
	if target == "" do return .Unshared if desktop else .Pass
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_target_locked(target, desktop)
	if s == nil {
		if desktop do return .Unshared
		return .Refuse if browser_ledger_pending_target_locked(target) else .Pass
	}
	if s.control.holder.kind == contracts.BROWSER_HOLDER_VIEWER do return .Refuse
	if m, has := mouse.?; has && method == "Input.dispatchMouseEvent" {
		switch m.type {
		case "mouseMoved", "mouseWheel": browser_control_cursor_locked(s, m.x, m.y, contracts.BROWSER_CURSOR_MOVE)
		case "mousePressed": browser_control_cursor_locked(s, m.x, m.y, contracts.BROWSER_CURSOR_CLICK)
		}
	}
	return .Pass
}

// The live session of a target in the shared browser, or (desktop) behind the
// desktop relay.
browser_find_target_locked :: proc(target: string, desktop := false) -> ^Browser_Session {
	if target == "" do return nil
	for s in browser_sessions {
		if s != nil && s.opened && !s.ended && s.desktop == desktop && s.target == target do return s
	}
	return nil
}
