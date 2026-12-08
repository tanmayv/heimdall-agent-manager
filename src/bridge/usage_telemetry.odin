package main

import "core:sync"
import contracts "odin_test:contracts"

// Opt-in token usage telemetry (Token usage widget, REQ-TUW-1/2). The one
// producer is bridge_ext_token_usage_apply_samples: each Usage_Ledger delta
// adds its token channels and cost to fixed per-provider counters, so a
// relaunch, resume or transcript replay that the ledger does not count adds
// nothing here either. Only integers leave the bridge: no prompt, model text,
// model id or instance id. Nothing is recorded while telemetry is off. The
// 30-minute window drains the counters at its boundary
// (bridge_telemetry_advance), like the recall counters.

Usage_Telemetry_Metric :: enum u8 {Input, Cache_Read, Cache_Write, Output, Reasoning, Cost}

USAGE_TELEMETRY_METRICS :: [Usage_Telemetry_Metric]string {
	.Input = "usage.input_tokens",
	.Cache_Read = "usage.cache_read_tokens",
	.Cache_Write = "usage.cache_write_tokens",
	.Output = "usage.output_tokens",
	.Reasoning = "usage.reasoning_tokens",
	.Cost = "usage.cost_usd_micros",
}
USAGE_TELEMETRY_UNPRICED_METRIC :: "usage.unpriced_count"

// One slot per catalog provider, in catalog order, plus a last slot for
// providers outside the catalog ("other", contracts.provider_telemetry_name).
USAGE_TELEMETRY_SLOTS :: contracts.PROVIDER_TELEMETRY_LABEL_COUNT

// Sum of positive per-delta values; count is the number of such deltas.
Usage_Telemetry_Stat :: struct {
	count, sum, min, max: i64,
}

Usage_Telemetry_Slot :: struct {
	stats: [Usage_Telemetry_Metric]Usage_Telemetry_Stat,
	// Deltas with tokens but neither a price nor a provider-reported cost.
	unpriced: i64,
}

Usage_Telemetry_Snapshot :: [USAGE_TELEMETRY_SLOTS]Usage_Telemetry_Slot

// A ledger apply is rare next to a recall query and already runs under
// bridge_ext_mutex, so a plain mutex keeps every row self-consistent. Lock
// order: bridge_ext_mutex or the telemetry state mutex, then this one.
Usage_Telemetry_Counters :: struct {
	mutex: sync.Mutex,
	slots: Usage_Telemetry_Snapshot,
}

bridge_usage_telemetry: Usage_Telemetry_Counters

// usage_telemetry_slot maps a provider (id or alias) to its counter slot via
// the catalog. Unknown providers share the "other" slot.
usage_telemetry_slot :: proc(provider: string) -> int {
	name := contracts.provider_telemetry_name(provider)
	for d, i in contracts.provider_descriptors() do if d.provider == name do return i
	return USAGE_TELEMETRY_SLOTS - 1
}

// usage_telemetry_slot_provider is the stable catalog label of a slot.
usage_telemetry_slot_provider :: proc(slot: int) -> string {
	descriptors := contracts.provider_descriptors()
	if slot >= 0 && slot < len(descriptors) do return descriptors[slot].provider
	return contracts.provider_telemetry_name("")
}

usage_telemetry_record :: proc(provider: string, d: Usage_Ledger_Delta) {
	usage_telemetry_record_into(&bridge_usage_telemetry, bridge_heartbeat_stats_enabled(), provider, d)
}

usage_telemetry_record_into :: proc(c: ^Usage_Telemetry_Counters, enabled: bool, provider: string, d: Usage_Ledger_Delta) {
	if !enabled || (!d.counted && !d.unpriced) do return
	values := [Usage_Telemetry_Metric]i64 {
		.Input = d.channels.input_uncached,
		.Cache_Read = d.channels.cache_read,
		.Cache_Write = d.channels.cache_write,
		.Output = d.channels.output,
		.Reasoning = d.channels.reasoning,
		.Cost = d.cost_micros,
	}
	slot := usage_telemetry_slot(provider)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	s := &c.slots[slot]
	for v, metric in values {
		if v <= 0 do continue
		stat := &s.stats[metric]
		if stat.count == 0 {
			stat^ = {count = 1, sum = v, min = v, max = v}
			continue
		}
		stat.count += 1
		stat.sum += v
		stat.min = min(stat.min, v)
		stat.max = max(stat.max, v)
	}
	if d.unpriced do s.unpriced += 1
}

usage_telemetry_drain_counters :: proc(c: ^Usage_Telemetry_Counters) -> (out: Usage_Telemetry_Snapshot) {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	out = c.slots
	c.slots = {}
	return
}

usage_telemetry_discard :: proc() {
	_ = usage_telemetry_drain_counters(&bridge_usage_telemetry)
}

// Hub row bounds (contracts.telemetry_bridge_row_valid).
@(private = "file")
USAGE_TELEMETRY_MAX_COUNT :: 1_000_000

// bridge_telemetry_add_usage adds the drained counters to a window: one row
// per metric and provider that has usage, none for idle providers.
bridge_telemetry_add_usage :: proc(w: ^Bridge_Telemetry_Window, snapshot: Usage_Telemetry_Snapshot) {
	metrics := USAGE_TELEMETRY_METRICS
	for slot, i in snapshot {
		provider := usage_telemetry_slot_provider(i)
		for stat, metric in slot.stats {
			if stat.count <= 0 do continue
			if w.length == len(w.rows) do return
			row := contracts.Telemetry_Row{
				metric = metrics[metric], provider = provider,
				count = stat.count, sum = f64(stat.sum), min = f64(stat.min), max = f64(stat.max),
			}
			// More deltas than the Hub accepts in one row: keep the exact
			// sum and widen [min, max] so the row stays valid.
			if stat.count > USAGE_TELEMETRY_MAX_COUNT {
				row.count = USAGE_TELEMETRY_MAX_COUNT
				row.min = 0
				row.max = max(row.max, f64(stat.sum / USAGE_TELEMETRY_MAX_COUNT + 1))
			}
			w.rows[w.length] = row
			w.length += 1
		}
		if slot.unpriced > 0 && w.length < len(w.rows) {
			n := f64(min(slot.unpriced, USAGE_TELEMETRY_MAX_COUNT))
			w.rows[w.length] = {metric = USAGE_TELEMETRY_UNPRICED_METRIC, provider = provider, count = i64(n), sum = n, min = 1, max = 1}
			w.length += 1
		}
	}
}
