#+build !windows
package main

// Sandbox model credential from the provider's existing HOST LOGIN
// (docs/specs/sandboxed-agents.md §5.6, user decision 2026-12-19): a box uses
// whatever login the provider CLI already has on this host, with no API key,
// env token or extra setup. Descriptor data (contracts.Provider_Sandbox_Host_Login)
// says where the login lives, so there is no provider-name branching here.
//
// The bridge only READS the login: macOS Keychain item first (via
// /usr/bin/security, which the CLI itself uses, so no Keychain prompt), else the
// JSON file in the CLI's config dir. It never refreshes or writes it, so the
// host CLI's own session is never invalidated. Near expiry the endpoint reads
// it again and picks up the token the host CLI refreshed. The raw JSON (which
// also holds the refresh token) is parsed in a private buffer that is wiped
// before it is freed; only the access token is kept, in bridge memory.

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

// Re-read the host login this long before its expiry, and at most this often.
SANDBOX_HOST_LOGIN_REFRESH_AHEAD_MS :: 5 * 60_000
SANDBOX_HOST_LOGIN_RECHECK_MS       :: 30_000
SANDBOX_HOST_LOGIN_MAX_BYTES        :: 256 * 1024

// Where one launch's host login is read from (heap strings on the boundary).
Sandbox_Host_Login_Ref :: struct {
	keychain_service: string, // "" = no Keychain lookup
	account:          string,
	file:             string, // absolute; "" = no file
}

// Reads the raw login text (Keychain item, else file). Tests replace it so they
// never touch the real Keychain or home dir. The result is heap-allocated and
// the caller wipes and frees it.
Sandbox_Host_Login_Source_Read :: #type proc(ref: Sandbox_Host_Login_Ref) -> (text: []byte, ok: bool)
sandbox_host_login_source_read: Sandbox_Host_Login_Source_Read = sandbox_host_login_source_read_default

// sandbox_host_login_ref resolves where the login for this launch env lives.
// ok=false: the provider has no host login, or nothing to look in.
sandbox_host_login_ref :: proc(hl: contracts.Provider_Sandbox_Host_Login, env: []string, allocator := context.allocator) -> (ref: Sandbox_Host_Login_Ref, ok: bool) {
	if len(hl.token_path) == 0 do return {}, false
	profile_dir := sandbox_env_lookup(env, hl.config_dir_env) if hl.config_dir_env != "" else ""
	config_dir := profile_dir
	if config_dir == "" {
		home := sandbox_env_lookup(env, "HOME")
		if home == "" || hl.config_dir_default == "" do return {}, false
		config_dir = strings.concatenate({strings.trim_right(home, "/"), "/", hl.config_dir_default}, context.temp_allocator)
	}
	if hl.keychain_service != "" && ODIN_OS == .Darwin {
		account := sandbox_env_lookup(env, "USER")
		if sandbox_host_login_account_valid(account) {
			service := hl.keychain_service
			if profile_dir != "" && hl.keychain_dir_hash_len > 0 {
				service = strings.concatenate({service, "-", sandbox_host_login_dir_hash(profile_dir, hl.keychain_dir_hash_len)}, context.temp_allocator)
			}
			ref.keychain_service = strings.clone(service, allocator)
			ref.account = strings.clone(account, allocator)
		}
	}
	if hl.file != "" && strings.has_prefix(config_dir, "/") {
		ref.file = strings.concatenate({strings.trim_right(config_dir, "/"), "/", hl.file}, allocator)
	}
	return ref, ref.keychain_service != "" || ref.file != ""
}

sandbox_host_login_ref_free :: proc(ref: Sandbox_Host_Login_Ref, allocator := context.allocator) {
	delete(ref.keychain_service, allocator)
	delete(ref.account, allocator)
	delete(ref.file, allocator)
}

