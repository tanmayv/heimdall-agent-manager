#+feature dynamic-literals

package contracts

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Shared browser: bridge-owned browser sessions (one tab each) that people and
// agents use together. See docs/shared-browser.md for the full flow.
//
// Every JSON message uses the envelope
//   {"type": "browser_*", "protocol_version": 1, "payload": {...}}
// with exactly the payload members listed below. Hub -> bridge messages are
// commands and viewer traffic; bridge -> hub messages report state. Frames are
// binary (BROWSER_WIRE_KIND_FRAME, Stream_Piece layout) and are acknowledged
// with browser_frame_ack. The Hub authenticates both ends and binds
// session_id to the owning bridge; these codecs validate structure only.

BROWSER_PROTOCOL_VERSION :: 1
BRIDGE_FEATURE_BROWSER_SESSION_V1 :: "browser_session_v1"
// The bridge hosts desktop-backed sessions (backing "desktop"): the page lives
// in the Heimdall desktop app's webview on the bridge's machine and the bridge
// drives it through the app's relay (docs/shared-browser.md, "Desktop-backed
// sessions").
BRIDGE_FEATURE_BROWSER_DESKTOP_V1 :: "browser_desktop_v1"

BROWSER_MAX_MESSAGE_BYTES :: 8 * 1024
BROWSER_MAX_INPUT_BYTES :: STREAM_MAX_INPUT_BYTES
BROWSER_MAX_URL_BYTES :: 2048
BROWSER_MAX_TITLE_BYTES :: 200
BROWSER_MAX_SESSIONS_PER_BRIDGE :: 8
// Frame pacing: frames are paced by viewer acks, not by a byte budget. The
// bridge keeps at most this many unacknowledged frames per session in flight
// and sends frames at least BROWSER_MIN_FRAME_INTERVAL_MS apart.
BROWSER_MAX_FRAMES_IN_FLIGHT :: 1
BROWSER_MAX_FPS :: 30
BROWSER_MIN_FRAME_INTERVAL_MS :: 1000 / BROWSER_MAX_FPS
// One encoded frame. The Hub drops larger frames, and so does the bridge when
// the frame's CDP message fits STREAM_MAX_CDP_MESSAGE_BYTES (the assert
// below). A CDP message over that cap (a raw JPEG over about 1.45 MB) fails
// the CDP read and ends the session with source_error until the reader can
// skip oversize messages.
BROWSER_MAX_FRAME_BYTES :: 1_400_000
#assert(BROWSER_MAX_FRAME_BYTES / 3 * 4 + 64 * 1024 <= STREAM_MAX_CDP_MESSAGE_BYTES)
// Tab window size, and the frame size when a viewer reports none.
BROWSER_DEFAULT_WIDTH :: 1280
BROWSER_DEFAULT_HEIGHT :: 800
// Frame size limits a viewer may ask for; larger requests are clamped.
BROWSER_MIN_FRAME_DIMENSION :: 64
BROWSER_MAX_WIDTH :: 1920
BROWSER_MAX_HEIGHT :: 1200
// Largest max_width/max_height value accepted on the wire (before clamping).
BROWSER_MAX_ATTACH_DIMENSION :: 16384
// Frame sequence numbers stay exact in JavaScript numbers.
BROWSER_MAX_FRAME_SEQ :: i64(1) << 53 - 1
BROWSER_MIME_JPEG :: STREAM_MIME_JPEG

// History actions.
BROWSER_HISTORY_BACK :: "back"
BROWSER_HISTORY_FORWARD :: "forward"
BROWSER_HISTORY_RELOAD :: "reload"

