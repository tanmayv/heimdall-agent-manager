package domain

// Per-instance token usage (chain "Estimate agent tokens via extensions", T3r).
// The bridge reports a small snapshot on agent_instance_status.token_usage and,
// after a hub-requested stop or restart, the finished run's frozen
// token_usage_final. The hub stores only the latest snapshot (canonical JSON
// built here, never the bridge's raw text) and running lifetime totals.
//
// Consumption (chain "Token usage accuracy review vs t3code", REQ-USE-3/7): a
// newer bridge adds an optional `consumption` object, the run's usage ledger
// totals {input, cache_read, cache_write, output, reasoning, requests,
// cost_usd_micros, cost_source, priced_all, epoch}. input is uncached input;
// reasoning is a subset of output. Snapshots without it (older bridges) still
// parse; their runs are counted as legacy (context + output) and marked partial.

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Upper bound for any counter; larger (or negative/non-integer) values are
// rejected so a misbehaving bridge cannot poison the lifetime totals.
AGENT_TOKEN_USAGE_MAX :: 1_000_000_000_000
// Upper bound for updated_at_ms, an epoch-millisecond timestamp (~1.8e12 in
// 2026), which the counter cap above would wrongly reject.
AGENT_TOKEN_TIMESTAMP_MAX :: 1_000_000_000_000_000
// context_source value for a figure the bridge estimated from tool traffic.
AGENT_TOKEN_ESTIMATE_SOURCE :: "estimate"
// FALLBACK thresholds only. The bridge's shipped config
// (src/bridge/context_windows.json) is authoritative and rides on every
// snapshot as warn_pct/rollover_pct; these apply when a snapshot omits them
// (older bridge). warn = amber meter only, rollover = restart with a fresh context.
AGENT_TOKEN_WARN_PCT :: 40
AGENT_TOKEN_ROLLOVER_PCT :: 70

Agent_Token_Usage :: struct {
	tool_calls:          i64,
	est_tokens_total:    i64,
	has_context:         bool,
	context_tokens:      i64,
	// Bridge tool-traffic estimate (context_source "estimate"): only set when the
	// provider reported no context_tokens; it never replaces a reported figure.
	has_estimate:        bool,
	estimated_context_tokens: i64,
	context_window:      i64, // 0 = not reported
	warn_pct:            int, // 0 = not reported (use AGENT_TOKEN_WARN_PCT)
	rollover_pct:        int, // 0 = not reported (use AGENT_TOKEN_ROLLOVER_PCT)
	reported_window:     i64, // 0 = provider reported none
	window_mismatch:     bool, // reported_window differs >10% from the config/default window
	window_source:       string, // static literal: override | reported | config | default | ""
	has_output_total:    bool,
	output_tokens_total: i64,
	compactions:         i64,
	run_count:           int, // 0 = not reported
	has_usage_supported: bool, // false = bridge did not report the flag (Pi, older bridge)
	usage_supported:     bool, // provider emits usage.context_tokens
	updated_at_ms:       i64,
	has_consumption:     bool, // false = no (valid) consumption object: legacy bridge
	consumption:         Agent_Token_Consumption,
}

// Bits of agent_instances.token_cost_reported (OR-ed over counted runs) and of
// Chain_Token_Figures.cost_flags. The column keeps its migration name; it
// holds which cost sources were seen, so the aggregate source is derivable.
AGENT_TOKEN_COST_ESTIMATE :: 1 // some cost was estimated from the pricing table
AGENT_TOKEN_COST_REPORTED :: 2 // some cost was reported by the provider
AGENT_TOKEN_COST_UNPRICED :: 4 // some consumed tokens had neither a rate nor a reported cost

AGENT_TOKEN_EPOCH_MAX :: 32

// Agent_Token_Consumption is one run's consumption: every token counted once.
// Plain values only (the epoch lives in a fixed buffer) so it copies freely.
Agent_Token_Consumption :: struct {
	input:           i64, // uncached input
	cache_read:      i64,
	cache_write:     i64,
	output:          i64,
	reasoning:       i64, // subset of output
	requests:        i64,
	cost_usd_micros: i64,
	cost_source:     string, // static literal: estimate | reported | mixed | ""
	priced_all:      bool,
	epoch_len:       int,
	epoch_buf:       [AGENT_TOKEN_EPOCH_MAX]u8,
}

// agent_token_consumption_total is the consumption total: input + cache read +
// cache write + output (reasoning is already inside output).
agent_token_consumption_total :: proc(c: Agent_Token_Consumption) -> i64 {
	return c.input + c.cache_read + c.cache_write + c.output
}

agent_token_consumption_epoch :: proc(c: ^Agent_Token_Consumption) -> string {
	return string(c.epoch_buf[:c.epoch_len])
}

