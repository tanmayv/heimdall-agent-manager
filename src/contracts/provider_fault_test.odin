package contracts

import "core:fmt"
import "core:testing"
import "core:time"
import "core:time/datetime"

// Real outputs captured by probe task_18ef08fe06d561b4 (2026-12-07, sanitized).
@(private = "file") CLAUDE_QUOTA_TUI :: "  \x1b[31m⎿  You've hit your weekly limit · resets 10:30pm (Asia/Kolkata)\x1b[0m\n⚠ Usage limit reached · limit resets 10:30pm   Continuing automatically at 10:30pm · Esc to cancel"
@(private = "file") CODEX_QUOTA_TUI :: "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 10th, 2026 1:27 PM."
@(private = "file") KIRO_AUTH_TUI :: "You are not logged in. Login now?\n❯ Yes\n  No"
@(private = "file") PI_QUOTA_TUI :: "Error: Codex error: The usage limit has been reached\nIf this looks like a pi bug, use /bug to send a report to the developers."
@(private = "file") PI_AUTH_TUI :: "Error: No API key found for anthropic.\nUse /login to log into a provider via OAuth or API key."
// agy 1.5.25 (riverwood, 2026-12-08): the ACP chat line and the session log's
// error-step text for an exhausted Google account.
@(private = "file") AGY_QUOTA_CHAT :: "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.\n"
@(private = "file") AGY_QUOTA_STEP :: "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.\u001aHTTP 429 Too Many Requests\n\n{\n  \"error\": {\n    \"code\": 429,\n    \"details\": [{\"@type\": \"type.googleapis.com/google.rpc.ErrorInfo\", \"reason\": \"QUOTA_EXHAUSTED\"}],\n    \"status\": \"RESOURCE_EXHAUSTED\"\n  }\n}"
// t3code AntigravityTurnOutcome.test.ts samples (agy 1.4.5 and 1.5).
@(private = "file") AGY_T3_QUOTA :: "Error 429, Message: Quota exhausted for test model., Status: RESOURCE_EXHAUSTED, Details: [map[@type:type.googleapis.com/google.rpc.ErrorInfo domain:googleapis.com metadata:map[quotaResetDelay:3600s] reason:QUOTA_EXHAUSTED]]"
@(private = "file") AGY_T3_RATE :: "Error 429, Message: Resource has been exhausted (e.g. check quota)., Status: RESOURCE_EXHAUSTED, Details: [map[@type:type.googleapis.com/google.rpc.ErrorInfo domain:cloudcode-pa.googleapis.com reason:RATE_LIMIT_EXCEEDED] map[@type:type.googleapis.com/google.rpc.RetryInfo retryDelay:42s]]"
@(private = "file") AGY_T3_STATUS_QUOTA :: "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4m42s."

@(test)
test_provider_fault_names_round_trip :: proc(t: ^testing.T) {
	for name, k in PROVIDER_FAULT_KIND_NAMES {
		got, ok := provider_fault_kind_parse(name)
		if k == .None {
			testing.expect(t, !ok)
			continue
		}
		testing.expectf(t, ok && got == k, "%s -> %v", name, got)
	}
	for name, s in PROVIDER_FAULT_SCOPE_NAMES {
		got, ok := provider_fault_scope_parse(name)
		testing.expect(t, ok && got == s)
	}
	for name, p in PROVIDER_FAULT_PHASE_NAMES {
		got, ok := provider_fault_phase_parse(name)
		testing.expect(t, ok && got == p)
	}
	k, ok := provider_fault_kind_parse("from_the_future")
	testing.expect(t, !ok && k == .None)
	s, sok := provider_fault_scope_parse("galaxy")
	testing.expect(t, !sok && s == .Entry)
}

@(test)
test_default_and_registered_fault_rules_are_valid :: proc(t: ^testing.T) {
	testing.expect(t, provider_fault_rules_valid({pty_rules = DEFAULT_PTY_FAULT_RULES, acp_rules = DEFAULT_ACP_FAULT_RULES}))
	for d in provider_descriptors() {
		testing.expectf(t, provider_fault_rules_valid(d.fault_rules), "%s fault_rules invalid", d.provider)
	}
	// Loose generic text must not fire mid-session.
	for r in DEFAULT_PTY_FAULT_RULES do testing.expect_value(t, r.phase, Provider_Fault_Phase.Startup)

	testing.expect(t, !provider_fault_rules_valid({pty_rules = {{kind = .Auth_Required, reason_code = "x"}}}))                      // no pattern
	testing.expect(t, !provider_fault_rules_valid({pty_rules = {{kind = .None, reason_code = "x", patterns = {"a"}}}}))             // no kind
	testing.expect(t, !provider_fault_rules_valid({pty_rules = {{kind = .Fatal, reason_code = "Bad Code", patterns = {"a"}}}}))     // reason code
	testing.expect(t, !provider_fault_rules_valid({acp_rules = {{kind = .Fatal, reason_code = "x"}}}))                              // no criterion
	testing.expect(t, !provider_fault_rules_valid({acp_rules = {{kind = .Fatal, reason_code = "x", error_types = {" "}}}}))         // blank type
}