// Control holders, requests and the per-viewer view of control.
BROWSER_HOLDER_NONE :: "none"
BROWSER_HOLDER_VIEWER :: "viewer"
BROWSER_HOLDER_AGENT :: "agent"
BROWSER_CONTROL_TAKE :: "take"
BROWSER_CONTROL_RELEASE :: "release"
BROWSER_CONTROL_VIEW_YOU :: "you"
BROWSER_CONTROL_VIEW_ANOTHER_VIEWER :: "another-viewer"
BROWSER_CONTROL_VIEW_AGENT :: "agent"
BROWSER_CONTROL_VIEW_UNCLAIMED :: "unclaimed"

// Where a session's page lives. stream: a tab in the bridge's shared headless
// Chromium, shown to viewers as screencast frames. desktop: a webview of the
// Heimdall desktop app on the bridge's machine, which the person sees natively;
// the bridge sends no frames for it. On the wire the member is present only for
// desktop, so stream sessions encode exactly as before backing existed.
BROWSER_BACKING_STREAM :: "stream"
BROWSER_BACKING_DESKTOP :: "desktop"

// Agent cursor kinds.
BROWSER_CURSOR_MOVE :: "move"
BROWSER_CURSOR_CLICK :: "click"

// ---- Hub -> bridge -------------------------------------------------------

// Opens a new tab owned by the session. instance is empty for a person's
// session and names the agent instance for an agent's session. backing is a
// BROWSER_BACKING_* value ("" reads as stream).
Browser_Open :: struct {session_id, command_id, owner, instance, url, backing: string}
Browser_Navigate :: struct {session_id, command_id, url: string}
Browser_History :: struct {session_id, command_id, action: string}
Browser_Close :: struct {session_id, command_id: string}
// The Hub sends attach when the first viewer connects (and again when the set
// of viewers changes) and detach after the last one leaves or every viewer is
// hidden. Frames flow only while attached. Attach resets the in-flight window
// (no frames outstanding). max_width/max_height are the largest viewer
// viewport in device pixels; 0 means the default size and larger values are
// clamped (browser_frame_size). On detach the bridge clears a viewer holder of
// control (an agent keeps it) and reports control state.
Browser_Attach :: struct {session_id: string, max_width, max_height: int}
Browser_Detach :: struct {session_id: string}
// Cumulative: acknowledges every frame with frame_seq <= this value. The Hub
// aggregates its viewers and forwards an ack only when the newest frame_seq
// acked by any attached viewer advances, so a slow viewer never stalls the
// rest and a lost or duplicate ack cannot wedge pacing.
Browser_Frame_Ack :: struct {session_id: string, frame_seq: i64}
Browser_Holder :: struct {kind, id: string}
Browser_Control :: struct {session_id: string, holder: Browser_Holder, action: string}
// When a viewer holding control disconnects, the Hub sends release on its
// behalf. The bridge drops a viewer holder on its own when the last viewer
// detaches or the Hub connection drops, so a vanished viewer never locks the
// agent out.
// Viewer input reuses the stream input events. viewer is the Hub-assigned
// viewer ID; the bridge drops input from anyone but the controlling viewer.
Browser_Input :: struct {session_id, viewer: string, events: []Stream_Input_Event}

// ---- Bridge -> hub -------------------------------------------------------

// code is empty when ok; otherwise one of the BROWSER_CODE_* values.
Browser_Command_Result :: struct {session_id, command_id: string, ok: bool, code: string}
// Sent after a successful open and again for every live session after each
// (re)connect, followed by browser_tab_state and browser_control_state, so
// the Hub can rebuild its registry.
Browser_Session_Announce :: struct {session_id, owner, instance, backing: string}
Browser_Tab_State :: struct {
	session_id, url, title: string,
	loading, can_go_back, can_go_forward: bool,
}
Browser_Control_State :: struct {session_id: string, holder: Browser_Holder}
// x and y are normalized to the frame (0..1), like viewer pointer input.
Browser_Cursor :: struct {session_id: string, x, y: f64, kind: string}
Browser_Session_Ended :: struct {session_id, reason: string}

