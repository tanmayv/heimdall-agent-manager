package main

import "base:runtime"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// Opt-in recall telemetry (REQ-TELF-2). Query paths only touch fixed integer
// counters with relaxed atomics: no lock, no allocation, and no query text,
// result content or identifier ever enters them. Nothing is recorded while
// telemetry is off. The 30-minute telemetry window drains the counters at its
// boundary (bridge_telemetry_advance) and samples the gauges on its worker.

Recall_Telemetry_Op :: enum u8 {Recall, Search}

RECALL_TELEMETRY_LATENCY_METRICS :: [Recall_Telemetry_Op]string {
	.Recall = "recall.latency_ms",
	.Search = "recall.search_latency_ms",
}

// Worker states as documented in docs/bridge-telemetry.md.
Recall_Telemetry_Worker_State :: enum u8 {Off = 0, Warming = 1, Ready = 2, Unavailable = 3}

// Padded so recall and search writers do not share a cache line.
Recall_Telemetry_Latency :: struct #align(64) {
	buckets: [contracts.BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS]u64,
	sum_us: u64,
	max_us: u64,
	// Holds the maximum of ~us, that is the minimum of us. Zero means unset,
	// so the zero value needs no initialisation and a drain resets it.
	min_inv: u64,
}

// Outcome of the prior-work section of one task lease's TASK.md.
Recall_Task_Outcome :: enum u8 {Attached, Empty, Unavailable}

RECALL_TELEMETRY_TASK_METRICS :: [Recall_Task_Outcome]string {
	.Attached = "recall.task_attached_count",
	.Empty = "recall.task_empty_count",
	.Unavailable = "recall.task_unavailable_count",
}

// Why a message whose lookup found relevant hits delivered no hint, beyond
// "already sent" (hint_duplicate). See recall_telemetry_hint_outcome_into.
Recall_Hint_Unsent :: enum u8 {Fenced, Late, Failed}

RECALL_TELEMETRY_UNSENT_METRICS :: [Recall_Hint_Unsent]string {
	.Fenced = "recall.hint_unsent_fenced_count",
	.Late = "recall.hint_unsent_late_count",
	.Failed = "recall.hint_unsent_failed_count",
}

Recall_Telemetry_Counters :: struct {
	latency: [Recall_Telemetry_Op]Recall_Telemetry_Latency,
	semantic, hint_fired, hint_cited: u64,
	hint_duplicate, hint_none: u64,
	hint_unsent: [Recall_Hint_Unsent]u64,
	task: [Recall_Task_Outcome]u64,
}

// One drained window of counters, in plain integers.
Recall_Telemetry_Snapshot :: struct {
	latency: [Recall_Telemetry_Op]struct {
		buckets: [contracts.BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS]u64,
		sum_us, max_us, min_inv: u64,
	},
	semantic, hint_fired, hint_cited: u64,
	hint_duplicate, hint_none: u64,
	hint_unsent: [Recall_Hint_Unsent]u64,
	task: [Recall_Task_Outcome]u64,
}

Recall_Telemetry_Gauges :: struct {
	has_index: bool,
	index_docs, index_vectors: i64,
	has_worker_rss: bool,
	worker_rss: i64,
	// false when the index was busy and the vault is unlocked: the state is
	// unknown for this sample, so none is reported rather than a wrong one.
	has_worker_state: bool,
	worker_state: Recall_Telemetry_Worker_State,
}

bridge_recall_telemetry: Recall_Telemetry_Counters

// Set by the recall and search handlers on the calling thread when the query
// actually used the semantic arm; consumed by recall_telemetry_observe.
@(thread_local, private = "file")
recall_telemetry_semantic_flag: bool

@(private = "file")
recall_telemetry_atomic_max :: #force_inline proc "contextless" (p: ^u64, v: u64) {
	current := sync.atomic_load_explicit(p, .Relaxed)
	for v > current {
		previous, swapped := sync.atomic_compare_exchange_weak_explicit(p, current, v, .Relaxed, .Relaxed)
		if swapped do return
		current = previous
	}
}

recall_telemetry_begin :: #force_inline proc "contextless" () {
	recall_telemetry_semantic_flag = false
}

