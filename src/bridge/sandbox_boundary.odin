#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// The box's routes out, host side (docs/specs/sandboxed-agents.md §5.5, §5.6;
// M1.5). One Sandbox_Boundary per sandbox launch: the egress allowlist, the
// model endpoint's credential and its limits. It lives in bridge memory only;
// nothing here is ever written to disk or into the box.
//
// Policy source: <project>/.ninjy/sandbox.json in the HOST checkout:
//
//   {"egress": {"allow": ["registry.npmjs.org", "*.pythonhosted.org"]},
//    "model":  {"requests_per_minute": 120, "max_tokens_per_launch": 50000000}}
//
// plus the tool profile (tools, ham_ctl, provider; sandbox_profile.odin).
// No file, or no egress.allow: SANDBOX_EGRESS_DEFAULT_ALLOW. A file that does
// not parse or names an invalid host, tool or verb fails the launch closed, and
// so does a symlinked .ninjy dir or policy file (merged work could otherwise
// point the bridge at a file it controls).

SANDBOX_POLICY_FILE :: ".ninjy/sandbox.json"
SANDBOX_POLICY_MAX_BYTES :: 64 * 1024

// Package registries (spec §5.5 default). No git remotes: the host does all
// remote git.
SANDBOX_EGRESS_DEFAULT_ALLOW :: []string{
	"registry.npmjs.org", "registry.yarnpkg.com",
	"pypi.org", "files.pythonhosted.org",
	"crates.io", "index.crates.io", "static.crates.io",
	"proxy.golang.org", "sum.golang.org",
}
SANDBOX_EGRESS_ALLOW_MAX :: 256

SANDBOX_MODEL_DEFAULT_RPM        :: 120
SANDBOX_MODEL_MAX_RPM            :: 1200
// Spend units = input + cache-creation + output tokens (cache reads excluded).
SANDBOX_MODEL_DEFAULT_TOKEN_CAP  :: i64(50_000_000)
SANDBOX_MODEL_MAX_TOKEN_CAP      :: i64(1_000_000_000)

// Per-box memory bound for model request bodies buffered on the host: a request
// whose Content-Length would exceed it (with others in flight) is answered 429
// and its connection closed, so one box pins at most this much body memory.
SANDBOX_MODEL_BODY_BUDGET :: 64 * 1024 * 1024
// Egress CONNECT attempts per box per minute (each may open a host socket).
SANDBOX_EGRESS_CONNECTS_PER_MIN :: 300
// Refusal events per box per minute; the rest are counted and reported in one
// summary event when the minute rolls over, so a box cannot flood the audit.
SANDBOX_DENY_EVENTS_PER_MIN :: 60

// In-box loopback endpoints served by `ham-ctl sandbox forward`.
SANDBOX_BOX_EGRESS_PROXY :: "http://127.0.0.1:3128"
SANDBOX_BOX_MODEL_URL    :: "http://127.0.0.1:8080"

Sandbox_Credential_Mode :: enum u8 { None, Api_Key, OAuth }

Sandbox_Boundary :: struct {
	refs:          int,
	egress_allow:  []string, // heap; validated, lowercase; "*.x" = any subdomain of x
	model:         contracts.Provider_Sandbox_Model, // static descriptor data
	mode:          Sandbox_Credential_Mode,
	cred_header:   string, // heap
	cred_value:    string, // heap; the real credential, host memory only
	// OAuth from the provider's host login (sandbox_host_login.odin): where to
	// re-read it near expiry. Heap strings; zero value = not from a host login.
	login:           Sandbox_Host_Login_Ref,
	cred_expires_ms: i64, // 0 = unknown
	login_checked_ms: i64,
	login_refreshing: bool,
	rpm:           int,
	token_cap:     i64,
	mutex:         sync.Mutex,
	window_start:  i64, // ms
	window_count:  int,
	tokens_used:   i64,
	body_in_flight: int, // model request body bytes buffered now
	egress_window_start: i64,
	egress_window_count: int,
	deny_window_start:   i64,
	deny_window_count:   int,
	deny_suppressed:     int,
	// search events (one per admitted recall/search) have their own gate.
	search_window_start: i64,
	search_window_count: int,
	search_suppressed:   int,
	// The tool profile (sandbox_profile.odin, M2.1): heap-owned.
	tools_allow:       []string, // optional image tools left visible
	ham_ctl_allow:     []string, // optional channel methods enabled
	provider_settings: string,   // JSON object for the managed settings mount; "" = none
	// M2.2 (§5.12): host services the user declared; reachable only through a
	// user-approved `service:<name>` stream. Heap-owned.
	services:          []Sandbox_Service,
	ask_window_start:  i64, // boundary_access asks per minute (a card each)
	ask_window_count:  int,
	asks_pending:      int,
}

