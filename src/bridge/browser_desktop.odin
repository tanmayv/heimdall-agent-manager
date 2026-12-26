package main

import "base:runtime"

import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import bridgesvc "odin_test:lib/bridgesvc"
import cfg_lib "odin_test:lib/config"

// Desktop-backed browser sessions (docs/shared-browser.md, "Desktop-backed
// sessions").
//
// The Heimdall desktop app shows a session's page in its own webview and
// serves that webview's debugger on a loopback relay
// (src/ui/electron/browserRelay.cts): http://127.0.0.1:<port>/<token>/. The
// app registers the relay with the bridge on the same machine over the
// bridge's local endpoint, then binds each desktop session to the relay
// target of its webview. The session worker drives the page through the relay
// (tab state, navigation, history), the CDP proxy serves the relay to agents
// under /desktop/ with the same control checks and cursor events as stream
// sessions, and native input the app reports counts as a person's take.
//
// Auth: the desktop.* methods need their own control token, minted when the
// local endpoint starts and written with the endpoint descriptor to
// <state_dir>/desktop-browser.json (0600). The relay must be on 127.0.0.1 and
// answer its /json/version under the token before it is accepted. As with the
// supervisor token, the boundary is the OS user.
//
// A relay that stops answering ends its sessions with source_error: the
// session worker's connection to it fails, and the worker then re-checks the
// relay and drops the registration (ending the relay's other sessions too).
// Registering a different relay (the app restarted) ends the old relay's
// sessions the same way.

DESKTOP_CONTROL_FILE :: "desktop-browser.json"
DESKTOP_CONTROL_TOKEN_BYTES :: 32
// A desktop session the app never binds to a webview ends after this long.
BROWSER_DESKTOP_BIND_TIMEOUT :: 30 * time.Second
// The holder ID of a person's native input when the app names no viewer.
BROWSER_DESKTOP_VIEWER :: "desktop"
BROWSER_DESKTOP_PROBE_TIMEOUT_MS :: 1500

// The registered relay, under browser_mu. port 0: none.
Browser_Desktop_Relay :: struct {
	port: u16,
	token: string, // Heap.
	generation: u64, // Bumped on every register and unregister.
}

browser_desktop_relay: Browser_Desktop_Relay
// Minted once before the local endpoint's listeners start; read-only afterwards.
bridge_desktop_control_token: string

// ---- Relay URL and probe -------------------------------------------------

browser_desktop_token_valid :: proc(token: string) -> bool {
	if len(token) < 16 || len(token) > 128 do return false
	for c in transmute([]byte)token {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') do return false
	}
	return true
}

// Parses http://127.0.0.1:<port>/<token>/ (the trailing slash is optional).
// Only the IPv4 loopback address the relay binds is accepted.
browser_desktop_parse_relay :: proc(url: string) -> (port: u16, token: string, ok: bool) {
	PREFIX :: "http://127.0.0.1:"
	if !strings.has_prefix(url, PREFIX) do return
	rest := url[len(PREFIX):]
	slash := strings.index_byte(rest, '/')
	if slash <= 0 || slash > 5 do return
	digits := rest[:slash]
	for c in transmute([]byte)digits do if c < '0' || c > '9' do return
	n, parsed := strconv.parse_int(digits, 10)
	if !parsed || n < 1 || n > 65535 do return
	token = strings.trim_suffix(rest[slash + 1:], "/")
	if !browser_desktop_token_valid(token) do return 0, "", false
	return u16(n), token, true
}

// Asks the relay for its browser endpoint. Returns the browser target ID
// (temp-allocated) of ws://127.0.0.1:<port>/<token>/devtools/browser/<id>.
Browser_Desktop_Probe :: proc(port: u16, token: string) -> (browser_id: string, ok: bool)

