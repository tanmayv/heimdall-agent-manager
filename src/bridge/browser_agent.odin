package main

import "base:runtime"

import "core:encoding/base64"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vmem "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import os_random "odin_test:lib/os_random"

// Agent browser commands (`ham-ctl browser ...`, docs/shared-browser.md
// "Agent browser commands"): local agent.browser.* calls that list, open,
// read and drive shared-browser sessions without raw CDP.
//
// Each call opens its own connection to the shared browser's private port,
// attaches to the session's tab and detaches when done; the session worker
// (browser_session.odin) keeps owning the tab and reports its state. Every
// command that acts on the page is checked with browser_agent_command_check
// right before it is sent, exactly as the agent CDP proxy checks it, so the
// control rules are the proxy's: reads always work, input and navigation are
// refused while a person holds control, and agent mouse input shows the
// agent cursor. An agent sees its own sessions and its owner's (people's)
// sessions on this bridge; other agents' sessions are not listed.

BROWSER_AGENT_METHODS :: [?]string{
	"agent.browser.tabs", "agent.browser.open", "agent.browser.navigate", "agent.browser.back",
	"agent.browser.forward", "agent.browser.reload", "agent.browser.close", "agent.browser.snapshot",
	"agent.browser.screenshot", "agent.browser.click", "agent.browser.type", "agent.browser.press",
	"agent.browser.scroll", "agent.browser.hover", "agent.browser.record_start", "agent.browser.record_stop",
}

BROWSER_AGENT_CALL_TIMEOUT :: 15 * time.Second
BROWSER_AGENT_LOAD_TIMEOUT :: 15 * time.Second
BROWSER_AGENT_OPEN_TIMEOUT :: 30 * time.Second
// One CDP reply (a full-page screenshot is the largest) is read into memory.
BROWSER_AGENT_MAX_MESSAGE :: 48 * 1024 * 1024
// A full-page screenshot is capped at this many CSS pixels on each side.
BROWSER_AGENT_MAX_CAPTURE :: 16384
BROWSER_AGENT_SNAPSHOT_MAX_NODES :: 2000
BROWSER_AGENT_SNAPSHOT_MAX_NAME :: 160
BROWSER_AGENT_MAX_TEXT :: 64 * 1024

// Error codes (and `ham-ctl browser` exit 3 for human_control).
BROWSER_AGENT_HUMAN_CONTROL :: "human_control"
BROWSER_AGENT_STALE_REF :: "stale_ref"

browser_agent_local_method :: proc(method: string) -> bool {
	for m in BROWSER_AGENT_METHODS do if m == method do return true
	return false
}

// Parameters of every agent.browser.* call; each method reads its own.
Browser_Agent_Params :: struct {
	session_id, url, format, ref, text, key: string,
	xy: bool, // x and y are given (CSS pixels in the viewport).
	x, y, dx, dy: f64,
	full_page, submit, clear: bool,
	max_seconds: int, // record_start: capture time limit (0 for the default).
}

// Who is calling: the bridge's enrolled owner and the agent instance (in its
// current run). ui_origin is filled for open, which prints a link.
Browser_Agent_Caller :: struct {
	owner, instance, ui_origin: string,
	run_count: int,
}

browser_agent_local_call :: proc(id, method, raw: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil do return bridge_local_response_error(id, "internal", "out of memory")
	defer vmem.arena_destroy(&arena)
	data, code, message := browser_agent_local_call_in(method, raw, rec, vmem.arena_allocator(&arena))
	if code != "" do return bridge_local_response_error(id, code, message)
	return bridge_local_response_data(id, data)
}

@(private = "file")
browser_agent_local_call_in :: proc(method, raw: string, rec: Bridge_Local_Agent_Token_Record, allocator: runtime.Allocator) -> (data, code, message: string) {
	context.allocator = allocator
	context.temp_allocator = allocator
	params: Browser_Agent_Params
	if json.unmarshal_string(raw, &params) != nil do return "", "bad_request", "invalid browser request"
	if !stream_instance_live(rec.agent_instance_id, rec.run_count) do return "", "forbidden", "agent instance is not running"
	caller := Browser_Agent_Caller{owner = bridge_enrolled_owner_user_id(bridge_config.daemon_id), instance = rec.agent_instance_id, run_count = rec.run_count}
	if caller.owner == "" do return "", "unavailable", "Bridge is not enrolled"
	if method == "agent.browser.open" {
		if !contracts.browser_url_valid(params.url) do return "", "bad_request", "only http(s) URLs with a host, or about:blank, can be opened"
		caller.ui_origin, code, message = stream_ui_origin(rec)
		if code != "" do return
	}
	return browser_agent_run(strings.trim_prefix(method, "agent.browser."), params, caller)
}

// Runs one command (method without the agent.browser. prefix). data is JSON.
browser_agent_run :: proc(method: string, p: Browser_Agent_Params, caller: Browser_Agent_Caller,
	start: Browser_Session_Start = browser_session_start_worker) -> (data, code, message: string) {
	switch method {
	case "tabs": return browser_agent_tabs(caller), "", ""
	case "open": return browser_agent_open(p, caller, start)
	case "close": return browser_agent_close(p, caller)
	// Recording only reads frames, so it works while a person has control.
	case "record_start": return browser_record_start(p, caller, bridge_config.video_encoder)
	case "record_stop": return browser_record_stop(p, caller)
	}
	c: Browser_Agent_Conn
	// Before connecting: a connect that fails after the socket opened (the
	// attach) must still close it. Disconnect does nothing when unconnected.
	defer browser_agent_disconnect(&c)
	if code, message = browser_agent_connect(&c, p.session_id, caller); code != "" do return
	switch method {
	case "navigate", "back", "forward", "reload": return browser_agent_navigate(&c, method, p)
	case "snapshot": return browser_agent_snapshot(&c, p)
	case "screenshot": return browser_agent_screenshot(&c, p)
	case "click", "hover": return browser_agent_pointer(&c, method, p)
	case "type": return browser_agent_type(&c, p)
	case "press": return browser_agent_press_command(&c, p)
	case "scroll": return browser_agent_scroll(&c, p)
	}
	return "", "bad_request", "unknown browser command"
}

