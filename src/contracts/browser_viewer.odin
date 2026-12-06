package contracts

import "core:encoding/json"
import "core:strings"

// Shared browser: the viewer WebSocket between the Heimdall UI and the Hub
// (GET /api/v1/browser/sessions/{id}/view). See docs/shared-browser.md.
//
// Text messages use the browser_* envelope
//   {"type": "browser_viewer_*", "protocol_version": 1, "payload": {...}}
// with exactly the listed payload members. Frames reach the viewer as binary
// BROWSER_WIRE_KIND_FRAME pieces (the bridge's layout, unchanged) and are
// acknowledged with browser_viewer_ack. The Hub also forwards
// browser_tab_state and browser_cursor to viewers unchanged.

BROWSER_VIEWER_MAX_MESSAGE_BYTES :: BROWSER_MAX_INPUT_BYTES
// Optional viewer-chosen reference echoed in a command result. Empty for none.
BROWSER_VIEWER_MAX_REF_BYTES :: 64

// Why a viewer's session ended: the bridge's reasons plus Hub-side ones.
BROWSER_VIEWER_END_BRIDGE_OFFLINE :: "bridge_offline" // the bridge connection went away
BROWSER_VIEWER_END_NOT_FOUND :: "not_found"           // the session is unknown or already gone

// Commands a viewer result refers to.
BROWSER_VIEWER_COMMAND_NAVIGATE :: "navigate"
BROWSER_VIEWER_COMMAND_HISTORY :: "history"

// Hub-only result codes added to BROWSER_CODES for viewer commands.
BROWSER_VIEWER_CODE_TIMEOUT :: "timeout"             // the bridge did not answer in time
BROWSER_VIEWER_CODE_BRIDGE_OFFLINE :: "bridge_offline" // the command could not reach the bridge
BROWSER_VIEWER_CODE_BUSY :: "busy"                   // too many commands outstanding

// ---- Viewer -> hub -------------------------------------------------------

// Cumulative: the viewer drew every frame up to frame_seq.
Browser_Viewer_Ack :: struct {frame_seq: i64}
// Pointer, wheel, key and text events with normalized coordinates. The Hub
// forwards them only while this viewer holds control.
Browser_Viewer_Input :: struct {events: []Stream_Input_Event}
// take or release.
Browser_Viewer_Control :: struct {action: string}
Browser_Viewer_Navigate :: struct {ref, url: string}
// back, forward or reload.
Browser_Viewer_History :: struct {ref, action: string}
// The viewer's drawing size in device pixels (0 for the default) and whether
// it is visible. A hidden viewer receives no frames; when every viewer is
// hidden the bridge stops capturing.
Browser_Viewer_Viewport :: struct {max_width, max_height: int, visible: bool}

Browser_Viewer_Request :: union {
	Browser_Viewer_Ack, Browser_Viewer_Input, Browser_Viewer_Control,
	Browser_Viewer_Navigate, Browser_Viewer_History, Browser_Viewer_Viewport,
}

// ---- Hub -> viewer -------------------------------------------------------

// First message on the socket. viewer is the Hub-assigned viewer ID that
// control states refer to; instance names the agent of an agent's session.
// backing is stream or desktop (browser_backing_name): a desktop session's
// page is shown by the desktop app's webview, and no frames follow.
Browser_Viewer_Hello :: struct {session_id, viewer, bridge_id, instance, backing: string}
// control is one of the BROWSER_CONTROL_VIEW_* values for this viewer.
Browser_Viewer_Control_State :: struct {control: string}
// The outcome of this viewer's navigate or history request. code is empty
// when ok, otherwise a BROWSER_CODES value or a BROWSER_VIEWER_CODE_* value.
Browser_Viewer_Result :: struct {ref, command: string, ok: bool, code: string}
// Last message before the Hub closes the socket.
Browser_Viewer_Ended :: struct {reason: string}

browser_viewer_ref_valid :: proc(ref: string) -> bool {
	return ref == "" || len(ref) <= BROWSER_VIEWER_MAX_REF_BYTES && multi_question_valid_id(ref)
}

browser_viewer_request_valid :: proc(request: Browser_Viewer_Request) -> bool {
	switch m in request {
	case Browser_Viewer_Ack:
		return m.frame_seq >= 1 && m.frame_seq <= BROWSER_MAX_FRAME_SEQ
	case Browser_Viewer_Input:
		if len(m.events) < 1 || len(m.events) > STREAM_MAX_INPUT_EVENTS do return false
		for event in m.events do if !stream_input_event_valid(event) do return false
		return true
	case Browser_Viewer_Control:
		return m.action == BROWSER_CONTROL_TAKE || m.action == BROWSER_CONTROL_RELEASE
	case Browser_Viewer_Navigate:
		return browser_viewer_ref_valid(m.ref) && browser_url_valid(m.url)
	case Browser_Viewer_History:
		return browser_viewer_ref_valid(m.ref) &&
			(m.action == BROWSER_HISTORY_BACK || m.action == BROWSER_HISTORY_FORWARD || m.action == BROWSER_HISTORY_RELOAD)
	case Browser_Viewer_Viewport:
		return m.max_width >= 0 && m.max_width <= BROWSER_MAX_ATTACH_DIMENSION &&
			m.max_height >= 0 && m.max_height <= BROWSER_MAX_ATTACH_DIMENSION
	}
	return false
}