Sandbox_Service :: struct {
	name, host: string, // host is a loopback literal
	port:       int,
}
SANDBOX_SERVICES_MAX :: 16

bridge_sandbox_boundary_new :: proc(model: contracts.Provider_Sandbox_Model) -> ^Sandbox_Boundary {
	heap := runtime.heap_allocator()
	b := new(Sandbox_Boundary, heap)
	b.refs = 1
	b.model = model
	b.rpm = SANDBOX_MODEL_DEFAULT_RPM
	b.token_cap = SANDBOX_MODEL_DEFAULT_TOKEN_CAP
	allow := make([]string, len(SANDBOX_EGRESS_DEFAULT_ALLOW), heap)
	for h, i in SANDBOX_EGRESS_DEFAULT_ALLOW do allow[i] = strings.clone(h, heap)
	b.egress_allow = allow
	b.tools_allow = sandbox_default_tools()
	return b
}

bridge_sandbox_boundary_retain :: proc(b: ^Sandbox_Boundary) {
	if b != nil do sync.atomic_add(&b.refs, 1)
}

bridge_sandbox_boundary_release :: proc(b: ^Sandbox_Boundary) {
	if b == nil || sync.atomic_sub(&b.refs, 1) != 1 do return
	heap := runtime.heap_allocator()
	for h in b.egress_allow do delete(h, heap)
	delete(b.egress_allow, heap)
	sandbox_wipe_string(b.cred_value)
	delete(b.cred_value, heap)
	delete(b.cred_header, heap)
	sandbox_host_login_ref_free(b.login, heap)
	sandbox_profile_free({tools_allow = b.tools_allow, ham_ctl_allow = b.ham_ctl_allow, provider_settings = b.provider_settings})
	sandbox_services_free(b.services)
	free(b, heap)
}

sandbox_wipe_string :: proc(s: string) {
	if len(s) == 0 do return
	bytes := transmute([]byte)s
	for i in 0..<len(bytes) do bytes[i] = 0
}

// ---- project policy -------------------------------------------------------------

Sandbox_Policy_File :: struct {
	egress: struct {
		allow: Maybe([]string),
	},
	model: struct {
		requests_per_minute:   int,
		max_tokens_per_launch: i64,
	},
	services: map[string]string,
}

sandbox_services_free :: proc(xs: []Sandbox_Service) {
	heap := runtime.heap_allocator()
	for x in xs { delete(x.name, heap); delete(x.host, heap) }
	delete(xs, heap)
}

// sandbox_service_parse: "127.0.0.1:<port>", "localhost:<port>" or "[::1]:<port>".
// Only the host's loopback: a declared service never reaches another machine.
sandbox_service_parse :: proc(name, value: string) -> (svc: Sandbox_Service, ok: bool) {
	if len(name) == 0 || len(name) > 32 do return
	for c in name do if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') do return
	colon := strings.last_index_byte(value, ':')
	if colon <= 0 do return
	host, port_text := value[:colon], value[colon + 1:]
	switch host {
	case "127.0.0.1", "localhost": host = "127.0.0.1"
	case "[::1]":                  host = "::1"
	case:                          return
	}
	port, pok := strconv.parse_int(port_text)
	if !pok || port < 1 || port > 65535 || len(port_text) > 5 do return
	return Sandbox_Service{name = name, host = host, port = port}, true
}