// First hex chars of sha256(dir): the per-config-dir Keychain service suffix.
sandbox_host_login_dir_hash :: proc(dir: string, n: int) -> string {
	digest: [sha2.DIGEST_SIZE_256]byte
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, transmute([]byte)dir)
	sha2.final(&c, digest[:])
	HEX := "0123456789abcdef"
	out := make([]byte, 2 * len(digest), context.temp_allocator)
	for b, i in digest { out[2 * i] = HEX[b >> 4]; out[2 * i + 1] = HEX[b & 0xf] }
	return string(out[:min(n, len(out))])
}

@(private = "file")
sandbox_host_login_account_valid :: proc(s: string) -> bool {
	if s == "" || len(s) > 64 do return false
	for c in s do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-') do return false
	return true
}

// sandbox_host_login_read returns the access token (heap; the caller wipes and
// frees it) and its expiry in epoch ms (0 = unknown).
sandbox_host_login_read :: proc(hl: contracts.Provider_Sandbox_Host_Login, ref: Sandbox_Host_Login_Ref) -> (token: string, expires_ms: i64, ok: bool) {
	text, read_ok := sandbox_host_login_source_read(ref)
	if !read_ok do return "", 0, false
	defer { mem.zero_explicit(raw_data(text), len(text)); delete(text, runtime.heap_allocator()) }
	return sandbox_host_login_parse(hl, text)
}

// sandbox_host_login_parse pulls token_path/expiry_path out of the login JSON.
// The JSON is parsed into a private buffer that is wiped before it is freed.
sandbox_host_login_parse :: proc(hl: contracts.Provider_Sandbox_Host_Login, text: []byte) -> (token: string, expires_ms: i64, ok: bool) {
	if len(text) == 0 || len(text) > SANDBOX_HOST_LOGIN_MAX_BYTES do return "", 0, false
	heap := runtime.heap_allocator()
	buf := make([]byte, 8 * len(text) + 16 * 1024, heap)
	defer { mem.zero_explicit(raw_data(buf), len(buf)); delete(buf, heap) }
	arena: mem.Arena
	mem.arena_init(&arena, buf)
	alloc := mem.arena_allocator(&arena)
	root, err := json.parse(text, json.DEFAULT_SPECIFICATION, true, alloc)
	if err != .None do return "", 0, false
	tok_v, tok_found := sandbox_host_login_walk(root, hl.token_path)
	tok, is_str := tok_v.(json.String)
	if !tok_found || !is_str || tok == "" || len(tok) > 4096 do return "", 0, false
	if len(hl.expiry_path) > 0 {
		if v, found := sandbox_host_login_walk(root, hl.expiry_path); found {
			#partial switch n in v {
			case json.Integer: expires_ms = i64(n)
			case json.Float:   expires_ms = i64(n)
			}
		}
	}
	return strings.clone(tok, heap), expires_ms, true
}

@(private = "file")
sandbox_host_login_walk :: proc(root: json.Value, path: []string) -> (json.Value, bool) {
	cur := root
	for key in path {
		obj, is_obj := cur.(json.Object)
		if !is_obj do return nil, false
		next, found := obj[key]
		if !found do return nil, false
		cur = next
	}
	return cur, true
}

@(private = "file")
sandbox_host_login_source_read_default :: proc(ref: Sandbox_Host_Login_Ref) -> (text: []byte, ok: bool) {
	heap := runtime.heap_allocator()
	if ref.keychain_service != "" {
		// argv only: no shell. -w prints just the secret on stdout.
		argv := []string{"/usr/bin/security", "find-generic-password", "-a", ref.account, "-w", "-s", ref.keychain_service}
		out, errs, code, run_ok, _ := bridge_process_run_capture_status(argv, 10 * time.Second)
		delete(errs)
		if run_ok && code == 0 {
			trimmed := strings.trim_space(out)
			if trimmed != "" {
				text = make([]byte, len(trimmed), heap)
				copy(text, trimmed)
			}
		}
		mem.zero_explicit(raw_data(out), len(out))
		delete(out)
		if len(text) > 0 do return text, true
	}
	if ref.file != "" {
		data, err := os.read_entire_file(ref.file, heap)
		if err == nil && len(data) > 0 do return data, true
		if data != nil { mem.zero_explicit(raw_data(data), len(data)); delete(data, heap) }
	}
	return nil, false
}
