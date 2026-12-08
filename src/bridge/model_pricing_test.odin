package main

import "base:runtime"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// Model pricing (model_pricing.odin): the bundled LiteLLM snapshot, lookup
// normalization (variants, prefixes, first-party aliases, unpriceable names),
// rate fallbacks, the cost formula, the user override file, and the optional
// 24 h refresh with fixture fetchers (no network).

// LiteLLM per-token rates times 1e6 are not exact binary fractions.
@(private = "file")
rate_near :: proc(a, b: f64) -> bool {
	return math.abs(a - b) < 1e-9
}

@(private = "file")
expect_rate :: proc(t: ^testing.T, model: string, input, output, cache_read: f64, loc := #caller_location) {
	rate, ok := pricing_lookup("", model)
	testing.expectf(t, ok, "%s should be priced", model, loc = loc)
	testing.expectf(t, rate_near(rate.input, input) && rate_near(rate.output, output) && rate_near(rate.cache_read, cache_read),
		"%s: got %v, want input %v output %v cache_read %v", model, rate, input, output, cache_read, loc = loc)
}

@(private = "file")
expect_unpriced :: proc(t: ^testing.T, model: string, loc := #caller_location) {
	_, ok := pricing_lookup("", model)
	testing.expectf(t, !ok, "%s must be unpriced", model, loc = loc)
}

@(private = "file")
FIXTURE_A :: `{
	"sample_spec": {"input_cost_per_token": 0, "output_cost_per_token": 0, "litellm_provider": "spec"},
	"claude-opus-5-5": {"input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06},
	"brand-new-model": {"input_cost_per_token": 3e-06, "output_cost_per_token": 4e-06}
}`

@(private = "file")
fixture_fetch_a :: proc(url: string, allocator: runtime.Allocator) -> ([]byte, bool) {
	body := make([]byte, len(FIXTURE_A), allocator)
	copy(body, FIXTURE_A)
	return body, true
}

@(private = "file")
fixture_fetch_fail :: proc(url: string, allocator: runtime.Allocator) -> ([]byte, bool) {
	return nil, false
}

@(private = "file")
fixture_fetch_garbage :: proc(url: string, allocator: runtime.Allocator) -> ([]byte, bool) {
	body := make([]byte, 5, allocator)
	copy(body, "<html")
	return body, true
}

@(test)
test_pricing_bundled_snapshot_parses :: proc(t: ^testing.T) {
	tbl: Model_Pricing_Table
	testing.expect(t, pricing_parse_table(BRIDGE_MODEL_PRICING_EMBEDDED, &tbl))
	defer pricing_table_destroy(&tbl)
	// The snapshot is pre-trimmed, so every entry has usable rates.
	testing.expect(t, len(tbl.rates) >= 150)
}

@(test)
test_pricing_lookup_bundled_snapshot :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("tier")
	defer usage_test_scratch_end(saved, scratch)
	expect_rate(t, "claude-opus-5-5", 4, 20, 0.2)
	expect_rate(t, "claude-opus-5", 5, 25, 0.5)
	expect_rate(t, "claude-opus-4-5-20251101", 5, 25, 0.5)
	expect_rate(t, "claude-sonnet-4-5-20250929", 3, 15, 0.3)
	expect_rate(t, "claude-haiku-4-5", 1, 5, 0.1)
	expect_rate(t, "claude-fable-5-2", 8, 40, 0.2)
	expect_rate(t, "gpt-6.1-sol", 2, 10, 0.1)
	expect_rate(t, "gpt-6.1-terra", 1, 5, 0.05)
	expect_rate(t, "gpt-5.3-codex", 1.75, 14, 0.175)
	expect_rate(t, "gpt-5.1-codex-max", 1.25, 10, 0.125)
	// Variant suffix, case and whitespace, and provider prefixes (pi's ids).
	expect_rate(t, "claude-sonnet-5-5[1m]", 2, 10, 0.1)
	expect_rate(t, "  Claude-Opus-5-5 ", 4, 20, 0.2)
	expect_rate(t, "anthropic/claude-opus-5-5", 4, 20, 0.2)
	expect_rate(t, "openai-codex/gpt-6.1-sol", 2, 10, 0.1)
	// No cache rates published: both fall back to input.
	expect_rate(t, "gpt-5.5-pro", 30, 180, 30)
	r, _ := pricing_lookup("claude", "claude-opus-5-5")
	testing.expect(t, rate_near(r.cache_write_5m, 5) && rate_near(r.cache_write_1h, 8))
	// No 1h write published: falls back to the 5-minute write.
	r, _ = pricing_lookup("codex", "gpt-6.1-sol")
	testing.expect(t, rate_near(r.cache_write_5m, 2.5) && rate_near(r.cache_write_1h, 2.5))
	for m in ([]string{"opus", "default", "<synthetic>", "anthropic/opus", "gpt-5.3-codex-spark", "", "   "}) do expect_unpriced(t, m)
}

