package contracts

import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import jsonx "odin_test:lib/jsonx"

// Provider faults (REQ-DET-1, REQ-DET-2): one classification of "this provider
// choice cannot run right now" shared by the PTY host, the ACP runtime and the
// Hub's failover. Detection is declarative: a provider's own rules
// (Provider_Descriptor.fault_rules) are tried first, then the generic defaults
// below, so a provider with no rules still gets baseline auth/quota detection.
//
// A fault never carries provider text: reason_code is a fixed rule-owned token
// (safe as Wire_Error.cause) and retry_after_ms is a number. Raw screen text,
// error messages and data payloads are only read, never copied out.
//
// PTY matching semantics (ham-pty-host's detect.rs mirrors them, T3):
//   - a pattern is a plain substring, never a regex;
//   - text and pattern are both normalized: ANSI escapes removed, ASCII
//     lowercased, U+2018/U+2019 folded to '\'' (codex prints You’ve, claude
//     You've), whitespace runs (newlines included) collapsed to one space;
//   - a pattern also matches the normalized text with line breaks removed, so
//     a word wrapped mid-line still matches.
//
// Memory: the matchers allocate the normalized text, each normalized pattern
// and parsed error data on context.temp_allocator and return only static
// reason codes, so a caller scanning in a long-lived loop (PTY screens, ACP
// streams) must free_all(context.temp_allocator) per iteration.

Provider_Fault_Kind :: enum u8 {
	None,
	Auth_Required,     // login or credentials missing/expired: needs the user
	Quota_Exhausted,   // plan/usage/credit limit reached: wait for the reset
	Rate_Limited,      // short-term throttle: retry soon
	Model_Unavailable, // the selected model is unknown or not served
	Transient,         // provider-side hiccup: retry the same choice
	Fatal,             // will not succeed on retry
}

// How far a fault reaches, which decides what failover skips.
//   Entry:    this (provider, profile, model) only (a per-model quota bucket).
//   Profile:  every entry of this (provider, profile): one login/account.
//   Provider: every profile of this provider on the bridge.
Provider_Fault_Scope :: enum u8 { Entry, Profile, Provider }

// When a PTY rule applies: during the startup probe, while the agent runs, or
// both. Generic text is risky mid-session (an agent may print "rate limit"
// while working), so loose generic patterns are Startup only.
Provider_Fault_Phase :: enum u8 { Startup, Runtime, Both }

Provider_Fault :: struct {
	kind:           Provider_Fault_Kind,
	scope:          Provider_Fault_Scope,
	phase:          Provider_Fault_Phase, // where it was observed (Startup or Runtime)
	reason_code:    string,               // the matching rule's static token
	retry_after_ms: i64,                  // parsed hint, else the rule default, else 0
	// reset_known: retry_after_ms is the provider's own statement (a parsed
	// "resets in"/"retry after" text, a resetsAt/retry_after data member, a
	// Codex rate-limit reset), not a rule default. A user Start/Restart keeps
	// such a quota cooldown until it ends (REQ-AGYQ-8).
	reset_known:    bool,
}

Pty_Fault_Rule :: struct {
	kind:                Provider_Fault_Kind,
	scope:               Provider_Fault_Scope,
	phase:               Provider_Fault_Phase,
	patterns:            []string, // any one matches (normalized substring)
	reason_code:         string,
	default_cooldown_ms: i64,      // retry_after_ms when the text gives none
}

// An ACP / JSON-RPC rule. Each non-empty criterion must match (AND); within a
// criterion any value matches (OR). A rule with no criterion never matches.
Acp_Fault_Rule :: struct {
	kind:                Provider_Fault_Kind,
	scope:               Provider_Fault_Scope,
	jsonrpc_codes:       []int,
	http_statuses:       []int,    // from error.data (status, httpStatus, statusCode, api_error_status)
	error_types:         []string, // case-insensitive equality with the error type
	message_substrings:  []string, // normalized substring of the error message
	reason_code:         string,
	default_cooldown_ms: i64,
}

Provider_Fault_Rules :: struct {
	pty_rules: []Pty_Fault_Rule,
	acp_rules: []Acp_Fault_Rule,
}

// One protocol error as the ACP runtime saw it. error_type and http_status may
// be left empty/0: match_acp_fault derives them from data_json (the JSON-RPC
// error's data member, or a notification's error object).
Acp_Fault_Input :: struct {
	code:        int,
	error_type:  string,
	http_status: int,
	message:     string,
	data_json:   string,
}

PROVIDER_FAULT_SECOND_MS :: i64(1000)
PROVIDER_FAULT_MINUTE_MS :: 60 * PROVIDER_FAULT_SECOND_MS
PROVIDER_FAULT_HOUR_MS :: 60 * PROVIDER_FAULT_MINUTE_MS
PROVIDER_FAULT_DAY_MS :: 24 * PROVIDER_FAULT_HOUR_MS

PROVIDER_FAULT_QUOTA_COOLDOWN_MS :: 15 * PROVIDER_FAULT_MINUTE_MS
PROVIDER_FAULT_RATE_COOLDOWN_MS :: PROVIDER_FAULT_MINUTE_MS
PROVIDER_FAULT_MODEL_COOLDOWN_MS :: 10 * PROVIDER_FAULT_MINUTE_MS
// Upper bound for a parsed retry hint, so a garbled number cannot park an
// entry for years.
PROVIDER_FAULT_MAX_RETRY_MS :: 7 * PROVIDER_FAULT_DAY_MS