@(test)
test_provider_fault_normalize :: proc(t: ^testing.T) {
	testing.expect_value(t, provider_fault_normalize("  \x1b[1;31mYou’ve\x1b[0m   HIT\n\tyour  \x1b]0;title\x07Limit  "), "you've hit your limit")
	testing.expect_value(t, provider_fault_normalize("usa\nge limit", join_lines = true), "usage limit")
	testing.expect_value(t, provider_fault_normalize("‘Quoted’ ⎿ ❯"), "'quoted' ⎿ ❯") // other UTF-8 is kept
	testing.expect_value(t, provider_fault_normalize(""), "")
}

@(test)
test_match_pty_fault_observed_provider_outputs :: proc(t: ^testing.T) {
	Case :: struct {
		provider, screen: string,
		phase:            Provider_Fault_Phase,
		kind:             Provider_Fault_Kind,
		scope:            Provider_Fault_Scope,
		reason:           string,
	}
	cases := []Case{
		{"claude", CLAUDE_QUOTA_TUI, .Runtime, .Quota_Exhausted, .Profile, "claude_usage_limit"},
		{"claude", "Select login method:\n 1. Claude account", .Startup, .Auth_Required, .Profile, "claude_auth_required"},
		{"codex", CODEX_QUOTA_TUI, .Runtime, .Quota_Exhausted, .Profile, "codex_usage_limit"},
		{"kiro", KIRO_AUTH_TUI, .Startup, .Auth_Required, .Profile, "kiro_auth_required"},
		{"pi", PI_QUOTA_TUI, .Runtime, .Quota_Exhausted, .Profile, "pi_usage_limit"},
		{"pi", PI_AUTH_TUI, .Runtime, .Auth_Required, .Profile, "pi_auth_required"},
		{"copilot", "Authorization error. Your credentials may be expired or invalid.", .Startup, .Auth_Required, .Profile, "copilot_auth_required"},
		{"antigravity", AGY_QUOTA_CHAT, .Runtime, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
		{"antigravity", AGY_QUOTA_STEP, .Runtime, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
		{"antigravity", AGY_T3_QUOTA, .Runtime, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
		{"antigravity", AGY_T3_RATE, .Runtime, .Rate_Limited, .Entry, "antigravity_rate_limited"},
		{"antigravity", AGY_T3_STATUS_QUOTA, .Startup, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
	}
	for c in cases {
		f, ok := provider_match_pty_fault(c.provider, c.screen, c.phase)
		testing.expectf(t, ok, "%s: no fault", c.provider)
		testing.expectf(t, f.kind == c.kind && f.scope == c.scope && f.reason_code == c.reason, "%s: got %v", c.provider, f)
		testing.expectf(t, f.phase == c.phase, "%s: phase %v", c.provider, f.phase)
	}
	// Absolute reset times are not parsed: the rule's default cooldown applies.
	f, _ := provider_match_pty_fault("claude", CLAUDE_QUOTA_TUI, .Runtime)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
	testing.expect(t, !f.reset_known, "a rule default is not a stated reset")
	// Auth has no default cooldown (cleared by login, not time).
	f, _ = provider_match_pty_fault("kiro", KIRO_AUTH_TUI, .Startup)
	testing.expect_value(t, f.retry_after_ms, i64(0))
}

@(test)
test_match_pty_fault_provider_rules_before_generic :: proc(t: ^testing.T) {
	// "usage limit" is also a generic Startup quota pattern; the provider rule wins.
	f, ok := provider_match_pty_fault("codex", CODEX_QUOTA_TUI, .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "codex_usage_limit")
	// Without provider rules the same text falls to the generic default.
	f, ok = match_pty_fault(nil, CODEX_QUOTA_TUI, .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "quota_exhausted")
	testing.expect_value(t, f.scope, Provider_Fault_Scope.Profile)
	// An unknown (catalog-only) provider gets the generic defaults too.
	f, ok = provider_match_pty_fault("future-cli", "Error: Not logged in", .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Auth_Required)
	testing.expect_value(t, f.reason_code, "auth_required")
	// The first matching provider rule wins, in declaration order.
	rules := []Pty_Fault_Rule{
		{kind = .Rate_Limited, scope = .Entry, phase = .Both, reason_code = "first", patterns = {"slow down"}},
		{kind = .Quota_Exhausted, scope = .Provider, phase = .Both, reason_code = "second", patterns = {"slow down"}},
	}
	f, ok = match_pty_fault(rules, "please SLOW   down", .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "first")
}

@(test)
test_match_pty_fault_phases :: proc(t: ^testing.T) {
	// Generic patterns are Startup only: an agent writing about rate limits
	// mid-session is not a fault.
	_, ok := match_pty_fault(nil, "I added retry handling for the rate limit and unauthorized cases.", .Runtime)
	testing.expect(t, !ok)
	f, hit := match_pty_fault(nil, "Error: rate limit exceeded", .Startup)
	testing.expect(t, hit)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Rate_Limited)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_RATE_COOLDOWN_MS)

	startup_only := []Pty_Fault_Rule{{kind = .Auth_Required, phase = .Startup, reason_code = "s", patterns = {"sign in"}}}
	runtime_only := []Pty_Fault_Rule{{kind = .Auth_Required, phase = .Runtime, reason_code = "r", patterns = {"sign in"}}}
	_, ok = match_pty_fault(startup_only, "Sign in", .Runtime)
	testing.expect(t, !ok)
	f, ok = match_pty_fault(runtime_only, "Sign in", .Runtime)
	testing.expect(t, ok && f.reason_code == "r")
	_, ok = match_pty_fault(runtime_only, "Sign in", .Startup)
	testing.expect(t, !ok)
	_, ok = match_pty_fault(nil, "   \n  ", .Startup)
	testing.expect(t, !ok)
	// A wrapped word still matches.
	f, ok = match_pty_fault(nil, "quota exce\neded for project", .Startup)
	testing.expect(t, ok && f.kind == .Quota_Exhausted)
}

@(test)
test_provider_fault_retry_after_from_text :: proc(t: ^testing.T) {
	Case :: struct { text: string, ms: i64, ok: bool }
	cases := []Case{
		{"rate limited. retry after 30s", 30 * PROVIDER_FAULT_SECOND_MS, true},
		{"please try again in 5 minutes.", 5 * PROVIDER_FAULT_MINUTE_MS, true},
		{"limit resets in 2h", 2 * PROVIDER_FAULT_HOUR_MS, true},
		{"retry-after: 120", 120 * PROVIDER_FAULT_SECOND_MS, true},
		{"retry in 1500ms", 1500, true},
		{"wait 3 days", 3 * PROVIDER_FAULT_DAY_MS, true},
		{"try again in 400 days", PROVIDER_FAULT_MAX_RETRY_MS, true},
		{"resets 10:30pm (asia/kolkata)", 0, false},
		{"try again at dec 10th, 2026 1:27 pm", 0, false},
		{"retry after 1234567890123 seconds", 0, false},
		{"retry after soon", 0, false},
		{"try again in 5 fortnights", 0, false},
	}
	for c in cases {
		ms, ok := provider_fault_retry_after_from_text(c.text)
		testing.expectf(t, ok == c.ok && ms == c.ms, "%q: got %d,%v", c.text, ms, ok)
	}
	f, _ := match_pty_fault(nil, "Too many requests. Retry after 45 seconds.", .Startup)
	testing.expect_value(t, f.retry_after_ms, 45 * PROVIDER_FAULT_SECOND_MS)
}

@(test)
test_match_acp_fault_observed_provider_errors :: proc(t: ^testing.T) {
	// claude-agent-acp session/prompt error.
	claude := Acp_Fault_Input{
		code = -32603, message = "Internal error: You've hit your weekly limit · resets 10:30pm (Asia/Kolkata)",
		data_json = `{"errorKind":"rate_limit"}`,
	}
	f, ok := provider_match_acp_fault("claude", claude, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Quota_Exhausted)
	testing.expect_value(t, f.scope, Provider_Fault_Scope.Profile)
	testing.expect_value(t, f.reason_code, "claude_usage_limit")
	testing.expect_value(t, f.phase, Provider_Fault_Phase.Runtime)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
	// Generic fallback reads the same errorKind as a short rate limit.
	f, ok = match_acp_fault(nil, claude, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Rate_Limited)

	// codex app-server error notification (error object passed as data).
	codex := Acp_Fault_Input{
		message = "You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage ...",
		data_json = `{"error":{"message":"…","codexErrorInfo":"usageLimitExceeded","additionalDetails":null},"willRetry":false}`,
	}
	f, ok = provider_match_acp_fault("codex", codex, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "codex_usage_limit")
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Quota_Exhausted)
	// codexErrorInfo variant carrying a payload object.
	f, ok = provider_match_acp_fault("codex", {data_json = `{"codexErrorInfo":{"unauthorized":{"status":401}}}`}, .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "codex_auth_required")

	// kiro session/new: -32000 with no data.
	kiro := Acp_Fault_Input{code = -32000, message = "Authentication required. Not logged in. Set the KIRO_API_KEY environment variable or run `kiro-cli login` first. Then reconnect to start the Kiro agent."}
	f, ok = provider_match_acp_fault("kiro", kiro, .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.reason_code, "kiro_auth_required")
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Auth_Required)
	testing.expect_value(t, f.retry_after_ms, i64(0))
	// An unknown provider's -32000 still reads as auth via the generic rules.
	f, ok = provider_match_acp_fault("future-cli", {code = -32000, message = "boom"}, .Startup)
	testing.expect(t, ok && f.kind == .Auth_Required && f.reason_code == "auth_required")
}

