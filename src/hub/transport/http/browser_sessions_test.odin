package http

import "base:runtime"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import bridge_service "odin_test:hub/service/bridge"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import users "odin_test:hub/service/user"
import ws "odin_test:lib/ws"

@(private = "file")
BRIDGE_ID :: "brg_browser_api"
@(private = "file")
UI_ORIGIN :: "https://hub.example.test"
@(private = "file")
FRAME_MARKER :: "synthetic-jpeg-canary-7d1e"

// A blocking HTTP call (open, close) run on its own thread while the test
// plays the bridge. status and body are copied to the heap.
@(private = "file")
Call :: struct {router: ^Router, req: Request, status: int, body: string}

@(private = "file")
run_call :: proc(raw: rawptr) {
	c := (^Call)(raw)
	resp := router_dispatch(c.router, c.req)
	c.status, c.body = resp.status, strings.clone(resp.body, runtime.heap_allocator())
}

@(private = "file")
call_start :: proc(c: ^Call) -> ^thread.Thread {
	return thread.create_and_start_with_data(c, run_call, self_cleanup = false)
}

@(private = "file")
call_finish :: proc(th: ^thread.Thread, c: ^Call) -> (int, string) {
	thread.join(th)
	thread.destroy(th)
	body := strings.clone(c.body, context.temp_allocator)
	delete(c.body, runtime.heap_allocator())
	return c.status, body
}

// Reads exactly one server (unmasked) WebSocket frame.
@(private = "file")
read_frame :: proc(peer: net.TCP_Socket) -> (opcode: u8, payload: string, ok: bool) {
	header: [2]byte
	if !stream_test_read_exact(peer, header[:]) do return 0, "", false
	n := int(header[1] & 127)
	if n == 126 {
		ext: [2]byte
		if !stream_test_read_exact(peer, ext[:]) do return 0, "", false
		n = int(ext[0]) << 8 | int(ext[1])
	} else if n == 127 {
		return 0, "", false
	}
	body := make([]byte, n, context.temp_allocator)
	if !stream_test_read_exact(peer, body) do return 0, "", false
	return header[0] & 0x0f, string(body), true
}

// The next text message containing needle, skipping up to a few others.
@(private = "file")
expect_text :: proc(t: ^testing.T, peer: net.TCP_Socket, needle: string, loc := #caller_location) -> string {
	for _ in 0..<8 {
		opcode, payload, ok := read_frame(peer)
		if !ok do break
		if opcode == 0x1 && strings.contains(payload, needle) do return payload
	}
	testing.expectf(t, false, "no message with %s", needle, loc = loc)
	return ""
}

// Fails if anything arrives on peer within a short wait.
@(private = "file")
expect_quiet :: proc(t: ^testing.T, peer: net.TCP_Socket, loc := #caller_location) {
	_ = net.set_option(peer, .Receive_Timeout, 150 * time.Millisecond)
	defer _ = net.set_option(peer, .Receive_Timeout, time.Second)
	buf: [1]byte
	n, _ := net.recv_tcp(peer, buf[:])
	testing.expectf(t, n <= 0, "unexpected bytes on the socket", loc = loc)
}

@(private = "file")
send_viewer :: proc(peer: net.TCP_Socket, kind, payload: string) -> bool {
	text := strings.concatenate({`{"type":"`, kind, `","protocol_version":1,"payload":`, payload, `}`}, context.temp_allocator)
	frame := http_test_masked_text_frame(text, {9, 8, 7, 6})
	defer delete(frame)
	_, ok := ws.send_socket_bytes(peer, frame[:])
	return ok
}

@(private = "file")
from_bridge :: proc(h: ^Bridge_Handlers, generation: int, message: contracts.Browser_Message) {
	bytes := contracts.browser_encode(message, context.temp_allocator)
	browser_bridge_text(h, BRIDGE_ID, generation, string(bytes))
}

// A browser_* message the Hub sent to the bridge.
@(private = "file")
to_bridge :: proc(t: ^testing.T, peer: net.TCP_Socket, kind: string, loc := #caller_location) -> (contracts.Browser_Message, bool) {
	raw := expect_text(t, peer, strings.concatenate({`"type":"`, kind, `"`}, context.temp_allocator), loc)
	return contracts.browser_decode(raw)
}

