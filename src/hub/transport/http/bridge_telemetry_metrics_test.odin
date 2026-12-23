package http

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import project_service "odin_test:hub/service/project"
import metrics "odin_test:lib/metrics"

@(private = "file")
gather_exposition :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	metrics.gather(metrics.global(), &b)
	return strings.to_string(b)
}

// telemetry_bridge_lines returns the exposition sample lines of one bridge's
// window families (heimdall_bridge_telemetry_* and heimdall_bridge_recall_*).
@(private = "file")
telemetry_bridge_lines :: proc(out, bridge_id: string) -> [dynamic]string {
	lines := make([dynamic]string, context.temp_allocator)
	needle := strings.concatenate({`bridge_id="`, bridge_id, `"`}, context.temp_allocator)
	text := out
	for line in strings.split_lines_iterator(&text) {
		if !strings.has_prefix(line, "heimdall_bridge_telemetry_") && !strings.has_prefix(line, "heimdall_bridge_recall_") do continue
		if strings.contains(line, needle) do append(&lines, line)
	}
	return lines
}

// REQ-TELF-4: names, labels and values of the per-bridge window series.
@(test)
test_telemetry_window_metrics_names_labels_and_values :: proc(t: ^testing.T) {
	project_service.fleet_metrics_init(metrics.init_global())
	bid := "brg_telemetry_metrics"
	defer project_service.fleet_metrics_clear_telemetry(bid)
	start := i64(1_796_400_000_000)
	rows := []contracts.Telemetry_Row{
		{metric = "resource.rss_bytes", count = 2, sum = 300, min = 100, max = 200},
		{metric = "resource.pty_host_rss_bytes", count = 1, sum = 64, min = 64, max = 64},
		{metric = "resource.cpu_seconds", count = 41, sum = 4700, min = 100, max = 136},
		{metric = "resource.instance_rss_bytes", provider = "claude", count = 2, sum = 1000, min = 400, max = 600},
		{metric = "resource.instance_cpu_seconds", provider = "claude", count = 41, sum = 41, min = 0, max = 18},
		{metric = "resource.host_mem_total_bytes", count = 1, sum = 16000, min = 16000, max = 16000},
		{metric = "resource.host_mem_avail_bytes", count = 2, sum = 8000, min = 3000, max = 5000},
		{metric = "resource.load1", count = 2, sum = 1.14, min = 0.5, max = 0.64},
		{metric = "resource.disk_free_bytes", count = 1, sum = 999, min = 999, max = 999},
		{metric = "resource.zombie_children", count = 3, sum = 21, min = 0, max = 20},
		{metric = "recall.query_count", count = 12, sum = 12, min = 1, max = 1},
		{metric = "recall.latency_ms", count = 10, sum = 150, min = 2, max = 40, buckets = {0, 2, 6, 2, 0, 0, 0, 0}},
		{metric = "recall.search_latency_ms", count = 2, sum = 3000, min = 1500, max = 1500, buckets = {0, 0, 0, 0, 0, 0, 0, 2}},
		{metric = "recall.semantic_count", count = 7, sum = 7, min = 1, max = 1},
		{metric = "recall.hint_fired_count", count = 3, sum = 3, min = 1, max = 1},
		{metric = "recall.hint_duplicate_count", count = 2, sum = 2, min = 1, max = 1},
		{metric = "recall.hint_none_count", count = 5, sum = 5, min = 1, max = 1},
		{metric = "recall.hint_unsent_fenced_count", count = 1, sum = 1, min = 1, max = 1},
		{metric = "recall.hint_unsent_late_count", count = 2, sum = 2, min = 1, max = 1},
		{metric = "recall.task_attached_count", count = 4, sum = 4, min = 1, max = 1},
		{metric = "recall.task_unavailable_count", count = 1, sum = 1, min = 1, max = 1},
		{metric = "recall.index_docs", count = 2, sum = 2001, min = 1000, max = 1001},
		{metric = "recall.index_vectors", count = 1, sum = 900, min = 900, max = 900},
		{metric = "recall.worker_rss_bytes", count = 1, sum = 4096, min = 4096, max = 4096},
		{metric = "recall.worker_state", count = 3, sum = 5, min = 1, max = 2},
	}
	for row in rows do testing.expectf(t, contracts.telemetry_bridge_row_valid(row), "fixture row %s is a valid bridge row", row.metric)
	project_service.fleet_metrics_apply_telemetry(bid, start, rows)
	out := gather_exposition()
	want := []string{
		`heimdall_bridge_telemetry_window_start_timestamp_seconds{bridge_id="brg_telemetry_metrics"} 1796400000`,
		`heimdall_bridge_telemetry_resident_bytes{bridge_id="brg_telemetry_metrics",kind="bridge"} 150`,
		`heimdall_bridge_telemetry_resident_bytes{bridge_id="brg_telemetry_metrics",kind="pty_host"} 64`,
		`heimdall_bridge_telemetry_resident_bytes{bridge_id="brg_telemetry_metrics",kind="recall_worker"} 4096`,
		`heimdall_bridge_telemetry_cpu_cores{bridge_id="brg_telemetry_metrics",kind="bridge"} 0.02`,
		`heimdall_bridge_telemetry_instance_resident_bytes{bridge_id="brg_telemetry_metrics",kind="claude"} 500`,
		`heimdall_bridge_telemetry_instance_cpu_cores{bridge_id="brg_telemetry_metrics",kind="claude"} 0.01`,
		`heimdall_bridge_telemetry_host_memory_bytes{bridge_id="brg_telemetry_metrics",kind="total"} 16000`,
		`heimdall_bridge_telemetry_host_memory_bytes{bridge_id="brg_telemetry_metrics",kind="available"} 4000`,
		`heimdall_bridge_telemetry_host_load1{bridge_id="brg_telemetry_metrics"} 0.57`,
		`heimdall_bridge_telemetry_disk_free_bytes{bridge_id="brg_telemetry_metrics"} 999`,
		// The window peak, not the mean (7).
		`heimdall_bridge_telemetry_zombie_children{bridge_id="brg_telemetry_metrics"} 20`,
		`heimdall_bridge_recall_queries{bridge_id="brg_telemetry_metrics",kind="recall"} 10`,
		`heimdall_bridge_recall_queries{bridge_id="brg_telemetry_metrics",kind="search"} 2`,
		`heimdall_bridge_recall_latency_p50_milliseconds{bridge_id="brg_telemetry_metrics",kind="recall"} 12.5`,
		`heimdall_bridge_recall_latency_p95_milliseconds{bridge_id="brg_telemetry_metrics",kind="recall"} 40`,
		`heimdall_bridge_recall_latency_p50_milliseconds{bridge_id="brg_telemetry_metrics",kind="search"} 1500`,
		`heimdall_bridge_recall_semantic_queries{bridge_id="brg_telemetry_metrics"} 7`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="fired"} 3`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="cited"} 0`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="duplicate"} 2`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="none"} 5`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="unsent_fenced"} 1`,
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="unsent_late"} 2`,
		// A window without dropped notices reports zero, not the previous window's value.
		`heimdall_bridge_recall_hints{bridge_id="brg_telemetry_metrics",kind="unsent_failed"} 0`,
		`heimdall_bridge_recall_task_prompts{bridge_id="brg_telemetry_metrics",kind="attached"} 4`,
		`heimdall_bridge_recall_task_prompts{bridge_id="brg_telemetry_metrics",kind="empty"} 0`,
		`heimdall_bridge_recall_task_prompts{bridge_id="brg_telemetry_metrics",kind="unavailable"} 1`,
		`heimdall_bridge_recall_index_entries{bridge_id="brg_telemetry_metrics",kind="docs"} 1001`,
		`heimdall_bridge_recall_index_entries{bridge_id="brg_telemetry_metrics",kind="vectors"} 900`,
		`heimdall_bridge_recall_worker_state{bridge_id="brg_telemetry_metrics",kind="min"} 1`,
		`heimdall_bridge_recall_worker_state{bridge_id="brg_telemetry_metrics",kind="max"} 2`,
	}
	for line in want do testing.expectf(t, strings.contains(out, line), "missing exposition line %s", line)
	lines := telemetry_bridge_lines(out, bid)
	testing.expect_value(t, len(lines), len(want) + 1) // + search p95
	// Cardinality rule: only bridge_id and a bounded kind, never owner or text.
	for line in lines {
		labels := line[strings.index_byte(line, '{') + 1:strings.index_byte(line, '}')]
		for pair in strings.split(labels, ",", context.temp_allocator) {
			name := pair[:strings.index_byte(pair, '=')]
			testing.expectf(t, name == "bridge_id" || name == "kind", "unexpected label %s in %s", name, line)
		}
	}

	// The next window replaces the previous one: quiet recall is 0 queries
	// with no latency series, and dropped gauges disappear.
	project_service.fleet_metrics_apply_telemetry(bid, start + contracts.BRIDGE_TELEMETRY_WINDOW_MS, rows[:1])
	out = gather_exposition()
	testing.expect(t, strings.contains(out, `heimdall_bridge_recall_queries{bridge_id="brg_telemetry_metrics",kind="recall"} 0`), "quiet window exports zero queries")
	testing.expect(t, !strings.contains(out, `heimdall_bridge_recall_latency_p50_milliseconds{bridge_id="brg_telemetry_metrics"`), "no latency without queries")
	testing.expect(t, !strings.contains(out, `heimdall_bridge_telemetry_disk_free_bytes{bridge_id="brg_telemetry_metrics"}`), "gauge absent from the window is removed")
	testing.expect(t, strings.contains(out, `heimdall_bridge_telemetry_window_start_timestamp_seconds{bridge_id="brg_telemetry_metrics"} 1796401800`), "window start advances")

	// Disconnect / revoke tombstones every window series.
	project_service.fleet_metrics_tombstone_bridge(bid)
	testing.expect_value(t, len(telemetry_bridge_lines(gather_exposition(), bid)), 0)
}