// Generic PTY defaults, tried after a provider's own rules. All Startup only:
// at startup the screen is the CLI's, not the agent's conversation.
DEFAULT_PTY_FAULT_RULES := []Pty_Fault_Rule{
	{
		kind = .Auth_Required, scope = .Profile, phase = .Startup, reason_code = "auth_required",
		patterns = {
			"not logged in", "please log in", "please login", "login required", "log in to continue",
			"authentication required", "invalid api key", "no api key found", "api key not found",
			"unauthorized", "credentials may be expired",
		},
	},
	{
		kind = .Quota_Exhausted, scope = .Profile, phase = .Startup, reason_code = "quota_exhausted",
		default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
		patterns = {
			"quota exceeded", "exceeded your current quota", "insufficient_quota", "usage limit",
			"credit balance is too low", "out of credits", "resource_exhausted",
		},
	},
	{
		kind = .Rate_Limited, scope = .Entry, phase = .Startup, reason_code = "rate_limited",
		default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
		patterns = {"rate limit", "rate-limited", "too many requests"},
	},
	{
		kind = .Model_Unavailable, scope = .Entry, phase = .Startup, reason_code = "model_unavailable",
		default_cooldown_ms = PROVIDER_FAULT_MODEL_COOLDOWN_MS,
		patterns = {"model_not_found", "model not found", "model is not available", "unknown model"},
	},
}

// Generic ACP defaults, tried after a provider's own rules. Structured signals
// (error type, HTTP status) come before message text; auth is last because
// -32000 is ACP's auth_required code and a quota message must win over it.
DEFAULT_ACP_FAULT_RULES := []Acp_Fault_Rule{
	{
		kind = .Model_Unavailable, scope = .Entry, reason_code = "model_unavailable",
		default_cooldown_ms = PROVIDER_FAULT_MODEL_COOLDOWN_MS,
		error_types = {"model_not_found", "model_unavailable", "acp_model_unavailable"},
	},
	{
		kind = .Quota_Exhausted, scope = .Profile, reason_code = "quota_exhausted",
		default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
		error_types = {
			"insufficient_quota", "quota_exceeded", "usage_limit_reached", "usage_limit_exceeded",
			"usagelimitexceeded", "resource_exhausted",
		},
	},
	{
		kind = .Rate_Limited, scope = .Entry, reason_code = "rate_limited",
		default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
		error_types = {"rate_limit", "rate_limited", "ratelimited", "rate_limit_error", "rate_limit_exceeded", "too_many_requests"},
	},
	{
		kind = .Rate_Limited, scope = .Entry, reason_code = "rate_limited",
		default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
		http_statuses = {429},
	},
	{
		kind = .Auth_Required, scope = .Profile, reason_code = "auth_required",
		error_types = {"auth_required", "unauthorized", "unauthenticated", "authentication_error"},
	},
	{
		kind = .Auth_Required, scope = .Profile, reason_code = "auth_required",
		http_statuses = {401, 403},
	},
	{
		kind = .Model_Unavailable, scope = .Entry, reason_code = "model_unavailable",
		default_cooldown_ms = PROVIDER_FAULT_MODEL_COOLDOWN_MS,
		message_substrings = {"model_not_found", "model not found", "model is not available", "unknown model"},
	},
	{
		kind = .Quota_Exhausted, scope = .Profile, reason_code = "quota_exhausted",
		default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
		message_substrings = {
			"quota exceeded", "exceeded your current quota", "insufficient_quota", "usage limit",
			"credit balance is too low", "out of credits", "resource_exhausted", "resource exhausted",
		},
	},
	{
		kind = .Rate_Limited, scope = .Entry, reason_code = "rate_limited",
		default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
		message_substrings = {"rate limit", "too many requests"},
	},
	{
		kind = .Auth_Required, scope = .Profile, reason_code = "auth_required",
		message_substrings = {
			"not logged in", "authentication required", "unauthorized", "invalid api key", "no api key found",
		},
	},
	{
		// ACP's standard auth_required code (acp_driver_acp.odin already treats
		// it as acp_auth_required).
		kind = .Auth_Required, scope = .Profile, reason_code = "auth_required",
		jsonrpc_codes = {-32000},
	},
}

// ---- names ------------------------------------------------------------------

PROVIDER_FAULT_KIND_NAMES := [Provider_Fault_Kind]string{
	.None              = "",
	.Auth_Required     = "auth_required",
	.Quota_Exhausted   = "quota_exhausted",
	.Rate_Limited      = "rate_limited",
	.Model_Unavailable = "model_unavailable",
	.Transient         = "transient",
	.Fatal             = "fatal",
}

PROVIDER_FAULT_SCOPE_NAMES := [Provider_Fault_Scope]string{
	.Entry    = "entry",
	.Profile  = "profile",
	.Provider = "provider",
}

PROVIDER_FAULT_PHASE_NAMES := [Provider_Fault_Phase]string{
	.Startup = "startup",
	.Runtime = "runtime",
	.Both    = "both",
}

