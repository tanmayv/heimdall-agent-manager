#+build !windows
#+feature dynamic-literals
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

// Tests that use the package-global session registry, or drive a real
// Chromium, hold this for their whole run, so the test runner's threads never
// interleave them (two browsers at once make the real-browser timing flaky).
browser_test_registry_mu: sync.Mutex

CONTROL_TEST_SESSION :: "fedcba9876543210fedcba9876543210"
CONTROL_TEST_TARGET :: "TARGET0123456789"

@(private = "file")
control_test_sent: [dynamic]string

@(private = "file")
control_test_record :: proc(_: ^ws.Connection, message: contracts.Browser_Message) -> bool {
	encoded := contracts.browser_encode(message, runtime.heap_allocator())
	if encoded == nil do return false
	if control_test_sent == nil do control_test_sent = make([dynamic]string, runtime.heap_allocator())
	append(&control_test_sent, string(encoded))
	return true
}

@(private = "file")
control_test_take_sent :: proc() -> []string {
	out := control_test_sent[:]
	control_test_sent = nil
	return out
}

@(private = "file")
control_test_free_sent :: proc(sent: []string) {
	for s in sent do delete(s, runtime.heap_allocator())
	delete(sent, runtime.heap_allocator())
}

@(private = "file")
control_test_owner :: proc(_: string) -> string { return "owner_1" }

@(private = "file")
control_test_idle :: proc() {}

@(private = "file")
control_test_start :: proc(_: ^Browser_Session) -> ^thread.Thread { return thread.create_and_start(control_test_idle) }

@(private = "file")
control_test_msg :: proc(kind, payload: string) -> string {
	return strings.concatenate({`{"type":"`, kind, `","protocol_version":1,"payload":`, payload, "}"}, context.temp_allocator)
}

@(private = "file")
control_test_send :: proc(kind, payload: string) -> bool {
	return browser_hub_receive(control_test_msg(kind, payload), control_test_start, control_test_owner)
}

@(private = "file")
control_test_control :: proc(kind, id, action: string) -> bool {
	return control_test_send("browser_control", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION,
		`","holder":{"kind":"`, kind, `","id":"`, id, `"},"action":"`, action, `"}`}, context.temp_allocator))
}

@(private = "file")
control_test_click :: proc(viewer: string) -> bool {
	return control_test_send("browser_input", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION, `","viewer":"`, viewer,
		`","events":[{"kind":"pointer","action":"down","button":0,"x":0.5,"y":0.5},{"kind":"pointer","action":"up","button":0,"x":0.5,"y":0.5}]}`},
		context.temp_allocator))
}

@(private = "file")
control_test_holder :: proc(s: ^Browser_Session) -> (holder: contracts.Browser_Holder, generation: u64, queued: int) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	return {s.control.holder.kind, strings.clone(s.control.holder.id, context.temp_allocator)}, s.control.generation, s.control.input.count
}

@(private = "file")
control_test_open :: proc(t: ^testing.T) -> ^Browser_Session {
	ok := control_test_send("browser_open", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION,
		`","command_id":"c1","owner":"owner_1","instance":"","url":"https://example.com/"}`}, context.temp_allocator))
	testing.expect(t, ok)
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(CONTROL_TEST_SESSION)
	if s == nil do return nil
	// What the worker does once the tab exists.
	clear(&s.commands)
	s.target = strings.clone(CONTROL_TEST_TARGET, runtime.heap_allocator())
	s.opened, s.announce_pending, s.control.dirty = true, true, true
	return s
}

@(private = "file")
control_test_close :: proc() {
	// Join the worker without browser_mu: a real session worker takes it.
	worker: ^thread.Thread
	sync.mutex_lock(&browser_mu)
	if s := browser_find_locked(CONTROL_TEST_SESSION); s != nil do worker = s.worker
	sync.mutex_unlock(&browser_mu)
	if worker != nil do thread.join(worker)
	sync.mutex_lock(&browser_mu)
	for &slot in browser_sessions {
		if slot == nil || slot.id != CONTROL_TEST_SESSION do continue
		if slot.worker != nil do thread.destroy(slot.worker)
		browser_session_free(slot)
		slot = nil
	}
	sync.mutex_unlock(&browser_mu)
	control_test_free_sent(control_test_take_sent())
}

@(private = "file")
control_test_contains :: proc(t: ^testing.T, got: []string, want: ..string, loc := #caller_location) {
	if !testing.expectf(t, len(got) == len(want), "sent %d messages, want %d: %v", len(got), len(want), got, loc = loc) do return
	for w, i in want do testing.expectf(t, strings.contains(got[i], w), "message %d: %s does not contain %s", i, got[i], w, loc = loc)
}

// Checks sent messages are agent cursor events at these normalized points.
@(private = "file")
control_test_cursors :: proc(t: ^testing.T, got: []string, want: ..contracts.Browser_Cursor, loc := #caller_location) {
	if !testing.expectf(t, len(got) == len(want), "sent %d messages, want %d: %v", len(got), len(want), got, loc = loc) do return
	for w, i in want {
		message: struct {type: string, payload: contracts.Browser_Cursor}
		parsed := json.unmarshal(transmute([]byte)got[i], &message, allocator = context.temp_allocator) == nil
		c := message.payload
		testing.expectf(t, parsed && message.type == "browser_cursor" && c.session_id == CONTROL_TEST_SESSION &&
			abs(c.x - w.x) < 1e-9 && abs(c.y - w.y) < 1e-9 && c.kind == w.kind, "message %d: %s, want %v", i, got[i], w, loc = loc)
	}
}