// sandbox_egress_host_pattern_valid: a lowercase DNS name (LDH labels, at least
// two labels), optionally "*." + such a name. No IP literals, no ports.
sandbox_egress_host_pattern_valid :: proc(p: string) -> bool {
	name := p[2:] if strings.has_prefix(p, "*.") else p
	if len(name) == 0 || len(name) > 253 do return false
	labels := 0
	start := 0
	for i := 0; i <= len(name); i += 1 {
		if i < len(name) && name[i] != '.' {
			c := name[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') do return false
			continue
		}
		label := name[start:i]
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label) - 1] == '-' do return false
		labels += 1
		start = i + 1
	}
	if labels < 2 do return false
	// The last label is never all digits (that would be an IPv4 literal).
	last := name[strings.last_index_byte(name, '.') + 1:]
	all_digits := true
	for c in last do if c < '0' || c > '9' do all_digits = false
	return !all_digits
}

// bridge_sandbox_policy_apply parses a policy document into b. false (and b
// unchanged) when the document or any entry is invalid.
bridge_sandbox_policy_apply :: proc(b: ^Sandbox_Boundary, document: string) -> (ok: bool, reason: string) {
	doc: Sandbox_Policy_File
	if err := json.unmarshal_string(document, &doc, allocator = context.temp_allocator); err != nil do return false, "not valid JSON for the sandbox policy"
	heap := runtime.heap_allocator()
	allow: []string
	if list, has := doc.egress.allow.?; has {
		if len(list) > SANDBOX_EGRESS_ALLOW_MAX do return false, "egress.allow has too many entries"
		for h in list {
			if !sandbox_egress_host_pattern_valid(h) do return false, fmt.tprintf("egress.allow entry %q is not a lowercase host name (optionally *.domain)", h)
		}
		allow = make([]string, len(list), heap)
		for h, i in list do allow[i] = strings.clone(h, heap)
	}
	if len(doc.services) > SANDBOX_SERVICES_MAX {
		for h in allow do delete(h, heap)
		delete(allow, heap)
		return false, "services has too many entries"
	}
	for name, value in doc.services {
		if _, sok := sandbox_service_parse(name, value); !sok {
			for h in allow do delete(h, heap)
			delete(allow, heap)
			return false, fmt.tprintf("services entry %q: the name must be [a-z0-9-]{{1,32}} and the address 127.0.0.1:<port>, localhost:<port> or [::1]:<port>", name)
		}
	}
	rpm := doc.model.requests_per_minute
	cap := doc.model.max_tokens_per_launch
	if rpm < 0 || cap < 0 {
		for h in allow do delete(h, heap)
		delete(allow, heap)
		return false, "model limits must not be negative"
	}
	profile, pok, preason := sandbox_profile_parse(document)
	if !pok {
		for h in allow do delete(h, heap)
		delete(allow, heap)
		return false, preason
	}
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	if allow != nil {
		for h in b.egress_allow do delete(h, heap)
		delete(b.egress_allow, heap)
		b.egress_allow = allow
	}
	// Absent sections keep the defaults; present ones replace them.
	if profile.tools_set {
		sandbox_profile_free({tools_allow = b.tools_allow})
		b.tools_allow = profile.tools_allow
	} else {
		sandbox_profile_free({tools_allow = profile.tools_allow})
	}
	sandbox_profile_free({ham_ctl_allow = b.ham_ctl_allow, provider_settings = b.provider_settings})
	b.ham_ctl_allow = profile.ham_ctl_allow
	b.provider_settings = profile.provider_settings
	if doc.services != nil {
		list := make([]Sandbox_Service, len(doc.services), heap)
		i := 0
		for name, value in doc.services {
			svc, _ := sandbox_service_parse(name, value)
			list[i] = {name = strings.clone(svc.name, heap), host = strings.clone(svc.host, heap), port = svc.port}
			i += 1
		}
		sandbox_services_free(b.services)
		b.services = list
	}
	// The bridge's maximums bound whatever the project asks for.
	if rpm > 0 do b.rpm = min(rpm, SANDBOX_MODEL_MAX_RPM)
	if cap > 0 do b.token_cap = min(cap, SANDBOX_MODEL_MAX_TOKEN_CAP)
	return true, ""
}

