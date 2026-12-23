package project

import "core:math"
import contracts "odin_test:contracts"
import metrics "odin_test:lib/metrics"

// Prometheus view of the opt-in bridge telemetry windows (REQ-TELF-4).
//
// Each accepted bridge_telemetry_v1 batch REPLACES the bridge's series, so
// /metrics always shows the latest completed 30-minute window: Prometheus
// sees a step that changes at most once per window. Labels are bridge_id and,
// for metrics with variants, a bounded `kind` (fixed strings below, or a
// provider name the contract already restricts to the provider catalog).
// Series are removed on disconnect (fleet_metrics_tombstone_bridge), on
// opt-out and on revoke, like every other per-bridge family.
//
// Values per window: gauges export the window mean (sum / count); counters
// export the window count, with 0 when a received window had no such events;
// latency quantiles use contracts.telemetry_histogram_quantile, the same
// estimate the Home Recall widget shows.

TELEMETRY_LATENCY_DECIMALS :: 3

fleet_metrics_init_telemetry :: proc(reg: ^metrics.Registry, m: ^Fleet_Metrics) {
	m.telemetry_window_start = metrics.new_gauge(reg, "heimdall_bridge_telemetry_window_start_timestamp_seconds", "Start (Unix time) of the latest accepted 30-minute telemetry window; all heimdall_bridge_telemetry_* and heimdall_bridge_recall_* series describe that window. Removed on disconnect or opt-out.", {"bridge_id"})
	m.telemetry_resident = metrics.new_gauge(reg, "heimdall_bridge_telemetry_resident_bytes", "Mean resident memory of bridge-side processes over the latest telemetry window. Replaces heimdall_bridge_process_resident_bytes{process}.", {"bridge_id", "kind"})
	m.telemetry_cpu_cores = metrics.new_gauge(reg, "heimdall_bridge_telemetry_cpu_cores", "Mean CPU cores used by the bridge process over the latest telemetry window (cumulative CPU-seconds range / sampled span). Replaces rate(heimdall_bridge_process_cpu_seconds_total).", {"bridge_id", "kind"}, TELEMETRY_LATENCY_DECIMALS)
	m.telemetry_instance_resident = metrics.new_gauge(reg, "heimdall_bridge_telemetry_instance_resident_bytes", "Mean resident memory of agent instance process trees per provider (kind) over the latest telemetry window. Replaces heimdall_instance_resident_bytes{provider}.", {"bridge_id", "kind"})
	m.telemetry_instance_cpu_cores = metrics.new_gauge(reg, "heimdall_bridge_telemetry_instance_cpu_cores", "Mean CPU cores of agent instance process trees per provider (kind) over the latest telemetry window. Replaces rate(heimdall_instance_cpu_seconds_total).", {"bridge_id", "kind"}, TELEMETRY_LATENCY_DECIMALS)
	m.telemetry_host_memory = metrics.new_gauge(reg, "heimdall_bridge_telemetry_host_memory_bytes", "Mean bridge host memory (kind=total|available) over the latest telemetry window. Replaces heimdall_bridge_host_memory_bytes.", {"bridge_id", "kind"})
	m.telemetry_host_load1 = metrics.new_gauge(reg, "heimdall_bridge_telemetry_host_load1", "Mean bridge host 1-minute load average over the latest telemetry window. Replaces heimdall_bridge_host_load1.", {"bridge_id"}, 2)
	m.telemetry_disk_free = metrics.new_gauge(reg, "heimdall_bridge_telemetry_disk_free_bytes", "Mean free bytes on the bridge's scratch filesystem over the latest telemetry window. Replaces heimdall_bridge_disk_free_bytes.", {"bridge_id"})
	m.telemetry_zombie_children = metrics.new_gauge(reg, "heimdall_bridge_telemetry_zombie_children", "Most unreaped (zombie) children of the bridge process seen in one sample of the latest telemetry window. Nonzero for long means a process the bridge started is never waited for.", {"bridge_id"})
	m.recall_queries = metrics.new_gauge(reg, "heimdall_bridge_recall_queries", "Successful agent.recall (kind=recall) and agent.search (kind=search) queries in the latest telemetry window.", {"bridge_id", "kind"})
	m.recall_latency_p50 = metrics.new_gauge(reg, "heimdall_bridge_recall_latency_p50_milliseconds", "Median query latency in the latest telemetry window, interpolated from the bridge histogram. Absent when the window had no queries of that kind.", {"bridge_id", "kind"}, TELEMETRY_LATENCY_DECIMALS)
	m.recall_latency_p95 = metrics.new_gauge(reg, "heimdall_bridge_recall_latency_p95_milliseconds", "95th percentile query latency in the latest telemetry window, interpolated from the bridge histogram. Absent when the window had no queries of that kind.", {"bridge_id", "kind"}, TELEMETRY_LATENCY_DECIMALS)
	m.recall_semantic_queries = metrics.new_gauge(reg, "heimdall_bridge_recall_semantic_queries", "Queries in the latest telemetry window that used the vector (semantic) arm.", {"bridge_id"})
	m.recall_hints = metrics.new_gauge(reg, "heimdall_bridge_recall_hints", "User-message hint outcomes in the latest telemetry window: delivered (kind=fired), relevant but already shown in that conversation (kind=duplicate), no hint because too short or nothing relevant (kind=none); relevant hits found but not sent because the vault or index fenced the query (kind=unsent_fenced), the message was answered or too old by then (kind=unsent_late), or the notice was refused or dropped before reaching the agent (kind=unsent_failed); and hint-shown memories or topics later cited (kind=cited).", {"bridge_id", "kind"})
	m.recall_task_prompts = metrics.new_gauge(reg, "heimdall_bridge_recall_task_prompts", "Task leases whose TASK.md prior work in the latest telemetry window had items (kind=attached), nothing relevant (kind=empty) or the not-loaded line (kind=unavailable).", {"bridge_id", "kind"})
	m.recall_index_entries = metrics.new_gauge(reg, "heimdall_bridge_recall_index_entries", "Mean recall index size (kind=docs|vectors) over the latest telemetry window.", {"bridge_id", "kind"})
	m.recall_worker_state = metrics.new_gauge(reg, "heimdall_bridge_recall_worker_state", "Lowest (kind=min) and highest (kind=max) embedding worker state seen in the latest telemetry window: 0 off, 1 warming, 2 ready, 3 unavailable. Never average it.", {"bridge_id", "kind"})
}

