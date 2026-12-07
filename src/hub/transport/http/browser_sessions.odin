package http

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:mem/virtual"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import browser "odin_test:hub/service/browser"
import bridge_service "odin_test:hub/service/bridge"
import placement "odin_test:hub/service/placement"
import project "odin_test:hub/service/project"
import budget "odin_test:lib/budget"
import ws "odin_test:lib/ws"

// Shared-browser session API (docs/shared-browser.md, "Hub session API").
// People list their bridges and browser sessions, open a session on a bridge
// with a URL, close it, and watch and use it over the viewer WebSocket. The
// Hub keeps session state in hub/service/browser and relays between the
// viewer and the bridge that owns the tab; it never touches the tab itself.
//
//   GET    /api/v1/browser/bridges              bridges that can host sessions
//   GET    /api/v1/browser/sessions             the caller's sessions
//   POST   /api/v1/browser/sessions             {bridge_id, url} -> session
//   GET    /api/v1/browser/sessions/{id}        one session
//   DELETE /api/v1/browser/sessions/{id}        close the session and its tab
//   GET    /api/v1/browser/sessions/{id}/view   viewer WebSocket (ws ticket)
//   GET    /api/v1/browser/sessions/{id}/secure-forms
//                                               pending secure forms of the agent sharing the tab

BROWSER_API_PATH :: "/api/v1/browser"
BROWSER_SESSIONS_PATH :: BROWSER_API_PATH + "/sessions"
// How long a request waits between checks for its command result.
BROWSER_COMMAND_POLL :: 250 * time.Millisecond
// Viewer input messages forwarded per viewer per second; more are dropped.
BROWSER_VIEWER_INPUT_PER_SECOND :: 120
// Input a viewer sends right after asking for control is forwarded while the
// bridge's control state catches up (the bridge still enforces control).
BROWSER_VIEWER_TAKE_GRACE :: 2 * time.Second
// Events per browser_input message to the bridge, so each stays small.
BROWSER_INPUT_EVENTS_PER_MESSAGE :: 8

// A random lowercase hex ID of n bytes (2n characters).
browser_random_hex :: proc(n: int, allocator := context.temp_allocator) -> string {
	raw: [16]byte
	crypto.rand_bytes(raw[:n])
	return string(hex.encode(raw[:n], allocator))
}

@(private = "file")
browser_no_store_error :: proc(req: Request, code: domain.Error_Code, message: string) -> Response {
	return secure_form_no_store(respond_error(domain.domain_error(code, message), req.request_id))
}

@(private = "file")
browser_auth :: proc(h: ^Bridge_Handlers, req: Request) -> (contracts.Auth_Context, bool, Response) {
	auth, ok, refused := require_auth(h.auth, req)
	if !ok do return {}, false, secure_form_no_store(refused)
	if !contracts.is_interactive_browser_auth(auth) do return {}, false, browser_no_store_error(req, .Forbidden, "owner authentication required")
	return auth, true, {}
}

// The HTTP error for a bridge result code or a Hub-side failure.
browser_code_error :: proc(req: Request, code: string) -> Response {
	switch code {
	case "invalid": return browser_no_store_error(req, .Validation_Failed, "invalid: the bridge refused the request")
	case "unauthorized": return browser_no_store_error(req, .Forbidden, "unauthorized: the bridge belongs to another owner")
	case "not_found": return browser_no_store_error(req, .Not_Found, "not_found: browser session not found")
	case "duplicate": return browser_no_store_error(req, .Conflict, "duplicate: browser session already exists")
	case "limit": return browser_no_store_error(req, .Conflict, "limit: browser session limit reached on this bridge")
	case "browser_unavailable": return browser_no_store_error(req, .Provider_Unavailable, "browser_unavailable: the bridge could not start its shared browser")
	case "navigation_failed": return browser_no_store_error(req, .Unprocessable_Entity, "navigation_failed: the browser could not open the URL")
	case "no_history": return browser_no_store_error(req, .Conflict, "no_history: no history entry in that direction")
	case contracts.BROWSER_VIEWER_CODE_TIMEOUT: return browser_no_store_error(req, .Bridge_Timeout, "timeout: the bridge did not answer in time")
	case contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE: return browser_no_store_error(req, .Bridge_Offline, "bridge_offline: the bridge is not connected")
	case contracts.BROWSER_VIEWER_CODE_BUSY: return browser_no_store_error(req, .Rate_Limited, "busy: too many browser commands in progress")
	}
	return browser_no_store_error(req, .Provider_Unavailable, "source_error: the shared browser failed")
}