// ---- Sessions the agent may see -----------------------------------------

// A person's session, or one of the caller's own in its current run (a new
// run of the same instance does not inherit the previous run's sessions,
// which stream_share_sweep ends).
browser_agent_visible_locked :: proc(s: ^Browser_Session, caller: Browser_Agent_Caller) -> bool {
	return s != nil && s.opened && !s.ended && s.end_reason == "" && s.owner == caller.owner &&
		(s.instance == "" || s.instance == caller.instance && s.run_count == caller.run_count)
}

// The controller as agents see it: a person (any viewer), an agent or none.
browser_agent_controller :: proc(holder: contracts.Browser_Holder) -> string {
	switch holder.kind {
	case contracts.BROWSER_HOLDER_VIEWER: return "person"
	case contracts.BROWSER_HOLDER_AGENT: return "agent"
	}
	return "none"
}

Browser_Agent_Tab :: struct {
	id, url, title, controller, backing, opened_by: string,
	loading: bool,
}

browser_agent_tabs :: proc(caller: Browser_Agent_Caller) -> string {
	tabs := make([dynamic]Browser_Agent_Tab)
	sync.mutex_lock(&browser_mu)
	for s in browser_sessions {
		if !browser_agent_visible_locked(s, caller) do continue
		append(&tabs, Browser_Agent_Tab{
			id = strings.clone(s.id), url = strings.clone(s.state.url), title = strings.clone(s.state.title),
			controller = browser_agent_controller(s.control.holder), backing = "desktop" if s.desktop else "stream",
			opened_by = "person" if s.instance == "" else "you", loading = s.state.loading,
		})
	}
	sync.mutex_unlock(&browser_mu)
	encoded, _ := json.marshal(struct {tabs: []Browser_Agent_Tab}{tabs[:]})
	return string(encoded)
}

// ---- Open and close ------------------------------------------------------

browser_agent_open :: proc(p: Browser_Agent_Params, caller: Browser_Agent_Caller, start: Browser_Session_Start) -> (data, code, message: string) {
	if !contracts.browser_url_valid(p.url) do return "", "bad_request", "only http(s) URLs with a host, or about:blank, can be opened"
	random: [16]byte
	if !os_random.fill(random[:]) do return "", "unavailable", "no randomness for a session id"
	session_id := string(hex.encode(random[:]))
	if !browser_agent_open_session(session_id, p.url, caller, start) {
		return "", "unavailable", "Bridge is disconnected from the Hub or every browser session slot is in use"
	}
	if code = browser_agent_wait_opened(session_id, BROWSER_AGENT_OPEN_TIMEOUT); code != "" {
		return "", code, "the shared browser could not open the page"
	}
	link := stream_share_link(caller.ui_origin, session_id) if caller.ui_origin != "" else ""
	encoded, _ := json.marshal(struct {session_id, link: string}{session_id, link})
	return string(encoded), "", ""
}

// Starts a session that opens url in a new tab on behalf of an agent run. The
// session announces itself to the Hub once open, so people see it in their
// Browser tab; it ends when the run stops (stream_share_sweep).
browser_agent_open_session :: proc(id, url: string, caller: Browser_Agent_Caller, start: Browser_Session_Start) -> bool {
	// The worker thread outlives this call: allocate it on the heap.
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	if !browser_hub_connected || browser_find_locked(id) != nil do return false
	for &slot in browser_sessions {
		if slot != nil do continue
		s := new(Browser_Session)
		s.id, s.owner, s.instance = strings.clone(id), strings.clone(caller.owner), strings.clone(caller.instance)
		s.commands = make([dynamic]Browser_Command)
		s.results = make([dynamic]contracts.Browser_Command_Result)
		s.state.session_id = s.id
		s.agent_opened, s.run_count = true, caller.run_count
		browser_control_init(&s.control)
		// No command_id: the open has no Hub result; the caller waits for opened.
		append(&s.commands, Browser_Command{"", "open", strings.clone(url)})
		s.worker = start(s)
		if s.worker == nil {
			browser_session_free(s)
			return false
		}
		slot = s
		return true
	}
	return false
}

// Waits until session_id is open (""), has ended ("source_error") or the
// timeout passes ("timeout", after which the session is ended).
browser_agent_wait_opened :: proc(session_id: string, timeout: time.Duration) -> string {
	started := time.tick_now()
	for time.tick_since(started) < timeout {
		sync.mutex_lock(&browser_mu)
		s := browser_find_locked(session_id)
		gone, opened := s == nil || s.ended || s.end_reason != "", s != nil && s.opened
		sync.mutex_unlock(&browser_mu)
		if gone do return "source_error"
		if opened do return ""
		time.sleep(20 * time.Millisecond)
	}
	sync.mutex_lock(&browser_mu)
	if s := browser_find_locked(session_id); s != nil && !s.opened do browser_share_end_locked(s, "source_error")
	sync.mutex_unlock(&browser_mu)
	return "timeout"
}

