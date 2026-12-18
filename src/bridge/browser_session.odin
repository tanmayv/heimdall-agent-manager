package main

import "base:runtime"

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import cfg_lib "odin_test:lib/config"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

// Shared browser sessions: the bridge owns one tab per session in the shared
// headless Chromium on the bridge profile, driven over CDP. The Hub sends
// browser_* commands (contracts/browser_session.odin); the bridge replies with
// command results, session announcements, tab state and session end. Control
// and viewer input live in browser_control.odin, the agent CDP proxy in
// browser_cdp_proxy.odin. An agent's own tab shared with `ham-ctl stream share`
// (stream.odin) becomes an adopted session here. A desktop-backed session's
// page is a webview of the Heimdall desktop app, reached through the app's
// relay (browser_desktop.odin).

// ---- Browser binary and launch ------------------------------------------

BROWSER_PATH_NAMES :: [?]string{"chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "chrome"}

Browser_Binary_Lookup :: proc(name: string) -> string // Owned result; "" when absent.

browser_file_exists :: proc(path: string) -> bool {
	info, err := os.stat(path, context.temp_allocator)
	return err == nil && info.type == .Regular
}

// Where Chromium may live on this machine besides PATH: the OS the bridge runs
// on and the directories the per-OS install and Playwright paths hang off.
// Tests build one for another OS so every layout is checked on Linux.
Browser_Platform :: struct {
	os:                runtime.Odin_OS_Type,
	home:              string, // $HOME (or %USERPROFILE% on Windows)
	program_files:     string, // %ProgramFiles%
	program_files_x86: string, // %ProgramFiles(x86)%
	local_app_data:    string, // %LOCALAPPDATA%
}

browser_platform_current :: proc(allocator := context.allocator) -> Browser_Platform {
	p := Browser_Platform{os = ODIN_OS, home = cfg_lib.home_dir(allocator)}
	when ODIN_OS == .Windows {
		p.program_files = os.get_env_alloc("ProgramFiles", allocator)
		p.program_files_x86 = os.get_env_alloc("ProgramFiles(x86)", allocator)
		p.local_app_data = os.get_env_alloc("LOCALAPPDATA", allocator)
	}
	return p
}

// Standard install locations of Chrome, Chromium, Edge and Brave, in order.
// Linux has none: its browsers are on PATH. A base directory that is not
// known (an unset environment variable) drops its candidates.
browser_standard_candidates :: proc(p: Browser_Platform, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	add :: proc(out: ^[dynamic]string, base: string, rest: ..string) {
		if base == "" do return
		parts := make([dynamic]string, context.temp_allocator)
		append(&parts, base)
		append(&parts, ..rest)
		joined, err := filepath.join(parts[:], out.allocator)
		if err == nil do append(out, joined)
	}
	#partial switch p.os {
	case .Darwin:
		add(&out, "/Applications", "Google Chrome.app", "Contents", "MacOS", "Google Chrome")
		add(&out, p.home, "Applications", "Google Chrome.app", "Contents", "MacOS", "Google Chrome")
		add(&out, "/Applications", "Chromium.app", "Contents", "MacOS", "Chromium")
		add(&out, "/Applications", "Microsoft Edge.app", "Contents", "MacOS", "Microsoft Edge")
		add(&out, "/Applications", "Brave Browser.app", "Contents", "MacOS", "Brave Browser")
	case .Windows:
		add(&out, p.program_files, "Google", "Chrome", "Application", "chrome.exe")
		add(&out, p.program_files_x86, "Google", "Chrome", "Application", "chrome.exe")
		add(&out, p.local_app_data, "Google", "Chrome", "Application", "chrome.exe")
		add(&out, p.program_files_x86, "Microsoft", "Edge", "Application", "msedge.exe")
		add(&out, p.program_files, "Microsoft", "Edge", "Application", "msedge.exe")
	}
	return out[:]
}

// Playwright's browser cache for the platform: ~/.cache/ms-playwright (Linux),
// ~/Library/Caches/ms-playwright (macOS), %LOCALAPPDATA%\ms-playwright
// (Windows). "" when its base directory is unknown.
browser_playwright_cache :: proc(p: Browser_Platform, allocator := context.allocator) -> string {
	parts: []string
	#partial switch p.os {
	case .Linux:
		parts = {p.home, ".cache", "ms-playwright"}
	case .Darwin:
		parts = {p.home, "Library", "Caches", "ms-playwright"}
	case .Windows:
		parts = {p.local_app_data, "ms-playwright"}
	case:
		return ""
	}
	if parts[0] == "" do return ""
	joined, err := filepath.join(parts, allocator)
	if err != nil do return ""
	return joined
}

// The Chromium layout inside one Playwright chromium-<n> directory: the
// prefix of its platform directory and the executable inside it.
@(private = "file", rodata)
browser_playwright_linux := [?]string{"chrome"}
@(private = "file", rodata)
browser_playwright_mac := [?]string{
	"Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing",
	"Chromium.app/Contents/MacOS/Chromium",
}
@(private = "file", rodata)
browser_playwright_win := [?]string{"chrome.exe"}

@(private = "file")
browser_playwright_layout :: proc(target: runtime.Odin_OS_Type) -> (prefix: string, executables: []string) {
	#partial switch target {
	case .Linux:
		return "chrome-linux", browser_playwright_linux[:]
	case .Darwin:
		return "chrome-mac", browser_playwright_mac[:]
	case .Windows:
		return "chrome-win", browser_playwright_win[:]
	}
	return "", nil
}

// The newest <cache>/chromium-<n>/<platform dir>*/<executable>, by revision
// number, in the platform's layout (browser_playwright_layout). Other
// Playwright browsers (chromium_headless_shell-*, firefox-*) are skipped.
browser_playwright_chrome :: proc(cache: string, target: runtime.Odin_OS_Type = ODIN_OS, allocator := context.allocator) -> string {
	prefix, executables := browser_playwright_layout(target)
	if prefix == "" do return ""
	dir, err := os.open(cache)
	if err != nil do return ""
	infos, read_err := os.read_dir(dir, -1, context.temp_allocator)
	os.close(dir)
	if read_err != nil do return ""
	Candidate :: struct {revision: int, name: string}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	for info in infos {
		if info.type != .Directory || !strings.has_prefix(info.name, "chromium-") do continue
		digits := info.name[len("chromium-"):]
		revision, ok := strconv.parse_int(digits, 10)
		if !ok || len(digits) == 0 || revision < 0 do continue
		append(&candidates, Candidate{revision, info.name})
	}
	slice.sort_by(candidates[:], proc(a, b: Candidate) -> bool { return a.revision > b.revision })
	for candidate in candidates {
		root := filepath.join({cache, candidate.name}, context.temp_allocator) or_continue
		sub, open_err := os.open(root)
		if open_err != nil do continue
		entries, entries_err := os.read_dir(sub, -1, context.temp_allocator)
		os.close(sub)
		if entries_err != nil do continue
		names := make([dynamic]string, context.temp_allocator)
		for entry in entries {
			if entry.type == .Directory && strings.has_prefix(entry.name, prefix) do append(&names, entry.name)
		}
		slice.sort(names[:])
		for name in names do for executable in executables {
			chrome := filepath.join({root, name, executable}, context.temp_allocator) or_continue
			if browser_file_exists(chrome) do return strings.clone(chrome, allocator)
		}
	}
	return ""
}

// Resolution order: [bridge].browser_binary, then PATH, then the platform's
// standard install locations (browser_standard_candidates), then the newest
// Playwright Chromium (browser_playwright_cache). A configured binary that
// does not exist is an error rather than a reason to fall back to something
// else.
browser_binary_resolve :: proc(configured: string, platform: Browser_Platform, lookup: Browser_Binary_Lookup = bridge_runtime_find_on_path,
	allocator := context.allocator) -> (binary: string, problem: string) {
	if configured != "" {
		expanded := bridge_expand_home(configured)
		defer if raw_data(expanded) != raw_data(configured) do delete(expanded)
		if !browser_file_exists(expanded) do return "", "browser_binary is set but is not an existing file"
		return strings.clone(expanded, allocator), ""
	}
	for name in BROWSER_PATH_NAMES {
		found := lookup(name)
		if found != "" {
			defer delete(found)
			return strings.clone(found, allocator), ""
		}
	}
	for candidate in browser_standard_candidates(platform, context.temp_allocator) {
		if browser_file_exists(candidate) do return strings.clone(candidate, allocator), ""
	}
	if cache := browser_playwright_cache(platform, context.temp_allocator); cache != "" {
		if chrome := browser_playwright_chrome(cache, platform.os, allocator); chrome != "" do return chrome, ""
	}
	return "", "no Chromium found: set [bridge] browser_binary, put chromium or google-chrome on PATH, or install Chrome, Chromium or Edge in its standard location"
}