@(private = "file")
browser_begin_error :: proc(req: Request, err: browser.Begin_Error) -> Response {
	switch err {
	case .None:
	case .Not_Found: return browser_code_error(req, "not_found")
	case .Bridge_Limit: return browser_code_error(req, "limit")
	case .User_Limit: return browser_no_store_error(req, .Conflict, "limit: you have the most browser sessions allowed")
	case .Busy: return browser_code_error(req, contracts.BROWSER_VIEWER_CODE_BUSY)
	case .Duplicate: return browser_code_error(req, "duplicate")
	}
	return browser_code_error(req, "source_error")
}

// The live connection generation of owner's bridge, or 0 when it is offline
// or belongs to someone else.
browser_bridge_generation :: proc(h: ^Bridge_Handlers, owner, bridge: string) -> int {
	c := project.bridge_runtime_connection_acquire(h.bridge_runtime_registry, bridge)
	if c == nil do return 0
	defer project.bridge_runtime_connection_release(h.bridge_runtime_registry, c)
	if c.owner_id != owner || sync.atomic_load(&c.retired) do return 0
	return c.generation
}

// Waits (Registry.mu held) until command_id has a result or times out.
@(private = "file")
browser_wait_locked :: proc(h: ^Bridge_Handlers, command_id: string) -> browser.Command_Outcome {
	for {
		out, finished, gone := browser.command_take(&h.browser_frames, command_id, time.tick_now(), allocator = context.temp_allocator)
		if finished do return out
		if gone do return {ok = false, code = contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE}
		_ = sync.cond_wait_with_timeout(&h.browser_frames.changed, &h.browser_frames.mu, BROWSER_COMMAND_POLL)
	}
}

browser_wait :: proc(h: ^Bridge_Handlers, command_id: string) -> browser.Command_Outcome {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	defer sync.unlock(&h.browser_frames.mu)
	return browser_wait_locked(h, command_id)
}

Browser_Bridge_View :: struct {
	bridge_id, label: string,
	machine_os: string, // as the bridge enrolled it (ODIN_OS: "Linux", "Darwin", "Windows"); "" when unknown
	online: bool,    // connected now
	supported: bool, // the bridge advertises browser sessions
	desktop: bool,   // and desktop-backed sessions (backing "desktop")
	sessions: int,   // the caller's live sessions on it
}

browser_bridges_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	items := make([dynamic]Browser_Bridge_View, context.temp_allocator)
	if h.bridges != nil {
		bridges, err := bridge_service.list_bridges(h.bridges, auth)
		if err.code != .None do return secure_form_no_store(respond_error(err, req.request_id))
		for b in bridges {
			if b.revoked_at != "" || b.status == .Revoked do continue
			label := b.label if b.label != "" else b.machine_hostname
			append(&items, Browser_Bridge_View{
				bridge_id = b.bridge_id, label = label, machine_os = b.machine_os,
				online = browser_bridge_generation(h, auth.user_id, b.bridge_id) != 0,
				supported = placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_BROWSER_SESSION_V1),
				desktop = placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_BROWSER_DESKTOP_V1),
			})
		}
	}
	sync.lock(&h.browser_frames.mu)
	sessions := browser.list_owner(&h.browser_frames, auth.user_id)
	sync.unlock(&h.browser_frames.mu)
	for s in sessions {
		for &item in items do if item.bridge_id == s.bridge_id do item.sessions += 1
	}
	return secure_form_no_store(respond_success_typed(items[:], req.request_id, ""))
}

browser_sessions_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	sync.lock(&h.browser_frames.mu)
	sessions := browser.list_owner(&h.browser_frames, auth.user_id)
	sync.unlock(&h.browser_frames.mu)
	return secure_form_no_store(respond_success_typed(sessions[:], req.request_id, ""))
}

