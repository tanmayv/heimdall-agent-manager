#+build !windows
package main

import "base:runtime"

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

@(private = "file")
AGENT_TEST_SESSION :: "abcdef0123456789abcdef0123456789"
@(private = "file")
AGENT_TEST_OTHER :: "bbcdef0123456789abcdef0123456789"
@(private = "file")
AGENT_TEST_CALLER :: Browser_Agent_Caller{owner = "owner_1", instance = "inst_a", run_count = 1}

@(test)
test_browser_agent_parse_key :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	k, ok := browser_agent_parse_key("Enter")
	testing.expect(t, ok && k.key == "Enter" && k.code == "Enter" && k.text == "\r" && k.virtual_key == 13)
	k, ok = browser_agent_parse_key("a")
	testing.expect(t, ok && k.key == "a" && k.code == "KeyA" && k.text == "a" && k.virtual_key == 'A')
	k, ok = browser_agent_parse_key("Control+a")
	testing.expect(t, ok && k.key == "a" && k.modifiers == 2 && k.text == "", "a shortcut types no text")
	k, ok = browser_agent_parse_key("Shift+Tab")
	testing.expect(t, ok && k.key == "Tab" && k.modifiers == 8 && k.virtual_key == 9)
	k, ok = browser_agent_parse_key("F5")
	testing.expect(t, ok && k.code == "F5" && k.virtual_key == 116)
	k, ok = browser_agent_parse_key("Space")
	testing.expect(t, ok && k.key == " " && k.text == " ")
	k, ok = browser_agent_parse_key("+")
	testing.expect(t, ok && k.key == "+" && k.text == "+", "the plus key itself")
	for bad in ([?]string{"", "Hyper+a", "F13", "Control+", "abc", "Control+abc"}) {
		_, ok = browser_agent_parse_key(bad)
		testing.expectf(t, !ok, "%q is not a key", bad)
	}
	header := [?]byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R', 0, 0, 5, 0, 0, 0, 3, 32, 8, 6}
	w, h, png_ok := browser_png_size(base64.encode(header[:]))
	testing.expect(t, png_ok && w == 1280 && h == 800, "size from the PNG header")
	_, _, png_ok = browser_png_size(base64.encode(transmute([]byte)string("GIF89a not a png at all, padding..")))
	testing.expect(t, !png_ok, "not a PNG")
	ref, ref_ok := browser_agent_parse_ref("e123")
	testing.expect(t, ref_ok && ref == 123)
	for bad in ([?]string{"", "e", "123", "e-1", "e0", "x12", "e12a"}) {
		_, ref_ok = browser_agent_parse_ref(bad)
		testing.expectf(t, !ref_ok, "%q is not a ref", bad)
	}
}

@(private = "file")
AGENT_TEST_AX_TREE :: `[
 {"nodeId":"1","ignored":false,"role":{"type":"role","value":"RootWebArea"},"name":{"type":"computedString","value":"Shop"},"childIds":["2","9"],"backendDOMNodeId":1},
 {"nodeId":"2","parentId":"1","ignored":false,"role":{"type":"role","value":"generic"},"name":{"type":"computedString","value":""},"childIds":["3","4","6","8"],"backendDOMNodeId":5},
 {"nodeId":"3","parentId":"2","ignored":false,"role":{"type":"role","value":"heading"},"name":{"type":"computedString","value":"Welcome   to\nthe shop"},"properties":[{"name":"level","value":{"type":"integer","value":1}}],"childIds":["31"],"backendDOMNodeId":7},
 {"nodeId":"31","parentId":"3","ignored":false,"role":{"type":"internalRole","value":"StaticText"},"name":{"type":"computedString","value":"Welcome to the shop"},"childIds":["32"],"backendDOMNodeId":8},
 {"nodeId":"32","parentId":"31","ignored":false,"role":{"type":"internalRole","value":"InlineTextBox"},"name":{"type":"computedString","value":"Welcome to the shop"},"backendDOMNodeId":8},
 {"nodeId":"4","parentId":"2","ignored":false,"role":{"type":"role","value":"button"},"name":{"type":"computedString","value":"Buy \"now\""},"properties":[{"name":"focusable","value":{"type":"booleanOrUndefined","value":true}},{"name":"disabled","value":{"type":"boolean","value":true}}],"childIds":["5"],"backendDOMNodeId":12},
 {"nodeId":"5","parentId":"4","ignored":false,"role":{"type":"internalRole","value":"StaticText"},"name":{"type":"computedString","value":"Buy \"now\""},"backendDOMNodeId":13},
 {"nodeId":"6","parentId":"2","ignored":false,"role":{"type":"role","value":"textbox"},"name":{"type":"computedString","value":"Email"},"value":{"type":"string","value":"a@b.c"},"properties":[{"name":"focused","value":{"type":"booleanOrUndefined","value":true}},{"name":"required","value":{"type":"boolean","value":false}}],"childIds":[],"backendDOMNodeId":21},
 {"nodeId":"8","parentId":"2","ignored":true,"role":{"type":"role","value":"none"},"childIds":["81"],"backendDOMNodeId":30},
 {"nodeId":"81","parentId":"8","ignored":false,"role":{"type":"role","value":"checkbox"},"name":{"type":"computedString","value":"Gift"},"properties":[{"name":"checked","value":{"type":"tristate","value":"false"}}],"childIds":[],"backendDOMNodeId":31},
 {"nodeId":"9","parentId":"1","ignored":false,"role":{"type":"role","value":"paragraph"},"name":{"type":"computedString","value":""},"childIds":["91","99"],"backendDOMNodeId":40},
 {"nodeId":"91","parentId":"9","ignored":false,"role":{"type":"internalRole","value":"StaticText"},"name":{"type":"computedString","value":"Free delivery"},"backendDOMNodeId":41}
]`