@(test)
test_browser_control_state_machine :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer control_test_close()
	s := control_test_open(t)
	if s == nil do return
	// Before any Page.getLayoutMetrics reply, coordinates refer to the size the
	// tab is created with (the cursor checks below rely on it).
	sync.mutex_lock(&browser_mu)
	viewport_w, viewport_h := s.control.viewport_w, s.control.viewport_h
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, viewport_w, f64(contracts.BROWSER_DEFAULT_WIDTH))
	testing.expect_value(t, viewport_h, f64(contracts.BROWSER_DEFAULT_HEIGHT))

	// Open reports announce, then control state (unclaimed); tab state is not dirty.
	browser_hub_drain(nil, control_test_record)
	sent := control_test_take_sent()
	control_test_contains(t, sent, `"type":"browser_session_announce"`, `"holder":{"kind":"none","id":""}`)
	control_test_free_sent(sent)

	// A viewer operating an unclaimed tab takes control with its first input.
	testing.expect(t, control_test_click("v1"))
	holder, generation, queued := control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"viewer", "v1"})
	testing.expect_value(t, generation, 1)
	testing.expect_value(t, queued, 2)
	// Input from a viewer without control is dropped.
	testing.expect(t, control_test_click("v2"))
	_, _, queued = control_test_holder(s)
	testing.expect_value(t, queued, 2)

	// An agent never preempts a person; the refusal still reports the state.
	testing.expect(t, control_test_control("agent", "inst_1", "take"))
	holder, generation, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"viewer", "v1"})
	testing.expect_value(t, generation, 1)
	browser_hub_drain(nil, control_test_record)
	sent = control_test_take_sent()
	control_test_contains(t, sent, `"holder":{"kind":"viewer","id":"v1"}`)
	control_test_free_sent(sent)

	// Agent commands: input and navigation are refused while a person holds
	// control; reads pass; tabs that are not sessions are not gated.
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mousePressed", 10, 10}), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.insertText"), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Page.navigate"), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Page.close"), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Target.closeTarget"), Browser_Agent_Verdict.Refuse)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Runtime.evaluate"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Page.captureScreenshot"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.setInterceptDrags"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check("OTHERTARGET", "Input.dispatchMouseEvent"), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check("", "Input.dispatchMouseEvent"), Browser_Agent_Verdict.Pass)

	// Another person takes over: the generation moves on and input queued
	// for the previous holder is discarded, never dispatched.
	testing.expect(t, control_test_control("viewer", "v2", "take"))
	holder, generation, queued = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"viewer", "v2"})
	testing.expect_value(t, generation, 2)
	testing.expect_value(t, queued, 0)
	_, _, has_input := browser_control_next_input(s)
	testing.expect(t, !has_input, "nothing queued under the old holder is left")
	// Only the holder releases.
	testing.expect(t, control_test_control("viewer", "v1", "release"))
	holder, _, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"viewer", "v2"})
	// The holder's input is dispatched in order.
	testing.expect(t, control_test_click("v2"))
	event, event_generation, next_ok := browser_control_next_input(s)
	testing.expect_value(t, event_generation, 2)
	pointer, is_pointer := event.(contracts.Stream_Input_Pointer)
	testing.expect(t, next_ok && is_pointer && pointer.action == "down", "first queued event is the press")
	stream_input_release(event)
	testing.expect(t, control_test_control("viewer", "v2", "release"))
	holder, generation, queued = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"none", ""})
	testing.expect_value(t, generation, 3)
	testing.expect_value(t, queued, 0)
	control_test_free_sent(control_test_take_sent())
	browser_hub_drain(nil, control_test_record)
	control_test_free_sent(control_test_take_sent())

	// Unclaimed: agent input passes and becomes cursor events. Consecutive
	// moves collapse; a press is a click; coordinates are normalized.
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mouseMoved", 100, 100}), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mouseMoved", 640, 400}), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mousePressed", 1280, 0}), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mouseReleased", 1280, 0}), Browser_Agent_Verdict.Pass)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent", Browser_Agent_Mouse{"mouseMoved", 5000, -3}), Browser_Agent_Verdict.Pass)
	browser_hub_drain(nil, control_test_record)
	sent = control_test_take_sent()
	control_test_cursors(t, sent,
		{x = 0.5, y = 0.5, kind = "move"},
		{x = 1, y = 0, kind = "click"},
		{x = 1, y = 0, kind = "move"})
	control_test_free_sent(sent)

	// An agent holding control keeps viewers' input out until a person takes
	// control explicitly, which preempts the agent.
	testing.expect(t, control_test_control("agent", "inst_1", "take"))
	testing.expect(t, control_test_click("v1"))
	holder, generation, queued = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"agent", "inst_1"})
	testing.expect_value(t, generation, 4)
	testing.expect_value(t, queued, 0)
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchKeyEvent"), Browser_Agent_Verdict.Pass)
	testing.expect(t, control_test_control("viewer", "v1", "take"))
	holder, generation, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"viewer", "v1"})
	testing.expect_value(t, generation, 5)

	// Presence: the last viewer leaving drops a viewer holder; an agent keeps it.
	testing.expect(t, control_test_send("browser_detach", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION, `"}`}, context.temp_allocator)))
	holder, _, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"none", ""})
	testing.expect(t, control_test_control("agent", "inst_1", "take"))
	testing.expect(t, control_test_send("browser_detach", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION, `"}`}, context.temp_allocator)))
	holder, _, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"agent", "inst_1"})

	// A Hub disconnect drops a viewer holder; the reconnect re-announces in
	// order: announce, tab state, control state.
	testing.expect(t, control_test_control("viewer", "v3", "take"))
	browser_hub_drain(nil, control_test_record)
	control_test_free_sent(control_test_take_sent())
	browser_connection(false)
	holder, _, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"none", ""})
	browser_connection(true)
	browser_hub_drain(nil, control_test_record)
	sent = control_test_take_sent()
	control_test_contains(t, sent, `"type":"browser_session_announce"`, `"type":"browser_tab_state"`, `"holder":{"kind":"none","id":""}`)
	control_test_free_sent(sent)

	// Control for unknown or ended sessions is ignored.
	sync.mutex_lock(&browser_mu)
	s.ended = true
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, control_test_control("viewer", "v1", "take"))
	holder, _, _ = control_test_holder(s)
	testing.expect_value(t, holder, contracts.Browser_Holder{"none", ""})
	testing.expect_value(t, browser_agent_command_check(CONTROL_TEST_TARGET, "Input.dispatchMouseEvent"), Browser_Agent_Verdict.Pass)
}

// ---- Proxy: framing, HTTP rewriting, decisions ---------------------------