@(test)
test_pricing_parse_aliases_fallbacks_and_invalid_entries :: proc(t: ^testing.T) {
	doc := `{
		"only-io": {"input_cost_per_token": 2e-06, "output_cost_per_token": 8e-06},
		"five-min": {"input_cost_per_token": 2e-06, "output_cost_per_token": 8e-06, "cache_read_input_token_cost": 2e-07, "cache_creation_input_token_cost": 2.5e-06},
		"neg": {"input_cost_per_token": -1e-06, "output_cost_per_token": 8e-06},
		"no-output": {"input_cost_per_token": 1e-06},
		"bad-type": {"input_cost_per_token": "1", "output_cost_per_token": 2e-06},
		"absurd": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1},
		"not-an-object": 3,
		"azure/fp-wins": {"input_cost_per_token": 9e-06, "output_cost_per_token": 9e-06},
		"openai/fp-wins": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06},
		"bedrock/fp-wins": {"input_cost_per_token": 7e-06, "output_cost_per_token": 7e-06},
		"vertex/conflict": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06},
		"azure/conflict": {"input_cost_per_token": 2e-06, "output_cost_per_token": 2e-06},
		"vertex/agree": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06},
		"azure/agree": {"input_cost_per_token": 1e-06, "output_cost_per_token": 1e-06},
		"anthropic.bedrock-base": {"input_cost_per_token": 3e-06, "output_cost_per_token": 3e-06},
		"openai/only-io": {"input_cost_per_token": 5e-06, "output_cost_per_token": 5e-06}
	}`
	tbl: Model_Pricing_Table
	testing.expect(t, pricing_parse_table(doc, &tbl))
	defer pricing_table_destroy(&tbl)
	r, ok := pricing_table_lookup(&tbl, "only-io")
	testing.expect(t, ok && rate_near(r.input, 2) && rate_near(r.cache_read, 2) && rate_near(r.cache_write_5m, 2) && rate_near(r.cache_write_1h, 2))
	r, ok = pricing_table_lookup(&tbl, "five-min")
	testing.expect(t, ok && rate_near(r.cache_read, 0.2) && rate_near(r.cache_write_5m, 2.5) && rate_near(r.cache_write_1h, 2.5))
	for m in ([]string{"neg", "no-output", "bad-type", "absurd", "not-an-object", "conflict"}) {
		_, ok = pricing_table_lookup(&tbl, m)
		testing.expectf(t, !ok, "%s must be skipped", m)
	}
	// A first-party prefix wins the bare alias over clouds and resellers.
	r, ok = pricing_table_lookup(&tbl, "fp-wins")
	testing.expect(t, ok && rate_near(r.input, 1))
	r, ok = pricing_table_lookup(&tbl, "agree")
	testing.expect(t, ok && rate_near(r.input, 1))
	r, ok = pricing_table_lookup(&tbl, "bedrock-base")
	testing.expect(t, ok && rate_near(r.input, 3))
	// An exact bare entry is never replaced by a prefixed one.
	r, ok = pricing_table_lookup(&tbl, "only-io")
	testing.expect(t, ok && rate_near(r.input, 2))
	r, ok = pricing_table_lookup(&tbl, "openai/only-io")
	testing.expect(t, ok && rate_near(r.input, 5))
	bad: Model_Pricing_Table
	testing.expect(t, !pricing_parse_table("[not json", &bad))
	testing.expect(t, !pricing_parse_table("[1, 2]", &bad))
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

	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("cost")
	defer usage_test_scratch_end(saved, scratch)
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
	testing.expect(t, bridge_retry_atomic_write(path, transmute([]byte)string(`{
		"claude-opus-5-5": {"input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06},
		"my-local-model": {"input_cost_per_token": 3e-06, "output_cost_per_token": 4e-06, "cache_read_input_token_cost": 3e-07}
	}`)))
	bridge_model_pricing_reload_for_test()
	expect_rate(t, "claude-opus-5-5", 1, 2, 1)
	expect_rate(t, "anthropic/claude-opus-5-5", 1, 2, 1)
	expect_rate(t, "my-local-model", 3, 4, 0.3)
	expect_rate(t, "claude-sonnet-5-5", 2, 10, 0.1) // the snapshot still applies elsewhere
	// An unreadable override file is ignored.
	_ = os.write_entire_file(path, transmute([]byte)string("{oops"))
	bridge_model_pricing_reload_for_test()
	expect_rate(t, "claude-opus-5-5", 4, 20, 0.2)
}