// bridge_sandbox_policy_load reads <project>/.ninjy/sandbox.json into b. A
// missing file keeps the defaults; anything unreadable or invalid fails.
bridge_sandbox_policy_load :: proc(b: ^Sandbox_Boundary, project_path: string) -> (ok: bool, reason: string) {
	if strings.trim_space(project_path) == "" do return true, ""
	dir, _ := filepath.join({project_path, ".ninjy"}, context.temp_allocator)
	if dinfo, derr := os.lstat(dir, context.temp_allocator); derr == nil && dinfo.type != .Directory {
		return false, ".ninjy is not a plain directory (a symlink is refused)"
	}
	path, _ := filepath.join({project_path, SANDBOX_POLICY_FILE}, context.temp_allocator)
	info, serr := os.lstat(path, context.temp_allocator)
	if serr != nil do return true, "" // no policy file: defaults
	if info.type != .Regular || info.size > SANDBOX_POLICY_MAX_BYTES do return false, SANDBOX_POLICY_FILE + " is not a regular file under 64 KiB (a symlink is refused)"
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return false, "cannot read " + SANDBOX_POLICY_FILE
	return bridge_sandbox_policy_apply(b, string(data))
}

// bridge_sandbox_egress_host_allowed: exact match, or a "*.d" entry and host
// ends in ".d" (a subdomain, never d itself).
bridge_sandbox_egress_host_allowed :: proc(b: ^Sandbox_Boundary, host: string) -> bool {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	for p in b.egress_allow {
		if strings.has_prefix(p, "*.") {
			if len(host) > len(p) - 1 && strings.has_suffix(host, p[1:]) do return true
		} else if host == p {
			return true
		}
	}
	return false
}

// ---- credential -----------------------------------------------------------------

// sandbox_env_lookup: the launch env (KEY=VALUE) first, then the bridge's own
// environment (a provider profile env, or the bridge service env).
sandbox_env_lookup :: proc(env: []string, name: string) -> string {
	if name == "" do return ""
	for kv in env {
		if eq := strings.index_byte(kv, '='); eq > 0 && kv[:eq] == name do return strings.trim_space(kv[eq + 1:])
	}
	return strings.trim_space(os.get_env(name, context.temp_allocator))
}

// bridge_sandbox_boundary_set_credential picks the model credential: the API
// key from the host launch env (formal path) when present; otherwise, with
// [bridge].sandbox_model_oauth (default on), the OAuth token from oauth_env in
// the launch env, else from the provider's existing host login (Keychain or
// credentials file, sandbox_host_login.odin). A value that is itself a
// placeholder never counts. Returns the mode (None = nothing usable).
bridge_sandbox_boundary_set_credential :: proc(b: ^Sandbox_Boundary, env: []string, allow_oauth: bool) -> Sandbox_Credential_Mode {
	m := b.model
	if m.upstream == "" do return .None
	heap := runtime.heap_allocator()
	header, value: string
	mode := Sandbox_Credential_Mode.None
	login: Sandbox_Host_Login_Ref
	expires_ms: i64
	login_token: string // heap, wiped below
	if key := sandbox_env_lookup(env, m.api_key_env); key != "" && key != contracts.SANDBOX_MODEL_PLACEHOLDER && m.api_key_header != "" {
		header, value, mode = m.api_key_header, key, .Api_Key
	} else if allow_oauth {
		if tok := sandbox_env_lookup(env, m.oauth_env); tok != "" && tok != m.oauth_placeholder {
			header, value, mode = "authorization", strings.concatenate({"Bearer ", tok}, context.temp_allocator), .OAuth
		} else if ref, has_ref := sandbox_host_login_ref(m.host_login, env, heap); has_ref {
			tok2, exp, read_ok := sandbox_host_login_read(m.host_login, ref)
			if read_ok && tok2 != m.oauth_placeholder {
				login_token, expires_ms, login = tok2, exp, ref
				header, value, mode = "authorization", strings.concatenate({"Bearer ", tok2}, context.temp_allocator), .OAuth
			} else {
				if read_ok { sandbox_wipe_string(tok2); delete(tok2, heap) }
				sandbox_host_login_ref_free(ref, heap)
			}
		}
	}
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	sandbox_wipe_string(b.cred_value)
	delete(b.cred_value, heap)
	delete(b.cred_header, heap)
	sandbox_host_login_ref_free(b.login, heap)
	b.cred_header = strings.clone(header, heap)
	b.cred_value = strings.clone(value, heap)
	b.mode = mode
	b.login = login
	b.cred_expires_ms = expires_ms
	b.login_checked_ms = bridge_sandbox_now_ms()
	if mode == .OAuth do sandbox_wipe_string(value) // the temp concatenation
	if login_token != "" { sandbox_wipe_string(login_token); delete(login_token, heap) }
	return mode
}