@(test)
test_match_acp_fault_generic_rules :: proc(t: ^testing.T) {
	Case :: struct { input: Acp_Fault_Input, kind: Provider_Fault_Kind, ok: bool }
	cases := []Case{
		{{code = -32603, data_json = `{"status":429}`}, .Rate_Limited, true},
		{{code = -32603, http_status = 401}, .Auth_Required, true},
		{{code = -32603, error_type = "insufficient_quota"}, .Quota_Exhausted, true},
		{{code = -32602, error_type = "MODEL_NOT_FOUND"}, .Model_Unavailable, true},
		{{code = -32603, message = "The model `x` is not available"}, .None, false},
		{{code = -32603, message = "Model not found: gpt-9"}, .Model_Unavailable, true},
		// A quota message beats -32000's auth meaning.
		{{code = -32000, message = "You exceeded your current quota"}, .Quota_Exhausted, true},
		{{code = -32603, message = "unexpected EOF"}, .None, false},
		{{code = -32603, data_json = "not json"}, .None, false},
	}
	for c in cases {
		f, ok := match_acp_fault(nil, c.input, .Runtime)
		testing.expectf(t, ok == c.ok && f.kind == c.kind, "%v: got %v %v", c.input, f.kind, ok)
	}
}

@(test)
test_match_acp_fault_retry_after :: proc(t: ^testing.T) {
	f, ok := match_acp_fault(nil, {code = -32603, data_json = `{"errorKind":"rate_limit","retryAfter":12}`}, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.retry_after_ms, 12 * PROVIDER_FAULT_SECOND_MS)
	f, _ = match_acp_fault(nil, {code = -32603, data_json = `{"error":{"type":"rate_limit_error","retry_after_ms":2500}}`}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, i64(2500))
	f, _ = match_acp_fault(nil, {code = -32603, message = "Rate limit reached, try again in 20s"}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, 20 * PROVIDER_FAULT_SECOND_MS)
	f, _ = match_acp_fault(nil, {code = -32603, error_type = "rate_limit"}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_RATE_COOLDOWN_MS)
	f, _ = match_acp_fault(nil, {code = -32603, data_json = `{"errorKind":"rate_limit","retryAfter":999999999}`}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_MAX_RETRY_MS)
}

