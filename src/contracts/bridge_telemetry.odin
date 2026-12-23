package contracts

import "core:math"

BRIDGE_TELEMETRY_FRAME :: "bridge_telemetry_v1"
BRIDGE_TELEMETRY_WINDOW_MS :: i64(30 * 60 * 1000)
BRIDGE_TELEMETRY_GRACE_MS :: i64(2 * 60 * 1000)
// Bridge and Hub wall clocks differ. The bridge holds a closed window for
// SEND_DELAY past its own boundary, and the Hub accepts a window up to
// EARLY_SKEW before its own boundary. Together with GRACE this tolerates a
// bridge clock from about SEND_DELAY - GRACE (behind) to SEND_DELAY +
// EARLY_SKEW (ahead) of the Hub's. Receipts keep one write per window.
BRIDGE_TELEMETRY_SEND_DELAY_MS :: i64(60 * 1000)
BRIDGE_TELEMETRY_EARLY_SKEW_MS :: i64(60 * 1000)
// The bridge samples resources (and recall gauges) at this cadence; the Hub
// uses it to turn a window's cumulative CPU-seconds range into cores.
BRIDGE_TELEMETRY_SAMPLE_INTERVAL_MS :: i64(45 * 1000)
BRIDGE_TELEMETRY_RETENTION_MS :: i64(90 * 24 * 60 * 60 * 1000)
// Sized for every bridge row at once: resources (instance gauges for every
// catalog provider plus "other"), recall, and every usage.* counter for every
// provider (test_usage_telemetry_full_window_fits_caps). A Hub with smaller
// caps rejects a larger window, so deploy the Hub first.
BRIDGE_TELEMETRY_MAX_BYTES :: 32 * 1024
BRIDGE_TELEMETRY_MAX_ROWS :: 128
BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS :: 8
// Inclusive upper bounds in milliseconds; bucket 7 is the overflow bucket.
RECALL_TELEMETRY_LATENCY_BOUNDS_MS :: [BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS-1]f64{1, 5, 20, 50, 100, 250, 1000}

Telemetry_Kind :: enum {Counter, Gauge, Histogram}
Telemetry_Source :: enum {Bridge, Hub}
Telemetry_Metric :: struct {
	name: string,
	kind: Telemetry_Kind,
	source: Telemetry_Source,
	opt_in: bool,
	// The row carries a provider label from the bounded catalog
	// (provider_telemetry_name); every other row carries none.
	per_provider: bool,
}

TELEMETRY_METRICS :: [?]Telemetry_Metric {
	{"resource.rss_bytes", .Gauge, .Bridge, true, false},
	{"resource.pty_host_rss_bytes", .Gauge, .Bridge, true, false},
	{"resource.cpu_seconds", .Gauge, .Bridge, true, false},
	{"resource.host_mem_total_bytes", .Gauge, .Bridge, true, false},
	{"resource.host_mem_avail_bytes", .Gauge, .Bridge, true, false},
	{"resource.load1", .Gauge, .Bridge, true, false},
	{"resource.disk_free_bytes", .Gauge, .Bridge, true, false},
	{"resource.instance_rss_bytes", .Gauge, .Bridge, true, true},
	{"resource.instance_cpu_seconds", .Gauge, .Bridge, true, true},
	// Unreaped (zombie) children of the bridge process (REQ-ZL-2). A Hub older
	// than this entry skips the row (bridge_telemetry_decode), so it is additive.
	{"resource.zombie_children", .Gauge, .Bridge, true, false},
	{"recall.query_count", .Counter, .Bridge, true, false},
	{"recall.semantic_count", .Counter, .Bridge, true, false},
	{"recall.hint_fired_count", .Counter, .Bridge, true, false},
	{"recall.hint_cited_count", .Counter, .Bridge, true, false},
	{"recall.hint_duplicate_count", .Counter, .Bridge, true, false},
	{"recall.hint_none_count", .Counter, .Bridge, true, false},
	{"recall.hint_unsent_fenced_count", .Counter, .Bridge, true, false},
	{"recall.hint_unsent_late_count", .Counter, .Bridge, true, false},
	{"recall.hint_unsent_failed_count", .Counter, .Bridge, true, false},
	{"recall.task_attached_count", .Counter, .Bridge, true, false},
	{"recall.task_empty_count", .Counter, .Bridge, true, false},
	{"recall.task_unavailable_count", .Counter, .Bridge, true, false},
	{"recall.latency_ms", .Histogram, .Bridge, true, false},
	{"recall.search_latency_ms", .Histogram, .Bridge, true, false},
	{"recall.index_docs", .Gauge, .Bridge, true, false},
	{"recall.index_vectors", .Gauge, .Bridge, true, false},
	{"recall.worker_rss_bytes", .Gauge, .Bridge, true, false},
	{"recall.worker_state", .Gauge, .Bridge, true, false}, // 0=off, 1=warming, 2=ready, 3=unavailable
	// Token consumption per provider from Usage_Ledger deltas
	// (src/bridge/usage_telemetry.odin). Token and cost rows are one sample
	// per counted delta; unpriced_count is n samples of value 1.
	{"usage.input_tokens", .Counter, .Bridge, true, true},
	{"usage.cache_read_tokens", .Counter, .Bridge, true, true},
	{"usage.cache_write_tokens", .Counter, .Bridge, true, true},
	{"usage.output_tokens", .Counter, .Bridge, true, true},
	{"usage.reasoning_tokens", .Counter, .Bridge, true, true},
	{"usage.cost_usd_micros", .Counter, .Bridge, true, true},
	{"usage.unpriced_count", .Counter, .Bridge, true, true},
	{"activity.tasks_completed", .Counter, .Hub, false, false},
	{"activity.active_chains", .Gauge, .Hub, false, false},
	{"activity.agent_instances", .Gauge, .Hub, false, false},
	{"activity.bridges_connected", .Gauge, .Hub, false, false},
	{"uptime.transition", .Counter, .Hub, false, false},
}