// Closes a session's tab (an adopted tab is only detached). Refused while a
// person holds control, like Target.closeTarget through the proxy.
browser_agent_close :: proc(p: Browser_Agent_Params, caller: Browser_Agent_Caller) -> (data, code, message: string) {
	sync.mutex_lock(&browser_mu)
	s := browser_find_locked(p.session_id)
	if !browser_agent_visible_locked(s, caller) {
		sync.mutex_unlock(&browser_mu)
		return "", "not_found", "no such browser session (see `ham-ctl browser tabs`)"
	}
	if s.control.holder.kind == contracts.BROWSER_HOLDER_VIEWER {
		sync.mutex_unlock(&browser_mu)
		return "", BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
	}
	browser_share_end_locked(s, "closed")
	sync.mutex_unlock(&browser_mu)
	started := time.tick_now()
	for time.tick_since(started) < 10 * time.Second {
		sync.mutex_lock(&browser_mu)
		s = browser_find_locked(p.session_id)
		done := s == nil || s.ended
		sync.mutex_unlock(&browser_mu)
		if done do return `{"closed":true}`, "", ""
		time.sleep(20 * time.Millisecond)
	}
	return "", "timeout", "the tab did not close within 10 seconds"
}

// ---- CDP connection to one session's tab ----------------------------------

Browser_Agent_Conn :: struct {
	ws: httpc.WebSocket,
	connected: bool,
	desktop: bool, // The tab is a desktop webview behind the relay.
	session_id, target, cdp_session: string,
	next_id: int,
	buf: [dynamic]byte,
}

browser_agent_connect :: proc(c: ^Browser_Agent_Conn, session_id: string, caller: Browser_Agent_Caller) -> (code, message: string) {
	sync.mutex_lock(&browser_mu)
	s := browser_find_locked(session_id)
	// A stream tab lives in the shared browser (cdp_port); a desktop tab in
	// the desktop app's webview, reached through its relay (browser_session_cdp).
	if !browser_agent_visible_locked(s, caller) || s.target == "" || !s.desktop && s.cdp_port == 0 {
		sync.mutex_unlock(&browser_mu)
		return "not_found", "no such browser session (see `ham-ctl browser tabs`)"
	}
	desktop := s.desktop
	c.desktop = desktop
	port, profile := s.cdp_port, strings.clone(s.cdp_profile)
	c.session_id, c.target = strings.clone(s.id), strings.clone(s.target)
	sync.mutex_unlock(&browser_mu)
	c.buf = make([dynamic]byte)
	c.next_id = 100
	if desktop {
		route, routed := browser_session_cdp(c.session_id)
		if !routed || route.target != c.target do return "not_found", "no such browser session (see `ham-ctl browser tabs`)"
		browser_id, answered := browser_desktop_probe(route.port, route.prefix[1:])
		if !answered do return "source_error", "the desktop app's browser is not reachable"
		url := fmt.tprintf("ws://127.0.0.1:%d%s/devtools/browser/%s", route.port, route.prefix, browser_id)
		conn, err, _ := httpc.websocket_connect(url, "", 2000)
		if err != .None do return "source_error", "the desktop app's browser is not reachable"
		c.ws, c.connected = conn, true
	} else {
		conn, identity := stream_cdp_verified(port, profile)
		if identity != .Verified do return "source_error", "the shared browser is not reachable"
		c.ws, c.connected = conn, true
	}
	result, err := browser_agent_call(c, "Target.attachToTarget", struct {targetId: string, flatten: bool}{c.target, true}, use_session = false)
	if err != "" do return "source_error", fmt.tprintf("could not attach to the tab: %s", err)
	c.cdp_session = browser_json_string(result, "sessionId")
	if !stream_cdp_target_valid(c.cdp_session) do return "source_error", "could not attach to the tab"
	return "", ""
}

browser_agent_disconnect :: proc(c: ^Browser_Agent_Conn) {
	if !c.connected do return
	if c.cdp_session != "" {
		_ = stream_cdp_command(&c.ws, c.next_id + 1, "", "Target.detachFromTarget", struct {sessionId: string}{c.cdp_session})
	}
	httpc.websocket_close(&c.ws)
	c.connected = false
}

// Reads one message into c.buf, allowing replies up to BROWSER_AGENT_MAX_MESSAGE.
@(private = "file")
browser_agent_read :: proc(c: ^Browser_Agent_Conn) -> (complete, ok: bool) {
	chunk: [64 * 1024]byte
	n, info, success := httpc.websocket_receive(&c.ws, chunk[:])
	if !success || info.kind == .Close do return false, false
	if info.kind == .Again || info.kind == .Ping || info.kind == .Pong do return false, true
	if info.kind != .Text || len(c.buf) + n > BROWSER_AGENT_MAX_MESSAGE do return false, false
	append(&c.buf, ..chunk[:n])
	return info.bytes_left == 0 && !info.continuation, true
}

// Sends one command (on the tab's session unless use_session is false) and
// returns its result object, or the CDP error message. Events are skipped.
browser_agent_call :: proc(c: ^Browser_Agent_Conn, method: string, params: $T, use_session := true,
	timeout := BROWSER_AGENT_CALL_TIMEOUT) -> (result: json.Object, err: string) {
	c.next_id += 1
	id := c.next_id
	if !stream_cdp_command(&c.ws, id, c.cdp_session if use_session else "", method, params) do return nil, "the browser connection failed"
	clear(&c.buf)
	started := time.tick_now()
	for time.tick_since(started) < timeout {
		complete, ok := browser_agent_read(c)
		if !ok do return nil, "the browser connection failed"
		if !complete { time.sleep(2 * time.Millisecond); continue }
		value, parse_err := json.parse(c.buf[:], parse_integers = true)
		clear(&c.buf)
		if parse_err != nil do continue
		message, is_object := value.(json.Object)
		if !is_object do continue
		got, _ := browser_json_number(message["id"])
		if got != f64(id) do continue
		if failure, failed := message["error"].(json.Object); failed {
			text := browser_json_string(failure, "message")
			return nil, text if text != "" else "the browser refused the command"
		}
		result, _ = message["result"].(json.Object)
		return result, ""
	}
	return nil, "the browser did not answer in time"
}