@(test)
test_browser_proxy_frames_and_http :: proc(t: ^testing.T) {
	// Masked client frame, 7-bit length.
	f, complete, ok := browser_ws_parse_frame({0x81, 0x85, 1, 2, 3, 4, 'h', 'e', 'l', 'l', 'o'})
	testing.expect(t, complete && ok && f.fin && f.masked && f.opcode == 1 && f.header == 6 && f.length == 5)
	_, complete, ok = browser_ws_parse_frame({0x81})
	testing.expect(t, !complete && ok, "one byte is an incomplete header")
	_, complete, ok = browser_ws_parse_frame({0x81, 0xfe, 0x01})
	testing.expect(t, !complete && ok, "16-bit length needs two more bytes")
	_, _, ok = browser_ws_parse_frame({0xc1, 0x05}) // RSV1: compression was never negotiated.
	testing.expect(t, !ok)
	_, _, ok = browser_ws_parse_frame({0x89, 0x7e, 0, 200}) // Control frames are at most 125 bytes.
	testing.expect(t, !ok)
	_, _, ok = browser_ws_parse_frame({0x83, 0x00}) // Reserved opcode.
	testing.expect(t, !ok)
	big := make([]byte, 70_000, context.temp_allocator)
	frame := browser_ws_text_frame(big)
	f, complete, ok = browser_ws_parse_frame(frame)
	testing.expect(t, complete && ok && !f.masked && f.header == 10 && f.length == 70_000 && len(frame) == 70_010)
	frame = browser_ws_text_frame(make([]byte, 300, context.temp_allocator))
	f, _, _ = browser_ws_parse_frame(frame)
	testing.expect(t, f.header == 4 && f.length == 300)

	// Hosts: loopback names only (DNS rebinding cannot reach the browser).
	testing.expect(t, browser_proxy_host_allowed("127.0.0.1:9222"))
	testing.expect(t, browser_proxy_host_allowed("localhost"))
	testing.expect(t, browser_proxy_host_allowed("LOCALHOST:1"))
	testing.expect(t, browser_proxy_host_allowed("[::1]:9222"))
	testing.expect(t, !browser_proxy_host_allowed("evil.example:9222"))
	testing.expect(t, !browser_proxy_host_allowed("127.0.0.1.evil.example"))
	testing.expect(t, !browser_proxy_host_allowed("localhost:x"))
	testing.expect(t, !browser_proxy_host_allowed("[::2]:1"))

	req := browser_proxy_rewrite_request("GET /json/version HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nConnection: keep-alive\r\nAccept: */*\r\n\r\n")
	testing.expect_value(t, req.status, 0)
	testing.expect(t, !req.upgrade)
	testing.expect_value(t, req.head, "GET /json/version HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nAccept: */*\r\nConnection: close\r\n\r\n")
	req = browser_proxy_rewrite_request("GET /devtools/page/ABC123?x=1 HTTP/1.1\r\nHost: localhost:4100\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: k\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n")
	testing.expect(t, req.status == 0 && req.upgrade && req.page_target == "ABC123")
	testing.expect(t, !strings.contains(req.head, "Extensions") && strings.contains(req.head, "Connection: Upgrade") && strings.contains(req.head, "Sec-WebSocket-Key: k"))
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json HTTP/1.1\r\nHost: evil.example\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json HTTP/1.1\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json HTTP/1.1\r\nHost: localhost\r\nHost: evil.example\r\n\r\n").status, 400)
	testing.expect_value(t, browser_proxy_rewrite_request("BREW /pot\r\n\r\n").status, 400)
	// Origin: CDP clients send none; a web page always does and is refused, on HTTP
	// and on the WebSocket handshake, unless it is the proxy's own origin.
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json/version HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nOrigin: https://evil.example\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("GET /devtools/browser/x HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nOrigin: http://localhost:3000\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: k\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("PUT /desktop/json/new?https://x HTTP/1.1\r\nHost: localhost:4100\r\nOrigin: null\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nOrigin: http://127.0.0.1:4100\r\nOrigin: https://evil.example\r\n\r\n").status, 403)
	testing.expect_value(t, browser_proxy_rewrite_request("GET /json HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nOrigin: http://127.0.0.1:4100\r\n\r\n").status, 0)

	// Chunked replies (the desktop relay) are decoded before the body is rewritten.
	decoded, done, valid := browser_proxy_dechunk(transmute([]byte)string("5\r\nhello\r\n7;x=y\r\n, world\r\n0\r\nTrailer: t\r\n\r\n"))
	testing.expect(t, done && valid && string(decoded) == "hello, world", string(decoded))
	_, done, valid = browser_proxy_dechunk(transmute([]byte)string("5\r\nhel"))
	testing.expect(t, !done && valid, "a chunk still arriving is incomplete, not malformed")
	_, done, valid = browser_proxy_dechunk(transmute([]byte)string("5\r\nhello\r\n"))
	testing.expect(t, !done && valid, "no last chunk yet")
	_, done, valid = browser_proxy_dechunk(transmute([]byte)string("zz\r\nhello\r\n0\r\n\r\n"))
	testing.expect(t, !done && !valid, "a size that is not hex")
	_, done, valid = browser_proxy_dechunk(transmute([]byte)string("5\r\nhelloXX0\r\n\r\n"))
	testing.expect(t, !done && !valid, "chunk data must end with CRLF")

	body := browser_proxy_rewrite_body(`{"webSocketDebuggerUrl":"ws://127.0.0.1:31000/devtools/browser/x","devtoolsFrontendUrl":"/devtools/inspector.html?ws=localhost:31000/devtools/page/Y","n":"131000"}`, 31000, 4100)
	testing.expect_value(t, body, `{"webSocketDebuggerUrl":"ws://127.0.0.1:4100/devtools/browser/x","devtoolsFrontendUrl":"/devtools/inspector.html?ws=localhost:4100/devtools/page/Y","n":"131000"}`)
}

@(private = "file")
control_test_decide :: proc(m: ^Browser_Proxy_Sessions, raw: string) -> (Browser_Proxy_Decision, string) {
	decision, reply := browser_proxy_decide(m, transmute([]byte)raw)
	return decision, string(reply)
}