// The p50/p95 estimate is shared with the Home Recall widget (recallQuantile).
@(test)
test_telemetry_histogram_quantile :: proc(t: ^testing.T) {
	row := contracts.Telemetry_Row{metric = "recall.latency_ms", count = 10, sum = 150, min = 2, max = 40, buckets = {0, 2, 6, 2, 0, 0, 0, 0}}
	p50, ok50 := contracts.telemetry_histogram_quantile(row, 0.5)
	p95, ok95 := contracts.telemetry_histogram_quantile(row, 0.95)
	testing.expect(t, ok50 && ok95)
	testing.expect_value(t, p50, 12.5)
	testing.expect_value(t, p95, 40) // 42.5 interpolated, clamped to the observed max
	first := contracts.Telemetry_Row{metric = "recall.latency_ms", count = 4, sum = 2, min = 0.2, max = 0.9, buckets = {4, 0, 0, 0, 0, 0, 0, 0}}
	low, _ := contracts.telemetry_histogram_quantile(first, 0.5)
	testing.expect_value(t, low, 0.5)
	overflow := contracts.Telemetry_Row{metric = "recall.latency_ms", count = 2, sum = 5000, min = 1200, max = 3800, buckets = {0, 0, 0, 0, 0, 0, 0, 2}}
	high, _ := contracts.telemetry_histogram_quantile(overflow, 0.5)
	testing.expect_value(t, high, 2400) // 1000 + (3800 - 1000) / 2
	_, empty := contracts.telemetry_histogram_quantile(contracts.Telemetry_Row{metric = "recall.latency_ms"}, 0.5)
	testing.expect(t, !empty, "no estimate without samples")
}

@(test)
test_telemetry_grafana_base_url :: proc(t: ^testing.T) {
	testing.expect_value(t, telemetry_grafana_base_url(" https://grafana.example.net/ "), "https://grafana.example.net")
	testing.expect_value(t, telemetry_grafana_base_url("http://127.0.0.1:3000/grafana//"), "http://127.0.0.1:3000/grafana")
	for bad in ([]string{"", "grafana.example", "javascript:alert(1)", "https://", "https:///x", "https://u:p@grafana", "https://g/?x=1", "https://g/#a", "https://g/a b", `https://g/"x`}) {
		testing.expectf(t, telemetry_grafana_base_url(bad) == "", "rejects %q", bad)
	}
}