// backing is optional: stream (the default) or desktop. A desktop session's
// page is a webview of the Heimdall desktop app on the bridge's machine, so
// only that app asks for one; the bridge refuses it (browser_unavailable)
// when no desktop app has registered with it.
Browser_Open_Request :: struct {bridge_id, url, backing: string}

browser_sessions_open_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	input: Browser_Open_Request
	if len(req.body) > contracts.BROWSER_MAX_MESSAGE_BYTES || json.unmarshal_string(req.body, &input, .JSON, context.temp_allocator) != nil {
		return browser_no_store_error(req, .Validation_Failed, "invalid browser session request")
	}
	if input.bridge_id == "" || !contracts.multi_question_valid_id(input.bridge_id) {
		return browser_no_store_error(req, .Validation_Failed, "bridge_id is required")
	}
	if !contracts.browser_url_valid(input.url) {
		return browser_no_store_error(req, .Validation_Failed, "url must be http(s) with a host, or about:blank")
	}
	if !contracts.browser_backing_valid(input.backing) {
		return browser_no_store_error(req, .Validation_Failed, "backing must be stream or desktop")
	}
	desktop := contracts.browser_backing_is_desktop(input.backing)
	backing := contracts.BROWSER_BACKING_DESKTOP if desktop else ""
	if h.bridges != nil {
		b, found, err := bridge_service.get_bridge(h.bridges, auth, input.bridge_id)
		if err.code != .None && err.code != .Not_Found do return secure_form_no_store(respond_error(err, req.request_id))
		if !found || string(b.owner_user_id) != auth.user_id do return browser_no_store_error(req, .Not_Found, "bridge not found")
		if !placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_BROWSER_SESSION_V1) {
			return browser_no_store_error(req, .Conflict, "bridge_too_old: update the bridge to use the shared browser")
		}
		if desktop && !placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_BROWSER_DESKTOP_V1) {
			return browser_no_store_error(req, .Conflict, "bridge_too_old: update the bridge to use desktop browser tabs")
		}
	}
	generation := browser_bridge_generation(h, auth.user_id, input.bridge_id)
	if generation == 0 do return browser_code_error(req, contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE)

	session_id, command_id := browser_random_hex(16), strings.concatenate({"cmd_", browser_random_hex(12)}, context.temp_allocator)
	{
		context.allocator = runtime.heap_allocator() // Registry entries outlive the request.
		sync.lock(&h.browser_frames.mu)
		browser.pending_expire(&h.browser_frames, time.tick_now())
		err := browser.open_begin(&h.browser_frames, session_id, command_id, auth.user_id, input.bridge_id, generation, time.tick_now(), backing)
		sync.unlock(&h.browser_frames.mu)
		if err != .None do return browser_begin_error(req, err)
	}
	sent := browser_send_to_bridge(h, input.bridge_id, generation, contracts.Browser_Open{session_id, command_id, auth.user_id, "", input.url, backing})
	if !sent {
		context.allocator = runtime.heap_allocator()
		sync.lock(&h.browser_frames.mu)
		browser.command_cancel(&h.browser_frames, command_id)
		sync.unlock(&h.browser_frames.mu)
		return browser_code_error(req, contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE)
	}
	out := browser_wait(h, command_id)
	if !out.ok {
		// A late open would leave a tab nobody tracks: close it if it appears.
		if out.code == contracts.BROWSER_VIEWER_CODE_TIMEOUT {
			_ = browser_send_to_bridge(h, input.bridge_id, generation, contracts.Browser_Close{session_id, strings.concatenate({"cmd_", browser_random_hex(12)}, context.temp_allocator)})
		}
		return browser_code_error(req, out.code)
	}
	sync.lock(&h.browser_frames.mu)
	view: browser.Session_View
	r := browser.lookup_owner(&h.browser_frames, session_id, auth.user_id)
	if r != nil do view = browser.session_view(r)
	sync.unlock(&h.browser_frames.mu)
	if r == nil do return browser_code_error(req, "not_found") // Ended straight away.
	if view.url == "" do view.url = input.url // Tab state follows the result.
	return secure_form_no_store(respond_success_typed(view, req.request_id, "", 201))
}

// The session ID of /api/v1/browser/sessions/{id}[suffix], or "".
@(private = "file")
browser_path_session :: proc(path, suffix: string) -> string {
	id := path_part(path, 5)
	if !contracts.browser_session_id_valid(id) || path != strings.concatenate({BROWSER_SESSIONS_PATH, "/", id, suffix}, context.temp_allocator) do return ""
	return id
}

