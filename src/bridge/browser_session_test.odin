#+build !windows
package main

import "base:runtime"

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

@(private = "file")
TEST_SESSION :: "0123456789abcdef0123456789abcdef"

@(private = "file")
browser_test_touch :: proc(path: string) -> bool {
	return os.write_entire_file(path, transmute([]byte)string("#!/bin/sh\n")) == nil
}

@(private = "file")
browser_test_no_path :: proc(_: string) -> string { return "" }

@(private = "file")
browser_test_path_chromium :: proc(name: string) -> string {
	return strings.clone("/usr/bin/chromium") if name == "chromium" else ""
}

// Touch root/rel, creating its parent directories.
@(private = "file")
browser_test_touch_at :: proc(root, rel: string) -> bool {
	context.allocator = context.temp_allocator
	path := fmt.tprintf("%s/%s", root, rel)
	if bridge_make_directory_all(filepath.dir(path)) != nil do return false
	return browser_test_touch(path)
}

@(test)
test_browser_binary_resolution_order :: proc(t: ^testing.T) {
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	platform := Browser_Platform{os = .Linux, home = root}
	cache := fmt.tprintf("%s/.cache/ms-playwright", root)
	testing.expect_value(t, browser_playwright_cache(platform, context.temp_allocator), cache)
	testing.expect_value(t, len(browser_standard_candidates(platform, context.temp_allocator)), 0)
	testing.expect(t, bridge_make_directory_all(fmt.tprintf("%s/chromium-1300", cache)) == nil) // Newest revision, but no binary inside.
	for file in ([?]string{"chromium-1100/chrome-linux/chrome", "chromium-1255/chrome-linux64/chrome",
		"chromium_headless_shell-1400/chrome-linux/chrome", "chromium-tip/chrome-linux/chrome"}) {
		testing.expect(t, browser_test_touch_at(cache, file), file)
	}
	configured := fmt.tprintf("%s/my-chrome", root)
	testing.expect(t, browser_test_touch(configured))

	binary, problem := browser_binary_resolve(configured, platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, configured)
	testing.expect_value(t, problem, "")

	binary, problem = browser_binary_resolve(fmt.tprintf("%s/missing", root), platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "")
	testing.expect(t, strings.contains(problem, "browser_binary"), "a missing configured binary is an error, not a fallback")

	binary, problem = browser_binary_resolve("", platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "/usr/bin/chromium")

	binary, problem = browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, fmt.tprintf("%s/chromium-1255/chrome-linux64/chrome", cache))

	binary, problem = browser_binary_resolve("", Browser_Platform{os = .Linux, home = fmt.tprintf("%s/none", root)}, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, "")
	testing.expect(t, strings.contains(problem, "no Chromium found"), problem)
}

// REQ-BRW-5c: on macOS the bridge finds Chrome, Chromium, Edge or Brave in
// /Applications or ~/Applications, then Playwright's Chrome for Testing,
// after PATH and never instead of a configured browser_binary.
@(test)
test_browser_binary_resolution_darwin :: proc(t: ^testing.T) {
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	platform := Browser_Platform{os = .Darwin, home = root}
	candidates := browser_standard_candidates(platform, context.temp_allocator)
	want := [?]string{
		"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
		fmt.tprintf("%s/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", root),
		"/Applications/Chromium.app/Contents/MacOS/Chromium",
		"/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
		"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
	}
	if testing.expect_value(t, len(candidates), len(want)) do for w, i in want do testing.expect_value(t, candidates[i], w)
	cache := fmt.tprintf("%s/Library/Caches/ms-playwright", root)
	testing.expect_value(t, browser_playwright_cache(platform, context.temp_allocator), cache)

	binary, problem := browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, "")
	testing.expect(t, strings.contains(problem, "no Chromium found"), problem)

	// Playwright: newest revision wins; both macOS executable names are known.
	testing.expect(t, browser_test_touch_at(cache, "chromium-1100/chrome-mac/Chromium.app/Contents/MacOS/Chromium"))
	testing.expect(t, browser_test_touch_at(cache, "chromium-1200/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"))
	testing.expect(t, browser_test_touch_at(cache, "chromium-1300/chrome-linux/chrome")) // Another OS's layout.
	binary, _ = browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, fmt.tprintf("%s/chromium-1200/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing", cache))
	testing.expect_value(t, browser_playwright_chrome(cache, .Darwin, context.temp_allocator), binary)
	testing.expect_value(t, browser_playwright_chrome(cache, .Linux, context.temp_allocator), fmt.tprintf("%s/chromium-1300/chrome-linux/chrome", cache))

	// A standard install beats the Playwright cache; PATH beats both.
	testing.expect(t, browser_test_touch_at(root, "Applications/Google Chrome.app/Contents/MacOS/Google Chrome"))
	binary, _ = browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, candidates[1])
	binary, _ = browser_binary_resolve("", platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "/usr/bin/chromium")

	binary, problem = browser_binary_resolve(fmt.tprintf("%s/missing", root), platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "")
	testing.expect(t, strings.contains(problem, "browser_binary"), "a missing configured binary is an error, not a fallback")
}