provider_fault_kind_name :: proc(k: Provider_Fault_Kind) -> string { return PROVIDER_FAULT_KIND_NAMES[k] }
provider_fault_scope_name :: proc(s: Provider_Fault_Scope) -> string { return PROVIDER_FAULT_SCOPE_NAMES[s] }
provider_fault_phase_name :: proc(p: Provider_Fault_Phase) -> string { return PROVIDER_FAULT_PHASE_NAMES[p] }

// provider_fault_kind_parse: ok is false for "" or an unknown name (.None).
provider_fault_kind_parse :: proc(name: string) -> (Provider_Fault_Kind, bool) {
	if name == "" do return .None, false
	for n, k in PROVIDER_FAULT_KIND_NAMES do if n == name do return k, true
	return .None, false
}

// provider_fault_scope_parse: ok is false for an unknown name (.Entry, the
// narrowest scope, so an unknown scope never widens a cooldown).
provider_fault_scope_parse :: proc(name: string) -> (Provider_Fault_Scope, bool) {
	for n, s in PROVIDER_FAULT_SCOPE_NAMES do if n == name do return s, true
	return .Entry, false
}

provider_fault_phase_parse :: proc(name: string) -> (Provider_Fault_Phase, bool) {
	for n, p in PROVIDER_FAULT_PHASE_NAMES do if n == name do return p, true
	return .Both, false
}

