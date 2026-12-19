#+build !windows
package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// The sandbox model credential from the provider's host login
// (sandbox_host_login.odin). No test touches the real Keychain or home dir:
// the whole test binary reads logins from this fake, keyed by Keychain service
// or file path, so tests running in parallel never see each other's entries.

@(private = "file")
fake_logins_mu: sync.Mutex
@(private = "file")
fake_logins: map[string]string // "kc:<service>" or "file:<path>" -> JSON

// *_test.odin files are compiled into normal builds too (see #load notes), so
// the fake is installed only in test binaries.
@(init, private = "file")
test_host_login_install_fake :: proc "contextless" () {
	when ODIN_TEST do sandbox_host_login_source_read = test_host_login_fake_read
}

@(private = "file")
test_host_login_fake_read :: proc(ref: Sandbox_Host_Login_Ref) -> (text: []byte, ok: bool) {
	sync.mutex_lock(&fake_logins_mu)
	defer sync.mutex_unlock(&fake_logins_mu)
	keys := [2]string{"", ""}
	if ref.keychain_service != "" do keys[0] = strings.concatenate({"kc:", ref.keychain_service}, context.temp_allocator)
	if ref.file != "" do keys[1] = strings.concatenate({"file:", ref.file}, context.temp_allocator)
	for k in keys {
		if k == "" do continue
		if v, found := fake_logins[k]; found {
			out := make([]byte, len(v), runtime.heap_allocator())
			copy(out, v)
			return out, true
		}
	}
	return nil, false
}

@(private = "file")
fake_login_set :: proc(key, json: string) {
	sync.mutex_lock(&fake_logins_mu)
	defer sync.mutex_unlock(&fake_logins_mu)
	heap := runtime.heap_allocator()
	if old, found := fake_logins[key]; found {
		delete(old, heap)
		fake_logins[key] = strings.clone(json, heap)
		return
	}
	if fake_logins == nil do fake_logins = make(map[string]string, 8, heap)
	fake_logins[strings.clone(key, heap)] = strings.clone(json, heap)
}

@(private = "file")
login_json :: proc(token: string, expires_ms: i64) -> string {
	return strings.concatenate({`{"claudeAiOauth":{"accessToken":"`, token, `","refreshToken":"sk-ant-ort01-NEVER-USED","expiresAt":`, i64_str(expires_ms), `,"scopes":["user:inference"]},"mcpOAuth":{}}`}, context.temp_allocator)
}

// The launch env for a test: blanks first, so the lookup never falls back to the
// test process env (which may hold a real API key, token or config dir).
@(private = "file")
test_env :: proc(kv: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for k in kv do append(&out, k)
	for blank in ([]string{"ANTHROPIC_API_KEY=", "CLAUDE_CODE_OAUTH_TOKEN=", "CLAUDE_CONFIG_DIR="}) {
		name := blank[:len(blank) - 1]
		set := false
		for k in kv do if strings.has_prefix(k, blank) || strings.has_prefix(k, strings.concatenate({name, "="}, context.temp_allocator)) do set = true
		if !set do append(&out, blank)
	}
	return out[:]
}

@(private = "file")
i64_str :: proc(n: i64) -> string {
	buf: [32]byte
	i := len(buf)
	v := n
	if v == 0 { i -= 1; buf[i] = '0' }
	for v > 0 { i -= 1; buf[i] = byte('0' + v % 10); v /= 10 }
	return strings.clone(string(buf[i:]), context.temp_allocator)
}

@(test)
test_sandbox_host_login_ref_paths :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	hl := d.sandbox_model.host_login
	heap := runtime.heap_allocator()

	// Default login: $HOME/.claude/.credentials.json; on macOS the plain Keychain service.
	ref, ok := sandbox_host_login_ref(hl, test_env("HOME=/tmp/hl-home", "USER=hl-user"), heap)
	testing.expect(t, ok)
	testing.expect_value(t, ref.file, "/tmp/hl-home/.claude/.credentials.json")
	when ODIN_OS == .Darwin {
		testing.expect_value(t, ref.keychain_service, "Claude Code-credentials")
		testing.expect_value(t, ref.account, "hl-user")
	} else {
		testing.expect_value(t, ref.keychain_service, "")
	}
	sandbox_host_login_ref_free(ref, heap)

	// A provider profile (CLAUDE_CONFIG_DIR): the file in that dir and the
	// per-dir Keychain service "-<sha256(dir)[:8]>".
	ref2, ok2 := sandbox_host_login_ref(hl, test_env("HOME=/tmp/hl-home", "USER=hl-user", "CLAUDE_CONFIG_DIR=/tmp/hl-profile"), heap)
	testing.expect(t, ok2)
	testing.expect_value(t, ref2.file, "/tmp/hl-profile/.credentials.json")
	when ODIN_OS == .Darwin do testing.expect_value(t, ref2.keychain_service, "Claude Code-credentials-975b90be")
	sandbox_host_login_ref_free(ref2, heap)

	// An account name the Keychain lookup cannot quote safely: file only.
	ref3, ok3 := sandbox_host_login_ref(hl, test_env("HOME=/tmp/hl-home", "USER=bad user\"x"), heap)
	testing.expect(t, ok3)
	testing.expect_value(t, ref3.keychain_service, "")
	sandbox_host_login_ref_free(ref3, heap)

	// A provider without a host login.
	_, ok4 := sandbox_host_login_ref({}, test_env("HOME=/tmp/hl-home"), heap)
	testing.expect(t, !ok4)
}

