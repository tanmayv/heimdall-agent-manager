package contracts

import "core:math"
import "core:strings"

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
BRIDGE_TELEMETRY_RETENTION_MS :: i64(90 * 24 * 60 * 60 * 1000)
BRIDGE_TELEMETRY_MAX_BYTES :: 16 * 1024
BRIDGE_TELEMETRY_MAX_ROWS :: 64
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
}

TELEMETRY_METRICS :: [?]Telemetry_Metric {
	{"resource.rss_bytes", .Gauge, .Bridge, true},
	{"resource.pty_host_rss_bytes", .Gauge, .Bridge, true},
	{"resource.cpu_seconds", .Gauge, .Bridge, true},
	{"resource.host_mem_total_bytes", .Gauge, .Bridge, true},
	{"resource.host_mem_avail_bytes", .Gauge, .Bridge, true},
	{"resource.load1", .Gauge, .Bridge, true},
	{"resource.disk_free_bytes", .Gauge, .Bridge, true},
	{"resource.instance_rss_bytes", .Gauge, .Bridge, true},
	{"resource.instance_cpu_seconds", .Gauge, .Bridge, true},
	{"recall.query_count", .Counter, .Bridge, true},
	{"recall.semantic_count", .Counter, .Bridge, true},
	{"recall.hint_fired_count", .Counter, .Bridge, true},
	{"recall.hint_cited_count", .Counter, .Bridge, true},
	{"recall.latency_ms", .Histogram, .Bridge, true},
	{"recall.search_latency_ms", .Histogram, .Bridge, true},
	{"recall.index_docs", .Gauge, .Bridge, true},
	{"recall.index_vectors", .Gauge, .Bridge, true},
	{"recall.worker_rss_bytes", .Gauge, .Bridge, true},
	{"recall.worker_state", .Gauge, .Bridge, true}, // 0=off, 1=warming, 2=ready, 3=unavailable
	{"activity.tasks_completed", .Counter, .Hub, false},
	{"activity.active_chains", .Gauge, .Hub, false},
	{"activity.agent_instances", .Gauge, .Hub, false},
	{"activity.bridges_connected", .Gauge, .Hub, false},
	{"uptime.transition", .Counter, .Hub, false},
}

Telemetry_Row :: struct {
	metric: string,
	// Only the two instance gauges accept a provider, from the bounded catalog.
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
	has_provider := strings.has_prefix(metric.name, "resource.instance_")
	if has_provider {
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
