package app

import "core:fmt"
import "core:thread"
import metrics "odin_test:lib/metrics"
import http "odin_test:hub/transport/http"
import bridge_service "odin_test:hub/service/bridge"
import taskv2 "odin_test:hub/service/taskv2"
import bots "odin_test:hub/service/bots"
import apps_service "odin_test:hub/service/apps"
import retention_service "odin_test:hub/service/retention"
import budgets_service "odin_test:hub/service/budgets"

run :: proc(config: Hub_Config) -> (bool, string) {
	graph: App_Graph
	ok, message := build_graph(&graph, config)
	if !ok do return false, message
	// The Hub is a long-running HTTP process; shutdown_graph is intentionally only
	// used by tests that construct App_Graph directly.
	// Background stale-instance reaper: flips agents to 'unreachable' when their
	// bridge stops heartbeating, independent of inbound bridge traffic. Launched
	// before the blocking serve. We pass &graph directly: run() blocks on serve()
	// for the process lifetime, so this stack frame (and every service pointer the
	// graph holds) stays valid — exactly like &graph.router handed to serve below.
	// A heap COPY would be unsafe: the graph's services store pointers back into
	// this graph's own fields, so a copy would alias the original anyway.
	// thread-spawn: startup (caller's allocator is the process heap)
	thread.run_with_data(rawptr(&graph), reaper_thread_entry)
	// Retention has its own thread so a slow cleanup never delays the reaper.
	// thread-spawn: startup (caller's allocator is the process heap)
	thread.run_with_data(rawptr(&graph.retention), retention_thread_entry)
	// Storage totals (budgets Q6): hourly reconcile; the first pass is the backfill.
	// thread-spawn: startup (caller's allocator is the process heap)
	thread.run_with_data(rawptr(&graph.usage_reconciler), usage_reconcile_thread_entry)
	// Apps & Scripts: every open run converges from its stored state, also after a Hub restart.
	// thread-spawn: startup (caller's allocator is the process heap)
	thread.run_with_data(rawptr(&graph.apps), apps_thread_entry)
	// Looking for new versions waits for bridges, so it has its own thread.
	// thread-spawn: startup (caller's allocator is the process heap)
	thread.run_with_data(rawptr(&graph.apps), apps_update_thread_entry)
	// Promoted bridge releases: fetched now and every 30 min off the request path;
	// GET /bridges and update checks read only the in-memory snapshot.
	bridge_service.bridge_catalog_refresher_start(&graph.bridge_update_catalog)
	// Task System v2: rebuild timers from the columns, heal lease-less
	// in_progress rows, match every Active chain once, then run the thin timer
	// thread (1 s probe of the in-memory heap; the columns stay the truth).
	taskv2.boot(&graph.task_engine)
	_ = taskv2.start_timer_thread(&graph.task_engine)
	bots.bots_runtime_reconcile(&graph.bots_runtime)
	defer bots.bots_runtime_stop(&graph.bots_runtime)
	// Private Prometheus endpoint, off unless --metrics-addr is set.
	metrics_budget_source = &graph.budgets.reg
	start_metrics_listener(metrics.global(), config.metrics_addr)
	if config.ui_origin == "" do fmt.eprintln("ham-hub WARNING: --ui-origin is empty; CSRF protection is disabled")
	served := http.serve(&graph.router, http.Server_Config{
		bind_host = config.bind_host,
		port = config.port,
		preview_origin = config.preview_origin,
		ui_origin = config.ui_origin,
		preview_ctx = rawptr(&graph.shell_session_stream_handlers),
		preview_handler = http.preview_origin_handler,
		app_hosts = config.app_hosts,
		app_gateway = &graph.app_gateway,
		static_ui_dir = config.static_ui_dir,
	})
	bridge_service.bridge_catalog_refresher_stop(&graph.bridge_update_catalog)
	if !served do return false, "hub server failed"
	return true, "hub server stopped"
}

// retention_thread_entry adapts retention.loop to the thread.run_with_data ABI.
retention_thread_entry :: proc(data: rawptr) {
	if data == nil do return
	retention_service.loop((^retention_service.Worker)(data))
}

// usage_reconcile_thread_entry adapts budgets.usage_reconcile_loop to the thread.run_with_data ABI.
usage_reconcile_thread_entry :: proc(data: rawptr) {
	if data == nil do return
	budgets_service.usage_reconcile_loop((^budgets_service.Usage_Reconciler)(data))
}

// apps_thread_entry adapts apps.reconcile_loop to the thread.run_with_data ABI.
apps_thread_entry :: proc(data: rawptr) {
	if data == nil do return
	apps_service.reconcile_loop((^apps_service.Service)(data))
}

// apps_update_thread_entry adapts apps.update_loop to the thread.run_with_data ABI.
apps_update_thread_entry :: proc(data: rawptr) {
	if data == nil do return
	apps_service.update_loop((^apps_service.Service)(data))
}

// reaper_thread_entry adapts reaper_loop to the thread.run_with_data ABI.
reaper_thread_entry :: proc(data: rawptr) {
	if data == nil do return
	reaper_loop((^App_Graph)(data))
}
