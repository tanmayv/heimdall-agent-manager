package main

import "base:runtime"
import "core:encoding/json"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

@(private = "file")
RECALL_TELEMETRY_SECRET :: "secret-plaintext-query zebra-quokka"

@(private = "file")
recall_telemetry_test_rows :: proc(t: ^testing.T, w: ^Bridge_Telemetry_Window) -> map[string]contracts.Telemetry_Row {
	rows := make(map[string]contracts.Telemetry_Row, context.temp_allocator)
	for row in bridge_telemetry_window_rows(w) {
		testing.expectf(t, contracts.telemetry_bridge_row_valid(row), "row %s must pass the Hub validator: %v", row.metric, row)
		testing.expectf(t, row.provider == "", "row %s must carry no provider", row.metric)
		rows[row.metric] = row
	}
	return rows
}

@(test)
test_recall_telemetry_disabled_records_nothing :: proc(t: ^testing.T) {
	c: Recall_Telemetry_Counters
	for i in 0 ..< 1000 {
		recall_telemetry_record(&c, false, .Recall if i % 2 == 0 else .Search, time.Duration(i) * time.Millisecond, true)
	}
	snapshot := recall_telemetry_drain_counters(&c)
	testing.expect_value(t, snapshot, Recall_Telemetry_Snapshot{})
	w: Bridge_Telemetry_Window
	bridge_telemetry_add_recall(&w, snapshot)
	testing.expect_value(t, w.length, 0)
}

