#+build !windows
package main

import "base:runtime"

import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

@(private = "file")
DESKTOP_TEST_SESSION :: "abcdefabcdefabcdefabcdefabcdef01"
@(private = "file")
DESKTOP_TEST_VIEW :: "VIEW0123456789ABCDEF0123456789AB"
@(private = "file")
DESKTOP_TEST_TOKEN :: "relayToken_0123456789-abcdefghij"

// ---- Hub traffic recorder ------------------------------------------------

@(private = "file")
desktop_test_sent: [dynamic]string

@(private = "file")
desktop_test_record :: proc(_: ^ws.Connection, message: contracts.Browser_Message) -> bool {
	encoded := contracts.browser_encode(message, runtime.heap_allocator())
	if encoded == nil do return false
	if desktop_test_sent == nil do desktop_test_sent = make([dynamic]string, runtime.heap_allocator())
	append(&desktop_test_sent, string(encoded))
	return true
}

// Drains the session registry to the recorder and returns everything sent so
// far, joined (temp), clearing the record.
@(private = "file")
desktop_test_drain :: proc() -> string {
	browser_hub_drain(nil, desktop_test_record)
	joined := strings.join(desktop_test_sent[:], "\n", context.temp_allocator)
	for s in desktop_test_sent do delete(s, runtime.heap_allocator())
	delete(desktop_test_sent)
	desktop_test_sent = nil
	return joined
}

@(private = "file")
desktop_test_owner :: proc(_: string) -> string { return "owner_1" }

@(private = "file")
desktop_test_idle :: proc() {}

@(private = "file")
desktop_test_idle_start :: proc(_: ^Browser_Session) -> ^thread.Thread { return thread.create_and_start(desktop_test_idle) }

@(private = "file")
desktop_test_probe_ok :: proc(port: u16, token: string) -> (string, bool) { return "fakebrowser", true }

@(private = "file")
desktop_test_probe_down :: proc(port: u16, token: string) -> (string, bool) { return "", false }

@(private = "file")
desktop_test_open_message :: proc(backing: string) -> string {
	backing_member := strings.concatenate({`,"backing":"`, backing, `"`}, context.temp_allocator) if backing != "" else ""
	return strings.concatenate({`{"type":"browser_open","protocol_version":1,"payload":{"session_id":"`, DESKTOP_TEST_SESSION,
		`","command_id":"c1","owner":"owner_1","instance":"","url":"https://desktop.example/"`, backing_member, `}}`}, context.temp_allocator)
}

@(private = "file")
desktop_test_control :: proc(id, action: string) -> bool {
	return browser_hub_receive(strings.concatenate({`{"type":"browser_control","protocol_version":1,"payload":{"session_id":"`, DESKTOP_TEST_SESSION,
		`","holder":{"kind":"viewer","id":"`, id, `"},"action":"`, action, `"}}`}, context.temp_allocator), desktop_test_idle_start, desktop_test_owner)
}

@(private = "file")
desktop_test_session :: proc() -> ^Browser_Session {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	return browser_find_locked(DESKTOP_TEST_SESSION)
}

@(private = "file")
desktop_test_holder :: proc(s: ^Browser_Session) -> (id: string, generation: u64) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	return strings.clone(s.control.holder.id, context.temp_allocator), s.control.generation
}

// Joins the test session's worker outside browser_mu, frees the session and
// forgets any registered relay.
@(private = "file")
desktop_test_cleanup :: proc() {
	worker: ^thread.Thread
	sync.mutex_lock(&browser_mu)
	if s := browser_find_locked(DESKTOP_TEST_SESSION); s != nil do worker = s.worker
	sync.mutex_unlock(&browser_mu)
	if worker != nil do thread.join(worker)
	sync.mutex_lock(&browser_mu)
	for &slot in browser_sessions {
		if slot == nil || slot.id != DESKTOP_TEST_SESSION do continue
		if slot.worker != nil do thread.destroy(slot.worker)
		browser_session_free(slot)
		slot = nil
	}
	for r in browser_orphan_results {
		delete(r.session_id, runtime.heap_allocator())
		delete(r.command_id, runtime.heap_allocator())
	}
	clear(&browser_orphan_results)
	delete(browser_desktop_relay.token, runtime.heap_allocator())
	browser_desktop_relay.port, browser_desktop_relay.token = 0, ""
	sync.mutex_unlock(&browser_mu)
	_ = desktop_test_drain()
}

// One JSONL request through the local endpoint's dispatcher.
@(private = "file")
desktop_test_jsonl :: proc(token, method, params: string) -> string {
	line := strings.concatenate({`{"v":1,"id":"r1","token":"`, token, `","method":"`, method, `","params":`, params, `}`}, context.temp_allocator)
	reply := bridge_local_endpoint_handle_jsonl_line(line)
	defer delete(reply)
	return strings.clone(reply, context.temp_allocator)
}