// The documented shared-browser launch (docs/browser-profile.md). No
// --enable-automation: it sets navigator.webdriver and shows the automation
// infobar, and sign-in pages such as Google's refuse such a browser. CDP
// control needs only the debugging port. Headed (headless = false) leaves out
// --headless=new, whose user agent says HeadlessChrome; tabs still get their
// 1280x800 content size from browser_worker_size_contents. Nothing overrides
// the user agent or client hints: the browser reports what it is.
browser_launch_args :: proc(binary, profile: string, port: u16, headless := true, allocator := context.temp_allocator) -> []string {
	args := make([dynamic]string, allocator)
	append(&args, binary)
	if headless do append(&args, "--headless=new")
	append(&args, "--no-first-run", "--no-default-browser-check",
		"--remote-debugging-address=127.0.0.1",
		fmt.aprintf("--remote-debugging-port=%d", port, allocator = allocator),
		strings.concatenate({"--user-data-dir=", profile}, allocator),
		"about:blank")
	return args[:]
}

// Unresponsive: a browser is there (its port times out, or its daemon entry
// lives) but does not answer in time; nothing is launched over it.
Browser_Ensure :: enum {Ready, Foreign, No_Binary, Launch_Failed, Unresponsive}

// How long the second identity probe waits when the first one timed out: a busy
// browser (a heavy page, a cold start) can take more than the usual 500 ms.
BROWSER_SLOW_PROBE_MS :: 3000

// Reap the launched process so it does not linger as a zombie. The browser
// stays running when the bridge stops; it is shared with agents.
@(private = "file")
browser_reap :: proc(data: rawptr) {
	process := (cast(^os.Process)data)^
	free(data, runtime.heap_allocator())
	_, _ = os.process_wait(process)
}

// The shared browser's own debugging port, derived from the profile like the
// agent port but distinct from it. Agents reach the browser only through the
// bridge CDP proxy on the agent port (HEIMDALL_BROWSER_CDP_PORT,
// browser_cdp_proxy.odin); this port is loopback-only and not advertised.
browser_private_port :: proc(profile: string, agent_port: u16) -> u16 {
	if profile == "" do return 0
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, strings.concatenate({profile, "\x00shared-browser"}, context.temp_allocator), digest[:])
	first := u32(digest[0]) << 24 | u32(digest[1]) << 16 | u32(digest[2]) << 8 | u32(digest[3])
	port := 20000 + first % 40000
	if u16(port) == agent_port do port = 20000 + (port - 20000 + 1) % 40000
	return u16(port)
}

// Attach to the shared browser on its private port after the identity check,
// or launch it there when nothing listens.
//
// Shared sessions never run in a browser that listens on the agent port
// (agent_port, HEIMDALL_BROWSER_CDP_PORT): agents would reach it directly,
// bypassing the CDP proxy's control checks. A browser of this profile found
// there (one an agent launched before the proxy existed) is closed over CDP,
// so the proxy can bind the port, and the browser is relaunched on the private
// port. A browser of this profile on any other port (DevToolsActivePort) is
// used where it is. Returns the port in use; the caller closes the connection.
//
// headless ([bridge].browser_headless) is the mode to run in. A running
// browser of this profile in that mode is reused as it is. One in the other
// mode (launched before the setting changed) is closed and relaunched in the
// configured mode, unless a shared session or an agent CDP connection is using
// it (browser_settle_mode): then it is reused, and the mode changes the next
// time the browser launches.
//
// The launch runs the browser under ham-pty-host (browser_launch,
// hosted_process_browser.odin). A browser whose port times out is Unknown, not
// absent: it is asked once more, more patiently, and otherwise the open fails
// without launching a second browser on the profile (REQ-HP-5). A browser some
// other bridge launched is used where it runs, whoever its parent is.
browser_ensure :: proc(profile: string, port: u16, configured_binary: string, agent_port: u16 = 0, headless := true) -> (httpc.WebSocket, Browser_Ensure, string, u16) {
	UNRESPONSIVE :: "the shared browser's debugging port does not answer in time; not launching another browser on its profile"
	conn, identity := stream_cdp_verified(port, profile)
	if identity == .Unknown do conn, identity = stream_cdp_verified(port, profile, BROWSER_SLOW_PROBE_MS)
	switch identity {
	case .Verified: if !browser_settle_mode(&conn, port, profile, headless) do return conn, .Ready, "", port
	case .Foreign: return {}, .Foreign, "the browser port belongs to another browser profile; check browser_cdp_port", 0
	case .Unknown: return {}, .Unresponsive, UNRESPONSIVE, 0
	case .Absent:
	}
	// While the proxy holds the agent port, nothing else can listen there (and
	// probing it would loop back into the proxy).
	if agent_port != 0 && agent_port != port && agent_port != browser_proxy_bound_port() {
		if !browser_close_on_agent_port(profile, agent_port) {
			return {}, .Launch_Failed, "a browser on the agent port could not be closed for the CDP proxy", 0
		}
	}
	if active := stream_cdp_profile_port(profile); active != 0 && active != port && active != agent_port && active != browser_proxy_bound_port() {
		existing, state := stream_cdp_verified(active, profile)
		if state == .Unknown do existing, state = stream_cdp_verified(active, profile, BROWSER_SLOW_PROBE_MS)
		#partial switch state {
		case .Verified: if !browser_settle_mode(&existing, active, profile, headless) do return existing, .Ready, "", active
		case .Unknown: return {}, .Unresponsive, UNRESPONSIVE, 0
		}
	}
	platform := browser_platform_current(context.temp_allocator)
	binary, problem := browser_binary_resolve(configured_binary, platform, allocator = context.temp_allocator)
	if binary == "" do return {}, .No_Binary, problem, 0
	if result, launch_problem := browser_launch_hook(binary, profile, port, headless); result != .Ready do return {}, result, launch_problem, 0
	sync.atomic_store(&browser_mode_reuse_logged, false)
	// Chromium may hand off to an already-running instance on the profile;
	// only the verified endpoint establishes ownership. A port that times out
	// is a browser still starting.
	start := time.tick_now()
	for time.tick_since(start) < 15 * time.Second {
		time.sleep(250 * time.Millisecond)
		conn, identity = stream_cdp_verified(port, profile)
		switch identity {
		case .Verified: return conn, .Ready, "", port
		case .Foreign: return {}, .Foreign, "the browser port belongs to another browser profile; check browser_cdp_port", 0
		case .Absent, .Unknown:
		}
	}
	return {}, .Launch_Failed, "the browser did not open its debugging port", 0
}

// The launch seam: tests count launches through it. Production never swaps it.
browser_launch_hook: proc(binary, profile: string, port: u16, headless: bool) -> (Browser_Ensure, string) = browser_launch_hosted

// Starts the shared browser: under ham-pty-host (hosted_process_browser.odin),
// or, when no daemon answers, as a direct child as before the hosted core; such
// a browser moves under the daemon the next time it launches. Ready means
// started, not yet answering.
browser_launch_hosted :: proc(binary, profile: string, port: u16, headless: bool) -> (Browser_Ensure, string) {
	args := browser_launch_args(binary, profile, port, headless)
	browser_hosted_remember(profile, port)
	code := "pty_host_unreachable"
	pid: i32
	if data_dir, ok := browser_hosted_data_dir(); ok {
		defer delete(data_dir)
		env := Hosted_Env{data_dir, hosted_daemon_provider()}
		pid, code = browser_hosted_launch(&env, browser_hosted_argv(args), profile)
	}
	switch code {
	case "":
		fmt.eprintfln("bridge browser: launched the shared browser under pty-host (%s, pid %d)", browser_mode_name(headless), pid)
		return .Ready, ""
	case "pty_host_unreachable":
		fmt.eprintln("bridge browser: no pty-host daemon answers; launching the shared browser directly")
	case "browser_running":
		return .Unresponsive, "the shared browser runs but its debugging port does not answer; not launching another browser on its profile"
	case:
		return .Launch_Failed, fmt.tprintf("could not launch the shared browser under pty-host (%s)", code)
	}
	null_path := "NUL" when ODIN_OS == .Windows else "/dev/null"
	null, null_err := os.open(null_path, os.O_WRONLY)
	if null_err != nil do return .Launch_Failed, "could not open the null device"
	defer os.close(null)
	process, start_err := os.process_start({command = args, stdout = null, stderr = null})
	if start_err != nil do return .Launch_Failed, "could not start the browser binary"
	fmt.eprintfln("bridge browser: launched the shared browser (%s)", browser_mode_name(headless))
	held := new(os.Process, runtime.heap_allocator())
	held^ = process
	if reaper := thread.create_and_start_with_data(held, browser_reap, self_cleanup = true); reaper == nil {
		free(held, runtime.heap_allocator())
	}
	return .Ready, ""
}

Browser_Mode :: enum {Unknown, Headless, Headed}

@(private = "file")
browser_mode_name :: proc(headless: bool) -> string { return "headless" if headless else "headed" }

// Headless Chromium (--headless=new, and the headless shell) names itself
// HeadlessChrome in its user agent; a headed browser never does. The shared
// browser withholds its command line (no --enable-automation), so the user
// agent is how the bridge tells the modes apart.
browser_mode_from_user_agent :: proc(user_agent: string) -> Browser_Mode {
	if user_agent == "" do return .Unknown
	return .Headless if strings.contains(user_agent, "HeadlessChrome/") else .Headed
}

// The mode of a verified browser, from Browser.getVersion on its connection.
browser_mode :: proc(conn: ^httpc.WebSocket) -> Browser_Mode {
	if !stream_cdp_send(conn, `{"id":3,"method":"Browser.getVersion"}`) do return .Unknown
	reply, ok := stream_cdp_wait(conn, 3)
	if !ok do return .Unknown
	return browser_mode_from_user_agent(reply.result.userAgent)
}