@(test)
test_browser_agent_snapshot_tree_is_compact :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, err := json.parse_string(AGENT_TEST_AX_TREE, parse_integers = true)
	if !testing.expect(t, err == nil) do return
	nodes := value.(json.Array)
	text, count, truncated := browser_ax_render(nodes, "text", 100)
	want := strings.join({
		`- heading "Welcome to the shop" [level=1] [ref=e7]`,
		`- button "Buy \"now\"" [disabled] [ref=e12]`,
		`- textbox "Email" value="a@b.c" [focused] [ref=e21]`,
		`- checkbox "Gift" [checked=false] [ref=e31]`,
		`- text "Free delivery"`,
		``,
	}, "\n")
	testing.expect_value(t, text, want)
	testing.expect_value(t, count, 5)
	testing.expect(t, !truncated)

	_, count, truncated = browser_ax_render(nodes, "text", 2)
	testing.expect(t, truncated && count == 2, "capped at max nodes")

	encoded, _, _ := browser_ax_render(nodes, "json", 100)
	parsed, parse_err := json.parse_string(encoded)
	if !testing.expectf(t, parse_err == nil, "json snapshot parses: %s", encoded) do return
	list := parsed.(json.Array)
	testing.expect_value(t, len(list), 5)
	heading := list[0].(json.Object)
	testing.expect(t, heading["role"].(json.String) == "heading" && heading["ref"].(json.String) == "e7" && heading["level"].(json.Float) == 1)
	button := list[1].(json.Object)
	testing.expect(t, button["disabled"].(json.Boolean) == true && button["name"].(json.String) == `Buy "now"`)
	checkbox := list[3].(json.Object)
	testing.expect(t, checkbox["checked"].(json.Boolean) == false)
}