// provider_fault_reason_code_valid: a reason code is a short [a-z0-9_] token,
// so it is safe to log and to send as Wire_Error.cause.
provider_fault_reason_code_valid :: proc(code: string) -> bool {
	if code == "" || len(code) > 64 do return false
	for i in 0 ..< len(code) {
		c := code[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') do return false
	}
	return true
}

// provider_fault_rules_valid checks a rule set's shape: every rule has a real
// kind, a valid reason code, a non-negative cooldown and at least one
// non-empty matcher (PTY: a pattern; ACP: a criterion with no empty strings).
provider_fault_rules_valid :: proc(rules: Provider_Fault_Rules) -> bool {
	for r in rules.pty_rules {
		if r.kind == .None || !provider_fault_reason_code_valid(r.reason_code) || r.default_cooldown_ms < 0 do return false
		if len(r.patterns) == 0 do return false
		for p in r.patterns do if strings.trim_space(p) == "" do return false
	}
	for r in rules.acp_rules {
		if r.kind == .None || !provider_fault_reason_code_valid(r.reason_code) || r.default_cooldown_ms < 0 do return false
		if len(r.jsonrpc_codes) == 0 && len(r.http_statuses) == 0 && len(r.error_types) == 0 && len(r.message_substrings) == 0 do return false
		for s in r.error_types do if strings.trim_space(s) == "" do return false
		for s in r.message_substrings do if strings.trim_space(s) == "" do return false
	}
	return true
}

// ---- PTY matching -------------------------------------------------------------

// match_pty_fault classifies screen text observed in `phase` (Startup or
// Runtime; a child's early-exit tail is classified as Startup). provider_rules
// are tried in order before DEFAULT_PTY_FAULT_RULES; the first matching rule
// wins. ok is false when nothing matches.
match_pty_fault :: proc(provider_rules: []Pty_Fault_Rule, screen: string, phase: Provider_Fault_Phase) -> (fault: Provider_Fault, ok: bool) {
	if strings.trim_space(screen) == "" do return {}, false
	text := provider_fault_normalize(screen, context.temp_allocator)
	joined := provider_fault_normalize(screen, context.temp_allocator, join_lines = true)
	if rule, hit := pty_rules_first_match(provider_rules, text, joined, phase); hit do return pty_rule_fault(rule, text, phase), true
	if rule, hit := pty_rules_first_match(DEFAULT_PTY_FAULT_RULES, text, joined, phase); hit do return pty_rule_fault(rule, text, phase), true
	return {}, false
}

// provider_match_pty_fault runs match_pty_fault with a provider's registered
// rules (none for an unknown provider: the generic defaults still apply).
provider_match_pty_fault :: proc(provider: string, screen: string, phase: Provider_Fault_Phase) -> (Provider_Fault, bool) {
	d, _ := provider_descriptor(provider)
	return match_pty_fault(d.fault_rules.pty_rules, screen, phase)
}

@(private = "file")
pty_rule_applies :: proc(rule: Pty_Fault_Rule, phase: Provider_Fault_Phase) -> bool {
	return phase == .Both || rule.phase == .Both || rule.phase == phase
}

@(private = "file")
pty_rules_first_match :: proc(rules: []Pty_Fault_Rule, text, joined: string, phase: Provider_Fault_Phase) -> (Pty_Fault_Rule, bool) {
	for rule in rules {
		if rule.kind == .None || !pty_rule_applies(rule, phase) do continue
		for p in rule.patterns {
			np := provider_fault_normalize(p, context.temp_allocator)
			if np == "" do continue
			if strings.contains(text, np) || strings.contains(joined, np) do return rule, true
		}
	}
	return {}, false
}

@(private = "file")
pty_rule_fault :: proc(rule: Pty_Fault_Rule, normalized_text: string, phase: Provider_Fault_Phase) -> Provider_Fault {
	retry, has_retry := provider_fault_retry_after_from_text(normalized_text)
	if !has_retry do retry, has_retry = provider_fault_retry_at_local(normalized_text)
	known := has_retry && retry > 0
	if !has_retry do retry = rule.default_cooldown_ms
	observed := phase if phase != .Both else rule.phase
	return Provider_Fault{kind = rule.kind, scope = rule.scope, phase = observed, reason_code = rule.reason_code, retry_after_ms = retry, reset_known = known}
}

// ---- ACP matching -------------------------------------------------------------

// match_acp_fault classifies one ACP / JSON-RPC error observed in `phase`
// (session setup = Startup, a prompt turn = Runtime). provider_rules are tried
// before DEFAULT_ACP_FAULT_RULES; the first matching rule wins. A retry hint
// in data_json (retry_after_ms / retryAfterMs in ms, retry_after / retryAfter /
// retryAfterSeconds in seconds, else a future reset time: rateLimit.resetsAt,
// resetsAt, resets_at or reset_at) or in the message text (relative, else
// "try again at <local time>") overrides the rule's default cooldown and sets
// reset_known.
match_acp_fault :: proc(provider_rules: []Acp_Fault_Rule, input: Acp_Fault_Input, phase: Provider_Fault_Phase) -> (fault: Provider_Fault, ok: bool) {
	in_ := input
	data := acp_fault_data_parse(input.data_json)
	if in_.error_type == "" do in_.error_type = data.error_type
	if in_.http_status == 0 do in_.http_status = data.http_status
	message := provider_fault_normalize(input.message, context.temp_allocator)

	rule, hit := acp_rules_first_match(provider_rules, in_, message)
	if !hit do rule, hit = acp_rules_first_match(DEFAULT_ACP_FAULT_RULES, in_, message)
	if !hit do return {}, false

	retry := data.retry_after_ms
	if retry <= 0 {
		if r, has := provider_fault_retry_after_from_text(message); has do retry = r
	}
	if retry <= 0 {
		if r, has := provider_fault_retry_at_local(message); has do retry = r
	}
	known := retry > 0
	if retry <= 0 do retry = rule.default_cooldown_ms
	return Provider_Fault{kind = rule.kind, scope = rule.scope, phase = phase, reason_code = rule.reason_code, retry_after_ms = retry, reset_known = known}, true
}

// provider_match_acp_fault runs match_acp_fault with a provider's registered
// rules (none for an unknown provider: the generic defaults still apply).
provider_match_acp_fault :: proc(provider: string, input: Acp_Fault_Input, phase: Provider_Fault_Phase) -> (Provider_Fault, bool) {
	d, _ := provider_descriptor(provider)
	return match_acp_fault(d.fault_rules.acp_rules, input, phase)
}

@(private = "file")
acp_rules_first_match :: proc(rules: []Acp_Fault_Rule, input: Acp_Fault_Input, normalized_message: string) -> (Acp_Fault_Rule, bool) {
	for rule in rules {
		if rule.kind == .None do continue
		if len(rule.jsonrpc_codes) == 0 && len(rule.http_statuses) == 0 && len(rule.error_types) == 0 && len(rule.message_substrings) == 0 do continue
		if len(rule.jsonrpc_codes) > 0 && !int_in(rule.jsonrpc_codes, input.code) do continue
		if len(rule.http_statuses) > 0 && !int_in(rule.http_statuses, input.http_status) do continue
		if len(rule.error_types) > 0 {
			found := false
			for t in rule.error_types do if input.error_type != "" && strings.equal_fold(t, input.error_type) { found = true; break }
			if !found do continue
		}
		if len(rule.message_substrings) > 0 {
			found := false
			for s in rule.message_substrings {
				ns := provider_fault_normalize(s, context.temp_allocator)
				if ns != "" && strings.contains(normalized_message, ns) { found = true; break }
			}
			if !found do continue
		}
		return rule, true
	}
	return {}, false
}

@(private = "file")
int_in :: proc(values: []int, v: int) -> bool {
	for x in values do if x == v do return true
	return false
}

// What match_acp_fault reads from an error's data payload. error_type is
// allocated with the temp allocator.
@(private = "file")
Acp_Fault_Data :: struct {
	error_type:     string,
	http_status:    int,
	retry_after_ms: i64,
}

// acp_fault_data_parse reads the structured fields providers are seen to send:
// claude-agent-acp data.errorKind ("rate_limit"), codex app-server
// codexErrorInfo ("usageLimitExceeded", or an object keyed by the variant),
// claude -p json api_error ("usage_limit_reached") / api_error_type, and the
// common type / code / status / retry-after members. It looks at the top level
// and one nested "error" object. Without a retry-after member, a provider-stated
// reset time sets the hint: claude-agent-acp data.rateLimit.resetsAt, or
// resetsAt / resets_at / reset_at at the top level or one object down (epoch
// seconds or an RFC 3339 time; only a future time counts).
//
// error_type is picked in two passes so an envelope discriminator never
// shadows the real error: first the specific keys, nested "error" object
// before the top level; then the generic "type" / "code", nested first,
// ignoring envelope values such as "error" and "result". So the Anthropic API
// body {"type":"error","error":{"type":"rate_limit_error"}} reads as
// "rate_limit_error".
@(private = "file")
acp_fault_data_parse :: proc(data_json: string) -> (out: Acp_Fault_Data) {
	if strings.trim_space(data_json) == "" do return
	root, ok := jsonx.parse_body(data_json, context.temp_allocator)
	if !ok do return
	top, is_obj := root.(json.Object)
	if !is_obj do return
	nested, has_nested := top["error"].(json.Object)

	specific_keys := [?]string{"errorKind", "codexErrorInfo", "error_type", "errorType", "api_error", "api_error_type"}
	generic_keys := [?]string{"type", "code"}
	if has_nested do out.error_type = acp_fault_data_type(nested, specific_keys[:])
	if out.error_type == "" do out.error_type = acp_fault_data_type(top, specific_keys[:])
	if out.error_type == "" && has_nested do out.error_type = acp_fault_data_type(nested, generic_keys[:])
	if out.error_type == "" do out.error_type = acp_fault_data_type(top, generic_keys[:])

	acp_fault_data_read_numbers(top, &out)
	if has_nested do acp_fault_data_read_numbers(nested, &out)
	if out.retry_after_ms <= 0 do out.retry_after_ms = acp_fault_data_reset_ms(top, time.now())
	return
}

// The keys a provider states its reset time under, epoch seconds or RFC 3339.
@(private = "file")
ACP_FAULT_RESET_KEYS := [?]string{"resetsAt", "resets_at", "reset_at"}

// acp_fault_data_reset_ms is the time from now until a reset time stated in
// obj, its "rateLimit" / "rate_limit" object or any other object one level
// down; 0 when none is stated or it is not in the future. Capped at
// PROVIDER_FAULT_MAX_RETRY_MS.
@(private = "file")
acp_fault_data_reset_ms :: proc(obj: json.Object, now: time.Time) -> i64 {
	if ms := acp_fault_reset_in(obj, now); ms > 0 do return ms
	for key in ([]string{"rateLimit", "rate_limit"}) {
		if sub, ok := obj[key].(json.Object); ok {
			if ms := acp_fault_reset_in(sub, now); ms > 0 do return ms
		}
	}
	for _, v in obj {
		if sub, ok := v.(json.Object); ok {
			if ms := acp_fault_reset_in(sub, now); ms > 0 do return ms
		}
	}
	return 0
}

@(private = "file")
acp_fault_reset_in :: proc(obj: json.Object, now: time.Time) -> i64 {
	for key in ACP_FAULT_RESET_KEYS {
		if at, ok := provider_fault_reset_time(obj[key]); ok {
			ms := time.duration_milliseconds(time.diff(now, at))
			if ms >= 1 do return min(i64(ms), PROVIDER_FAULT_MAX_RETRY_MS)
		}
	}
	return 0
}

// provider_fault_reset_time reads a reset time: epoch seconds (a number; a
// value above 1e11 is taken as epoch milliseconds) or an RFC 3339 string.
provider_fault_reset_time :: proc(v: json.Value) -> (time.Time, bool) {
	#partial switch x in v {
	case json.Integer:
		if x <= 0 do return {}, false
		if x > 100_000_000_000 do return time.unix(0, i64(x) * i64(time.Millisecond)), true
		return time.unix(i64(x), 0), true
	case json.Float:
		if x <= 0 do return {}, false
		if x > 1e11 do return time.unix(0, i64(x * f64(time.Millisecond))), true
		return time.unix(0, i64(x * f64(time.Second))), true
	case json.String:
		return provider_fault_rfc3339(string(x))
	}
	return {}, false
}