@(test)
test_browser_proxy_decisions :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer control_test_close()
	s := control_test_open(t)
	if s == nil do return
	testing.expect(t, control_test_control("viewer", "v1", "take"))

	m: Browser_Proxy_Sessions
	m.targets = make(map[string]string, runtime.heap_allocator())
	defer browser_proxy_sessions_destroy(&m)

	// A session the proxy never saw attached fails closed: its input is
	// refused (with its own error), its reads pass.
	decision, reply := control_test_decide(&m, `{"id":1,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":1,"y":2},"sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	testing.expect(t, strings.contains(reply, "not seen attaching") && strings.contains(reply, `"sessionId":"S1"`), reply)
	decision, _ = control_test_decide(&m, `{"id":1,"method":"Runtime.evaluate","params":{"expression":"1"},"sessionId":"S9"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	decision, _ = control_test_decide(&m, `{"id":1,"method":"Target.sendMessageToTarget","params":{"sessionId":"S9","message":"{\"id\":1,\"method\":\"Page.navigate\",\"params\":{\"url\":\"about:blank\"}}"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.attachedToTarget","params":{"sessionId":"S1","targetInfo":{"targetId":"TARGET0123456789","type":"page","url":"https://example.com/"},"waitingForDebugger":false}}`))
	browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.attachedToTarget","params":{"sessionId":"S2","targetInfo":{"targetId":"OTHER","type":"page"}}}`))

	decision, reply = control_test_decide(&m, `{"id":7,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":1,"y":2,"button":"left"},"sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	parsed: struct {id: int, sessionId: string, error: struct {code: int, message: string}}
	testing.expect(t, json.unmarshal(transmute([]byte)reply, &parsed, allocator = context.temp_allocator) == nil, reply)
	testing.expect(t, parsed.id == 7 && parsed.sessionId == "S1" && parsed.error.code == -32000, reply)
	testing.expect(t, strings.contains(parsed.error.message, "human has control, wait"), parsed.error.message)

	// Reads on the same session pass; so does input to another tab.
	decision, _ = control_test_decide(&m, `{"id":8,"method":"Runtime.evaluate","params":{"expression":"document.title"},"sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	decision, _ = control_test_decide(&m, `{"id":9,"method":"Input.dispatchKeyEvent","params":{"type":"keyDown"},"sessionId":"S2"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	decision, _ = control_test_decide(&m, `{"id":10,"method":"Target.getTargets"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	// Escaped method names are read the way the browser reads them.
	decision, _ = control_test_decide(&m, `{"id":11,"method":"Input.insertText","params":{"text":"x"},"sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	// Duplicate keys, at the top or inside params, are never forwarded.
	decision, _ = control_test_decide(&m, `{"id":12,"method":"Runtime.evaluate","method":"Input.insertText","sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Close)
	decision, _ = control_test_decide(&m, `{"id":13,"method":"Target.sendMessageToTarget","params":{"sessionId":"S2","sessionId":"S1","message":"{}"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Close)
	decision, _ = control_test_decide(&m, `{"id":14,"method":`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Close)
	// The non-flattened protocol wraps commands; the wrapped one is decided.
	decision, reply = control_test_decide(&m, `{"id":15,"method":"Target.sendMessageToTarget","params":{"sessionId":"S1","message":"{\"id\":1,\"method\":\"Input.dispatchMouseEvent\",\"params\":{\"type\":\"mouseMoved\",\"x\":3,\"y\":4}}"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	testing.expect(t, strings.contains(reply, `"id":15`) && !strings.contains(reply, "sessionId"), reply)
	decision, _ = control_test_decide(&m, `{"id":16,"method":"Target.sendMessageToTarget","params":{"targetId":"TARGET0123456789","message":"{\"id\":2,\"method\":\"Page.reload\"}"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	decision, _ = control_test_decide(&m, `{"id":17,"method":"Target.sendMessageToTarget","params":{"sessionId":"S1","message":"{\"id\":3,\"method\":\"DOM.getDocument\"}"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)

	// Closing the tab a person controls is refused; other tabs may close.
	decision, _ = control_test_decide(&m, `{"id":18,"method":"Target.closeTarget","params":{"targetId":"TARGET0123456789"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	decision, _ = control_test_decide(&m, `{"id":19,"method":"Target.closeTarget","params":{"targetId":"OTHER"}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	decision, _ = control_test_decide(&m, `{"id":20,"method":"Page.close","sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)

	// A detached session is forgotten, and its input then fails closed.
	browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.detachedFromTarget","params":{"sessionId":"S1","targetId":"TARGET0123456789"}}`))
	target, known := browser_proxy_target(&m, "S1")
	testing.expect(t, target == "" && !known)
	decision, _ = control_test_decide(&m, `{"id":21,"method":"Input.insertText","params":{"text":"x"},"sessionId":"S1"}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)

	// At the tracking cap the connection is given up rather than leaving new
	// sessions unchecked.
	sync.mutex_lock(&m.mu)
	for i := 0; len(m.targets) < BROWSER_PROXY_MAX_TRACKED_SESSIONS; i += 1 {
		m.targets[fmt.aprintf("F%d", i, allocator = runtime.heap_allocator())] = strings.clone("OTHER", runtime.heap_allocator())
	}
	sync.mutex_unlock(&m.mu)
	testing.expect(t, browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.detachedFromTarget","params":{"sessionId":"F0"}}`)), "detach below the cap")
	testing.expect(t, browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.attachedToTarget","params":{"sessionId":"F0","targetInfo":{"targetId":"OTHER"}}}`)), "attach that fits")
	testing.expect(t, !browser_proxy_observe(&m, transmute([]byte)string(`{"method":"Target.attachedToTarget","params":{"sessionId":"S3","targetInfo":{"targetId":"TARGET0123456789"}}}`)), "attach over the cap")

	// A /devtools/page/<id> socket targets its page without a session ID.
	page: Browser_Proxy_Sessions
	page.page_target = CONTROL_TEST_TARGET
	decision, reply = control_test_decide(&page, `{"id":3,"method":"Input.dispatchMouseEvent","params":{"type":"mouseMoved","x":1,"y":1}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Refuse)
	testing.expect(t, !strings.contains(reply, "sessionId"), reply)

	// Once released, the agent's mouse input passes and draws its cursor.
	testing.expect(t, control_test_control("viewer", "v1", "release"))
	browser_hub_drain(nil, control_test_record)
	control_test_free_sent(control_test_take_sent())
	decision, _ = control_test_decide(&page, `{"id":4,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":320,"y":200,"button":"left","clickCount":1}}`)
	testing.expect_value(t, decision, Browser_Proxy_Decision.Pass)
	browser_hub_drain(nil, control_test_record)
	sent := control_test_take_sent()
	control_test_cursors(t, sent, {x = 0.25, y = 0.25, kind = "click"})
	control_test_free_sent(sent)
}

// ---- Proxy relay over real sockets against a fake DevTools endpoint ------

@(private = "file")
Fake_DevTools :: struct {
	listener: net.TCP_Socket,
	port: int,
	mu: sync.Mutex,
	methods: [dynamic]string, // Commands that reached the "browser".
	stopping: bool,
}

@(private = "file")
fake_devtools: Fake_DevTools

@(private = "file")
fake_devtools_upstream :: proc() -> (u16, bool) { return u16(fake_devtools.port), true }

@(private = "file")
fake_read_exact :: proc(sock: net.TCP_Socket, out: []byte) -> bool {
	got := 0
	for got < len(out) {
		n, err := net.recv_tcp(sock, out[got:])
		if err != nil || n <= 0 do return false
		got += n
	}
	return true
}

@(private = "file")
fake_devtools_serve :: proc(sock: net.TCP_Socket) {
	context.allocator = runtime.heap_allocator()
	request := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for !strings.contains(string(request[:]), "\r\n\r\n") {
		n, err := net.recv_tcp(sock, buf[:])
		if err != nil || n <= 0 do return
		append(&request, ..buf[:n])
	}
	head := string(request[:])
	if !strings.contains(head, "Upgrade: websocket") {
		// fmt reads braces in a format string as syntax; build JSON by concatenation.
		body := strings.concatenate({`{"Browser":"Fake","webSocketDebuggerUrl":"ws://127.0.0.1:`, fmt.tprint(fake_devtools.port), `/devtools/browser/fake"}`}, context.temp_allocator)
		reply := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		_, _ = net.send_tcp(sock, transmute([]byte)reply)
		return
	}
	key := ""
	for line in strings.split_lines(head, context.temp_allocator) {
		if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "sec-websocket-key:") do key = strings.trim_space(line[len("sec-websocket-key:"):])
	}
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)strings.concatenate({key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"}, context.temp_allocator))
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])
	accept := base64.encode(digest[:], allocator = context.temp_allocator)
	reply := fmt.tprintf("HTTP/1.1 101 WebSocket Protocol Handshake\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept)
	if _, err := net.send_tcp(sock, transmute([]byte)reply); err != nil do return
	// The "browser" announces a page session, as auto-attach does.
	event := `{"method":"Target.attachedToTarget","params":{"sessionId":"S1","targetInfo":{"targetId":"TARGET0123456789","type":"page"},"waitingForDebugger":false}}`
	if _, err := net.send_tcp(sock, browser_ws_text_frame(transmute([]byte)event)); err != nil do return
	for {
		hdr: [2]byte
		if !fake_read_exact(sock, hdr[:]) do return
		length := u64(hdr[1] & 0x7f)
		if length == 126 {
			ext: [2]byte
			if !fake_read_exact(sock, ext[:]) do return
			length = u64(ext[0]) << 8 | u64(ext[1])
		} else if length == 127 {
			return
		}
		mask: [4]byte
		if hdr[1] & 0x80 == 0 || !fake_read_exact(sock, mask[:]) do return
		payload := make([]byte, int(length), context.temp_allocator)
		if !fake_read_exact(sock, payload) do return
		for i in 0..<len(payload) do payload[i] ~= mask[i % 4]
		if hdr[0] & 0x0f == 8 do return
		cmd: struct {id: int, method, sessionId: string}
		if json.unmarshal(payload, &cmd, allocator = context.temp_allocator) != nil do return
		sync.mutex_lock(&fake_devtools.mu)
		append(&fake_devtools.methods, strings.clone(cmd.method))
		sync.mutex_unlock(&fake_devtools.mu)
		answer := strings.concatenate({`{"id":`, fmt.tprint(cmd.id), `,"result":{"echo":"`, cmd.method, `"},"sessionId":"`, cmd.sessionId, `"}`}, context.temp_allocator)
		if _, err := net.send_tcp(sock, browser_ws_text_frame(transmute([]byte)answer)); err != nil do return
	}
}

@(private = "file")
fake_devtools_accept :: proc() {
	for {
		client, _, err := net.accept_tcp(fake_devtools.listener)
		if err != nil || sync.atomic_load(&fake_devtools.stopping) {
			if err == nil do net.close(client)
			return
		}
		fake_devtools_serve(client)
		net.close(client)
	}
}

@(private = "file")
control_test_wait_reply :: proc(conn: ^httpc.WebSocket, id: int) -> (reply: struct {id: int, result: struct {echo: string}, error: struct {code: int, message: string}}, ok: bool) {
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		complete, read_ok := stream_cdp_read(conn, &buf)
		if !read_ok do return
		if !complete { time.sleep(2 * time.Millisecond); continue }
		if json.unmarshal(buf[:], &reply, allocator = context.temp_allocator) == nil && reply.id == id do return reply, true
		clear(&buf)
	}
	return
}

@(private = "file")
control_test_wait_event :: proc(conn: ^httpc.WebSocket, method: string) -> bool {
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 5 * time.Second {
		complete, read_ok := stream_cdp_read(conn, &buf)
		if !read_ok do return false
		if !complete { time.sleep(2 * time.Millisecond); continue }
		event: struct {method: string}
		if json.unmarshal(buf[:], &event, allocator = context.temp_allocator) == nil && event.method == method do return true
		clear(&buf)
	}
	return false
}

@(test)
test_browser_proxy_relay :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer control_test_close()
	s := control_test_open(t)
	if s == nil do return

	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	bound, _ := net.bound_endpoint(listener)
	fake_devtools = {listener = listener, port = bound.port, methods = make([dynamic]string, runtime.heap_allocator())}
	fake := thread.create_and_start(fake_devtools_accept)
	defer {
		sync.atomic_store(&fake_devtools.stopping, true)
		if wake, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, fake_devtools.port}); err == nil do net.close(wake)
		thread.join(fake)
		thread.destroy(fake)
		net.close(listener)
		for m in fake_devtools.methods do delete(m, runtime.heap_allocator())
		delete(fake_devtools.methods)
	}

	server: Browser_Proxy_Server
	if !testing.expect(t, browser_proxy_listen(&server, fake_devtools_upstream)) do return
	serving := thread.create_and_start_with_poly_data(&server, browser_proxy_serve)
	defer {
		browser_proxy_stop(&server)
		thread.join(serving)
		thread.destroy(serving)
		net.close(server.socket)
	}

	// HTTP discovery points the client back at the proxy.
	url, _ := httpc.url_from_parts("http", "127.0.0.1", int(server.port))
	resp, err := httpc.send({method = .GET, url = url, path = {"json", "version"}, timeout_ms = 3000, max_response_bytes = 16 * 1024})
	defer httpc.response_destroy(&resp)
	testing.expect(t, err == .None && resp.status == 200)
	info: struct {webSocketDebuggerUrl: string}
	testing.expect(t, json.unmarshal(resp.body, &info, allocator = context.temp_allocator) == nil)
	want_url := fmt.tprintf("ws://127.0.0.1:%d/devtools/browser/fake", server.port)
	testing.expect_value(t, info.webSocketDebuggerUrl, want_url)

	conn, ws_err, _ := httpc.websocket_connect(info.webSocketDebuggerUrl, "", 3000)
	if !testing.expectf(t, ws_err == .None, "websocket through the proxy: %v", ws_err) do return
	defer httpc.websocket_close(&conn)
	// Clients learn a session ID only from the browser (the attach event, which
	// Chromium sends before the attach reply), so the proxy has mapped it first.
	testing.expect(t, control_test_wait_event(&conn, "Target.attachedToTarget"), "auto-attach event relayed")
	testing.expect(t, control_test_control("viewer", "v1", "take"))

	// Refused input never reaches the browser and gets a CDP error.
	testing.expect(t, stream_cdp_send(&conn, `{"id":1,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":10,"y":10},"sessionId":"S1"}`))
	reply, got := control_test_wait_reply(&conn, 1)
	testing.expect(t, got && reply.error.code == -32000 && strings.contains(reply.error.message, "human has control"), reply.error.message)
	// Reads pass through and are answered by the browser.
	testing.expect(t, stream_cdp_send(&conn, `{"id":2,"method":"Runtime.evaluate","params":{"expression":"1"},"sessionId":"S1"}`))
	reply, got = control_test_wait_reply(&conn, 2)
	testing.expect(t, got && reply.result.echo == "Runtime.evaluate")
	// Over HTTP: the person's tab cannot be closed, and a page socket whose
	// target the proxy cannot read is refused rather than relayed unchecked.
	answer := control_test_raw_http(server.port, "GET /json/close/TARGET0123456789 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 409") && strings.contains(answer, "human has control, wait"), answer)
	answer = control_test_raw_http(server.port, "GET /devtools/page/../browser/x HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 404"), answer)
	// After release the same input passes and draws the agent cursor.
	testing.expect(t, control_test_control("viewer", "v1", "release"))
	browser_hub_drain(nil, control_test_record)
	control_test_free_sent(control_test_take_sent())
	testing.expect(t, stream_cdp_send(&conn, `{"id":3,"method":"Input.dispatchMouseEvent","params":{"type":"mousePressed","x":640,"y":400},"sessionId":"S1"}`))
	reply, got = control_test_wait_reply(&conn, 3)
	testing.expect(t, got && reply.result.echo == "Input.dispatchMouseEvent")
	// A large message (two-byte length and beyond one read) is relayed whole.
	large := strings.concatenate({`{"id":4,"method":"Runtime.evaluate","params":{"expression":"'`, strings.repeat("x", 60_000, context.temp_allocator), `'"},"sessionId":"S1"}`}, context.temp_allocator)
	testing.expect(t, httpc.websocket_send(&conn, transmute([]byte)large))
	reply, got = control_test_wait_reply(&conn, 4)
	testing.expect(t, got && reply.result.echo == "Runtime.evaluate")
	browser_hub_drain(nil, control_test_record)
	sent := control_test_take_sent()
	control_test_cursors(t, sent, {x = 0.5, y = 0.5, kind = "click"})
	control_test_free_sent(sent)

	sync.mutex_lock(&fake_devtools.mu)
	methods := strings.join(fake_devtools.methods[:], ",", context.temp_allocator)
	sync.mutex_unlock(&fake_devtools.mu)
	testing.expect_value(t, methods, "Runtime.evaluate,Input.dispatchMouseEvent,Runtime.evaluate")

	// A non-loopback Host is refused before anything reaches the browser.
	answer = control_test_raw_http(server.port, "GET /json/version HTTP/1.1\r\nHost: rebind.example:80\r\n\r\n")
	testing.expect(t, strings.has_prefix(answer, "HTTP/1.1 403"), answer)
}

// Removes a fixture root. A closing Chromium may still write to its profile
// after its debugging port is gone, so retry until the directory is gone.
@(private = "file")
control_test_remove_root :: proc(root: string) {
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		_ = os.remove_all(root)
		if !os.exists(root) do break
		time.sleep(100 * time.Millisecond)
	}
	delete(root)
}

// Sends one raw HTTP request to the proxy and returns the start of the answer.
@(private = "file")
control_test_raw_http :: proc(port: u16, request: string) -> string {
	raw, dial_err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, int(port)})
	if dial_err != nil do return ""
	defer net.close(raw)
	_, _ = net.send_tcp(raw, transmute([]byte)request)
	answer: [512]byte
	n, _ := net.recv_tcp(raw, answer[:])
	return strings.clone(string(answer[:max(n, 0)]), context.temp_allocator)
}

// ---- Proxy against real Chromium (opt-in: HEIMDALL_TEST_CHROMIUM) ---------
//
// A browser session's tab driven through the proxy the way agents drive it:
// discovery over HTTP, the browser socket with flattened sessions and a
// /devtools/page/<id> socket. With HEIMDALL_TEST_PLAYWRIGHT_CORE set to a
// playwright-core package directory, Playwright's connectOverCDP runs against
// the proxy too, the way Playwright MCP's --cdp-endpoint does.

@(private = "file")
real_proxy_profile, real_proxy_binary: string
@(private = "file")
real_proxy_port, real_proxy_agent_port: u16

@(private = "file")
real_proxy_start :: proc(s: ^Browser_Session) -> ^thread.Thread {
	s.profile, s.port, s.binary, s.agent_port = real_proxy_profile, real_proxy_port, real_proxy_binary, real_proxy_agent_port
	return thread.create_and_start_with_data(s, browser_session_worker)
}

@(private = "file")
real_proxy_upstream :: proc() -> (u16, bool) { return real_proxy_port, true }

// Reads CDP messages until the reply with this id; returns its raw text.
@(private = "file")
real_proxy_reply :: proc(conn: ^httpc.WebSocket, id: int) -> (string, bool) {
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		complete, read_ok := stream_cdp_read(conn, &buf)
		if !read_ok do return "", false
		if !complete { time.sleep(2 * time.Millisecond); continue }
		probe: struct {id: int}
		if json.unmarshal(buf[:], &probe, allocator = context.temp_allocator) == nil && probe.id == id {
			return strings.clone(string(buf[:]), context.temp_allocator), true
		}
		clear(&buf)
	}
	return "", false
}

@(private = "file")
real_proxy_refused :: proc(raw: string) -> bool {
	reply: struct {error: struct {code: int, message: string}}
	if json.unmarshal(transmute([]byte)raw, &reply, allocator = context.temp_allocator) != nil do return false
	return reply.error.code == BROWSER_HUMAN_CONTROL_ERROR_CODE && strings.contains(reply.error.message, "human has control, wait")
}

@(private = "file")
real_proxy_ok :: proc(raw: string) -> bool {
	return raw != "" && !strings.contains(raw, `"error":`) && strings.contains(raw, `"result":`)
}

@(private = "file")
REAL_PROXY_PLAYWRIGHT_SCRIPT :: `
const { chromium } = require(process.env.PW_CORE);
(async () => {
  const out = {};
  const browser = await chromium.connectOverCDP(process.env.PROXY_URL);
  const pages = browser.contexts().flatMap((c) => c.pages());
  let page;
  for (const p of pages) if ((await p.title()) === 'Page A') page = p;
  out.found = !!page;
  if (page) {
    out.title = await page.title();
    try { await page.mouse.click(20, 20); out.click = 'passed'; }
    catch (e) { out.click = String(e.message || e); }
  }
  await browser.close().catch(() => {});
  console.log(JSON.stringify(out));
})().catch((e) => { console.log(JSON.stringify({ fatal: String(e) })); process.exit(1); });
`

@(test)
test_browser_proxy_real_chromium :: proc(t: ^testing.T) {
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	port := stream_profile_port(profile, 0)
	real_proxy_profile, real_proxy_binary, real_proxy_port, real_proxy_agent_port = profile, binary, port, 0
	defer {
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
			httpc.websocket_close(&conn)
			start := time.tick_now()
			for time.tick_since(start) < 5 * time.Second {
				if _, again := stream_cdp_verified(port, profile); again == .Absent do break
				time.sleep(50 * time.Millisecond)
			}
		}
		control_test_remove_root(root)
	}
	// A browser session, opened the way the Hub opens one (sessions only open
	// http(s) and about:blank; the title is set over the proxy below).
	open := control_test_msg("browser_open", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION,
		`","command_id":"c1","owner":"owner_1","instance":"","url":"about:blank"}`}, context.temp_allocator))
	testing.expect(t, browser_hub_receive(open, real_proxy_start, control_test_owner))
	defer {
		close := control_test_msg("browser_close", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION, `","command_id":"c9"}`}, context.temp_allocator))
		_ = browser_hub_receive(close, real_proxy_start, control_test_owner)
		control_test_close()
	}
	target := ""
	start := time.tick_now()
	for time.tick_since(start) < 15 * time.Second && target == "" {
		sync.mutex_lock(&browser_mu)
		if s := browser_find_locked(CONTROL_TEST_SESSION); s != nil && s.opened && s.target != "" {
			target = strings.clone(s.target, context.temp_allocator)
		}
		sync.mutex_unlock(&browser_mu)
		if target == "" do time.sleep(20 * time.Millisecond)
	}
	if !testing.expect(t, target != "", "session tab opened") do return

	server: Browser_Proxy_Server
	if !testing.expect(t, browser_proxy_listen(&server, real_proxy_upstream)) do return
	serving := thread.create_and_start_with_poly_data(&server, browser_proxy_serve)
	defer {
		browser_proxy_stop(&server)
		thread.join(serving)
		thread.destroy(serving)
		net.close(server.socket)
	}
	proxy_port := fmt.tprint(server.port)

	// Discovery: every DevTools URL points at the proxy, never the browser.
	url, _ := httpc.url_from_parts("http", "127.0.0.1", int(server.port))
	version, version_err := httpc.send({method = .GET, url = url, path = {"json", "version"}, timeout_ms = 5000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&version)
	testing.expect(t, version_err == .None && version.status == 200)
	info: struct {webSocketDebuggerUrl: string}
	testing.expect(t, json.unmarshal(version.body, &info, allocator = context.temp_allocator) == nil)
	testing.expectf(t, strings.has_prefix(info.webSocketDebuggerUrl, strings.concatenate({"ws://127.0.0.1:", proxy_port, "/devtools/browser/"}, context.temp_allocator)), "browser URL %s", info.webSocketDebuggerUrl)
	list, list_err := httpc.send({method = .GET, url = url, path = {"json", "list"}, timeout_ms = 5000, max_response_bytes = 256 * 1024})
	defer httpc.response_destroy(&list)
	testing.expect(t, list_err == .None && list.status == 200)
	testing.expect(t, strings.contains(string(list.body), strings.concatenate({"127.0.0.1:", proxy_port, "/devtools/page/", target}, context.temp_allocator)), "page socket URL points at the proxy")
	testing.expect(t, !strings.contains(string(list.body), fmt.tprintf("127.0.0.1:%d", port)), "the browser's own port stays private")

	// The browser socket with a flattened session on the session tab.
	conn, ws_err, _ := httpc.websocket_connect(info.webSocketDebuggerUrl, "", 5000)
	if !testing.expectf(t, ws_err == .None, "browser socket: %v", ws_err) do return
	defer httpc.websocket_close(&conn)
	testing.expect(t, stream_cdp_command(&conn, 1, "", "Target.attachToTarget", struct {targetId: string, flatten: bool}{target, true}))
	raw, got := real_proxy_reply(&conn, 1)
	attached: struct {result: struct {sessionId: string}}
	if !testing.expect(t, got && json.unmarshal(transmute([]byte)raw, &attached, allocator = context.temp_allocator) == nil && attached.result.sessionId != "", raw) do return
	cdp_session := attached.result.sessionId
	// Unclaimed: the agent may act on the tab.
	testing.expect(t, stream_cdp_command(&conn, 7, cdp_session, "Runtime.evaluate", struct {expression: string}{"document.title = 'Page A'"}))
	raw, got = real_proxy_reply(&conn, 7)
	testing.expect(t, got && real_proxy_ok(raw), raw)
	// The page itself gets the default size, not the window (which also holds
	// Chromium's frame and was 1280x600 inside).
	testing.expect(t, stream_cdp_command(&conn, 8, cdp_session, "Runtime.evaluate", struct {expression: string, returnByValue: bool}{"innerWidth + 'x' + innerHeight", true}))
	raw, got = real_proxy_reply(&conn, 8)
	testing.expect(t, got && strings.contains(raw, fmt.tprintf(`"value":"%dx%d"`, contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT)), raw)

	// A person takes control: agent input and navigation are refused, reads pass.
	testing.expect(t, control_test_control("viewer", "v1", "take"))
	testing.expect(t, stream_cdp_command(&conn, 2, cdp_session, "Input.dispatchMouseEvent", struct {type: string, x, y: f64}{"mouseMoved", 10, 10}))
	raw, got = real_proxy_reply(&conn, 2)
	testing.expect(t, got && real_proxy_refused(raw), raw)
	testing.expect(t, stream_cdp_command(&conn, 3, cdp_session, "Page.navigate", struct {url: string}{"about:blank"}))
	raw, got = real_proxy_reply(&conn, 3)
	testing.expect(t, got && real_proxy_refused(raw), raw)
	testing.expect(t, stream_cdp_command(&conn, 4, cdp_session, "Runtime.evaluate", struct {expression: string, returnByValue: bool}{"document.title", true}))
	raw, got = real_proxy_reply(&conn, 4)
	testing.expect(t, got && strings.contains(raw, `"value":"Page A"`), raw)

	// The page socket targets the same tab without a session ID.
	page_conn, page_err, _ := httpc.websocket_connect(strings.concatenate({"ws://127.0.0.1:", proxy_port, "/devtools/page/", target}, context.temp_allocator), "", 5000)
	if testing.expectf(t, page_err == .None, "page socket: %v", page_err) {
		defer httpc.websocket_close(&page_conn)
		testing.expect(t, stream_cdp_command(&page_conn, 1, "", "Input.insertText", struct {text: string}{"x"}))
		raw, got = real_proxy_reply(&page_conn, 1)
		testing.expect(t, got && real_proxy_refused(raw), raw)
	}

	if pw := os.get_env("HEIMDALL_TEST_PLAYWRIGHT_CORE", context.temp_allocator); pw != "" {
		env := []string{strings.concatenate({"PW_CORE=", pw}, context.temp_allocator),
			strings.concatenate({"PROXY_URL=http://127.0.0.1:", proxy_port}, context.temp_allocator),
			strings.concatenate({"PATH=", os.get_env("PATH", context.temp_allocator)}, context.temp_allocator),
			strings.concatenate({"HOME=", os.get_env("HOME", context.temp_allocator)}, context.temp_allocator)}
		state, out, errs, exec_err := os.process_exec({command = {"node", "-e", REAL_PROXY_PLAYWRIGHT_SCRIPT}, env = env}, context.temp_allocator)
		result: struct {found: bool, title, click, fatal: string}
		parsed := json.unmarshal(out, &result, allocator = context.temp_allocator) == nil
		testing.expectf(t, exec_err == nil && state.exit_code == 0 && parsed, "playwright: %v %s %s", exec_err, string(out), string(errs))
		testing.expectf(t, result.found && result.title == "Page A", "playwright sees the session tab: %s", string(out))
		testing.expectf(t, strings.contains(result.click, "human has control, wait"), "playwright click while a person holds control: %s", result.click)
	}

	// Released: the same input reaches the tab and draws the agent cursor.
	testing.expect(t, control_test_control("viewer", "v1", "release"))
	browser_hub_drain(nil, control_test_record)
	control_test_free_sent(control_test_take_sent())
	testing.expect(t, stream_cdp_command(&conn, 5, cdp_session, "Input.dispatchMouseEvent", struct {type, button: string, x, y: f64, clickCount: int}{"mousePressed", "left", 0, 0, 1}))
	raw, got = real_proxy_reply(&conn, 5)
	testing.expect(t, got && real_proxy_ok(raw), raw)
	testing.expect(t, stream_cdp_command(&conn, 6, cdp_session, "Input.dispatchMouseEvent", struct {type, button: string, x, y: f64, clickCount: int}{"mouseReleased", "left", 0, 0, 1}))
	raw, got = real_proxy_reply(&conn, 6)
	testing.expect(t, got && real_proxy_ok(raw), raw)
	browser_hub_drain(nil, control_test_record)
	sent := control_test_take_sent()
	control_test_cursors(t, sent, {x = 0, y = 0, kind = "click"})
	control_test_free_sent(sent)
}