@(test)
test_browser_desktop_relay_url_and_auth :: proc(t: ^testing.T) {
	port, token, ok := browser_desktop_parse_relay("http://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN + "/")
	testing.expect(t, ok && port == 41234 && token == DESKTOP_TEST_TOKEN)
	_, _, ok = browser_desktop_parse_relay("http://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN)
	testing.expect(t, ok, "trailing slash is optional")
	for bad in ([?]string{
		"http://localhost:41234/" + DESKTOP_TEST_TOKEN + "/", // the relay binds 127.0.0.1 only
		"http://192.168.1.5:41234/" + DESKTOP_TEST_TOKEN + "/",
		"http://127.0.0.1.example:41234/" + DESKTOP_TEST_TOKEN + "/",
		"https://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN + "/",
		"http://127.0.0.1:0/" + DESKTOP_TEST_TOKEN + "/",
		"http://127.0.0.1:65536/" + DESKTOP_TEST_TOKEN + "/",
		"http://127.0.0.1:41234/short/",
		"http://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN + "/json/version",
		"http://127.0.0.1:41234/tok%2Fen0123456789abc/",
		"http://127.0.0.1/" + DESKTOP_TEST_TOKEN + "/",
	}) {
		_, _, accepted := browser_desktop_parse_relay(bad)
		testing.expectf(t, !accepted, "accepted %s", bad)
	}

	// The desktop methods need the desktop control token, not an agent's or none.
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer desktop_test_cleanup()
	bridge_desktop_control_mint()
	reply := desktop_test_jsonl("not-the-token", "desktop.browser.unregister", "{}")
	testing.expect(t, strings.contains(reply, `"code":"unauthenticated"`), reply)
	reply = desktop_test_jsonl(bridge_desktop_control_token, "desktop.browser.register", `{"relay":"http://10.0.0.1:41234/x/"}`)
	testing.expect(t, strings.contains(reply, `"code":"invalid"`), reply)
	reply = desktop_test_jsonl(bridge_desktop_control_token, "desktop.browser.launch", "{}")
	testing.expect(t, strings.contains(reply, `"code":"forbidden"`), reply)
	// A relay that does not answer is not registered.
	_, code := browser_desktop_register("http://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN + "/", desktop_test_probe_down)
	testing.expect_value(t, code, "unavailable")
	testing.expect_value(t, browser_desktop_relay.port, u16(0))
}

// Windows: the desktop app (Node net) cannot dial a Winsock AF_UNIX path, so
// desktop-browser.json carries the loopback tcp endpoint, or is not written.
// Elsewhere, and for the supervisor/agent endpoint everywhere, unix stays primary.
@(test)
test_browser_desktop_control_endpoint_per_os :: proc(t: ^testing.T) {
	cfg := Bridge_Local_Endpoint_Config{unix_socket_path = `C:\Users\u\AppData\Local\heimdall\run\bridge.sock`, loopback_host = "127.0.0.1", loopback_port = 49324}
	Case :: struct { windows, unix_started, loopback_started: bool, want: string }
	for c in ([?]Case{
		{true, true, true, "tcp:127.0.0.1:49324"},
		{true, false, true, "tcp:127.0.0.1:49324"},
		{true, true, false, ""}, // never an unusable unix: endpoint
		{true, false, false, ""},
		{false, true, true, `unix:C:\Users\u\AppData\Local\heimdall\run\bridge.sock`},
		{false, false, true, "tcp:127.0.0.1:49324"},
		{false, true, false, `unix:C:\Users\u\AppData\Local\heimdall\run\bridge.sock`},
		{false, false, false, ""},
	}) {
		got := bridge_desktop_control_endpoint_select(cfg, c.unix_started, c.loopback_started, windows = c.windows)
		testing.expectf(t, got == c.want, "windows=%v unix=%v loopback=%v: got %q want %q", c.windows, c.unix_started, c.loopback_started, got, c.want)
	}
	// The supervisor/agent selection does not depend on the OS: unix first.
	testing.expect_value(t, bridge_local_endpoint_select(cfg, true, true), `unix:C:\Users\u\AppData\Local\heimdall\run\bridge.sock`)
	testing.expect_value(t, bridge_local_endpoint_select(cfg, false, true), "tcp:127.0.0.1:49324")
	testing.expect_value(t, bridge_local_endpoint_select(cfg, false, false), "")
	// The default follows the build target.
	when ODIN_OS == .Windows {
		testing.expect_value(t, bridge_desktop_control_endpoint_select(cfg, true, true), "tcp:127.0.0.1:49324")
	} else {
		testing.expect_value(t, bridge_desktop_control_endpoint_select(cfg, true, true), `unix:C:\Users\u\AppData\Local\heimdall\run\bridge.sock`)
	}
	// Both descriptor forms honour the allocator, so a caller can own either.
	for prefer_unix in ([?]bool{true, false}) {
		owned := bridge_local_endpoint_env_value(cfg, prefer_unix, context.allocator)
		testing.expect(t, owned != "")
		delete(owned)
	}
}

// A run with no dialable desktop endpoint removes an earlier run's file.
@(test)
test_browser_desktop_control_publish_and_unpublish :: proc(t: ^testing.T) {
	// Publish mints the shared control token; serialize with the other desktop tests.
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	dir := fmt.tprintf("%s/desktop-control-%d", os.temp_dir(context.temp_allocator), time.to_unix_nanoseconds(time.now()))
	testing.expect(t, os.make_directory(dir) == nil)
	defer os.remove_all(dir)
	testing.expect(t, bridge_desktop_control_publish(dir, "tcp:127.0.0.1:49324"))
	path := bridge_desktop_control_path(dir)
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, rerr == nil)
	testing.expect(t, strings.contains(string(data), `"endpoint":"tcp:127.0.0.1:49324"`), string(data))
	bridge_desktop_control_unpublish(dir)
	testing.expect(t, !os.exists(path), "unpublish removes the control file")
	bridge_desktop_control_unpublish(dir) // a missing file is fine
}

@(test)
test_browser_desktop_sessions_registration_and_control :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer desktop_test_cleanup()

	// No desktop app registered: a desktop open fails, nothing is created.
	testing.expect(t, browser_hub_receive(desktop_test_open_message("desktop"), desktop_test_idle_start, desktop_test_owner))
	testing.expect(t, desktop_test_session() == nil)
	sent := desktop_test_drain()
	testing.expect(t, strings.contains(sent, `"ok":false,"code":"browser_unavailable"`), sent)

	relay := "http://127.0.0.1:41234/" + DESKTOP_TEST_TOKEN + "/"
	generation, code := browser_desktop_register(relay, desktop_test_probe_ok)
	testing.expect_value(t, code, "")
	again, _ := browser_desktop_register(relay, desktop_test_probe_ok)
	testing.expect_value(t, again, generation) // Repeating the registration changes nothing.

	testing.expect(t, browser_hub_receive(desktop_test_open_message("desktop"), desktop_test_idle_start, desktop_test_owner))
	s := desktop_test_session()
	if !testing.expect(t, s != nil) do return
	testing.expect(t, s.desktop && s.desktop_generation == generation)
	sync.mutex_lock(&browser_mu)
	clear(&s.commands) // What the worker does with the open.
	s.opened, s.announce_pending, s.control.dirty = true, true, true
	sync.mutex_unlock(&browser_mu)
	sent = desktop_test_drain()
	testing.expect(t, strings.contains(sent, `"type":"browser_session_announce"`) && strings.contains(sent, `"backing":"desktop"`), sent)

	// Viewers joining never start frames for a desktop session.
	testing.expect(t, browser_hub_receive(strings.concatenate({`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"`,
		DESKTOP_TEST_SESSION, `","max_width":0,"max_height":0}}`}, context.temp_allocator), desktop_test_idle_start, desktop_test_owner))
	testing.expect(t, !s.pacer.attached)

	// Bind: the webview's relay target.
	testing.expect_value(t, browser_desktop_bind(DESKTOP_TEST_SESSION, "bad target"), "invalid")
	testing.expect_value(t, browser_desktop_bind("ffffffffffffffffffffffffffffffff", DESKTOP_TEST_VIEW), "not_found")
	// Before the bind, every relay page is unshared for agents.
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "Input.dispatchKeyEvent", desktop = true), Browser_Agent_Verdict.Unshared)
	testing.expect_value(t, browser_desktop_bind(DESKTOP_TEST_SESSION, DESKTOP_TEST_VIEW), "")
	testing.expect_value(t, browser_desktop_bind(DESKTOP_TEST_SESSION, DESKTOP_TEST_VIEW), "")
	testing.expect_value(t, browser_desktop_bind(DESKTOP_TEST_SESSION, "VIEWOTHER"), "duplicate")

	// Agent input passes while nobody holds control, and draws the cursor.
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mousePressed", 640, 400}, desktop = true), Browser_Agent_Verdict.Pass)
	sent = desktop_test_drain()
	testing.expect(t, strings.contains(sent, `"type":"browser_cursor"`) && strings.contains(sent, `"kind":"click"`), sent)
	// The relay target is not a stream session, and other relay pages are unshared.
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "Input.dispatchKeyEvent"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check("VIEWOTHER", "Page.navigate", desktop = true), Browser_Agent_Verdict.Unshared)
	testing.expect_value(t, browser_agent_command_check("", "Input.dispatchKeyEvent", desktop = true), Browser_Agent_Verdict.Unshared)
	testing.expect_value(t, browser_agent_command_check("VIEWOTHER", "Runtime.evaluate", desktop = true), Browser_Agent_Verdict.Pass)

	// Native input reported by the desktop app is a person's take: it bumps the
	// generation and refuses agent input from then on.
	_, before := desktop_test_holder(s)
	testing.expect_value(t, browser_desktop_input(DESKTOP_TEST_SESSION, ""), "")
	holder, after := desktop_test_holder(s)
	testing.expect_value(t, holder, BROWSER_DESKTOP_VIEWER)
	testing.expect_value(t, after, before + 1)
	testing.expect_value(t, browser_desktop_input(DESKTOP_TEST_SESSION, ""), "") // Repeated input: no new generation.
	_, repeated := desktop_test_holder(s)
	testing.expect_value(t, repeated, after)
	sent = desktop_test_drain()
	testing.expect(t, strings.contains(sent, `"holder":{"kind":"viewer","id":"desktop"}`), sent)
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "Input.dispatchMouseEvent", desktop = true), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "DOM.getDocument", desktop = true), Browser_Agent_Verdict.Pass)
	// With the renderer's viewer ID, the take is that viewer's (it shows as "you").
	testing.expect_value(t, browser_desktop_input(DESKTOP_TEST_SESSION, "view_7"), "")
	holder, _ = desktop_test_holder(s)
	testing.expect_value(t, holder, "view_7")
	testing.expect_value(t, browser_desktop_input(DESKTOP_TEST_SESSION, "bad viewer"), "invalid")
	testing.expect(t, desktop_test_control("view_7", "release"))
	testing.expect_value(t, browser_agent_command_check(DESKTOP_TEST_VIEW, "Input.dispatchMouseEvent", desktop = true), Browser_Agent_Verdict.Pass)

	// The route agent.browser.* uses for this session: the relay and its target.
	route, routed := browser_session_cdp(DESKTOP_TEST_SESSION)
	testing.expect(t, routed && route.desktop && route.port == 41234 && route.prefix == "/" + DESKTOP_TEST_TOKEN && route.target == DESKTOP_TEST_VIEW)

	// A different relay (the app restarted) ends the old relay's sessions.
	_, code = browser_desktop_register("http://127.0.0.1:41235/" + DESKTOP_TEST_TOKEN + "/", desktop_test_probe_ok)
	testing.expect_value(t, code, "")
	sync.mutex_lock(&browser_mu)
	testing.expect_value(t, s.end_reason, "source_error")
	queued_close := len(s.commands) == 1 && s.commands[0].action == "close"
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, queued_close, "the worker is told to detach")
	_, routed = browser_session_cdp(DESKTOP_TEST_SESSION)
	testing.expect(t, !routed)
	browser_desktop_unregister()
	testing.expect_value(t, browser_desktop_relay.port, u16(0))
}