@(private = "file")
view_request :: proc(session_id, ticket, origin: string) -> Request {
	req := stream_test_view_request(strings.concatenate({BROWSER_SESSIONS_PATH, "/", session_id, "/view"}, context.temp_allocator), ticket)
	if origin != "" {
		headers := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
		append(&headers, ..req.headers)
		append(&headers, contracts.HTTP_Header{"Origin", origin})
		req.headers = headers[:]
	}
	return req
}

@(test)
test_browser_session_api_open_view_control_close_and_teardown :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated) do return
	user_impl: sqlite.User_Repo_SQLite
	session_impl: sqlite.Session_Repo_SQLite
	user_repo := sqlite.new_user_repository(&user_impl, &conn)
	session_repo := sqlite.new_session_repository(&session_impl, &conn)
	clock := platform.Clock{now = proc(_: rawptr) -> string { return "2026-12-06T10:00:00Z" }}
	user_svc := users.new_user_service_basic(&user_repo, &clock, nil)
	for id in ([]string{"alice", "bob"}) {
		_, saved, _ := iface.user_save(&user_repo, domain.User{user_id = domain.User_ID(id), name = id, status = .Active})
		if !testing.expect(t, saved) do return
	}
	auth := auth_service.Auth_Service{users = &user_svc, clock = &clock, sessions = &session_repo,
		web = {enabled = true, ui_origin = UI_ORIGIN}}
	alice, a_ok := auth_service.mint_session(&auth, "alice", ensure_user = false)
	bob, b_ok := auth_service.mint_session(&auth, "bob", ensure_user = false)
	if !testing.expect(t, a_ok && b_ok) do return
	router := new_router()
	defer router_free(&router)
	tickets := new_user_ws_ticket_store()
	defer user_ws_ticket_store_free(&tickets)
	tickets.auth = &auth
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	h := Bridge_Handlers{auth = &auth, bridge_runtime_registry = &registry}
	defer browser_frames_destroy(&h)
	router_add_browser_sessions(&router, &h, &tickets)
	bridge, bridge_ok := stream_test_pair(t)
	if !bridge_ok do return
	defer stream_test_pair_close(bridge)
	hello, connected, _ := bridge_runtime.runtime_accept_hello(&registry, BRIDGE_ID, bridge_runtime.PROTOCOL_VERSION, "", owner_user_id = "alice")
	if !testing.expect(t, connected) do return
	project.bridge_runtime_registry_set_command_socket(&registry, BRIDGE_ID, bridge.hub, hello.generation)
	gen := hello.generation
	owner_auth, _, _ := require_auth(&auth, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", alice, ""))
	other_auth, _, _ := require_auth(&auth, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", bob, ""))

	// Authentication and input validation.
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", "", "")).status, 401)
	bad_url := router_dispatch(&router, secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"file:///etc/passwd"}`, alice, ""))
	testing.expect_value(t, bad_url.status, 400)
	bad_backing := router_dispatch(&router, secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"about:blank","backing":"webview"}`, alice, ""))
	testing.expect_value(t, bad_backing.status, 400)
	// Bob cannot open a session on Alice's bridge: to him it is offline.
	foreign_bridge := router_dispatch(&router, secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"https://example.test/"}`, bob, ""))
	testing.expect_value(t, foreign_bridge.status, 409)
	testing.expect(t, strings.contains(foreign_bridge.body, "bridge_offline"))
	expect_quiet(t, bridge.peer)

	// Open: the Hub sends browser_open and answers once the bridge does.
	open_call := Call{router = &router, req = secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"https://example.test/start"}`, alice, "")}
	open_thread := call_start(&open_call)
	message, decoded := to_bridge(t, bridge.peer, "browser_open")
	open, is_open := message.(contracts.Browser_Open)
	if !testing.expect(t, decoded && is_open) {
		_, _ = call_finish(open_thread, &open_call)
		return
	}
	testing.expect(t, open.owner == "alice" && open.instance == "" && open.url == "https://example.test/start" && open.backing == contracts.BROWSER_BACKING_STREAM)
	sid := strings.clone(open.session_id)
	from_bridge(&h, gen, contracts.Browser_Command_Result{sid, "cmd_unrelated", true, ""}) // Ignored.
	from_bridge(&h, gen, contracts.Browser_Command_Result{sid, open.command_id, true, ""})
	from_bridge(&h, gen, contracts.Browser_Session_Announce{sid, "alice", "", ""})
	from_bridge(&h, gen, contracts.Browser_Tab_State{sid, "https://example.test/start", "Start page", false, false, false})
	status, body := call_finish(open_thread, &open_call)
	testing.expect_value(t, status, 201)
	testing.expect(t, strings.contains(body, sid) && strings.contains(body, BRIDGE_ID) && strings.contains(body, `"backing":"stream"`))

	// Owner isolation for list, get and close.
	session_path := strings.concatenate({BROWSER_SESSIONS_PATH, "/", sid})
	list := router_dispatch(&router, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", alice, ""))
	testing.expect(t, list.status == 200 && strings.contains(list.body, sid) && strings.contains(list.body, "Start page"))
	testing.expect_value(t, header_value(list.headers, "Cache-Control"), "no-store")
	other_list := router_dispatch(&router, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", bob, ""))
	testing.expect(t, other_list.status == 200 && !strings.contains(other_list.body, sid))
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", session_path, "", "", alice, "")).status, 200)
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", session_path, "", "", bob, "")).status, 404)
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("DELETE", session_path, "", "", bob, "")).status, 404)
	expect_quiet(t, bridge.peer)

	// Viewer sockets: a ticket for another user, or another origin, is refused.
	denied, denied_ok := stream_test_pair(t)
	if !denied_ok do return
	defer stream_test_pair_close(denied)
	user_ws_ticket_store_put(&tickets, "bob_view", other_auth, 60)
	testing.expect(t, router_dispatch_upgrade(&router, view_request(sid, "bob_view", ""), denied.hub))
	testing.expect(t, strings.contains(stream_test_http_header(denied.peer), "404 Not Found"))
	cross, cross_ok := stream_test_pair(t)
	if !cross_ok do return
	defer stream_test_pair_close(cross)
	user_ws_ticket_store_put(&tickets, "cross_view", owner_auth, 60)
	testing.expect(t, router_dispatch_upgrade(&router, view_request(sid, "cross_view", "https://evil.test"), cross.hub))
	testing.expect(t, strings.contains(stream_test_http_header(cross.peer), "403 Forbidden"))

	viewer, viewer_ok := stream_test_pair(t)
	if !viewer_ok do return
	defer stream_test_pair_close(viewer)
	user_ws_ticket_store_put(&tickets, "alice_view", owner_auth, 60)
	viewer_req := Stream_Test_Viewer{&router, view_request(sid, "alice_view", UI_ORIGIN), viewer.hub}
	viewer_thread := thread.create_and_start_with_data(&viewer_req, stream_test_run_viewer, self_cleanup = false)
	defer stream_test_join(viewer_thread, viewer.peer)
	if !testing.expect(t, strings.contains(stream_test_http_header(viewer.peer), "101 Switching Protocols")) do return
	_, _ = to_bridge(t, bridge.peer, "browser_attach")
	hello_text := expect_text(t, viewer.peer, `"type":"browser_viewer_hello"`)
	testing.expect(t, strings.contains(hello_text, `"backing":"stream"`), hello_text)
	at := strings.index(hello_text, `"viewer":"`)
	if !testing.expect(t, at >= 0) do return
	vid := hello_text[at + len(`"viewer":"`):]
	vid = strings.clone(vid[:strings.index_byte(vid, '"')])
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_tab_state"`), "Start page"))
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_control_state"`), `"control":"unclaimed"`))

	// Input before control is not relayed; take control, then it is.
	pointer := `{"events":[{"kind":"pointer","action":"down","button":0,"x":0.5,"y":0.25}]}`
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_input", pointer))
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_control", `{"action":"take"}`))
	// The viewer is served in order: had the input been relayed, it would
	// arrive before the control request.
	_, first_text, _ := read_frame(bridge.peer)
	message, decoded = contracts.browser_decode(first_text)
	control, is_control := message.(contracts.Browser_Control)
	testing.expect(t, decoded && is_control && control.holder.kind == "viewer" && control.holder.id == vid && control.action == "take")
	from_bridge(&h, gen, contracts.Browser_Control_State{sid, {"viewer", vid}})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_control_state"`), `"control":"you"`))
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_input", pointer))
	message, decoded = to_bridge(t, bridge.peer, "browser_input")
	input, is_input := message.(contracts.Browser_Input)
	testing.expect(t, decoded && is_input && input.viewer == vid && len(input.events) == 1)

	// Navigation reaches the bridge; its result returns to this viewer.
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_navigate", `{"ref":"nav1","url":"https://example.test/next"}`))
	message, decoded = to_bridge(t, bridge.peer, "browser_navigate")
	nav, is_nav := message.(contracts.Browser_Navigate)
	testing.expect(t, decoded && is_nav && nav.url == "https://example.test/next")
	from_bridge(&h, gen, contracts.Browser_Command_Result{sid, nav.command_id, false, "navigation_failed"})
	result := expect_text(t, viewer.peer, `"type":"browser_viewer_result"`)
	testing.expect(t, strings.contains(result, `"ref":"nav1"`) && strings.contains(result, `"code":"navigation_failed"`))
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_history", `{"ref":"","action":"reload"}`))
	message, decoded = to_bridge(t, bridge.peer, "browser_history")
	hist, is_hist := message.(contracts.Browser_History)
	testing.expect(t, decoded && is_hist && hist.action == "reload")

	// Viewport changes re-attach with the new size.
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_viewport", `{"max_width":800,"max_height":600,"visible":true}`))
	message, decoded = to_bridge(t, bridge.peer, "browser_attach")
	attach, is_attach := message.(contracts.Browser_Attach)
	testing.expect(t, decoded && is_attach && attach.max_width == 800 && attach.max_height == 600)

	// Frames, acks, the agent cursor and an agent taking over.
	piece := contracts.browser_encode_frame_piece({sid, 1, 0, 1, contracts.BROWSER_MIME_JPEG, transmute([]byte)string(FRAME_MARKER)}, context.temp_allocator)
	browser_bridge_frame_piece(&h, BRIDGE_ID, gen, piece)
	opcode, frame_bytes, frame_ok := read_frame(viewer.peer)
	for frame_ok && opcode != 0x2 do opcode, frame_bytes, frame_ok = read_frame(viewer.peer)
	got_piece, piece_ok := contracts.browser_decode_frame_piece(transmute([]byte)frame_bytes)
	testing.expect(t, frame_ok && piece_ok && got_piece.frame_seq == 1 && string(got_piece.data) == FRAME_MARKER)
	testing.expect(t, send_viewer(viewer.peer, "browser_viewer_ack", `{"frame_seq":1}`))
	message, decoded = to_bridge(t, bridge.peer, "browser_frame_ack")
	ack, is_ack := message.(contracts.Browser_Frame_Ack)
	testing.expect(t, decoded && is_ack && ack.frame_seq == 1)
	from_bridge(&h, gen, contracts.Browser_Cursor{sid, 0.75, 0.5, "click"})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_cursor"`), `"kind":"click"`))
	from_bridge(&h, gen, contracts.Browser_Control_State{sid, {"agent", "inst_agent"}})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_control_state"`), `"control":"agent"`))
	from_bridge(&h, gen, contracts.Browser_Control_State{sid, {"viewer", vid}})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_control_state"`), `"control":"you"`))

	// A holding viewer that disconnects releases control, then detaches.
	_ = net.shutdown(net.Any_Socket(viewer.peer), .Both)
	thread.join(viewer_thread)
	thread.destroy(viewer_thread)
	viewer_thread = nil
	message, decoded = to_bridge(t, bridge.peer, "browser_control")
	control, is_control = message.(contracts.Browser_Control)
	testing.expect(t, decoded && is_control && control.holder.id == vid && control.action == "release")
	_, decoded = to_bridge(t, bridge.peer, "browser_detach")
	testing.expect(t, decoded)

	// Close: browser_close, then the session is gone.
	close_call := Call{router = &router, req = secure_form_test_request("DELETE", session_path, "", "", alice, "")}
	close_thread := call_start(&close_call)
	message, decoded = to_bridge(t, bridge.peer, "browser_close")
	close_cmd, is_close := message.(contracts.Browser_Close)
	if testing.expect(t, decoded && is_close) {
		from_bridge(&h, gen, contracts.Browser_Command_Result{sid, close_cmd.command_id, true, ""})
		from_bridge(&h, gen, contracts.Browser_Session_Ended{sid, "closed"})
	}
	status, body = call_finish(close_thread, &close_call)
	testing.expect(t, status == 200 && strings.contains(body, `"closed":true`))
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", session_path, "", "", alice, "")).status, 404)

	// An agent's session the bridge announces is listed and viewable; when
	// the bridge goes away its viewer ends with bridge_offline.
	agent_sid := "0123456789abcdef0123456789abcdef"
	from_bridge(&h, gen, contracts.Browser_Session_Announce{agent_sid, "alice", "inst_agent", ""})
	list = router_dispatch(&router, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", alice, ""))
	testing.expect(t, strings.contains(list.body, agent_sid) && strings.contains(list.body, "inst_agent"))
	second, second_ok := stream_test_pair(t)
	if !second_ok do return
	defer stream_test_pair_close(second)
	user_ws_ticket_store_put(&tickets, "agent_view", owner_auth, 60)
	second_req := Stream_Test_Viewer{&router, view_request(agent_sid, "agent_view", ""), second.hub}
	second_thread := thread.create_and_start_with_data(&second_req, stream_test_run_viewer, self_cleanup = false)
	defer stream_test_join(second_thread, second.peer)
	if !testing.expect(t, strings.contains(stream_test_http_header(second.peer), "101 Switching Protocols")) do return
	_, _ = to_bridge(t, bridge.peer, "browser_attach")
	testing.expect(t, strings.contains(expect_text(t, second.peer, `"type":"browser_viewer_hello"`), `"instance":"inst_agent"`))
	project.bridge_runtime_registry_mark_offline(&registry, BRIDGE_ID, gen)
	browser_bridge_disconnected(&h, BRIDGE_ID, gen)
	testing.expect(t, strings.contains(expect_text(t, second.peer, `"type":"browser_viewer_ended"`), `"reason":"bridge_offline"`))
	rest: [16]byte
	n, _ := net.recv_tcp(second.peer, rest[:])
	testing.expect(t, n <= 0 || rest[0] == 0x88, "the socket closes after the end message")
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", strings.concatenate({BROWSER_SESSIONS_PATH, "/", agent_sid}), "", "", alice, "")).status, 404)
	offline := router_dispatch(&router, secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"about:blank"}`, alice, ""))
	testing.expect_value(t, offline.status, 409)
}

// A tab an agent shares (`ham-ctl stream share`) is a browser session the
// bridge announces with the agent instance. Its secure-forms route lists that
// instance's pending forms on that bridge only, like the stream route did.
@(test)
test_browser_session_secure_forms_follow_the_sharing_agent :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated) do return
	user_impl: sqlite.User_Repo_SQLite
	session_impl: sqlite.Session_Repo_SQLite
	user_repo := sqlite.new_user_repository(&user_impl, &conn)
	session_repo := sqlite.new_session_repository(&session_impl, &conn)
	clock := platform.Clock{now = proc(_: rawptr) -> string { return "2026-12-06T10:00:00Z" }}
	user_svc := users.new_user_service_basic(&user_repo, &clock, nil)
	for id in ([]string{"alice", "bob"}) {
		_, saved, _ := iface.user_save(&user_repo, domain.User{user_id = domain.User_ID(id), name = id, status = .Active})
		if !testing.expect(t, saved) do return
	}
	auth := auth_service.Auth_Service{users = &user_svc, clock = &clock, sessions = &session_repo,
		web = {enabled = true, ui_origin = UI_ORIGIN}}
	alice, a_ok := auth_service.mint_session(&auth, "alice", ensure_user = false)
	bob, b_ok := auth_service.mint_session(&auth, "bob", ensure_user = false)
	if !testing.expect(t, a_ok && b_ok) do return
	router := new_router()
	defer router_free(&router)
	tickets := new_user_ws_ticket_store()
	defer user_ws_ticket_store_free(&tickets)
	tickets.auth = &auth
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	h := Bridge_Handlers{auth = &auth, bridge_runtime_registry = &registry}
	defer browser_frames_destroy(&h)
	defer {
		for _, route in h.secure_forms.forms do secure_form_route_free(route)
		delete(h.secure_forms.forms)
	}
	router_add_browser_sessions(&router, &h, &tickets)
	bridge, bridge_ok := stream_test_pair(t)
	if !bridge_ok do return
	defer stream_test_pair_close(bridge)
	hello, connected, _ := bridge_runtime.runtime_accept_hello(&registry, BRIDGE_ID, bridge_runtime.PROTOCOL_VERSION, "", owner_user_id = "alice")
	if !testing.expect(t, connected) do return
	project.bridge_runtime_registry_set_command_socket(&registry, BRIDGE_ID, bridge.hub, hello.generation)
	gen := hello.generation

	shared := "0123456789abcdef0123456789abcdef" // Announced by the bridge for an agent's tab.
	own := "fedcba9876543210fedcba9876543210" // A person's own session: no instance.
	from_bridge(&h, gen, contracts.Browser_Session_Announce{shared, "alice", "inst_agent", ""})
	from_bridge(&h, gen, contracts.Browser_Session_Announce{own, "alice", "", ""})

	now := secure_form_now_ms()
	for fixture in ([]struct { id, owner, bridge, instance: string, accepted: bool }{
		{"matching-public-form", "alice", BRIDGE_ID, "inst_agent", false},
		{"wrong-instance", "alice", BRIDGE_ID, "inst_idle", false},
		{"wrong-owner", "bob", BRIDGE_ID, "inst_agent", false},
		{"wrong-bridge", "alice", "brg_other", "inst_agent", false},
		{"accepted-form", "alice", BRIDGE_ID, "inst_agent", true},
	}) {
		request := contracts.Secure_Form_Request{request_id = fixture.id, owner = fixture.owner, bridge = fixture.bridge, instance = fixture.instance}
		deadline := now + 30_000
		testing.expect_value(t, secure_form_route_insert(&h.secure_forms, request, "{}", gen, now, deadline, deadline + 60_000, 16), Secure_Form_Register_Result.Registered)
		if form := h.secure_forms.forms[fixture.id]; form != nil {
			form.registered = true
			if fixture.accepted do form.state = .Accepted
		}
	}

	path := strings.concatenate({BROWSER_SESSIONS_PATH, "/", shared, "/secure-forms"}, context.temp_allocator)
	views := router_dispatch(&router, secure_form_test_request("GET", path, "", "", alice, ""))
	testing.expect_value(t, views.status, 200)
	testing.expect(t, strings.contains(views.body, "matching-public-form") && strings.contains(views.body, `"instance":"inst_agent"`), views.body)
	for excluded in ([]string{"wrong-instance", "wrong-owner", "wrong-bridge", "accepted-form"}) {
		testing.expect(t, !strings.contains(views.body, excluded), excluded)
	}
	testing.expect_value(t, header_value(views.headers, "Cache-Control"), "no-store")

	own_path := strings.concatenate({BROWSER_SESSIONS_PATH, "/", own, "/secure-forms"}, context.temp_allocator)
	own_views := router_dispatch(&router, secure_form_test_request("GET", own_path, "", "", alice, ""))
	testing.expect_value(t, own_views.status, 200)
	testing.expect(t, !strings.contains(own_views.body, "matching-public-form") && strings.contains(own_views.body, `"forms":[]`), own_views.body) // No agent, no forms.

	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", path, "", "", bob, "")).status, 404)
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", path, "", "", "", "")).status, 401)
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", path, "", "", alice, "https://foreign.test")).status, 403)
	unknown := strings.concatenate({BROWSER_SESSIONS_PATH, "/00000000000000000000000000000000/secure-forms"}, context.temp_allocator)
	testing.expect_value(t, router_dispatch(&router, secure_form_test_request("GET", unknown, "", "", alice, "")).status, 404)
}

// A desktop-backed session: the desktop app asks for backing desktop, the
// bridge gets it in browser_open and announces it, the session API and the
// viewer hello report it, and frame pieces are never relayed for it (the
// page is the desktop app's webview).
@(test)
test_browser_session_api_desktop_backing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated) do return
	user_impl: sqlite.User_Repo_SQLite
	session_impl: sqlite.Session_Repo_SQLite
	user_repo := sqlite.new_user_repository(&user_impl, &conn)
	session_repo := sqlite.new_session_repository(&session_impl, &conn)
	clock := platform.Clock{now = proc(_: rawptr) -> string { return "2026-12-06T10:00:00Z" }}
	user_svc := users.new_user_service_basic(&user_repo, &clock, nil)
	_, saved, _ := iface.user_save(&user_repo, domain.User{user_id = "alice", name = "alice", status = .Active})
	if !testing.expect(t, saved) do return
	auth := auth_service.Auth_Service{users = &user_svc, clock = &clock, sessions = &session_repo,
		web = {enabled = true, ui_origin = UI_ORIGIN}}
	alice, a_ok := auth_service.mint_session(&auth, "alice", ensure_user = false)
	if !testing.expect(t, a_ok) do return
	router := new_router()
	defer router_free(&router)
	tickets := new_user_ws_ticket_store()
	defer user_ws_ticket_store_free(&tickets)
	tickets.auth = &auth
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	h := Bridge_Handlers{auth = &auth, bridge_runtime_registry = &registry}
	defer browser_frames_destroy(&h)
	router_add_browser_sessions(&router, &h, &tickets)
	bridge, bridge_ok := stream_test_pair(t)
	if !bridge_ok do return
	defer stream_test_pair_close(bridge)
	hello, connected, _ := bridge_runtime.runtime_accept_hello(&registry, BRIDGE_ID, bridge_runtime.PROTOCOL_VERSION, "", owner_user_id = "alice")
	if !testing.expect(t, connected) do return
	project.bridge_runtime_registry_set_command_socket(&registry, BRIDGE_ID, bridge.hub, hello.generation)
	gen := hello.generation
	owner_auth, _, _ := require_auth(&auth, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", alice, ""))

	open_call := Call{router = &router, req = secure_form_test_request("POST", BROWSER_SESSIONS_PATH, "", `{"bridge_id":"brg_browser_api","url":"https://example.test/desk","backing":"desktop"}`, alice, "")}
	open_thread := call_start(&open_call)
	message, decoded := to_bridge(t, bridge.peer, "browser_open")
	open, is_open := message.(contracts.Browser_Open)
	if !testing.expect(t, decoded && is_open && open.backing == contracts.BROWSER_BACKING_DESKTOP) {
		_, _ = call_finish(open_thread, &open_call)
		return
	}
	sid := strings.clone(open.session_id)
	from_bridge(&h, gen, contracts.Browser_Command_Result{sid, open.command_id, true, ""})
	from_bridge(&h, gen, contracts.Browser_Session_Announce{sid, "alice", "", contracts.BROWSER_BACKING_DESKTOP})
	status, body := call_finish(open_thread, &open_call)
	testing.expect_value(t, status, 201)
	testing.expect(t, strings.contains(body, `"backing":"desktop"`), body)
	list := router_dispatch(&router, secure_form_test_request("GET", BROWSER_SESSIONS_PATH, "", "", alice, ""))
	testing.expect(t, strings.contains(list.body, sid) && strings.contains(list.body, `"backing":"desktop"`), list.body)

	viewer, viewer_ok := stream_test_pair(t)
	if !viewer_ok do return
	defer stream_test_pair_close(viewer)
	user_ws_ticket_store_put(&tickets, "desk_view", owner_auth, 60)
	viewer_req := Stream_Test_Viewer{&router, view_request(sid, "desk_view", UI_ORIGIN), viewer.hub}
	viewer_thread := thread.create_and_start_with_data(&viewer_req, stream_test_run_viewer, self_cleanup = false)
	defer stream_test_join(viewer_thread, viewer.peer)
	if !testing.expect(t, strings.contains(stream_test_http_header(viewer.peer), "101 Switching Protocols")) do return
	_, _ = to_bridge(t, bridge.peer, "browser_attach") // The bridge ignores it for a desktop session.
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_hello"`), `"backing":"desktop"`))
	from_bridge(&h, gen, contracts.Browser_Tab_State{sid, "https://example.test/desk", "Desk", false, false, false})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_tab_state"`), "Desk"))

	// A frame piece for the session is dropped (and acked on the viewers' behalf).
	piece := contracts.browser_encode_frame_piece({sid, 1, 0, 1, contracts.BROWSER_MIME_JPEG, transmute([]byte)string(FRAME_MARKER)}, context.temp_allocator)
	browser_bridge_frame_piece(&h, BRIDGE_ID, gen, piece)
	message, decoded = to_bridge(t, bridge.peer, "browser_frame_ack")
	ack, is_ack := message.(contracts.Browser_Frame_Ack)
	testing.expect(t, decoded && is_ack && ack.frame_seq == 1)
	// Native input taken by the desktop app reaches viewers as control state.
	from_bridge(&h, gen, contracts.Browser_Control_State{sid, {"viewer", "desktop"}})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_control_state"`), `"control":"another-viewer"`))
	expect_quiet(t, viewer.peer)

	// The desktop app quitting ends the session for its viewers.
	from_bridge(&h, gen, contracts.Browser_Session_Ended{sid, "source_error"})
	testing.expect(t, strings.contains(expect_text(t, viewer.peer, `"type":"browser_viewer_ended"`), `"reason":"source_error"`))
}