// Users of this profile's shared browser that closing it would cut off:
// shared sessions attached to it (cdp_port is set once the worker holds a
// verified connection, under browser_launch_mu) and agent CDP WebSockets
// relayed by the proxy. An agent's HTTP requests (/json/*) are one-shot and
// do not count; an idle Playwright connection does, since closing the browser
// would drop the agent's open pages.
//
// After a restart the tabs of the previous bridge's sessions count too, from
// the moment the ledger is loaded (browser_session_ledger.odin): the sessions
// being restored, before their worker attached, and the ledger entries not yet
// decided. Closing the browser then would lose the very tabs being taken back.
// Those are counted for every profile: a restored session does not know its
// endpoint before it attaches, and erring this way only keeps a browser open.
browser_shared_users :: proc(profile: string) -> (sessions, agent_links: int) {
	sync.mutex_lock(&browser_mu)
	for s in browser_sessions {
		if s == nil || s.desktop || s.ended do continue
		if s.cdp_port != 0 && s.cdp_profile == profile || s.restored && s.cdp_port == 0 do sessions += 1
	}
	sessions += browser_ledger_pending_count_locked()
	sync.mutex_unlock(&browser_mu)
	return sessions, browser_proxy_agent_links()
}

// Whether the in-use log line was printed since the last launch, so a busy
// proxy does not repeat it for every agent request.
@(private = "file")
browser_mode_reuse_logged: bool

// Keeps a verified browser whose mode matches headless (returns false, conn
// still open), or one that is in use, logging why. Otherwise closes it and
// returns true: the caller launches in the configured mode. Should the close
// not take, the browser is reused through a fresh connection in conn.
@(private = "file")
browser_settle_mode :: proc(conn: ^httpc.WebSocket, port: u16, profile: string, headless: bool) -> (relaunch: bool) {
	want := Browser_Mode.Headless if headless else .Headed
	mode := browser_mode(conn)
	if mode == .Unknown || mode == want do return false
	running, configured := browser_mode_name(mode == .Headless), browser_mode_name(headless)
	sessions, links := browser_shared_users(profile)
	if sessions > 0 || links > 0 {
		if !sync.atomic_exchange(&browser_mode_reuse_logged, true) {
			fmt.eprintfln("bridge browser: the shared browser runs %s but [bridge] browser_headless asks for %s; keeping it while it is in use (shared sessions: %d, agent CDP connections: %d); it relaunches %s once they end", running, configured, sessions, links, configured)
		}
		return false
	}
	fmt.eprintfln("bridge browser: the shared browser runs %s but [bridge] browser_headless asks for %s; closing it to relaunch it %s", running, configured, configured)
	if browser_close_verified(conn, port, profile) do return true
	again, state := stream_cdp_verified(port, profile)
	if state != .Verified do return true
	fmt.eprintfln("bridge browser: the %s shared browser did not close; reusing it", running)
	conn^ = again
	return false
}

// Closes this profile's browser listening on the agent port, if any, and
// waits for the port to be released. A foreign browser there is left alone
// (the proxy cannot bind and logs it; it never carries shared sessions).
// Returns false only when this profile's browser is there and stays.
browser_close_on_agent_port :: proc(profile: string, agent_port: u16) -> bool {
	conn, identity := stream_cdp_verified(agent_port, profile)
	if identity != .Verified do return true
	fmt.eprintfln("bridge browser: the shared browser listens on the agent port %d, which agents would reach without the CDP proxy; closing it to relaunch it behind the proxy", agent_port)
	return browser_close_verified(&conn, agent_port, profile)
}

// Closes a verified browser over CDP (Browser.close; conn is closed too) and
// waits until its port is released. Then it waits briefly for the profile's
// SingletonLock to go, so a launch right after starts a new browser instead of
// handing off to the exiting one. Returns false when the browser stays.
browser_close_verified :: proc(conn: ^httpc.WebSocket, port: u16, profile: string) -> bool {
	_ = stream_cdp_command(conn, 1, "", "Browser.close", struct {}{})
	httpc.websocket_close(conn)
	conn^ = {}
	start := time.tick_now()
	for {
		if time.tick_since(start) >= 10 * time.Second do return false
		time.sleep(100 * time.Millisecond)
		again, state := stream_cdp_verified(port, profile)
		if state != .Verified do break
		httpc.websocket_close(&again)
	}
	when ODIN_OS != .Windows {
		lock, lock_err := filepath.join({profile, "SingletonLock"}, context.temp_allocator)
		released := time.tick_now()
		for lock_err == nil && time.tick_since(released) < 5 * time.Second {
			if _, err := os.lstat(lock, context.temp_allocator); err != nil do break
			time.sleep(50 * time.Millisecond)
		}
	}
	return true
}

// ---- Tab state from CDP --------------------------------------------------

Browser_History_Entry :: struct {id: int, url, title: string}

Browser_CDP_Message :: struct {
	id: int,
	method, sessionId: string,
	result: struct {
		targetId, sessionId, errorText: string,
		currentIndex, windowId: int,
		entries: []Browser_History_Entry,
		cssLayoutViewport: struct {clientWidth, clientHeight: f64},
	},
	params: json.Object,
	error: struct {code: int, message: string},
}

// Tab state as the bridge tracks it. Strings are heap-owned.
Browser_Tab_Live :: struct {
	url, title: string,
	loading: bool,
	history_index: int,
	history_ids: [dynamic]int,
}

browser_tab_live_destroy :: proc(tab: ^Browser_Tab_Live) {
	delete(tab.url, runtime.heap_allocator())
	delete(tab.title, runtime.heap_allocator())
	delete(tab.history_ids)
	tab^ = {}
}

@(private = "file")
browser_set_string :: proc(dst: ^string, value: string) -> bool {
	if dst^ == value do return false
	delete(dst^, runtime.heap_allocator())
	dst^ = strings.clone(value, runtime.heap_allocator())
	return true
}

// Reported URLs are printable ASCII and bounded. Anything else (a huge data:
// URL, raw non-ASCII) is reduced to its scheme so no page content leaks.
browser_report_url :: proc(url: string) -> string {
	if contracts.browser_reported_url_valid(url) do return url
	colon := strings.index_byte(url, ':')
	if colon > 0 && colon < 32 && contracts.browser_reported_url_valid(url[:colon + 1]) do return url[:colon + 1]
	return ""
}

// Titles are trimmed, cut at the first control character and capped at the
// contract limit on a character boundary.
browser_report_title :: proc(raw: string) -> string {
	if !utf8.valid_string(raw) do return ""
	title := strings.trim_space(raw)
	end := 0
	for ch, offset in title {
		if ch < 0x20 || ch >= 0x7f && ch <= 0x9f do break
		size := utf8.rune_size(ch)
		if offset + size > contracts.BROWSER_MAX_TITLE_BYTES do break
		end = offset + size
	}
	return strings.trim_space(title[:end])
}

browser_tab_can_go_back :: proc(tab: Browser_Tab_Live) -> bool {
	return tab.history_index > 0 && tab.history_index < len(tab.history_ids)
}

browser_tab_can_go_forward :: proc(tab: Browser_Tab_Live) -> bool {
	return tab.history_index >= 0 && tab.history_index + 1 < len(tab.history_ids)
}

// Applies a Page.getNavigationHistory result. Returns whether state changed.
// The current entry also carries the page title: Chromium reports
// Target.targetInfoChanged on navigation, before <title> is parsed, and not
// when the title changes later.
browser_tab_apply_history :: proc(tab: ^Browser_Tab_Live, index: int, entries: []Browser_History_Entry) -> bool {
	back, forward := browser_tab_can_go_back(tab^), browser_tab_can_go_forward(tab^)
	clear(&tab.history_ids)
	for entry in entries do append(&tab.history_ids, entry.id)
	tab.history_index = index if index >= 0 && index < len(entries) else -1
	changed := back != browser_tab_can_go_back(tab^) || forward != browser_tab_can_go_forward(tab^)
	if tab.history_index >= 0 {
		current := entries[tab.history_index]
		if browser_set_string(&tab.url, browser_report_url(current.url)) do changed = true
		if browser_set_string(&tab.title, browser_report_title(current.title)) do changed = true
	}
	return changed
}

// The entry to navigate to for back or forward, or -1 when there is none.
browser_tab_history_target :: proc(tab: Browser_Tab_Live, action: string) -> int {
	switch action {
	case contracts.BROWSER_HISTORY_BACK:
		if browser_tab_can_go_back(tab) do return tab.history_ids[tab.history_index - 1]
	case contracts.BROWSER_HISTORY_FORWARD:
		if browser_tab_can_go_forward(tab) do return tab.history_ids[tab.history_index + 1]
	}
	return -1
}

Browser_Event_Effect :: struct {
	changed, refresh_history: bool,
	ended: string, // An end reason when the tab is gone.
}

@(private = "file")
browser_param_string :: proc(o: json.Object, key: string) -> string {
	s, _ := o[key].(json.String)
	return string(s)
}