Browser_Message :: union {
	Browser_Open, Browser_Navigate, Browser_History, Browser_Close,
	Browser_Attach, Browser_Detach, Browser_Frame_Ack, Browser_Control, Browser_Input,
	Browser_Command_Result, Browser_Session_Announce, Browser_Tab_State,
	Browser_Control_State, Browser_Cursor, Browser_Session_Ended,
}

BROWSER_CODES :: [?]string{
	"invalid",             // malformed or disallowed request (for example a file: URL)
	"unauthorized",        // owner does not match the bridge's enrolled owner
	"not_found",           // unknown or ended session
	"duplicate",           // session_id already in use
	"limit",               // BROWSER_MAX_SESSIONS_PER_BRIDGE reached
	"browser_unavailable", // no binary, launch failed, or the port belongs to another profile
	"navigation_failed",   // Chromium rejected the navigation
	"no_history",          // back/forward with no entry in that direction
	"source_error",        // CDP failure
}

BROWSER_END_REASONS :: [?]string{
	"closed",        // a browser_close command
	"tab_closed",    // the tab was closed outside Heimdall
	"browser_exited",// the shared browser went away
	"source_error",  // CDP failure
	"instance_ended",// the owning agent instance stopped
}

// "" (absent on the wire) is a stream session.
browser_backing_valid :: proc(backing: string) -> bool {
	return backing == "" || backing == BROWSER_BACKING_STREAM || backing == BROWSER_BACKING_DESKTOP
}

browser_backing_is_desktop :: proc(backing: string) -> bool { return backing == BROWSER_BACKING_DESKTOP }

// The backing as reported to people and the session API: never empty.
browser_backing_name :: proc(backing: string) -> string {
	return BROWSER_BACKING_DESKTOP if backing == BROWSER_BACKING_DESKTOP else BROWSER_BACKING_STREAM
}

browser_code_valid :: proc(code: string) -> bool {
	for c in BROWSER_CODES do if c == code do return true
	return false
}

browser_end_reason_valid :: proc(reason: string) -> bool {
	for r in BROWSER_END_REASONS do if r == reason do return true
	return false
}

// Session IDs use the stream ID format: 32 lowercase hex characters.
browser_session_id_valid :: proc(id: string) -> bool { return stream_id_valid(id) }

@(private = "file")
browser_has_prefix_fold :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

@(private = "file")
browser_url_chars_valid :: proc(url: string) -> bool {
	if len(url) > BROWSER_MAX_URL_BYTES do return false
	for i in 0..<len(url) {
		c := url[i]
		if c <= 0x20 || c >= 0x7f do return false
	}
	return true
}

// A URL a person or agent may open: http(s) with a host, or about:blank.
// file:, chrome:, data:, javascript: and the rest are refused so a session
// cannot read the bridge's files or browser internals.
browser_url_valid :: proc(url: string) -> bool {
	if !browser_url_chars_valid(url) do return false
	if url == "about:blank" do return true
	rest: string
	if browser_has_prefix_fold(url, "https://") {
		rest = url[len("https://"):]
	} else if browser_has_prefix_fold(url, "http://") {
		rest = url[len("http://"):]
	} else {
		return false
	}
	return len(rest) > 0 && rest[0] != '/' && rest[0] != '?' && rest[0] != '#'
}

// Reported URLs may use any scheme (an error page, a data: URL) but are
// printable ASCII and bounded. The bridge sanitizes before reporting.
browser_reported_url_valid :: proc(url: string) -> bool { return browser_url_chars_valid(url) }

browser_title_valid :: proc(title: string) -> bool {
	if len(title) > BROWSER_MAX_TITLE_BYTES || !utf8.valid_string(title) do return false
	for c in title {
		if c < 0x20 || c >= 0x7f && c <= 0x9f do return false
	}
	return true
}