// bridge_sandbox_boundary_refresh_credential re-reads a host-login credential
// that is near (or past) its expiry, at most every SANDBOX_HOST_LOGIN_RECHECK_MS
// and by one request at a time, so the endpoint picks up the token the host CLI
// refreshed. It never refreshes the login itself. A failed read keeps the old
// token (upstream then answers 401 and the agent sees it).
bridge_sandbox_boundary_refresh_credential :: proc(b: ^Sandbox_Boundary, now_ms: i64) {
	if b == nil do return
	heap := runtime.heap_allocator()
	ref: Sandbox_Host_Login_Ref
	{
		sync.mutex_lock(&b.mutex)
		defer sync.mutex_unlock(&b.mutex)
		if b.mode != .OAuth || (b.login.keychain_service == "" && b.login.file == "") || b.login_refreshing do return
		if b.cred_expires_ms > 0 && now_ms < b.cred_expires_ms - SANDBOX_HOST_LOGIN_REFRESH_AHEAD_MS do return
		if now_ms - b.login_checked_ms < SANDBOX_HOST_LOGIN_RECHECK_MS do return
		b.login_refreshing = true
		b.login_checked_ms = now_ms
		ref = Sandbox_Host_Login_Ref{
			keychain_service = strings.clone(b.login.keychain_service, heap),
			account = strings.clone(b.login.account, heap),
			file = strings.clone(b.login.file, heap),
		}
	}
	defer sandbox_host_login_ref_free(ref, heap)
	tok, exp, ok := sandbox_host_login_read(b.model.host_login, ref)
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	b.login_refreshing = false
	if !ok || tok == b.model.oauth_placeholder {
		if ok { sandbox_wipe_string(tok); delete(tok, heap) }
		return
	}
	bearer := strings.concatenate({"Bearer ", tok}, heap)
	sandbox_wipe_string(tok)
	delete(tok, heap)
	sandbox_wipe_string(b.cred_value)
	delete(b.cred_value, heap)
	b.cred_value = bearer
	b.cred_expires_ms = exp
}

// bridge_sandbox_boundary_credential copies the injected header under the
// boundary lock (a refresh may swap it). The value is in temp memory; the
// caller wipes it after the request is sent.
bridge_sandbox_boundary_credential :: proc(b: ^Sandbox_Boundary) -> (header, value: string) {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	return strings.clone(b.cred_header, context.temp_allocator), strings.clone(b.cred_value, context.temp_allocator)
}

