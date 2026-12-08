package main

// Live shared-browser binary configuration (REQ-BRW-CFG-1). The Hub relays
// `browser_config` on the bridge-control lane: a read reports the configured
// [bridge].browser_binary and what browser_binary_resolve finds; a write
// validates the path first, then rewrites only that key in config.toml and the
// in-memory value the next browser launch reads. A running Chromium is left
// alone; the new binary applies the next time the shared browser starts.
import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import cfg_lib "odin_test:lib/config"
import ws "odin_test:lib/ws"

BROWSER_BINARY_MAX_LEN :: 4096

@(private = "file")
browser_binary_mu: sync.Mutex
@(private = "file")
browser_binary_live: string // Heap-owned; guarded by browser_binary_mu.

// The configured [bridge].browser_binary as of the last start or save ("" =
// auto-detect). Read by browser_session.odin and browser_cdp_proxy.odin.
bridge_browser_binary_get :: proc(allocator := context.allocator) -> string {
	sync.mutex_lock(&browser_binary_mu)
	defer sync.mutex_unlock(&browser_binary_mu)
	return strings.clone(browser_binary_live, allocator)
}

bridge_browser_binary_set :: proc(path: string) {
	owned := strings.clone(path, runtime.heap_allocator())
	sync.mutex_lock(&browser_binary_mu)
	previous := browser_binary_live
	browser_binary_live = owned
	sync.mutex_unlock(&browser_binary_mu)
	delete(previous, runtime.heap_allocator())
}

// Sets or removes browser_binary under [bridge], preserving every other
// section, key and comment (as bridge_auto_update_config_text does). An empty
// browser_binary removes the key so auto-detection resumes.
bridge_browser_config_text :: proc(text: string, browser_binary: string) -> string {
	b := strings.builder_make(allocator = context.temp_allocator)
	line_value := ""
	if browser_binary != "" {
		vb := strings.builder_make(allocator = context.temp_allocator)
		bridge_config_write_assignment(&vb, "browser_binary", browser_binary)
		strings.write_byte(&vb, '\n')
		line_value = strings.to_string(vb)
	}
	inside, seen := false, false
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		trim := strings.trim_space(cfg_lib.strip_comment(line))
		if strings.has_prefix(trim, "[") {
			if inside && !seen {strings.write_string(&b, line_value); seen = true}
			inside = trim == "[bridge]"
		}
		if inside && bridge_config_line_key(trim) == "browser_binary" {
			if !seen do strings.write_string(&b, line_value)
			seen = true
			continue
		}
		strings.write_string(&b, line); strings.write_byte(&b, '\n')
	}
	// Leaving [bridge] writes the line, so an unseen key here means the file
	// ends inside [bridge] or has no [bridge] table yet.
	if !seen && line_value != "" {
		if !inside do strings.write_string(&b, "\n[bridge]\n")
		strings.write_string(&b, line_value)
	}
	return strings.to_string(b)
}

// Rejects values that could not round-trip through config.toml or that are
// clearly not a path. Returns "" when the (already trimmed) value is acceptable.
bridge_browser_binary_invalid :: proc(value: string) -> string {
	if len(value) > BROWSER_BINARY_MAX_LEN do return "browser binary path is too long"
	for ch in value {
		if ch < 0x20 || ch == 0x7f do return "browser binary path must not contain control characters"
	}
	return ""
}

Browser_Config_Result :: struct {
	type, command_id: string,
	ok: bool,
	error: string,
	configured_binary, resolved_binary: string,
	available: bool,
	source: string, // "configured" | "auto" | "none"
	problem: string,
}

// Reports the live state; on write, validates and saves first. All strings in
// the result are temp-allocated.
bridge_browser_config_apply :: proc(config_path: string, write: bool, requested: string) -> Browser_Config_Result {
	result := Browser_Config_Result{type = "browser_config_result", ok = true}
	if write {
		value := strings.trim_space(requested)
		if problem := bridge_browser_binary_invalid(value); problem != "" {
			result.ok, result.error = false, problem
		} else if value != "" && !browser_file_exists(bridge_expand_home_temp(value)) {
			result.ok, result.error = false, "browser binary path does not exist or is not a file"
		} else {
			bytes, read_err := os.read_entire_file(config_path, context.temp_allocator)
			if read_err != nil {
				result.ok, result.error = false, "bridge config.toml could not be read"
			} else if !bridge_retry_atomic_write(config_path, transmute([]byte)bridge_browser_config_text(string(bytes), value)) {
				result.ok, result.error = false, "bridge config.toml could not be saved"
			} else {
				bridge_browser_binary_set(value)
			}
		}
	}
	result.configured_binary = bridge_browser_binary_get(context.temp_allocator)
	platform := browser_platform_current(context.temp_allocator)
	result.resolved_binary, result.problem = browser_binary_resolve(result.configured_binary, platform, allocator = context.temp_allocator)
	result.available = result.resolved_binary != ""
	switch {
	case !result.available: result.source = "none"
	case result.configured_binary != "": result.source = "configured"
	case: result.source = "auto"
	}
	return result
}

@(private = "file")
bridge_expand_home_temp :: proc(path: string) -> string {
	expanded := bridge_expand_home(path)
	if raw_data(expanded) == raw_data(path) do return path
	defer delete(expanded)
	return strings.clone(expanded, context.temp_allocator)
}

bridge_browser_handle_config :: proc(conn: ^ws.Connection, text: string) {
	id := extract_json_string(text, "command_id", "", context.temp_allocator)
	write := extract_json_bool(text, "write", false)
	// Reading the state is open; saving a path the shared browser will run needs the
	// user's seal (kind browser_config, session = this bridge), and the path comes
	// from the seal only.
	requested := ""
	if write {
		params, _, why := bridge_sealed_op_from_frame(text, "browser_config", bridge_config.daemon_id)
		value, has_value := sealed_text(params, "browser_binary")
		if params == nil || !has_value {
			if why == "" do why = "unauthorized: malformed sealed request"
			refused := Browser_Config_Result{type = "browser_config_result", command_id = id, ok = false, error = why}
			data, _ := json.marshal(refused, allocator = context.temp_allocator)
			_ = bridge_hub_send(conn, string(data))
			return
		}
		requested = value
	}
	raw_path := cfg_lib.config_path_from_args(os.args)
	path := cfg_lib.expand_home(raw_path)
	defer if raw_data(path) != raw_data(raw_path) do delete(path) // expand_home returns other paths as-is.
	result := bridge_browser_config_apply(path, write, requested)
	result.command_id = id
	data, _ := json.marshal(result, allocator = context.temp_allocator)
	_ = bridge_hub_send(conn, string(data))
}
