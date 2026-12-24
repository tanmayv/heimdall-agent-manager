// Remote mode: provider home and the sealed Claude credential (C3.3, plan
// docs/plans/c3-remote-bridge-runtime-increments.md §3.5, REQ-CLD-9).
//
// Provider home (every boot): the container's disk is not kept and the state blob
// (remote_state.odin) never holds ~/.claude.json, so each boot writes the Claude home's
// onboarding, skip-permissions consent and project trust keys, as
// scripts/local-runtime/provider-home.mjs seeds an isolated local bridge
// (mergeClaudeJson: CLAUDE_JSON_KEYS + projects[<root>].hasTrustDialogAccepted). Keys the
// CLI wrote itself are kept. With agent uid separation (C3.4) the agents run as box
// with HOME=/home/box (remote_uid_agent_env_pair), so the uid helper writes box's home
// as box (op claude_home, `ham-bridge claude-home`); without it (remote-entry not
// root) the agents share the bridge's uid and HOME. No credential is ever written there.
//
// Sealed credential: the owner's Claude sign-in (a pasted `claude setup-token` OAuth
// token or an API key) is stored on the hub as a vault v2 token under AAD
// heimdall-provider-credential-v1|<owner>|claude|<kind> (src/lib/vault/provider_credential.odin).
// On EVERY Claude launch the bridge asks GET /api/v1/bridge/self/provider-credential
// with If-None-Match: <cached version>, so a re-login applies to the next launch
// without a restart. A 200 is opened with the keyring, in memory only; 304 keeps the
// cached value; 404 forgets it; an unreachable hub keeps the last good one. The
// plaintext goes into that one agent's environment as CLAUDE_CODE_OAUTH_TOKEN or
// ANTHROPIC_API_KEY. It is never written to disk, never in the state blob (whose
// allowlist covers only the heimdall config and data dirs) and never logged: every
// message here is fixed text. Local bridges are unchanged (remote mode only).
package main

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

REMOTE_PROVIDER_CREDENTIAL_PATH :: [?]string{"api", "v1", "bridge", "self", "provider-credential"}
REMOTE_PROVIDER_CREDENTIAL_TIMEOUT_MS :: 10_000
REMOTE_CLAUDE_ENV_OAUTH :: "CLAUDE_CODE_OAUTH_TOKEN"
REMOTE_CLAUDE_ENV_API_KEY :: "ANTHROPIC_API_KEY"

// ── Provider home ───────────────────────────────────────────────────────────────────

// bridge_remote_provider_home_bootstrap is main's call after the unlock: remote mode
// only. A failure is logged and the start continues (an agent then shows the CLI's
// own first-run screen, which the owner can see; nothing secret is involved).
bridge_remote_provider_home_bootstrap :: proc() {
	if !bridge_remote_mode_active() do return
	home := bridge_remote_root if bridge_remote_root != "" else os.get_env("HOME", context.temp_allocator)
	run_base := strings.trim_right(bridge_config.local_endpoint_run_dir, "/")
	if run_base == "" do run_base = bridge_scratch_local_default(context.temp_allocator)
	if bridge_remote_uid_active() {
		if !bridge_remote_uid_claude_home({bridge_remote_uid_layout.box_home, run_base}) {
			fmt.eprintln("bridge remote mode: the agents' Claude home (box) could not be prepared (onboarding and trust); agents may show first-run screens")
		}
		return
	}
	if !remote_claude_home_bootstrap(home, {home, run_base}) {
		fmt.eprintln("bridge remote mode: the Claude home could not be prepared (onboarding and trust); agents may show first-run screens")
	}
}