// REQ-BRW-5c: on Windows the bridge finds Chrome or Edge under %ProgramFiles%,
// %ProgramFiles(x86)% and %LOCALAPPDATA%, then Playwright's chrome-win build,
// after PATH and never instead of a configured browser_binary.
@(test)
test_browser_binary_resolution_windows :: proc(t: ^testing.T) {
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer {
		_ = os.remove_all(root)
		delete(root)
	}
	pf, pf86, local := fmt.tprintf("%s/pf", root), fmt.tprintf("%s/pf86", root), fmt.tprintf("%s/local", root)
	platform := Browser_Platform{os = .Windows, home = root, program_files = pf, program_files_x86 = pf86, local_app_data = local}
	candidates := browser_standard_candidates(platform, context.temp_allocator)
	want := [?]string{
		fmt.tprintf("%s/Google/Chrome/Application/chrome.exe", pf),
		fmt.tprintf("%s/Google/Chrome/Application/chrome.exe", pf86),
		fmt.tprintf("%s/Google/Chrome/Application/chrome.exe", local),
		fmt.tprintf("%s/Microsoft/Edge/Application/msedge.exe", pf86),
		fmt.tprintf("%s/Microsoft/Edge/Application/msedge.exe", pf),
	}
	if testing.expect_value(t, len(candidates), len(want)) do for w, i in want do testing.expect_value(t, candidates[i], w)
	cache := fmt.tprintf("%s/ms-playwright", local)
	testing.expect_value(t, browser_playwright_cache(platform, context.temp_allocator), cache)

	// An unset environment variable drops its candidates and the cache.
	only_local := browser_standard_candidates(Browser_Platform{os = .Windows, local_app_data = local}, context.temp_allocator)
	if testing.expect_value(t, len(only_local), 1) do testing.expect_value(t, only_local[0], want[2])
	testing.expect_value(t, browser_playwright_cache(Browser_Platform{os = .Windows, home = root}, context.temp_allocator), "")

	testing.expect(t, browser_test_touch_at(cache, "chromium-1100/chrome-win/chrome.exe"))
	testing.expect(t, browser_test_touch_at(cache, "chromium-1300/chrome-win64/chrome.exe"))
	binary, problem := browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, fmt.tprintf("%s/chromium-1300/chrome-win64/chrome.exe", cache))
	testing.expect_value(t, problem, "")

	// Standard installs beat Playwright, in candidate order: Chrome before Edge.
	testing.expect(t, browser_test_touch_at(pf86, "Microsoft/Edge/Application/msedge.exe"))
	binary, _ = browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, want[3])
	testing.expect(t, browser_test_touch_at(local, "Google/Chrome/Application/chrome.exe"))
	binary, _ = browser_binary_resolve("", platform, browser_test_no_path, context.temp_allocator)
	testing.expect_value(t, binary, want[2])
	binary, _ = browser_binary_resolve("", platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "/usr/bin/chromium")

	binary, problem = browser_binary_resolve(fmt.tprintf("%s/missing.exe", root), platform, browser_test_path_chromium, context.temp_allocator)
	testing.expect_value(t, binary, "")
	testing.expect(t, strings.contains(problem, "browser_binary"), "a missing configured binary is an error, not a fallback")
}

@(test)
test_browser_launch_args :: proc(t: ^testing.T) {
	has :: proc(args: []string, want: string) -> bool {
		for a in args do if a == want do return true
		return false
	}
	// Exact and in order: any new flag here is a reviewed change (no
	// --enable-automation, no user-agent or client-hint override).
	args := browser_launch_args("/opt/chrome", "/data/profile", 23456)
	want := [?]string{"/opt/chrome", "--headless=new", "--no-first-run", "--no-default-browser-check",
		"--remote-debugging-address=127.0.0.1", "--remote-debugging-port=23456", "--user-data-dir=/data/profile", "about:blank"}
	if testing.expect_value(t, len(args), len(want)) {
		for w, i in want do testing.expect_value(t, args[i], w)
	}
	for a in args {
		testing.expect(t, !strings.has_prefix(a, "--enable-automation"), "the shared browser must not announce automation (navigator.webdriver)")
		testing.expect(t, !strings.has_prefix(a, "--user-agent"), "the shared browser keeps its own user agent")
	}

	// Headed ([bridge] browser_headless = false): the same launch without --headless=new.
	headed := browser_launch_args("/opt/chrome", "/data/profile", 23456, headless = false)
	testing.expect_value(t, len(headed), len(want) - 1)
	testing.expect(t, !has(headed, "--headless=new"), "a headed launch has no --headless flag")
	for w in want[2:] do testing.expect(t, has(headed, w), w)
	testing.expect_value(t, headed[0], "/opt/chrome")
	testing.expect_value(t, headed[len(headed) - 1], "about:blank")
}

// [bridge] browser_headless defaults to true (no key, or no [bridge] table);
// only an explicit false launches headed.
@(test)
test_browser_headless_config_defaults_on :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	parent, perr := os.temp_directory(context.temp_allocator)
	if !testing.expect(t, perr == nil) do return
	dir, derr := os.make_directory_temp(parent, "ham-browser-headless-*", context.temp_allocator)
	if !testing.expect(t, derr == nil) do return
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/config.toml", dir)
	token_path := fmt.tprintf("%s/token", dir)
	if !testing.expect(t, os.write_entire_file_from_string(token_path, "fixture-token") == nil) do return
	args := []string{"ham-bridge", "--config", path, "--data-dir", dir, "--bridge-token-file", token_path}
	testing.expect(t, !Bridge_Config{}.browser_headed, "the zero value launches headless")
	Case :: struct {text: string, headless: bool}
	for c in ([?]Case{{"", true}, {"[bridge]\n", true}, {"[bridge]\nbrowser_headless = false\n", false}, {"[bridge]\nbrowser_headless = true\n", true}}) {
		if !testing.expect(t, os.write_entire_file(path, transmute([]byte)c.text) == nil) do return
		testing.expectf(t, !bridge_config_from_args(args).browser_headed == c.headless, "%q: want headless=%v", c.text, c.headless)
	}
}