@(private = "file")
browser_viewer_int :: proc(o: json.Object, key: string, out: ^int) -> bool {
	v, ok := o[key].(json.Integer)
	out^ = int(v)
	return ok
}

// Use a temporary/arena allocator: decoded strings and slices borrow from it.
browser_viewer_decode :: proc(raw: string, allocator := context.temp_allocator) -> (Browser_Viewer_Request, bool) {
	limit := BROWSER_VIEWER_MAX_MESSAGE_BYTES if strings.contains(raw, `"browser_viewer_input"`) else BROWSER_MAX_MESSAGE_BYTES
	if len(raw) > limit || strings.contains(raw, "\x00") do return nil, false
	o, ok := secure_form_object(raw, limit, allocator)
	if !ok || !browser_keys(o, "type", "protocol_version", "payload") do return nil, false
	version, v_ok := o["protocol_version"].(json.Integer)
	p, p_ok := o["payload"].(json.Object)
	kind, k_ok := o["type"].(json.String)
	if !v_ok || version != BROWSER_PROTOCOL_VERSION || !p_ok || !k_ok do return nil, false
	members := 3 + len(p)
	request: Browser_Viewer_Request
	valid := false
	switch string(kind) {
	case "browser_viewer_ack":
		m: Browser_Viewer_Ack
		seq, seq_ok := p["frame_seq"].(json.Integer)
		m.frame_seq = i64(seq)
		valid = browser_keys(p, "frame_seq") && seq_ok
		request = m
	case "browser_viewer_input":
		m: Browser_Viewer_Input
		rows, rows_ok := p["events"].(json.Array)
		valid = browser_keys(p, "events") && rows_ok && len(rows) >= 1 && len(rows) <= STREAM_MAX_INPUT_EVENTS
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
		request = m
	case "browser_viewer_control":
		m: Browser_Viewer_Control
		valid = browser_keys(p, "action") && browser_str(p, "action", &m.action)
		request = m
	case "browser_viewer_navigate":
		m: Browser_Viewer_Navigate
		valid = browser_keys(p, "ref", "url") && browser_str(p, "ref", &m.ref) && browser_str(p, "url", &m.url)
		request = m
	case "browser_viewer_history":
		m: Browser_Viewer_History
		valid = browser_keys(p, "ref", "action") && browser_str(p, "ref", &m.ref) && browser_str(p, "action", &m.action)
		request = m
	case "browser_viewer_viewport":
		m: Browser_Viewer_Viewport
		valid = browser_keys(p, "max_width", "max_height", "visible") && browser_viewer_int(p, "max_width", &m.max_width) &&
			browser_viewer_int(p, "max_height", &m.max_height) && browser_bool(p, "visible", &m.visible)
		request = m
	}
	if !valid || !browser_viewer_request_valid(request) || !browser_members_valid(raw, members) do return nil, false
	return request, true
}

@(private = "file")
browser_viewer_marshal :: proc(kind: string, payload: $T, allocator := context.allocator) -> []byte {
	out, err := json.marshal(struct {type: string, protocol_version: int, payload: T}{
		kind, BROWSER_PROTOCOL_VERSION, payload,
	}, allocator = allocator)
	if err != nil do return nil
	return out
}

// Hub -> viewer encoders. Caller owns the result.
browser_viewer_encode_hello :: proc(m: Browser_Viewer_Hello, allocator := context.allocator) -> []byte {
	return browser_viewer_marshal("browser_viewer_hello", m, allocator)
}

browser_viewer_encode_control_state :: proc(m: Browser_Viewer_Control_State, allocator := context.allocator) -> []byte {
	return browser_viewer_marshal("browser_viewer_control_state", m, allocator)
}

browser_viewer_encode_result :: proc(m: Browser_Viewer_Result, allocator := context.allocator) -> []byte {
	return browser_viewer_marshal("browser_viewer_result", m, allocator)
}

browser_viewer_encode_ended :: proc(m: Browser_Viewer_Ended, allocator := context.allocator) -> []byte {
	return browser_viewer_marshal("browser_viewer_ended", m, allocator)
}