@(private = "file")
telemetry_families :: proc() -> [17]^metrics.Family {
	m := &fleet_metrics
	return {
		m.telemetry_window_start, m.telemetry_resident, m.telemetry_cpu_cores,
		m.telemetry_instance_resident, m.telemetry_instance_cpu_cores, m.telemetry_host_memory,
		m.telemetry_host_load1, m.telemetry_disk_free, m.recall_queries, m.recall_latency_p50,
		m.recall_latency_p95, m.recall_semantic_queries, m.recall_hints, m.recall_index_entries,
		m.recall_worker_state, m.recall_task_prompts, m.telemetry_zombie_children,
	}
}

// fleet_metrics_clear_telemetry removes every window series of a bridge
// (disconnect, opt-out, revoke).
fleet_metrics_clear_telemetry :: proc(bridge_id: string) {
	for family in telemetry_families() do if family != nil do metrics.remove_where(family, 0, bridge_id)
}

@(private = "file")
scaled :: proc(v: f64, decimals: int) -> i64 {
	return i64(math.round(v * math.pow(10.0, f64(decimals))))
}

@(private = "file")
mean :: proc(row: contracts.Telemetry_Row) -> f64 {
	return row.sum / f64(row.count) if row.count > 0 else 0
}

// Cores from a window of cumulative CPU-second samples taken every
// BRIDGE_TELEMETRY_SAMPLE_INTERVAL_MS. A process restart inside the window
// resets its counter, so the range can overstate use for that one window.
@(private = "file")
cores :: proc(row: contracts.Telemetry_Row) -> (f64, bool) {
	if row.count < 2 do return 0, false
	span_s := f64(row.count - 1) * f64(contracts.BRIDGE_TELEMETRY_SAMPLE_INTERVAL_MS) / 1000
	return max(row.max - row.min, 0) / span_s, true
}