// The bridge verifies its own browser launched with and without
// --enable-automation: getBrowserCommandLine with the flag, the
// SystemInfo.getInfo command line without it. A different profile is foreign
// either way.
@(test)
test_browser_identity_real_chromium :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	defer for _ in 0 ..< 50 { // A closing Chromium may still write to its profile.
		if os.remove_all(root) == nil && !os.exists(root) do break
		time.sleep(100 * time.Millisecond)
	}
	null, null_err := os.open("/dev/null", os.O_WRONLY)
	if !testing.expect(t, null_err == nil) do return
	defer os.close(null)
	for automation in ([?]bool{true, false}) {
		profile := fmt.tprintf("%s/profile-%v", root, automation)
		port := browser_private_port(profile, 0)
		args := make([dynamic]string, context.temp_allocator)
		append(&args, ..browser_launch_args(binary, profile, port))
		if automation do inject_at(&args, 1, "--enable-automation")
		process, start_err := os.process_start({command = args[:], stdout = null, stderr = null})
		if !testing.expect(t, start_err == nil) do return
		verified := false
		start := time.tick_now()
		for time.tick_since(start) < 15 * time.Second && !verified {
			if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
				httpc.websocket_close(&conn)
				verified = true
			} else {
				time.sleep(100 * time.Millisecond)
			}
		}
		testing.expectf(t, verified, "the bridge verifies its browser (--enable-automation: %v)", automation)
		_, other := stream_cdp_verified(port, fmt.tprintf("%s-other", profile))
		testing.expectf(t, other == .Foreign, "a profile-prefix is foreign (--enable-automation: %v): %v", automation, other)
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
			httpc.websocket_close(&conn)
		}
		if state, wait_err := os.process_wait(process, 5 * time.Second); wait_err != nil || !state.exited {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
		}
	}
}

// Headless Chromium says HeadlessChrome in its user agent; headed never does.
@(test)
test_browser_mode_from_user_agent :: proc(t: ^testing.T) {
	testing.expect_value(t, browser_mode_from_user_agent("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/131.0.0.0 Safari/537.36"), Browser_Mode.Headless)
	testing.expect_value(t, browser_mode_from_user_agent("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"), Browser_Mode.Headed)
	testing.expect_value(t, browser_mode_from_user_agent(""), Browser_Mode.Unknown)
}

// Sessions in this profile's browser count as users; ended, desktop, not yet
// attached and other-profile sessions do not. Agent CDP links always count.
@(test)
test_browser_shared_users :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	Case :: struct {cdp_port: u16, profile: string, ended, desktop: bool}
	cases := [?]Case{{4100, "/p", false, false}, {4100, "/p", true, false}, {0, "/p", false, false}, {4100, "/other", false, false}, {0, "", false, true}}
	fakes: [len(cases)]Browser_Session
	slots := make([dynamic]int, context.temp_allocator)
	sync.mutex_lock(&browser_mu)
	for i in 0 ..< len(browser_sessions) {
		if browser_sessions[i] != nil do continue
		if len(slots) == len(cases) do break
		c := cases[len(slots)]
		fakes[len(slots)] = {cdp_port = c.cdp_port, cdp_profile = c.profile, ended = c.ended, desktop = c.desktop}
		browser_sessions[i] = &fakes[len(slots)]
		append(&slots, i)
	}
	sync.mutex_unlock(&browser_mu)
	defer {
		sync.mutex_lock(&browser_mu)
		for i in slots do browser_sessions[i] = nil
		sync.mutex_unlock(&browser_mu)
	}
	if !testing.expect_value(t, len(slots), len(cases)) do return
	sessions, links := browser_shared_users("/p")
	testing.expect_value(t, sessions, 1)
	testing.expect_value(t, links, 0)
	sync.atomic_add(&browser_proxy_agent_link_count, 2)
	_, links = browser_shared_users("/p")
	sync.atomic_sub(&browser_proxy_agent_link_count, 2)
	testing.expect_value(t, links, 2)
}

@(test)
test_browser_report_sanitizes_url_and_title :: proc(t: ^testing.T) {
	testing.expect_value(t, browser_report_url("https://example.com/a?b"), "https://example.com/a?b")
	testing.expect_value(t, browser_report_url("data:text/html,<p>private page</p>"), "data:")
	testing.expect_value(t, browser_report_url(strings.concatenate({"https://example.com/", strings.repeat("a", 3000, context.temp_allocator)}, context.temp_allocator)), "https:")
	testing.expect_value(t, browser_report_url("ünicode"), "")
	testing.expect_value(t, browser_report_title("  Hello  "), "Hello")
	testing.expect_value(t, browser_report_title("Visible\nhidden"), "Visible")
	long := browser_report_title(strings.repeat("漢", 100, context.temp_allocator))
	testing.expect(t, len(long) <= contracts.BROWSER_MAX_TITLE_BYTES && contracts.browser_title_valid(long))
	testing.expect_value(t, browser_report_title("\xff"), "")
}