recall_telemetry_note_semantic :: #force_inline proc "contextless" () {
	recall_telemetry_semantic_flag = true
}

// Records one answered agent.recall or agent.search from the local endpoint's
// request start. Only the operation, its duration and whether it used
// semantic vectors are recorded; the reply is read only for its ok flag.
recall_telemetry_observe :: proc(op: Recall_Telemetry_Op, started: time.Tick, reply: string) {
	recall_telemetry_observe_into(&bridge_recall_telemetry, bridge_heartbeat_stats_enabled(), op, started, reply)
}

recall_telemetry_observe_into :: #force_inline proc(c: ^Recall_Telemetry_Counters, enabled: bool, op: Recall_Telemetry_Op, started: time.Tick, reply: string) {
	semantic := recall_telemetry_semantic_flag
	recall_telemetry_semantic_flag = false
	if !enabled || !recall_telemetry_reply_ok(reply) do return
	recall_telemetry_record(c, true, op, time.tick_diff(started, recall_telemetry_tick_now()), semantic)
}

// The common case is one bucket increment plus one sum add; min and max are
// load-only unless the sample is a new extreme. Disabled records nothing.
recall_telemetry_record :: #force_inline proc "contextless" (c: ^Recall_Telemetry_Counters, enabled: bool,
	op: Recall_Telemetry_Op, elapsed: time.Duration, semantic: bool) {
	if !enabled do return
	us := u64(max(i64(elapsed), 0) / i64(time.Microsecond))
	l := &c.latency[op]
	sync.atomic_add_explicit(&l.buckets[recall_telemetry_bucket(us)], 1, .Relaxed)
	sync.atomic_add_explicit(&l.sum_us, us, .Relaxed)
	recall_telemetry_atomic_max(&l.max_us, us)
	recall_telemetry_atomic_max(&l.min_inv, ~us)
	if semantic do sync.atomic_add_explicit(&c.semantic, 1, .Relaxed)
}

// Integer form of contracts.telemetry_latency_bucket (inclusive upper bounds).
recall_telemetry_bucket :: #force_inline proc "contextless" (us: u64) -> int {
	BOUNDS_US :: [contracts.BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS-1]u64{1_000, 5_000, 20_000, 50_000, 100_000, 250_000, 1_000_000}
	bounds := BOUNDS_US
	for bound, i in bounds do if us <= bound do return i
	return contracts.BRIDGE_TELEMETRY_HISTOGRAM_BUCKETS - 1
}

recall_telemetry_hint_fired :: proc() {
	if bridge_heartbeat_stats_enabled() do sync.atomic_add_explicit(&bridge_recall_telemetry.hint_fired, 1, .Relaxed)
}

// Message outcomes that did not deliver a hint. A delivered hint is counted
// on delivery (recall_telemetry_hint_fired). found says the lookup returned
// relevant hits: only then is an operational miss a found-but-not-sent
// outcome (fenced, late). Misses before or without hits (deadline, busy
// admission, expired in the queue) are not counted. A refused or dropped
// notice is counted once, when it resolves (recall_telemetry_hint_dropped),
// so Queue_Failed is not counted here.
recall_telemetry_hint_outcome :: proc(result: Recall_Hint_Result, found := false) {
	recall_telemetry_hint_outcome_into(&bridge_recall_telemetry, bridge_heartbeat_stats_enabled(), result, found)
}

recall_telemetry_hint_outcome_into :: proc "contextless" (c: ^Recall_Telemetry_Counters, enabled: bool, result: Recall_Hint_Result, found := false) {
	if !enabled do return
	#partial switch result {
	case .Already_Sent: sync.atomic_add_explicit(&c.hint_duplicate, 1, .Relaxed)
	case .No_Relevant_Hit, .Too_Short: sync.atomic_add_explicit(&c.hint_none, 1, .Relaxed)
	// Lost the reservation race to a notice citing the same items: the
	// same cause as already sent.
	case .Duplicate: if found do sync.atomic_add_explicit(&c.hint_duplicate, 1, .Relaxed)
	case .Vault_Locked, .Not_Ready: if found do sync.atomic_add_explicit(&c.hint_unsent[.Fenced], 1, .Relaxed)
	case .Expired, .Replied, .Missing_Message: if found do sync.atomic_add_explicit(&c.hint_unsent[.Late], 1, .Relaxed)
	}
}