// Places a session as the worker leaves it once the tab exists.
@(private = "file")
agent_test_session :: proc(id, instance, target: string) -> ^Browser_Session {
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(id, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.instance = strings.clone(instance, runtime.heap_allocator())
	s.state.session_id = s.id
	s.state.url = strings.clone("https://example.com/", runtime.heap_allocator())
	s.state.title = strings.clone("Example", runtime.heap_allocator())
	s.target = strings.clone(target, runtime.heap_allocator())
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	s.opened = true
	browser_control_init(&s.control)
	return s
}

@(private = "file")
agent_test_reset :: proc() {
	sync.mutex_lock(&browser_mu)
	workers := make([dynamic]^thread.Thread, context.temp_allocator)
	for s in browser_sessions {
		if s == nil || s.worker == nil do continue
		// A live session's worker runs until the session ends.
		if !s.ended do browser_share_end_locked(s, "closed")
		append(&workers, s.worker)
	}
	sync.mutex_unlock(&browser_mu)
	// Join outside browser_mu: a real session worker takes it.
	for w in workers do thread.join(w)
	sync.mutex_lock(&browser_mu)
	for &slot in browser_sessions {
		if slot == nil do continue
		if slot.worker != nil do thread.destroy(slot.worker)
		slot.profile, slot.binary = "", ""
		browser_session_free(slot)
		slot = nil
	}
	sync.mutex_unlock(&browser_mu)
}

@(private = "file")
agent_test_code :: proc(method: string, p: Browser_Agent_Params, caller := AGENT_TEST_CALLER) -> string {
	_, code, _ := browser_agent_run(method, p, caller)
	return code
}

@(private = "file")
agent_test_never_live :: proc(_: string, _: int) -> bool { return false }

// Visibility, listing, the control check before page-acting commands and the
// end of agent-opened sessions with their run, without a browser.
@(test)
test_browser_agent_tabs_visibility_and_control :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	context.allocator = context.temp_allocator
	defer agent_test_reset()
	sync.mutex_lock(&browser_mu)
	browser_sessions[0] = agent_test_session(AGENT_TEST_SESSION, "", "TARGET1")
	browser_sessions[1] = agent_test_session(AGENT_TEST_OTHER, "inst_other", "TARGET2")
	browser_sessions[1].run_count = 1
	sync.mutex_unlock(&browser_mu)

	data, code, _ := browser_agent_run("tabs", {}, AGENT_TEST_CALLER)
	testing.expect_value(t, code, "")
	tabs: struct {tabs: []Browser_Agent_Tab}
	testing.expect(t, json.unmarshal_string(data, &tabs) == nil)
	if testing.expectf(t, len(tabs.tabs) == 1, "only the person's tab is listed: %s", data) {
		tab := tabs.tabs[0]
		testing.expect(t, tab.id == AGENT_TEST_SESSION && tab.controller == "none" && tab.backing == "stream" &&
			tab.opened_by == "person" && tab.url == "https://example.com/" && tab.title == "Example")
	}
	// Another agent's session is not this agent's to use; nor any other owner's.
	testing.expect_value(t, agent_test_code("snapshot", {session_id = AGENT_TEST_OTHER}), "not_found")
	testing.expect_value(t, agent_test_code("close", {session_id = AGENT_TEST_OTHER}), "not_found")
	stranger := AGENT_TEST_CALLER
	stranger.owner = "owner_2"
	testing.expect_value(t, agent_test_code("close", {session_id = AGENT_TEST_SESSION}, stranger), "not_found")
	// The other agent sees its own session as its own.
	other := AGENT_TEST_CALLER
	other.instance = "inst_other"
	data, _, _ = browser_agent_run("tabs", {}, other)
	testing.expect(t, strings.contains(data, `"opened_by":"you"`) && strings.contains(data, AGENT_TEST_OTHER), data)
	// A later run of that instance does not inherit the earlier run's session.
	other.run_count = 2
	data, _, _ = browser_agent_run("tabs", {}, other)
	testing.expect(t, !strings.contains(data, AGENT_TEST_OTHER), data)

	// A person holds control: closing is refused and the tab stays.
	sync.mutex_lock(&browser_mu)
	_ = browser_control_set_locked(browser_sessions[0], {contracts.BROWSER_HOLDER_VIEWER, "viewer_1"})
	sync.mutex_unlock(&browser_mu)
	data, _, _ = browser_agent_run("tabs", {}, AGENT_TEST_CALLER)
	testing.expect(t, strings.contains(data, `"controller":"person"`), data)
	message: string
	_, code, message = browser_agent_run("close", {session_id = AGENT_TEST_SESSION}, AGENT_TEST_CALLER)
	testing.expect_value(t, code, BROWSER_AGENT_HUMAN_CONTROL)
	testing.expect(t, strings.contains(message, "human has control, wait"), message)
	sync.mutex_lock(&browser_mu)
	testing.expect(t, browser_sessions[0].end_reason == "" && len(browser_sessions[0].commands) == 0, "nothing queued")
	_ = browser_control_set_locked(browser_sessions[0], {contracts.BROWSER_HOLDER_NONE, ""})
	sync.mutex_unlock(&browser_mu)

	// Commands on a session without a browser endpoint fail cleanly.
	testing.expect_value(t, agent_test_code("snapshot", {session_id = AGENT_TEST_SESSION}), "not_found")
	testing.expect_value(t, agent_test_code("bogus", {session_id = AGENT_TEST_SESSION}), "not_found")
	// Opening needs the Hub connection (people must be able to see the tab).
	sync.mutex_lock(&browser_mu)
	connected := browser_hub_connected
	browser_hub_connected = false
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, agent_test_code("open", {url = "https://example.com/"}), "unavailable")
	testing.expect_value(t, agent_test_code("open", {url = "file:///etc/passwd"}), "bad_request")
	sync.mutex_lock(&browser_mu)
	browser_hub_connected = connected
	sync.mutex_unlock(&browser_mu)

	// An agent-opened session ends with its run, like a share.
	sync.mutex_lock(&browser_mu)
	browser_sessions[1].agent_opened, browser_sessions[1].run_count = true, 1
	sync.mutex_unlock(&browser_mu)
	stream_share_sweep(agent_test_never_live, stream_test_gate_open)
	sync.mutex_lock(&browser_mu)
	testing.expect_value(t, browser_sessions[1].end_reason, "instance_ended")
	testing.expect(t, len(browser_sessions[1].commands) == 1 && browser_sessions[1].commands[0].action == "close", "its tab is closed")
	testing.expect_value(t, browser_sessions[0].end_reason, "") // A person's session is not swept.
	sync.mutex_unlock(&browser_mu)
}

// ---- Real Chromium (opt-in: HEIMDALL_TEST_CHROMIUM=/path/to/chrome) ------

@(private = "file")
agent_test_profile, agent_test_binary: string
@(private = "file")
agent_test_port: u16

@(private = "file")
agent_test_start :: proc(s: ^Browser_Session) -> ^thread.Thread {
	s.profile, s.port, s.binary = agent_test_profile, agent_test_port, agent_test_binary
	return thread.create_and_start_with_data(s, browser_session_worker)
}