// provider_fault_rfc3339 parses a whole RFC 3339 / ISO 8601 UTC-offset time.
provider_fault_rfc3339 :: proc(s: string) -> (time.Time, bool) {
	if s == "" do return {}, false
	t, consumed := time.rfc3339_to_time_utc(s)
	if consumed != len(s) do return {}, false
	return t, true
}

// acp_fault_data_type is the first usable string under keys (a codexErrorInfo
// variant object yields its variant name); "" when none. Envelope
// discriminators ("error", "result") are not error types.
@(private = "file")
acp_fault_data_type :: proc(obj: json.Object, keys: []string) -> string {
	for key in keys {
		#partial switch v in obj[key] {
		case json.String:
			if v != "" && v != "error" && v != "result" do return v
		case json.Object:
			// codexErrorInfo variants with a payload: {"httpConnectionFailed": {...}}
			for k in v do return k
		}
	}
	return ""
}

@(private = "file")
acp_fault_data_read_numbers :: proc(obj: json.Object, out: ^Acp_Fault_Data) {
	status_keys := [?]string{"status", "httpStatus", "statusCode", "httpStatusCode", "api_error_status"}
	ms_keys := [?]string{"retry_after_ms", "retryAfterMs"}
	sec_keys := [?]string{"retry_after", "retryAfter", "retryAfterSeconds", "retry_after_seconds"}
	for key in status_keys {
		if out.http_status != 0 do break
		if n, has := json_number_i64(obj[key]); has && n >= 100 && n <= 599 do out.http_status = int(n)
	}
	for key in ms_keys {
		if out.retry_after_ms > 0 do break
		if n, has := json_number_i64(obj[key]); has && n > 0 do out.retry_after_ms = min(n, PROVIDER_FAULT_MAX_RETRY_MS)
	}
	for key in sec_keys {
		if out.retry_after_ms > 0 do break
		if n, has := json_number_i64(obj[key]); has && n > 0 {
			out.retry_after_ms = min(n, PROVIDER_FAULT_MAX_RETRY_MS / PROVIDER_FAULT_SECOND_MS) * PROVIDER_FAULT_SECOND_MS
		}
	}
}

