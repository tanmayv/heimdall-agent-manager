package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// Usage contract helpers (src/contracts/usage.odin) and the shared ledger
// (usage_ledger.odin): request dedup with per-channel max, the LRU bound,
// cumulative baselines with the `last` fallback and resume, cost estimate vs
// reported cost, priced_all, occupancy, and persistence with the run epoch.

@(private = "file")
req :: proc(key: string, c: contracts.Usage_Channels, model := "claude-opus-5-5") -> contracts.Usage_Sample {
	return {kind = .Request, key = key, channels = c, model = model}
}

@(private = "file")
cum :: proc(stream: string, c: contracts.Usage_Channels, model := "gpt-6.1-sol") -> contracts.Usage_Sample {
	return {kind = .Cumulative, stream = stream, channels = c, model = model}
}

// usage_test_scratch_begin isolates the bridge data dir (pricing overrides and
// cache, ledger files). Every test that prices holds bridge_test_config_mutex,
// since model_pricing_refresh_enabled and the pricing tables are global.
usage_test_scratch_begin :: proc(tag: string) -> (saved, scratch: string) {
	saved = bridge_config.data_dir
	scratch = fmt.aprintf("%s/.cache/heimdall-tests/usage-%s-%d", os.get_env("HOME", context.temp_allocator), tag, os.get_pid())
	_ = os.remove_all(scratch)
	bridge_config.data_dir = scratch
	bridge_model_pricing_reload_for_test()
	return
}

usage_test_scratch_end :: proc(saved, scratch: string) {
	_ = os.remove_all(scratch)
	bridge_config.data_dir = saved
	bridge_model_pricing_reload_for_test()
	delete(scratch)
}

@(test)
test_usage_channels_from_openai_and_sum :: proc(t: ^testing.T) {
	c := contracts.usage_channels_from_openai(1000, 300, 50, 20)
	testing.expect_value(t, c, contracts.Usage_Channels{input_uncached = 700, cache_read = 300, output = 50, reasoning = 20})
	// reasoning ⊆ output and cache_write_1h ⊆ cache_write are not added again.
	testing.expect_value(t, contracts.usage_channels_sum(c), i64(1050))
	testing.expect_value(t, contracts.usage_channels_sum({input_uncached = 1, cache_read = 2, cache_write = 4, cache_write_1h = 3, output = 8, reasoning = 5}), i64(15))
	// A malformed cached > input clamps uncached input to zero.
	testing.expect_value(t, contracts.usage_channels_from_openai(10, 20, 0, 0), contracts.Usage_Channels{cache_read = 20})
}

@(test)
test_usage_ledger_request_dedup_counts_growth_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("dedup")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	// Claude repeats a message's usage per content block; output grows.
	d := usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 10, cache_read = 100, output = 5}))
	testing.expect(t, d.counted)
	d = usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 10, cache_read = 100, output = 30}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{output = 25})
	d = usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 10, cache_read = 90, output = 12}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{})
	testing.expect(t, !d.counted)
	testing.expect_value(t, l.totals, contracts.Usage_Channels{input_uncached = 10, cache_read = 100, output = 30})
	testing.expect_value(t, l.requests, i64(1))
	// An empty key always counts.
	usage_ledger_apply(&l, "claude", req("", {output = 7}))
	usage_ledger_apply(&l, "claude", req("", {output = 7}))
	testing.expect_value(t, l.totals.output, i64(44))
	testing.expect_value(t, l.requests, i64(3))
}

@(test)
test_usage_ledger_seen_is_bounded_lru :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("lru")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	for i in 0 ..< USAGE_LEDGER_SEEN_LIMIT do usage_ledger_apply(&l, "claude", req(fmt.tprintf("k%d", i), {output = 1}))
	usage_ledger_apply(&l, "claude", req("k0", {output = 1})) // touch: k0 becomes newest
	usage_ledger_apply(&l, "claude", req("new", {output = 1})) // evicts k1, the oldest
	testing.expect_value(t, len(l.seen), USAGE_LEDGER_SEEN_LIMIT)
	testing.expect(t, "k0" in l.seen)
	testing.expect(t, !("k1" in l.seen))
	testing.expect_value(t, l.totals.output, i64(USAGE_LEDGER_SEEN_LIMIT + 1))
	// An evicted key is no longer deduplicated.
	d := usage_ledger_apply(&l, "claude", req("k1", {output = 1}))
	testing.expect_value(t, d.channels.output, i64(1))
	d = usage_ledger_apply(&l, "claude", req("k0", {output = 1}))
	testing.expect_value(t, d.channels.output, i64(0))
}