// Folds one CDP event into the tab state. target is the tab's target ID, which
// is also its main frame ID; session is the flattened page session.
browser_tab_apply_event :: proc(tab: ^Browser_Tab_Live, target, session: string, message: Browser_CDP_Message) -> (effect: Browser_Event_Effect) {
	switch message.method {
	case "Target.targetDestroyed", "Target.targetCrashed":
		if browser_param_string(message.params, "targetId") == target do effect.ended = "tab_closed"
	case "Target.detachedFromTarget":
		if browser_param_string(message.params, "sessionId") == session do effect.ended = "tab_closed"
	case "Inspector.detached":
		if message.sessionId == session do effect.ended = "tab_closed"
	case "Target.targetInfoChanged":
		info, _ := message.params["targetInfo"].(json.Object)
		if browser_param_string(info, "targetId") != target do return
		if browser_set_string(&tab.title, browser_report_title(browser_param_string(info, "title"))) do effect.changed = true
		if browser_set_string(&tab.url, browser_report_url(browser_param_string(info, "url"))) do effect.changed = true
	case "Page.frameStartedLoading", "Page.frameStoppedLoading":
		if message.sessionId != session || browser_param_string(message.params, "frameId") != target do return
		loading := message.method == "Page.frameStartedLoading"
		effect.changed = tab.loading != loading
		tab.loading = loading
		effect.refresh_history = !loading
	case "Page.frameNavigated":
		frame, _ := message.params["frame"].(json.Object)
		if message.sessionId != session || browser_param_string(frame, "id") != target do return
		if _, has_parent := frame["parentId"]; has_parent do return
		effect.changed = browser_set_string(&tab.url, browser_report_url(browser_param_string(frame, "url")))
		effect.refresh_history = true
	case "Page.navigatedWithinDocument":
		if message.sessionId != session || browser_param_string(message.params, "frameId") != target do return
		effect.changed = browser_set_string(&tab.url, browser_report_url(browser_param_string(message.params, "url")))
		effect.refresh_history = true
	}
	return
}

// ---- Session registry ----------------------------------------------------

Browser_Command :: struct {
	command_id, action, url: string, // action: open|navigate|back|forward|reload|close
}

Browser_Session :: struct {
	id, owner, instance: string,
	commands: [dynamic]Browser_Command, // Hub -> worker, under browser_mu.
	results: [dynamic]contracts.Browser_Command_Result, // Worker -> hub, under browser_mu.
	state: contracts.Browser_Tab_State, // Latest snapshot, heap strings, under browser_mu.
	opened, announce_pending, state_dirty: bool,
	ended, end_sent: bool,
	end_reason: string,
	worker: ^thread.Thread,
	// Browser endpoint. Empty profile means the bridge profile, port and
	// [bridge].browser_binary; tests point these at a private fixture.
	profile, binary: string,
	port: u16,
	agent_port: u16, // The agents' (proxy) port that sessions must not run behind.
	target: string, // Chromium target ID once the tab exists; heap, under browser_mu.
	control: Browser_Control_Live, // Under browser_mu; see browser_control.odin.
	pacer: Browser_Pacer, // Frames, under browser_mu (browser_frames.odin).
	// Adopted: an agent's existing tab shared with `ham-ctl stream share`. The
	// session attaches to target instead of creating a tab and never closes
	// it; closing the session only detaches. run_count pins the sharing run.
	adopted: bool,
	run_count: int,
	// Desktop-backed: the page is a desktop app webview behind the relay of
	// desktop_generation (browser_desktop.odin). target is set by the app's
	// bind; the session screencasts only while it is recorded (viewers see
	// the webview itself) and never closes the webview.
	desktop: bool,
	desktop_generation: u64,
	// Opened by an agent with `ham-ctl browser open` (browser_agent.odin): the
	// tab is the session's own, and the session ends when that run stops.
	agent_opened: bool,
	// The browser endpoint the worker attached to, for agent browser commands
	// (browser_agent.odin), which open their own connection to the tab. Set
	// once the browser is verified; cdp_profile is heap-owned. Under browser_mu.
	cdp_port: u16,
	cdp_profile: string,
	// A full-page agent screenshot lays the page out beyond the viewport, and
	// the screencast would show that tall layout to viewers. While any capture
	// holds the session (capture_holds > 0), the worker acks screencast frames
	// without passing them on; refresh asks it to restart the screencast
	// afterwards so viewers get a current still. Under browser_mu
	// (browser_agent.odin).
	capture_holds: int,
	capture_refresh: bool,
	// A recording of the tab (browser_record.odin), owned by the session until
	// `record stop` takes it. record_live: frames are being captured, so the
	// worker keeps a full-quality screencast running, with or without viewers.
	// record_generation changes when that starts or stops, like the pacer's
	// generation. Under browser_mu.
	recording: ^Browser_Recording,
	record_live: bool,
	record_generation: int,
	// Restored: a session a previous bridge process ran, taken back from the
	// session ledger after a restart (browser_session_ledger.odin). The worker
	// attaches to its existing tab (target) instead of creating one, and the
	// tab is still the session's own unless it is adopted. endpoint_owned: the
	// session owns profile (heap), restored from the ledger.
	restored, endpoint_owned: bool,
	// While a viewer holder restored from the ledger waits for a viewer to come
	// back: past this tick with nobody attached, control is released.
	// Under browser_mu.
	restored_viewer_until: time.Tick,
}

browser_mu: sync.Mutex
browser_launch_mu: sync.Mutex
browser_sessions: [contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE]^Browser_Session
browser_hub_connected: bool // Under browser_mu.

@(private = "file")
browser_clone :: proc(s: string) -> string { return strings.clone(s, runtime.heap_allocator()) }

@(private = "file")
browser_command_free :: proc(c: Browser_Command) {
	delete(c.command_id, runtime.heap_allocator())
	delete(c.url, runtime.heap_allocator())
}

@(private = "file")
browser_result_free :: proc(r: contracts.Browser_Command_Result) {
	delete(r.command_id, runtime.heap_allocator())
}

browser_session_free :: proc(s: ^Browser_Session) {
	delete(s.id, runtime.heap_allocator())
	delete(s.owner, runtime.heap_allocator())
	delete(s.instance, runtime.heap_allocator())
	for c in s.commands do browser_command_free(c)
	delete(s.commands)
	for r in s.results do browser_result_free(r)
	delete(s.results)
	delete(s.state.url, runtime.heap_allocator())
	delete(s.state.title, runtime.heap_allocator())
	delete(s.target, runtime.heap_allocator())
	delete(s.cdp_profile, runtime.heap_allocator())
	if s.endpoint_owned do delete(s.profile, runtime.heap_allocator())
	browser_record_discard(s.recording) // Normally taken by the worker as it ends.
	browser_control_destroy(&s.control)
	browser_pacer_destroy(&s.pacer)
	free(s, runtime.heap_allocator())
}

browser_find_locked :: proc(id: string) -> ^Browser_Session {
	for s in browser_sessions {
		if s != nil && s.id == id do return s
	}
	return nil
}

@(private = "file")
browser_push_result_locked :: proc(s: ^Browser_Session, command_id: string, ok: bool, code: string) {
	if command_id == "" do return // Bridge-internal commands (adopted open, share stop) have no Hub result.
	append(&s.results, contracts.Browser_Command_Result{s.id, browser_clone(command_id), ok, "" if ok else code})
}

@(private = "file")
browser_enqueue_locked :: proc(s: ^Browser_Session, command_id, action, url: string) {
	append(&s.commands, Browser_Command{browser_clone(command_id), action, browser_clone(url)})
}

// Results for commands that never reach a session (unknown session, limits).
browser_orphan_results: [dynamic]contracts.Browser_Command_Result

@(private = "file")
browser_orphan_result_locked :: proc(session_id, command_id, code: string) {
	if len(browser_orphan_results) >= 64 do return // Bounded; the Hub times out instead.
	if browser_orphan_results.allocator.procedure == nil {
		browser_orphan_results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
	}
	append(&browser_orphan_results, contracts.Browser_Command_Result{browser_clone(session_id), browser_clone(command_id), false, code})
}

Browser_Session_Start :: proc(s: ^Browser_Session) -> ^thread.Thread

browser_session_start_worker :: proc(s: ^Browser_Session) -> ^thread.Thread {
	return thread.create_and_start_with_data(s, browser_session_worker)
}