Telemetry_Row :: struct {
	metric: string,
	// Only per_provider metrics accept a provider, from the bounded catalog.
	provider: string `json:"provider,omitempty"`,
	count: i64,
	sum, min, max: f64,
	// Histogram buckets are non-cumulative, in registry order. Gauges and
	// counters have no buckets.
	buckets: []i64 `json:"buckets,omitempty"`,
}

Bridge_Telemetry_Batch :: struct {
	type: string,
	window_start_ms: i64,
	rows: []Telemetry_Row,
}

telemetry_window_start :: proc(unix_ms: i64) -> i64 {
	return unix_ms - unix_ms % BRIDGE_TELEMETRY_WINDOW_MS
}

telemetry_batch_window_valid :: proc(start, now_ms: i64) -> bool {
	if start < 0 || start % BRIDGE_TELEMETRY_WINDOW_MS != 0 do return false
	// Subtract first so hostile timestamp input cannot overflow a window end.
	if start > now_ms || now_ms - start < BRIDGE_TELEMETRY_WINDOW_MS - BRIDGE_TELEMETRY_EARLY_SKEW_MS do return false
	return now_ms - start <= BRIDGE_TELEMETRY_WINDOW_MS + BRIDGE_TELEMETRY_GRACE_MS
}

// telemetry_batch_send_due reports whether the bridge may send a closed window
// by its own clock: after SEND_DELAY past the window end, so a bridge clock
// slightly ahead of the Hub's still lands inside the Hub's accepted range.
telemetry_batch_send_due :: proc(start, now_ms: i64) -> bool {
	return now_ms - start >= BRIDGE_TELEMETRY_WINDOW_MS + BRIDGE_TELEMETRY_SEND_DELAY_MS
}

telemetry_metric :: proc(name: string) -> (Telemetry_Metric, bool) {
	for metric in TELEMETRY_METRICS do if metric.name == name do return metric, true
	return {}, false
}

telemetry_bridge_row_valid :: proc(row: Telemetry_Row) -> bool {
	metric, known := telemetry_metric(row.metric)
	if !known || metric.source != .Bridge || !metric.opt_in do return false
	if metric.per_provider {
		if row.provider == "" || provider_telemetry_name(row.provider) != row.provider do return false
	} else if row.provider != "" do return false
	if row.count < 1 || row.count > 1_000_000 do return false
	values := [3]f64{row.sum, row.min, row.max}
	for v in values {
		if math.is_nan(v) || math.is_inf(v) || v < 0 || v > 1.0e24 do return false
	}
	if row.min > row.max do return false
	// Allow rounding in sums from multiple bounded numeric samples.
	tolerance := max(row.sum * 1.0e-12, 1.0e-12)
	if row.sum + tolerance < row.min * f64(row.count) ||
	   row.sum - tolerance > row.max * f64(row.count) {
		return false
	}
	if metric.kind != .Histogram do return len(row.buckets) == 0
	if len(row.buckets) != BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS do return false
	count: i64
	for bucket in row.buckets {
		if bucket < 0 || bucket > row.count do return false
		count += bucket
	}
	return count == row.count
}

telemetry_latency_bucket :: proc(ms: f64) -> int {
	for bound, i in RECALL_TELEMETRY_LATENCY_BOUNDS_MS do if ms <= bound do return i
	return BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS - 1
}

// telemetry_histogram_quantile estimates quantile q (0..1) of a recall latency
// histogram row: find the bucket holding rank q*count and interpolate linearly
// inside it (lower edge 0 for the first bucket; the overflow bucket ends at the
// row's max), then clamp to the row's observed [min, max]. The Home Recall
// widget (src/ui/components/home/widgetData.ts recallQuantile) mirrors this
// exactly so the widget and Grafana show the same p50/p95.
telemetry_histogram_quantile :: proc(row: Telemetry_Row, q: f64) -> (value: f64, ok: bool) {
	if row.count < 1 || len(row.buckets) != BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS || q < 0 || q > 1 do return 0, false
	bounds := RECALL_TELEMETRY_LATENCY_BOUNDS_MS
	rank := q * f64(row.count)
	cumulative: i64
	for count, i in row.buckets {
		if count == 0 do continue
		if f64(cumulative + count) >= rank || i == len(row.buckets) - 1 {
			lower := bounds[i - 1] if i > 0 else 0
			upper := bounds[i] if i < len(bounds) else max(row.max, lower)
			value = lower + (upper - lower) * max(rank - f64(cumulative), 0) / f64(count)
			return clamp(value, row.min, row.max), true
		}
		cumulative += count
	}
	return 0, false
}