browser_desktop_probe :: proc(port: u16, token: string) -> (browser_id: string, ok: bool) {
	url, url_err := httpc.url_from_parts("http", "127.0.0.1", int(port))
	if url_err != .None do return "", false
	resp, err := httpc.send({method = .GET, url = url, path = {token, "json", "version"},
		timeout_ms = BROWSER_DESKTOP_PROBE_TIMEOUT_MS, max_response_bytes = 16 * 1024})
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return "", false
	info: struct {webSocketDebuggerUrl: string}
	if json.unmarshal(resp.body, &info, allocator = context.temp_allocator) != nil do return "", false
	prefix := fmt.tprintf("ws://127.0.0.1:%d/%s/devtools/browser/", port, token)
	if !strings.has_prefix(info.webSocketDebuggerUrl, prefix) do return "", false
	id := info.webSocketDebuggerUrl[len(prefix):]
	if !stream_cdp_target_valid(id) do return "", false
	return id, true
}

// ---- Registration --------------------------------------------------------

// Ends every live desktop session of a relay generation (0: all of them),
// without closing pages: the webviews belong to the desktop app.
browser_desktop_end_locked :: proc(generation: u64, reason: string) {
	for s in browser_sessions {
		if s == nil || !s.desktop || s.ended || s.end_reason != "" do continue
		if generation != 0 && s.desktop_generation != generation do continue
		browser_share_end_locked(s, reason)
	}
}

@(private = "file")
browser_desktop_clear_locked :: proc() {
	browser_desktop_end_locked(browser_desktop_relay.generation, "source_error")
	delete(browser_desktop_relay.token, runtime.heap_allocator())
	browser_desktop_relay.port, browser_desktop_relay.token = 0, ""
	browser_desktop_relay.generation += 1
}

// Registers the desktop app's relay. Re-registering the same relay keeps its
// sessions (the app may repeat it); a different relay replaces the old one and
// ends its sessions. code is "" on success, else invalid or unavailable.
browser_desktop_register :: proc(relay_url: string, probe: Browser_Desktop_Probe = browser_desktop_probe) -> (generation: u64, code: string) {
	port, token, ok := browser_desktop_parse_relay(relay_url)
	if !ok do return 0, "invalid"
	if _, answered := probe(port, token); !answered do return 0, "unavailable"
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	r := &browser_desktop_relay
	if r.port == port && r.token == token do return r.generation, ""
	if r.port != 0 do browser_desktop_clear_locked()
	r.port, r.token = port, strings.clone(token, runtime.heap_allocator())
	r.generation += 1
	fmt.eprintfln("bridge browser: desktop relay registered on 127.0.0.1:%d", port)
	return r.generation, ""
}

// The desktop app is going away: end its sessions and forget the relay.
browser_desktop_unregister :: proc() {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	if browser_desktop_relay.port == 0 do return
	browser_desktop_clear_locked()
	fmt.eprintln("bridge browser: desktop relay unregistered")
}

// A desktop session's connection to the relay failed. If the relay of that
// generation no longer answers, drop it, ending its other sessions too.
browser_desktop_relay_check :: proc(generation: u64, probe: Browser_Desktop_Probe = browser_desktop_probe) {
	sync.mutex_lock(&browser_mu)
	port, token := browser_desktop_relay.port, strings.clone(browser_desktop_relay.token, context.temp_allocator)
	current := browser_desktop_relay.generation == generation && port != 0
	sync.mutex_unlock(&browser_mu)
	if !current do return
	if _, ok := probe(port, token); ok do return
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	if browser_desktop_relay.generation == generation && browser_desktop_relay.port != 0 {
		browser_desktop_clear_locked()
		fmt.eprintln("bridge browser: desktop relay stopped answering; its sessions ended")
	}
}

// The relay a desktop session of this generation uses, with its token
// temp-allocated. ok is false once the relay changed or went away.
browser_desktop_relay_of :: proc(generation: u64) -> (port: u16, token: string, ok: bool) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	r := browser_desktop_relay
	if r.port == 0 || r.generation != generation do return 0, "", false
	return r.port, strings.clone(r.token, context.temp_allocator), true
}