browser_session_get_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	id := browser_path_session(req.path, "")
	if id == "" do return browser_code_error(req, "not_found")
	sync.lock(&h.browser_frames.mu)
	view: browser.Session_View
	r := browser.lookup_owner(&h.browser_frames, id, auth.user_id)
	if r != nil do view = browser.session_view(r)
	sync.unlock(&h.browser_frames.mu)
	if r == nil do return browser_code_error(req, "not_found")
	return secure_form_no_store(respond_success_typed(view, req.request_id, ""))
}

// The pending secure forms of the agent instance whose tab the session shows
// (a tab shared with `ham-ctl stream share`), so a person watching it can fill
// in a password without typing it into the page. A person's own session has
// no instance and no forms. Same scoping as the stream route
// (stream_secure_forms_handler): owner, bridge and instance must all match.
browser_session_secure_forms_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	origin := header_value(req.headers, "Origin")
	csrf_ok, _ := csrf_decide(req.method, req.headers, h.auth.web.ui_origin, false)
	if !csrf_ok || (origin != "" && !csrf_origin_equal(origin, h.auth.web.ui_origin)) {
		return browser_no_store_error(req, .Forbidden, "same-origin request required")
	}
	id := browser_path_session(req.path, "/secure-forms")
	if id == "" do return browser_code_error(req, "not_found")
	bridge, instance: string
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, id, auth.user_id)
	if r != nil do bridge, instance = strings.clone(r.bridge, context.temp_allocator), strings.clone(r.instance, context.temp_allocator)
	sync.unlock(&h.browser_frames.mu)
	if r == nil do return browser_code_error(req, "not_found")
	// Never nest the browser and form routing mutexes.
	items := secure_forms_pending_for(h, auth.user_id, bridge, instance, secure_form_now_ms())
	return secure_form_no_store(respond_success_typed(Stream_Secure_Forms_View{instance, bridge, items}, req.request_id, ""))
}

// Sends a navigate, history or close command for owner's session. viewer and
// ref route the result back to a viewer socket; both are empty for HTTP.
browser_command_send :: proc(h: ^Bridge_Handlers, kind: browser.Command_Kind, owner, session_id, viewer, ref, arg: string) -> (command_id: string, err: browser.Begin_Error, sent: bool) {
	command_id = strings.concatenate({"cmd_", browser_random_hex(12)}, context.temp_allocator)
	bridge: string
	generation: int
	{
		context.allocator = runtime.heap_allocator()
		sync.lock(&h.browser_frames.mu)
		browser.pending_expire(&h.browser_frames, time.tick_now())
		bridge, generation, err = browser.command_begin(&h.browser_frames, kind, session_id, command_id, owner, viewer, ref, time.tick_now(), context.temp_allocator)
		sync.unlock(&h.browser_frames.mu)
	}
	if err != .None do return command_id, err, false
	message: contracts.Browser_Message
	switch kind {
	case .Navigate: message = contracts.Browser_Navigate{session_id, command_id, arg}
	case .History: message = contracts.Browser_History{session_id, command_id, arg}
	case .Close: message = contracts.Browser_Close{session_id, command_id}
	case .Open: return command_id, .Not_Found, false
	}
	if browser_send_to_bridge(h, bridge, generation, message) do return command_id, .None, true
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	browser.command_cancel(&h.browser_frames, command_id)
	sync.unlock(&h.browser_frames.mu)
	return command_id, .None, false
}

browser_session_close_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := browser_auth(h, req)
	if !ok do return refused
	id := browser_path_session(req.path, "")
	if id == "" do return browser_code_error(req, "not_found")
	command_id, err, sent := browser_command_send(h, .Close, auth.user_id, id, "", "", "")
	if err != .None do return browser_begin_error(req, err)
	if !sent do return browser_code_error(req, contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE)
	out := browser_wait(h, command_id)
	if !out.ok do return browser_code_error(req, out.code)
	return secure_form_no_store(respond_success(`{"closed":true}`, req.request_id, ""))
}

// ---- Viewer WebSocket ----------------------------------------------------

