package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import cfg_lib "odin_test:lib/config"

// REQ-BRW-CFG-1b: only [bridge].browser_binary changes; other sections, keys and
// comments survive, and the written value parses back to the exact path.
@(test)
test_browser_config_text_sets_and_clears_only_bridge_key :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {original, binary: string}
	for c in ([]Case{
		{"[daemon]\ndaemon_id = \"account-a\" # keep me\n", "/opt/chrome/chrome"},
		{"# top comment\n[bridge]\nfs_root = \"/work\"\nbrowser_binary = \"/old\" # old\n[wrapper]\ndaemon_url = \"https://example.test\"\nbrowser_binary = \"/not-bridge\"\n", "/usr/bin/chromium"},
		{"[bridge] # heading comment\nauto_update_enabled = false\n", `C:\Program Files\Google\Chrome\Application\chrome.exe`},
		{"[bridge]\nbrowser_binary = \"/old\"\n", `/path with "quotes"/chrome`},
	}) {
		updated := bridge_browser_config_text(c.original, c.binary)
		cfg: cfg_lib.Config
		cfg_lib.parse_config(updated, &cfg)
		testing.expect_value(t, cfg.bridge.browser_binary, c.binary)
		testing.expect_value(t, strings.count(updated, "[bridge]"), 1)
		testing.expect_value(t, strings.count(updated, "browser_binary"), strings.count(c.original, "[wrapper]") + 1)
		if strings.contains(c.original, "# keep me") do testing.expect(t, strings.contains(updated, "daemon_id = \"account-a\" # keep me"))
		if strings.contains(c.original, "fs_root") {
			testing.expect_value(t, cfg.bridge.fs_root, "/work")
			testing.expect_value(t, cfg.wrapper.daemon_url, "https://example.test")
			testing.expect(t, strings.contains(updated, "# top comment\n"))
			testing.expect(t, strings.contains(updated, "[wrapper]\ndaemon_url = \"https://example.test\"\nbrowser_binary = \"/not-bridge\"\n"), "other tables keep their own keys")
		}
		if strings.contains(c.original, "auto_update_enabled") do testing.expect(t, cfg.bridge.auto_update_configured && !cfg.bridge.auto_update_enabled)

		cleared := bridge_browser_config_text(updated, "")
		cleared_cfg: cfg_lib.Config
		cfg_lib.parse_config(cleared, &cleared_cfg)
		testing.expect_value(t, cleared_cfg.bridge.browser_binary, "")
		testing.expect_value(t, strings.count(cleared, "browser_binary"), strings.count(c.original, "[wrapper]"))
		if strings.contains(c.original, "fs_root") do testing.expect_value(t, cleared_cfg.bridge.fs_root, "/work")
	}
	// Clearing a file that never set the key leaves it byte-for-byte alone.
	untouched := "[daemon]\ndaemon_id = \"a\"\n\n[bridge]\nfs_root = \"/w\"\n"
	testing.expect_value(t, bridge_browser_config_text(untouched, ""), untouched)
}

@(private = "file")
browser_config_fixture :: proc(t: ^testing.T, tag: string) -> (dir, config, binary: string) {
	dir = fmt.tprintf("%s/browser-config-%s-%d", os.temp_dir(context.temp_allocator), tag, time.to_unix_nanoseconds(time.now()))
	_ = bridge_make_directory_all(dir)
	config = fmt.tprintf("%s/config.toml", dir)
	testing.expect(t, os.write_entire_file(config, transmute([]byte)string("[daemon]\ndaemon_id = \"d\"\n\n[bridge]\nfs_root = \"/w\" # root\n")) == nil)
	binary = fmt.tprintf("%s/chrome", dir)
	testing.expect(t, os.write_entire_file(binary, transmute([]byte)string("#!/bin/sh\n")) == nil)
	return
}

@(private = "file")
browser_config_read :: proc(path: string) -> string {
	bytes, _ := os.read_entire_file(path, context.temp_allocator)
	return string(bytes)
}

