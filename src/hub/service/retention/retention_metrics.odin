package retention

import "core:time"
import metrics "odin_test:lib/metrics"

Retention_Metrics :: struct {
	deleted, errors, runs: ^metrics.Family,
	would_delete, kept, last_run, mode: ^metrics.Family,
	source_cleanup: ^metrics.Family,
}

Policy_Metrics :: struct {
	// Reasons already published, so a reason absent from the latest run is reset
	// to 0 instead of showing its old value forever.
	seen: [MAX_REASONS]string,
}

retention_metrics: Retention_Metrics

retention_metrics_init :: proc(reg: ^metrics.Registry) {
	if reg == nil do return
	m := &retention_metrics
	m.deleted = metrics.new_counter(reg, "heimdall_retention_rows_deleted_total", "Rows deleted by the retention worker.", {"policy"})
	m.errors = metrics.new_counter(reg, "heimdall_retention_errors_total", "Retention runs that ended in an error; the failing batch deleted nothing.", {"policy", "stage"})
	m.runs = metrics.new_counter(reg, "heimdall_retention_runs_total", "Retention runs by outcome.", {"policy", "result"})
	m.would_delete = metrics.new_gauge(reg, "heimdall_retention_would_delete_rows", "Rows the last dry run would have deleted.", {"policy"})
	m.kept = metrics.new_gauge(reg, "heimdall_retention_kept_rows", "Rows past retention the last run kept, by reason.", {"policy", "reason"})
	m.last_run = metrics.new_gauge(reg, "heimdall_retention_last_run_timestamp_seconds", "Unix time of the last retention run, successful or not.", {"policy"})
	m.source_cleanup = metrics.new_counter(reg, "heimdall_retention_source_cleanup_rows_total", "Rows handled at once because their source went away, by result: deleted, would_delete or kept.", {"policy", "result"})
	m.mode = metrics.new_gauge(reg, "heimdall_retention_mode", "Policy mode: 0 off, 1 dry run, 2 delete.", {"policy"})
}

// policy_metrics pre-creates the zero baselines of a policy's counters.
@(private)
policy_metrics :: proc(name: string) -> Policy_Metrics {
	m := &retention_metrics
	if m.deleted == nil do return {}
	metrics.with(m.deleted, name)
	metrics.with(m.runs, name, "ok")
	metrics.with(m.runs, name, "error")
	return {}
}

@(private)
metrics_source_cleanup :: proc(name: string, mode: Mode, rows, kept: int) {
	m := &retention_metrics
	if m.source_cleanup == nil || mode == .Off do return
	metrics.counter_add(metrics.with(m.source_cleanup, name, "deleted" if mode == .Delete else "would_delete"), u64(rows))
	metrics.counter_add(metrics.with(m.source_cleanup, name, "kept"), u64(kept))
}

@(private)
metrics_mode :: proc(st: ^Policy_State) {
	m := &retention_metrics
	if m.mode == nil do return
	value := i64(0)
	switch st.mode {
	case .Off:     value = 0
	case .Dry_Run: value = 1
	case .Delete:  value = 2
	}
	metrics.gauge_set(metrics.with(m.mode, st.policy.name), value)
}

@(private)
metrics_run :: proc(st: ^Policy_State, stats: Run_Stats) {
	m := &retention_metrics
	if m.deleted == nil do return
	name := st.policy.name
	metrics.counter_add(metrics.with(m.deleted, name), u64(stats.deleted))
	metrics.counter_inc(metrics.with(m.runs, name, "error" if stats.failed else "ok"))
	if stats.failed do metrics.counter_inc(metrics.with(m.errors, name, stats.failed_stage))
	metrics.gauge_set(metrics.with(m.would_delete, name), i64(stats.would_delete))
	metrics.gauge_set(metrics.with(m.last_run, name), time.time_to_unix(time.now()))
	for seen in st.metrics.seen {
		if seen != "" && kept_for(stats, seen) == 0 do metrics.gauge_set(metrics.with(m.kept, name, seen), 0)
	}
	for r in stats.reasons {
		if r.reason == "" do continue
		metrics.gauge_set(metrics.with(m.kept, name, r.reason), i64(r.count))
		for &seen in st.metrics.seen {
			if seen == "" do seen = r.reason
			if seen == r.reason do break
		}
	}
}