@(private = "file")
agent_test_ok :: proc(t: ^testing.T, method: string, p: Browser_Agent_Params, loc := #caller_location) -> string {
	data, code, message := browser_agent_run(method, p, AGENT_TEST_CALLER)
	testing.expectf(t, code == "", "%s: %s %s", method, code, message, loc = loc)
	return data
}

@(private = "file")
agent_test_eval :: proc(t: ^testing.T, session_id, expression: string) -> string {
	c: Browser_Agent_Conn
	if code, message := browser_agent_connect(&c, session_id, AGENT_TEST_CALLER); code != "" {
		testing.expectf(t, false, "connect: %s %s", code, message)
		return ""
	}
	defer browser_agent_disconnect(&c)
	result, err := browser_agent_call(&c, "Runtime.evaluate", struct {expression: string, returnByValue: bool}{expression, true})
	if !testing.expectf(t, err == "", "evaluate %s: %s", expression, err) do return ""
	remote, _ := result["result"].(json.Object)
	#partial switch v in remote["value"] {
	case json.String: return string(v)
	case json.Integer: return fmt.tprintf("%d", v)
	case json.Float: return fmt.tprintf("%d", int(v))
	case json.Boolean: return "true" if v else "false"
	}
	return ""
}

// The ref of the first snapshot line containing needle.
@(private = "file")
agent_test_ref :: proc(snapshot, needle: string) -> string {
	for line in strings.split_lines(snapshot) {
		if !strings.contains(line, needle) do continue
		_, _, rest := strings.partition(line, "[ref=")
		ref, _, _ := strings.partition(rest, "]")
		return ref
	}
	return ""
}

@(private = "file")
agent_test_take_cursors :: proc(session_id: string) -> []contracts.Browser_Cursor {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil do return nil
	out := make([]contracts.Browser_Cursor, len(s.control.cursors), context.temp_allocator)
	copy(out, s.control.cursors[:])
	clear(&s.control.cursors)
	return out
}

@(private = "file")
agent_test_set_holder :: proc(session_id, kind, id: string) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	if s := browser_find_locked(session_id); s != nil do _ = browser_control_set_locked(s, {kind, id})
}