@(test)
test_match_acp_fault_rule_criteria_are_anded :: proc(t: ^testing.T) {
	rules := []Acp_Fault_Rule{
		{kind = .Fatal, scope = .Provider, reason_code = "both", jsonrpc_codes = {-32001}, message_substrings = {"banned"}},
	}
	f, ok := match_acp_fault(rules, {code = -32001, message = "Account BANNED"}, .Startup)
	testing.expect(t, ok && f.reason_code == "both" && f.scope == .Provider)
	_, ok = match_acp_fault(rules, {code = -32001, message = "other"}, .Startup)
	testing.expect(t, !ok)
	_, ok = match_acp_fault(rules, {code = -32002, message = "banned"}, .Startup)
	testing.expect(t, !ok)
}

@(test)
test_match_acp_fault_envelope_type_does_not_shadow_error :: proc(t: ^testing.T) {
	// Anthropic API error bodies: the top-level "type":"error" is an envelope.
	f, ok := match_acp_fault(nil, {code = -32603, data_json = `{"type":"error","error":{"type":"rate_limit_error","message":"x"}}`}, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Rate_Limited)
	f, ok = match_acp_fault(nil, {code = -32603, data_json = `{"type":"error","error":{"type":"authentication_error"}}`}, .Startup)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Auth_Required)
	// A specific key at the top level beats a generic nested type.
	f, ok = match_acp_fault(nil, {code = -32603, data_json = `{"errorKind":"rate_limit","error":{"type":"invalid_request_error"}}`}, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Rate_Limited)
	// claude -p --output-format json result (observed): api_error is read, so
	// the claude usage_limit_reached rule is reachable from that payload.
	claude_p := `{"type":"result","subtype":"success","is_error":true,"terminal_reason":"api_error","api_error_status":429,"api_error_type":"rate_limit_error","api_error":"usage_limit_reached","result":"You've hit your weekly limit"}`
	f, ok = provider_match_acp_fault("claude", {data_json = claude_p}, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Quota_Exhausted)
	testing.expect_value(t, f.reason_code, "claude_usage_limit")
	f, ok = match_acp_fault(nil, {data_json = claude_p}, .Runtime) // generic: quota too
	testing.expect(t, ok && f.kind == .Quota_Exhausted)
	// codex exec --json error event: envelope type only, message decides.
	f, ok = provider_match_acp_fault("codex", {data_json = `{"type":"error","message":"x"}`, message = "You’ve hit your usage limit. Visit …"}, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.kind, Provider_Fault_Kind.Quota_Exhausted)
	// An envelope alone classifies nothing.
	_, ok = match_acp_fault(nil, {code = -32603, data_json = `{"type":"error"}`}, .Runtime)
	testing.expect(t, !ok)
}

// Antigravity at runtime: only its own error renderings match, never an agent's
// prose about rate limits or quotas; the reset hint is the compound duration.
@(test)
test_antigravity_pty_rules_runtime :: proc(t: ^testing.T) {
	f, ok := provider_match_pty_fault("antigravity", AGY_QUOTA_CHAT, .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.retry_after_ms, 123 * PROVIDER_FAULT_HOUR_MS + 22 * PROVIDER_FAULT_MINUTE_MS + 46 * PROVIDER_FAULT_SECOND_MS)
	f, ok = provider_match_pty_fault("antigravity", AGY_T3_RATE, .Runtime)
	testing.expect(t, ok && f.retry_after_ms == PROVIDER_FAULT_RATE_COOLDOWN_MS, "a rate limit without a reset keeps the default")
	prose := []string{
		"I hit a rate limit earlier, so I will retry after the build finishes.",
		"The API returns 429 Too Many Requests when the quota is exceeded; handle RESOURCE_EXHAUSTED in the client.",
	}
	for text in prose {
		_, hit := provider_match_pty_fault("antigravity", text, .Runtime)
		testing.expectf(t, !hit, "agent prose matched: %q", text)
	}
}