@(private = "file")
json_number_i64 :: proc(v: json.Value) -> (i64, bool) {
	#partial switch n in v {
	case json.Integer: return i64(n), true
	case json.Float:   return i64(n), true
	}
	return 0, false
}

// ---- text helpers -------------------------------------------------------------

// provider_fault_normalize lowercases ASCII, removes ANSI escape sequences
// (CSI and OSC), folds U+2018/U+2019 to '\'' and collapses whitespace runs to
// one space (join_lines: line breaks are removed instead, rejoining a word the
// terminal wrapped). The result is trimmed.
provider_fault_normalize :: proc(text: string, allocator := context.temp_allocator, join_lines := false) -> string {
	b := strings.builder_make(0, len(text), allocator)
	pending_space := false
	i := 0
	for i < len(text) {
		c := text[i]
		if c == 0x1b {
			i = ansi_escape_end(text, i)
			continue
		}
		if join_lines && (c == '\n' || c == '\r') { i += 1; continue }
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f' {
			pending_space = strings.builder_len(b) > 0
			i += 1
			continue
		}
		// U+2018 / U+2019 are E2 80 98 / E2 80 99 in UTF-8.
		out_byte := c
		width := 1
		if c == 0xe2 && i + 2 < len(text) && text[i + 1] == 0x80 && (text[i + 2] == 0x98 || text[i + 2] == 0x99) {
			out_byte = '\''
			width = 3
		} else if c >= 'A' && c <= 'Z' {
			out_byte = c + ('a' - 'A')
		}
		if pending_space { strings.write_byte(&b, ' '); pending_space = false }
		strings.write_byte(&b, out_byte)
		i += width
	}
	return strings.to_string(b)
}

// ansi_escape_end returns the index just past the escape sequence at text[i]
// (an ESC): CSI "ESC [ ... final" and OSC "ESC ] ... BEL | ESC \"; any other
// escape is ESC plus one byte.
@(private = "file")
ansi_escape_end :: proc(text: string, i: int) -> int {
	j := i + 1
	if j >= len(text) do return j
	switch text[j] {
	case '[':
		j += 1
		for j < len(text) {
			c := text[j]
			j += 1
			if c >= 0x40 && c <= 0x7e do break
		}
		return j
	case ']':
		j += 1
		for j < len(text) {
			if text[j] == 0x07 do return j + 1
			if text[j] == 0x1b && j + 1 < len(text) && text[j + 1] == '\\' do return j + 2
			j += 1
		}
		return j
	}
	return j + 1
}

// provider_fault_retry_after_from_text finds a relative retry hint in
// normalized text ("retry after 30s", "try again in 5 minutes", "resets in
// 2h", "retry-after: 120"). Absolute times are read separately by
// provider_fault_retry_at_from_text ("try again at ..."); other absolute forms
// ("resets 10:30pm (Asia/Kolkata)") are not parsed, so the rule's default
// cooldown applies. A bare number means seconds (the HTTP Retry-After
// convention). Capped at PROVIDER_FAULT_MAX_RETRY_MS.
provider_fault_retry_after_from_text :: proc(normalized: string) -> (ms: i64, ok: bool) {
	keys := [?]string{"retry after", "retry-after:", "retry-after", "retry in", "try again in", "resets in", "reset in", "wait"}
	for key in keys {
		rest := normalized
		for {
			at := strings.index(rest, key)
			if at < 0 do break
			rest = rest[at + len(key):]
			if v, has := parse_duration_prefix(rest); has do return min(v, PROVIDER_FAULT_MAX_RETRY_MS), true
		}
	}
	return 0, false
}

// parse_duration_prefix reads "<spaces><digits><spaces?><unit?>" from the start
// of s. Units: ms, s/sec/second(s), m/min/minute(s), h/hr/hour(s), d/day(s);
// none = seconds. A compound Go duration ("123h22m46s", "4m42s", "1.5s", as
// Antigravity prints "Resets in 123h22m46s") is summed.
@(private = "file")
parse_duration_prefix :: proc(s: string) -> (i64, bool) {
	i := 0
	for i < len(s) && s[i] == ' ' do i += 1
	// A Go duration ends at a non-letter (so "5min" is not "5m" + "in").
	if ms, n, ok := provider_fault_go_duration(s[i:]); ok && ms > 0 {
		if end := i + n; end >= len(s) || !(s[end] >= 'a' && s[end] <= 'z') do return ms, true
	}
	start := i
	n: i64 = 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' && i - start < 9 {
		n = n * 10 + i64(s[i] - '0')
		i += 1
	}
	if i == start || n <= 0 do return 0, false
	if i < len(s) && s[i] >= '0' && s[i] <= '9' do return 0, false // more than 9 digits
	for i < len(s) && s[i] == ' ' do i += 1
	u := i
	for i < len(s) && s[i] >= 'a' && s[i] <= 'z' do i += 1
	unit := s[u:i]
	switch unit {
	case "ms", "msec", "millisecond", "milliseconds":        return n, true
	case "", "s", "sec", "secs", "second", "seconds":        return n * PROVIDER_FAULT_SECOND_MS, true
	case "m", "min", "mins", "minute", "minutes":            return n * PROVIDER_FAULT_MINUTE_MS, true
	case "h", "hr", "hrs", "hour", "hours":                  return n * PROVIDER_FAULT_HOUR_MS, true
	case "d", "day", "days":                                 return n * PROVIDER_FAULT_DAY_MS, true
	}
	return 0, false
}