@(test)
test_browser_agent_commands_real_chromium :: proc(t: ^testing.T) {
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	sync.mutex_lock(&browser_test_registry_mu) // One real browser at a time.
	defer sync.mutex_unlock(&browser_test_registry_mu)
	context.allocator = context.temp_allocator
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	port := stream_profile_port(profile, 0)
	agent_test_profile, agent_test_port, agent_test_binary = profile, port, binary
	defer {
		agent_test_reset()
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
			httpc.websocket_close(&conn)
			start := time.tick_now()
			for time.tick_since(start) < 5 * time.Second {
				if _, again := stream_cdp_verified(port, profile); again == .Absent do break
				time.sleep(50 * time.Millisecond)
			}
		}
		for _ in 0 ..< 20 {
			if os.remove_all(root) == nil && !os.exists(root) do break
			time.sleep(100 * time.Millisecond)
		}
		agent_test_profile, agent_test_port, agent_test_binary = "", 0, ""
	}
	page := fmt.tprintf("%s/agent.html", root)
	html := `<!doctype html><title>Agent page</title><h1>Agent test</h1>` +
		`<button onclick="document.title='Clicked'">Go</button>` +
		`<input aria-label="Name"><div style="height:3000px">tall</div><p>end</p>`
	testing.expect(t, os.write_entire_file(page, transmute([]byte)string(html)) == nil)

	// A person's session (opened as the Hub would), on file:// as the session tests do.
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(AGENT_TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	browser_control_init(&s.control)
	append(&s.commands, Browser_Command{strings.clone("open", runtime.heap_allocator()), "open", strings.clone(fmt.tprintf("file://%s", page), runtime.heap_allocator())})
	sync.mutex_lock(&browser_mu)
	browser_sessions[0] = s
	s.worker = agent_test_start(s)
	sync.mutex_unlock(&browser_mu)
	if !testing.expect_value(t, browser_agent_wait_opened(AGENT_TEST_SESSION, 30 * time.Second), "") do return
	id := AGENT_TEST_SESSION

	// A failed attach (the tab went away between lookup and attach) closes
	// its browser connection: no file descriptors pile up in the bridge.
	when ODIN_OS == .Linux {
		fds_before := agent_test_open_fds()
		sync.mutex_lock(&browser_mu)
		real_target := s.target
		s.target = strings.clone("0000000000000000000000000000DEAD", runtime.heap_allocator())
		sync.mutex_unlock(&browser_mu)
		for _ in 0 ..< 5 {
			_, failed, _ := browser_agent_run("snapshot", {session_id = AGENT_TEST_SESSION}, AGENT_TEST_CALLER)
			testing.expect_value(t, failed, "source_error")
		}
		sync.mutex_lock(&browser_mu)
		delete(s.target, runtime.heap_allocator())
		s.target = real_target
		sync.mutex_unlock(&browser_mu)
		fds_after := agent_test_open_fds()
		testing.expectf(t, fds_after < fds_before + 2, "failed attaches leak connections: %d fds before, %d after", fds_before, fds_after)
	}

	// Listing and reading.
	tabs := agent_test_ok(t, "tabs", {})
	testing.expect(t, strings.contains(tabs, id) && strings.contains(tabs, `"opened_by":"person"`), tabs)
	snap: struct {url, title, text: string, count: int, truncated: bool}
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "snapshot", {session_id = id}), &snap) == nil)
	testing.expect(t, snap.title == "Agent page" && strings.has_suffix(snap.url, "/agent.html"), snap.url)
	testing.expect(t, strings.contains(snap.text, `- heading "Agent test" [level=1] [ref=e`), snap.text)
	button := agent_test_ref(snap.text, `button "Go"`)
	input := agent_test_ref(snap.text, `textbox "Name"`)
	testing.expectf(t, button != "" && input != "", "refs for the button and the textbox:\n%s", snap.text)
	json_snap := agent_test_ok(t, "snapshot", {session_id = id, format = "json"})
	testing.expect(t, strings.contains(json_snap, `"nodes":[`) && strings.contains(json_snap, button), json_snap)

	// Click by ref: the page reacts and the agent cursor shows the click.
	_ = agent_test_take_cursors(id)
	agent_test_ok(t, "click", {session_id = id, ref = button})
	testing.expect_value(t, agent_test_eval(t, id, "document.title"), "Clicked")
	cursors := agent_test_take_cursors(id)
	clicked := false
	for c in cursors do if c.kind == contracts.BROWSER_CURSOR_CLICK && c.x > 0 && c.x < 1 && c.y > 0 && c.y < 1 do clicked = true
	testing.expectf(t, clicked, "a click cursor inside the viewport: %v", cursors)

	// Type into the textbox by ref, then replace the text.
	agent_test_ok(t, "type", {session_id = id, ref = input, text = "hello"})
	testing.expect_value(t, agent_test_eval(t, id, "document.querySelector('input').value"), "hello")
	agent_test_ok(t, "type", {session_id = id, ref = input, text = "world", clear = true})
	testing.expect_value(t, agent_test_eval(t, id, "document.querySelector('input').value"), "world")
	agent_test_ok(t, "press", {session_id = id, key = "Backspace"})
	testing.expect_value(t, agent_test_eval(t, id, "document.querySelector('input').value"), "worl")
	// Hover by coordinates moves the cursor; scroll moves the page.
	_ = agent_test_take_cursors(id)
	agent_test_ok(t, "hover", {session_id = id, xy = true, x = 640, y = 400})
	moved := agent_test_take_cursors(id)
	testing.expectf(t, len(moved) == 1 && moved[0].kind == contracts.BROWSER_CURSOR_MOVE && abs(moved[0].x - 0.5) < 0.01, "hover cursor at the centre: %v", moved)
	agent_test_ok(t, "scroll", {session_id = id, dy = 600})
	scrolled := false
	for _ in 0 ..< 50 {
		if agent_test_eval(t, id, "scrollY > 0") == "true" { scrolled = true; break }
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, scrolled, "the page scrolled")
	_, stale, _ := browser_agent_run("click", {session_id = id, ref = "e999999"}, AGENT_TEST_CALLER)
	testing.expect_value(t, stale, BROWSER_AGENT_STALE_REF)

	// Screenshots are full scale PNGs; a full-page one covers the whole document.
	shot: struct {data: string, width, height: int}
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "screenshot", {session_id = id}), &shot) == nil)
	png, decode_err := base64.decode(shot.data)
	testing.expect(t, decode_err == nil && len(png) > 8 && string(png[1:4]) == "PNG", "a PNG")
	testing.expectf(t, shot.width == 1280 && shot.height == 800, "viewport capture %dx%d", shot.width, shot.height)
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "screenshot", {session_id = id, full_page = true}), &shot) == nil)
	// The document is as wide as the viewport less its scrollbar, and taller.
	testing.expectf(t, shot.width > 1200 && shot.width <= 1280 && shot.height > 3000, "full page %dx%d", shot.width, shot.height)
	png, decode_err = base64.decode(shot.data)
	testing.expect(t, decode_err == nil && len(png) > 8 && string(png[1:4]) == "PNG", "a full-page PNG")

	// Screenshots do not disturb people watching: every screencast frame keeps
	// the tab's 1280x800 shape (no tall full-page layout reaches viewers) and
	// the page settles back on one still, without a motion/still loop.
	agent_test_screenshots_keep_screencast(t, s)

	// A person takes control: page-acting commands are refused, reads still work.
	_ = agent_test_take_cursors(id)
	agent_test_set_holder(id, contracts.BROWSER_HOLDER_VIEWER, "viewer_1")
	for method in ([?]string{"click", "hover", "type", "press", "scroll", "navigate", "reload", "close"}) {
		p := Browser_Agent_Params{session_id = id, ref = button, text = "x", key = "a", dy = 10, url = "about:blank"}
		if method == "navigate" || method == "reload" || method == "close" || method == "press" do p.ref = ""
		_, code, message := browser_agent_run(method, p, AGENT_TEST_CALLER)
		testing.expectf(t, code == BROWSER_AGENT_HUMAN_CONTROL && strings.contains(message, "human has control, wait"), "%s refused: %s %s", method, code, message)
	}
	testing.expect_value(t, len(agent_test_take_cursors(id)), 0)
	testing.expect_value(t, agent_test_eval(t, id, "document.querySelector('input').value"), "worl")
	agent_test_ok(t, "snapshot", {session_id = id})
	agent_test_ok(t, "screenshot", {session_id = id})
	agent_test_set_holder(id, contracts.BROWSER_HOLDER_NONE, "")

	// Navigation and history wait for the page.
	page_data: struct {url, title: string, loading: bool}
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "navigate", {session_id = id, url = "about:blank"}), &page_data) == nil)
	testing.expect(t, page_data.url == "about:blank" && !page_data.loading, page_data.url)
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "back", {session_id = id}), &page_data) == nil)
	testing.expect(t, strings.has_suffix(page_data.url, "/agent.html") && page_data.title == "Agent page", page_data.url)
	testing.expect(t, json.unmarshal_string(agent_test_ok(t, "forward", {session_id = id}), &page_data) == nil)
	testing.expect_value(t, page_data.url, "about:blank")
	_, code, _ := browser_agent_run("forward", {session_id = id}, AGENT_TEST_CALLER)
	testing.expect_value(t, code, "no_history")
	agent_test_ok(t, "reload", {session_id = id})

	// An agent opens its own tab, sees it as its own and closes it.
	sync.mutex_lock(&browser_mu)
	connected := browser_hub_connected
	browser_hub_connected = true
	sync.mutex_unlock(&browser_mu)
	opened_data, open_code, open_message := browser_agent_run("open", {url = "about:blank"}, {owner = "owner_1", instance = "inst_a", run_count = 1, ui_origin = "https://ui.example"}, agent_test_start)
	sync.mutex_lock(&browser_mu)
	browser_hub_connected = connected
	sync.mutex_unlock(&browser_mu)
	opened: struct {session_id, link: string}
	if testing.expectf(t, open_code == "" && json.unmarshal_string(opened_data, &opened) == nil, "open: %s %s", open_code, open_message) {
		testing.expect_value(t, opened.link, strings.concatenate({"https://ui.example/#/streams/", opened.session_id}))
		tabs = agent_test_ok(t, "tabs", {})
		testing.expect(t, strings.contains(tabs, opened.session_id) && strings.contains(tabs, `"opened_by":"you"`), tabs)
		testing.expect(t, strings.contains(agent_test_ok(t, "close", {session_id = opened.session_id}), `"closed":true`))
		sync.mutex_lock(&browser_mu)
		closed := browser_find_locked(opened.session_id)
		testing.expect(t, closed != nil && closed.ended && closed.end_reason == "closed", "the agent's session ended")
		sync.mutex_unlock(&browser_mu)
	}
}