@(private = "file")
browser_test_event :: proc(raw: string) -> Browser_CDP_Message {
	m: Browser_CDP_Message
	_ = json.unmarshal_string(raw, &m, allocator = context.temp_allocator)
	return m
}

@(test)
test_browser_tab_state_from_cdp_events :: proc(t: ^testing.T) {
	tab: Browser_Tab_Live
	defer browser_tab_live_destroy(&tab)
	e := browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Target.targetInfoChanged","params":{"targetInfo":{"targetId":"T1","url":"https://a.test/","title":"A"}}}`))
	testing.expect(t, e.changed && tab.url == "https://a.test/" && tab.title == "A")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Target.targetInfoChanged","params":{"targetInfo":{"targetId":"T2","url":"https://b.test/","title":"B"}}}`))
	testing.expect(t, !e.changed && tab.url == "https://a.test/", "other tabs are ignored")

	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameStartedLoading","sessionId":"S1","params":{"frameId":"T1"}}`))
	testing.expect(t, e.changed && tab.loading && !e.refresh_history)
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameStartedLoading","sessionId":"S1","params":{"frameId":"child"}}`))
	testing.expect(t, !e.changed, "subframes do not change loading")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameStoppedLoading","sessionId":"S1","params":{"frameId":"T1"}}`))
	testing.expect(t, e.changed && !tab.loading && e.refresh_history)

	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameNavigated","sessionId":"S1","params":{"frame":{"id":"T1","url":"https://c.test/"}}}`))
	testing.expect(t, e.changed && e.refresh_history && tab.url == "https://c.test/")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameNavigated","sessionId":"S1","params":{"frame":{"id":"T1","parentId":"P","url":"https://iframe.test/"}}}`))
	testing.expect(t, !e.changed && tab.url == "https://c.test/")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.navigatedWithinDocument","sessionId":"S1","params":{"frameId":"T1","url":"https://c.test/#x"}}`))
	testing.expect(t, e.changed && e.refresh_history && tab.url == "https://c.test/#x")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Page.frameNavigated","sessionId":"S2","params":{"frame":{"id":"T1","url":"https://d.test/"}}}`))
	testing.expect(t, !e.changed, "events from another session are ignored")

	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Target.targetDestroyed","params":{"targetId":"T2"}}`))
	testing.expect_value(t, e.ended, "")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Target.targetDestroyed","params":{"targetId":"T1"}}`))
	testing.expect_value(t, e.ended, "tab_closed")
	e = browser_tab_apply_event(&tab, "T1", "S1", browser_test_event(`{"method":"Target.detachedFromTarget","params":{"sessionId":"S1"}}`))
	testing.expect_value(t, e.ended, "tab_closed")
}

@(test)
test_browser_history_navigation_targets :: proc(t: ^testing.T) {
	tab: Browser_Tab_Live
	defer browser_tab_live_destroy(&tab)
	testing.expect(t, !browser_tab_can_go_back(tab) && !browser_tab_can_go_forward(tab))
	testing.expect_value(t, browser_tab_history_target(tab, "back"), -1)
	entries := [?]Browser_History_Entry{{11, "https://a.test/", "A"}, {12, "https://b.test/", " B\n"}, {13, "https://c.test/", "C"}}
	testing.expect(t, browser_tab_apply_history(&tab, 1, entries[:]))
	testing.expect(t, browser_tab_can_go_back(tab) && browser_tab_can_go_forward(tab) && tab.url == "https://b.test/" && tab.title == "B")
	testing.expect_value(t, browser_tab_history_target(tab, "back"), 11)
	testing.expect_value(t, browser_tab_history_target(tab, "forward"), 13)
	testing.expect_value(t, browser_tab_history_target(tab, "reload"), -1)
	testing.expect(t, browser_tab_apply_history(&tab, 2, entries[:]))
	testing.expect(t, !browser_tab_can_go_forward(tab))
	testing.expect_value(t, browser_tab_history_target(tab, "forward"), -1)
	testing.expect(t, !browser_tab_apply_history(&tab, 2, entries[:]), "unchanged history reports no change")
	_ = browser_tab_apply_history(&tab, 7, entries[:])
	testing.expect(t, !browser_tab_can_go_back(tab) && !browser_tab_can_go_forward(tab), "an out-of-range index disables history")
}

// ---- Hub receive / drain -------------------------------------------------

@(private = "file")
browser_test_sent: [dynamic]string

@(private = "file")
browser_test_record :: proc(_: ^ws.Connection, message: contracts.Browser_Message) -> bool {
	encoded := contracts.browser_encode(message, runtime.heap_allocator())
	if encoded == nil do return false
	append(&browser_test_sent, string(encoded))
	return true
}

@(private = "file")
browser_test_owner :: proc(_: string) -> string { return "owner_1" }

@(private = "file")
browser_test_idle :: proc() {}

@(private = "file")
browser_test_start :: proc(_: ^Browser_Session) -> ^thread.Thread {
	return thread.create_and_start(browser_test_idle)
}