@(test)
test_usage_ledger_cumulative_baseline_and_last_fallback :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("cum")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	// A new stream's first total counts in full.
	d := usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 100, cache_read = 50, output = 10}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 100, cache_read = 50, output = 10})
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 150, cache_read = 80, output = 30, reasoning = 4}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 50, cache_read = 30, output = 20, reasoning = 4})
	// A repeat of the same total adds nothing.
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 150, cache_read = 80, output = 30, reasoning = 4}))
	testing.expect(t, !d.counted)
	// A counter went backwards: count `last`, then rebase.
	s := cum("thread", {input_uncached = 20, output = 5})
	s.last, s.has_last = {input_uncached = 20, output = 5}, true
	d = usage_ledger_apply(&l, "codex", s)
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 20, output = 5})
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 25, output = 6}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 5, output = 1})
	// Backwards without `last`: nothing is counted, the baseline moves.
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 3}))
	testing.expect(t, !d.counted)
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 4}))
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 1})
	testing.expect_value(t, l.totals, contracts.Usage_Channels{input_uncached = 176, cache_read = 80, output = 36, reasoning = 4})
	// Streams are independent.
	d = usage_ledger_apply(&l, "codex", cum("other", {output = 9}))
	testing.expect_value(t, d.channels.output, i64(9))
	testing.expect_value(t, l.requests, i64(6))
}

@(test)
test_usage_ledger_resume_baseline_adds_nothing :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("resume")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	usage_ledger_mark_resume(&l, "thread")
	s := cum("thread", {input_uncached = 1000, output = 100})
	s.cost_kind, s.cost_micros = .Cumulative, 5000
	d := usage_ledger_apply(&l, "codex", s)
	testing.expect(t, !d.counted)
	testing.expect_value(t, l.totals, contracts.Usage_Channels{})
	testing.expect_value(t, l.cost_micros, i64(0))
	s = cum("thread", {input_uncached = 1100, output = 120})
	s.cost_kind, s.cost_micros = .Cumulative, 5300
	d = usage_ledger_apply(&l, "codex", s)
	testing.expect_value(t, d.channels, contracts.Usage_Channels{input_uncached = 100, output = 20})
	testing.expect_value(t, d.cost_micros, i64(300))
	// Marking a stream that already has a baseline changes nothing.
	usage_ledger_mark_resume(&l, "thread")
	d = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 1150, output = 120}))
	testing.expect_value(t, d.channels.input_uncached, i64(50))
}

@(test)
test_usage_ledger_cost_estimate_reported_and_priced_all :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("cost")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	testing.expect_value(t, usage_ledger_cost_source(&l), Usage_Cost_Source.None)
	// claude-opus-5-5: $4 in, $20 out, $5 5m write, $8 1h write per Mtok.
	d := usage_ledger_apply(&l, "claude", req("a", {input_uncached = 1_000_000, cache_write = 1000, cache_write_1h = 400, output = 10}))
	testing.expect_value(t, d.cost_micros, i64(4_000_000 + 600 * 5 + 400 * 8 + 10 * 20))
	testing.expect_value(t, usage_ledger_cost_source(&l), Usage_Cost_Source.Estimate)
	testing.expect(t, l.priced_all)
	// The dedup growth alone is priced.
	d = usage_ledger_apply(&l, "claude", req("a", {input_uncached = 1_000_000, cache_write = 1000, cache_write_1h = 400, output = 60}))
	testing.expect_value(t, d.cost_micros, i64(50 * 20))

	// A reported Delta cost wins for its sample; the estimate is still kept.
	s := req("b", {output = 1000})
	s.cost_kind, s.cost_micros = .Delta, 1234
	d = usage_ledger_apply(&l, "claude", s)
	testing.expect_value(t, d.cost_micros, i64(1234))
	usage_ledger_apply(&l, "claude", s) // a repeated key does not recount the cost
	testing.expect_value(t, l.cost_reported_micros, i64(1234))
	testing.expect_value(t, l.cost_estimate_micros, i64(4_006_400 + 1000 + 20_000))
	testing.expect_value(t, l.cost_micros, i64(4_006_400 + 1000 + 1234))
	testing.expect_value(t, usage_ledger_cost_source(&l), Usage_Cost_Source.Mixed)

	// Cumulative reported cost counts against a per-stream baseline.
	c := cum("acp", {output = 1}, "unknown-model")
	c.cost_kind, c.cost_micros = .Cumulative, 100
	testing.expect_value(t, usage_ledger_apply(&l, "acp", c).cost_micros, i64(100))
	c.channels.output, c.cost_micros = 2, 250
	testing.expect_value(t, usage_ledger_apply(&l, "acp", c).cost_micros, i64(150))
	testing.expect(t, l.priced_all) // unpriced model, but the provider reported the cost

	// A reported total that went backwards falls back to the (absent) estimate.
	c.channels.output, c.cost_micros = 3, 50
	d = usage_ledger_apply(&l, "acp", c)
	testing.expect_value(t, d.cost_micros, i64(0))
	testing.expect(t, !l.priced_all)
}