@(private = "file")
browser_view_text :: proc(socket: net.TCP_Socket, bytes: []byte) -> bool {
	if len(bytes) == 0 do return true // Nothing valid to say.
	_, result := ws.write_server_opcode_counted(socket, 0x1, string(bytes), false, time.Second)
	return result == .Ok
}

// Sends one frame as BROWSER_WIRE_KIND_FRAME pieces within a second.
@(private = "file")
browser_view_frame :: proc(socket: net.TCP_Socket, session_id: string, frame: browser.Frame) -> bool {
	size :: contracts.STREAM_MAX_PIECE_BYTES
	count := (len(frame.data) + size - 1) / size
	if count == 0 || count > int(max(u16)) do return true
	started := time.tick_now()
	for i in 0..<count {
		remaining := time.Second - time.tick_since(started)
		if remaining <= 0 do return false
		wire := contracts.browser_encode_frame_piece({session_id, u64(frame.seq), u16(i), u16(count), contracts.BROWSER_MIME_JPEG,
			frame.data[i * size:min((i + 1) * size, len(frame.data))]}, context.temp_allocator)
		if wire == nil do return true
		_, result := ws.write_server_opcode_counted(socket, 0x2, string(wire), false, remaining)
		if result != .Ok do return false
	}
	return true
}

// One viewer socket's state, owned by its handler thread.
@(private = "file")
Browser_Viewer_Socket :: struct {
	h: ^Bridge_Handlers,
	owner, session_id, viewer: string,
	joined: bool,
	max_width, max_height: int,
	take_at: time.Tick, // Last take request; zero for none.
	input_window: time.Tick,
	input_count: int,
}

// Forwards a batch of viewer input to the bridge while this viewer holds
// control (or just asked for it). Excess input is dropped.
@(private = "file")
browser_view_input :: proc(v: ^Browser_Viewer_Socket, events: []contracts.Stream_Input_Event) {
	now := time.tick_now()
	if v.input_window == {} || time.tick_diff(v.input_window, now) >= time.Second {
		v.input_window, v.input_count = now, 0
	}
	if v.input_count >= BROWSER_VIEWER_INPUT_PER_SECOND do return
	v.input_count += 1
	h := v.h
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, v.session_id, v.owner)
	allowed := false
	bridge: string
	generation: int
	if r != nil {
		allowed = contracts.browser_input_allowed(r.holder, v.viewer) ||
			v.take_at != {} && time.tick_diff(v.take_at, now) < BROWSER_VIEWER_TAKE_GRACE &&
			r.holder.kind != contracts.BROWSER_HOLDER_VIEWER // Another person took over since.
		bridge, generation = strings.clone(r.bridge, context.temp_allocator), r.generation
	}
	sync.unlock(&h.browser_frames.mu)
	if !allowed do return
	for i := 0; i < len(events); i += BROWSER_INPUT_EVENTS_PER_MESSAGE {
		batch := events[i:min(i + BROWSER_INPUT_EVENTS_PER_MESSAGE, len(events))]
		if !browser_send_to_bridge(h, bridge, generation, contracts.Browser_Input{v.session_id, v.viewer, batch}) do return
	}
}

@(private = "file")
browser_view_control :: proc(v: ^Browser_Viewer_Socket, action: string) {
	h := v.h
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, v.session_id, v.owner)
	bridge: string
	generation: int
	if r != nil do bridge, generation = strings.clone(r.bridge, context.temp_allocator), r.generation
	sync.unlock(&h.browser_frames.mu)
	if r == nil do return
	v.take_at = time.tick_now() if action == contracts.BROWSER_CONTROL_TAKE else {}
	_ = browser_send_to_bridge(h, bridge, generation, contracts.Browser_Control{v.session_id, {contracts.BROWSER_HOLDER_VIEWER, v.viewer}, action})
}