// The registered relay, with its token temp-allocated.
browser_desktop_relay_current :: proc() -> (port: u16, token: string, ok: bool) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	r := browser_desktop_relay
	if r.port == 0 do return 0, "", false
	return r.port, strings.clone(r.token, context.temp_allocator), true
}

// Binds a desktop session to the relay target of its webview. Repeating the
// same bind is fine; another target, or a target another session uses, is not.
browser_desktop_bind :: proc(session_id, target_id: string) -> (code: string) {
	if !contracts.browser_session_id_valid(session_id) || !stream_cdp_target_valid(target_id) do return "invalid"
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil || !s.desktop || s.ended || s.end_reason != "" do return "not_found"
	if s.target != "" do return "" if s.target == target_id else "duplicate"
	for other in browser_sessions {
		if other != nil && other != s && other.desktop && !other.ended && other.target == target_id do return "duplicate"
	}
	s.target = strings.clone(target_id, runtime.heap_allocator())
	return ""
}

// Native input in a desktop session's webview: a person's take, exactly as a
// viewer's take through the Hub (it preempts the agent and bumps the control
// generation, so agent input checked after it is refused). viewer is the Hub
// viewer ID the app's renderer holds for the session, or "" for
// BROWSER_DESKTOP_VIEWER.
browser_desktop_input :: proc(session_id, viewer: string) -> (code: string) {
	if !contracts.browser_session_id_valid(session_id) do return "invalid"
	holder_id := viewer if viewer != "" else BROWSER_DESKTOP_VIEWER
	if !contracts.multi_question_valid_id(holder_id) do return "invalid"
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil || !s.desktop || !s.opened || s.ended do return "not_found"
	holder := contracts.Browser_Holder{contracts.BROWSER_HOLDER_VIEWER, holder_id}
	next, _ := contracts.browser_control_apply(s.control.holder, {session_id, holder, contracts.BROWSER_CONTROL_TAKE})
	if browser_control_set_locked(s, next) do s.control.dirty = true
	return ""
}

// ---- CDP route of a session (agent.browser.*) ----------------------------

// Where a session's page is driven over CDP. Stream sessions live in the
// shared browser (browser_proxy_shared_upstream starts it). Desktop sessions
// live behind the desktop relay: ws://127.0.0.1:<port><prefix>/devtools/...,
// with prefix "/<token>". target is the page's target ID ("" until a desktop
// session is bound). Strings use allocator. The agent browser commands
// resolve sessions through this, so they work on both backings.
Browser_Session_CDP :: struct {
	desktop: bool,
	port: u16, // Desktop relay port; 0 for the shared browser.
	prefix, target: string,
}

browser_session_cdp :: proc(session_id: string, allocator := context.temp_allocator) -> (route: Browser_Session_CDP, ok: bool) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil || !s.opened || s.ended do return {}, false
	route.desktop, route.target = s.desktop, strings.clone(s.target, allocator)
	if !s.desktop do return route, true
	r := browser_desktop_relay
	if r.port == 0 || r.generation != s.desktop_generation do return {}, false
	route.port, route.prefix = r.port, strings.concatenate({"/", r.token}, allocator)
	return route, true
}

// ---- Local endpoint: desktop.* -------------------------------------------

bridge_desktop_control_mint :: proc() {
	if bridge_desktop_control_token != "" do return
	raw: [DESKTOP_CONTROL_TOKEN_BYTES]byte
	crypto.rand_bytes(raw[:])
	bridge_desktop_control_token = string(hex.encode(raw[:], runtime.heap_allocator()))
}

// The bridge's state directory (where `ham-bridge status --json` reports
// state_dir): the directory of its config file. "" when unknown.
bridge_desktop_control_dir :: proc(allocator := context.temp_allocator) -> string {
	cfg_path := cfg_lib.expand_home(cfg_lib.config_path_from_args(os.args))
	if cfg_path == "" do return ""
	dir := bridgesvc.pdir(cfg_path)
	if dir == "" || !os.is_dir(dir) do return ""
	return strings.clone(dir, allocator)
}