@(private = "file")
browser_holder_valid :: proc(h: Browser_Holder, allow_none: bool) -> bool {
	switch h.kind {
	case BROWSER_HOLDER_NONE: return allow_none && h.id == ""
	case BROWSER_HOLDER_VIEWER, BROWSER_HOLDER_AGENT: return multi_question_valid_id(h.id)
	}
	return false
}

@(private = "file")
browser_attach_dimension_valid :: proc(v: int) -> bool { return v >= 0 && v <= BROWSER_MAX_ATTACH_DIMENSION }

// The frame size limit for a viewer-reported viewport: 0 means the default,
// anything else is clamped to [BROWSER_MIN_FRAME_DIMENSION, BROWSER_MAX_*].
browser_frame_size :: proc(max_width, max_height: int) -> (width, height: int) {
	width = BROWSER_DEFAULT_WIDTH if max_width <= 0 else clamp(max_width, BROWSER_MIN_FRAME_DIMENSION, BROWSER_MAX_WIDTH)
	height = BROWSER_DEFAULT_HEIGHT if max_height <= 0 else clamp(max_height, BROWSER_MIN_FRAME_DIMENSION, BROWSER_MAX_HEIGHT)
	return
}

@(private = "file")
browser_unit :: proc(v: f64) -> bool { return v >= 0 && v <= 1 } // Also rejects NaN.

browser_message_valid :: proc(message: Browser_Message) -> bool {
	switch m in message {
	case Browser_Open:
		return browser_session_id_valid(m.session_id) && multi_question_valid_id(m.command_id) &&
			multi_question_valid_id(m.owner) && (m.instance == "" || multi_question_valid_id(m.instance)) &&
			browser_url_valid(m.url) && browser_backing_valid(m.backing)
	case Browser_Navigate:
		return browser_session_id_valid(m.session_id) && multi_question_valid_id(m.command_id) && browser_url_valid(m.url)
	case Browser_History:
		return browser_session_id_valid(m.session_id) && multi_question_valid_id(m.command_id) &&
			(m.action == BROWSER_HISTORY_BACK || m.action == BROWSER_HISTORY_FORWARD || m.action == BROWSER_HISTORY_RELOAD)
	case Browser_Close:
		return browser_session_id_valid(m.session_id) && multi_question_valid_id(m.command_id)
	case Browser_Attach:
		return browser_session_id_valid(m.session_id) && browser_attach_dimension_valid(m.max_width) &&
			browser_attach_dimension_valid(m.max_height)
	case Browser_Detach:
		return browser_session_id_valid(m.session_id)
	case Browser_Frame_Ack:
		return browser_session_id_valid(m.session_id) && m.frame_seq >= 1 && m.frame_seq <= BROWSER_MAX_FRAME_SEQ
	case Browser_Control:
		return browser_session_id_valid(m.session_id) && browser_holder_valid(m.holder, false) &&
			(m.action == BROWSER_CONTROL_TAKE || m.action == BROWSER_CONTROL_RELEASE)
	case Browser_Input:
		if !browser_session_id_valid(m.session_id) || !multi_question_valid_id(m.viewer) ||
		   len(m.events) < 1 || len(m.events) > STREAM_MAX_INPUT_EVENTS {
			return false
		}
		for event in m.events do if !stream_input_event_valid(event) do return false
		return true
	case Browser_Command_Result:
		if !browser_session_id_valid(m.session_id) || !multi_question_valid_id(m.command_id) do return false
		return m.code == "" if m.ok else browser_code_valid(m.code)
	case Browser_Session_Announce:
		return browser_session_id_valid(m.session_id) && multi_question_valid_id(m.owner) &&
			(m.instance == "" || multi_question_valid_id(m.instance)) && browser_backing_valid(m.backing)
	case Browser_Tab_State:
		return browser_session_id_valid(m.session_id) && browser_reported_url_valid(m.url) && browser_title_valid(m.title)
	case Browser_Control_State:
		return browser_session_id_valid(m.session_id) && browser_holder_valid(m.holder, true)
	case Browser_Cursor:
		return browser_session_id_valid(m.session_id) && browser_unit(m.x) && browser_unit(m.y) &&
			(m.kind == BROWSER_CURSOR_MOVE || m.kind == BROWSER_CURSOR_CLICK)
	case Browser_Session_Ended:
		return browser_session_id_valid(m.session_id) && browser_end_reason_valid(m.reason)
	}
	return false
}