// fleet_metrics_apply_telemetry replaces a bridge's window series with the
// rows of a batch the Hub has just accepted and stored. Rows have already
// passed contracts.telemetry_bridge_row_valid.
fleet_metrics_apply_telemetry :: proc(bridge_id: string, window_start_ms: i64, rows: []contracts.Telemetry_Row) {
	m := &fleet_metrics
	if m.telemetry_window_start == nil do return
	fleet_metrics_clear_telemetry(bridge_id)
	metrics.gauge_set(metrics.with(m.telemetry_window_start, bridge_id), window_start_ms / 1000)
	// A received window with no events of a kind is a real zero, not missing data.
	for kind in ([]string{"recall", "search"}) do metrics.gauge_set(metrics.with(m.recall_queries, bridge_id, kind), 0)
	for kind in ([]string{"fired", "duplicate", "none", "unsent_fenced", "unsent_late", "unsent_failed", "cited"}) do metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, kind), 0)
	for kind in ([]string{"attached", "empty", "unavailable"}) do metrics.gauge_set(metrics.with(m.recall_task_prompts, bridge_id, kind), 0)
	metrics.gauge_set(metrics.with(m.recall_semantic_queries, bridge_id), 0)
	for row in rows {
		switch row.metric {
		case "resource.rss_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_resident, bridge_id, "bridge"), scaled(mean(row), 0))
		case "resource.pty_host_rss_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_resident, bridge_id, "pty_host"), scaled(mean(row), 0))
		case "recall.worker_rss_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_resident, bridge_id, "recall_worker"), scaled(mean(row), 0))
		case "resource.cpu_seconds":
			if v, ok := cores(row); ok do metrics.gauge_set(metrics.with(m.telemetry_cpu_cores, bridge_id, "bridge"), scaled(v, TELEMETRY_LATENCY_DECIMALS))
		case "resource.instance_rss_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_instance_resident, bridge_id, row.provider), scaled(mean(row), 0))
		case "resource.instance_cpu_seconds":
			if v, ok := cores(row); ok do metrics.gauge_set(metrics.with(m.telemetry_instance_cpu_cores, bridge_id, row.provider), scaled(v, TELEMETRY_LATENCY_DECIMALS))
		case "resource.host_mem_total_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_host_memory, bridge_id, "total"), scaled(mean(row), 0))
		case "resource.host_mem_avail_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_host_memory, bridge_id, "available"), scaled(mean(row), 0))
		case "resource.load1":
			metrics.gauge_set(metrics.with(m.telemetry_host_load1, bridge_id), scaled(mean(row), 2))
		case "resource.disk_free_bytes":
			metrics.gauge_set(metrics.with(m.telemetry_disk_free, bridge_id), scaled(mean(row), 0))
		case "recall.latency_ms", "recall.search_latency_ms":
			kind := "recall" if row.metric == "recall.latency_ms" else "search"
			metrics.gauge_set(metrics.with(m.recall_queries, bridge_id, kind), row.count)
			if p50, ok := contracts.telemetry_histogram_quantile(row, 0.5); ok {
				metrics.gauge_set(metrics.with(m.recall_latency_p50, bridge_id, kind), scaled(p50, TELEMETRY_LATENCY_DECIMALS))
			}
			if p95, ok := contracts.telemetry_histogram_quantile(row, 0.95); ok {
				metrics.gauge_set(metrics.with(m.recall_latency_p95, bridge_id, kind), scaled(p95, TELEMETRY_LATENCY_DECIMALS))
			}
		case "recall.semantic_count":
			metrics.gauge_set(metrics.with(m.recall_semantic_queries, bridge_id), row.count)
		case "recall.hint_fired_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "fired"), row.count)
		case "recall.hint_cited_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "cited"), row.count)
		case "recall.hint_duplicate_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "duplicate"), row.count)
		case "recall.hint_none_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "none"), row.count)
		case "recall.hint_unsent_fenced_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "unsent_fenced"), row.count)
		case "recall.hint_unsent_late_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "unsent_late"), row.count)
		case "recall.hint_unsent_failed_count":
			metrics.gauge_set(metrics.with(m.recall_hints, bridge_id, "unsent_failed"), row.count)
		case "recall.task_attached_count":
			metrics.gauge_set(metrics.with(m.recall_task_prompts, bridge_id, "attached"), row.count)
		case "recall.task_empty_count":
			metrics.gauge_set(metrics.with(m.recall_task_prompts, bridge_id, "empty"), row.count)
		case "recall.task_unavailable_count":
			metrics.gauge_set(metrics.with(m.recall_task_prompts, bridge_id, "unavailable"), row.count)
		case "recall.index_docs":
			metrics.gauge_set(metrics.with(m.recall_index_entries, bridge_id, "docs"), scaled(mean(row), 0))
		case "recall.index_vectors":
			metrics.gauge_set(metrics.with(m.recall_index_entries, bridge_id, "vectors"), scaled(mean(row), 0))
		case "recall.worker_state":
			metrics.gauge_set(metrics.with(m.recall_worker_state, bridge_id, "min"), scaled(row.min, 0))
			metrics.gauge_set(metrics.with(m.recall_worker_state, bridge_id, "max"), scaled(row.max, 0))
		case "resource.zombie_children":
			// The peak, not the mean: one window at a leak's height is the signal.
			metrics.gauge_set(metrics.with(m.telemetry_zombie_children, bridge_id), scaled(row.max, 0))
		}
	}
}