@(private = "file")
browser_test_reset :: proc() {
	sync.mutex_lock(&browser_mu)
	for &slot in browser_sessions {
		if slot == nil do continue
		if slot.worker != nil {
			thread.join(slot.worker)
			thread.destroy(slot.worker)
		}
		browser_session_free(slot)
		slot = nil
	}
	sync.mutex_unlock(&browser_mu)
	for s in browser_test_sent do delete(s, runtime.heap_allocator())
	delete(browser_test_sent)
	browser_test_sent = nil
}

@(private = "file")
browser_test_cmd :: proc(kind, payload: string) -> string {
	// fmt treats braces as format syntax, so concatenate.
	return strings.concatenate({`{"type":"`, kind, `","protocol_version":1,"payload":`, payload, "}"}, context.temp_allocator)
}

// Receive/drain share package globals; keep them in one test.
@(test)
test_browser_hub_receive_routes_and_drains :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu)
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer browser_test_reset()
	open := browser_test_cmd("browser_open", `{"session_id":"0123456789abcdef0123456789abcdef","command_id":"c1","owner":"owner_1","instance":"","url":"https://example.com/"}`)
	testing.expect(t, !browser_hub_receive(`{"type":"stream_attach"}`, browser_test_start, browser_test_owner), "non-browser text passes through")
	testing.expect(t, browser_hub_receive(`{"type":"browser_open","protocol_version":9}`, browser_test_start, browser_test_owner), "malformed browser_* is swallowed")

	wrong, _ := strings.replace_all(open, "owner_1", "owner_2", context.temp_allocator)
	testing.expect(t, browser_hub_receive(wrong, browser_test_start, browser_test_owner))
	testing.expect(t, browser_hub_receive(open, browser_test_start, browser_test_owner))
	testing.expect(t, browser_hub_receive(open, browser_test_start, browser_test_owner), "duplicate open")
	nav := browser_test_cmd("browser_navigate", `{"session_id":"0123456789abcdef0123456789abcdef","command_id":"c2","url":"https://example.org/"}`)
	testing.expect(t, browser_hub_receive(nav, browser_test_start, browser_test_owner))
	missing := browser_test_cmd("browser_history", `{"session_id":"ffffffffffffffffffffffffffffffff","command_id":"c3","action":"back"}`)
	testing.expect(t, browser_hub_receive(missing, browser_test_start, browser_test_owner))
	ack := browser_test_cmd("browser_frame_ack", `{"session_id":"0123456789abcdef0123456789abcdef","frame_seq":3}`)
	testing.expect(t, browser_hub_receive(ack, browser_test_start, browser_test_owner), "frame acks are accepted")

	sync.mutex_lock(&browser_mu)
	s := browser_find_locked(TEST_SESSION)
	queued := len(s.commands) if s != nil else -1
	sync.mutex_unlock(&browser_mu)
	testing.expect_value(t, queued, 2) // open + navigate, for the worker
	if s == nil do return

	browser_hub_drain(nil, browser_test_record)
	want := [?]string{
		`"command_id":"c1","ok":false,"code":"unauthorized"`,
		`"command_id":"c1","ok":false,"code":"duplicate"`,
		`"command_id":"c3","ok":false,"code":"not_found"`,
	}
	testing.expect_value(t, len(browser_test_sent), len(want))
	for w, i in want {
		if i < len(browser_test_sent) do testing.expect(t, strings.contains(browser_test_sent[i], w), browser_test_sent[i])
	}

	// A worker reports an opened tab, then state, then the end.
	sync.mutex_lock(&browser_mu)
	s.opened, s.announce_pending = true, true
	s.state = {s.id, strings.clone("https://example.com/", runtime.heap_allocator()), strings.clone("Example", runtime.heap_allocator()), false, true, false}
	s.state_dirty = true
	append(&s.results, contracts.Browser_Command_Result{s.id, strings.clone("c1", runtime.heap_allocator()), true, ""})
	sync.mutex_unlock(&browser_mu)
	browser_hub_drain(nil, browser_test_record)
	testing.expect_value(t, len(browser_test_sent), 6)
	if len(browser_test_sent) == 6 {
		testing.expect(t, strings.contains(browser_test_sent[3], `"type":"browser_command_result"`) && strings.contains(browser_test_sent[3], `"ok":true`))
		testing.expect(t, strings.contains(browser_test_sent[4], `"type":"browser_session_announce"`) && strings.contains(browser_test_sent[4], `"owner":"owner_1"`))
		testing.expect(t, strings.contains(browser_test_sent[5], `"type":"browser_tab_state"`) && strings.contains(browser_test_sent[5], `"can_go_back":true`))
	}
	browser_hub_drain(nil, browser_test_record)
	testing.expect_value(t, len(browser_test_sent), 6) // Nothing new.

	// Reconnect re-announces and resends tab state, then control state.
	browser_connection(false)
	browser_connection(true)
	browser_hub_drain(nil, browser_test_record)
	testing.expect_value(t, len(browser_test_sent), 9)
	if len(browser_test_sent) == 9 {
		testing.expect(t, strings.contains(browser_test_sent[6], `"type":"browser_session_announce"`))
		testing.expect(t, strings.contains(browser_test_sent[7], `"type":"browser_tab_state"`))
		testing.expect(t, strings.contains(browser_test_sent[8], `"type":"browser_control_state"`))
	}

	sync.mutex_lock(&browser_mu)
	s.ended, s.end_reason = true, "tab_closed"
	worker := s.worker
	sync.mutex_unlock(&browser_mu)
	thread.join(worker)
	browser_hub_drain(nil, browser_test_record)
	testing.expect_value(t, len(browser_test_sent), 10)
	if len(browser_test_sent) == 10 do testing.expect(t, strings.contains(browser_test_sent[9], `"reason":"tab_closed"`))
	sync.mutex_lock(&browser_mu)
	testing.expect(t, browser_find_locked(TEST_SESSION) == nil, "ended session is freed after its end is sent")
	sync.mutex_unlock(&browser_mu)
	after := browser_test_cmd("browser_close", `{"session_id":"0123456789abcdef0123456789abcdef","command_id":"c9"}`)
	testing.expect(t, browser_hub_receive(after, browser_test_start, browser_test_owner))
	browser_hub_drain(nil, browser_test_record)
	testing.expect(t, len(browser_test_sent) == 11 && strings.contains(browser_test_sent[10], `"code":"not_found"`))

	browser_frames_test_hub_pacing(t)
}