// agent_token_cost_source_name maps a reported cost source onto a static literal.
agent_token_cost_source_name :: proc(source: string) -> string {
	switch source {
	case "estimate": return "estimate"
	case "reported": return "reported"
	case "mixed": return "mixed"
	}
	return ""
}

// agent_token_cost_flags turns one run's consumption into AGENT_TOKEN_COST_* bits.
agent_token_cost_flags :: proc(c: Agent_Token_Consumption) -> int {
	flags := 0
	switch c.cost_source {
	case "estimate": flags |= AGENT_TOKEN_COST_ESTIMATE
	case "reported": flags |= AGENT_TOKEN_COST_REPORTED
	case "mixed": flags |= AGENT_TOKEN_COST_ESTIMATE | AGENT_TOKEN_COST_REPORTED
	}
	if !c.priced_all && agent_token_consumption_total(c) > 0 do flags |= AGENT_TOKEN_COST_UNPRICED
	return flags
}

// agent_token_cost_source_from_flags is the aggregate cost source of a set of
// runs: none | estimate | reported | mixed.
agent_token_cost_source_from_flags :: proc(flags: int) -> string {
	est := flags & AGENT_TOKEN_COST_ESTIMATE != 0
	rep := flags & AGENT_TOKEN_COST_REPORTED != 0
	if est && rep do return "mixed"
	if rep do return "reported"
	if est do return "estimate"
	return "none"
}

// agent_token_cost_usd_string renders micro-dollars as a JSON number with six
// decimals (exact; no float rounding).
agent_token_cost_usd_string :: proc(micros: i64) -> string {
	m := max(micros, 0)
	return fmt.tprintf("%d.%06d", m / 1_000_000, m % 1_000_000)
}

@(private = "file")
token_epoch_valid :: proc(epoch: string) -> bool {
	if len(epoch) == 0 || len(epoch) > AGENT_TOKEN_EPOCH_MAX do return false
	for c in transmute([]u8)epoch {
		switch c {
		case '0'..='9', 'a'..='z', 'A'..='Z', '_', '-':
		case: return false
		}
	}
	return true
}

// agent_token_consumption_from_object validates the optional consumption object.
// Counters are bounded like every other counter; cost_source and epoch are
// optional. ok=false means it must be ignored (the snapshot itself still parses).
@(private = "file")
agent_token_consumption_from_object :: proc(obj: json.Object) -> (c: Agent_Token_Consumption, ok: bool) {
	if c.input, _, ok = token_int(obj, "input", true); !ok do return {}, false
	if c.cache_read, _, ok = token_int(obj, "cache_read", false); !ok do return {}, false
	if c.cache_write, _, ok = token_int(obj, "cache_write", false); !ok do return {}, false
	if c.output, _, ok = token_int(obj, "output", true); !ok do return {}, false
	if c.reasoning, _, ok = token_int(obj, "reasoning", false); !ok do return {}, false
	if c.requests, _, ok = token_int(obj, "requests", false); !ok do return {}, false
	if c.cost_usd_micros, _, ok = token_int(obj, "cost_usd_micros", false); !ok do return {}, false
	if c.reasoning > c.output do c.reasoning = c.output
	if source, is_str := obj["cost_source"].(json.String); is_str do c.cost_source = agent_token_cost_source_name(string(source))
	// Absent priced_all: assume priced only when a cost source was reported.
	c.priced_all = c.cost_source != ""
	if flag, is_bool := obj["priced_all"].(json.Boolean); is_bool do c.priced_all = bool(flag)
	if epoch, is_str := obj["epoch"].(json.String); is_str && token_epoch_valid(string(epoch)) {
		c.epoch_len = copy(c.epoch_buf[:], string(epoch))
	}
	return c, true
}

@(private = "file")
token_int :: proc(obj: json.Object, key: string, required: bool, max_value: i64 = AGENT_TOKEN_USAGE_MAX) -> (value: i64, present: bool, ok: bool) {
	raw, has := obj[key]
	if !has || raw == nil do return 0, false, !required
	#partial switch v in raw {
	case json.Integer:
		if v < 0 || v > json.Integer(max_value) do return 0, true, false
		return i64(v), true, true
	case json.Float:
		if v < 0 || v > f64(max_value) || v != f64(i64(v)) do return 0, true, false
		return i64(v), true, true
	}
	return 0, true, false
}

// agent_token_usage_window_source maps a reported source onto a static literal.
agent_token_usage_window_source :: proc(source: string) -> string {
	switch source {
	case "override": return "override"
	case "reported": return "reported"
	case "config": return "config"
	case "default": return "default"
	}
	return ""
}