browser_json_string :: proc(o: json.Object, key: string) -> string {
	s, _ := o[key].(json.String)
	return string(s)
}

browser_json_number :: proc(v: json.Value) -> (f64, bool) {
	#partial switch n in v {
	case json.Integer: return f64(n), true
	case json.Float: return f64(n), true
	}
	return 0, false
}

// Checks a page-acting command against shared control right before it is
// sent, like the proxy (browser_agent_command_check); mouse input becomes
// agent cursor events.
@(private = "file")
browser_agent_allowed :: proc(c: ^Browser_Agent_Conn, method: string, mouse: Maybe(Browser_Agent_Mouse) = nil) -> bool {
	return browser_agent_command_check(c.target, method, mouse, c.desktop) == .Pass
}

// Sends a page-acting command after the control check.
@(private = "file")
browser_agent_act :: proc(c: ^Browser_Agent_Conn, method: string, params: $T, mouse: Maybe(Browser_Agent_Mouse) = nil) -> (code, message: string) {
	if !browser_agent_allowed(c, method, mouse) do return BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
	if _, err := browser_agent_call(c, method, params); err != "" do return "source_error", fmt.tprintf("%s: %s", method, err)
	return "", ""
}

// ---- Page state and navigation -------------------------------------------

Browser_Agent_Page :: struct {
	url, title, ready_state: string,
	time_origin: f64,
}

@(private = "file")
browser_agent_page :: proc(c: ^Browser_Agent_Conn) -> (page: Browser_Agent_Page, ok: bool) {
	result, err := browser_agent_call(c, "Runtime.evaluate", struct {expression: string, returnByValue: bool}{
		"({u: location.href, t: document.title, r: document.readyState, o: performance.timeOrigin})", true})
	if err != "" do return {}, false
	remote, _ := result["result"].(json.Object)
	value, _ := remote["value"].(json.Object)
	if value == nil do return {}, false
	page.url = browser_report_url(browser_json_string(value, "u"))
	page.title = browser_report_title(browser_json_string(value, "t"))
	page.ready_state = browser_json_string(value, "r")
	page.time_origin, _ = browser_json_number(value["o"])
	return page, true
}

// Waits until the navigation that started from before has loaded: a new
// document (or a new URL in the same one, such as a history or hash change)
// whose readyState is complete. Returns the page with loading set when the
// load did not finish in time; that is not an error.
@(private = "file")
browser_agent_wait_load :: proc(c: ^Browser_Agent_Conn, before: Browser_Agent_Page) -> (page: Browser_Agent_Page, loading: bool) {
	started := time.tick_now()
	for time.tick_since(started) < BROWSER_AGENT_LOAD_TIMEOUT {
		now, ok := browser_agent_page(c)
		if ok {
			page = now
			moved := now.time_origin != before.time_origin || now.url != before.url
			if moved && now.ready_state == "complete" do return page, false
		}
		time.sleep(100 * time.Millisecond)
	}
	return page, true
}

@(private = "file")
browser_agent_page_json :: proc(page: Browser_Agent_Page, loading: bool) -> string {
	encoded, _ := json.marshal(struct {url, title: string, loading: bool}{page.url, page.title, loading})
	return string(encoded)
}

browser_agent_navigate :: proc(c: ^Browser_Agent_Conn, method: string, p: Browser_Agent_Params) -> (data, code, message: string) {
	before, _ := browser_agent_page(c)
	switch method {
	case "navigate":
		if !contracts.browser_url_valid(p.url) do return "", "bad_request", "only http(s) URLs with a host, or about:blank, can be opened"
		if !browser_agent_allowed(c, "Page.navigate") do return "", BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
		result, err := browser_agent_call(c, "Page.navigate", struct {url: string}{p.url})
		if err != "" do return "", "navigation_failed", err
		if text := browser_json_string(result, "errorText"); text != "" do return "", "navigation_failed", text
	case "reload":
		if code, message = browser_agent_act(c, "Page.reload", struct {}{}); code != "" do return
	case "back", "forward":
		history, err := browser_agent_call(c, "Page.getNavigationHistory", struct {}{})
		if err != "" do return "", "source_error", err
		index, _ := browser_json_number(history["currentIndex"])
		entries, _ := history["entries"].(json.Array)
		next := int(index) + (-1 if method == "back" else 1)
		if next < 0 || next >= len(entries) do return "", "no_history", fmt.tprintf("there is no page to go %s to", method)
		entry, _ := entries[next].(json.Object)
		entry_id, _ := browser_json_number(entry["id"])
		if code, message = browser_agent_act(c, "Page.navigateToHistoryEntry", struct {entryId: int}{int(entry_id)}); code != "" do return
	}
	page, loading := browser_agent_wait_load(c, before)
	return browser_agent_page_json(page, loading), "", ""
}

// ---- Snapshot --------------------------------------------------------------

browser_agent_snapshot :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params) -> (data, code, message: string) {
	format := p.format if p.format != "" else "text"
	if format != "text" && format != "json" do return "", "bad_request", "format is text or json"
	page, _ := browser_agent_page(c)
	result, err := browser_agent_call(c, "Accessibility.getFullAXTree", struct {}{}, timeout = 30 * time.Second)
	if err != "" do return "", "source_error", fmt.tprintf("could not read the accessibility tree: %s", err)
	nodes, _ := result["nodes"].(json.Array)
	tree, count, truncated := browser_ax_render(nodes, format, BROWSER_AGENT_SNAPSHOT_MAX_NODES)
	b := strings.builder_make()
	strings.write_string(&b, `{"url":"`)
	bridge_local_write_json_string(&b, page.url)
	strings.write_string(&b, `","title":"`)
	bridge_local_write_json_string(&b, page.title)
	fmt.sbprintf(&b, `","count":%d,"truncated":%v,`, count, truncated)
	if format == "json" {
		strings.write_string(&b, `"nodes":`)
		strings.write_string(&b, tree)
	} else {
		strings.write_string(&b, `"text":"`)
		bridge_local_write_json_string(&b, tree)
		strings.write_string(&b, `"`)
	}
	strings.write_string(&b, "}")
	return strings.to_string(b), "", ""
}