// Handles hub text that is a browser_* message. Returns false for anything
// else so the caller's dispatch chain continues.
browser_hub_receive :: proc(raw: string, start: Browser_Session_Start = browser_session_start_worker,
	owner := bridge_enrolled_owner_user_id) -> bool {
	if !strings.contains(raw, `"browser_`) do return false
	message, ok := contracts.browser_decode(raw)
	// Swallow malformed browser_* traffic rather than passing it on as a command.
	if !ok do return strings.has_prefix(strings.trim_left_space(raw), `{"type":"browser_`)
	enrolled := ""
	if _, is_open := message.(contracts.Browser_Open); is_open do enrolled = owner(bridge_config.daemon_id)
	// Declared before the unlock below, so it runs after it: a holder change (a person taking control)
	// reaches the session ledger before the next Hub message is handled, not at the next drain.
	defer browser_ledger_flush(only_dirty = true)
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	#partial switch m in message {
	case contracts.Browser_Open:
		if browser_find_locked(m.session_id) != nil {
			browser_orphan_result_locked(m.session_id, m.command_id, "duplicate")
			return true
		}
		if enrolled == "" || m.owner != enrolled {
			browser_orphan_result_locked(m.session_id, m.command_id, "unauthorized")
			return true
		}
		slot := -1
		for s, i in browser_sessions {
			if s == nil { slot = i; break }
		}
		if slot < 0 {
			browser_orphan_result_locked(m.session_id, m.command_id, "limit")
			return true
		}
		desktop := contracts.browser_backing_is_desktop(m.backing)
		// A desktop session needs the desktop app's relay on this machine.
		if desktop && browser_desktop_relay.port == 0 {
			browser_orphan_result_locked(m.session_id, m.command_id, "browser_unavailable")
			return true
		}
		s := new(Browser_Session, runtime.heap_allocator())
		s.id, s.owner, s.instance = browser_clone(m.session_id), browser_clone(m.owner), browser_clone(m.instance)
		s.desktop, s.desktop_generation = desktop, browser_desktop_relay.generation
		s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
		s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
		s.state.session_id = s.id
		browser_control_init(&s.control)
		browser_enqueue_locked(s, m.command_id, "open", m.url)
		s.worker = start(s)
		if s.worker == nil {
			browser_orphan_result_locked(m.session_id, m.command_id, "source_error")
			browser_session_free(s)
			return true
		}
		browser_sessions[slot] = s
	case contracts.Browser_Navigate:
		browser_route_locked(m.session_id, m.command_id, "navigate", m.url)
	case contracts.Browser_History:
		browser_route_locked(m.session_id, m.command_id, m.action, "")
	case contracts.Browser_Close:
		browser_route_locked(m.session_id, m.command_id, "close", "")
	case contracts.Browser_Control, contracts.Browser_Input:
		browser_control_receive_locked(message)
	case contracts.Browser_Attach:
		// The person sees a desktop session's page natively: no frames.
		if s := browser_find_locked(m.session_id); s != nil && !s.ended && !s.desktop {
			browser_pacer_attach(&s.pacer, m.max_width, m.max_height)
			// A viewer is back: a restored viewer holder now follows the usual
			// rule (the last viewer leaving hands control back).
			s.restored_viewer_until = {}
		}
	case contracts.Browser_Detach:
		if s := browser_find_locked(m.session_id); s != nil do browser_pacer_detach(&s.pacer)
		browser_control_receive_locked(message) // The last viewer leaving drops a viewer holder.
	case contracts.Browser_Frame_Ack:
		if s := browser_find_locked(m.session_id); s != nil do browser_pacer_ack(&s.pacer, m.frame_seq)
	case:
		// Nothing else is a Hub-to-bridge browser message; accept and ignore.
	}
	return true
}

@(private = "file")
browser_route_locked :: proc(session_id, command_id, action, url: string) {
	s := browser_find_locked(session_id)
	if s == nil || s.ended {
		browser_orphan_result_locked(session_id, command_id, "not_found")
		return
	}
	if len(s.commands) >= 16 {
		browser_push_result_locked(s, command_id, false, "limit")
		return
	}
	browser_enqueue_locked(s, command_id, action, url)
}

// ---- Adopted sessions (`ham-ctl stream share`) ---------------------------

// The live adopted session of owner for target, if any.
browser_share_find_locked :: proc(owner, target: string) -> ^Browser_Session {
	for s in browser_sessions {
		if s != nil && s.adopted && !s.ended && s.owner == owner && s.target == target do return s
	}
	return nil
}

// Starts a session that attaches to an existing tab (target) of the shared
// browser on behalf of an agent instance. Returns nil when the Hub is not
// connected, the ID is taken or every session slot is in use. The session
// announces itself to the Hub once attached, like any other.
browser_share_open :: proc(id, owner, instance: string, run_count: int, target: string,
	start: Browser_Session_Start = browser_session_start_worker) -> ^Browser_Session {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	if !browser_hub_connected || browser_find_locked(id) != nil || !stream_cdp_target_valid(target) do return nil
	for &slot in browser_sessions {
		if slot != nil do continue
		s := new(Browser_Session, runtime.heap_allocator())
		s.id, s.owner, s.instance = browser_clone(id), browser_clone(owner), browser_clone(instance)
		s.commands = make([dynamic]Browser_Command, runtime.heap_allocator())
		s.results = make([dynamic]contracts.Browser_Command_Result, runtime.heap_allocator())
		s.state.session_id = s.id
		s.target = browser_clone(target)
		s.adopted, s.run_count = true, run_count
		browser_control_init(&s.control)
		s.worker = start(s)
		if s.worker == nil {
			browser_session_free(s)
			return nil
		}
		slot = s
		return s
	}
	return nil
}

// Ends a session from the bridge side: an adopted session detaches and keeps
// its tab; any other session closes its tab. reason (a static string, like
// every end reason) is what the Hub and viewers see.
browser_share_end_locked :: proc(s: ^Browser_Session, reason: string) {
	if s.ended || s.end_reason != "" do return
	s.end_reason = reason
	append(&s.commands, Browser_Command{"", "close", ""})
}

// Sessions survive a Hub reconnect: announce them again with fresh state.
browser_connection :: proc(connected: bool) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	browser_hub_connected = connected
	for s in browser_sessions {
		if s == nil do continue
		if connected && s.opened {
			s.announce_pending = true
			s.state_dirty = true
			s.control.dirty = true
		}
		if !connected {
			for r in s.results do browser_result_free(r)
			clear(&s.results)
			// No viewer can hold control without a Hub to relay its input.
			browser_control_drop_viewer_locked(s)
			clear(&s.control.cursors)
			// No Hub, no viewers: frames stop until the next attach.
			browser_pacer_detach(&s.pacer)
		}
	}
	if !connected {
		for r in browser_orphan_results do browser_result_free_owned(r)
		clear(&browser_orphan_results)
	}
	// Tabs of a previous bridge process still waiting to be taken back: the
	// Hub is here to receive their announcements now.
	if connected do browser_ledger_reconcile_kick_locked()
}

@(private = "file")
browser_result_free_owned :: proc(r: contracts.Browser_Command_Result) {
	delete(r.session_id, runtime.heap_allocator())
	delete(r.command_id, runtime.heap_allocator())
}

Browser_Send :: proc(conn: ^ws.Connection, message: contracts.Browser_Message) -> bool

browser_send_message :: proc(conn: ^ws.Connection, message: contracts.Browser_Message) -> bool {
	encoded := contracts.browser_encode(message)
	defer delete(encoded)
	return len(encoded) != 0 && ws.send_text(conn, string(encoded))
}

// Called from the hub loop. Sends queued results, announcements, tab state,
// paced frame pieces and session ends; frees sessions whose worker finished
// and whose end was sent. Returns whether frame pieces are still waiting.
browser_hub_drain :: proc(conn: ^ws.Connection, send: Browser_Send = browser_send_message,
	send_binary: Browser_Send_Binary = bridge_hub_send_binary, now: time.Tick = {}) -> (more: bool) {
	tick := time.tick_now() if now._nsec == 0 else now
	// Declared before the unlock below, so it runs after it: the ledger is
	// written outside browser_mu.
	defer browser_ledger_flush(only_dirty = true)
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	for r in browser_orphan_results {
		_ = send(conn, r)
		browser_result_free_owned(r)
	}
	clear(&browser_orphan_results)
	for &slot in browser_sessions {
		s := slot
		if s == nil do continue
		// A viewer holder restored after a restart is released when no viewer
		// came back for it in time.
		if s.restored_viewer_until != {} && time.tick_diff(s.restored_viewer_until, tick) >= 0 {
			s.restored_viewer_until = {}
			browser_control_drop_viewer_locked(s)
		}
		for r in s.results {
			_ = send(conn, r)
			browser_result_free(r)
		}
		clear(&s.results)
		if s.opened && !s.end_sent {
			if s.announce_pending {
				backing := contracts.BROWSER_BACKING_DESKTOP if s.desktop else contracts.BROWSER_BACKING_STREAM
				s.announce_pending = !send(conn, contracts.Browser_Session_Announce{s.id, s.owner, s.instance, backing})
			}
			if s.state_dirty && !s.announce_pending {
				s.state_dirty = !send(conn, s.state)
			}
			browser_control_drain_locked(s, conn, send)
			if !s.ended && !s.announce_pending && browser_pacer_send(&s.pacer, s.id, conn, tick, send_binary) do more = true
		}
		if s.ended && !s.end_sent {
			s.end_sent = !s.opened || send(conn, contracts.Browser_Session_Ended{s.id, s.end_reason})
		}
		if s.ended && s.end_sent && (s.worker == nil || thread.is_done(s.worker)) {
			if s.worker != nil do thread.destroy(s.worker)
			browser_session_free(s)
			slot = nil
		}
	}
	return
}

// ---- Worker --------------------------------------------------------------