@(test)
test_sandbox_host_login_parse :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	hl := d.sandbox_model.host_login
	heap := runtime.heap_allocator()
	tok, exp, ok := sandbox_host_login_parse(hl, transmute([]byte)login_json("sk-ant-oat01-PARSED", 1797000000000))
	testing.expect(t, ok)
	testing.expect_value(t, tok, "sk-ant-oat01-PARSED")
	testing.expect_value(t, exp, i64(1797000000000))
	delete(tok, heap)
	bad := []string{
		``, `not json`, `{"claudeAiOauth":{}}`, `{"claudeAiOauth":{"accessToken":42}}`,
		`{"claudeAiOauth":{"accessToken":""}}`, `{"other":{"accessToken":"x"}}`, `["claudeAiOauth"]`,
	}
	for s in bad {
		_, _, bok := sandbox_host_login_parse(hl, transmute([]byte)s)
		testing.expectf(t, !bok, "refused: %q", s)
	}
	// No expiry field: the token is still usable, expiry unknown.
	tok2, exp2, ok2 := sandbox_host_login_parse(hl, transmute([]byte)string(`{"claudeAiOauth":{"accessToken":"sk-ant-oat01-NOEXP"}}`))
	testing.expect(t, ok2)
	testing.expect_value(t, exp2, i64(0))
	delete(tok2, heap)
}

@(test)
test_sandbox_host_login_credential_order :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	far := bridge_sandbox_now_ms() + 3_600_000
	fake_login_set("file:/tmp/hl-order/.claude/.credentials.json", login_json("sk-ant-oat01-HOSTLOGIN", far))
	env_login := test_env("HOME=/tmp/hl-order", "USER=bad user") // file only, never the Keychain

	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	// The host login is the default with no API key or env token.
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, env_login, true), Sandbox_Credential_Mode.OAuth)
	h, v := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, h, "authorization")
	testing.expect_value(t, v, "Bearer sk-ant-oat01-HOSTLOGIN")
	testing.expect_value(t, b.cred_expires_ms, far)
	// Never into the box: the box env holds only the placeholder.
	for kv in bridge_sandbox_box_env(b.model, .OAuth, context.temp_allocator) do testing.expectf(t, !strings.contains(kv, "HOSTLOGIN"), "box env: %q", kv)

	// An API key in the launch env still wins (formal path).
	with_key := test_env("HOME=/tmp/hl-order", "USER=bad user", "ANTHROPIC_API_KEY=sk-ant-api03-KEY")
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, with_key, true), Sandbox_Credential_Mode.Api_Key)
	testing.expect_value(t, b.login.file, "")
	// An env OAuth token wins over the host login.
	with_tok := test_env("HOME=/tmp/hl-order", "USER=bad user", "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-ENVTOK")
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, with_tok, true), Sandbox_Credential_Mode.OAuth)
	_, v2 := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v2, "Bearer sk-ant-oat01-ENVTOK")
	// [bridge].sandbox_model_oauth = false: no host login either.
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, env_login, false), Sandbox_Credential_Mode.None)
	// No login on this host: refused (the launch fails closed).
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, test_env("HOME=/tmp/hl-nologin", "USER=bad user"), true), Sandbox_Credential_Mode.None)
	// A login that holds the placeholder never counts.
	fake_login_set("file:/tmp/hl-ph/.claude/.credentials.json", login_json(d.sandbox_model.oauth_placeholder, far))
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, test_env("HOME=/tmp/hl-ph", "USER=bad user"), true), Sandbox_Credential_Mode.None)
}

@(test)
test_sandbox_host_login_refresh_near_expiry :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	now := bridge_sandbox_now_ms()
	path := "file:/tmp/hl-refresh/.claude/.credentials.json"
	fake_login_set(path, login_json("sk-ant-oat01-OLD", now + 2 * 60_000)) // inside the 5-min window
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, test_env("HOME=/tmp/hl-refresh", "USER=bad user"), true), Sandbox_Credential_Mode.OAuth)

	// The host CLI refreshed its login.
	fake_login_set(path, login_json("sk-ant-oat01-NEW", now + 8 * 3_600_000))
	// Within the recheck interval: no re-read yet.
	bridge_sandbox_boundary_refresh_credential(b, now + 1_000)
	_, v := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v, "Bearer sk-ant-oat01-OLD")
	// After it: the new token is picked up with its expiry.
	bridge_sandbox_boundary_refresh_credential(b, now + SANDBOX_HOST_LOGIN_RECHECK_MS + 1_000)
	_, v2 := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v2, "Bearer sk-ant-oat01-NEW")
	testing.expect_value(t, b.cred_expires_ms, now + 8 * 3_600_000)

	// Far from expiry: no re-read even after the interval.
	fake_login_set(path, login_json("sk-ant-oat01-NEWER", now + 9 * 3_600_000))
	bridge_sandbox_boundary_refresh_credential(b, now + 2 * SANDBOX_HOST_LOGIN_RECHECK_MS + 2_000)
	_, v3 := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v3, "Bearer sk-ant-oat01-NEW")

	// A login that disappears keeps the last token (upstream then says 401).
	b.cred_expires_ms = now
	fake_login_set(path, "{}")
	bridge_sandbox_boundary_refresh_credential(b, now + 3 * SANDBOX_HOST_LOGIN_RECHECK_MS + 3_000)
	_, v4 := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v4, "Bearer sk-ant-oat01-NEW")

	// Env-token and API-key credentials are never re-read.
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b, test_env("CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-ENV"), true), Sandbox_Credential_Mode.OAuth)
	bridge_sandbox_boundary_refresh_credential(b, now + 10 * SANDBOX_HOST_LOGIN_RECHECK_MS)
	_, v5 := bridge_sandbox_boundary_credential(b)
	testing.expect_value(t, v5, "Bearer sk-ant-oat01-ENV")
}