// One accessibility node, as read from Accessibility.getFullAXTree.
Browser_Ax_Node :: struct {
	role, name, value: string,
	ignored: bool,
	backend: int, // backendDOMNodeId; the ref is e<backend>.
	children: [dynamic]string,
	props: [dynamic][2]string, // Shown states: name, value ("" for a plain flag).
}

// Roles that only group other content: unnamed, they are left out and their
// children take their place.
@(private = "file")
browser_ax_flattened :: proc(role: string) -> bool {
	switch role {
	case "generic", "none", "presentation", "GenericContainer", "LineBreak", "paragraph", "Section", "group", "Div", "LayoutTableRow", "LayoutTableCell", "LayoutTable":
		return true
	}
	return false
}

@(private = "file")
browser_ax_value_string :: proc(v: json.Value) -> string {
	#partial switch x in v {
	case json.String: return string(x)
	case json.Boolean: return "true" if x else "false"
	case json.Integer: return fmt.tprintf("%d", x)
	case json.Float:
		if f64(x) == math.trunc(f64(x)) && abs(f64(x)) < 1e15 do return fmt.tprintf("%d", i64(x))
		return fmt.tprintf("%g", f64(x))
	}
	return ""
}

@(private = "file")
browser_ax_field :: proc(o: json.Object, key: string) -> string {
	inner, _ := o[key].(json.Object)
	return browser_ax_value_string(inner["value"])
}

browser_ax_parse :: proc(raw: json.Array) -> (nodes: [dynamic]Browser_Ax_Node, index: map[string]int, root: int) {
	root = -1
	for item in raw {
		o, _ := item.(json.Object)
		if o == nil do continue
		node := Browser_Ax_Node{role = browser_ax_field(o, "role"), name = browser_ax_field(o, "name"), value = browser_ax_field(o, "value")}
		node.ignored, _ = o["ignored"].(json.Boolean)
		backend, _ := browser_json_number(o["backendDOMNodeId"])
		node.backend = int(backend)
		if kids, has := o["childIds"].(json.Array); has {
			for kid in kids do if id, is_string := kid.(json.String); is_string do append(&node.children, string(id))
		}
		if props, has := o["properties"].(json.Array); has {
			for prop in props {
				po, _ := prop.(json.Object)
				name := browser_json_string(po, "name")
				value := browser_ax_field(po, "value")
				switch name {
				case "focused", "disabled", "required", "readonly", "multiselectable", "modal":
					if value == "true" do append(&node.props, [2]string{name, ""})
				case "checked", "pressed", "expanded", "selected":
					if value != "" do append(&node.props, [2]string{name, value})
				case "level":
					if value != "" do append(&node.props, [2]string{name, value})
				}
			}
		}
		id := browser_json_string(o, "nodeId")
		index[id] = len(nodes)
		_, has_parent := o["parentId"]
		if root < 0 && !has_parent do root = len(nodes)
		append(&nodes, node)
	}
	if root < 0 && len(nodes) > 0 do root = 0
	return
}

@(private = "file")
Browser_Ax_Render :: struct {
	nodes: []Browser_Ax_Node,
	index: map[string]int,
	b: strings.Builder,
	json: bool,
	count, max: int,
	truncated: bool,
}

// Renders the tree compactly: one line per kept node in text, or nested
// objects in JSON. Ignored nodes and unnamed grouping nodes are left out
// (their children move up), text that only repeats its parent's name is
// dropped, and every element keeps a ref (e<backendDOMNodeId>) that click,
// type, scroll and hover accept with --ref.
browser_ax_render :: proc(raw: json.Array, format: string, max_nodes: int) -> (out: string, count: int, truncated: bool) {
	nodes, index, root := browser_ax_parse(raw)
	r := Browser_Ax_Render{nodes = nodes[:], index = index, b = strings.builder_make(), json = format == "json", max = max_nodes}
	if r.json do strings.write_byte(&r.b, '[')
	first := true
	if root >= 0 {
		// The document itself is the header (url and title); start below it.
		for kid in nodes[root].children do browser_ax_walk(&r, kid, 0, nodes[root].name, &first)
	}
	if r.json do strings.write_byte(&r.b, ']')
	return strings.to_string(r.b), r.count, r.truncated
}

@(private = "file")
browser_ax_clip :: proc(s: string) -> string {
	text := strings.join(strings.fields(s), " ")
	if len(text) <= BROWSER_AGENT_SNAPSHOT_MAX_NAME do return text
	end := 0
	for _, offset in text {
		if offset > BROWSER_AGENT_SNAPSHOT_MAX_NAME - 3 do break
		end = offset
	}
	return strings.concatenate({text[:end], "..."})
}

@(private = "file")
browser_ax_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for ch in s {
		if ch == '"' || ch == '\\' do strings.write_byte(b, '\\')
		strings.write_rune(b, ch)
	}
	strings.write_byte(b, '"')
}