// A reserved notice that never reached the agent: the runtime refused it or
// dropped it before dispatch.
recall_telemetry_hint_dropped :: proc() {
	if bridge_heartbeat_stats_enabled() do sync.atomic_add_explicit(&bridge_recall_telemetry.hint_unsent[.Failed], 1, .Relaxed)
}

// TASK.md is re-rendered on every refresh of a lease; only the first render of
// a lease counts. The set holds lease IDs only and is bounded: when full it is
// cleared, which can recount a long-lived lease once.
RECALL_TELEMETRY_TASK_SEEN_MAX :: 4096
@(private = "file") recall_telemetry_task_seen_mu: sync.Mutex
@(private = "file") recall_telemetry_task_seen: map[string]struct{}

recall_telemetry_task_outcome :: proc(lease_id: string, outcome: Recall_Task_Outcome) {
	if lease_id == "" || !bridge_heartbeat_stats_enabled() do return
	if recall_telemetry_task_first(lease_id) do sync.atomic_add_explicit(&bridge_recall_telemetry.task[outcome], 1, .Relaxed)
}

recall_telemetry_task_first :: proc(lease_id: string) -> bool {
	a := runtime.default_allocator()
	sync.mutex_lock(&recall_telemetry_task_seen_mu)
	defer sync.mutex_unlock(&recall_telemetry_task_seen_mu)
	if recall_telemetry_task_seen == nil do recall_telemetry_task_seen = make(map[string]struct{}, a)
	if lease_id in recall_telemetry_task_seen do return false
	if len(recall_telemetry_task_seen) >= RECALL_TELEMETRY_TASK_SEEN_MAX {
		for id in recall_telemetry_task_seen do delete(id, a)
		clear(&recall_telemetry_task_seen)
	}
	recall_telemetry_task_seen[strings.clone(lease_id, a)] = {}
	return true
}

recall_telemetry_hints_cited :: proc(n: int) {
	if n > 0 && bridge_heartbeat_stats_enabled() do sync.atomic_add_explicit(&bridge_recall_telemetry.hint_cited, u64(n), .Relaxed)
}

// The local endpoint wraps every answer as {"v":1,"id":"…","ok":…}. The id
// is JSON-escaped, so the first unescaped `","ok":` is the real field.
recall_telemetry_reply_ok :: proc(reply: string) -> bool {
	i := strings.index(reply, `","ok":`)
	return i >= 0 && strings.has_prefix(reply[i+len(`","ok":`):], "true")
}

// Counts the distinct cited memory or topic-section IDs that a delivered
// message-time hint showed in any conversation. Callers check the opt-in
// first; this runs on agent writes, never on a query path.
recall_telemetry_count_hint_citations :: proc(state: ^Task_Chain_Search_State, cited: ..[]string) -> int {
	seen := make(map[string]bool, context.temp_allocator)
	count := 0
	sync.mutex_lock(&state.message_recall_seen_mu)
	defer sync.mutex_unlock(&state.message_recall_seen_mu)
	if len(state.message_recall_seen) == 0 do return 0
	for ids in cited do for id in ids {
		if id == "" || seen[id] do continue
		seen[id] = true
		for _, shown in state.message_recall_seen {
			if id in shown^ {
				count += 1
				break
			}
		}
	}
	return count
}

recall_telemetry_drain :: proc() -> Recall_Telemetry_Snapshot {
	return recall_telemetry_drain_counters(&bridge_recall_telemetry)
}