// Writes {v, endpoint, token, pid, bridge_id} to <dir>/desktop-browser.json,
// owner-only, so the desktop app of the same OS user can reach the desktop.*
// methods.
bridge_desktop_control_publish :: proc(dir, endpoint: string) -> bool {
	bridge_desktop_control_mint()
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"v":1,"endpoint":"`)
	bridge_local_write_json_string(&b, endpoint)
	strings.write_string(&b, `","token":"`)
	strings.write_string(&b, bridge_desktop_control_token)
	fmt.sbprintf(&b, `","pid":%d,"bridge_id":"`, os.get_pid())
	bridge_local_write_json_string(&b, strings.trim_space(bridge_config.daemon_id))
	strings.write_string(&b, "\"}\n")
	return bridge_supervisor_write_private(bridge_desktop_control_path(dir), transmute([]byte)strings.to_string(b))
}

// Removes a desktop-browser.json left by an earlier run, so the app does not
// dial a stale or unusable endpoint. A missing file is fine.
bridge_desktop_control_unpublish :: proc(dir: string) {
	path := bridge_desktop_control_path(dir)
	if os.exists(path) do _ = os.remove(path)
}

bridge_desktop_control_path :: proc(dir: string) -> string {
	return strings.concatenate({strings.trim_right(dir, "/\\"), "/", DESKTOP_CONTROL_FILE}, context.temp_allocator)
}

bridge_desktop_token_ok :: proc(token: string) -> bool {
	want := bridge_desktop_control_token
	if want == "" || len(token) != len(want) do return false
	return crypto.compare_constant_time(transmute([]byte)token, transmute([]byte)want) == 1
}

Bridge_Desktop_Params :: struct {
	relay, session_id, target_id, viewer: string,
}

// Answers one desktop.* JSONL request (heap-allocated, like every local
// endpoint response):
//
//   desktop.browser.register   {relay}               register the app's relay
//   desktop.browser.unregister {}                    the app is closing
//   desktop.browser.bind       {session_id, target_id} the webview of a session
//   desktop.browser.input      {session_id, viewer?} native input: a person's take
bridge_desktop_control_handle :: proc(request_id, method, token, params: string, probe: Browser_Desktop_Probe = browser_desktop_probe) -> string {
	if !bridge_desktop_token_ok(token) {
		return bridge_local_response_error(request_id, "unauthenticated", "desktop control token is invalid")
	}
	p: Bridge_Desktop_Params
	if json.unmarshal_string(params, &p, allocator = context.temp_allocator) != nil {
		return bridge_local_response_error(request_id, "invalid", "params must be an object")
	}
	code: string
	switch method {
	case "desktop.browser.register":
		generation: u64
		generation, code = browser_desktop_register(p.relay, probe)
		if code == "" do return bridge_local_response_data(request_id, fmt.tprintf(`{{"registered":true,"generation":%d}}`, generation))
	case "desktop.browser.unregister":
		browser_desktop_unregister()
		return bridge_local_response_data(request_id, `{"registered":false}`)
	case "desktop.browser.bind":
		code = browser_desktop_bind(p.session_id, p.target_id)
		if code == "" do return bridge_local_response_data(request_id, `{"bound":true}`)
	case "desktop.browser.input":
		code = browser_desktop_input(p.session_id, p.viewer)
		if code == "" do return bridge_local_response_data(request_id, `{"taken":true}`)
	case:
		return bridge_local_response_error(request_id, "forbidden", "unknown desktop method")
	}
	message := "request refused"
	switch code {
	case "invalid": message = "invalid parameters"
	case "unavailable": message = "the desktop relay did not answer on 127.0.0.1"
	case "not_found": message = "no live desktop-backed session with that id"
	case "duplicate": message = "the session or webview is already bound"
	}
	return bridge_local_response_error(request_id, code, message)
}