@(private = "file")
Browser_Worker :: struct {
	session: ^Browser_Session,
	conn: ^httpc.WebSocket,
	target, cdp_session: string,
	tab: Browser_Tab_Live,
	next_id: int,
	pending: [dynamic]Browser_Pending, // CDP request id -> command.
	history_request: int,
	history_at: time.Tick, // Last history request, for the periodic title refresh.
	close_requested: bool,
	target_gone: bool, // Chromium confirmed the tab is closed.
	metrics_request: int, // Page.getLayoutMetrics in flight, for the viewport size.
	// Viewer input: one command in flight so a move cannot overtake a press.
	input_id, input_buttons: int,
	input_generation: u64, // Control generation input_buttons belongs to.
	input_sent: time.Tick,
	// Screencast (browser_frames.odin).
	screencast_generation: int, // Pacer generation the screencast follows.
	record_generation: int, // Session record_generation the screencast follows.
	screencasting: bool,
	frame_width, frame_height: int,
	screencast_start: int, // Page.startScreencast request awaiting its reply.
	screencast_retry: bool, // The start got an error reply: retry it once on the next worker turn.
	screencast_retried: bool, // The running start is that retry.
	motion: Browser_Motion,
}

BROWSER_TITLE_REFRESH :: 2 * time.Second

@(private = "file")
Browser_Pending :: struct {id: int, command: Browser_Command}

@(private = "file")
browser_next_id :: proc(w: ^Browser_Worker) -> int {
	w.next_id += 1
	return w.next_id
}

// Waits for the reply to one request; events in between are dropped.
@(private = "file")
browser_cdp_wait_reply :: proc(conn: ^httpc.WebSocket, id: int, buf: ^[dynamic]byte, timeout := 10 * time.Second) -> (Browser_CDP_Message, bool) {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		complete, ok := stream_cdp_read(conn, buf)
		if !ok do return {}, false
		if !complete { time.sleep(2 * time.Millisecond); continue }
		message: Browser_CDP_Message
		err := json.unmarshal(buf[:], &message, allocator = context.temp_allocator)
		clear(buf)
		if err != nil do continue
		if message.id == id do return message, message.error.code == 0
	}
	return {}, false
}

@(private = "file")
browser_worker_wait :: proc(w: ^Browser_Worker, id: int, buf: ^[dynamic]byte) -> (Browser_CDP_Message, bool) {
	return browser_cdp_wait_reply(w.conn, id, buf)
}

// Target.createTarget sizes the new window's outer bounds, so the page got less
// than the requested height (1280x600 in headless Chromium). Size the window's
// content area to the default instead. Best effort: a browser that refuses
// (older Chromium has no Browser.setContentsSize) keeps the smaller page, which
// input and the agent cursor handle through the layout metrics. False only when
// the connection fails.
@(private = "file")
browser_worker_size_contents :: proc(w: ^Browser_Worker, buf: ^[dynamic]byte) -> bool {
	id := browser_next_id(w)
	if !stream_cdp_command(w.conn, id, "", "Browser.getWindowForTarget", struct {targetId: string}{w.target}) do return false
	window, window_ok := browser_worker_wait(w, id, buf)
	if !window_ok {
		if window.id != id do return false
		fmt.eprintfln("bridge browser: no window for the new tab (%s); keeping its size", window.error.message)
		return true
	}
	id = browser_next_id(w)
	if !stream_cdp_command(w.conn, id, "", "Browser.setContentsSize",
		struct {windowId, width, height: int}{window.result.windowId, contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT}) { return false }
	sized, sized_ok := browser_worker_wait(w, id, buf)
	if !sized_ok {
		if sized.id != id do return false
		fmt.eprintfln("bridge browser: could not size the new tab (%s); keeping its size", sized.error.message)
	}
	return true
}

// A session that ends for any reason other than its tab closing must not
// leave the tab behind: nothing in Heimdall would own it any more. Close it on
// the session connection, or on a fresh verified one when that is broken (a
// failed read leaves it mid-message).
@(private = "file")
browser_worker_release_target :: proc(w: ^Browser_Worker, profile: string, port: u16) {
	// An adopted tab belongs to the agent and a desktop webview to the desktop
	// app; closing the connection detaches.
	if w.target == "" || w.target_gone || w.session.adopted || w.session.desktop do return
	buf := make([dynamic]byte, context.temp_allocator)
	id := browser_next_id(w)
	if stream_cdp_command(w.conn, id, "", "Target.closeTarget", struct {targetId: string}{w.target}) {
		if _, ok := browser_cdp_wait_reply(w.conn, id, &buf, 2 * time.Second); ok do return
	}
	conn, identity := stream_cdp_verified(port, profile)
	if identity != .Verified {
		fmt.eprintln("bridge browser: could not close an ended session's tab: browser unreachable")
		return
	}
	defer httpc.websocket_close(&conn)
	clear(&buf)
	if !stream_cdp_command(&conn, 1, "", "Target.closeTarget", struct {targetId: string}{w.target}) ||
	   !browser_close_reply_ok(&conn, &buf) {
		fmt.eprintln("bridge browser: could not close an ended session's tab")
	}
}

@(private = "file")
browser_close_reply_ok :: proc(conn: ^httpc.WebSocket, buf: ^[dynamic]byte) -> bool {
	_, ok := browser_cdp_wait_reply(conn, 1, buf, 2 * time.Second)
	return ok
}

@(private = "file")
browser_publish_locked :: proc(w: ^Browser_Worker) {
	s := w.session
	url := browser_report_url(w.tab.url)
	title := browser_report_title(w.tab.title)
	next := contracts.Browser_Tab_State{s.id, url, title, w.tab.loading, browser_tab_can_go_back(w.tab), browser_tab_can_go_forward(w.tab)}
	if next.url == s.state.url && next.title == s.state.title && next.loading == s.state.loading &&
	   next.can_go_back == s.state.can_go_back && next.can_go_forward == s.state.can_go_forward {
		return
	}
	if next.url != s.state.url {
		delete(s.state.url, runtime.heap_allocator())
		s.state.url = browser_clone(url)
	}
	if next.title != s.state.title {
		delete(s.state.title, runtime.heap_allocator())
		s.state.title = browser_clone(title)
	}
	s.state.loading, s.state.can_go_back, s.state.can_go_forward = next.loading, next.can_go_back, next.can_go_forward
	s.state_dirty = true
}

@(private = "file")
browser_worker_publish :: proc(w: ^Browser_Worker) {
	sync.mutex_lock(&browser_mu)
	browser_publish_locked(w)
	sync.mutex_unlock(&browser_mu)
}

@(private = "file")
browser_worker_result :: proc(w: ^Browser_Worker, command_id: string, ok: bool, code: string) {
	sync.mutex_lock(&browser_mu)
	browser_push_result_locked(w.session, command_id, ok, code)
	sync.mutex_unlock(&browser_mu)
}

@(private = "file")
browser_request_history :: proc(w: ^Browser_Worker) -> bool {
	if w.history_request != 0 do return true
	w.history_request = browser_next_id(w)
	w.history_at = time.tick_now()
	if !stream_cdp_command(w.conn, w.history_request, w.cdp_session, "Page.getNavigationHistory", struct {}{}) do return false
	// The viewport size, which normalized viewer and cursor coordinates refer
	// to, follows the same refresh (after each load and every two seconds).
	if w.metrics_request != 0 do return true
	w.metrics_request = browser_next_id(w)
	return stream_cdp_command(w.conn, w.metrics_request, w.cdp_session, "Page.getLayoutMetrics", struct {}{})
}

// Dispatches the controlling viewer's next queued input event, one at a time.
@(private = "file")
browser_worker_drain_input :: proc(w: ^Browser_Worker) -> bool {
	if w.input_id != 0 {
		if time.tick_since(w.input_sent) < 750 * time.Millisecond do return true
		w.input_id = 0
	}
	event, generation, has_event := browser_control_next_input(w.session)
	if !has_event do return true
	defer stream_input_release(event)
	if generation != w.input_generation {
		// Buttons the previous holder pressed are not the new holder's: a press
		// left over would turn the new holder's moves into a drag.
		w.input_generation = generation
		w.input_buttons = 0
	}
	sync.mutex_lock(&browser_mu)
	frame := Stream_Input_Frame{width = w.session.control.viewport_w, height = w.session.control.viewport_h, scale = 1, valid = true}
	sync.mutex_unlock(&browser_mu)
	id := browser_next_id(w)
	sent, ok := stream_cdp_input_command(w.conn, id, w.cdp_session, frame, &w.input_buttons, event)
	if sent {
		w.input_id = id
		w.input_sent = time.tick_now()
	}
	return ok
}

// Sends the CDP request for a queued command. Returns false on transport failure.
@(private = "file")
browser_worker_dispatch :: proc(w: ^Browser_Worker, command: Browser_Command) -> bool {
	id := browser_next_id(w)
	sent := true
	switch command.action {
	case "navigate":
		sent = stream_cdp_command(w.conn, id, w.cdp_session, "Page.navigate", struct {url: string}{command.url})
	case contracts.BROWSER_HISTORY_RELOAD:
		sent = stream_cdp_command(w.conn, id, w.cdp_session, "Page.reload", struct {}{})
	case contracts.BROWSER_HISTORY_BACK, contracts.BROWSER_HISTORY_FORWARD:
		entry := browser_tab_history_target(w.tab, command.action)
		if entry < 0 {
			browser_worker_result(w, command.command_id, false, "no_history")
			browser_command_free(command)
			return true
		}
		sent = stream_cdp_command(w.conn, id, w.cdp_session, "Page.navigateToHistoryEntry", struct {entryId: int}{entry})
	case "close":
		w.close_requested = true
		if w.session.adopted || w.session.desktop {
			// Stop sharing: the agent keeps its tab, the desktop app its webview.
			sent = stream_cdp_command(w.conn, id, "", "Target.detachFromTarget", struct {sessionId: string}{w.cdp_session})
		} else {
			sent = stream_cdp_command(w.conn, id, "", "Target.closeTarget", struct {targetId: string}{w.target})
		}
	case:
		browser_worker_result(w, command.command_id, false, "invalid")
		browser_command_free(command)
		return true
	}
	append(&w.pending, Browser_Pending{id, command})
	return sent
}