recall_telemetry_drain_counters :: proc "contextless" (c: ^Recall_Telemetry_Counters) -> (out: Recall_Telemetry_Snapshot) {
	for op in Recall_Telemetry_Op {
		l := &c.latency[op]
		for &bucket, i in l.buckets do out.latency[op].buckets[i] = sync.atomic_exchange_explicit(&bucket, 0, .Relaxed)
		out.latency[op].sum_us = sync.atomic_exchange_explicit(&l.sum_us, 0, .Relaxed)
		out.latency[op].max_us = sync.atomic_exchange_explicit(&l.max_us, 0, .Relaxed)
		out.latency[op].min_inv = sync.atomic_exchange_explicit(&l.min_inv, 0, .Relaxed)
	}
	out.semantic = sync.atomic_exchange_explicit(&c.semantic, 0, .Relaxed)
	out.hint_fired = sync.atomic_exchange_explicit(&c.hint_fired, 0, .Relaxed)
	out.hint_cited = sync.atomic_exchange_explicit(&c.hint_cited, 0, .Relaxed)
	out.hint_duplicate = sync.atomic_exchange_explicit(&c.hint_duplicate, 0, .Relaxed)
	out.hint_none = sync.atomic_exchange_explicit(&c.hint_none, 0, .Relaxed)
	for &n, reason in c.hint_unsent do out.hint_unsent[reason] = sync.atomic_exchange_explicit(&n, 0, .Relaxed)
	for &n, outcome in c.task do out.task[outcome] = sync.atomic_exchange_explicit(&n, 0, .Relaxed)
	return
}

recall_telemetry_discard :: proc() {
	_ = recall_telemetry_drain()
}

@(private = "file")
recall_telemetry_add_count :: proc(w: ^Bridge_Telemetry_Window, metric: string, n: u64) {
	if n == 0 || w.length == len(w.rows) do return
	// A counter row is n samples of value 1, within the Hub's count cap.
	count := i64(min(n, 1_000_000))
	w.rows[w.length] = {metric = metric, count = count, sum = f64(count), min = 1, max = 1}
	w.length += 1
}

// Adds the drained counters to a window as registry rows. A query that raced
// the drain can leave one of its fields in each window, so every row is made
// self-consistent here (the Hub rejects rows whose sum falls outside
// count*[min, max]).
bridge_telemetry_add_recall :: proc(w: ^Bridge_Telemetry_Window, snapshot: Recall_Telemetry_Snapshot) {
	metrics := RECALL_TELEMETRY_LATENCY_METRICS
	queries: u64
	for op in Recall_Telemetry_Op {
		h := snapshot.latency[op]
		count: u64
		for bucket in h.buckets do count += bucket
		if count == 0 || count > 1_000_000 || w.length == len(w.rows) do continue
		queries += count
		max_ms := f64(h.max_us) / 1000
		min_ms := f64(~h.min_inv) / 1000 if h.min_inv != 0 else max_ms
		if min_ms > max_ms do min_ms = max_ms
		sum_ms := clamp(f64(h.sum_us) / 1000, min_ms * f64(count), max_ms * f64(count))
		row := contracts.Telemetry_Row{metric = metrics[op], count = i64(count), sum = sum_ms, min = min_ms, max = max_ms}
		for bucket, i in h.buckets do w.histograms[op][i] = i64(bucket)
		w.histogram_rows[op] = w.length + 1
		w.rows[w.length] = row
		w.length += 1
	}
	recall_telemetry_add_count(w, "recall.query_count", queries)
	recall_telemetry_add_count(w, "recall.semantic_count", min(snapshot.semantic, queries))
	recall_telemetry_add_count(w, "recall.hint_fired_count", snapshot.hint_fired)
	recall_telemetry_add_count(w, "recall.hint_cited_count", snapshot.hint_cited)
	recall_telemetry_add_count(w, "recall.hint_duplicate_count", snapshot.hint_duplicate)
	recall_telemetry_add_count(w, "recall.hint_none_count", snapshot.hint_none)
	unsent_metrics := RECALL_TELEMETRY_UNSENT_METRICS
	for n, reason in snapshot.hint_unsent do recall_telemetry_add_count(w, unsent_metrics[reason], n)
	task_metrics := RECALL_TELEMETRY_TASK_METRICS
	for n, outcome in snapshot.task do recall_telemetry_add_count(w, task_metrics[outcome], n)
}