@(private = "file")
agent_test_open_fds :: proc() -> int {
	dir, err := os.open("/proc/self/fd")
	if err != nil do return -1
	defer os.close(dir)
	entries, read_err := os.read_dir(dir, -1, context.temp_allocator)
	if read_err != nil do return -1
	return len(entries)
}

@(private = "file")
Agent_Test_Shot :: struct {full_page: bool, code: string, done: bool}

@(private = "file")
agent_test_shoot :: proc(shot: ^Agent_Test_Shot) {
	_, code, _ := browser_agent_run("screenshot", {session_id = AGENT_TEST_SESSION, full_page = shot.full_page}, AGENT_TEST_CALLER)
	shot.code = code
	sync.atomic_store(&shot.done, true)
	free_all(context.temp_allocator)
}

@(private = "file")
agent_test_screenshots_keep_screencast :: proc(t: ^testing.T, s: ^Browser_Session) {
	sync.mutex_lock(&browser_mu)
	browser_pacer_attach(&s.pacer, 0, 0) // A viewer at the default 1280x800.
	sync.mutex_unlock(&browser_mu)
	defer {
		sync.mutex_lock(&browser_mu)
		browser_pacer_detach(&s.pacer)
		sync.mutex_unlock(&browser_mu)
	}
	_, motion_w, _ := browser_motion_params(contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT)
	settled := browser_frames_test_watch(s, 2 * time.Second)
	if !testing.expectf(t, len(settled) > 0 && settled[len(settled) - 1].width > motion_w, "the page settles on a still before the screenshots: %v", settled) do return
	still := settled[len(settled) - 1]
	for full_page in ([?]bool{false, true}) {
		shot := Agent_Test_Shot{full_page = full_page}
		// The capture runs while the viewer keeps watching.
		worker := thread.create_and_start_with_poly_data(&shot, agent_test_shoot)
		frames := browser_frames_test_watch(s, 3 * time.Second)
		thread.join(worker)
		thread.destroy(worker)
		testing.expectf(t, shot.code == "", "screenshot (full_page=%v): %s", full_page, shot.code)
		for f in frames {
			testing.expectf(t, f.width > 0 && f.width <= contracts.BROWSER_DEFAULT_WIDTH && f.height <= contracts.BROWSER_DEFAULT_HEIGHT &&
				abs(f64(f.width) / f64(f.height) - f64(still.width) / f64(still.height)) < 0.02,
				"full_page=%v: frame %d is %dx%d, the tab is %dx%d", full_page, f.seq, f.width, f.height, still.width, still.height)
		}
		testing.expectf(t, len(frames) <= 4, "full_page=%v: the page settles after the screenshot, got %d frames: %v", full_page, len(frames), frames)
		if len(frames) > 0 {
			last := frames[len(frames) - 1]
			testing.expectf(t, last.width == still.width && last.height == still.height, "full_page=%v: ends on a still like before (%dx%d): %v", full_page, still.width, still.height, frames)
		}
		log.infof("screencast during screenshot (full_page=%v): %v", full_page, frames)
	}
}