@(private = "file")
browser_worker_reply :: proc(w: ^Browser_Worker, message: Browser_CDP_Message) -> (ended: string) {
	if message.id == w.input_id {
		w.input_id = 0
		return
	}
	if message.id == w.metrics_request {
		w.metrics_request = 0
		if message.error.code == 0 {
			sync.mutex_lock(&browser_mu)
			browser_control_set_viewport_locked(w.session, message.result.cssLayoutViewport.clientWidth, message.result.cssLayoutViewport.clientHeight)
			sync.mutex_unlock(&browser_mu)
		}
		return
	}
	if w.screencast_start != 0 && message.id == w.screencast_start {
		w.screencast_start = 0
		browser_motion_start_replied(&w.motion)
		if message.error.code != 0 {
			fmt.eprintfln("bridge browser: screencast start failed%s: %s", " again" if w.screencast_retried else ", retrying", message.error.message)
			w.screencast_retry = !w.screencast_retried
		}
		return
	}
	if message.id == w.history_request {
		w.history_request = 0
		if message.error.code == 0 && browser_tab_apply_history(&w.tab, message.result.currentIndex, message.result.entries) {
			browser_worker_publish(w)
		}
		return
	}
	for p, i in w.pending {
		if p.id != message.id do continue
		ordered_remove(&w.pending, i)
		defer browser_command_free(p.command)
		ok := message.error.code == 0 && message.result.errorText == ""
		code := "source_error"
		switch p.command.action {
		case "open", "navigate", contracts.BROWSER_HISTORY_BACK, contracts.BROWSER_HISTORY_FORWARD:
			code = "navigation_failed"
		}
		browser_worker_result(w, p.command.command_id, ok, code)
		if p.command.action == "close" && ok {
			w.target_gone = true
			return "closed"
		}
		_ = browser_request_history(w)
		return
	}
	return
}

// Follows the pacer: starts or stops the screencast on attach/detach, acks
// Chromium frames the hub loop consumed and switches to the still screencast
// once the page settles. Returns false on transport failure.
@(private = "file")
browser_worker_frames :: proc(w: ^Browser_Worker) -> bool {
	sync.mutex_lock(&browser_mu)
	p := &w.session.pacer
	generation, attached := p.generation, p.attached
	w.frame_width, w.frame_height = p.width, p.height
	acks := make([]int, len(p.cdp_acks), context.temp_allocator)
	copy(acks, p.cdp_acks[:])
	clear(&p.cdp_acks)
	refresh := w.session.capture_refresh
	w.session.capture_refresh = false
	browser_record_expire_locked(w.session, time.tick_now())
	recording, record_generation := w.session.record_live, w.session.record_generation
	if recording {
		// Record the whole page, whatever size viewers asked for.
		w.frame_width, w.frame_height = contracts.browser_frame_size(int(w.session.control.viewport_w), int(w.session.control.viewport_h))
	}
	sync.mutex_unlock(&browser_mu)
	if generation != w.screencast_generation || record_generation != w.record_generation {
		w.screencast_generation, w.record_generation = generation, record_generation
		w.motion, w.screencast_retry = {}, false
		mode := Browser_Screencast_Mode.Record if recording else .Motion if attached else .Off
		if !browser_worker_screencast(w, mode) do return false
	}
	if w.screencast_retry && !browser_worker_screencast(w, w.motion.mode) do return false
	// After a full-page capture: start over with a still of the page as it is.
	if refresh && (attached || recording) && w.screencasting && !browser_worker_screencast(w, .Record if recording else .Still) do return false
	for cdp in acks {
		if !browser_worker_cdp_ack(w, cdp) do return false
	}
	if browser_still_due(w.motion, time.tick_now()) && !browser_worker_screencast(w, .Still) do return false
	return true
}

// Stops the running screencast and starts one in mode (none for .Off).
@(private = "file")
browser_worker_screencast :: proc(w: ^Browser_Worker, mode: Browser_Screencast_Mode) -> bool {
	browser_motion_started(&w.motion, mode)
	// Any start supersedes a pending retry; it is itself the retry only if one was pending.
	w.screencast_start, w.screencast_retried, w.screencast_retry = 0, w.screencast_retry, false
	if w.screencasting {
		w.screencasting = false
		if !stream_cdp_command(w.conn, browser_next_id(w), w.cdp_session, "Page.stopScreencast", struct {}{}) do return false
	}
	if mode == .Off do return true
	quality, max_width, max_height := browser_screencast_params(mode, w.frame_width, w.frame_height)
	id := browser_next_id(w)
	if !stream_cdp_command(w.conn, id, w.cdp_session, "Page.startScreencast",
		struct {format: string, quality, maxWidth, maxHeight, everyNthFrame: int}{"jpeg", quality, max_width, max_height, 1}) {
		return false
	}
	w.screencasting, w.screencast_start = true, id
	return true
}

@(private = "file")
browser_worker_cdp_ack :: proc(w: ^Browser_Worker, cdp: int) -> bool {
	if cdp <= 0 do return true
	return stream_cdp_command(w.conn, browser_next_id(w), w.cdp_session, "Page.screencastFrameAck", struct {sessionId: int}{cdp})
}

@(private = "file")
browser_worker_offer :: proc(w: ^Browser_Worker, encoded: string, cdp: int) -> (ack_now: int) {
	if encoded == "" do return cdp
	data := make([]byte, len(encoded), runtime.heap_allocator())
	copy(data, encoded) // Decoded by the pacer only if the frame is sent.
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	// A frame from before the latest attach/detach belongs to an old screencast;
	// one taken during a full-page capture shows a layout viewers never see.
	if w.session.pacer.generation != w.screencast_generation || w.session.capture_holds > 0 {
		delete(data, runtime.heap_allocator())
		return cdp
	}
	return browser_pacer_offer(&w.session.pacer, data, cdp, is_base64 = true)
}

// A screencast frame. Returns false on transport failure.
@(private = "file")
browser_worker_screencast_frame :: proc(w: ^Browser_Worker, message: Browser_CDP_Message) -> bool {
	if message.sessionId != w.cdp_session do return true
	cdp, _ := message.params["sessionId"].(json.Integer)
	if !w.screencasting do return browser_worker_cdp_ack(w, int(cdp))
	action := browser_motion_frame(&w.motion, time.tick_now())
	if action == .Drop do return browser_worker_cdp_ack(w, int(cdp))
	encoded, _ := message.params["data"].(json.String)
	// Tee the frame into the recording. When it reaches a limit, the changed
	// record_generation makes the next turn restart the screencast for viewers.
	if w.motion.mode == .Record do _ = browser_record_frame(w.session, string(encoded), time.tick_now())
	if !browser_worker_cdp_ack(w, browser_worker_offer(w, string(encoded), int(cdp))) do return false
	return action != .Send_Then_Motion || browser_worker_screencast(w, .Motion)
}

// The desktop half of a session's start. The open is answered as soon as the
// relay answers, because the desktop app creates the webview only once the
// Hub has returned the session; the worker then waits for the app's bind and
// connects to the relay's browser endpoint. A close before the bind ends the
// session (closed); the bind timing out or the relay changing ends it with
// source_error.
@(private = "file")
browser_desktop_worker_connect :: proc(w: ^Browser_Worker, open_command_id: string, reason: ^string) -> (conn: httpc.WebSocket, ok: bool) {
	s := w.session
	port, token, current := browser_desktop_relay_of(s.desktop_generation)
	if !current { reason^ = "browser_unavailable"; return }
	browser_id, answered := browser_desktop_probe(port, token)
	if !answered { reason^ = "browser_unavailable"; return }
	sync.mutex_lock(&browser_mu)
	s.opened = true
	s.announce_pending = true
	s.control.dirty = true
	browser_push_result_locked(s, open_command_id, true, "")
	sync.mutex_unlock(&browser_mu)
	start := time.tick_now()
	for {
		sync.mutex_lock(&browser_mu)
		bound := s.target != ""
		closing := -1
		for c, i in s.commands do if c.action == "close" { closing = i; break }
		if !bound && closing >= 0 {
			c := s.commands[closing]
			ordered_remove(&s.commands, closing)
			browser_push_result_locked(s, c.command_id, true, "")
			sync.mutex_unlock(&browser_mu)
			browser_command_free(c)
			reason^ = "closed"
			return
		}
		sync.mutex_unlock(&browser_mu)
		if bound do break
		if time.tick_since(start) >= BROWSER_DESKTOP_BIND_TIMEOUT {
			fmt.eprintln("bridge browser: the desktop app did not bind a desktop session's webview in time")
			return
		}
		if _, _, still := browser_desktop_relay_of(s.desktop_generation); !still do return
		time.sleep(20 * time.Millisecond)
	}
	port, token, current = browser_desktop_relay_of(s.desktop_generation)
	if !current do return
	url := fmt.tprintf("ws://127.0.0.1:%d/%s/devtools/browser/%s", port, token, browser_id)
	err: httpc.Error
	conn, err, _ = httpc.websocket_connect(url, "", 2000)
	if err != .None do return {}, false
	return conn, true
}