// Returns false when the socket should close.
@(private = "file")
browser_view_request :: proc(v: ^Browser_Viewer_Socket, socket: net.TCP_Socket, raw: string) -> bool {
	request, valid := contracts.browser_viewer_decode(raw)
	if !valid do return true // Ignore malformed requests, as the stream viewer does.
	h := v.h
	switch m in request {
	case contracts.Browser_Viewer_Ack:
		if v.joined do browser_viewer_ack(h, v.owner, v.session_id, v.viewer, m.frame_seq)
	case contracts.Browser_Viewer_Input:
		browser_view_input(v, m.events)
	case contracts.Browser_Viewer_Control:
		browser_view_control(v, m.action)
	case contracts.Browser_Viewer_Navigate, contracts.Browser_Viewer_History:
		kind := browser.Command_Kind.Navigate
		ref, arg, name := "", "", contracts.BROWSER_VIEWER_COMMAND_NAVIGATE
		if n, is_nav := m.(contracts.Browser_Viewer_Navigate); is_nav {
			ref, arg = n.ref, n.url
		} else {
			hist := m.(contracts.Browser_Viewer_History)
			kind, ref, arg, name = .History, hist.ref, hist.action, contracts.BROWSER_VIEWER_COMMAND_HISTORY
		}
		_, err, sent := browser_command_send(h, kind, v.owner, v.session_id, v.viewer, ref, arg)
		if err == .None && sent do return true
		code := contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE
		#partial switch err {
		case .Busy: code = contracts.BROWSER_VIEWER_CODE_BUSY
		case .Not_Found: code = "not_found"
		}
		return browser_view_text(socket, contracts.browser_viewer_encode_result({ref, name, false, code}, context.temp_allocator))
	case contracts.Browser_Viewer_Viewport:
		if !m.visible {
			if v.joined do browser_viewer_leave(h, v.owner, v.session_id, v.viewer)
			v.joined = false
			return true
		}
		v.max_width, v.max_height = m.max_width, m.max_height
		if !v.joined {
			v.joined = browser_viewer_join(h, v.owner, v.session_id, v.viewer, m.max_width, m.max_height)
			return true
		}
		browser_viewer_resize(h, v.owner, v.session_id, v.viewer, m.max_width, m.max_height)
	}
	return true
}

// A joined viewer's viewport changed: the bridge gets the new largest size.
browser_viewer_resize :: proc(h: ^Bridge_Handlers, owner, session_id, viewer: string, max_width, max_height: int) {
	context.allocator = runtime.heap_allocator()
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, session_id, owner)
	resized := r != nil && browser.viewer_resize(r, viewer, max_width, max_height)
	attach: contracts.Browser_Attach
	bridge: string
	generation: int
	if resized do attach, bridge, generation = browser.attach_message(r), strings.clone(r.bridge, context.temp_allocator), r.generation
	sync.unlock(&h.browser_frames.mu)
	attach.session_id = session_id
	if resized do _ = browser_send_to_bridge(h, bridge, generation, attach)
}

// Leaves the session cleanly: releases control this viewer still holds (the
// Hub does it on the viewer's behalf), leaves the relay and drops its
// outstanding commands and socket slot.
@(private = "file")
browser_view_close :: proc(v: ^Browser_Viewer_Socket) {
	context.allocator = runtime.heap_allocator()
	h := v.h
	sync.lock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, v.session_id, v.owner)
	holding := r != nil && contracts.browser_input_allowed(r.holder, v.viewer)
	bridge: string
	generation: int
	if r != nil do bridge, generation = strings.clone(r.bridge, context.temp_allocator), r.generation
	browser.viewer_forget_commands(&h.browser_frames, v.viewer)
	browser.viewer_socket_close(&h.browser_frames, v.owner)
	sync.unlock(&h.browser_frames.mu)
	if holding {
		_ = browser_send_to_bridge(h, bridge, generation, contracts.Browser_Control{v.session_id, {contracts.BROWSER_HOLDER_VIEWER, v.viewer}, contracts.BROWSER_CONTROL_RELEASE})
	}
	if v.joined do browser_viewer_leave(h, v.owner, v.session_id, v.viewer)
	v.joined = false
}

// What changed since the viewer's last look, cloned under the lock.
@(private = "file")
Browser_View_Poll :: struct {
	live: bool,
	ended: string,
	frame: browser.Frame,
	has_frame: bool,
	state: browser.State,
	results: [dynamic]browser.Command_Outcome,
}