// A shared browser an agent launched on the agent port (before the proxy
// existed) is reachable without the proxy. Opening a session must not run
// it there: the bridge closes that browser and relaunches it on the private
// port, which frees the agent port for the proxy.
@(test)
test_browser_session_never_behind_agent_port :: proc(t: ^testing.T) {
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	agent_port := stream_profile_port(profile, 0)
	private := browser_private_port(profile, agent_port)
	testing.expect(t, private != 0 && private != agent_port)
	defer {
		for port in ([?]u16{private, agent_port}) {
			if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
				_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
				httpc.websocket_close(&conn)
			}
		}
		start := time.tick_now()
		for time.tick_since(start) < 5 * time.Second {
			_, a := stream_cdp_verified(private, profile)
			_, b := stream_cdp_verified(agent_port, profile)
			if a == .Absent && b == .Absent do break
			time.sleep(50 * time.Millisecond)
		}
		control_test_remove_root(root)
	}

	// The legacy setup: the agent launched the shared browser on its port.
	null, null_err := os.open("/dev/null", os.O_WRONLY)
	if !testing.expect(t, null_err == nil) do return
	legacy, start_err := os.process_start({command = browser_launch_args(binary, profile, agent_port), stdout = null, stderr = null})
	os.close(null)
	if !testing.expect(t, start_err == nil) do return
	defer {
		if state, wait_err := os.process_wait(legacy, 5 * time.Second); wait_err != nil || !state.exited {
			_ = os.process_kill(legacy)
			_, _ = os.process_wait(legacy)
		}
	}
	verified := false
	start := time.tick_now()
	for time.tick_since(start) < 15 * time.Second && !verified {
		if conn, identity := stream_cdp_verified(agent_port, profile); identity == .Verified {
			httpc.websocket_close(&conn)
			verified = true
		} else {
			time.sleep(100 * time.Millisecond)
		}
	}
	if !testing.expect(t, verified, "legacy browser on the agent port") do return

	// A session opened the way the Hub opens one.
	real_proxy_profile, real_proxy_binary, real_proxy_port, real_proxy_agent_port = profile, binary, private, agent_port
	open := control_test_msg("browser_open", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION,
		`","command_id":"c1","owner":"owner_1","instance":"","url":"about:blank"}`}, context.temp_allocator))
	testing.expect(t, browser_hub_receive(open, real_proxy_start, control_test_owner))
	defer {
		close := control_test_msg("browser_close", strings.concatenate({`{"session_id":"`, CONTROL_TEST_SESSION, `","command_id":"c9"}`}, context.temp_allocator))
		_ = browser_hub_receive(close, real_proxy_start, control_test_owner)
		control_test_close()
	}
	target := ""
	start = time.tick_now()
	for time.tick_since(start) < 30 * time.Second && target == "" {
		sync.mutex_lock(&browser_mu)
		if s := browser_find_locked(CONTROL_TEST_SESSION); s != nil && s.opened && s.target != "" {
			target = strings.clone(s.target, context.temp_allocator)
		}
		sync.mutex_unlock(&browser_mu)
		if target == "" do time.sleep(20 * time.Millisecond)
	}
	if !testing.expect(t, target != "", "session opened") do return

	// The session's tab lives in the browser on the private port; nothing of
	// this profile answers on the agent port, which the proxy can now bind.
	conn, identity := stream_cdp_verified(private, profile)
	if testing.expect_value(t, identity, Stream_Identity.Verified) {
		tabs, tabs_ok := stream_cdp_tabs(&conn)
		found := false
		for tab in tabs do if tab.id == target do found = true
		testing.expect(t, tabs_ok && found, "session tab is in the browser on the private port")
		httpc.websocket_close(&conn)
	}
	_, on_agent_port := stream_cdp_verified(agent_port, profile)
	testing.expect_value(t, on_agent_port, Stream_Identity.Absent)
	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = int(agent_port)})
	if testing.expectf(t, listen_err == nil, "agent port free for the proxy: %v", listen_err) do net.close(listener)
}