// ---- A fake desktop relay over real sockets ------------------------------

@(private = "file")
Fake_Relay :: struct {
	listener: net.TCP_Socket,
	port: int,
	mu: sync.Mutex,
	methods: [dynamic]string, // "<method>@<sessionId>" of every command received.
	clients: [dynamic]net.TCP_Socket,
	stopping: bool,
	next_session: int,
}

@(private = "file")
fake_relay: Fake_Relay

@(private = "file")
fake_relay_read_exact :: proc(sock: net.TCP_Socket, out: []byte) -> bool {
	got := 0
	for got < len(out) {
		n, err := net.recv_tcp(sock, out[got:])
		if err != nil || n <= 0 do return false
		got += n
	}
	return true
}

@(private = "file")
fake_relay_send :: proc(sock: net.TCP_Socket, payload: string) -> bool {
	_, err := net.send_tcp(sock, browser_ws_text_frame(transmute([]byte)payload))
	return err == nil
}

@(private = "file")
fake_relay_http :: proc(sock: net.TCP_Socket, status: int, body: string) {
	reply := fmt.tprintf("HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(body), body)
	_, _ = net.send_tcp(sock, transmute([]byte)reply)
}

// Like Node's http server when the handler sets no length: chunked, in two chunks.
@(private = "file")
fake_relay_http_chunked :: proc(sock: net.TCP_Socket, body: string) {
	half := len(body) / 2
	reply := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n%x\r\n%s\r\n%x;ext=1\r\n%s\r\n0\r\n\r\n",
		half, body[:half], len(body) - half, body[half:])
	_, _ = net.send_tcp(sock, transmute([]byte)reply)
}

