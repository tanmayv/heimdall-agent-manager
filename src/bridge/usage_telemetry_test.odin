package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

@(private = "file")
usage_telemetry_test_rows :: proc(t: ^testing.T, w: ^Bridge_Telemetry_Window) -> map[string]contracts.Telemetry_Row {
	rows := make(map[string]contracts.Telemetry_Row, context.temp_allocator)
	for row in bridge_telemetry_window_rows(w) {
		testing.expectf(t, contracts.telemetry_bridge_row_valid(row), "row %s/%s must pass the Hub validator: %v", row.metric, row.provider, row)
		key := fmt.tprintf("%s/%s", row.metric, row.provider)
		testing.expectf(t, !(key in rows), "duplicate row %s", key)
		rows[key] = row
	}
	return rows
}

@(private = "file")
usage_telemetry_test_slot_names :: proc() -> []string {
	names := make([]string, USAGE_TELEMETRY_SLOTS, context.temp_allocator)
	for &name, i in names do name = usage_telemetry_slot_provider(i)
	return names
}

@(test)
test_usage_telemetry_disabled_records_nothing :: proc(t: ^testing.T) {
	c: Usage_Telemetry_Counters
	d := Usage_Ledger_Delta{channels = {input_uncached = 10, output = 5}, cost_micros = 7, counted = true, unpriced = true}
	for _ in 0 ..< 100 do usage_telemetry_record_into(&c, false, "claude", d)
	snapshot := usage_telemetry_drain_counters(&c)
	testing.expect_value(t, snapshot, Usage_Telemetry_Snapshot{})
	w: Bridge_Telemetry_Window
	bridge_telemetry_add_usage(&w, snapshot)
	testing.expect_value(t, w.length, 0)
}

@(test)
test_usage_telemetry_slots_follow_the_catalog :: proc(t: ^testing.T) {
	names := usage_telemetry_test_slot_names()
	for name, i in names {
		testing.expectf(t, contracts.provider_telemetry_name(name) == name, "slot %d label %q must be a catalog label", i, name)
		testing.expect_value(t, usage_telemetry_slot(name), i)
	}
	testing.expect_value(t, names[USAGE_TELEMETRY_SLOTS - 1], "other")
	// Aliases share their provider's slot; unknown names share "other".
	for d in contracts.provider_descriptors() do for alias in d.aliases {
		testing.expect_value(t, usage_telemetry_slot(alias), usage_telemetry_slot(d.provider))
	}
	testing.expect_value(t, usage_telemetry_slot("not-a-provider"), USAGE_TELEMETRY_SLOTS - 1)
	testing.expect_value(t, usage_telemetry_slot(""), USAGE_TELEMETRY_SLOTS - 1)
}