// The bridge picker learns each bridge's OS (as enrolled, ODIN_OS spelling) so
// a browser_unavailable refusal can show that OS's setup steps first. A bridge
// that never reported one is served an empty machine_os, never omitted.
@(test)
test_browser_bridges_report_machine_os :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, _ := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated) do return
	user_impl: sqlite.User_Repo_SQLite
	session_impl: sqlite.Session_Repo_SQLite
	bridge_impl: sqlite.Bridge_Repo_SQLite
	user_repo := sqlite.new_user_repository(&user_impl, &conn)
	session_repo := sqlite.new_session_repository(&session_impl, &conn)
	bridge_repo := sqlite.new_bridge_repository(&bridge_impl, &conn)
	clock := platform.Clock{now = proc(_: rawptr) -> string { return "2026-12-07T10:00:00Z" }}
	ids := http_test_id_generator()
	user_svc := users.new_user_service_basic(&user_repo, &clock, nil)
	_, saved, _ := iface.user_save(&user_repo, domain.User{user_id = "alice", name = "alice", status = .Active})
	if !testing.expect(t, saved) do return
	auth := auth_service.Auth_Service{users = &user_svc, clock = &clock, sessions = &session_repo,
		web = {enabled = true, ui_origin = UI_ORIGIN}}
	alice, a_ok := auth_service.mint_session(&auth, "alice", ensure_user = false)
	if !testing.expect(t, a_ok) do return
	features := `{"features":["browser_session_v1"]}`
	for row in ([]domain.Bridge{
		{bridge_id = "brg_mac", owner_user_id = "alice", label = "studio", machine_hostname = "studio", machine_os = "Darwin", capabilities_json = features, status = .Offline, created_at = "2026-12-07T10:00:00Z", updated_at = "2026-12-07T10:00:00Z"},
		{bridge_id = "brg_old", owner_user_id = "alice", machine_hostname = "old-box", capabilities_json = features, status = .Offline, created_at = "2026-12-07T09:00:00Z", updated_at = "2026-12-07T09:00:00Z"},
	}) {
		_, ok, _ := iface.bridge_save_bridge(&bridge_repo, row)
		if !testing.expect(t, ok, row.bridge_id) do return
	}
	bridges := bridge_service.new_bridge_service(&bridge_repo, &clock, &ids)
	router := new_router()
	defer router_free(&router)
	tickets := new_user_ws_ticket_store()
	defer user_ws_ticket_store_free(&tickets)
	tickets.auth = &auth
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	h := Bridge_Handlers{auth = &auth, bridges = &bridges, bridge_runtime_registry = &registry}
	defer browser_frames_destroy(&h)
	router_add_browser_sessions(&router, &h, &tickets)

	resp := router_dispatch(&router, secure_form_test_request("GET", BROWSER_API_PATH + "/bridges", "", "", alice, ""))
	testing.expect_value(t, resp.status, 200)
	testing.expect(t, strings.contains(resp.body, `"bridge_id":"brg_mac","label":"studio","machine_os":"Darwin"`), resp.body)
	testing.expect(t, strings.contains(resp.body, `"bridge_id":"brg_old","label":"old-box","machine_os":""`), resp.body)
	testing.expect(t, strings.contains(resp.body, `"supported":true`), resp.body)
}