browser_session_worker :: proc(data: rawptr) {
	s := cast(^Browser_Session)data
	w := Browser_Worker{session = s}
	reason := "source_error"
	open_command: Browser_Command
	// Runs last: a desktop session whose relay connection failed checks
	// whether the desktop app is gone, which ends its other sessions too.
	defer if s.desktop && reason == "source_error" do browser_desktop_relay_check(s.desktop_generation)
	sync.mutex_lock(&browser_mu)
	if len(s.commands) > 0 && s.commands[0].action == "open" {
		open_command = s.commands[0]
		ordered_remove(&s.commands, 0)
	}
	sync.mutex_unlock(&browser_mu)
	defer {
		sync.mutex_lock(&browser_mu)
		if !s.opened && open_command.command_id != "" {
			browser_push_result_locked(s, open_command.command_id, false, reason)
		}
		for p in w.pending {
			if p.command.command_id != "" do browser_push_result_locked(s, p.command.command_id, p.command.action == "close" && reason == "closed", "source_error")
			browser_command_free(p.command)
		}
		for c in s.commands {
			browser_push_result_locked(s, c.command_id, false, "not_found")
			browser_command_free(c)
		}
		clear(&s.commands)
		s.ended = true
		if s.end_reason == "" do s.end_reason = reason
		// Off the ledger (written at the next drain). A restored session that
		// never attached has already given its tab up (release_target runs
		// before this defer): its pending ledger entry is decided too.
		browser_ledger_session_ended_locked(s)
		// The session is over: a recording nobody stopped is discarded.
		recording := s.recording
		s.recording, s.record_live = nil, false
		sync.mutex_unlock(&browser_mu)
		browser_record_discard(recording)
		browser_command_free(open_command)
		delete(w.pending)
		browser_tab_live_destroy(&w.tab)
		delete(w.target, runtime.heap_allocator())
		delete(w.cdp_session, runtime.heap_allocator())
	}

	conn: httpc.WebSocket
	connected := false
	defer if connected do httpc.websocket_close(&conn)
	profile, port, binary := s.profile, s.port, s.binary
	defer if raw_data(profile) != raw_data(s.profile) do delete(profile)
	if s.desktop {
		ok: bool
		conn, ok = browser_desktop_worker_connect(&w, open_command.command_id, &reason)
		if !ok do return
	} else {
		agent_port := s.agent_port
		if profile == "" {
			profile = bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
			agent_port = stream_profile_port(profile, bridge_config.browser_cdp_port)
			port = browser_private_port(profile, agent_port)
			binary = bridge_browser_binary_get(context.temp_allocator)
		}
		if profile == "" || port == 0 {
			fmt.eprintfln("bridge browser: shared browser unavailable: no browser profile directory or CDP port (data_dir=%q daemon_id=%q profile=%q port=%d); check [daemon] data_dir in config.toml",
				bridge_config.data_dir, bridge_config.daemon_id, profile, port)
			reason = "browser_unavailable"
			return
		}
		// Serialize so two first opens do not both launch Chromium.
		sync.mutex_lock(&browser_launch_mu)
		ensured: Browser_Ensure
		problem: string
		used_port: u16
		conn, ensured, problem, used_port = browser_ensure(profile, port, binary, agent_port, !bridge_config.browser_headed)
		if ensured == .Ready {
			// Recorded before the next ensure can run, so that one counts
			// this session as a user of the browser (browser_shared_users).
			sync.mutex_lock(&browser_mu)
			s.cdp_port, s.cdp_profile = used_port, browser_clone(profile)
			sync.mutex_unlock(&browser_mu)
		}
		sync.mutex_unlock(&browser_launch_mu)
		if ensured != .Ready {
			fmt.eprintfln("bridge browser: shared browser unavailable: %s", problem)
			reason = "browser_unavailable"
			return
		}
		port = used_port
	}
	// Desktop sessions are reached through the relay instead
	// (browser_session_cdp); cdp_port stays 0 for them.
	connected = true
	w.conn = &conn
	defer browser_worker_release_target(&w, profile, port) // Runs before the close above.
	buf := make([dynamic]byte)
	defer delete(buf)

	// Target events (title/url changes, the tab closing) need discovery on.
	id := browser_next_id(&w)
	if !stream_cdp_command(w.conn, id, "", "Target.setDiscoverTargets", struct {discover: bool}{true}) do return
	if _, ok := browser_worker_wait(&w, id, &buf); !ok do return
	if s.adopted || s.desktop || s.restored {
		sync.mutex_lock(&browser_mu)
		// Set before the worker starts (an agent's shared tab, or a restored
		// session's own tab), or bound by the desktop app.
		w.target = browser_clone(s.target)
		sync.mutex_unlock(&browser_mu)
		if !stream_cdp_target_valid(w.target) do return
	} else {
		id = browser_next_id(&w)
		// Open at the requested URL so history has no leading blank entry.
		// Chromium sizes only new windows, so each session gets its own window.
		if !stream_cdp_command(w.conn, id, "", "Target.createTarget",
			struct {url: string, width, height: int, newWindow: bool}{open_command.url, contracts.BROWSER_DEFAULT_WIDTH, contracts.BROWSER_DEFAULT_HEIGHT, true}) { return }
		created, created_ok := browser_worker_wait(&w, id, &buf)
		if !created_ok || !stream_cdp_target_valid(created.result.targetId) do return
		w.target = browser_clone(created.result.targetId)
		sync.mutex_lock(&browser_mu)
		s.target = browser_clone(w.target) // The CDP proxy maps agent commands to sessions by target.
		sync.mutex_unlock(&browser_mu)
		// On disk before the session opens: a restart from here on knows the
		// tab is a session's (browser_session_ledger.odin).
		browser_ledger_flush()
		if !browser_worker_size_contents(&w, &buf) do return
	}
	id = browser_next_id(&w)
	if !stream_cdp_command(w.conn, id, "", "Target.attachToTarget", struct {targetId: string, flatten: bool}{w.target, true}) do return
	attached, attached_ok := browser_worker_wait(&w, id, &buf)
	if !attached_ok || !stream_cdp_target_valid(attached.result.sessionId) do return
	w.cdp_session = browser_clone(attached.result.sessionId)
	id = browser_next_id(&w)
	if !stream_cdp_command(w.conn, id, w.cdp_session, "Page.enable", struct {}{}) do return
	if _, ok := browser_worker_wait(&w, id, &buf); !ok do return
	free_all(context.temp_allocator)

	if !s.desktop { // A desktop session answered its open before the bind.
		sync.mutex_lock(&browser_mu)
		s.opened = true
		s.announce_pending = true
		s.control.dirty = true // Announce, then tab state, then control state.
		browser_push_result_locked(s, open_command.command_id, true, "")
		// Under the same lock as opened: the control gate goes from the
		// ledger's pending entry straight to this session's holder.
		browser_ledger_session_opened_locked(s)
		sync.mutex_unlock(&browser_mu)
	}
	fmt.eprintln("bridge browser: session opened")
	// The open result reports the tab; the navigation shows in tab state.
	if !browser_request_history(&w) do return
	browser_worker_publish(&w)

	// The shared browser going away ends a stream session; for a desktop
	// session it is the relay failing (browser_desktop_relay_check follows).
	reason = "source_error" if s.desktop else "browser_exited"
	for {
		// Take one queued command per turn; the rest stay queued (and get a
		// result) if the transport fails.
		sync.mutex_lock(&browser_mu)
		command: Browser_Command
		has_command := len(s.commands) > 0
		if has_command do command = pop_front(&s.commands)
		sync.mutex_unlock(&browser_mu)
		if has_command && !browser_worker_dispatch(&w, command) do return
		if !browser_worker_drain_input(&w) do return
		// Pages may change their title at any time; refresh it while idle.
		if time.tick_since(w.history_at) >= BROWSER_TITLE_REFRESH && !browser_request_history(&w) do return
		if !browser_worker_frames(&w) do return
		complete, read_ok := stream_cdp_read(w.conn, &buf)
		if !read_ok do return
		if !complete {
			free_all(context.temp_allocator)
			time.sleep(5 * time.Millisecond)
			continue
		}
		message: Browser_CDP_Message
		parse_err := json.unmarshal(buf[:], &message, allocator = context.temp_allocator)
		clear(&buf)
		if parse_err != nil { reason = "source_error"; return }
		if message.id != 0 {
			if ended := browser_worker_reply(&w, message); ended != "" { reason = ended; return }
		} else if message.method == "Page.screencastFrame" {
			if !browser_worker_screencast_frame(&w, message) do return
		} else if message.method != "" {
			effect := browser_tab_apply_event(&w.tab, w.target, w.cdp_session, message)
			if effect.ended != "" {
				// Detach alone leaves the tab open; only destruction means it is gone.
				if message.method == "Target.targetDestroyed" do w.target_gone = true
				reason = "closed" if w.close_requested else effect.ended
				return
			}
			if effect.refresh_history && !browser_request_history(&w) do return
			if effect.changed do browser_worker_publish(&w)
		}
		free_all(context.temp_allocator)
	}
}