@(test)
test_pricing_refresh_cache_layers_and_failures :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("refresh")
	defer usage_test_scratch_end(saved, scratch)
	saved_enabled := bridge_config.model_pricing_refresh_enabled
	defer bridge_config.model_pricing_refresh_enabled = saved_enabled
	// A background refresh a lookup might start must never reach the network.
	saved_fetch := bridge_pricing_fetch
	bridge_pricing_fetch = fixture_fetch_fail
	defer bridge_pricing_fetch = saved_fetch
	defer {
		sync.mutex_lock(&bridge_pricing_mu)
		bridge_pricing_refresh_running = false
		sync.mutex_unlock(&bridge_pricing_mu)
	}
	cache_path := bridge_model_pricing_cache_path(context.temp_allocator)

	// Off (the default): never due, and a cache file on disk is ignored.
	bridge_config.model_pricing_refresh_enabled = false
	testing.expect(t, !pricing_refresh_due(time.now()))
	bridge_config.model_pricing_refresh_enabled = true
	bridge_model_pricing_reload_for_test()

	// No cache yet: due once, then not again while the run is claimed.
	testing.expect(t, pricing_refresh_due(time.now()))
	testing.expect(t, !pricing_refresh_due(time.now()))

	// Failures keep the bundled snapshot and write no cache.
	testing.expect(t, !pricing_refresh_run(fixture_fetch_fail))
	testing.expect(t, !pricing_refresh_run(fixture_fetch_garbage))
	testing.expect(t, !os.exists(cache_path))
	expect_rate(t, "claude-opus-5-5", 4, 20, 0.2)
	expect_unpriced(t, "brand-new-model")

	// A good refresh is stored and wins over the snapshot; overrides still win over it.
	testing.expect(t, pricing_refresh_run(fixture_fetch_a))
	testing.expect(t, os.exists(cache_path))
	expect_rate(t, "claude-opus-5-5", 1, 2, 1)
	expect_rate(t, "brand-new-model", 3, 4, 3)
	expect_rate(t, "gpt-6.1-sol", 2, 10, 0.1) // absent from the refresh: snapshot
	// A later failure keeps the last good cache.
	testing.expect(t, !pricing_refresh_run(fixture_fetch_garbage))
	expect_rate(t, "brand-new-model", 3, 4, 3)

	// After a restart the stored cache is used, and a fresh one is not refreshed.
	bridge_model_pricing_reload_for_test()
	expect_rate(t, "brand-new-model", 3, 4, 3)
	sync.mutex_lock(&bridge_pricing_mu)
	bridge_pricing_refresh_running = false
	sync.mutex_unlock(&bridge_pricing_mu)
	bridge_model_pricing_reload_for_test()
	testing.expect(t, !pricing_refresh_due(time.now()))

	// Turning the setting off falls back to the snapshot.
	bridge_config.model_pricing_refresh_enabled = false
	bridge_model_pricing_reload_for_test()
	expect_unpriced(t, "brand-new-model")
	expect_rate(t, "claude-opus-5-5", 4, 20, 0.2)
}
