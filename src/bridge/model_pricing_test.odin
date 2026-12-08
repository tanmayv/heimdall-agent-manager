package main

import "core:os"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// Model pricing (model_pricing.odin): the shipped table parses fully, regex
// order picks the right tier, rate fallbacks, invalid entries are skipped, the
// cost formula, and the user override file wins.

@(private = "file")
expect_rate :: proc(t: ^testing.T, provider, model: string, input, output, cache_read: f64, loc := #caller_location) {
	rate, ok := pricing_lookup(provider, model)
	testing.expectf(t, ok, "%s/%s should be priced", provider, model, loc = loc)
	testing.expect_value(t, rate.input, input, loc = loc)
	testing.expect_value(t, rate.output, output, loc = loc)
	testing.expect_value(t, rate.cache_read, cache_read, loc = loc)
}

@(test)
test_pricing_shipped_table_parses_every_entry :: proc(t: ^testing.T) {
	tbl: Model_Pricing_Table
	testing.expect(t, pricing_parse_table(BRIDGE_MODEL_PRICING_EMBEDDED, &tbl))
	defer pricing_table_destroy(&tbl)
	testing.expect_value(t, len(tbl.entries), 35) // no shipped entry may be invalid
}

@(test)
test_pricing_lookup_picks_the_right_tier :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("tier")
	defer usage_test_scratch_end(saved, scratch)
	expect_rate(t, "claude", "claude-opus-5-5", 4, 20, 0.2)
	expect_rate(t, "claude", "claude-opus-5", 5, 25, 0.5)
	expect_rate(t, "claude", "claude-opus-4-5-20251101", 5, 25, 0.5)
	expect_rate(t, "claude", "claude-opus-4-1-20250805", 15, 75, 1.5)
	expect_rate(t, "claude", "claude-sonnet-5-5[1m]", 2, 10, 0.1)
	expect_rate(t, "claude", "claude-sonnet-4-5-20250929", 3, 15, 0.3)
	expect_rate(t, "claude", "claude-haiku-4-5-20251001", 1, 5, 0.1)
	expect_rate(t, "claude", "claude-fable-5-2", 8, 40, 0.2)
	expect_rate(t, "claude", "claude-fable-5", 10, 50, 1)
	expect_rate(t, "codex", "gpt-6.1-sol", 2, 10, 0.1)
	expect_rate(t, "codex", "gpt-6.1-terra", 1, 5, 0.05)
	expect_rate(t, "codex", "gpt-5.5", 5, 30, 0.5)
	expect_rate(t, "codex", "gpt-5.3-codex", 1.75, 14, 0.175)
	expect_rate(t, "codex", "gpt-5.1-codex-max", 1.25, 10, 0.125)
	expect_rate(t, "codex", "gpt-5-codex-mini", 0.25, 2, 0.025)
	expect_rate(t, "codex", "gpt-5", 1.25, 10, 0.125)
	// No cache_read in the table: falls back to input.
	expect_rate(t, "codex", "gpt-5.5-pro", 30, 180, 30)
	r, _ := pricing_lookup("claude", "claude-opus-5-5")
	testing.expect_value(t, r.cache_write_5m, 5.0)
	testing.expect_value(t, r.cache_write_1h, 8.0)
	// Unpriced: unknown models, aliases, other providers, a near miss.
	for m in ([]string{"opus", "default", "<synthetic>", "gpt-5.3-codex-spark", "my-gpt-5"}) {
		_, ok := pricing_lookup("claude" if m == "opus" || m == "default" || m == "<synthetic>" else "codex", m)
		testing.expectf(t, !ok, "%s must be unpriced", m)
	}
	_, ok := pricing_lookup("pi", "claude-opus-5-5")
	testing.expect(t, !ok)
	_, ok = pricing_lookup("claude", "")
	testing.expect(t, !ok)
}