// remote_claude_home_bootstrap writes <home>/.claude.json with onboarding done, the
// skip-permissions consent and trust for each absolute root, keeping every other key
// already there. 0600, written atomically. Idempotent.
remote_claude_home_bootstrap :: proc(home: string, trust_roots: []string) -> bool {
	if home == "" || !strings.has_prefix(home, "/") do return false
	path, _ := filepath.join({home, ".claude.json"}, context.temp_allocator)
	root: json.Object
	if data, rerr := os.read_entire_file(path, context.temp_allocator); rerr == nil {
		if v, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator); perr == nil {
			if o, is_obj := v.(json.Object); is_obj do root = o
		}
	}
	if root == nil do root = make(json.Object, 8, context.temp_allocator)
	root["hasCompletedOnboarding"] = json.Boolean(true)
	root["bypassPermissionsModeAccepted"] = json.Boolean(true)
	projects: json.Object
	if p, has := root["projects"]; has {
		if o, is_obj := p.(json.Object); is_obj do projects = o
	}
	if projects == nil do projects = make(json.Object, 4, context.temp_allocator)
	for r in trust_roots {
		clean := strings.trim_right(r, "/")
		if clean == "" || !strings.has_prefix(clean, "/") do continue
		entry: json.Object
		if e, has := projects[clean]; has {
			if o, is_obj := e.(json.Object); is_obj do entry = o
		}
		if entry == nil do entry = make(json.Object, 2, context.temp_allocator)
		entry["hasTrustDialogAccepted"] = json.Boolean(true)
		projects[clean] = entry
	}
	root["projects"] = projects
	out, merr := json.marshal(json.Value(root), {pretty = true}, context.temp_allocator)
	if merr != nil do return false
	tmp := strings.concatenate({path, ".heimdall-tmp"}, context.temp_allocator)
	if werr := os.write_entire_file(tmp, out, os.Permissions{.Read_User, .Write_User}); werr != nil do return false
	_ = os.chmod(tmp, os.Permissions{.Read_User, .Write_User})
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

// bridge_claude_home_command: `ham-bridge claude-home --home <dir> --trust <root>...`,
// run as box by the uid helper (op claude_home). Writes only <dir>/.claude.json.
bridge_claude_home_command :: proc(args: []string) -> int {
	home := ""
	roots := make([dynamic]string, context.temp_allocator)
	for i := 2; i + 1 < len(args); i += 2 {
		switch args[i] {
		case "--home":  home = args[i + 1]
		case "--trust": append(&roots, args[i + 1])
		case:           return 2
		}
	}
	if home == "" || len(roots) == 0 do return 2
	return 0 if remote_claude_home_bootstrap(home, roots[:]) else 1
}

// ── Sealed credential ───────────────────────────────────────────────────────────────

// Remote_Provider_Credential_Fetch: GET with If-None-Match (the cached version, ""
// for none). sent=false when no HTTP answer arrived.
Remote_Provider_Credential_Fetch :: proc(if_none_match: string) -> (status: int, body: string, sent: bool)

// Seams (tests replace them under bridge_test_config_mutex).
bridge_remote_credential_fetch: Remote_Provider_Credential_Fetch = remote_provider_credential_http
bridge_remote_credential_keyring: proc() -> (vault.Vault_Keyring, bool) = bridge_read_vault_keyring

@(private = "file")
Remote_Credential_Cache :: struct {
	mu:      sync.Mutex,
	held:    bool,
	version: i64,
	kind:    string, // static string (vault.PROVIDER_CREDENTIAL_KIND_*)
	secret:  []byte, // heap; wiped on replace or forget
}

@(private = "file")
remote_credential_cache: Remote_Credential_Cache

// remote_provider_credential_http: the production fetch (bridge bearer; never logged).
remote_provider_credential_http :: proc(if_none_match: string) -> (status: int, body: string, sent: bool) {
	api_base := strings.trim_space(bridge_config.daemon_url)
	token := strings.trim_space(bridge_credential_snapshot(context.temp_allocator))
	if api_base == "" || token == "" do return 0, "", false
	headers := make([dynamic]httpc.Header, context.temp_allocator)
	append(&headers, httpc.Header{name = "Authorization", value = strings.concatenate({"Bearer ", token}, context.temp_allocator)})
	if if_none_match != "" do append(&headers, httpc.Header{name = "If-None-Match", value = if_none_match})
	path := REMOTE_PROVIDER_CREDENTIAL_PATH
	resp, err := bridge_hub_http_send_alloc({
		method = .GET, url = bridge_hub_url(api_base), path = path[:], headers = headers[:],
		timeout_ms = REMOTE_PROVIDER_CREDENTIAL_TIMEOUT_MS, max_redirects = 0,
	}, context.temp_allocator)
	if err != .None do return 0, "", false
	return resp.status, string(resp.body), true
}