@(test)
test_usage_telemetry_rows_per_provider_are_valid :: proc(t: ^testing.T) {
	c: Usage_Telemetry_Counters
	first := contracts.provider_descriptors()[0]
	usage_telemetry_record_into(&c, true, first.provider, {channels = {input_uncached = 100, cache_read = 2000, cache_write = 300, output = 40, reasoning = 10}, cost_micros = 1500, counted = true})
	usage_telemetry_record_into(&c, true, first.provider, {channels = {input_uncached = 50, output = 60}, cost_micros = 500, counted = true})
	// Nothing counted (a repeated content block): no sample.
	usage_telemetry_record_into(&c, true, first.provider, {})
	usage_telemetry_record_into(&c, true, "not-a-provider", {channels = {input_uncached = 9}, counted = true, unpriced = true})

	w := Bridge_Telemetry_Window{start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	bridge_telemetry_add_usage(&w, usage_telemetry_drain_counters(&c))
	testing.expect_value(t, usage_telemetry_drain_counters(&c), Usage_Telemetry_Snapshot{})
	rows := usage_telemetry_test_rows(t, &w)
	testing.expect_value(t, len(rows), 8) // 6 for the first provider, input + unpriced for "other"
	input := rows[fmt.tprintf("usage.input_tokens/%s", first.provider)]
	testing.expect_value(t, input.count, 2)
	testing.expect_value(t, input.sum, 150)
	testing.expect_value(t, input.min, 50)
	testing.expect_value(t, input.max, 100)
	testing.expect_value(t, rows[fmt.tprintf("usage.output_tokens/%s", first.provider)].sum, 100)
	testing.expect_value(t, rows[fmt.tprintf("usage.cache_read_tokens/%s", first.provider)].count, 1)
	testing.expect_value(t, rows[fmt.tprintf("usage.cost_usd_micros/%s", first.provider)].sum, 2000)
	testing.expect(t, !(fmt.tprintf("usage.unpriced_count/%s", first.provider) in rows), "priced provider has no unpriced row")
	testing.expect_value(t, rows["usage.input_tokens/other"].sum, 9)
	testing.expect_value(t, rows["usage.unpriced_count/other"].count, 1)
	testing.expect(t, !("usage.cost_usd_micros/other" in rows), "zero cost sends no row")
	// Idle providers send nothing.
	for name in usage_telemetry_test_slot_names()[1:USAGE_TELEMETRY_SLOTS - 1] {
		for key in rows do testing.expectf(t, !strings.has_suffix(key, fmt.tprintf("/%s", name)), "idle provider %s sent %s", name, key)
	}

	// More deltas than the Hub accepts in one row keep their sum and stay valid.
	big: Usage_Telemetry_Snapshot
	big[0].stats[.Output] = {count = 3_000_000, sum = 3_000_005, min = 1, max = 6}
	big[0].unpriced = 2_000_000
	w = {start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	bridge_telemetry_add_usage(&w, big)
	rows = usage_telemetry_test_rows(t, &w)
	output := rows[fmt.tprintf("usage.output_tokens/%s", first.provider)]
	testing.expect_value(t, output.count, 1_000_000)
	testing.expect_value(t, output.sum, 3_000_005)
	testing.expect_value(t, rows[fmt.tprintf("usage.unpriced_count/%s", first.provider)].count, 1_000_000)
}

// REQ-TUW-2: only what the ledger counts reaches telemetry, so a repeated
// content block, a primed (replayed) transcript and a resumed thread's
// baseline add nothing.
@(test)
test_usage_telemetry_follows_ledger_deltas :: proc(t: ^testing.T) {
	c: Usage_Telemetry_Counters
	l: Usage_Ledger
	usage_ledger_init(&l)
	defer usage_ledger_destroy(&l)
	provider := contracts.provider_descriptors()[0].provider
	apply :: proc(c: ^Usage_Telemetry_Counters, l: ^Usage_Ledger, provider: string, s: contracts.Usage_Sample) {
		usage_telemetry_record_into(c, true, provider, usage_ledger_apply(l, provider, s))
	}
	msg := contracts.Usage_Sample{kind = .Request, key = "m1:r1", channels = {input_uncached = 100, output = 10}, cost_micros = 70, cost_kind = .Delta}
	apply(&c, &l, provider, msg)
	apply(&c, &l, provider, msg) // the same message repeated on another content block
	msg.channels.output = 25       // the block grew: only the growth counts
	apply(&c, &l, provider, msg)
	// Replayed history is primed, never applied.
	usage_ledger_prime(&l, {kind = .Request, key = "old:r0", channels = {input_uncached = 5000}})
	apply(&c, &l, provider, {kind = .Request, key = "old:r0", channels = {input_uncached = 5000}})
	// A resumed Cumulative stream: the first total is the baseline only.
	usage_ledger_mark_resume(&l, "thread-1")
	apply(&c, &l, provider, {kind = .Cumulative, stream = "thread-1", channels = {input_uncached = 9000, output = 900}, cost_kind = .None})
	apply(&c, &l, provider, {kind = .Cumulative, stream = "thread-1", channels = {input_uncached = 9200, output = 950}, cost_micros = 3, cost_kind = .Delta})

	snapshot := usage_telemetry_drain_counters(&c)
	stats := snapshot[usage_telemetry_slot(provider)].stats
	testing.expect_value(t, stats[.Input].sum, l.totals.input_uncached)
	testing.expect_value(t, stats[.Output].sum, l.totals.output)
	testing.expect_value(t, stats[.Input].sum, 300)
	testing.expect_value(t, stats[.Output].sum, 75)
	testing.expect_value(t, stats[.Cost].sum, l.cost_micros)
	testing.expect_value(t, stats[.Output].count, 3) // first block, its growth, the resumed thread's growth
}

@(test)
test_usage_telemetry_ledger_marks_unpriced :: proc(t: ^testing.T) {
	l: Usage_Ledger
	usage_ledger_init(&l)
	defer usage_ledger_destroy(&l)
	d := usage_ledger_apply(&l, "not-a-provider", {kind = .Request, channels = {input_uncached = 10}, model = "no-such-model-xyz"})
	testing.expect(t, d.counted && d.unpriced && !l.priced_all)
	d = usage_ledger_apply(&l, "not-a-provider", {kind = .Request, channels = {input_uncached = 10}, model = "no-such-model-xyz", cost_micros = 4, cost_kind = .Delta})
	testing.expect(t, d.counted && !d.unpriced, "a reported cost prices the delta")
	d = usage_ledger_apply(&l, "not-a-provider", {kind = .Request, model = "no-such-model-xyz"})
	testing.expect(t, !d.unpriced, "an empty delta is not unpriced")
}

@(test)
test_usage_telemetry_window_fold_and_discard :: proc(t: ^testing.T) {
	c: Usage_Telemetry_Counters
	provider := contracts.provider_descriptors()[0].provider
	d := Usage_Ledger_Delta{channels = {input_uncached = 10}, counted = true}
	interval :: contracts.BRIDGE_TELEMETRY_WINDOW_MS
	begin :: interval * 100
	state: Bridge_Telemetry_State
	// Usage before the first window is dropped, not back-filled.
	usage_telemetry_record_into(&c, true, provider, d)
	bridge_telemetry_advance(&state, begin + 10, nil, &c)
	testing.expect_value(t, state.window.length, 0)
	usage_telemetry_record_into(&c, true, provider, d)
	usage_telemetry_record_into(&c, true, provider, d)
	bridge_telemetry_advance(&state, begin + interval - 1, nil, &c)
	testing.expect_value(t, state.window.length, 0)
	bridge_telemetry_advance(&state, begin + interval, nil, &c)
	testing.expect_value(t, state.pending.start, begin)
	rows := usage_telemetry_test_rows(t, &state.pending)
	row := rows[fmt.tprintf("usage.input_tokens/%s", provider)]
	testing.expect_value(t, row.count, 2)
	testing.expect_value(t, row.sum, 20)

	// Opting out (bridge_telemetry_discard) drops what was counted but not sent.
	// The discard also resets the process-wide recall counters, so hold the
	// lock the recall tests that read them hold.
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	usage_telemetry_record_into(&bridge_usage_telemetry, true, provider, d)
	bridge_telemetry_discard()
	testing.expect_value(t, usage_telemetry_drain_counters(&bridge_usage_telemetry), Usage_Telemetry_Snapshot{})
}

// REQ-TUW-2: a realistic worst-case window (every catalog provider active in
// every usage metric, plus every resource and recall row with long numbers)
// keeps every row and stays inside the row and byte caps.
@(test)
test_usage_telemetry_full_window_fits_caps :: proc(t: ^testing.T) {
	w := Bridge_Telemetry_Window{start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	stats := Heartbeat_Stats{
		ok = true, rss = 987_654_321_012, pty_host_rss = 987_654_321_012, cpu_seconds = 123_456.789_012_345,
		host_mem_total = 987_654_321_012, host_mem_avail = 987_654_321_012, has_host_mem = true,
		load1 = 12.345_678_901_234, has_load1 = true, disk_free = 987_654_321_012_345, has_disk_free = true,
		zombie_children = 987_654, has_zombie_children = true,
	}
	stats.instances = make([dynamic]Stats_Instance, context.temp_allocator)
	for name in usage_telemetry_test_slot_names() {
		provider := name if name != "other" else "not-a-provider"
		append(&stats.instances, Stats_Instance{provider = provider, rss_bytes = 987_654_321_012, cpu_seconds = 98_765.432_109_876})
	}
	for _ in 0 ..< 40 do bridge_telemetry_add_resources(&w, stats)
	bridge_telemetry_add_recall_gauges(&w, {has_index = true, index_docs = 987_654_321, index_vectors = 987_654_321, has_worker_rss = true, worker_rss = 987_654_321_012, has_worker_state = true, worker_state = .Unavailable})
	recall: Recall_Telemetry_Snapshot
	for op in Recall_Telemetry_Op {
		for &bucket in recall.latency[op].buckets do bucket = 123_456
		recall.latency[op].sum_us = 987_654_321_012
		recall.latency[op].max_us = 987_654_321
		recall.latency[op].min_inv = ~u64(1_234)
	}
	recall.semantic, recall.hint_fired, recall.hint_cited, recall.hint_duplicate, recall.hint_none = 999_999, 999_999, 999_999, 999_999, 999_999
	for &n in recall.hint_unsent do n = 999_999
	for &n in recall.task do n = 999_999
	bridge_telemetry_add_recall(&w, recall)
	before_usage := w.length
	usage: Usage_Telemetry_Snapshot
	for &slot in usage {
		for &stat in slot.stats do stat = {count = 999_999, sum = 987_654_321_012_345, min = 1, max = 987_654_321_012}
		slot.unpriced = 999_999
	}
	bridge_telemetry_add_usage(&w, usage)
	expected_usage := USAGE_TELEMETRY_SLOTS * (len(Usage_Telemetry_Metric) + 1)
	testing.expect_value(t, w.length - before_usage, expected_usage)
	testing.expectf(t, w.length < contracts.BRIDGE_TELEMETRY_MAX_ROWS, "%d rows must leave room under %d", w.length, contracts.BRIDGE_TELEMETRY_MAX_ROWS)
	rows := usage_telemetry_test_rows(t, &w)
	testing.expect_value(t, len(rows), w.length)
	batch := contracts.Bridge_Telemetry_Batch{type = contracts.BRIDGE_TELEMETRY_FRAME, window_start_ms = w.start, rows = bridge_telemetry_window_rows(&w)}
	raw, err := json.marshal(batch, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	testing.expectf(t, len(raw) <= contracts.BRIDGE_TELEMETRY_MAX_BYTES, "worst-case frame %d bytes over the %d cap", len(raw), contracts.BRIDGE_TELEMETRY_MAX_BYTES)
}