@(private = "file")
browser_view_poll :: proc(v: ^Browser_Viewer_Socket) -> (p: Browser_View_Poll) {
	h := v.h
	sync.lock(&h.browser_frames.mu)
	defer sync.unlock(&h.browser_frames.mu)
	r := browser.lookup_owner(&h.browser_frames, v.session_id, v.owner)
	if r == nil {
		reason, found := browser.ended_reason(&h.browser_frames, v.session_id, v.owner)
		p.ended = strings.clone(reason if found else contracts.BROWSER_VIEWER_END_NOT_FOUND, context.temp_allocator)
		return
	}
	p.live = true
	if v.joined {
		context.allocator = runtime.heap_allocator() // Frame data is the relay's heap copy.
		p.frame, p.has_frame = browser.viewer_next(r, v.viewer)
	}
	p.state = browser.state_of(r)
	{
		context.allocator = runtime.heap_allocator() // Registry entries are heap-owned.
		browser.pending_expire(&h.browser_frames, time.tick_now())
		p.results = browser.viewer_results(&h.browser_frames, v.owner, v.session_id, v.viewer, time.tick_now(), allocator = context.temp_allocator)
	}
	return
}

browser_view_handler :: proc(ctx: rawptr, req: Request, socket: net.TCP_Socket) {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refused := user_ws_authenticate_with(h.stream_tickets, h.auth, req)
	if !ok {
		project.ws_track_rejected(project.WS_KIND_BROWSER_VIEW, "auth_failed")
		write_stream_error(socket, secure_form_no_store(refused))
		return
	}
	// The viewer drives the owner's browser: a browser session only.
	if !contracts.is_interactive_browser_auth(auth) {
		project.ws_track_rejected(project.WS_KIND_BROWSER_VIEW, "auth_failed")
		write_stream_error(socket, browser_no_store_error(req, .Forbidden, "owner authentication required"))
		return
	}
	origin := header_value(req.headers, "Origin")
	if origin != "" && (h.auth == nil || !csrf_origin_equal(origin, h.auth.web.ui_origin)) {
		project.ws_track_rejected(project.WS_KIND_BROWSER_VIEW, "auth_failed")
		write_stream_error(socket, browser_no_store_error(req, .Forbidden, "same-origin request required"))
		return
	}
	id := browser_path_session(req.path, "/view")
	if id == "" {
		write_stream_error(socket, browser_code_error(req, "not_found"))
		return
	}
	key := header_value(req.headers, "Sec-WebSocket-Key")
	if key == "" {
		write_stream_error(socket, browser_no_store_error(req, .Validation_Failed, "missing websocket key"))
		return
	}
	heap := runtime.heap_allocator() // The socket outlives the request's allocators.
	v := Browser_Viewer_Socket{
		h = h, owner = strings.clone(auth.user_id, heap), session_id = strings.clone(id, heap),
		viewer = strings.concatenate({"view_", browser_random_hex(8)}, heap),
	}
	defer {
		delete(v.owner, heap)
		delete(v.session_id, heap)
		delete(v.viewer, heap)
	}
	bridge_id, instance, backing: string
	{
		context.allocator = runtime.heap_allocator()
		sync.lock(&h.browser_frames.mu)
		r := browser.lookup_owner(&h.browser_frames, id, auth.user_id)
		admitted := r != nil && browser.viewer_socket_open(&h.browser_frames, auth.user_id)
		if r != nil {
			bridge_id, instance = strings.clone(r.bridge, context.temp_allocator), strings.clone(r.instance, context.temp_allocator)
			backing = strings.clone(contracts.browser_backing_name(r.backing), context.temp_allocator)
		}
		sync.unlock(&h.browser_frames.mu)
		if r == nil {
			write_stream_error(socket, browser_code_error(req, "not_found"))
			return
		}
		if !admitted {
			write_stream_error(socket, browser_no_store_error(req, .Conflict, "browser viewer limit reached"))
			return
		}
	}
	// Frames start with the default size; the viewer reports its own next.
	v.joined = browser_viewer_join(h, v.owner, id, v.viewer, 0, 0)
	if !v.joined {
		context.allocator = runtime.heap_allocator()
		sync.lock(&h.browser_frames.mu)
		browser.viewer_socket_close(&h.browser_frames, auth.user_id)
		sync.unlock(&h.browser_frames.mu)
		write_stream_error(socket, browser_no_store_error(req, .Conflict, "browser session viewer limit reached or bridge unavailable"))
		return
	}
	defer browser_view_close(&v)
	if !write_user_ws_upgrade_response(socket, user_ws_accept_key(key)) do return
	view_lease, ws_admitted := ws_admit(.Stream_View, auth.user_id, socket)
	if !ws_admitted do return
	defer budget.release(&view_lease)
	context.allocator = heap
	reader := bridge_ws_reader_make(socket)
	reader.max_buffer_bytes = contracts.BROWSER_VIEWER_MAX_MESSAGE_BYTES + 8192
	defer bridge_ws_reader_destroy(&reader)
	guard := stream_auth_guard_make(h.auth, auth)
	if !browser_view_text(socket, contracts.browser_viewer_encode_hello({id, v.viewer, bridge_id, instance, backing}, context.temp_allocator)) do return
	browser_view_loop(&v, socket, &reader, &guard)
}