// Binds histogram rows to the bucket storage of the window that holds them.
// Windows are copied by value, so the slice is set only when sending.
bridge_telemetry_window_rows :: proc(w: ^Bridge_Telemetry_Window) -> []contracts.Telemetry_Row {
	for row_index, op in w.histogram_rows {
		if row_index > 0 && row_index <= w.length do w.rows[row_index-1].buckets = w.histograms[op][:]
	}
	return w.rows[:w.length]
}

bridge_telemetry_add_recall_gauges :: proc(w: ^Bridge_Telemetry_Window, g: Recall_Telemetry_Gauges) {
	if g.has_index {
		bridge_telemetry_add(w, "recall.index_docs", f64(g.index_docs))
		bridge_telemetry_add(w, "recall.index_vectors", f64(g.index_vectors))
	}
	if g.has_worker_rss do bridge_telemetry_add(w, "recall.worker_rss_bytes", f64(g.worker_rss))
	if g.has_worker_state do bridge_telemetry_add(w, "recall.worker_state", f64(g.worker_state))
}

// Runs on the telemetry worker, never on a query path. Index counts use a
// try-lock so a long refresh is skipped rather than waited for.
//
// A missed try-lock only means a writer (feed sync, vector build, hint queue)
// holds the index. It says nothing about the vault, so it must not report
// Unavailable: the widget and dashboard take the window max, and one busy
// sample would mark a healthy bridge Unavailable for the whole window.
recall_telemetry_gauges_collect :: proc(
	stats: Heartbeat_Stats, index_state: ^Task_Chain_Search_State = nil,
	vault_status: proc() -> Vault_Status = bridge_vault_status,
) -> (g: Recall_Telemetry_Gauges) {
	state := index_state if index_state != nil else &bridge_task_chain_search_state
	if stats.ok do g.has_worker_rss, g.worker_rss = true, stats.embedding_rss
	vectors_ready, locked, known := false, true, false
	if sync.rw_mutex_try_shared_lock(&state.mutex) {
		known = true
		locked = state.vault_locked
		vectors_ready = !locked && recall_vectors_usable(&state.index) && state.index.vector_ready
		if !locked && state.index.db != nil {
			docs, docs_ok := recall_telemetry_count_rows(state.index.db, "SELECT COUNT(*) FROM task_chain_search_docs")
			vectors, vectors_ok := recall_telemetry_count_rows(state.index.db, "SELECT COUNT(*) FROM recall_vectors")
			if docs_ok && vectors_ok do g.has_index, g.index_docs, g.index_vectors = true, docs, vectors
		}
		sync.rw_mutex_shared_unlock(&state.mutex)
	} else if vault_status() != .Unlocked {
		known = true // a locked vault is Unavailable whatever the index is doing
	}
	if known do g.has_worker_state, g.worker_state = true, recall_telemetry_worker_state(vectors_ready, locked)
	return
}

recall_telemetry_worker_state :: proc(vectors_ready, vault_locked: bool) -> Recall_Telemetry_Worker_State {
	dir := bridge_embedding_dir()
	_, model, _ := contracts.bridge_embedding_selection(bridge_embedding_config(dir))
	if model.id == "" || bridge_embedding_backend_path(dir, probe = false) == "" do return .Off
	if vault_locked do return .Unavailable
	if sync.mutex_try_lock(&bridge_embedding_mu) {
		failed := bridge_embedding_runtime.failed.id == model.id
		sync.mutex_unlock(&bridge_embedding_mu)
		if failed do return .Unavailable
	}
	return .Ready if vectors_ready else .Warming
}

@(private = "file")
recall_telemetry_count_rows :: proc(db: Task_Chain_Search_SQLite, query: cstring) -> (i64, bool) {
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(db, query, -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return 0, false
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_ROW do return 0, false
	return sqlite3_column_int64(stmt, 0), true
}

// True when a ps row is an embedding worker process (warm query worker or a
// background indexing batch), judged by its program's basename.
recall_telemetry_embedding_process :: proc(args: string) -> bool {
	program := args
	if space := strings.index_byte(program, ' '); space >= 0 do program = program[:space]
	return strings.has_prefix(filepath.base(program), BRIDGE_EMBEDDING_WORKER_NAME)
}
