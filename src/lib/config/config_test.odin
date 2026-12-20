package config

import "core:testing"

// REQ-BRW-5a: config.toml string values follow TOML quoting. A Windows bridge
// writes data_dir as an escaped basic string (bridgesvc.default_config_toml);
// reading it back with the backslashes still doubled gave an empty path segment
// and the shared browser profile resolved to "" (browser_unavailable).

@(test)
test_parse_string_quoting :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {raw, want: string}
	cases := [?]Case{
		{`"C:\\Users\\me\\AppData\\Local\\heimdall"`, `C:\Users\me\AppData\Local\heimdall`},
		{`"C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"`, `C:\Program Files\Google\Chrome\Application\chrome.exe`},
		{`'C:\Users\me\AppData\Local\heimdall'`, `C:\Users\me\AppData\Local\heimdall`},
		{`'say \"hi\" \\ verbatim'`, `say \"hi\" \\ verbatim`},
		{`"C:/Users/me/AppData/Local/heimdall"`, `C:/Users/me/AppData/Local/heimdall`},
		{`"/home/me/.local/share/heimdall"`, `/home/me/.local/share/heimdall`},
		{`"say \"hi\""`, `say "hi"`},
		{`"trailing \\"`, `trailing \`},
		{`"unknown \d escape"`, `unknown \d escape`},
		{`  "padded"  `, `padded`},
		{`plain-value`, `plain-value`},
		{`C:\Users\me`, `C:\Users\me`},
		{`""`, ``},
		{`''`, ``},
		{`"`, `"`},
	}
	for c in cases do testing.expectf(t, parse_string(c.raw) == c.want, "parse_string(%s) = %q, want %q", c.raw, parse_string(c.raw), c.want)
}

// [bridge] browser_headless is headless unless explicitly false; only a
// present key overrides the bridge default (true).
@(test)
test_parse_config_browser_headless :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := default_config()
	parse_config("[bridge]\nbrowser_binary = \"/usr/bin/chromium\"\n", &cfg)
	testing.expect(t, !cfg.bridge.browser_headless_configured, "absent key: the default applies")

	cfg = default_config()
	parse_config("[bridge]\nbrowser_headless = false\n", &cfg)
	testing.expect(t, cfg.bridge.browser_headless_configured)
	testing.expect(t, !cfg.bridge.browser_headless, "false launches headed")

	cfg = default_config()
	parse_config("[bridge]\nbrowser_headless = true\n", &cfg)
	testing.expect(t, cfg.bridge.browser_headless_configured && cfg.bridge.browser_headless)
}

@(test)
test_parse_config_windows_paths :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	content := `[daemon]
daemon_url = "http://127.0.0.1:49322"
data_dir = "C:\\Users\\me\\AppData\\Local\\heimdall"

[bridge]
browser_binary = "C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe"
`
	cfg := default_config()
	parse_config(content, &cfg)
	testing.expect_value(t, cfg.daemon.data_dir, `C:\Users\me\AppData\Local\heimdall`)
	testing.expect_value(t, cfg.bridge.browser_binary, `C:\Program Files\Google\Chrome\Application\chrome.exe`)

	literal := `[daemon]
data_dir = 'C:\Users\me\heimdall'

[bridge]
browser_binary = 'C:/Program Files/Google/Chrome/Application/chrome.exe'
`
	cfg = default_config()
	parse_config(literal, &cfg)
	testing.expect_value(t, cfg.daemon.data_dir, `C:\Users\me\heimdall`)
	testing.expect_value(t, cfg.bridge.browser_binary, `C:/Program Files/Google/Chrome/Application/chrome.exe`)
}

@(test)
test_parse_config_model_pricing_refresh :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := default_config()
	testing.expect(t, !cfg.bridge.model_pricing_refresh_enabled) // opt-in
	parse_config("[bridge]\nmodel_pricing_refresh_enabled = true\n", &cfg)
	testing.expect(t, cfg.bridge.model_pricing_refresh_enabled)
}

// [bridge] sandbox_runtime (REQ-SBX-APL-1): absent = "" (the bridge reads it as auto).
@(test)
test_parse_config_sandbox_runtime :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cfg := default_config()
	parse_config("[bridge]\nsandbox_model_oauth = true\n", &cfg)
	testing.expect_value(t, cfg.bridge.sandbox_runtime, "")
	cfg = default_config()
	parse_config("[bridge]\nsandbox_runtime = \"apple\"\n", &cfg)
	testing.expect_value(t, cfg.bridge.sandbox_runtime, "apple")
}