@(private = "file")
browser_ax_walk :: proc(r: ^Browser_Ax_Render, id: string, depth: int, parent_name: string, first: ^bool) {
	i, found := r.index[id]
	if !found || depth > 100 do return
	node := r.nodes[i]
	name := browser_ax_clip(node.name)
	role := node.role
	if role == "InlineTextBox" do return
	keep := !node.ignored && role != "" && !(browser_ax_flattened(role) && name == "" && len(node.props) == 0)
	if role == "StaticText" {
		// Text is a leaf; drop it when it only repeats the name above it.
		if node.ignored || name == "" || name == browser_ax_clip(parent_name) do return
	}
	if !keep {
		for kid in node.children do browser_ax_walk(r, kid, depth, parent_name, first)
		return
	}
	if r.count >= r.max {
		r.truncated = true
		return
	}
	r.count += 1
	if role == "StaticText" do role = "text"
	ref := fmt.tprintf("e%d", node.backend) if node.backend > 0 && role != "text" else ""
	value := browser_ax_clip(node.value)
	if r.json {
		if !first^ do strings.write_byte(&r.b, ',')
		first^ = false
		strings.write_string(&r.b, `{"role":"`)
		bridge_local_write_json_string(&r.b, role)
		strings.write_byte(&r.b, '"')
		if name != "" { strings.write_string(&r.b, `,"name":"`); bridge_local_write_json_string(&r.b, name); strings.write_byte(&r.b, '"') }
		if value != "" { strings.write_string(&r.b, `,"value":"`); bridge_local_write_json_string(&r.b, value); strings.write_byte(&r.b, '"') }
		if ref != "" { strings.write_string(&r.b, `,"ref":"`); strings.write_string(&r.b, ref); strings.write_byte(&r.b, '"') }
		for prop in node.props {
			strings.write_string(&r.b, `,"`)
			strings.write_string(&r.b, prop[0])
			strings.write_string(&r.b, `":`)
			switch {
			case prop[1] == "": strings.write_string(&r.b, "true")
			case prop[1] == "true" || prop[1] == "false": strings.write_string(&r.b, prop[1])
			case prop[0] == "level": strings.write_string(&r.b, prop[1])
			case: strings.write_byte(&r.b, '"'); bridge_local_write_json_string(&r.b, prop[1]); strings.write_byte(&r.b, '"')
			}
		}
		if len(node.children) > 0 && role != "text" {
			strings.write_string(&r.b, `,"children":[`)
			child_first := true
			for kid in node.children do browser_ax_walk(r, kid, depth + 1, node.name, &child_first)
			strings.write_byte(&r.b, ']')
		}
		strings.write_byte(&r.b, '}')
		return
	}
	for _ in 0 ..< depth do strings.write_string(&r.b, "  ")
	strings.write_string(&r.b, "- ")
	strings.write_string(&r.b, role)
	if name != "" { strings.write_byte(&r.b, ' '); browser_ax_quote(&r.b, name) }
	if value != "" { strings.write_string(&r.b, " value="); browser_ax_quote(&r.b, value) }
	for prop in node.props {
		strings.write_string(&r.b, " [")
		strings.write_string(&r.b, prop[0])
		if prop[1] != "" { strings.write_byte(&r.b, '='); strings.write_string(&r.b, prop[1]) }
		strings.write_byte(&r.b, ']')
	}
	if ref != "" { strings.write_string(&r.b, " [ref="); strings.write_string(&r.b, ref); strings.write_byte(&r.b, ']') }
	strings.write_byte(&r.b, '\n')
	if role != "text" {
		for kid in node.children do browser_ax_walk(r, kid, depth + 1, node.name, first)
	}
}

// ---- Screenshot -------------------------------------------------------------

// Captures the tab as PNG at full scale. A downscaled capture (clip scale
// below 1) repaints the page and disturbs the screencast, so there is none.
// With full_page the whole document is captured, up to
// BROWSER_AGENT_MAX_CAPTURE CSS pixels on each side.
browser_agent_screenshot :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params) -> (data, code, message: string) {
	result: json.Object
	err: string
	if p.full_page {
		metrics, metrics_err := browser_agent_call(c, "Page.getLayoutMetrics", struct {}{})
		if metrics_err != "" do return "", "source_error", metrics_err
		content, _ := metrics["cssContentSize"].(json.Object)
		width, _ := browser_json_number(content["width"])
		height, _ := browser_json_number(content["height"])
		width = clamp(math.ceil(width), 1, BROWSER_AGENT_MAX_CAPTURE)
		height = clamp(math.ceil(height), 1, BROWSER_AGENT_MAX_CAPTURE)
		Clip :: struct {x, y, width, height, scale: f64}
		browser_agent_capture_hold(c.session_id, true)
		defer browser_agent_capture_hold(c.session_id, false)
		result, err = browser_agent_call(c, "Page.captureScreenshot",
			struct {format: string, captureBeyondViewport: bool, clip: Clip}{"png", true, {0, 0, width, height, 1}},
			timeout = 60 * time.Second)
	} else {
		result, err = browser_agent_call(c, "Page.captureScreenshot", struct {format: string}{"png"}, timeout = 30 * time.Second)
	}
	if err != "" do return "", "source_error", fmt.tprintf("could not capture the tab: %s", err)
	encoded := browser_json_string(result, "data")
	width, height, is_png := browser_png_size(encoded)
	if !is_png do return "", "source_error", "the browser returned no PNG image"
	page, _ := browser_agent_page(c)
	out, _ := json.marshal(struct {url, title, format, data: string, width, height: int}{
		page.url, page.title, "png", encoded, width, height})
	return string(out), "", ""
}

// Holds the session's screencast frames during a full-page capture (see
// Browser_Session.capture_holds). Releasing waits a moment first, because the
// worker reads its frames on another connection and the last frame of the
// tall layout may still be on its way; then the worker restarts the screencast.
BROWSER_AGENT_CAPTURE_GRACE :: 250 * time.Millisecond

