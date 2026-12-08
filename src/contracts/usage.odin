package contracts

// Provider-agnostic usage contract (chain "Token usage accuracy review vs
// t3code", REQ-USE-1). Every provider adapter turns its raw usage into
// Usage_Samples; dedup, cumulative deltas, totals and pricing live once in the
// bridge's Usage_Ledger (src/bridge/usage_ledger.odin).

// Token channels. Each token is counted in exactly one of input_uncached,
// cache_read, cache_write or output. Two channels are subsets, never added to
// a sum:
//   cache_write_1h ⊆ cache_write (the part written with the 1-hour TTL; the
//                    rest of cache_write is the short, 5-minute tier);
//   reasoning      ⊆ output.
Usage_Channels :: struct {
	input_uncached: i64,
	cache_read:     i64,
	cache_write:    i64,
	cache_write_1h: i64,
	output:         i64,
	reasoning:      i64,
}

Usage_Sample_Kind :: enum u8 {
	// One model request. `key` ("msg_id:request_id") deduplicates repeats; an
	// empty key always counts.
	Request,
	// A running total for `stream` (Codex thread totals). The ledger counts
	// cur - baseline[stream]; `last` covers the newest request.
	Cumulative,
	// Context occupancy only; never counted as consumption.
	Occupancy,
}

Usage_Cost_Kind :: enum u8 {
	None,
	// cost_micros is this sample's own cost.
	Delta,
	// cost_micros is a running total for `stream`.
	Cumulative,
}

Usage_Sample :: struct {
	kind:           Usage_Sample_Kind,
	key:            string, // Request dedup key ("msg_id:request_id")
	stream:         string, // Cumulative baseline id (thread / session)
	channels:       Usage_Channels,
	last:           Usage_Channels, // Cumulative: the newest request alone
	has_last:       bool,
	context_tokens: i64,
	has_context:    bool,
	context_window: i64, // 0 = not reported
	model:          string, // concrete model id seen on the wire
	cost_micros:    i64, // provider-reported cost, USD micros
	cost_kind:      Usage_Cost_Kind,
	// A subagent (Claude sidechain): counts toward consumption, never context.
	sidechain:      bool,
}

// usage_channels_from_openai maps OpenAI-style counters, whose input includes
// the cached reads, onto disjoint channels. A cached count above input (a
// malformed report) clamps uncached input to zero.
usage_channels_from_openai :: proc(input, cached, output, reasoning: i64) -> Usage_Channels {
	return Usage_Channels{
		input_uncached = max(input - cached, 0),
		cache_read     = max(cached, 0),
		output         = max(output, 0),
		reasoning      = max(reasoning, 0),
	}
}

// usage_channels_sum is the consumption total: every token once. The subset
// channels (cache_write_1h, reasoning) are already inside cache_write/output.
usage_channels_sum :: proc(c: Usage_Channels) -> i64 {
	return c.input_uncached + c.cache_read + c.cache_write + c.output
}

usage_channels_add :: proc(a, b: Usage_Channels) -> Usage_Channels {
	return Usage_Channels{
		input_uncached = a.input_uncached + b.input_uncached,
		cache_read     = a.cache_read + b.cache_read,
		cache_write    = a.cache_write + b.cache_write,
		cache_write_1h = a.cache_write_1h + b.cache_write_1h,
		output         = a.output + b.output,
		reasoning      = a.reasoning + b.reasoning,
	}
}

usage_channels_is_zero :: proc(c: Usage_Channels) -> bool {
	return c == Usage_Channels{}
}