// Recording a real tab: start, capture with no viewer and with one, stop,
// and check the MP4 with ffprobe (codec, size, duration). Also the time
// limit and the frames directory going away. Needs HEIMDALL_TEST_CHROMIUM and
// ffmpeg and ffprobe on PATH.
@(test)
test_browser_record_real_chromium :: proc(t: ^testing.T) {
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	ffmpeg := bridge_runtime_find_on_path("ffmpeg")
	ffprobe := bridge_runtime_find_on_path("ffprobe")
	defer { delete(ffmpeg); delete(ffprobe) }
	if !testing.expect(t, ffmpeg != "" && ffprobe != "", "ffmpeg and ffprobe on PATH") do return
	sync.mutex_lock(&browser_test_registry_mu) // One real browser at a time.
	defer sync.mutex_unlock(&browser_test_registry_mu)
	context.allocator = context.temp_allocator
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	port := stream_profile_port(profile, 0)
	agent_test_profile, agent_test_port, agent_test_binary = profile, port, binary
	defer {
		agent_test_reset()
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
			httpc.websocket_close(&conn)
			start := time.tick_now()
			for time.tick_since(start) < 5 * time.Second {
				if _, again := stream_cdp_verified(port, profile); again == .Absent do break
				time.sleep(50 * time.Millisecond)
			}
		}
		for _ in 0 ..< 20 {
			if os.remove_all(root) == nil && !os.exists(root) do break
			time.sleep(100 * time.Millisecond)
		}
		agent_test_profile, agent_test_port, agent_test_binary = "", 0, ""
	}
	// A page that keeps moving, so the screencast keeps sending frames.
	page := fmt.tprintf("%s/moving.html", root)
	html := `<!doctype html><title>Moving</title><div id="b" style="width:200px;height:200px;background:#c33"></div>` +
		`<script>let i=0;setInterval(()=>{document.getElementById('b').style.marginLeft=(i++%60*10)+'px'},40)</script>`
	testing.expect(t, os.write_entire_file(page, transmute([]byte)string(html)) == nil)
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(AGENT_TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
	s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	browser_control_init(&s.control)
	append(&s.commands, Browser_Command{strings.clone("open", runtime.heap_allocator()), "open", strings.clone(fmt.tprintf("file://%s", page), runtime.heap_allocator())})
	sync.mutex_lock(&browser_mu)
	browser_sessions[0] = s
	s.worker = agent_test_start(s)
	sync.mutex_unlock(&browser_mu)
	if !testing.expect_value(t, browser_agent_wait_opened(AGENT_TEST_SESSION, 30 * time.Second), "") do return
	id := AGENT_TEST_SESSION
	frames_dir := fmt.tprintf("%s/recordings/%s", root, id)

	// With no viewer attached the session has no screencast; recording starts one.
	started := agent_test_ok(t, "record_start", {session_id = id})
	testing.expect(t, strings.contains(started, `"max_seconds":120`), started)
	testing.expect_value(t, agent_test_code("record_start", {session_id = id}), "busy")
	time.sleep(1500 * time.Millisecond)
	sync.mutex_lock(&browser_mu)
	captured := len(s.recording.offsets) if s.recording != nil else 0
	attached := s.pacer.attached
	sync.mutex_unlock(&browser_mu)
	testing.expectf(t, captured >= 5 && !attached, "frames captured with no viewer: %d", captured)
	testing.expect(t, os.is_dir(frames_dir), "frames on disk while recording")

	// A viewer joins mid-recording and keeps getting paced frames of the tab.
	sync.mutex_lock(&browser_mu)
	browser_pacer_attach(&s.pacer, 0, 0)
	sync.mutex_unlock(&browser_mu)
	watched := browser_frames_test_watch(s, 1500 * time.Millisecond)
	testing.expectf(t, len(watched) >= 5, "the viewer gets frames while recording: %d", len(watched))
	for f in watched do testing.expectf(t, f.width > 0 && f.width <= contracts.BROWSER_DEFAULT_WIDTH && f.height <= contracts.BROWSER_DEFAULT_HEIGHT, "frame %dx%d", f.width, f.height)

	data, code, message := browser_agent_run("record_stop", {session_id = id}, AGENT_TEST_CALLER)
	if !testing.expectf(t, code == "", "record_stop: %s %s", code, message) do return
	video: struct {data, stopped_early, title: string, bytes, frames, width, height: int, duration_ms: i64}
	testing.expect(t, json.unmarshal_string(data, &video) == nil)
	testing.expectf(t, video.duration_ms >= 2900 && video.duration_ms <= 4500 && video.stopped_early == "" && video.title == "Moving",
		"about 3 s recorded: %d ms, stopped early %q, title %q", video.duration_ms, video.stopped_early, video.title)
	testing.expectf(t, video.width == 1280 && video.height == 800 && video.frames >= 10, "%dx%d, %d frames", video.width, video.height, video.frames)
	testing.expect(t, !os.exists(frames_dir), "stop removes the frames")
	mp4_path := fmt.tprintf("%s/recording.mp4", root)
	mp4, decode_err := base64.decode(video.data)
	testing.expect(t, decode_err == nil && len(mp4) == video.bytes && os.write_entire_file(mp4_path, mp4) == nil)
	probe := agent_test_probe(t, ffprobe, mp4_path)
	testing.expectf(t, probe.codec == "h264" && probe.width == 1280 && probe.height == 800 && probe.frames >= 10, "ffprobe: %v", probe)
	testing.expectf(t, abs(probe.duration - f64(video.duration_ms) / 1000) < 0.1, "MP4 lasts %.3f s, recorded %d ms", probe.duration, video.duration_ms)
	log.infof("recording: %d ms, %d frames, %d bytes; ffprobe %v", video.duration_ms, video.frames, video.bytes, probe)

	// The viewer keeps getting frames after the recording stopped.
	after := browser_frames_test_watch(s, 1 * time.Second)
	testing.expectf(t, len(after) >= 3, "frames for the viewer after stop: %d", len(after))
	sync.mutex_lock(&browser_mu)
	browser_pacer_detach(&s.pacer)
	sync.mutex_unlock(&browser_mu)

	// The time limit stops the capture; the video lasts exactly that long.
	agent_test_ok(t, "record_start", {session_id = id, max_seconds = 1})
	time.sleep(2 * time.Second)
	data, code, message = browser_agent_run("record_stop", {session_id = id}, AGENT_TEST_CALLER)
	if testing.expectf(t, code == "", "record_stop: %s %s", code, message) {
		testing.expect(t, json.unmarshal_string(data, &video) == nil)
		testing.expectf(t, video.duration_ms == 1000 && video.stopped_early == BROWSER_RECORD_STOPPED_TIME, "%d ms, %q", video.duration_ms, video.stopped_early)
		mp4, decode_err = base64.decode(video.data)
		testing.expect(t, decode_err == nil && os.write_entire_file(mp4_path, mp4) == nil)
		probe = agent_test_probe(t, ffprobe, mp4_path)
		testing.expectf(t, probe.codec == "h264" && abs(probe.duration - 1) < 0.1, "1 s video: %v", probe)
	}

	// A recording nobody stops goes away with its session.
	agent_test_ok(t, "record_start", {session_id = id})
	time.sleep(300 * time.Millisecond)
	testing.expect(t, os.is_dir(frames_dir))
	agent_test_reset()
	testing.expect(t, !os.exists(frames_dir), "the session's end removes the frames")
}

@(private = "file")
Agent_Test_Probe :: struct {codec: string, width, height, frames: int, duration: f64}

@(private = "file")
agent_test_probe :: proc(t: ^testing.T, ffprobe, path: string) -> (probe: Agent_Test_Probe) {
	state, stdout, stderr, err := os.process_exec({command = {ffprobe, "-v", "error", "-select_streams", "v:0", "-count_packets",
		"-show_entries", "stream=codec_name,width,height,nb_read_packets:format=duration", "-of", "json", path}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && state.success, "ffprobe: %v %s", err, string(stderr)) do return
	parsed: struct {streams: []struct {codec_name, nb_read_packets: string, width, height: int}, format: struct {duration: string}}
	if !testing.expect(t, json.unmarshal(stdout, &parsed) == nil && len(parsed.streams) == 1, string(stdout)) do return
	probe.codec, probe.width, probe.height = parsed.streams[0].codec_name, parsed.streams[0].width, parsed.streams[0].height
	probe.frames, _ = strconv.parse_int(parsed.streams[0].nb_read_packets)
	probe.duration, _ = strconv.parse_f64(parsed.format.duration)
	return
}