browser_agent_capture_hold :: proc(session_id: string, hold: bool) {
	if !hold do time.sleep(BROWSER_AGENT_CAPTURE_GRACE)
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil do return
	if hold {
		s.capture_holds += 1
	} else {
		s.capture_holds = max(s.capture_holds - 1, 0)
		s.capture_refresh = s.capture_holds == 0
	}
}

// The pixel size of a base64 PNG, from its IHDR chunk (bytes 16 to 23).
browser_png_size :: proc(encoded: string) -> (width, height: int, ok: bool) {
	if len(encoded) < 32 do return 0, 0, false
	head, err := base64.decode(encoded[:32])
	if err != nil || len(head) < 24 || string(head[1:4]) != "PNG" || string(head[12:16]) != "IHDR" do return 0, 0, false
	be :: proc(b: []byte) -> int { return int(b[0]) << 24 | int(b[1]) << 16 | int(b[2]) << 8 | int(b[3]) }
	return be(head[16:20]), be(head[20:24]), true
}

// ---- Input -----------------------------------------------------------------

// The viewport point (CSS pixels) of --ref (the centre of the element, which
// is scrolled into view first) or of --x/--y.
@(private = "file")
browser_agent_point :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params, required := true) -> (x, y: f64, has: bool, code, message: string) {
	if p.ref != "" {
		if p.xy do return 0, 0, false, "bad_request", "give either --ref or --x/--y"
		backend, ok := browser_agent_parse_ref(p.ref)
		if !ok do return 0, 0, false, "bad_request", "a ref looks like e123 (from `ham-ctl browser snapshot`)"
		_, scroll_err := browser_agent_call(c, "DOM.scrollIntoViewIfNeeded", struct {backendNodeId: int}{backend})
		quads, err := browser_agent_call(c, "DOM.getContentQuads", struct {backendNodeId: int}{backend})
		if scroll_err != "" || err != "" do return 0, 0, false, BROWSER_AGENT_STALE_REF, fmt.tprintf("ref %s is not on the page any more; take a new snapshot", p.ref)
		list, _ := quads["quads"].(json.Array)
		for quad in list {
			points, _ := quad.(json.Array)
			if len(points) != 8 do continue
			sx, sy: f64
			for k in 0 ..< 4 {
				px, _ := browser_json_number(points[2 * k])
				py, _ := browser_json_number(points[2 * k + 1])
				sx, sy = sx + px, sy + py
			}
			return sx / 4, sy / 4, true, "", ""
		}
		return 0, 0, false, BROWSER_AGENT_STALE_REF, fmt.tprintf("ref %s has no visible box; take a new snapshot", p.ref)
	}
	if p.xy {
		if !(p.x >= 0 && p.y >= 0) || math.is_inf(p.x) || math.is_inf(p.y) do return 0, 0, false, "bad_request", "--x and --y are CSS pixels in the viewport (0 or more)"
		return p.x, p.y, true, "", ""
	}
	if required do return 0, 0, false, "bad_request", "give --ref (from `ham-ctl browser snapshot`) or --x and --y"
	return 0, 0, false, "", ""
}

browser_agent_parse_ref :: proc(ref: string) -> (int, bool) {
	if len(ref) < 2 || len(ref) > 12 || ref[0] != 'e' do return 0, false
	for ch in ref[1:] do if ch < '0' || ch > '9' do return 0, false
	value, ok := strconv.parse_int(ref[1:], 10)
	return value, ok && value > 0
}

Browser_Agent_Mouse_Event :: struct {
	type: string,
	x, y: f64,
	button: string,
	buttons, clickCount: int,
	deltaX, deltaY: f64,
}

@(private = "file")
browser_agent_mouse :: proc(c: ^Browser_Agent_Conn, event: Browser_Agent_Mouse_Event) -> (code, message: string) {
	return browser_agent_act(c, "Input.dispatchMouseEvent", event, Browser_Agent_Mouse{event.type, event.x, event.y})
}

@(private = "file")
browser_agent_click_at :: proc(c: ^Browser_Agent_Conn, x, y: f64) -> (code, message: string) {
	if code, message = browser_agent_mouse(c, {type = "mouseMoved", x = x, y = y, button = "none"}); code != "" do return
	if code, message = browser_agent_mouse(c, {type = "mousePressed", x = x, y = y, button = "left", buttons = 1, clickCount = 1}); code != "" do return
	return browser_agent_mouse(c, {type = "mouseReleased", x = x, y = y, button = "left", clickCount = 1})
}

@(private = "file")
browser_agent_done :: proc(action: string, x, y: f64, has: bool) -> string {
	Done :: struct {done: string, x, y: f64}
	encoded: []byte
	if has {
		encoded, _ = json.marshal(Done{action, math.round(x * 10) / 10, math.round(y * 10) / 10})
	} else {
		encoded, _ = json.marshal(struct {done: string}{action})
	}
	return string(encoded)
}

browser_agent_pointer :: proc(c: ^Browser_Agent_Conn, method: string, p: Browser_Agent_Params) -> (data, code, message: string) {
	// Refuse before scrolling a ref into view: that moves the page too.
	if !browser_agent_allowed(c, "Input.dispatchMouseEvent") do return "", BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
	x, y: f64
	x, y, _, code, message = browser_agent_point(c, p)
	if code != "" do return
	if method == "click" {
		code, message = browser_agent_click_at(c, x, y)
	} else {
		code, message = browser_agent_mouse(c, {type = "mouseMoved", x = x, y = y, button = "none"})
	}
	if code != "" do return
	return browser_agent_done(method, x, y, true), "", ""
}