// agent_token_usage_from_json validates a token_usage / token_usage_final
// object (raw JSON text). tool_calls and est_tokens_total are required; every
// other member is optional. Unknown members are ignored.
agent_token_usage_from_json :: proc(raw: string) -> (Agent_Token_Usage, bool) {
	if strings.trim_space(raw) == "" do return {}, false
	value, err := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None do return {}, false
	obj, is_obj := value.(json.Object)
	if !is_obj do return {}, false
	u: Agent_Token_Usage
	ok: bool
	present: bool
	run: i64
	if u.tool_calls, _, ok = token_int(obj, "tool_calls", true); !ok do return {}, false
	if u.est_tokens_total, _, ok = token_int(obj, "est_tokens_total", true); !ok do return {}, false
	if u.context_tokens, u.has_context, ok = token_int(obj, "context_tokens", false); !ok do return {}, false
	if source, is_str := obj["context_source"].(json.String); is_str && string(source) == AGENT_TOKEN_ESTIMATE_SOURCE && !u.has_context {
		if u.estimated_context_tokens, u.has_estimate, ok = token_int(obj, "estimated_context_tokens", false); !ok do return {}, false
	}
	if u.context_window, _, ok = token_int(obj, "context_window", false); !ok do return {}, false
	if u.reported_window, _, ok = token_int(obj, "reported_window", false); !ok do return {}, false
	if u.output_tokens_total, u.has_output_total, ok = token_int(obj, "output_tokens_total", false); !ok do return {}, false
	if u.compactions, _, ok = token_int(obj, "compactions", false); !ok do return {}, false
	if u.updated_at_ms, _, ok = token_int(obj, "updated_at_ms", false, AGENT_TOKEN_TIMESTAMP_MAX); !ok do return {}, false
	if run, present, ok = token_int(obj, "run_count", false); !ok do return {}, false
	if present {
		if run > i64(max(i32)) do return {}, false
		u.run_count = int(run)
	}
	if flag, is_bool := obj["usage_supported"].(json.Boolean); is_bool {
		u.has_usage_supported, u.usage_supported = true, bool(flag)
	}
	if pct, _, pct_ok := token_int(obj, "warn_pct", false); pct_ok && pct > 0 && pct <= 100 do u.warn_pct = int(pct)
	if pct, _, pct_ok := token_int(obj, "rollover_pct", false); pct_ok && pct > 0 && pct <= 100 do u.rollover_pct = int(pct)
	if flag, is_bool := obj["window_mismatch"].(json.Boolean); is_bool do u.window_mismatch = bool(flag)
	if source, is_str := obj["window_source"].(json.String); is_str do u.window_source = agent_token_usage_window_source(source)
	// Optional; an invalid consumption object is dropped (the run then counts
	// as legacy) rather than discarding the whole snapshot and its context %.
	if cobj, is_obj := obj["consumption"].(json.Object); is_obj {
		u.consumption, u.has_consumption = agent_token_consumption_from_object(cobj)
	}
	return u, true
}

// agent_token_usage_effective_context is the figure context_pct is computed
// from: the provider-reported context_tokens, else the bridge's estimate.
agent_token_usage_effective_context :: proc(u: Agent_Token_Usage) -> (tokens: i64, is_estimate: bool, ok: bool) {
	if u.has_context do return u.context_tokens, false, true
	if u.has_estimate do return u.estimated_context_tokens, true, true
	return 0, false, false
}

// agent_token_usage_context_pct is the effective context as a whole percentage
// of the window (floor), or -1 when either is unknown.
agent_token_usage_context_pct :: proc(u: Agent_Token_Usage) -> i64 {
	tokens, _, ok := agent_token_usage_effective_context(u)
	if !ok || u.context_window <= 0 do return -1
	return tokens * 100 / u.context_window
}