@(test)
test_usage_ledger_priced_all_and_occupancy :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("priced")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	// An empty delta from an unknown model is not "unpriced".
	usage_ledger_apply(&l, "claude", req("x", {}, "<synthetic>"))
	testing.expect(t, l.priced_all)
	occ := contracts.Usage_Sample{kind = .Occupancy, channels = {input_uncached = 5000}, context_tokens = 5000, has_context = true, model = "mystery"}
	d := usage_ledger_apply(&l, "claude", occ)
	testing.expect(t, !d.counted)
	testing.expect_value(t, l.totals, contracts.Usage_Channels{})
	testing.expect(t, l.priced_all)
	// Sidechain (subagent) usage counts toward consumption.
	sub := req("sub:1", {output = 40})
	sub.sidechain = true
	usage_ledger_apply(&l, "claude", sub)
	testing.expect_value(t, l.totals.output, i64(40))
	usage_ledger_apply(&l, "claude", req("y", {output = 1}, "mystery"))
	testing.expect(t, !l.priced_all)
	testing.expect_value(t, l.totals.output, i64(41))
}

@(test)
test_usage_ledger_persist_round_trip_keeps_epoch_and_dedup :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("persist")
	defer usage_test_scratch_end(saved, scratch)

	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 10, output = 5}))
	usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 100, output = 10}, "gpt-6.1-sol"))
	usage_ledger_mark_resume(&l, "later")
	testing.expect(t, usage_ledger_save(&l, "inst_abc"))
	path := usage_ledger_path("inst_abc", context.temp_allocator)
	testing.expect(t, strings.has_suffix(path, "/bridge/usage/inst_abc.json"))
	testing.expect(t, os.exists(path))

	// A bridge restart reloads the run: same epoch, totals, dedup and baselines.
	r: Usage_Ledger
	usage_ledger_init(&r); defer usage_ledger_destroy(&r)
	testing.expect(t, r.epoch != l.epoch)
	testing.expect(t, usage_ledger_load(&r, "inst_abc"))
	testing.expect_value(t, r.epoch, l.epoch)
	testing.expect_value(t, r.totals, l.totals)
	testing.expect_value(t, r.requests, l.requests)
	testing.expect_value(t, r.cost_micros, l.cost_micros)
	testing.expect_value(t, r.priced_all, l.priced_all)
	testing.expect(t, !usage_ledger_apply(&r, "claude", req("m1:r1", {input_uncached = 10, output = 5})).counted)
	testing.expect_value(t, usage_ledger_apply(&r, "codex", cum("thread", {input_uncached = 130, output = 10})).channels.input_uncached, i64(30))
	testing.expect(t, !usage_ledger_apply(&r, "codex", cum("later", {input_uncached = 999})).counted)

	// A new run gets a new epoch and empty totals.
	old_epoch := strings.clone(r.epoch, context.temp_allocator)
	usage_ledger_reset_run(&r)
	testing.expect(t, r.epoch != old_epoch && len(r.epoch) == 16)
	testing.expect_value(t, r.totals, contracts.Usage_Channels{})

	// Missing, unsafe or corrupt files leave the ledger untouched.
	testing.expect(t, !usage_ledger_load(&r, "inst_missing"))
	testing.expect(t, !usage_ledger_load(&r, "../escape"))
	testing.expect(t, !usage_ledger_save(&r, "a/b"))
	testing.expect_value(t, usage_ledger_path("..", context.temp_allocator), "")
	_ = os.write_entire_file(path, transmute([]byte)string("{not json"))
	testing.expect(t, !usage_ledger_load(&r, "inst_abc"))
	testing.expect(t, r.epoch != l.epoch)
	usage_ledger_remove("inst_abc")
	testing.expect(t, !os.exists(path))
}

@(test)
test_usage_ledger_new_run_keeps_baselines_and_dedup :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch := usage_test_scratch_begin("new-run")
	defer usage_test_scratch_end(saved, scratch)
	l: Usage_Ledger
	usage_ledger_init(&l); defer usage_ledger_destroy(&l)
	_ = usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 100, output = 10}))
	_ = usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 5, output = 1}))
	epoch := strings.clone(l.epoch, context.temp_allocator)
	usage_ledger_reset_run(&l)
	testing.expect(t, l.epoch != epoch)
	testing.expect_value(t, l.totals, contracts.Usage_Channels{})
	testing.expect_value(t, l.requests, i64(0))
	testing.expect_value(t, l.cost_micros, i64(0))
	// The thread's next total adds its growth; a repeated block adds nothing.
	testing.expect_value(t, usage_ledger_apply(&l, "codex", cum("thread", {input_uncached = 130, output = 12})).channels, contracts.Usage_Channels{input_uncached = 30, output = 2})
	testing.expect(t, !usage_ledger_apply(&l, "claude", req("m1:r1", {input_uncached = 5, output = 1})).counted)
	testing.expect_value(t, l.requests, i64(1))
}