// bridge_sandbox_box_env is the env a box gets for its routes out: the proxy
// (with the loopback model endpoint exempt), the model base URL, the provider's
// fixed box_env and a NON-SECRET placeholder matching the credential mode.
// Never a real credential.
bridge_sandbox_box_env :: proc(m: contracts.Provider_Sandbox_Model, mode: Sandbox_Credential_Mode, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for name in ([]string{"HTTPS_PROXY", "https_proxy"}) do append(&out, strings.concatenate({name, "=", SANDBOX_BOX_EGRESS_PROXY}, allocator))
	for name in ([]string{"NO_PROXY", "no_proxy"}) do append(&out, strings.concatenate({name, "=127.0.0.1,localhost"}, allocator))
	if m.base_url_env != "" do append(&out, strings.concatenate({m.base_url_env, "=", SANDBOX_BOX_MODEL_URL}, allocator))
	for kv in m.box_env do append(&out, strings.clone(kv, allocator))
	switch mode {
	case .Api_Key:
		if m.box_api_key_env != "" do append(&out, strings.concatenate({m.box_api_key_env, "=", contracts.SANDBOX_MODEL_PLACEHOLDER}, allocator))
	case .OAuth:
		if m.oauth_env != "" do append(&out, strings.concatenate({m.oauth_env, "=", m.oauth_placeholder}, allocator))
	case .None:
	}
	return out[:]
}

// ---- limits ---------------------------------------------------------------------

Sandbox_Model_Admit :: enum u8 { Ok, Rate, Budget }

// bridge_sandbox_model_admit counts one request against the per-minute rate and
// checks the launch's token budget. retry_s is the wait for a Rate refusal.
bridge_sandbox_model_admit :: proc(b: ^Sandbox_Boundary, now_ms: i64) -> (verdict: Sandbox_Model_Admit, retry_s: int) {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	if b.tokens_used >= b.token_cap do return .Budget, 0
	if now_ms - b.window_start >= 60_000 {
		b.window_start = now_ms
		b.window_count = 0
	}
	if b.window_count >= b.rpm {
		return .Rate, max(1, int((b.window_start + 60_000 - now_ms + 999) / 1000))
	}
	b.window_count += 1
	return .Ok, 0
}

bridge_sandbox_model_spend :: proc(b: ^Sandbox_Boundary, tokens: i64) {
	if tokens <= 0 do return
	sync.mutex_lock(&b.mutex)
	b.tokens_used += tokens
	sync.mutex_unlock(&b.mutex)
}

bridge_sandbox_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// Sandbox_Usage_Scan finds the usage counters in a (possibly streamed) model
// response: the largest value seen per key, across chunk boundaries.
Sandbox_Usage_Scan :: struct {
	tail:        [64]byte,
	tail_len:    int,
	input, cache_creation, output: i64,
}

sandbox_usage_scan_feed :: proc(s: ^Sandbox_Usage_Scan, chunk: []byte) {
	buf := make([]byte, s.tail_len + len(chunk), context.temp_allocator)
	copy(buf, s.tail[:s.tail_len])
	copy(buf[s.tail_len:], chunk)
	text := string(buf)
	scan :: proc(text, key: string, best: ^i64) {
		rest := text
		for {
			i := strings.index(rest, key)
			if i < 0 do return
			rest = rest[i + len(key):]
			j := 0
			for j < len(rest) && (rest[j] == ' ' || rest[j] == '\t') do j += 1
			v: i64
			digits := 0
			for j < len(rest) && rest[j] >= '0' && rest[j] <= '9' && digits < 15 {
				v = v * 10 + i64(rest[j] - '0')
				j += 1
				digits += 1
			}
			if digits > 0 && v > best^ do best^ = v
		}
	}
	scan(text, `"input_tokens":`, &s.input)
	scan(text, `"cache_creation_input_tokens":`, &s.cache_creation)
	scan(text, `"output_tokens":`, &s.output)
	keep := min(len(buf), len(s.tail))
	copy(s.tail[:], buf[len(buf) - keep:])
	s.tail_len = keep
}

sandbox_usage_scan_total :: proc(s: ^Sandbox_Usage_Scan) -> i64 {
	return s.input + s.cache_creation + s.output
}

// bridge_sandbox_model_body_reserve reserves n bytes of the box's body budget.
bridge_sandbox_model_body_reserve :: proc(b: ^Sandbox_Boundary, n: int) -> bool {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	if b.body_in_flight + n > SANDBOX_MODEL_BODY_BUDGET do return false
	b.body_in_flight += n
	return true
}