@(test)
test_pricing_parse_fallbacks_and_invalid_entries :: proc(t: ^testing.T) {
	doc := `{"entries":[
		{"provider":"p","model_regex":"only-io","input":2,"output":8},
		{"provider":"p","model_regex":"five-min","input":2,"output":8,"cache_read":0.2,"cache_write_5m":2.5},
		{"provider":"p","model_regex":"neg","input":-1,"output":8},
		{"provider":"p","model_regex":"no-output","input":1},
		{"provider":"p","model_regex":"bad-type","input":"1","output":2},
		{"provider":"","model_regex":"no-provider","input":1,"output":2},
		{"provider":"p","model_regex":"(unclosed","input":1,"output":2},
		{"provider":"p","model_regex":"absurd","input":1,"output":1e9}
	]}`
	tbl: Model_Pricing_Table
	testing.expect(t, pricing_parse_table(doc, &tbl))
	defer pricing_table_destroy(&tbl)
	testing.expect_value(t, len(tbl.entries), 2)
	r, ok := pricing_table_lookup(&tbl, "p", "only-io")
	testing.expect(t, ok)
	testing.expect_value(t, r, Model_Rate{input = 2, output = 8, cache_read = 2, cache_write_5m = 2, cache_write_1h = 2})
	r, ok = pricing_table_lookup(&tbl, "p", "five-min")
	testing.expect_value(t, r, Model_Rate{input = 2, output = 8, cache_read = 0.2, cache_write_5m = 2.5, cache_write_1h = 2.5})
	bad: Model_Pricing_Table
	testing.expect(t, !pricing_parse_table("[not json", &bad))
	pricing_table_destroy(&bad)
}

@(test)
test_pricing_cost_formula :: proc(t: ^testing.T) {
	rate := Model_Rate{input = 3, output = 15, cache_read = 0.3, cache_write_5m = 3.75, cache_write_1h = 6}
	// reasoning ⊆ output is not charged twice; 1h writes are a subset of cache_write.
	d := contracts.Usage_Channels{input_uncached = 1000, cache_read = 10_000, cache_write = 2000, cache_write_1h = 500, output = 300, reasoning = 200}
	testing.expect_value(t, pricing_cost_with(rate, d), i64(3000 + 3000 + 5625 + 3000 + 4500))
	// A 1h count above cache_write is clamped to it.
	testing.expect_value(t, pricing_cost_with(rate, {cache_write = 100, cache_write_1h = 900}), i64(600))
	// Fractions round to the nearest micro.
	testing.expect_value(t, pricing_cost_with({cache_read = 0.025}, {cache_read = 30}), i64(1))
	micros, ok := pricing_cost("codex", "gpt-6.1-sol", contracts.usage_channels_from_openai(1_000_000, 400_000, 100_000, 0))
	testing.expect(t, ok)
	testing.expect_value(t, micros, i64(600_000 * 2 + 400_000 / 10 + 100_000 * 10))
	_, ok = pricing_cost("codex", "unknown", {output = 1})
	testing.expect(t, !ok)
}

@(test)
test_pricing_user_override_wins :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("override")
	defer usage_test_scratch_end(saved, scratch)
	path := bridge_model_pricing_overrides_path(context.temp_allocator)
	testing.expect(t, bridge_retry_atomic_write(path, transmute([]byte)string(`{"entries":[
		{"provider":"claude","model_regex":"claude-opus-5-5","input":1,"output":2},
		{"provider":"pi","model_regex":"anthropic/.*","input":3,"output":4,"cache_read":0.3}
	]}`)))
	bridge_model_pricing_reload_for_test()
	expect_rate(t, "claude", "claude-opus-5-5", 1, 2, 1)
	expect_rate(t, "pi", "anthropic/claude-opus-5-5", 3, 4, 0.3)
	expect_rate(t, "claude", "claude-sonnet-5-5", 2, 10, 0.1) // shipped still applies elsewhere
	// An unreadable override file is ignored.
	_ = os.write_entire_file(path, transmute([]byte)string("{oops"))
	bridge_model_pricing_reload_for_test()
	expect_rate(t, "claude", "claude-opus-5-5", 4, 20, 0.2)
}
