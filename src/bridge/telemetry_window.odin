package main

import "base:runtime"
import "core:encoding/json"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

BRIDGE_TELEMETRY_SAMPLE_INTERVAL :: time.Duration(contracts.BRIDGE_TELEMETRY_SAMPLE_INTERVAL_MS) * time.Millisecond

Bridge_Telemetry_Window :: struct {
	start: i64,
	rows: [contracts.BRIDGE_TELEMETRY_MAX_ROWS]contracts.Telemetry_Row,
	length: int,
	// Recall latency buckets live with the window, not behind a row slice,
	// because windows are copied by value (bridge_telemetry_window_rows).
	histograms: [Recall_Telemetry_Op][contracts.BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS]i64,
	histogram_rows: [Recall_Telemetry_Op]int, // row index + 1; 0 = no row
}

Bridge_Telemetry_State :: struct {
	mutex: sync.Mutex,
	ready: sync.Cond,
	generation: u64,
	requested: bool,
	window, pending: Bridge_Telemetry_Window,
	last_sample_ns: i64,
}

@(private = "file")
bridge_telemetry_state: Bridge_Telemetry_State
@(private = "file")
bridge_telemetry_worker_once: sync.Once
bridge_hub_telemetry_window_v1: bool

bridge_telemetry_discard :: proc() {
	s := &bridge_telemetry_state
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	s.generation += 1
	s.requested = false
	s.window = {}
	s.pending = {}
	s.last_sample_ns = 0
	recall_telemetry_discard()
	usage_telemetry_discard()
}

bridge_telemetry_add :: proc(w: ^Bridge_Telemetry_Window, metric: string, value: f64, provider := "") {
	for &row in w.rows[:w.length] {
		if row.metric != metric || row.provider != provider do continue
		row.count += 1
		row.sum += value
		row.min = min(row.min, value)
		row.max = max(row.max, value)
		return
	}
	if w.length == len(w.rows) do return
	w.rows[w.length] = {metric = metric, provider = provider, count = 1, sum = value, min = value, max = value}
	w.length += 1
}

bridge_telemetry_add_resources :: proc(w: ^Bridge_Telemetry_Window, stats: Heartbeat_Stats) {
	if !stats.ok do return
	bridge_telemetry_add(w, "resource.rss_bytes", f64(stats.rss))
	bridge_telemetry_add(w, "resource.pty_host_rss_bytes", f64(stats.pty_host_rss))
	bridge_telemetry_add(w, "resource.cpu_seconds", stats.cpu_seconds)
	if stats.has_host_mem {
		bridge_telemetry_add(w, "resource.host_mem_total_bytes", f64(stats.host_mem_total))
		bridge_telemetry_add(w, "resource.host_mem_avail_bytes", f64(stats.host_mem_avail))
	}
	if stats.has_load1 do bridge_telemetry_add(w, "resource.load1", stats.load1)
	if stats.has_disk_free do bridge_telemetry_add(w, "resource.disk_free_bytes", f64(stats.disk_free))
	if stats.has_zombie_children do bridge_telemetry_add(w, "resource.zombie_children", f64(stats.zombie_children))
	for instance in stats.instances {
		// Return the catalog's stable string, not one owned by the sampler arena.
		provider := contracts.provider_telemetry_name(instance.provider)
		bridge_telemetry_add(w, "resource.instance_rss_bytes", f64(instance.rss_bytes), provider)
		bridge_telemetry_add(w, "resource.instance_cpu_seconds", instance.cpu_seconds, provider)
	}
}

// Advance only while holding the state lock. Never fill gaps with synthetic
// samples, nor carry a sample across a wall-clock boundary.
bridge_telemetry_advance :: proc(s: ^Bridge_Telemetry_State, now_ms: i64, recall: ^Recall_Telemetry_Counters = nil, usage: ^Usage_Telemetry_Counters = nil) {
	start := contracts.telemetry_window_start(now_ms)
	if s.pending.length != 0 && !contracts.telemetry_batch_window_valid(s.pending.start, now_ms) {
		s.pending = {}
	}
	if start == s.window.start do return
	// Recall and usage counters accumulate between boundaries; they belong to
	// the window that is closing now. Before the first window they are dropped.
	if recall != nil {
		snapshot := recall_telemetry_drain_counters(recall)
		if s.window.start != 0 do bridge_telemetry_add_recall(&s.window, snapshot)
	}
	if usage != nil {
		snapshot := usage_telemetry_drain_counters(usage)
		if s.window.start != 0 do bridge_telemetry_add_usage(&s.window, snapshot)
	}
	if s.window.length != 0 && contracts.telemetry_batch_window_valid(s.window.start, now_ms) {
		s.pending = s.window
	}
	s.window = {start = start}
}

@(private = "file")
bridge_telemetry_worker :: proc() {
	context = runtime.default_context()
	s := &bridge_telemetry_state
	for {
		sync.mutex_lock(&s.mutex)
		for !s.requested do sync.cond_wait(&s.ready, &s.mutex)
		s.requested = false
		generation, start := s.generation, s.window.start
		sync.mutex_unlock(&s.mutex)
		stats := heartbeat_stats_collect(context.temp_allocator)
		recall := recall_telemetry_gauges_collect(stats)
		sync.mutex_lock(&s.mutex)
		if generation == s.generation && start == s.window.start &&
		   start == contracts.telemetry_window_start(time.to_unix_nanoseconds(time.now()) / 1_000_000) {
			bridge_telemetry_add_resources(&s.window, stats)
			bridge_telemetry_add_recall_gauges(&s.window, recall)
		}
		sync.mutex_unlock(&s.mutex)
		free_all(context.temp_allocator)
	}
}

bridge_telemetry_tick :: proc(conn: ^ws.Connection, now_ns: i64) {
	if !sync.atomic_load(&bridge_hub_telemetry_window_v1) || !bridge_heartbeat_stats_enabled() do return
	s := &bridge_telemetry_state
	sync.once_do(&bridge_telemetry_worker_once, proc() {
		context.allocator = runtime.heap_allocator()
		thread.create_and_start(bridge_telemetry_worker, runtime.default_context())
	})
	sync.mutex_lock(&s.mutex)
	bridge_telemetry_advance(s, now_ns / 1_000_000, &bridge_recall_telemetry, &bridge_usage_telemetry)
	if bridge_hub_heartbeat_due(&s.last_sample_ns, now_ns, i64(BRIDGE_TELEMETRY_SAMPLE_INTERVAL)) {
		s.requested = true
		sync.cond_signal(&s.ready)
	}
	// Hold a closed window past the boundary so a bridge clock that runs
	// ahead of the Hub's does not send before the Hub considers it closed.
	if s.pending.length == 0 || !contracts.telemetry_batch_send_due(s.pending.start, now_ns / 1_000_000) {
		sync.mutex_unlock(&s.mutex)
		return
	}
	pending := s.pending
	s.pending = {}
	sync.mutex_unlock(&s.mutex)
	batch := contracts.Bridge_Telemetry_Batch{type = contracts.BRIDGE_TELEMETRY_FRAME, window_start_ms = pending.start, rows = bridge_telemetry_window_rows(&pending)}
	// There is no queue or retry loop here. An interrupted best-effort write
	// is a missed window, never a reason to hold up the liveness socket.
	if raw, err := json.marshal(batch, allocator = context.temp_allocator); err == nil &&
	   len(raw) <= contracts.BRIDGE_TELEMETRY_MAX_BYTES && bridge_heartbeat_stats_enabled() {
		_ = ws.send_text(conn, string(raw))
	}
}