// provider_fault_go_duration reads a Go time.Duration string ("123h22m46s",
// "9.317305536s", "500ms") from the start of s: one or more <number><unit>
// parts with no spaces, units h, m, s, ms, us/µs/μs, ns. ms is the summed
// length in milliseconds (fractions truncated), capped at
// PROVIDER_FAULT_MAX_RETRY_MS; consumed is the number of bytes read. ok is
// false when s does not start with such a part.
provider_fault_go_duration :: proc(s: string) -> (ms: i64, consumed: int, ok: bool) {
	total: f64 = 0
	i := 0
	for {
		j := i
		digits_start := j
		whole: f64 = 0
		for j < len(s) && s[j] >= '0' && s[j] <= '9' && j - digits_start < 12 {
			whole = whole * 10 + f64(s[j] - '0')
			j += 1
		}
		if j == digits_start || (j < len(s) && s[j] >= '0' && s[j] <= '9') do break
		if j + 1 < len(s) && s[j] == '.' && s[j + 1] >= '0' && s[j + 1] <= '9' {
			j += 1
			scale: f64 = 0.1
			for j < len(s) && s[j] >= '0' && s[j] <= '9' {
				whole += f64(s[j] - '0') * scale
				scale /= 10
				j += 1
			}
		}
		unit_ms: f64
		switch {
		case strings.has_prefix(s[j:], "ms"):        unit_ms = 1; j += 2
		case strings.has_prefix(s[j:], "ns"):        unit_ms = 1e-6; j += 2
		case strings.has_prefix(s[j:], "us"):        unit_ms = 1e-3; j += 2
		case strings.has_prefix(s[j:], "\u00b5s"):   unit_ms = 1e-3; j += 3 // µ (U+00B5)
		case strings.has_prefix(s[j:], "\u03bcs"):   unit_ms = 1e-3; j += 3 // μ (U+03BC)
		case strings.has_prefix(s[j:], "h"):         unit_ms = f64(PROVIDER_FAULT_HOUR_MS); j += 1
		case strings.has_prefix(s[j:], "m"):         unit_ms = f64(PROVIDER_FAULT_MINUTE_MS); j += 1
		case strings.has_prefix(s[j:], "s"):         unit_ms = f64(PROVIDER_FAULT_SECOND_MS); j += 1
		case:                                        unit_ms = 0
		}
		if unit_ms == 0 do break
		total += whole * unit_ms
		i = j
		ok = true
	}
	if !ok do return 0, 0, false
	return i64(min(total, f64(PROVIDER_FAULT_MAX_RETRY_MS))), i, true
}

// ---- absolute retry times ---------------------------------------------------------

// provider_fault_retry_at_local is provider_fault_retry_at_from_text at the
// current time in the bridge host's time zone, where a CLI that prints a
// local reset time (Codex) runs. ok is false when the text states none, the
// zone cannot be loaded, or the time is not in the future.
provider_fault_retry_at_local :: proc(normalized: string) -> (ms: i64, ok: bool) {
	if !strings.contains(normalized, PROVIDER_FAULT_RETRY_AT_KEY) do return 0, false
	context.allocator = context.temp_allocator
	tz, loaded := timezone.region_load("local") // nil (UTC) when the host zone is UTC
	if !loaded do return 0, false
	return provider_fault_retry_at_from_text(normalized, time.now(), tz)
}

PROVIDER_FAULT_RETRY_AT_KEY :: "try again at"

// provider_fault_retry_at_from_text reads the absolute retry time that Codex
// prints in normalized text, "try again at dec 10th, 2026 1:27 pm" (another
// day) or "try again at 1:27 pm" (today), as wall-clock time in tz (nil =
// UTC), and returns the time from now until it. A 24-hour "13:27" is accepted
// too. ok is false when no such time is stated or it is not in the future.
// Capped at PROVIDER_FAULT_MAX_RETRY_MS.
provider_fault_retry_at_from_text :: proc(normalized: string, now: time.Time, tz: ^datetime.TZ_Region) -> (ms: i64, ok: bool) {
	rest := normalized
	for {
		at := strings.index(rest, PROVIDER_FAULT_RETRY_AT_KEY)
		if at < 0 do return 0, false
		rest = rest[at + len(PROVIDER_FAULT_RETRY_AT_KEY):]
		wall, parsed := retry_at_parse(rest)
		if !parsed do continue
		if !wall.has_date {
			today, today_ok := timezone.datetime_to_tz(time_to_datetime_or_zero(now), tz)
			if !today_ok do continue
			wall.year, wall.month, wall.day = int(today.year), int(today.month), int(today.day)
		}
		target, converted := retry_at_to_utc(wall, tz)
		if !converted do continue
		diff := time.duration_milliseconds(time.diff(now, target))
		if diff < 1 do return 0, false
		return min(i64(diff), PROVIDER_FAULT_MAX_RETRY_MS), true
	}
}