bridge_sandbox_model_body_release :: proc(b: ^Sandbox_Boundary, n: int) {
	sync.mutex_lock(&b.mutex)
	b.body_in_flight = max(0, b.body_in_flight - n)
	sync.mutex_unlock(&b.mutex)
}

// bridge_sandbox_egress_admit counts one CONNECT against the per-minute bound.
bridge_sandbox_egress_admit :: proc(b: ^Sandbox_Boundary, now_ms: i64) -> bool {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	if now_ms - b.egress_window_start >= 60_000 {
		b.egress_window_start = now_ms
		b.egress_window_count = 0
	}
	if b.egress_window_count >= SANDBOX_EGRESS_CONNECTS_PER_MIN do return false
	b.egress_window_count += 1
	return true
}

// bridge_sandbox_deny_event_gate decides whether a refusal event is emitted now.
// suppressed > 0: that many earlier refusals were dropped; report them first.
bridge_sandbox_deny_event_gate :: proc(b: ^Sandbox_Boundary, now_ms: i64) -> (emit: bool, suppressed: int) {
	if b == nil do return true, 0
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	return sandbox_event_window(&b.deny_window_start, &b.deny_window_count, &b.deny_suppressed, now_ms)
}

// bridge_sandbox_search_event_gate: the same bound for search events, counted
// separately so searches never use up the refusal budget (or the reverse).
bridge_sandbox_search_event_gate :: proc(b: ^Sandbox_Boundary, now_ms: i64) -> (emit: bool, suppressed: int) {
	if b == nil do return true, 0
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	return sandbox_event_window(&b.search_window_start, &b.search_window_count, &b.search_suppressed, now_ms)
}

@(private = "file")
sandbox_event_window :: proc(start: ^i64, count, suppressed_acc: ^int, now_ms: i64) -> (emit: bool, suppressed: int) {
	if now_ms - start^ >= 60_000 {
		start^ = now_ms
		count^ = 0
		suppressed = suppressed_acc^
		suppressed_acc^ = 0
	}
	if count^ >= SANDBOX_DENY_EVENTS_PER_MIN {
		suppressed_acc^ += 1
		return false, suppressed
	}
	count^ += 1
	return true, suppressed
}

// bridge_sandbox_policy_summary describes the effective policy for the launch
// event (so a widened allowlist from a merged change is visible).
bridge_sandbox_policy_summary :: proc(b: ^Sandbox_Boundary, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	settings := "none" if b.provider_settings == "" else fmt.tprintf("%d bytes", len(b.provider_settings))
	return fmt.aprintf("sandbox policy: egress allow [%s]; model %d requests/min, %d tokens/launch; tools [%s]; ham-ctl extra [%s]; provider settings %s",
		strings.join(b.egress_allow, ", ", context.temp_allocator), b.rpm, b.token_cap,
		strings.join(b.tools_allow, ", ", context.temp_allocator), strings.join(b.ham_ctl_allow, ", ", context.temp_allocator), settings, allocator = allocator)
}

// bridge_sandbox_service_lookup: the declared service by name.
bridge_sandbox_service_lookup :: proc(b: ^Sandbox_Boundary, name: string) -> (host: string, port: int, ok: bool) {
	if b == nil do return
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	for s in b.services do if s.name == name do return strings.clone(s.host, context.temp_allocator), s.port, true
	return
}

// bridge_sandbox_services_env: "name=port,..." for the box forwarder, which
// listens on 127.0.0.1:<port> per service (ham-ctl sandbox forward).
bridge_sandbox_services_env :: proc(b: ^Sandbox_Boundary, allocator := context.temp_allocator) -> string {
	if b == nil do return ""
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	parts := make([dynamic]string, context.temp_allocator)
	for s in b.services do append(&parts, fmt.tprintf("%s=%d", s.name, s.port))
	return strings.join(parts[:], ",", allocator)
}