@(test)
test_antigravity_acp_rules :: proc(t: ^testing.T) {
	Case :: struct { input: Acp_Fault_Input, kind: Provider_Fault_Kind, scope: Provider_Fault_Scope, reason: string }
	cases := []Case{
		// What the bridge's session-log reader builds (acp_turn_outcome_antigravity.odin).
		{{error_type = "QUOTA_EXHAUSTED", message = AGY_QUOTA_STEP, data_json = `{"status":429}`}, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
		{{error_type = "RESOURCE_EXHAUSTED", message = "Resource has been exhausted (e.g. check quota).", data_json = `{"status":429}`}, .Rate_Limited, .Entry, "antigravity_rate_limited"},
		{{error_type = "VALIDATION_REQUIRED", message = "Verify your account to continue.", data_json = `{"status":403}`}, .Auth_Required, .Profile, "antigravity_verification_required"},
		// A JSON-RPC error carrying the same text.
		{{code = -32603, message = AGY_T3_STATUS_QUOTA}, .Quota_Exhausted, .Entry, "antigravity_quota_exhausted"},
		{{code = -32603, message = "RESOURCE_EXHAUSTED: try later"}, .Rate_Limited, .Entry, "antigravity_rate_limited"},
	}
	for c in cases {
		f, ok := provider_match_acp_fault("antigravity", c.input, .Runtime)
		testing.expectf(t, ok && f.kind == c.kind && f.scope == c.scope && f.reason_code == c.reason, "%v: got %v %v", c.input.error_type, f, ok)
	}
	// The real string's reset ("Resets in 123h22m46s") becomes the cooldown.
	f, _ := provider_match_acp_fault("antigravity", {error_type = "QUOTA_EXHAUSTED", message = AGY_QUOTA_STEP}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, 123 * PROVIDER_FAULT_HOUR_MS + 22 * PROVIDER_FAULT_MINUTE_MS + 46 * PROVIDER_FAULT_SECOND_MS)
	testing.expect(t, f.reset_known, "Resets in is the provider's stated reset")
	// A structured hint wins over the text.
	f, _ = provider_match_acp_fault("antigravity", {error_type = "QUOTA_EXHAUSTED", message = AGY_QUOTA_STEP, data_json = `{"retry_after_ms":5000}`}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, i64(5000))
	testing.expect(t, f.reset_known)
	// No reset in the text: the rule default, not a stated reset.
	f, _ = provider_match_acp_fault("antigravity", {error_type = "QUOTA_EXHAUSTED", message = "Individual quota reached."}, .Runtime)
	testing.expect(t, f.kind == .Quota_Exhausted && f.retry_after_ms == PROVIDER_FAULT_QUOTA_COOLDOWN_MS && !f.reset_known, "default-duration quota")
}

@(test)
test_provider_fault_compound_durations :: proc(t: ^testing.T) {
	Case :: struct { text: string, ms: i64, ok: bool }
	cases := []Case{
		{"resets in 123h22m46s.", 123 * PROVIDER_FAULT_HOUR_MS + 22 * PROVIDER_FAULT_MINUTE_MS + 46 * PROVIDER_FAULT_SECOND_MS, true},
		{"resets in 4m42s.", 4 * PROVIDER_FAULT_MINUTE_MS + 42 * PROVIDER_FAULT_SECOND_MS, true},
		{"retry after 1m30s", 90 * PROVIDER_FAULT_SECOND_MS, true},
		{"retry after 1.5s", 1500, true},
		{"retry in 2h500ms", 2 * PROVIDER_FAULT_HOUR_MS + 500, true},
		// A long unit word is still the old single-number form.
		{"try again in 5min", 5 * PROVIDER_FAULT_MINUTE_MS, true},
		{"try again in 5 minutes", 5 * PROVIDER_FAULT_MINUTE_MS, true},
		{"resets in 9999h", PROVIDER_FAULT_MAX_RETRY_MS, true},
	}
	for c in cases {
		ms, ok := provider_fault_retry_after_from_text(c.text)
		testing.expectf(t, ok == c.ok && ms == c.ms, "%q: got %d,%v", c.text, ms, ok)
	}
	Go :: struct { text: string, ms: i64, consumed: int, ok: bool }
	gos := []Go{
		{"122h59m9.317305536s", 122 * PROVIDER_FAULT_HOUR_MS + 59 * PROVIDER_FAULT_MINUTE_MS + 9317, 19, true},
		{"442749.317305536s\"", 442749317, 17, true},
		{"42s]", 42 * PROVIDER_FAULT_SECOND_MS, 3, true},
		{"1500\u00b5s", 1, 7, true},
		{"5 minutes", 0, 0, false},
		{"h5", 0, 0, false},
	}
	for c in gos {
		ms, n, ok := provider_fault_go_duration(c.text)
		testing.expectf(t, ok == c.ok && ms == c.ms && n == c.consumed, "%q: got %d,%d,%v", c.text, ms, n, ok)
	}
}

// A provider-stated reset time (claude-agent-acp data.rateLimit.resetsAt,
// resetsAt / resets_at / reset_at) sets the cooldown when no retry-after is
// given; a past or garbled time keeps the rule default.
@(test)
test_match_acp_fault_reset_time :: proc(t: ^testing.T) {
	now := time.now()
	in_hour := time.time_to_unix(now) + 3600
	near :: proc(got, want: i64) -> bool { return got <= want && got > want - 5 * PROVIDER_FAULT_SECOND_MS }
	hour := PROVIDER_FAULT_HOUR_MS
	data := []string{
		fmt.tprintf(`{{"errorKind":"rate_limit","rateLimit":{{"resetsAt":%d}}}}`, in_hour),
		fmt.tprintf(`{{"errorKind":"rate_limit","resetsAt":%d}}`, in_hour),
		fmt.tprintf(`{{"error":{{"type":"rate_limit_error","resets_at":%d}}}}`, in_hour),
		fmt.tprintf(`{{"errorKind":"rate_limit","reset_at":"%s"}}`, iso(time.time_add(now, time.Hour))),
		fmt.tprintf(`{{"errorKind":"rate_limit","rateLimit":{{"resetsAt":%d}}}}`, in_hour * 1000),
	}
	for d in data {
		f, ok := match_acp_fault(nil, {code = -32603, data_json = d}, .Runtime)
		testing.expectf(t, ok && near(f.retry_after_ms, hour) && f.reset_known, "%s: got %d", d, f.retry_after_ms)
	}
	// Capped at the 7-day maximum.
	far := fmt.tprintf(`{{"errorKind":"rate_limit","resetsAt":%d}}`, time.time_to_unix(now) + 30 * 86400)
	f, _ := match_acp_fault(nil, {code = -32603, data_json = far}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_MAX_RETRY_MS)
	// A retry-after member wins over a reset time.
	both := fmt.tprintf(`{{"errorKind":"rate_limit","retryAfter":12,"resetsAt":%d}}`, in_hour)
	f, _ = match_acp_fault(nil, {code = -32603, data_json = both}, .Runtime)
	testing.expect_value(t, f.retry_after_ms, 12 * PROVIDER_FAULT_SECOND_MS)
	testing.expect(t, f.reset_known, "retry-after is a stated reset")
	for d in ([]string{
		fmt.tprintf(`{{"errorKind":"rate_limit","resetsAt":%d}}`, time.time_to_unix(now) - 60),
		`{"errorKind":"rate_limit","resetsAt":"next tuesday"}`,
		`{"errorKind":"rate_limit","resetsAt":-5}`,
	}) {
		f, _ = match_acp_fault(nil, {code = -32603, data_json = d}, .Runtime)
		testing.expectf(t, f.retry_after_ms == PROVIDER_FAULT_RATE_COOLDOWN_MS && !f.reset_known, "%s: got %d", d, f.retry_after_ms)
	}
}

@(private = "file")
iso :: proc(t: time.Time) -> string {
	y, mon, d := time.date(t)
	h, m, s := time.clock(t)
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", y, int(mon), d, h, m, s)
}

// A fixed-offset zone built in memory (no host zoneinfo): one record per
// offset change; the last record's far-future time keeps lookups off the
// (empty) POSIX rule.
@(private = "file")
test_zone_records_ist := [?]datetime.TZ_Record{{time = -(1 << 40), utc_offset = 19800}, {time = 1 << 40, utc_offset = 19800}}

@(test)
test_provider_fault_retry_at_from_text :: proc(t: ^testing.T) {
	ist := datetime.TZ_Region{name = "Test/IST", records = test_zone_records_ist[:]}
	now, _ := time.datetime_to_time(2026, 12, 8, 5, 57, 0) // 11:27 IST
	// Observed codex-cli 0.174.0 text: Dec 10 13:27 IST = Dec 10 07:57Z, 50h on.
	observed := provider_fault_normalize(CODEX_QUOTA_TUI)
	ms, ok := provider_fault_retry_at_from_text(observed, now, &ist)
	testing.expect(t, ok)
	testing.expect_value(t, ms, 50 * PROVIDER_FAULT_HOUR_MS)
	// The same wall time read in UTC is 5h30m later: the zone matters.
	ms, ok = provider_fault_retry_at_from_text(observed, now, nil)
	testing.expect(t, ok)
	testing.expect_value(t, ms, 55 * PROVIDER_FAULT_HOUR_MS + 30 * PROVIDER_FAULT_MINUTE_MS)

	Case :: struct { text: string, ms: i64, ok: bool }
	cases := []Case{
		// Codex prints only the time for a reset later the same local day.
		{"or try again at 1:27 pm.", 2 * PROVIDER_FAULT_HOUR_MS, true},
		{"try again at 12:30 pm", PROVIDER_FAULT_HOUR_MS + 3 * PROVIDER_FAULT_MINUTE_MS, true},
		{"try again at 13:27", 2 * PROVIDER_FAULT_HOUR_MS, true},
		{"try again at december 9, 2026 12:00 am", 12 * PROVIDER_FAULT_HOUR_MS + 33 * PROVIDER_FAULT_MINUTE_MS, true},
		// Far future clamps to the 7-day cap.
		{"try again at dec 10th, 2099 1:27 pm", PROVIDER_FAULT_MAX_RETRY_MS, true},
		// Past times and malformed text give no hint.
		{"try again at 11:00 am", 0, false},
		{"try again at 12:05 am", 0, false},
		{"try again at dec 1st, 2026 1:27 pm", 0, false},
		{"try again at feb 30th, 2027 1:00 pm", 0, false},
		{"try again at 13:27 pm", 0, false},
		{"try again at 9:75 pm", 0, false},
		{"try again at dec 10th, 2026", 0, false},
		{"try again at dec 10th, 26 1:27 pm", 0, false},
		{"try again later", 0, false},
		{"resets 10:30pm (asia/kolkata)", 0, false},
	}
	for c in cases {
		got, has := provider_fault_retry_at_from_text(c.text, now, &ist)
		testing.expectf(t, has == c.ok && got == c.ms, "%q: got %d,%v want %d,%v", c.text, got, has, c.ms, c.ok)
	}
}

@(test)
test_provider_fault_retry_at_honours_dst_change :: proc(t: ^testing.T) {
	// UTC-5, then UTC-4 from 2026-03-08 07:00Z (a US spring-forward).
	switch_at, _ := time.datetime_to_time(2026, 3, 8, 7, 0, 0)
	records := []datetime.TZ_Record{
		{time = -(1 << 40), utc_offset = -18000},
		{time = time.to_unix_seconds(switch_at), utc_offset = -14400, dst = true},
		{time = 1 << 40, utc_offset = -14400, dst = true},
	}
	zone := datetime.TZ_Region{name = "Test/Eastern", records = records}
	now, _ := time.datetime_to_time(2026, 3, 7, 12, 0, 0)
	// Mar 9 09:00 at UTC-4 = 13:00Z: 49h, not the 50h a fixed -5h gives.
	ms, ok := provider_fault_retry_at_from_text("try again at mar 9th, 2026 9:00 am", now, &zone)
	testing.expect(t, ok)
	testing.expect_value(t, ms, 49 * PROVIDER_FAULT_HOUR_MS)
}

@(test)
test_codex_quota_cooldown_runs_until_stated_reset :: proc(t: ^testing.T) {
	// Through the real rule path and host zone: results that hold in any zone.
	far := "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 10th, 2099 1:27 PM."
	past := "■ You’ve hit your usage limit. Visit https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 10th, 2020 1:27 PM."
	f, ok := provider_match_pty_fault("codex", far, .Runtime)
	testing.expect(t, ok && f.reason_code == "codex_usage_limit")
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_MAX_RETRY_MS)
	f, ok = provider_match_pty_fault("codex", past, .Runtime)
	testing.expect(t, ok && f.reason_code == "codex_usage_limit")
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
	// A relative hint still wins over an absolute one.
	f, ok = provider_match_pty_fault("codex", "You've hit your usage limit. Try again in 5 minutes or try again at Dec 10th, 2099 1:27 PM.", .Runtime)
	testing.expect(t, ok)
	testing.expect_value(t, f.retry_after_ms, 5 * PROVIDER_FAULT_MINUTE_MS)
	// The ACP message path reads the same text.
	f, ok = provider_match_acp_fault("codex", {message = far, data_json = `{"codexErrorInfo":"usageLimitExceeded"}`}, .Runtime)
	testing.expect(t, ok && f.reason_code == "codex_usage_limit")
	testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_MAX_RETRY_MS)
}