// A wall-clock time as printed; the date is absent for a same-day time.
@(private = "file")
Retry_At_Wall :: struct {
	has_date:                             bool,
	year, month, day, hour, minute: int,
}

@(private = "file")
RETRY_AT_MONTHS := [12]string{"jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"}

// retry_at_parse reads "[<month> <day>[st|nd|rd|th][,] <yyyy> ]<h>:<mm>[ am|pm]"
// from the start of s (leading spaces skipped). The month is its English
// name or 3-letter abbreviation.
@(private = "file")
retry_at_parse :: proc(s: string) -> (out: Retry_At_Wall, ok: bool) {
	i := skip_spaces(s, 0)
	if i + 3 <= len(s) {
		for name, m in RETRY_AT_MONTHS do if s[i:i + 3] == name {
			j := i + 3
			for j < len(s) && s[j] >= 'a' && s[j] <= 'z' do j += 1
			j = skip_spaces(s, j)
			day, n := read_digits(s[j:], 2)
			if n == 0 do return {}, false
			j += n
			for suffix in ([]string{"st", "nd", "rd", "th"}) do if strings.has_prefix(s[j:], suffix) { j += 2; break }
			if j < len(s) && s[j] == ',' do j += 1
			j = skip_spaces(s, j)
			year, yn := read_digits(s[j:], 4)
			if yn != 4 do return {}, false
			out.has_date, out.year, out.month, out.day = true, year, m + 1, day
			i = skip_spaces(s, j + yn)
			break
		}
	}
	hour, hn := read_digits(s[i:], 2)
	if hn == 0 || i + hn >= len(s) || s[i + hn] != ':' do return {}, false
	i += hn + 1
	minute, mn := read_digits(s[i:], 2)
	if mn != 2 || minute > 59 do return {}, false
	i = skip_spaces(s, i + mn)
	switch {
	case strings.has_prefix(s[i:], "am") || strings.has_prefix(s[i:], "pm"):
		if hour < 1 || hour > 12 do return {}, false
		if i + 2 < len(s) && s[i + 2] >= 'a' && s[i + 2] <= 'z' do return {}, false
		hour %= 12
		if s[i] == 'p' do hour += 12
	case hour > 23:
		return {}, false
	}
	out.hour, out.minute = hour, minute
	return out, true
}

@(private = "file")
skip_spaces :: proc(s: string, i: int) -> int {
	j := i
	for j < len(s) && s[j] == ' ' do j += 1
	return j
}

// read_digits reads up to max_digits leading ASCII digits; n is how many.
@(private = "file")
read_digits :: proc(s: string, max_digits: int) -> (value, n: int) {
	for n < len(s) && n < max_digits && s[n] >= '0' && s[n] <= '9' {
		value = value * 10 + int(s[n] - '0')
		n += 1
	}
	if n < len(s) && s[n] >= '0' && s[n] <= '9' do return 0, 0 // too many digits
	return
}

// retry_at_to_utc is the instant a wall-clock time in tz names. The zone's
// offset is looked up at the wall time read as UTC, then once more at the
// adjusted instant, so a DST change between the two is honoured.
@(private = "file")
retry_at_to_utc :: proc(w: Retry_At_Wall, tz: ^datetime.TZ_Region) -> (time.Time, bool) {
	dt := datetime.DateTime{
		date = {year = i64(w.year), month = i8(w.month), day = i8(w.day)},
		time = {hour = i8(w.hour), minute = i8(w.minute)},
	}
	wall, ok := time.datetime_to_time(dt)
	if !ok do return {}, false
	wall_s := time.to_unix_seconds(wall)
	off, off_ok := tz_offset_seconds(tz, wall)
	if !off_ok do return {}, false
	t := time.unix(wall_s - off, 0)
	if off2, ok2 := tz_offset_seconds(tz, t); ok2 && off2 != off do t = time.unix(wall_s - off2, 0)
	return t, true
}

// tz_offset_seconds is tz's UTC offset at instant t (0 for nil = UTC).
@(private = "file")
tz_offset_seconds :: proc(tz: ^datetime.TZ_Region, t: time.Time) -> (i64, bool) {
	if tz == nil do return 0, true
	local, ok := timezone.datetime_to_tz(time_to_datetime_or_zero(t), tz)
	if !ok do return 0, false
	local.tz = nil
	lt, lt_ok := time.datetime_to_time(local)
	if !lt_ok do return 0, false
	return time.to_unix_seconds(lt) - time.to_unix_seconds(t), true
}

@(private = "file")
time_to_datetime_or_zero :: proc(t: time.Time) -> datetime.DateTime {
	dt, _ := time.time_to_datetime(t)
	return dt
}