@(private = "file")
remote_credential_forget_locked :: proc(c: ^Remote_Credential_Cache) {
	if c.secret != nil {
		crypto.zero_explicit(raw_data(c.secret), len(c.secret))
		delete(c.secret, runtime.heap_allocator())
	}
	c.held, c.version, c.kind, c.secret = false, 0, "", nil
}

@(private = "file")
Remote_Credential_Wire :: struct {
	provider: string,
	kind:     string,
	envelope: string,
	version:  i64,
}

// remote_credential_refresh_locked asks the hub once and updates the cache.
@(private = "file")
remote_credential_refresh_locked :: proc(c: ^Remote_Credential_Cache) {
	inm := ""
	if c.held {
		buf: [32]byte
		inm = strings.concatenate({"\"", strconv.write_int(buf[:], c.version, 10), "\""}, context.temp_allocator)
	}
	status, body, sent := bridge_remote_credential_fetch(inm)
	if !sent do return // the hub is unreachable: keep the last good credential
	switch {
	case status == 304:
		return
	case status == 404:
		if c.held do fmt.eprintln("bridge remote mode: the Claude credential was removed on the hub")
		remote_credential_forget_locked(c)
		return
	case status != 200:
		return // a transient refusal (budget, 5xx, an expiring token): keep what is held
	}
	env := json_unwrap_data(body)
	w: Remote_Credential_Wire
	if json.unmarshal(transmute([]u8)env, &w, json.Specification.JSON, context.temp_allocator) != nil || w.provider != vault.PROVIDER_CREDENTIAL_PROVIDER_CLAUDE || w.version < 1 {
		fmt.eprintln("bridge remote mode: the hub's Claude credential answer is malformed; not used")
		remote_credential_forget_locked(c)
		return
	}
	kind := ""
	switch w.kind {
	case vault.PROVIDER_CREDENTIAL_KIND_OAUTH_TOKEN: kind = vault.PROVIDER_CREDENTIAL_KIND_OAUTH_TOKEN
	case vault.PROVIDER_CREDENTIAL_KIND_API_KEY:     kind = vault.PROVIDER_CREDENTIAL_KIND_API_KEY
	case:
		fmt.eprintln("bridge remote mode: the hub's Claude credential has an unknown kind; not used")
		remote_credential_forget_locked(c)
		return
	}
	kr, kr_ok := bridge_remote_credential_keyring()
	defer vault.keyring_wipe(&kr)
	owner := vault.keyring_user_id(&kr) if kr_ok else ""
	if !kr_ok || owner == "" {
		fmt.eprintln("bridge remote mode: the vault is locked; the Claude credential cannot be opened")
		return // keep what is held: a later launch retries once unlocked
	}
	plain, opened := vault.provider_credential_open(w.envelope, &kr, owner, vault.PROVIDER_CREDENTIAL_PROVIDER_CLAUDE, kind, runtime.heap_allocator())
	if !opened || len(plain) == 0 || !remote_credential_value_safe(plain) {
		if plain != nil {
			crypto.zero_explicit(raw_data(plain), len(plain))
			delete(plain, runtime.heap_allocator())
		}
		fmt.eprintln("bridge remote mode: the Claude credential does not open for this owner and kind; not used")
		remote_credential_forget_locked(c)
		return
	}
	remote_credential_forget_locked(c)
	c.held, c.version, c.kind, c.secret = true, w.version, kind, plain
}

// An environment value holds no NUL, newline or '=' at the start, and is not huge.
@(private = "file")
remote_credential_value_safe :: proc(v: []byte) -> bool {
	if len(v) > 4096 do return false
	for b in v do if b == 0 || b == '\n' || b == '\r' do return false
	return true
}