@(private = "file")
fake_relay_serve :: proc(sock: net.TCP_Socket) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	request := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for !strings.contains(string(request[:]), "\r\n\r\n") {
		n, err := net.recv_tcp(sock, buf[:])
		if err != nil || n <= 0 do return
		append(&request, ..buf[:n])
	}
	head := string(request[:])
	lines := strings.split_lines(head, context.temp_allocator)
	path := strings.split(lines[0], " ", context.temp_allocator)[1]
	host, key := "", ""
	for line in lines {
		lower := strings.to_lower(line, context.temp_allocator)
		if strings.has_prefix(lower, "host:") do host = strings.trim_space(line[len("host:"):])
		if strings.has_prefix(lower, "sec-websocket-key:") do key = strings.trim_space(line[len("sec-websocket-key:"):])
	}
	// Like the app's relay: exactly its own address, and the token first.
	if host != fmt.tprintf("127.0.0.1:%d", fake_relay.port) {
		fake_relay_http(sock, 403, "")
		return
	}
	prefix :: "/" + DESKTOP_TEST_TOKEN
	if !strings.has_prefix(path, prefix + "/") {
		fake_relay_http(sock, 404, "")
		return
	}
	rest := path[len(prefix):]
	base := fmt.tprintf("ws://127.0.0.1:%d%s", fake_relay.port, prefix)
	if key == "" {
		switch rest {
		case "/json/version":
			fake_relay_http_chunked(sock, strings.concatenate({`{"Browser":"Fake","webSocketDebuggerUrl":"`, base, `/devtools/browser/fakebrowser"}`}, context.temp_allocator))
		case "/json/list":
			fake_relay_http(sock, 200, strings.concatenate({`[{"id":"`, DESKTOP_TEST_VIEW, `","type":"page","webSocketDebuggerUrl":"`, base, `/devtools/page/`, DESKTOP_TEST_VIEW, `"}]`}, context.temp_allocator))
		case:
			fake_relay_http(sock, 404, "")
		}
		return
	}
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)strings.concatenate({key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"}, context.temp_allocator))
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])
	accept := base64.encode(digest[:], allocator = context.temp_allocator)
	reply := fmt.tprintf("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept)
	if _, err := net.send_tcp(sock, transmute([]byte)reply); err != nil do return
	for {
		hdr: [2]byte
		if !fake_relay_read_exact(sock, hdr[:]) do return
		length := u64(hdr[1] & 0x7f)
		if length == 126 {
			ext: [2]byte
			if !fake_relay_read_exact(sock, ext[:]) do return
			length = u64(ext[0]) << 8 | u64(ext[1])
		} else if length == 127 {
			return
		}
		mask: [4]byte
		if hdr[1] & 0x80 == 0 || !fake_relay_read_exact(sock, mask[:]) do return
		payload := make([]byte, int(length), context.temp_allocator)
		if !fake_relay_read_exact(sock, payload) do return
		for i in 0..<len(payload) do payload[i] ~= mask[i % 4]
		if hdr[0] & 0x0f == 8 do return
		if hdr[0] & 0x0f != 1 do continue
		cmd: struct {id: int, method, sessionId: string, params: struct {targetId, sessionId: string}}
		if json.unmarshal(payload, &cmd, allocator = context.temp_allocator) != nil do return
		sync.mutex_lock(&fake_relay.mu)
		append(&fake_relay.methods, strings.concatenate({cmd.method, "@", cmd.sessionId}))
		fake_relay.next_session += 1
		next := fake_relay.next_session
		sync.mutex_unlock(&fake_relay.mu)
		session_member := strings.concatenate({`,"sessionId":"`, cmd.sessionId, `"`}, context.temp_allocator) if cmd.sessionId != "" else ""
		id := fmt.tprint(cmd.id)
		result := strings.concatenate({`{"echo":"`, cmd.method, `"}`}, context.temp_allocator)
		switch cmd.method {
		case "Target.attachToTarget":
			sid := fmt.tprintf("RS%d", next)
			event := strings.concatenate({`{"method":"Target.attachedToTarget","params":{"sessionId":"`, sid,
				`","targetInfo":{"targetId":"`, cmd.params.targetId, `","type":"page"},"waitingForDebugger":false}}`}, context.temp_allocator)
			if !fake_relay_send(sock, event) do return
			result = strings.concatenate({`{"sessionId":"`, sid, `"}`}, context.temp_allocator)
		case "Target.detachFromTarget":
			event := strings.concatenate({`{"method":"Target.detachedFromTarget","params":{"sessionId":"`, cmd.params.sessionId, `"}}`}, context.temp_allocator)
			if !fake_relay_send(sock, event) do return
			result = "{}"
		case "Page.getNavigationHistory":
			result = `{"currentIndex":0,"entries":[{"id":1,"url":"https://desktop.example/","title":"Desktop page"}]}`
		case "Page.getLayoutMetrics":
			result = `{"cssLayoutViewport":{"clientWidth":1000,"clientHeight":500}}`
		}
		if !fake_relay_send(sock, strings.concatenate({`{"id":`, id, `,"result":`, result, session_member, `}`}, context.temp_allocator)) do return
		free_all(context.temp_allocator)
	}
}