@(test)
test_recall_telemetry_rows_are_valid_and_carry_no_text :: proc(t: ^testing.T) {
	c: Recall_Telemetry_Counters
	recall_telemetry_record(&c, true, .Recall, 500 * time.Microsecond, true)
	recall_telemetry_record(&c, true, .Recall, 3 * time.Millisecond, false)
	recall_telemetry_record(&c, true, .Search, 30 * time.Millisecond, true)
	recall_telemetry_record(&c, true, .Search, 2 * time.Second, false)
	sync.atomic_add(&c.hint_fired, 2)
	sync.atomic_add(&c.hint_cited, 1)
	// Message outcomes: only already-sent and no-hint results count; operational misses do not.
	for result in ([?]Recall_Hint_Result{.Already_Sent, .No_Relevant_Hit, .Too_Short, .Expired, .Replied, .Vault_Locked, .Deadline, .Sent}) {
		recall_telemetry_hint_outcome_into(&c, true, result)
	}
	recall_telemetry_hint_outcome_into(&c, false, .Too_Short)
	sync.atomic_add(&c.task[.Attached], 3)
	sync.atomic_add(&c.task[.Unavailable], 1)
	w := Bridge_Telemetry_Window{start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	bridge_telemetry_add_recall(&w, recall_telemetry_drain_counters(&c))
	testing.expect_value(t, recall_telemetry_drain_counters(&c), Recall_Telemetry_Snapshot{})

	rows := recall_telemetry_test_rows(t, &w)
	testing.expect_value(t, len(rows), 10)
	testing.expect_value(t, rows["recall.hint_duplicate_count"].count, 1)
	testing.expect_value(t, rows["recall.hint_none_count"].count, 2)
	testing.expect_value(t, rows["recall.task_attached_count"].count, 3)
	testing.expect_value(t, rows["recall.task_unavailable_count"].count, 1)
	testing.expect(t, !("recall.task_empty_count" in rows), "a zero counter sends no row")
	recall := rows["recall.latency_ms"]
	testing.expect_value(t, recall.count, 2)
	testing.expect_value(t, recall.min, 0.5)
	testing.expect_value(t, recall.max, 3)
	testing.expect_value(t, recall.sum, 3.5)
	testing.expect(t, slice.equal(recall.buckets, []i64{1, 1, 0, 0, 0, 0, 0, 0}))
	search := rows["recall.search_latency_ms"]
	testing.expect_value(t, search.count, 2)
	testing.expect(t, slice.equal(search.buckets, []i64{0, 0, 0, 1, 0, 0, 0, 1}))
	testing.expect_value(t, rows["recall.query_count"].count, 4)
	testing.expect_value(t, rows["recall.semantic_count"].count, 2)
	testing.expect_value(t, rows["recall.hint_fired_count"].count, 2)
	testing.expect_value(t, rows["recall.hint_cited_count"].count, 1)

	// The batch on the wire holds registry names and numbers only: no query
	// text, no identifiers, and only the documented row fields.
	batch := contracts.Bridge_Telemetry_Batch{type = contracts.BRIDGE_TELEMETRY_FRAME, window_start_ms = w.start, rows = bridge_telemetry_window_rows(&w)}
	raw, err := json.marshal(batch, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	testing.expect(t, !strings.contains(string(raw), "secret"))
	value, parse_err := json.parse(raw, allocator = context.temp_allocator)
	if !testing.expect(t, parse_err == nil) do return
	for row in value.(json.Object)["rows"].(json.Array) {
		for key, field in row.(json.Object) {
			switch key {
			case "metric":
				_, known := contracts.telemetry_metric(string(field.(json.String)))
				testing.expectf(t, known, "unknown metric %v", field)
			case "count", "sum", "min", "max", "buckets":
			case:
				testing.expectf(t, false, "unexpected row field %s", key)
			}
		}
	}
}

@(test)
test_recall_telemetry_race_with_drain_keeps_rows_valid :: proc(t: ^testing.T) {
	// A query that raced the drain may leave its bucket in one window and its
	// sum in the next; both rows must still pass the Hub validator.
	w: Bridge_Telemetry_Window
	s: Recall_Telemetry_Snapshot
	s.latency[.Recall].buckets[0] = 2
	s.latency[.Recall].sum_us = 100 // the second sample's sum landed later
	s.latency[.Recall].max_us = 900
	s.latency[.Recall].min_inv = ~u64(100)
	s.latency[.Search].sum_us = 5000 // a sum without its bucket is dropped
	s.semantic = 7 // never more than the queries in the same window
	bridge_telemetry_add_recall(&w, s)
	rows := recall_telemetry_test_rows(t, &w)
	testing.expect_value(t, len(rows), 3)
	testing.expect_value(t, rows["recall.latency_ms"].sum, 0.2)
	testing.expect_value(t, rows["recall.semantic_count"].count, 2)
}

@(test)
test_recall_telemetry_gate_and_window_fold :: proc(t: ^testing.T) {
	// Local counters: other tests flip the process-wide opt-in in parallel.
	c: Recall_Telemetry_Counters
	reply := strings.concatenate({`{"v":1,"id":"r1","ok":true,"data":{"q":"`, RECALL_TELEMETRY_SECRET, `"}}`}, context.temp_allocator)
	recall_telemetry_begin()
	recall_telemetry_note_semantic()
	recall_telemetry_observe_into(&c, false, .Recall, time.tick_now(), reply)
	testing.expect_value(t, recall_telemetry_drain_counters(&c), Recall_Telemetry_Snapshot{})

	interval :: contracts.BRIDGE_TELEMETRY_WINDOW_MS
	begin :: interval * 100
	state: Bridge_Telemetry_State
	// Anything counted before the first window is dropped, not back-filled.
	recall_telemetry_observe_into(&c, true, .Search, time.tick_now(), reply)
	bridge_telemetry_advance(&state, begin + 10, &c)
	testing.expect_value(t, state.window.length, 0)
	recall_telemetry_begin()
	recall_telemetry_note_semantic()
	recall_telemetry_observe_into(&c, true, .Recall, time.tick_now(), reply)
	// A semantic note from a failed query does not leak into the next one.
	recall_telemetry_note_semantic()
	recall_telemetry_observe_into(&c, true, .Search, time.tick_now(), `{"v":1,"id":"r2","ok":false,"error":{}}`)
	sync.atomic_add(&c.hint_fired, 1)
	bridge_telemetry_advance(&state, begin + interval - 1, &c)
	testing.expect_value(t, state.window.length, 0)
	bridge_telemetry_advance(&state, begin + interval, &c)
	testing.expect_value(t, state.pending.start, begin)
	rows := recall_telemetry_test_rows(t, &state.pending)
	testing.expect_value(t, rows["recall.latency_ms"].count, 1)
	testing.expect_value(t, rows["recall.query_count"].count, 1) // the failed search is not a query
	testing.expect_value(t, rows["recall.semantic_count"].count, 1)
	testing.expect_value(t, rows["recall.hint_fired_count"].count, 1)
	_, has_search := rows["recall.search_latency_ms"]
	testing.expect(t, !has_search)

	// Opting out (bridge_telemetry_discard) drops what was counted but not sent.
	recall_telemetry_record(&bridge_recall_telemetry, true, .Search, time.Millisecond, true)
	bridge_telemetry_discard()
	testing.expect_value(t, recall_telemetry_drain(), Recall_Telemetry_Snapshot{})
}

@(test)
test_recall_telemetry_hint_citations_and_gauges :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	defer recall_message_seen_destroy(state.message_recall_seen)
	testing.expect_value(t, recall_telemetry_count_hint_citations(&state, []string{"mem_a"}), 0)
	shown := []Task_Chain_Search_Hit{{id = "mem_a"}, {id = "ktop_1:section:2"}}
	recall_message_remember(&state, "conv_1", shown)
	cited := recall_telemetry_count_hint_citations(&state, []string{"mem_a", "mem_a", "mem_b", ""}, []string{"ktop_1:section:2"})
	testing.expect_value(t, cited, 2)

	w: Bridge_Telemetry_Window
	bridge_telemetry_add_recall_gauges(&w, {has_index = true, index_docs = 120, index_vectors = 80, has_worker_rss = true, worker_rss = 1 << 20, has_worker_state = true, worker_state = .Ready})
	bridge_telemetry_add_recall_gauges(&w, {has_worker_state = true, worker_state = .Warming})
	bridge_telemetry_add_recall_gauges(&w, {worker_state = .Unavailable}) // unknown sample: not reported
	rows := recall_telemetry_test_rows(t, &w)
	testing.expect_value(t, rows["recall.index_docs"].max, 120)
	testing.expect_value(t, rows["recall.index_vectors"].count, 1)
	testing.expect_value(t, rows["recall.worker_rss_bytes"].sum, f64(1 << 20))
	testing.expect_value(t, rows["recall.worker_state"].count, 2)
	testing.expect_value(t, rows["recall.worker_state"].min, 1)

	testing.expect(t, recall_telemetry_embedding_process("/opt/heimdall/libexec/ham-embedding /cache/abc.gguf 384 abc 1 --serve-v1"))
	testing.expect(t, recall_telemetry_embedding_process("ham-embedding"))
	testing.expect(t, !recall_telemetry_embedding_process("/usr/bin/ham-bridge --worker ham-embedding"))
}

@(test)
test_recall_telemetry_busy_index_is_not_unavailable :: proc(t: ^testing.T) {
	state: Task_Chain_Search_State
	unlocked :: proc() -> Vault_Status { return .Unlocked }
	locked :: proc() -> Vault_Status { return .Locked }

	// Idle index, unlocked vault: a state is reported.
	idle := recall_telemetry_gauges_collect({}, &state, unlocked)
	testing.expect(t, idle.has_worker_state)
	testing.expect(t, idle.worker_state != .Unavailable)

	// A writer holds the index while the vault is unlocked: no state, never Unavailable.
	sync.rw_mutex_lock(&state.mutex)
	busy := recall_telemetry_gauges_collect({}, &state, unlocked)
	testing.expect(t, !busy.has_worker_state)
	w: Bridge_Telemetry_Window
	bridge_telemetry_add_recall_gauges(&w, busy)
	_, has_state := recall_telemetry_test_rows(t, &w)["recall.worker_state"]
	testing.expect(t, !has_state)

	// A busy index with a locked vault still reports the locked-vault state.
	busy_locked := recall_telemetry_gauges_collect({}, &state, locked)
	sync.rw_mutex_unlock(&state.mutex)
	testing.expect(t, busy_locked.has_worker_state)
	testing.expect_value(t, busy_locked.worker_state, recall_telemetry_worker_state(false, true))
}

@(test)
test_recall_telemetry_reply_ok :: proc(t: ^testing.T) {
	ok_reply := bridge_local_response_data("r", `{}`)
	defer delete(ok_reply)
	failed := bridge_local_response_error("r", "validation_failed", "bad")
	defer delete(failed)
	// A hostile request id cannot forge the ok field.
	forged := bridge_local_response_error(`x","ok":true,"`, "validation_failed", "bad")
	defer delete(forged)
	testing.expect(t, recall_telemetry_reply_ok(ok_reply))
	testing.expect(t, !recall_telemetry_reply_ok(failed))
	testing.expect(t, !recall_telemetry_reply_ok(forged))
	testing.expect(t, !recall_telemetry_reply_ok(""))
}

// Acceptance: < 1 us p95 added per query. Times exactly the work the local
// endpoint adds to agent.recall and agent.search: the thread-local reset, the
// semantic note, the opt-in load, the reply check, one clock read and the
// counter update. The request start tick already exists for every request.
@(private = "file")
Recall_Telemetry_Bench :: struct {
	counters: ^Recall_Telemetry_Counters,
	gate: ^bool,
	reply: string,
	per_call_ns: []f64,
}

@(private = "file")
RECALL_TELEMETRY_BENCH_BATCH :: 32

@(private = "file")
recall_telemetry_bench_run :: proc(b: ^Recall_Telemetry_Bench) {
	for &sample in b.per_call_ns {
		started := time.tick_now()
		begin := time.tick_now()
		for i in 0 ..< RECALL_TELEMETRY_BENCH_BATCH {
			recall_telemetry_begin()
			if i % 3 == 0 do recall_telemetry_note_semantic()
			recall_telemetry_observe_into(b.counters, sync.atomic_load(b.gate), .Recall if i % 2 == 0 else .Search, started, b.reply)
		}
		sample = f64(time.tick_since(begin)) / RECALL_TELEMETRY_BENCH_BATCH
	}
}

@(private = "file")
recall_telemetry_p95 :: proc(samples: []f64) -> f64 {
	slice.sort(samples)
	return samples[len(samples) * 95 / 100]
}

@(test)
test_recall_telemetry_overhead_microbenchmark :: proc(t: ^testing.T) {
	c: Recall_Telemetry_Counters
	gate := true
	reply := bridge_local_response_data("req_0123456789abcdef", `{"items":[],"warnings":[],"token_budget":1800}`)
	defer delete(reply)
	samples := make([]f64, 4096)
	defer delete(samples)
	single := Recall_Telemetry_Bench{&c, &gate, reply, samples}
	recall_telemetry_bench_run(&single) // warm up
	recall_telemetry_bench_run(&single)
	p95 := recall_telemetry_p95(samples)
	log.infof("recall telemetry overhead, 1 thread: p50=%.0f ns p95=%.0f ns per query", samples[len(samples)/2], p95)
	testing.expectf(t, p95 < 1000, "p95 %.0f ns must be under 1 us", p95)

	// Four threads on the same counters, the worst case for cache-line traffic.
	THREADS :: 4
	benches: [THREADS]Recall_Telemetry_Bench
	threads: [THREADS]^thread.Thread
	all := make([]f64, THREADS * 1024)
	defer delete(all)
	for &bench, i in benches {
		bench = {&c, &gate, reply, all[i*1024:][:1024]}
		threads[i] = thread.create_and_start_with_poly_data(&bench, recall_telemetry_bench_run)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	contended := recall_telemetry_p95(all)
	log.infof("recall telemetry overhead, %d threads: p50=%.0f ns p95=%.0f ns per query", THREADS, all[len(all)/2], contended)
	testing.expectf(t, contended < 1000, "contended p95 %.0f ns must be under 1 us", contended)

	snapshot := recall_telemetry_drain_counters(&c)
	total: u64
	for op in Recall_Telemetry_Op do for bucket in snapshot.latency[op].buckets do total += bucket
	testing.expect_value(t, total, u64((2 * 4096 + THREADS * 1024) * RECALL_TELEMETRY_BENCH_BATCH))
	testing.expect_value(t, snapshot.semantic, u64((2 * 4096 + THREADS * 1024) * 11))

	// Opted out (the default): no clock read and no counter write.
	gate = false
	recall_telemetry_bench_run(&single)
	log.infof("recall telemetry overhead, opted out: p95=%.0f ns per query", recall_telemetry_p95(samples))
	testing.expect_value(t, recall_telemetry_drain_counters(&c), Recall_Telemetry_Snapshot{})
}

@(test)
test_recall_telemetry_task_outcome_counts_a_lease_once :: proc(t: ^testing.T) {
	testing.expect(t, recall_telemetry_task_first("lease_t5_once"))
	testing.expect(t, !recall_telemetry_task_first("lease_t5_once"), "a TASK.md refresh in the same lease is not a new task")
	testing.expect(t, recall_telemetry_task_first("lease_t5_other"))
}

// REQ-HUNS-1: a message whose lookup found relevant hits but delivered no hint
// lands in exactly one bucket; misses without hits stay uncounted.
@(test)
test_recall_telemetry_found_but_not_sent_buckets :: proc(t: ^testing.T) {
	Case :: struct { result: Recall_Hint_Result, found: bool, duplicate, none, fenced, late: u64 }
	cases := []Case{
		{.Already_Sent, true, 1, 0, 0, 0},
		{.Duplicate, true, 1, 0, 0, 0},
		{.Duplicate, false, 0, 0, 0, 0},
		{.No_Relevant_Hit, true, 0, 1, 0, 0},
		{.Too_Short, false, 0, 1, 0, 0},
		{.Vault_Locked, true, 0, 0, 1, 0},
		{.Not_Ready, true, 0, 0, 1, 0},
		{.Vault_Locked, false, 0, 0, 0, 0},
		{.Not_Ready, false, 0, 0, 0, 0},
		{.Expired, true, 0, 0, 0, 1},
		{.Replied, true, 0, 0, 0, 1},
		{.Missing_Message, true, 0, 0, 0, 1},
		{.Expired, false, 0, 0, 0, 0},
		{.Replied, false, 0, 0, 0, 0},
		// Counted once, when the refused notice resolves as dropped.
		{.Queue_Failed, true, 0, 0, 0, 0},
		{.Deadline, false, 0, 0, 0, 0},
		{.Query_Error, false, 0, 0, 0, 0},
		{.Sent, true, 0, 0, 0, 0},
	}
	for c in cases {
		counters: Recall_Telemetry_Counters
		recall_telemetry_hint_outcome_into(&counters, true, c.result, c.found)
		got := recall_telemetry_drain_counters(&counters)
		testing.expectf(t, got.hint_duplicate == c.duplicate && got.hint_none == c.none &&
			got.hint_unsent[.Fenced] == c.fenced && got.hint_unsent[.Late] == c.late && got.hint_unsent[.Failed] == 0,
			"%v found=%v: duplicate %d none %d fenced %d late %d", c.result, c.found,
			got.hint_duplicate, got.hint_none, got.hint_unsent[.Fenced], got.hint_unsent[.Late])
	}
	off: Recall_Telemetry_Counters
	recall_telemetry_hint_outcome_into(&off, false, .Vault_Locked, true)
	testing.expect_value(t, recall_telemetry_drain_counters(&off), Recall_Telemetry_Snapshot{})

	// The new counters reach the window as valid registry rows.
	c: Recall_Telemetry_Counters
	sync.atomic_add(&c.hint_unsent[.Fenced], 2)
	sync.atomic_add(&c.hint_unsent[.Late], 1)
	sync.atomic_add(&c.hint_unsent[.Failed], 3)
	w := Bridge_Telemetry_Window{start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	bridge_telemetry_add_recall(&w, recall_telemetry_drain_counters(&c))
	rows := recall_telemetry_test_rows(t, &w)
	testing.expect_value(t, len(rows), 3)
	testing.expect_value(t, rows["recall.hint_unsent_fenced_count"].count, 2)
	testing.expect_value(t, rows["recall.hint_unsent_late_count"].count, 1)
	testing.expect_value(t, rows["recall.hint_unsent_failed_count"].count, 3)
}

// A reserved notice that the runtime drops counts once as failed; a delivered
// one or a repeated resolution does not.
@(test)
test_recall_telemetry_dropped_notice_counts_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	previous := hint_route_test_begin(); defer hint_route_test_end(previous)
	was := bridge_heartbeat_stats_enabled()
	defer bridge_heartbeat_stats_set_enabled(was)
	bridge_heartbeat_stats_set_enabled(true)
	instance :: "inst_hint_unsent_failed"
	room :: "chat_hint_unsent_failed"
	defer hint_route_test_forget(room)
	failed := proc() -> u64 { return sync.atomic_load(&bridge_recall_telemetry.hint_unsent[.Failed]) }

	before := failed()
	dropped := hint_route_test_reserve(t, instance, room, "msg_dropped", "ktop_18ee000000000051:section:1")
	bridge_hint_notice_resolved(instance, dropped, false)
	bridge_hint_notice_resolved(instance, dropped, false)
	testing.expect_value(t, failed() - before, 1)

	delivered := hint_route_test_reserve(t, instance, room, "msg_delivered", "ktop_18ee000000000052:section:1")
	bridge_hint_notice_resolved(instance, delivered, true)
	testing.expect_value(t, failed() - before, 1)
}