@(test)
test_claude_billing_and_account_hold_are_profile_quota :: proc(t: ^testing.T) {
	// claude-agent-acp 0.108.0 fails session/prompt with data.errorKind.
	Case :: struct { kind: string, reason: string }
	for c in ([]Case{{"billing_error", "claude_billing_error"}, {"account_on_hold", "claude_account_on_hold"}}) {
		data := fmt.tprintf(`{{"errorKind":"%s"}}`, c.kind)
		f, ok := provider_match_acp_fault("claude", {code = -32603, message = "Internal error: Your credit balance is too low", data_json = data}, .Runtime)
		testing.expectf(t, ok && f.kind == .Quota_Exhausted && f.scope == .Profile, "%s: got %v", c.kind, f)
		testing.expect_value(t, f.reason_code, c.reason)
		testing.expect_value(t, f.retry_after_ms, PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
		// Without the descriptor's rules the generic defaults do not file it as quota.
		g, generic := match_acp_fault(nil, {code = -32603, message = "Internal error", data_json = data}, .Runtime)
		testing.expectf(t, !generic || g.reason_code != c.reason, "%s: generic %v", c.kind, g)
	}
}

// Copilot CLI 1.0.91's own messages for its CAPI quota and rate-limit codes
// (prebuilds/linux-x64/runtime.node, dawnstar 2026-12-08), as its TUI and
// `copilot -p` print them, and the codes its session.error events carry.
@(private = "file")
COPILOT_CREDITS_MONTH :: "You've run out of your included AI credits for the month. Manage budget: https://github.com/settings/copilot/features"
@(private = "file")
COPILOT_CREDITS :: "You've run out of your AI credits. Manage budget: https://github.com/settings/copilot/features"
@(private = "file")
COPILOT_ADDITIONAL :: "You've reached your additional usage limit for your plan. Go to https://github.com/settings/copilot/features for more details."
@(private = "file")
COPILOT_SESSION_CAP :: "You've reached the spending limit for this session. Start a new session to continue."
@(private = "file")
COPILOT_WEEKLY :: "You've reached your weekly rate limit. Learn More (https://docs.github.com/copilot/concepts/rate-limits)."

@(test)
test_copilot_quota_and_rate_limit_rules :: proc(t: ^testing.T) {
	Pty_Case :: struct { screen: string, kind: Provider_Fault_Kind, scope: Provider_Fault_Scope, reason: string, retry: i64 }
	pty_cases := []Pty_Case{
		{fmt.tprintf("\n ✗ %s\n", COPILOT_CREDITS_MONTH), .Quota_Exhausted, .Profile, "copilot_quota_exhausted", PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{COPILOT_CREDITS, .Quota_Exhausted, .Profile, "copilot_quota_exhausted", PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		// Wrapped by the terminal mid-phrase, with the U+2019 apostrophe.
		{"You’ve reached your additional usage\nlimit for your plan. Go to https://github.com/settings", .Quota_Exhausted, .Profile, "copilot_quota_exhausted", PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{COPILOT_WEEKLY, .Rate_Limited, .Profile, "copilot_rate_limited", PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{"You've hit your rate limit. Please wait for your limit to reset", .Rate_Limited, .Profile, "copilot_rate_limited", PROVIDER_FAULT_RATE_COOLDOWN_MS},
		{"You've hit the rate limit for this model. Please switch models or wait for your limit to reset", .Rate_Limited, .Entry, "copilot_rate_limited", PROVIDER_FAULT_RATE_COOLDOWN_MS},
		{"You've hit your session rate limit.", .Rate_Limited, .Entry, "copilot_rate_limited", PROVIDER_FAULT_RATE_COOLDOWN_MS},
		// The TUI's auto-mode dialog (app.js) waits for a keypress.
		{"Switch to auto mode?\nYou've been rate limited on the current model. Would you like to switch to auto mode to continue?", .Rate_Limited, .Entry, "copilot_rate_limited", PROVIDER_FAULT_RATE_COOLDOWN_MS},
	}
	for c in pty_cases {
		f, ok := provider_match_pty_fault("copilot", c.screen, .Runtime)
		testing.expectf(t, ok && f.kind == c.kind && f.scope == c.scope && f.reason_code == c.reason && f.retry_after_ms == c.retry, "%q: got %v", c.screen, f)
	}
	// The per-session spending cap is cleared by a new session, and an agent
	// talking about rate limits mid-session is not a fault.
	for screen in ([]string{COPILOT_SESSION_CAP, "I'll add a rate limit to the API handler and retry on 429 Too Many Requests."}) {
		f, ok := provider_match_pty_fault("copilot", screen, .Runtime)
		testing.expectf(t, !ok, "%q: got %v", screen, f)
	}

	// The session.error inputs the bridge's events reader builds: error_type
	// is the errorCode, else the errorType category; status from statusCode.
	Acp_Case :: struct { input: Acp_Fault_Input, kind: Provider_Fault_Kind, scope: Provider_Fault_Scope, retry: i64 }
	acp_cases := []Acp_Case{
		{{error_type = "quota_exceeded", http_status = 402, message = COPILOT_CREDITS_MONTH, data_json = `{"status":402}`}, .Quota_Exhausted, .Profile, PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{{error_type = "additional_spend_limit_reached", message = COPILOT_ADDITIONAL}, .Quota_Exhausted, .Profile, PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{{error_type = "quota", message = "quota without a code"}, .Quota_Exhausted, .Profile, PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{{error_type = "user_weekly_rate_limited", http_status = 429, message = COPILOT_WEEKLY, data_json = `{"status":429}`}, .Rate_Limited, .Profile, PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{{error_type = "user_global_rate_limited", http_status = 429, data_json = `{"status":429}`}, .Rate_Limited, .Profile, PROVIDER_FAULT_RATE_COOLDOWN_MS},
		{{error_type = "user_model_rate_limited", http_status = 429, data_json = `{"status":429}`}, .Rate_Limited, .Entry, PROVIDER_FAULT_RATE_COOLDOWN_MS},
		{{error_type = "integration_rate_limited"}, .Rate_Limited, .Entry, PROVIDER_FAULT_RATE_COOLDOWN_MS},
		// Observed: a retried 429 with no CAPI code (errorType only).
		{{error_type = "rate_limit", http_status = 429, data_json = `{"status":429}`,
		  message = "Failed to get response from the AI model; retried 5 times (total retry wait time: 5.59 seconds) Last error: 429 fake rate_limited message"},
		 .Rate_Limited, .Entry, PROVIDER_FAULT_RATE_COOLDOWN_MS},
	}
	for c in acp_cases {
		f, ok := provider_match_acp_fault("copilot", c.input, .Runtime)
		want := "copilot_quota_exhausted" if c.kind == .Quota_Exhausted else "copilot_rate_limited"
		testing.expectf(t, ok && f.kind == c.kind && f.scope == c.scope && f.reason_code == want && f.retry_after_ms == c.retry, "%s: got %v", c.input.error_type, f)
	}
	// The session cap is not filed as a fault at all.
	f, ok := provider_match_acp_fault("copilot", {error_type = "session_quota_exceeded", http_status = 402, message = COPILOT_SESSION_CAP, data_json = `{"status":402}`}, .Runtime)
	testing.expectf(t, !ok, "session cap: got %v", f)
}