@(private = "file")
fake_relay_client :: proc(sock: net.TCP_Socket) {
	fake_relay_serve(sock)
	net.close(sock)
}

@(private = "file")
fake_relay_accept :: proc() {
	for {
		client, _, err := net.accept_tcp(fake_relay.listener)
		if err != nil || sync.atomic_load(&fake_relay.stopping) {
			if err == nil do net.close(client)
			return
		}
		sync.mutex_lock(&fake_relay.mu)
		append(&fake_relay.clients, client)
		sync.mutex_unlock(&fake_relay.mu)
		if thread.create_and_start_with_poly_data(client, fake_relay_client, self_cleanup = true) == nil do net.close(client)
	}
}

// The desktop app quitting: the listener and every connection go away.
@(private = "file")
fake_relay_stop :: proc(accepting: ^thread.Thread) {
	if sync.atomic_exchange(&fake_relay.stopping, true) do return
	if wake, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, fake_relay.port}); err == nil do net.close(wake)
	thread.join(accepting)
	thread.destroy(accepting)
	net.close(fake_relay.listener)
	sync.mutex_lock(&fake_relay.mu)
	for c in fake_relay.clients do _ = net.shutdown(c, .Both)
	sync.mutex_unlock(&fake_relay.mu)
}

@(private = "file")
fake_relay_methods :: proc() -> string {
	sync.mutex_lock(&fake_relay.mu)
	defer sync.mutex_unlock(&fake_relay.mu)
	return strings.join(fake_relay.methods[:], ",", context.temp_allocator)
}