browser_agent_scroll :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params) -> (data, code, message: string) {
	if p.dx == 0 && p.dy == 0 || math.is_nan(p.dx) || math.is_nan(p.dy) do return "", "bad_request", "give --dy and/or --dx in CSS pixels (positive scrolls down or right)"
	if !browser_agent_allowed(c, "Input.dispatchMouseEvent") do return "", BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
	x, y: f64
	has: bool
	x, y, has, code, message = browser_agent_point(c, p, required = false)
	if code != "" do return
	if !has {
		sync.mutex_lock(&browser_mu)
		if s := browser_find_locked(c.session_id); s != nil do x, y = s.control.viewport_w / 2, s.control.viewport_h / 2
		sync.mutex_unlock(&browser_mu)
	}
	if code, message = browser_agent_mouse(c, {type = "mouseWheel", x = x, y = y, button = "none", deltaX = p.dx, deltaY = p.dy}); code != "" do return
	return browser_agent_done("scroll", x, y, true), "", ""
}

browser_agent_type :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params) -> (data, code, message: string) {
	if len(p.text) > BROWSER_AGENT_MAX_TEXT || !utf8.valid_string(p.text) do return "", "bad_request", "--text must be UTF-8 and at most 64 KiB"
	if p.text == "" && !p.submit && !p.clear do return "", "bad_request", "give --text (and optionally --clear or --submit)"
	if !browser_agent_allowed(c, "Input.insertText") do return "", BROWSER_AGENT_HUMAN_CONTROL, BROWSER_HUMAN_CONTROL_ERROR
	// Focus the element by clicking it, as a person would.
	x, y: f64
	has: bool
	x, y, has, code, message = browser_agent_point(c, p, required = false)
	if code != "" do return
	if has {
		if code, message = browser_agent_click_at(c, x, y); code != "" do return
	}
	if p.clear {
		// Select all is Meta+A on macOS and Control+A elsewhere.
		select_all :: "Meta+a" when ODIN_OS == .Darwin else "Control+a"
		if code, message = browser_agent_press(c, select_all); code != "" do return
		if code, message = browser_agent_press(c, "Backspace"); code != "" do return
	}
	if p.text != "" {
		if code, message = browser_agent_act(c, "Input.insertText", struct {text: string}{p.text}); code != "" do return
	}
	if p.submit {
		if code, message = browser_agent_press(c, "Enter"); code != "" do return
	}
	return browser_agent_done("type", x, y, has), "", ""
}

browser_agent_press_command :: proc(c: ^Browser_Agent_Conn, p: Browser_Agent_Params) -> (data, code, message: string) {
	if _, ok := browser_agent_parse_key(p.key); !ok do return "", "bad_request", "a key looks like Enter, Tab, Escape, ArrowDown, a or Control+a"
	if code, message = browser_agent_press(c, p.key); code != "" do return
	return `{"done":"press"}`, "", ""
}

// A key press for Input.dispatchKeyEvent, parsed from "Shift+Tab", "a",
// "Enter" or "Control+a". modifiers uses the CDP bits (Alt 1, Control 2,
// Meta 4, Shift 8).
Browser_Agent_Key :: struct {
	key, code, text: string,
	modifiers, virtual_key: int,
}

browser_agent_parse_key :: proc(spec: string) -> (k: Browser_Agent_Key, ok: bool) {
	if spec == "" || len(spec) > 64 do return {}, false
	rest := spec
	for {
		plus := strings.index_byte(rest, '+')
		if plus <= 0 || plus == len(rest) - 1 do break
		switch rest[:plus] {
		case "Alt": k.modifiers |= 1
		case "Control", "Ctrl": k.modifiers |= 2
		case "Meta", "Cmd": k.modifiers |= 4
		case "Shift": k.modifiers |= 8
		case: return {}, false
		}
		rest = rest[plus + 1:]
	}
	k.key = rest
	switch rest {
	case "Enter": k.code, k.text = "Enter", "\r"
	case "Tab", "Escape", "Backspace", "Delete", "Home", "End", "PageUp", "PageDown", "Insert",
	     "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown":
		k.code = rest
	case "Space", " ":
		k.key, k.code, k.text = " ", "Space", " "
	case:
		ch, width := utf8.decode_rune_in_string(rest)
		if width == len(rest) && ch > ' ' && ch != utf8.RUNE_ERROR {
			k.text = rest
			switch {
			case ch >= 'a' && ch <= 'z': k.code = fmt.tprintf("Key%c", ch - 32)
			case ch >= 'A' && ch <= 'Z': k.code = fmt.tprintf("Key%c", ch)
			case ch >= '0' && ch <= '9': k.code = fmt.tprintf("Digit%c", ch)
			}
		} else if len(rest) >= 2 && len(rest) <= 3 && rest[0] == 'F' {
			n, n_ok := strconv.parse_int(rest[1:], 10)
			if !n_ok || n < 1 || n > 12 do return {}, false
			k.code, k.virtual_key = rest, 111 + n
		} else {
			return {}, false
		}
	}
	if k.virtual_key == 0 do k.virtual_key = stream_input_virtual_key(k.key, k.code)
	// A shortcut (Control, Alt or Meta held) types no text.
	if k.modifiers & 7 != 0 do k.text = ""
	return k, true
}

@(private = "file")
browser_agent_press :: proc(c: ^Browser_Agent_Conn, spec: string) -> (code, message: string) {
	k, ok := browser_agent_parse_key(spec)
	if !ok do return "bad_request", "unknown key"
	Key_Event :: struct {type, key, code, text: string, modifiers, windowsVirtualKeyCode: int}
	down := "keyDown" if k.text != "" else "rawKeyDown"
	if code, message = browser_agent_act(c, "Input.dispatchKeyEvent", Key_Event{down, k.key, k.code, k.text, k.modifiers, k.virtual_key}); code != "" do return
	return browser_agent_act(c, "Input.dispatchKeyEvent", Key_Event{"keyUp", k.key, k.code, "", k.modifiers, k.virtual_key})
}