browser_message_type :: proc(message: Browser_Message) -> string {
	switch _ in message {
	case Browser_Open: return "browser_open"
	case Browser_Navigate: return "browser_navigate"
	case Browser_History: return "browser_history"
	case Browser_Close: return "browser_close"
	case Browser_Attach: return "browser_attach"
	case Browser_Detach: return "browser_detach"
	case Browser_Frame_Ack: return "browser_frame_ack"
	case Browser_Control: return "browser_control"
	case Browser_Input: return "browser_input"
	case Browser_Command_Result: return "browser_command_result"
	case Browser_Session_Announce: return "browser_session_announce"
	case Browser_Tab_State: return "browser_tab_state"
	case Browser_Control_State: return "browser_control_state"
	case Browser_Cursor: return "browser_cursor"
	case Browser_Session_Ended: return "browser_session_ended"
	}
	return ""
}

@(private = "file")
browser_marshal :: proc(kind: string, payload: $T, allocator := context.allocator) -> []byte {
	out, err := json.marshal(struct {type: string, protocol_version: int, payload: T}{
		kind, BROWSER_PROTOCOL_VERSION, payload,
	}, allocator = allocator)
	if err != nil do return nil
	return out
}

@(private = "file")
browser_encode_input :: proc(m: Browser_Input, allocator := context.allocator) -> []byte {
	events := make(json.Array, 0, len(m.events))
	defer delete(events)
	defer for event in events do delete(event.(json.Object))
	for event in m.events do append(&events, stream_input_event_object(event))
	payload := json.Object{"session_id" = m.session_id, "viewer" = m.viewer, "events" = events}
	defer delete(payload)
	envelope := json.Object{"type" = "browser_input", "protocol_version" = i64(BROWSER_PROTOCOL_VERSION), "payload" = payload}
	defer delete(envelope)
	raw, err := json.unparse(envelope, {spec = .JSON}, allocator)
	if err != nil do return nil
	return transmute([]byte)raw
}

// Caller owns the result. Nil denotes an invalid message.
browser_encode :: proc(message: Browser_Message, allocator := context.allocator) -> []byte {
	if !browser_message_valid(message) do return nil
	kind := browser_message_type(message)
	switch m in message {
	case Browser_Open:
		if browser_backing_is_desktop(m.backing) do return browser_marshal(kind, m, allocator)
		return browser_marshal(kind, struct {session_id, command_id, owner, instance, url: string}{
			m.session_id, m.command_id, m.owner, m.instance, m.url,
		}, allocator)
	case Browser_Navigate: return browser_marshal(kind, m, allocator)
	case Browser_History: return browser_marshal(kind, m, allocator)
	case Browser_Close: return browser_marshal(kind, m, allocator)
	case Browser_Attach: return browser_marshal(kind, m, allocator)
	case Browser_Detach: return browser_marshal(kind, m, allocator)
	case Browser_Frame_Ack: return browser_marshal(kind, m, allocator)
	case Browser_Control: return browser_marshal(kind, m, allocator)
	case Browser_Input: return browser_encode_input(m, allocator)
	case Browser_Command_Result: return browser_marshal(kind, m, allocator)
	case Browser_Session_Announce:
		if browser_backing_is_desktop(m.backing) do return browser_marshal(kind, m, allocator)
		return browser_marshal(kind, struct {session_id, owner, instance: string}{m.session_id, m.owner, m.instance}, allocator)
	case Browser_Tab_State: return browser_marshal(kind, m, allocator)
	case Browser_Control_State: return browser_marshal(kind, m, allocator)
	case Browser_Cursor: return browser_marshal(kind, m, allocator)
	case Browser_Session_Ended: return browser_marshal(kind, m, allocator)
	}
	return nil
}