// ---- Real Chromium (opt-in: HEIMDALL_TEST_CHROMIUM=/path/to/chrome) ------

@(private = "file")
browser_test_wait_for :: proc(s: ^Browser_Session, pred: proc(s: ^Browser_Session) -> bool, timeout := 10 * time.Second) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		sync.mutex_lock(&browser_mu)
		ok := pred(s)
		sync.mutex_unlock(&browser_mu)
		if ok do return true
		time.sleep(20 * time.Millisecond)
	}
	return false
}

@(private = "file")
browser_test_result :: proc(s: ^Browser_Session, command_id: string) -> (found, ok: bool, code: string) {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	for r, i in s.results {
		if r.command_id != command_id do continue
		found, ok, code = true, r.ok, r.code
		delete(r.command_id, runtime.heap_allocator())
		ordered_remove(&s.results, i)
		return
	}
	return
}

@(private = "file")
browser_test_await_result :: proc(s: ^Browser_Session, command_id: string) -> (ok: bool, code: string) {
	start := time.tick_now()
	for time.tick_since(start) < 15 * time.Second {
		found: bool
		found, ok, code = browser_test_result(s, command_id)
		if found do return
		time.sleep(20 * time.Millisecond)
	}
	return false, "timeout"
}

@(private = "file")
browser_test_enqueue :: proc(s: ^Browser_Session, command_id, action, url: string) {
	sync.mutex_lock(&browser_mu)
	append(&s.commands, Browser_Command{strings.clone(command_id, runtime.heap_allocator()), action, strings.clone(url, runtime.heap_allocator())})
	sync.mutex_unlock(&browser_mu)
}

// [bridge] browser_headless is honored for a browser that is already running
// (REQ-BH-1..3): browser_ensure reuses one in the configured mode, keeps one
// in the other mode while a shared session or an agent CDP connection uses it,
// and otherwise closes it and relaunches it in the configured mode. The
// headed half needs a display (DISPLAY or WAYLAND_DISPLAY) and opens a window.
@(test)
test_browser_ensure_relaunches_in_configured_mode_real_chromium :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	sync.mutex_lock(&browser_test_registry_mu) // One real browser at a time.
	defer sync.mutex_unlock(&browser_test_registry_mu)
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	port := browser_private_port(profile, 0)
	defer {
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = browser_close_verified(&conn, port, profile)
		}
		for _ in 0 ..< 50 { // A closing Chromium may still write to its profile.
			if os.remove_all(root) == nil && !os.exists(root) do break
			time.sleep(100 * time.Millisecond)
		}
	}
	ensure_mode :: proc(t: ^testing.T, profile, binary: string, port: u16, headless: bool) -> Browser_Mode {
		conn, ensured, problem, used := browser_ensure(profile, port, binary, headless = headless)
		if !testing.expectf(t, ensured == .Ready, "ensure (headless=%v): %v %s", headless, ensured, problem) do return .Unknown
		defer httpc.websocket_close(&conn)
		testing.expect_value(t, used, port)
		return browser_mode(&conn)
	}

	testing.expect_value(t, ensure_mode(t, profile, binary, port, true), Browser_Mode.Headless)
	testing.expect_value(t, ensure_mode(t, profile, binary, port, true), Browser_Mode.Headless) // Same mode: reused.

	// In use by a shared session: kept in its mode.
	fake := Browser_Session{cdp_port = port, cdp_profile = profile}
	slot := -1
	sync.mutex_lock(&browser_mu)
	for i in 0 ..< len(browser_sessions) {
		if browser_sessions[i] != nil do continue
		browser_sessions[i], slot = &fake, i
		break
	}
	sync.mutex_unlock(&browser_mu)
	if !testing.expect(t, slot >= 0, "a free session slot") do return
	testing.expect_value(t, ensure_mode(t, profile, binary, port, false), Browser_Mode.Headless)
	sync.mutex_lock(&browser_mu)
	browser_sessions[slot] = nil
	sync.mutex_unlock(&browser_mu)

	// In use by an agent's CDP connection through the proxy: kept too.
	sync.atomic_add(&browser_proxy_agent_link_count, 1)
	testing.expect_value(t, ensure_mode(t, profile, binary, port, false), Browser_Mode.Headless)
	sync.atomic_sub(&browser_proxy_agent_link_count, 1)

	if os.get_env("DISPLAY", context.temp_allocator) == "" && os.get_env("WAYLAND_DISPLAY", context.temp_allocator) == "" do return
	// Unused: relaunched headed, then headless again.
	testing.expect_value(t, ensure_mode(t, profile, binary, port, false), Browser_Mode.Headed)
	testing.expect_value(t, ensure_mode(t, profile, binary, port, false), Browser_Mode.Headed)
	testing.expect_value(t, ensure_mode(t, profile, binary, port, true), Browser_Mode.Headless)
}