// REQ-BRW-CFG-1a/1b: refusals touch neither config.toml nor the live value; a
// valid save updates both; clearing restores auto-detection. One test owns the
// process-wide live value so parallel tests cannot interleave with it.
@(test)
test_browser_config_apply_validates_then_saves_live :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // parse_config allocates its strings.
	dir, config, binary := browser_config_fixture(t, "apply")
	defer os.remove_all(dir)
	original_live := bridge_browser_binary_get(context.temp_allocator)
	defer bridge_browser_binary_set(original_live)
	bridge_browser_binary_set("")
	before := browser_config_read(config)

	refusals := []struct {value, message: string}{
		{fmt.tprintf("%s/missing-chrome", dir), "browser binary path does not exist or is not a file"},
		{dir, "browser binary path does not exist or is not a file"}, // A directory is not a binary.
		{"/opt/chrome\nbrowser_binary = \"/evil\"", "browser binary path must not contain control characters"},
		{strings.repeat("a", BROWSER_BINARY_MAX_LEN + 1, context.temp_allocator), "browser binary path is too long"},
	}
	for refusal in refusals {
		result := bridge_browser_config_apply(config, true, refusal.value)
		testing.expect(t, !result.ok)
		testing.expect_value(t, result.error, refusal.message)
		testing.expect_value(t, result.type, "browser_config_result")
		testing.expect_value(t, result.configured_binary, "")
		testing.expect(t, result.source != "configured")
		testing.expect_value(t, browser_config_read(config), before)
		testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), "")
	}

	saved := bridge_browser_config_apply(config, true, fmt.tprintf("  %s  ", binary))
	testing.expect(t, saved.ok)
	testing.expect_value(t, saved.error, "")
	testing.expect_value(t, saved.configured_binary, binary)
	testing.expect_value(t, saved.resolved_binary, binary)
	testing.expect(t, saved.available)
	testing.expect_value(t, saved.source, "configured")
	testing.expect_value(t, saved.problem, "")
	testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), binary)
	written: cfg_lib.Config
	cfg_lib.parse_config(browser_config_read(config), &written)
	testing.expect_value(t, written.bridge.browser_binary, binary)
	testing.expect_value(t, written.daemon.daemon_id, "d")
	testing.expect(t, strings.contains(browser_config_read(config), "fs_root = \"/w\" # root\n"))

	// A read reports the live state without writing.
	read := bridge_browser_config_apply(config, false, "/ignored")
	testing.expect(t, read.ok)
	testing.expect_value(t, read.configured_binary, binary)

	// A later refusal reports the still-current configuration.
	refused := bridge_browser_config_apply(config, true, fmt.tprintf("%s/gone", dir))
	testing.expect(t, !refused.ok)
	testing.expect_value(t, refused.configured_binary, binary)
	testing.expect_value(t, refused.source, "configured")

	cleared := bridge_browser_config_apply(config, true, "")
	testing.expect(t, cleared.ok)
	testing.expect_value(t, cleared.configured_binary, "")
	testing.expect(t, cleared.source == "auto" || cleared.source == "none")
	testing.expect_value(t, cleared.available, cleared.source == "auto")
	testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), "")
	testing.expect(t, !strings.contains(browser_config_read(config), "browser_binary"))

	// The result encodes to the pinned browser_config_result contract.
	data, err := json.marshal(saved, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	for field in ([]string{`"type":"browser_config_result"`, `"command_id":""`, `"ok":true`, `"error":""`, `"configured_binary":`, `"resolved_binary":`, `"available":true`, `"source":"configured"`, `"problem":""`}) {
		testing.expectf(t, strings.contains(string(data), field), "missing %s in %s", field, string(data))
	}

	// A missing config.toml is reported, not created.
	missing := bridge_browser_config_apply(fmt.tprintf("%s/absent/config.toml", dir), true, binary)
	testing.expect(t, !missing.ok)
	testing.expect_value(t, missing.error, "bridge config.toml could not be read")
	testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), "")
}