// Map parsing collapses duplicate members and ignores numeric conversion
// failures, so count members and check numbers lexically.
@(private)
browser_members_valid :: proc(raw: string, expected: int) -> bool {
	t := json.make_tokenizer(raw, .JSON, true)
	count := 0
	for {
		tok, err := json.get_token(&t)
		if err == .EOF do return count == expected
		if err != nil do return false
		#partial switch tok.kind {
		case .Colon: count += 1
		case .Integer:
			// The largest valid integer is BROWSER_MAX_FRAME_SEQ (16 digits).
			if len(tok.text) > 16 do return false
		case .Float:
			if _, ok := strconv.parse_f64(tok.text); !ok do return false
		}
	}
}

@(private)
browser_keys :: proc(o: json.Object, keys: ..string) -> bool {
	if len(o) != len(keys) do return false
	for k in keys do if k not_in o do return false
	return true
}

@(private)
browser_str :: proc(o: json.Object, key: string, out: ^string) -> bool {
	s, ok := o[key].(json.String)
	out^ = string(s)
	return ok
}

@(private)
browser_bool :: proc(o: json.Object, key: string, out: ^bool) -> bool {
	b, ok := o[key].(json.Boolean)
	out^ = bool(b)
	return ok
}

// The optional backing member: absent is stream; present must be desktop (a
// stream session never carries it, so "stream" on the wire is refused too).
@(private = "file")
browser_backing_parse :: proc(o: json.Object, out: ^string) -> (present, ok: bool) {
	if "backing" not_in o {
		out^ = BROWSER_BACKING_STREAM
		return false, true
	}
	if !browser_str(o, "backing", out) || out^ != BROWSER_BACKING_DESKTOP do return true, false
	return true, true
}

@(private = "file")
browser_holder_parse :: proc(v: json.Value) -> (Browser_Holder, bool) {
	o, ok := v.(json.Object)
	h: Browser_Holder
	if !ok || !browser_keys(o, "kind", "id") || !browser_str(o, "kind", &h.kind) || !browser_str(o, "id", &h.id) {
		return {}, false
	}
	return h, true
}