@(test)
test_browser_session_real_chromium :: proc(t: ^testing.T) {
	binary := os.get_env("HEIMDALL_TEST_CHROMIUM", context.temp_allocator)
	if binary == "" do return
	sync.mutex_lock(&browser_test_registry_mu) // One real browser at a time.
	defer sync.mutex_unlock(&browser_test_registry_mu)
	root, root_err := bridge_browser_test_root()
	if !testing.expect(t, root_err == nil) do return
	profile := fmt.tprintf("%s/profile", root)
	port := stream_profile_port(profile, 0)
	defer {
		// Close the launched browser before removing its profile.
		if conn, identity := stream_cdp_verified(port, profile); identity == .Verified {
			_ = stream_cdp_command(&conn, 99, "", "Browser.close", struct {}{})
			httpc.websocket_close(&conn)
			start := time.tick_now()
			for time.tick_since(start) < 5 * time.Second {
				if _, again := stream_cdp_verified(port, profile); again == .Absent do break
				time.sleep(50 * time.Millisecond)
			}
		}
		_ = os.remove_all(root)
		delete(root)
	}
	page_a := fmt.tprintf("%s/a.html", root)
	page_b := fmt.tprintf("%s/b.html", root)
	testing.expect(t, os.write_entire_file(page_a, transmute([]byte)string(`<!doctype html><title>Page A</title><p>A`)) == nil)
	testing.expect(t, os.write_entire_file(page_b, transmute([]byte)string(`<!doctype html><title>Page B</title><p>B`)) == nil)

	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.profile, s.port, s.binary = profile, port, binary
	browser_test_enqueue(s, "open", "open", fmt.tprintf("file://%s", page_a))
	worker := thread.create_and_start_with_data(s, browser_session_worker)
	defer {
		thread.join(worker)
		thread.destroy(worker)
		s.profile, s.binary = "", ""
		browser_session_free(s)
	}

	ok, code := browser_test_await_result(s, "open")
	if !testing.expectf(t, ok, "open failed: %s", code) do return
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool {
		return s.state.title == "Page A" && !s.state.loading && strings.has_suffix(s.state.url, "/a.html")
	}), "tab state for page A")

	browser_test_enqueue(s, "nav", "navigate", fmt.tprintf("file://%s", page_b))
	ok, code = browser_test_await_result(s, "nav")
	testing.expectf(t, ok, "navigate: %s", code)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool {
		return s.state.title == "Page B" && s.state.can_go_back && !s.state.can_go_forward
	}), "tab state for page B with history")

	browser_test_enqueue(s, "back", "back", "")
	ok, code = browser_test_await_result(s, "back")
	testing.expectf(t, ok, "back: %s", code)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool {
		return s.state.title == "Page A" && s.state.can_go_forward && !s.state.can_go_back
	}), "back to page A, the first history entry")

	browser_test_enqueue(s, "back2", "back", "")
	ok, code = browser_test_await_result(s, "back2")
	testing.expect(t, !ok && code == "no_history", code)

	browser_test_enqueue(s, "fwd", "forward", "")
	ok, code = browser_test_await_result(s, "fwd")
	testing.expectf(t, ok, "forward: %s", code)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool { return s.state.title == "Page B" }), "forward to page B")

	browser_test_enqueue(s, "reload", "reload", "")
	ok, code = browser_test_await_result(s, "reload")
	testing.expectf(t, ok, "reload: %s", code)

	// Screencast: pacing, adaptive quality and detach (browser_frames_test.odin).
	page_anim := fmt.tprintf("%s/anim.html", root)
	testing.expect(t, os.write_entire_file(page_anim, transmute([]byte)string(`<!doctype html><title>Anim</title><style>div{width:200px;height:200px;background:#c33;animation:m 1s linear infinite alternate}@keyframes m{to{transform:translateX(800px)}}</style><div></div>`)) == nil)
	// Repaints once without scrolling, shortly after the page has settled.
	page_repaint := fmt.tprintf("%s/repaint.html", root)
	testing.expect(t, os.write_entire_file(page_repaint, transmute([]byte)string(`<!doctype html><title>Repaint</title><body style="background:#fff"><p>box</p><script>setTimeout(function(){document.body.style.background='#3a6'},900)</script>`)) == nil)
	browser_frames_test_real_chromium(t, s, fmt.tprintf("file://%s", page_anim), fmt.tprintf("file://%s", page_repaint))
	ok, code = browser_test_await_result(s, "anim")
	testing.expectf(t, ok, "navigate to the animated page: %s", code)
	ok, code = browser_test_await_result(s, "repaint")
	testing.expectf(t, ok, "navigate to the repainting page: %s", code)


	browser_test_enqueue(s, "close", "close", "")
	ok, code = browser_test_await_result(s, "close")
	testing.expectf(t, ok, "close: %s", code)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool { return s.ended }), "session ends after close")
	testing.expect_value(t, s.end_reason, "closed")

	browser_test_adopted_tab_stays_open(t, profile, port, binary, page_a)
	browser_test_error_exit_closes_tab(t, profile, port, binary, page_a)
}