// Relays until the session ends, the socket fails or auth lapses. Each turn
// allocates from its own arena, reset every turn.
@(private = "file")
browser_view_loop :: proc(v: ^Browser_Viewer_Socket, socket: net.TCP_Socket, reader: ^Bridge_WS_Reader, guard: ^Stream_Auth_Guard) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	seen_tab, seen_control, seen_cursor: u64
	control_sent := false
	for {
		free_all(context.temp_allocator)
		if !stream_auth_still_valid(guard) do return
		p := browser_view_poll(v)
		if !p.live {
			_ = browser_view_text(socket, contracts.browser_viewer_encode_ended({p.ended}, context.temp_allocator))
			return
		}
		if p.state.tab_version > seen_tab {
			if !browser_view_text(socket, contracts.browser_encode(p.state.tab, context.temp_allocator)) do return
			seen_tab = p.state.tab_version
		}
		if !control_sent || p.state.control_version > seen_control {
			view := contracts.browser_control_view(p.state.holder, v.viewer)
			if !browser_view_text(socket, contracts.browser_viewer_encode_control_state({view}, context.temp_allocator)) do return
			seen_control, control_sent = p.state.control_version, true
		}
		if p.state.cursor_version > seen_cursor {
			if !browser_view_text(socket, contracts.browser_encode(p.state.cursor, context.temp_allocator)) do return
			seen_cursor = p.state.cursor_version
		}
		for out in p.results {
			name := contracts.BROWSER_VIEWER_COMMAND_NAVIGATE if out.kind == .Navigate else contracts.BROWSER_VIEWER_COMMAND_HISTORY
			if !browser_view_text(socket, contracts.browser_viewer_encode_result({out.ref, name, out.ok, out.code}, context.temp_allocator)) do return
		}
		if p.has_frame {
			sent := browser_view_frame(socket, v.session_id, p.frame)
			delete(p.frame.data, runtime.heap_allocator())
			if !sent do return
		}
		// Short waits keep frames and state prompt; a frame just sent may
		// have another queued behind it.
		wait := 2 * time.Millisecond if p.has_frame else 15 * time.Millisecond
		message, read, reason := bridge_ws_read_frame(reader, wait)
		if read {
			text := reader.last_opcode == 0x1
			keep := text && stream_auth_still_valid(guard) && browser_view_request(v, socket, message)
			delete(message)
			if !keep do return
			continue
		}
		if reason != .Read_Deadline do return
	}
}

router_add_browser_sessions :: proc(router: ^Router, h: ^Bridge_Handlers, tickets: ^User_WS_Ticket_Store) {
	h.stream_tickets = tickets
	router_add(router, "GET", BROWSER_API_PATH + "/bridges", h, browser_bridges_handler)
	router_add(router, "GET", BROWSER_SESSIONS_PATH, h, browser_sessions_list_handler)
	router_add(router, "POST", BROWSER_SESSIONS_PATH, h, browser_sessions_open_handler)
	router_add(router, "GET", BROWSER_SESSIONS_PATH + "/*", h, browser_session_get_handler)
	router_add(router, "DELETE", BROWSER_SESSIONS_PATH + "/*", h, browser_session_close_handler)
	router_add(router, "GET", BROWSER_SESSIONS_PATH + "/*/secure-forms", h, browser_session_secure_forms_handler)
	router_add_upgrade(router, "GET", BROWSER_SESSIONS_PATH + "/*/view", h, browser_view_handler)
}