// Use a temporary/arena allocator: decoded strings and slices borrow from it.
browser_decode :: proc(raw: string, allocator := context.temp_allocator) -> (Browser_Message, bool) {
	limit := BROWSER_MAX_INPUT_BYTES if strings.contains(raw, `"browser_input"`) else BROWSER_MAX_MESSAGE_BYTES
	// The core tokenizer treats a raw NUL as end-of-input.
	if len(raw) > limit || strings.contains(raw, "\x00") do return nil, false
	o, ok := secure_form_object(raw, limit, allocator)
	if !ok || !browser_keys(o, "type", "protocol_version", "payload") do return nil, false
	version, v_ok := o["protocol_version"].(json.Integer)
	p, p_ok := o["payload"].(json.Object)
	kind, k_ok := o["type"].(json.String)
	if !v_ok || version != BROWSER_PROTOCOL_VERSION || !p_ok || !k_ok do return nil, false
	members := 3 + len(p)
	message: Browser_Message
	valid := false
	switch string(kind) {
	case "browser_open":
		m: Browser_Open
		has_backing, backing_ok := browser_backing_parse(p, &m.backing)
		valid = backing_ok && (browser_keys(p, "session_id", "command_id", "owner", "instance", "url", "backing") if has_backing else
				browser_keys(p, "session_id", "command_id", "owner", "instance", "url")) &&
			browser_str(p, "session_id", &m.session_id) && browser_str(p, "command_id", &m.command_id) &&
			browser_str(p, "owner", &m.owner) && browser_str(p, "instance", &m.instance) && browser_str(p, "url", &m.url)
		message = m
	case "browser_navigate":
		m: Browser_Navigate
		valid = browser_keys(p, "session_id", "command_id", "url") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "command_id", &m.command_id) && browser_str(p, "url", &m.url)
		message = m
	case "browser_history":
		m: Browser_History
		valid = browser_keys(p, "session_id", "command_id", "action") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "command_id", &m.command_id) && browser_str(p, "action", &m.action)
		message = m
	case "browser_close":
		m: Browser_Close
		valid = browser_keys(p, "session_id", "command_id") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "command_id", &m.command_id)
		message = m
	case "browser_attach":
		m: Browser_Attach
		w, w_ok := p["max_width"].(json.Integer)
		h, h_ok := p["max_height"].(json.Integer)
		m.max_width, m.max_height = int(w), int(h)
		valid = browser_keys(p, "session_id", "max_width", "max_height") && browser_str(p, "session_id", &m.session_id) &&
			w_ok && h_ok
		message = m
	case "browser_detach":
		m: Browser_Detach
		valid = browser_keys(p, "session_id") && browser_str(p, "session_id", &m.session_id)
		message = m
	case "browser_frame_ack":
		m: Browser_Frame_Ack
		seq, seq_ok := p["frame_seq"].(json.Integer)
		m.frame_seq = i64(seq)
		valid = browser_keys(p, "session_id", "frame_seq") && browser_str(p, "session_id", &m.session_id) && seq_ok
		message = m
	case "browser_control":
		m: Browser_Control
		holder_ok: bool
		m.holder, holder_ok = browser_holder_parse(p["holder"])
		valid = browser_keys(p, "session_id", "holder", "action") && browser_str(p, "session_id", &m.session_id) &&
			holder_ok && browser_str(p, "action", &m.action)
		members += 2
		message = m
	case "browser_input":
		m: Browser_Input
		rows, rows_ok := p["events"].(json.Array)
		valid = browser_keys(p, "session_id", "viewer", "events") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "viewer", &m.viewer) && rows_ok && len(rows) >= 1 && len(rows) <= STREAM_MAX_INPUT_EVENTS
		if valid {
			events := make([]Stream_Input_Event, len(rows), allocator)
			for row, i in rows {
				event, e_ok := row.(json.Object)
				if !e_ok { valid = false; break }
				decoded, d_ok := stream_input_parse_event(event)
				if !d_ok { valid = false; break }
				events[i] = decoded
				members += len(event)
			}
			m.events = events
		}
		message = m
	case "browser_command_result":
		m: Browser_Command_Result
		valid = browser_keys(p, "session_id", "command_id", "ok", "code") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "command_id", &m.command_id) && browser_bool(p, "ok", &m.ok) && browser_str(p, "code", &m.code)
		message = m
	case "browser_session_announce":
		m: Browser_Session_Announce
		has_backing, backing_ok := browser_backing_parse(p, &m.backing)
		valid = backing_ok && (browser_keys(p, "session_id", "owner", "instance", "backing") if has_backing else
				browser_keys(p, "session_id", "owner", "instance")) && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "owner", &m.owner) && browser_str(p, "instance", &m.instance)
		message = m
	case "browser_tab_state":
		m: Browser_Tab_State
		valid = browser_keys(p, "session_id", "url", "title", "loading", "can_go_back", "can_go_forward") &&
			browser_str(p, "session_id", &m.session_id) && browser_str(p, "url", &m.url) &&
			browser_str(p, "title", &m.title) && browser_bool(p, "loading", &m.loading) &&
			browser_bool(p, "can_go_back", &m.can_go_back) && browser_bool(p, "can_go_forward", &m.can_go_forward)
		message = m
	case "browser_control_state":
		m: Browser_Control_State
		holder_ok: bool
		m.holder, holder_ok = browser_holder_parse(p["holder"])
		valid = browser_keys(p, "session_id", "holder") && browser_str(p, "session_id", &m.session_id) && holder_ok
		members += 2
		message = m
	case "browser_cursor":
		m: Browser_Cursor
		x_ok, y_ok: bool
		m.x, x_ok = stream_input_number(p["x"])
		m.y, y_ok = stream_input_number(p["y"])
		valid = browser_keys(p, "session_id", "x", "y", "kind") && browser_str(p, "session_id", &m.session_id) &&
			x_ok && y_ok && browser_str(p, "kind", &m.kind)
		message = m
	case "browser_session_ended":
		m: Browser_Session_Ended
		valid = browser_keys(p, "session_id", "reason") && browser_str(p, "session_id", &m.session_id) &&
			browser_str(p, "reason", &m.reason)
		message = m
	}
	if !valid || !browser_message_valid(message) || !browser_members_valid(raw, members) do return nil, false
	return message, true
}