// agent_token_usage_json renders the canonical snapshot the hub stores and
// serves. context_pct is recomputed from context_tokens and context_window.
agent_token_usage_json :: proc(u: Agent_Token_Usage, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, fmt.tprintf("{{\"tool_calls\":%d,\"est_tokens_total\":%d", u.tool_calls, u.est_tokens_total))
	if u.has_context do strings.write_string(&b, fmt.tprintf(",\"context_tokens\":%d", u.context_tokens))
	if u.has_estimate && !u.has_context do strings.write_string(&b, fmt.tprintf(",\"context_source\":\"%s\",\"estimated_context_tokens\":%d", AGENT_TOKEN_ESTIMATE_SOURCE, u.estimated_context_tokens))
	if u.context_window > 0 do strings.write_string(&b, fmt.tprintf(",\"context_window\":%d", u.context_window))
	if u.window_source != "" do strings.write_string(&b, fmt.tprintf(",\"window_source\":\"%s\"", u.window_source))
	if u.warn_pct > 0 do strings.write_string(&b, fmt.tprintf(",\"warn_pct\":%d", u.warn_pct))
	if u.rollover_pct > 0 do strings.write_string(&b, fmt.tprintf(",\"rollover_pct\":%d", u.rollover_pct))
	if u.reported_window > 0 do strings.write_string(&b, fmt.tprintf(",\"reported_window\":%d,\"window_mismatch\":%v", u.reported_window, u.window_mismatch))
	if pct := agent_token_usage_context_pct(u); pct >= 0 do strings.write_string(&b, fmt.tprintf(",\"context_pct\":%d", pct))
	if u.has_output_total do strings.write_string(&b, fmt.tprintf(",\"output_tokens_total\":%d", u.output_tokens_total))
	if u.has_usage_supported do strings.write_string(&b, fmt.tprintf(",\"usage_supported\":%v", u.usage_supported))
	if u.run_count > 0 do strings.write_string(&b, fmt.tprintf(",\"run_count\":%d", u.run_count))
	if u.has_consumption {
		c := u.consumption
		strings.write_string(&b, fmt.tprintf(",\"consumption\":{{\"input\":%d,\"cache_read\":%d,\"cache_write\":%d,\"output\":%d,\"reasoning\":%d,\"requests\":%d,\"cost_usd_micros\":%d",
			c.input, c.cache_read, c.cache_write, c.output, c.reasoning, c.requests, c.cost_usd_micros))
		if c.cost_source != "" do strings.write_string(&b, fmt.tprintf(",\"cost_source\":\"%s\"", c.cost_source))
		strings.write_string(&b, fmt.tprintf(",\"priced_all\":%v", c.priced_all))
		if c.epoch_len > 0 do strings.write_string(&b, fmt.tprintf(",\"epoch\":\"%s\"", agent_token_consumption_epoch(&c)))
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, fmt.tprintf(",\"compactions\":%d,\"updated_at_ms\":%d}}", u.compactions, u.updated_at_ms))
	return strings.clone(strings.to_string(b), allocator)
}

// Agent_Token_Run_Totals is what one finished run adds to the lifetime totals.
Agent_Token_Run_Totals :: struct {
	context_tokens:  i64,
	est_tool_tokens: i64,
	output_tokens:   i64,
	tool_calls:      i64, // tool.end events of the run
	has_consumption: bool,
	consumption:     Agent_Token_Consumption,
}

// agent_token_run_totals_from: the run's last context size, tool estimate,
// tool-call count, output and (newer bridges) consumption, from a final or
// promoted snapshot.
agent_token_run_totals_from :: proc(u: Agent_Token_Usage) -> Agent_Token_Run_Totals {
	return Agent_Token_Run_Totals{
		context_tokens = u.context_tokens if u.has_context else 0,
		est_tool_tokens = u.est_tokens_total,
		tool_calls = u.tool_calls,
		output_tokens = u.output_tokens_total if u.has_output_total else 0,
		has_consumption = u.has_consumption,
		consumption = u.consumption,
	}
}

// agent_token_run_legacy_tokens is a run's old "tokens used" figure (its last
// context + output), used for runs that carry no consumption.
agent_token_run_legacy_tokens :: proc(r: Agent_Token_Run_Totals) -> i64 {
	return r.context_tokens + r.output_tokens
}

// agent_token_totals_json renders the lifetime totals of inst, or "" when no
// run has been counted yet.
agent_token_totals_json :: proc(inst: Agent_Instance, allocator := context.allocator) -> string {
	if !inst.has_token_totals do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, fmt.tprintf("{{\"total_context_tokens\":%d,\"total_est_tool_tokens\":%d,\"total_output_tokens\":%d,\"total_tool_calls\":%d,\"runs_counted\":%d,\"last_run_counted\":%d",
		inst.token_total_context_tokens, inst.token_total_est_tool_tokens, inst.token_total_output_tokens, inst.token_total_tool_calls, inst.token_runs_counted, inst.token_totals_last_run))
	// Consumption totals only once a run with consumption was counted.
	if inst.token_consumption_runs > 0 {
		strings.write_string(&b, fmt.tprintf(",\"consumed\":{{\"input\":%d,\"cache_read\":%d,\"cache_write\":%d,\"output\":%d,\"reasoning\":%d}},\"cost_usd\":%s,\"cost_source\":\"%s\",\"consumption_runs\":%d",
			inst.token_total_input_uncached, inst.token_total_cache_read, inst.token_total_cache_write, inst.token_total_consumed_output, inst.token_total_reasoning,
			agent_token_cost_usd_string(inst.token_total_cost_usd_micros), agent_token_cost_source_from_flags(inst.token_cost_reported), inst.token_consumption_runs))
	}
	strings.write_byte(&b, '}')
	return strings.clone(strings.to_string(b), allocator)
}