@(private = "file")
desktop_test_no_upstream :: proc() -> (u16, bool) { return 0, false }

// Reads until the reply with this id (raw JSON, temp), skipping events.
@(private = "file")
desktop_test_reply :: proc(conn: ^httpc.WebSocket, id: int) -> (string, bool) {
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		complete, read_ok := stream_cdp_read(conn, &buf)
		if !read_ok do return "", false
		if !complete { time.sleep(2 * time.Millisecond); continue }
		reply: struct {id: int}
		if json.unmarshal(buf[:], &reply, allocator = context.temp_allocator) == nil && reply.id == id {
			return strings.clone(string(buf[:]), context.temp_allocator), true
		}
		clear(&buf)
	}
	return "", false
}

// Waits (draining to the recorder) until sent Hub traffic contains want.
@(private = "file")
desktop_test_await_sent :: proc(want: string, timeout := 5 * time.Second) -> (string, bool) {
	all := make([dynamic]string, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		append(&all, desktop_test_drain())
		joined := strings.join(all[:], "\n", context.temp_allocator)
		if strings.contains(joined, want) do return joined, true
		time.sleep(10 * time.Millisecond)
	}
	return strings.join(all[:], "\n", context.temp_allocator), false
}

// A desktop-backed session end to end over real sockets: the desktop app
// registers its relay and binds the webview through the local endpoint, the
// session worker drives the page through the relay, an agent drives it
// through the CDP proxy's /desktop/ route with the same control refusal,
// generation bump and cursor events as a stream session, and the app quitting
// ends the session (source_error) and the registration.
@(test)
test_browser_desktop_session_through_relay :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer desktop_test_cleanup()

	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	bound, _ := net.bound_endpoint(listener)
	fake_relay = {listener = listener, port = bound.port, methods = make([dynamic]string, runtime.heap_allocator()),
		clients = make([dynamic]net.TCP_Socket, runtime.heap_allocator())}
	accepting := thread.create_and_start(fake_relay_accept)
	defer {
		fake_relay_stop(accepting)
		for m in fake_relay.methods do delete(m, runtime.heap_allocator())
		delete(fake_relay.methods)
		delete(fake_relay.clients)
	}

	// The desktop app registers its relay (the bridge probes it) ...
	bridge_desktop_control_mint()
	token := bridge_desktop_control_token
	relay := fmt.tprintf("http://127.0.0.1:%d/%s/", fake_relay.port, DESKTOP_TEST_TOKEN)
	reply := desktop_test_jsonl(token, "desktop.browser.register", strings.concatenate({`{"relay":"`, relay, `"}`}, context.temp_allocator))
	testing.expect(t, strings.contains(reply, `"registered":true`), reply)

	// ... the Hub opens a desktop session, answered before the webview exists ...
	testing.expect(t, browser_hub_receive(desktop_test_open_message("desktop"), browser_session_start_worker, desktop_test_owner))
	sent, got := desktop_test_await_sent(`"type":"browser_session_announce"`)
	testing.expect(t, got && strings.contains(sent, `"command_id":"c1","ok":true`) && strings.contains(sent, `"backing":"desktop"`), sent)

	// ... and the app binds the webview it created for the session.
	reply = desktop_test_jsonl(token, "desktop.browser.bind", strings.concatenate({`{"session_id":"`, DESKTOP_TEST_SESSION, `","target_id":"`, DESKTOP_TEST_VIEW, `"}`}, context.temp_allocator))
	testing.expect(t, strings.contains(reply, `"bound":true`), reply)
	sent, got = desktop_test_await_sent(`"title":"Desktop page"`)
	testing.expect(t, got && strings.contains(sent, `"url":"https://desktop.example/"`), sent)
	s := desktop_test_session()
	if !testing.expect(t, s != nil) do return
	for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
		sync.mutex_lock(&browser_mu)
		sized := s.control.viewport_w == 1000
		sync.mutex_unlock(&browser_mu)
		if sized do break
		time.sleep(10 * time.Millisecond)
	}
	methods := fake_relay_methods()
	testing.expect(t, strings.contains(methods, "Target.setDiscoverTargets@,Target.attachToTarget@") && strings.contains(methods, "Page.enable@RS"), methods)
	testing.expect(t, !strings.contains(methods, "Page.startScreencast") && !strings.contains(methods, "Target.createTarget"), methods)

	// The agent reaches the webview through the proxy's /desktop/ route; the
	// shared browser is never involved.
	server: Browser_Proxy_Server
	if !testing.expect(t, browser_proxy_listen(&server, desktop_test_no_upstream)) do return
	serving := thread.create_and_start_with_poly_data(&server, browser_proxy_serve)
	defer {
		browser_proxy_stop(&server)
		thread.join(serving)
		thread.destroy(serving)
		net.close(server.socket)
	}
	url, _ := httpc.url_from_parts("http", "127.0.0.1", int(server.port))
	resp, err := httpc.send({method = .GET, url = url, path = {"desktop", "json", "version"}, timeout_ms = 3000, max_response_bytes = 16 * 1024})
	defer httpc.response_destroy(&resp)
	testing.expect(t, err == .None && resp.status == 200)
	testing.expect(t, !strings.contains(string(resp.body), DESKTOP_TEST_TOKEN), "the relay token never reaches the agent")
	info: struct {webSocketDebuggerUrl: string}
	_ = json.unmarshal(resp.body, &info, allocator = context.temp_allocator)
	testing.expect_value(t, info.webSocketDebuggerUrl, fmt.tprintf("ws://127.0.0.1:%d/desktop/devtools/browser/fakebrowser", server.port))
	// The relay answered chunked: the agent gets one plain body with its length
	// (Node clients such as Playwright reject Content-Length with Transfer-Encoding).
	raw_version := desktop_test_raw_http(server.port, "GET /desktop/json/version HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
	raw_head, _, raw_body := strings.partition(raw_version, "\r\n\r\n")
	testing.expect(t, strings.has_prefix(raw_head, "HTTP/1.1 200") && !strings.contains(strings.to_lower(raw_head, context.temp_allocator), "transfer-encoding"), raw_head)
	testing.expect(t, strings.contains(raw_head, fmt.tprintf("Content-Length: %d", len(raw_body))) && strings.has_prefix(raw_body, "{") && strings.has_suffix(raw_body, "}"), raw_version)
	list, list_err := httpc.send({method = .GET, url = url, path = {"desktop", "json", "list"}, timeout_ms = 3000, max_response_bytes = 16 * 1024})
	defer httpc.response_destroy(&list)
	testing.expect(t, list_err == .None && strings.contains(string(list.body), fmt.tprintf("ws://127.0.0.1:%d/desktop/devtools/page/%s", server.port, DESKTOP_TEST_VIEW)), string(list.body))

	conn, ws_err, _ := httpc.websocket_connect(info.webSocketDebuggerUrl, "", 3000)
	if !testing.expectf(t, ws_err == .None, "websocket through the proxy: %v", ws_err) do return
	defer httpc.websocket_close(&conn)
	testing.expect(t, stream_cdp_send(&conn, strings.concatenate({`{"id":1,"method":"Target.attachToTarget","params":{"targetId":"`, DESKTOP_TEST_VIEW, `","flatten":true}}`}, context.temp_allocator)))
	raw, replied := desktop_test_reply(&conn, 1)
	attached: struct {result: struct {sessionId: string}}
	_ = json.unmarshal(transmute([]byte)raw, &attached, allocator = context.temp_allocator)
	agent_session := attached.result.sessionId
	if !testing.expect(t, replied && agent_session != "", raw) do return

	click := strings.concatenate({`{"id":2,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":500,"y":250,"button":"left","clickCount":1},"sessionId":"`, agent_session, `"}`}, context.temp_allocator)
	testing.expect(t, stream_cdp_send(&conn, click))
	raw, replied = desktop_test_reply(&conn, 2)
	testing.expect(t, replied && strings.contains(raw, `"echo":"Input.dispatchMouseEvent"`), raw)
	sent, got = desktop_test_await_sent(`"type":"browser_cursor"`)
	// (500, 250) in the webview's 1000x500 viewport, from the relay's layout metrics.
	testing.expect(t, got && strings.contains(sent, `"x":0.5000000000000000,"y":0.5000000000000000,"kind":"click"`), sent)

	// The person clicks into the webview: the app reports it, control moves to
	// the person with a new generation, and the agent's input is refused.
	_, before := desktop_test_holder(s)
	reply = desktop_test_jsonl(token, "desktop.browser.input", strings.concatenate({`{"session_id":"`, DESKTOP_TEST_SESSION, `"}`}, context.temp_allocator))
	testing.expect(t, strings.contains(reply, `"taken":true`), reply)
	holder, after := desktop_test_holder(s)
	testing.expect(t, holder == BROWSER_DESKTOP_VIEWER && after == before + 1)
	sent, got = desktop_test_await_sent(`"type":"browser_control_state"`)
	testing.expect(t, got && strings.contains(sent, `"id":"desktop"`), sent)
	testing.expect(t, stream_cdp_send(&conn, strings.replace_all(click, `"id":2`, `"id":3`, context.temp_allocator) or_else ""))
	raw, replied = desktop_test_reply(&conn, 3)
	testing.expect(t, replied && strings.contains(raw, `-32000`) && strings.contains(raw, "human has control, wait"), raw)
	testing.expect(t, stream_cdp_send(&conn, strings.concatenate({`{"id":4,"method":"Runtime.evaluate","params":{"expression":"1"},"sessionId":"`, agent_session, `"}`}, context.temp_allocator)))
	raw, replied = desktop_test_reply(&conn, 4)
	testing.expect(t, replied && strings.contains(raw, `"echo":"Runtime.evaluate"`), raw)

	// A relay page that is no shared session cannot be driven at all.
	other, other_err, _ := httpc.websocket_connect(fmt.tprintf("ws://127.0.0.1:%d/desktop/devtools/page/VIEWNOTSHARED", server.port), "", 3000)
	if testing.expect(t, other_err == .None) {
		defer httpc.websocket_close(&other)
		testing.expect(t, stream_cdp_send(&other, `{"id":5,"method":"Input.insertText","params":{"text":"x"}}`))
		raw, replied = desktop_test_reply(&other, 5)
		testing.expect(t, replied && strings.contains(raw, "not a shared browser session yet"), raw)
	}

	// The agent browser commands (`ham-ctl browser`) see the desktop tab and
	// are refused the same way while the person holds control.
	{
		context.allocator = context.temp_allocator // The commands allocate like the local endpoint's arena.
		agent := Browser_Agent_Caller{owner = "owner_1", instance = "inst_desktop_agent", run_count = 1}
		tabs, _, _ := browser_agent_run("tabs", {}, agent)
		testing.expect(t, strings.contains(tabs, DESKTOP_TEST_SESSION) && strings.contains(tabs, `"backing":"desktop"`), tabs)
		press := Browser_Agent_Params{session_id = DESKTOP_TEST_SESSION, key = "Enter"}
		_, code, _ := browser_agent_run("press", press, agent)
		testing.expect_value(t, code, BROWSER_AGENT_HUMAN_CONTROL)

		// Released, the agent drives the webview again.
		testing.expect(t, desktop_test_control(BROWSER_DESKTOP_VIEWER, "release"))
		pressed, press_code, press_message := browser_agent_run("press", press, agent)
		testing.expect(t, press_code == "" && strings.contains(pressed, `"done":"press"`), press_message)
	}
	testing.expect(t, stream_cdp_send(&conn, strings.replace_all(click, `"id":2`, `"id":6`, context.temp_allocator) or_else ""))
	raw, replied = desktop_test_reply(&conn, 6)
	testing.expect(t, replied && strings.contains(raw, `"echo":"Input.dispatchMouseEvent"`), raw)
	methods = fake_relay_methods()
	testing.expect_value(t, strings.count(methods, "Input.dispatchMouseEvent@"), 2) // The refused click never reached the relay.
	testing.expect(t, !strings.contains(methods, "Input.insertText"), methods)
	// Key down and up from the released press only: the refused press sent nothing.
	testing.expectf(t, strings.count(methods, "Input.dispatchKeyEvent@") == 2, "%s", methods)

	// The desktop app quits: the session ends with source_error and the
	// registration is dropped, so new desktop opens fail fast.
	fake_relay_stop(accepting)
	sent, got = desktop_test_await_sent(`"type":"browser_session_ended"`, 10 * time.Second)
	testing.expect(t, got && strings.contains(sent, `"reason":"source_error"`), sent)
	for start := time.tick_now(); time.tick_since(start) < 5 * time.Second; {
		_, _, registered := browser_desktop_relay_current()
		if !registered do break
		time.sleep(10 * time.Millisecond)
	}
	_, _, registered := browser_desktop_relay_current()
	testing.expect(t, !registered, "a relay that stopped answering is unregistered")
	answer := strings.clone(string(desktop_test_raw_http(server.port, "GET /desktop/json/version HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")), context.temp_allocator)
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 502"), answer)
}

@(private = "file")
desktop_test_raw_http :: proc(port: u16, request: string) -> string {
	raw, dial_err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, int(port)})
	if dial_err != nil do return ""
	defer net.close(raw)
	_, _ = net.send_tcp(raw, transmute([]byte)request)
	// The proxy closes after its reply: read it whole.
	answer := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for len(answer) < 64 * 1024 {
		n, err := net.recv_tcp(raw, buf[:])
		if err != nil || n <= 0 do break
		append(&answer, ..buf[:n])
	}
	return string(answer[:])
}