// ---- Control arbitration -------------------------------------------------

// One controller at a time. A person (viewer) taking control always succeeds
// and preempts the agent or another viewer. An agent takes control only when
// nobody holds it (or it already does), so it never preempts a person.
// Release succeeds only for the current holder. Reads (frames, tab state)
// never need control. Returns the new state and whether the request applied.
browser_control_apply :: proc(current: Browser_Holder, request: Browser_Control) -> (Browser_Holder, bool) {
	if !browser_holder_valid(request.holder, false) do return current, false
	switch request.action {
	case BROWSER_CONTROL_TAKE:
		if request.holder.kind == BROWSER_HOLDER_VIEWER do return request.holder, true
		if current.kind == BROWSER_HOLDER_NONE || current.kind == "" || current == request.holder do return request.holder, true
	case BROWSER_CONTROL_RELEASE:
		if current == request.holder do return {BROWSER_HOLDER_NONE, ""}, true
	}
	return current, false
}

// How a given viewer sees the control state: you, another-viewer, agent or unclaimed.
browser_control_view :: proc(state: Browser_Holder, viewer: string) -> string {
	switch state.kind {
	case BROWSER_HOLDER_VIEWER:
		return BROWSER_CONTROL_VIEW_YOU if viewer != "" && state.id == viewer else BROWSER_CONTROL_VIEW_ANOTHER_VIEWER
	case BROWSER_HOLDER_AGENT:
		return BROWSER_CONTROL_VIEW_AGENT
	}
	return BROWSER_CONTROL_VIEW_UNCLAIMED
}

// Viewer input is dispatched only for the viewer holding control.
browser_input_allowed :: proc(state: Browser_Holder, viewer: string) -> bool {
	return state.kind == BROWSER_HOLDER_VIEWER && viewer != "" && state.id == viewer
}

// ---- Frames --------------------------------------------------------------

// Frames use the Stream_Piece layout under BROWSER_WIRE_KIND_FRAME, with the
// session ID in the ID slot. frame_seq starts at 1, increases by one per
// frame and stays <= BROWSER_MAX_FRAME_SEQ; viewers ack whole frames.
browser_encode_frame_piece :: proc(p: Stream_Piece, allocator := context.allocator) -> []byte {
	if p.frame_seq < 1 || p.frame_seq > u64(BROWSER_MAX_FRAME_SEQ) do return nil
	return stream_encode_piece_kind(p, BROWSER_WIRE_KIND_FRAME, allocator)
}

// Decoded strings and bytes borrow from the input frame.
browser_decode_frame_piece :: proc(frame: []byte) -> (Stream_Piece, bool) {
	p, ok := stream_decode_piece_kind(frame, BROWSER_WIRE_KIND_FRAME)
	if !ok || p.frame_seq < 1 || p.frame_seq > u64(BROWSER_MAX_FRAME_SEQ) do return {}, false
	return p, true
}
