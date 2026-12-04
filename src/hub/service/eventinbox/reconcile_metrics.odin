package eventinbox

import "core:fmt"
import "core:strings"
import "core:time"
import retry "odin_test:hub/service/pipelineretry"
import metrics "odin_test:lib/metrics"

// Reconcile_Metrics makes a stuck event-inbox runtime visible: the EV2 outage
// (no [events] nudge for 8 days) only showed in throttled log lines.
// failures counts every failure by stage, including degraded ones (a row, the
// advisory consumer or a deletion) that no longer stop the pass;
// last_success moves only on a pass with no failure at any stage, which is
// what an alert should watch.
Reconcile_Metrics :: struct {
	failures:     ^metrics.Family, // {stage}
	last_success: ^metrics.Series,
}

// reconcile_metrics is the Hub's registration; start points the runtime at it.
// Tests that build a Runtime directly leave Runtime.metrics nil (no metrics).
reconcile_metrics: Reconcile_Metrics

reconcile_metrics_init :: proc(reg: ^metrics.Registry) {reconcile_metrics_register(reg, &reconcile_metrics)}

reconcile_metrics_register :: proc(reg: ^metrics.Registry, m: ^Reconcile_Metrics) {
	if reg == nil do return
	m.failures = metrics.new_counter(reg, "heimdall_eventinbox_reconcile_failures_total",
		"Event-inbox reconcile failures by stage, including degraded per-row, advisory and deletion failures that do not stop the pass.", {"stage"})
	m.last_success = metrics.with(metrics.new_gauge(reg, "heimdall_eventinbox_reconcile_last_success_timestamp_seconds",
		"Unix time of the last event-inbox reconcile pass that completed with no failure at any stage."))
	// A zero baseline for every stage from the first scrape.
	for stage in retry.Stage do metrics.with(m.failures, stage_label(stage))
}

stage_label :: proc(stage: retry.Stage) -> string {
	return strings.to_lower(fmt.tprintf("%v", stage), context.temp_allocator)
}

// inbox_failed records and logs one failure. It returns false so fatal call
// sites can `return inbox_failed(...)`; degraded ones discard the result.
inbox_failed :: proc(r: ^Runtime, stage: retry.Stage, status: i32 = 0, jetstream: i32 = 0, detail: string = "") -> bool {
	r.pass_failed = true
	if r.metrics != nil && r.metrics.failures != nil do metrics.counter_inc(metrics.with(r.metrics.failures, stage_label(stage)))
	return retry.failed(&r.diagnostics, "eventinbox", stage, status, jetstream, detail)
}

record_pass_success :: proc(r: ^Runtime) {
	if r.metrics != nil && r.metrics.last_success != nil do metrics.gauge_set(r.metrics.last_success, time.time_to_unix(time.now()))
}