// json_unwrap_data returns the "data" member of a hub success envelope, or body itself.
@(private = "file")
json_unwrap_data :: proc(body: string) -> string {
	v, err := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil do return body
	o, is_obj := v.(json.Object)
	if !is_obj do return body
	data, has := o["data"]
	if !has do return body
	out, merr := json.marshal(data, allocator = context.temp_allocator)
	if merr != nil do return body
	return string(out)
}

// bridge_remote_provider_credential_env refetches (If-None-Match) and returns the
// "NAME=value" entry for one Claude launch, allocated with allocator (the caller wipes
// and frees it). ok=false outside remote mode, for another provider, or with no
// usable credential: the launch then proceeds unchanged.
bridge_remote_provider_credential_env :: proc(provider: string, allocator := context.allocator) -> (entry: string, ok: bool) {
	if !bridge_remote_mode_active() || provider != vault.PROVIDER_CREDENTIAL_PROVIDER_CLAUDE do return "", false
	c := &remote_credential_cache
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	remote_credential_refresh_locked(c)
	if !c.held do return "", false
	name := REMOTE_CLAUDE_ENV_OAUTH if c.kind == vault.PROVIDER_CREDENTIAL_KIND_OAUTH_TOKEN else REMOTE_CLAUDE_ENV_API_KEY
	return strings.concatenate({name, "=", string(c.secret)}, allocator), true
}

// bridge_remote_provider_credential_pair: the (name, value) of one launch's entry,
// allocated with allocator; ok=false when there is none (see _env).
bridge_remote_provider_credential_pair :: proc(provider: string, allocator := context.allocator) -> (pair: [2]string, ok: bool) {
	entry, has := bridge_remote_provider_credential_env(provider, context.temp_allocator)
	if !has do return {}, false
	defer crypto.zero_explicit(raw_data(entry), len(entry))
	eq := strings.index_byte(entry, '=')
	return [2]string{strings.clone(entry[:eq], allocator), strings.clone(entry[eq + 1:], allocator)}, true
}

// remote_claude_other_env: the Claude credential variable that is NOT name (an
// inherited ANTHROPIC_API_KEY must not override the hub's OAuth token, and the reverse).
remote_claude_other_env :: proc(name: string) -> string {
	return REMOTE_CLAUDE_ENV_API_KEY if profile_env_name_equal(name, REMOTE_CLAUDE_ENV_OAUTH) else REMOTE_CLAUDE_ENV_OAUTH
}

// bridge_remote_provider_credential_into_spawn sets the credential in a PTY spawn's
// heap env pairs, replacing any pair of the same name and dropping the other Claude
// credential variable, so the hub's credential is the one the agent sees. Returns the
// other variable's name ("" with no credential): the caller also removes it from what
// ham-pty-host inherits. bridge_pty_host_spawn_request_delete wipes the value on free.
bridge_remote_provider_credential_into_spawn :: proc(spawn_env: ^[dynamic][2]string, provider: string) -> (other: string) {
	pair, ok := bridge_remote_provider_credential_pair(provider)
	if !ok do return ""
	other = remote_claude_other_env(pair[0])
	keep := 0
	for kv in spawn_env^ {
		if profile_env_name_equal(kv[0], pair[0]) || profile_env_name_equal(kv[0], other) {
			if len(kv[1]) > 0 do crypto.zero_explicit(raw_data(kv[1]), len(kv[1]))
			delete(kv[0]); delete(kv[1])
			continue
		}
		spawn_env^[keep] = kv
		keep += 1
	}
	resize(spawn_env, keep)
	append(spawn_env, pair)
	return other
}

// bridge_remote_credential_deny: deny plus other (when set), for the removals of
// ham-pty-host's inherited environment (temp allocator).
bridge_remote_credential_deny :: proc(deny: []string, other: string) -> []string {
	if other == "" do return deny
	out := make([dynamic]string, 0, len(deny) + 1, context.temp_allocator)
	append(&out, ..deny)
	append(&out, other)
	return out[:]
}

// bridge_remote_provider_credential_forget wipes the cached credential (drain, tests).
bridge_remote_provider_credential_forget :: proc() {
	c := &remote_credential_cache
	sync.mutex_lock(&c.mu)
	defer sync.mutex_unlock(&c.mu)
	remote_credential_forget_locked(c)
}