// Sends one raw CDP request and waits up to 10 seconds for its reply.
@(private = "file")
browser_test_cdp_call :: proc(conn: ^httpc.WebSocket, id: int, raw: string) -> (Browser_CDP_Message, bool) {
	if !stream_cdp_send(conn, raw) do return {}, false
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		complete, ok := stream_cdp_read(conn, &buf)
		if !ok do return {}, false
		if !complete { time.sleep(5 * time.Millisecond); continue }
		reply: Browser_CDP_Message
		if json.unmarshal(buf[:], &reply, allocator = context.temp_allocator) == nil && reply.id == id do return reply, reply.error.code == 0
		clear(&buf)
	}
	return {}, false
}

// An agent's own tab shared with `ham-ctl stream share` is adopted: the
// session attaches to it, reports its state, and ending the session (the
// share's stop) leaves the tab open.
@(private = "file")
browser_test_adopted_tab_stays_open :: proc(t: ^testing.T, profile: string, port: u16, binary, page: string) {
	conn, identity := stream_cdp_verified(port, profile)
	if !testing.expect(t, identity == .Verified, "browser for the adopted tab") do return
	defer httpc.websocket_close(&conn)
	created, created_ok := browser_test_cdp_call(&conn, 70, strings.concatenate({`{"id":70,"method":"Target.createTarget","params":{"url":"file://`, page, `"}}`}, context.temp_allocator))
	if !testing.expect(t, created_ok && stream_cdp_target_valid(created.result.targetId), "agent tab created") do return
	target := strings.clone(created.result.targetId, context.temp_allocator)
	defer { _, _ = browser_test_cdp_call(&conn, 71, strings.concatenate({`{"id":71,"method":"Target.closeTarget","params":{"targetId":"`, target, `"}}`}, context.temp_allocator)) }
	before := browser_test_page_count(profile, port)

	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.instance = strings.clone("inst_agent", runtime.heap_allocator())
	s.state.session_id = s.id
	s.target = strings.clone(target, runtime.heap_allocator())
	s.adopted, s.run_count = true, 1
	s.profile, s.port, s.binary = profile, port, binary
	worker := thread.create_and_start_with_data(s, browser_session_worker)
	defer {
		thread.join(worker)
		thread.destroy(worker)
		s.profile, s.binary = "", ""
		browser_session_free(s)
	}
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool { return s.opened }), "adopted tab attaches")
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool {
		return s.state.title == "Page A" && strings.has_suffix(s.state.url, "/a.html")
	}), "adopted tab reports its state")
	testing.expect_value(t, len(s.results), 0) // No Hub command, so no result.

	sync.mutex_lock(&browser_mu)
	browser_share_end_locked(s, "closed")
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool { return s.ended }), "the share ends")
	testing.expect_value(t, s.end_reason, "closed")
	testing.expect_value(t, browser_test_page_count(profile, port), before) // The agent keeps its tab.
}

@(private = "file")
// The browser's page count, or -1 when it cannot be read. The CDP helpers use
// sub-second timeouts, which a busy browser (a page loading, a screencast)
// can miss, so the count is read up to three times.
browser_test_page_count :: proc(profile: string, port: u16) -> int {
	for attempt in 0..<3 {
		if attempt > 0 do time.sleep(200 * time.Millisecond)
		conn, identity := stream_cdp_verified(port, profile)
		if identity != .Verified do continue
		tabs, ok := stream_cdp_tabs(&conn)
		httpc.websocket_close(&conn)
		if ok do return len(tabs)
	}
	return -1
}

// A session that fails after its tab exists must close the tab. An event
// larger than the CDP read cap (a ~2 MB URL) breaks the session connection,
// so this also covers closing over a fresh connection.
@(private = "file")
browser_test_error_exit_closes_tab :: proc(t: ^testing.T, profile: string, port: u16, binary, page: string) {
	before := browser_test_page_count(profile, port)
	if !testing.expect(t, before >= 0, "page count before") do return
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.profile, s.port, s.binary = profile, port, binary
	browser_test_enqueue(s, "open2", "open", fmt.tprintf("file://%s", page))
	worker := thread.create_and_start_with_data(s, browser_session_worker)
	defer {
		thread.join(worker)
		thread.destroy(worker)
		browser_session_free(s)
	}
	ok, code := browser_test_await_result(s, "open2")
	if !testing.expectf(t, ok, "second open failed: %s", code) do return
	testing.expect_value(t, browser_test_page_count(profile, port), before + 1)
	huge := strings.concatenate({"data:text/html,", strings.repeat("a", 2_050_000, context.temp_allocator)}, context.temp_allocator)
	browser_test_enqueue(s, "huge", "navigate", huge)
	testing.expect(t, browser_test_wait_for(s, proc(s: ^Browser_Session) -> bool { return s.ended }, 20 * time.Second), "session ends on the oversize event")
	testing.expect(t, s.end_reason != "closed" && s.end_reason != "tab_closed", s.end_reason)
	testing.expect_value(t, browser_test_page_count(profile, port), before)
}
