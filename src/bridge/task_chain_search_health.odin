package main

// Task-chain search refresh health (REQ-SR-1..3).
//
// The refresh used to return early, silently, on any failure and retry from
// scratch every 30 s, so one bad document kept the chain index unready for hours
// while nothing said why. This file holds what the refresh now reports:
//   - the documents it skipped (failed to decrypt or parse, or refused by the
//     index at apply), keyed by chain id, so
//     a partial index can be ready and still be flagged degraded (skipped > 0);
//   - the last error, from the fixed BRIDGE_SEARCH_ERROR_* vocabulary;
//   - one rate-limited log line per failing stage (never plaintext or ciphertext);
//   - the retry delay after an outcome, and a wake that cuts the wait short after
//     an unlock, a vault-generation change or a Hub reconnect.
//
// Lock order: Task_Chain_Search_Health.mu and Task_Chain_Search_Wake.mu are leaf
// locks. Nothing else is locked, and nothing is logged, while either is held.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

Task_Chain_Search_Stage :: enum u8 {
	Fetch,
	Parse,
	Decrypt,
	Apply,
	Generation,
}

TASK_CHAIN_SEARCH_STAGE_SYMS :: [Task_Chain_Search_Stage]Blog_Sym{
	.Fetch      = .fetch,
	.Parse      = .parse,
	.Decrypt    = .decrypt,
	.Apply      = .apply,
	.Generation = .generation,
}

// One log line per stage per interval; the next line carries how many were held back.
TASK_CHAIN_SEARCH_LOG_INTERVAL :: 5 * time.Minute
TASK_CHAIN_SEARCH_BACKOFF_MIN :: 5 * time.Second
TASK_CHAIN_SEARCH_BACKOFF_MAX :: TASK_CHAIN_SEARCH_REFRESH_SECONDS * time.Second
// Bounds the skipped-id set; further skips are only counted.
TASK_CHAIN_SEARCH_SKIPPED_ID_CAP :: 4096
TASK_CHAIN_SEARCH_LAST_ERROR_BYTES :: 48
// A chain id longer than this, or with other characters, is logged as "invalid".
TASK_CHAIN_SEARCH_LOG_ID_MAX :: 64

// One document a parser or the index left out. chain_id is owned (may be empty when the
// document did not carry one).
Task_Chain_Search_Skip :: struct {
	stage:    Task_Chain_Search_Stage,
	chain_id: string,
}

Task_Chain_Search_Refresh_Outcome :: enum u8 {
	Ok,         // every page applied (documents may have been skipped)
	Idle,       // nothing to do: vault locked or traffic stopped
	Busy,       // another refresh was running
	Failed,     // fetch, parse or apply failed; retry with backoff
	Generation, // the vault changed under the refresh; retry at once
}

Task_Chain_Search_Health :: struct {
	mu:             sync.Mutex,
	last_error:     [TASK_CHAIN_SEARCH_LAST_ERROR_BYTES]byte,
	last_error_len: int,
	// Chain id -> the stage that skipped it. Owned keys, default-allocator backed:
	// the global outlives any test allocator.
	skipped_ids:    map[string]Task_Chain_Search_Stage,
	// Skips without a chain id, or beyond TASK_CHAIN_SEARCH_SKIPPED_ID_CAP, by stage.
	skipped_other:  [Task_Chain_Search_Stage]int,
	last_logged:    [Task_Chain_Search_Stage]time.Time,
	suppressed:     [Task_Chain_Search_Stage]int,
}

bridge_task_chain_search_health: Task_Chain_Search_Health

task_chain_search_skip :: proc(skips: ^[dynamic]Task_Chain_Search_Skip, stage: Task_Chain_Search_Stage, chain_id: string) {
	if skips == nil do return
	append(skips, Task_Chain_Search_Skip{stage = stage, chain_id = strings.clone(chain_id)})
}

task_chain_search_skips_destroy :: proc(skips: ^[dynamic]Task_Chain_Search_Skip) {
	if skips == nil do return
	for skip in skips^ do delete(skip.chain_id)
	delete(skips^)
	skips^ = nil
}

@(private = "file")
task_chain_search_health_clear_skipped_locked :: proc(h: ^Task_Chain_Search_Health) {
	for id in h.skipped_ids do delete(id, runtime.default_allocator())
	clear(&h.skipped_ids)
	h.skipped_other = {}
}

@(private = "file")
task_chain_search_health_skipped_count_locked :: proc(h: ^Task_Chain_Search_Health) -> int {
	n := len(h.skipped_ids)
	for count in h.skipped_other do n += count
	return n
}

// The cause of a degraded index: decrypt if any remaining skip failed to
// decrypt, else apply if the index refused one, else parse. ok = false when
// nothing is skipped.
@(private = "file")
task_chain_search_health_skip_stage_locked :: proc(h: ^Task_Chain_Search_Health) -> (stage: Task_Chain_Search_Stage, ok: bool) {
	for cause in ([?]Task_Chain_Search_Stage{.Decrypt, .Apply}) {
		if h.skipped_other[cause] > 0 do return cause, true
		for _, skip_stage in h.skipped_ids do if skip_stage == cause do return cause, true
	}
	if task_chain_search_health_skipped_count_locked(h) > 0 do return .Parse, true
	return .Parse, false
}

@(private = "file")
task_chain_search_health_set_error_locked :: proc(h: ^Task_Chain_Search_Health, value: string) {
	h.last_error_len = copy(h.last_error[:], value)
}

// Clears skips, the last error and the log rate limit (vault lock or keyring
// change: the index they described is gone).
task_chain_search_health_reset :: proc(h: ^Task_Chain_Search_Health) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	task_chain_search_health_clear_skipped_locked(h)
	h.last_error_len = 0
	h.last_logged = {}
	h.suppressed = {}
}

// Frees the skipped-id set; tests that use their own Health only.
task_chain_search_health_destroy :: proc(h: ^Task_Chain_Search_Health) {
	task_chain_search_health_reset(h)
	delete(h.skipped_ids)
	h.skipped_ids = nil
}

// task_chain_search_health_record_page updates the skipped set after a page was
// applied: a full rebuild starts the set over, every applied chain leaves it, and
// every skip of this page joins it.
task_chain_search_health_record_page :: proc(h: ^Task_Chain_Search_Health, full_rebuild: bool, applied_chain_ids: []string, skips: []Task_Chain_Search_Skip) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	if full_rebuild do task_chain_search_health_clear_skipped_locked(h)
	for id in applied_chain_ids {
		if id not_in h.skipped_ids do continue
		key, _ := delete_key(&h.skipped_ids, id)
		delete(key, runtime.default_allocator())
	}
	for skip in skips {
		if skip.chain_id in h.skipped_ids {
			h.skipped_ids[skip.chain_id] = skip.stage // the latest cause
			continue
		}
		if skip.chain_id == "" || len(h.skipped_ids) >= TASK_CHAIN_SEARCH_SKIPPED_ID_CAP {
			h.skipped_other[skip.stage] += 1
			continue
		}
		if h.skipped_ids == nil do h.skipped_ids = make(map[string]Task_Chain_Search_Stage, allocator = runtime.default_allocator())
		h.skipped_ids[strings.clone(skip.chain_id, runtime.default_allocator())] = skip.stage
	}
}

// task_chain_search_health_finish_clean records a refresh that completed without
// a failure. last_error then names the cause of the remaining skips (decrypt or
// parse) if the index is degraded, and is cleared otherwise: an earlier failure
// of another stage (a fetch, a generation change) never outlives the refresh
// that recovered from it.
task_chain_search_health_finish_clean :: proc(h: ^Task_Chain_Search_Health) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	stage, degraded := task_chain_search_health_skip_stage_locked(h)
	if !degraded {
		h.last_error_len = 0
		return
	}
	value := task_chain_search_error_value(stage)
	task_chain_search_health_set_error_locked(h, value)
}

// task_chain_search_health_snapshot returns the heartbeat view. last_error is
// allocated with `allocator` ("" when none).
task_chain_search_health_snapshot :: proc(h: ^Task_Chain_Search_Health, allocator := context.temp_allocator) -> (last_error: string, skipped: int) {
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	if h.last_error_len > 0 do last_error = strings.clone(string(h.last_error[:h.last_error_len]), allocator)
	return last_error, task_chain_search_health_skipped_count_locked(h)
}

// task_chain_search_error_value maps a failing stage to its last_error value. A
// fetch names its HTTP status (status > 0), a missing configuration (status < 0)
// or a transport failure (status 0). Allocated with `allocator`.
task_chain_search_error_value :: proc(stage: Task_Chain_Search_Stage, hub_status := 0, allocator := context.temp_allocator) -> string {
	switch stage {
	case .Fetch:
		if hub_status > 0 do return fmt.aprintf("%s%d", contracts.BRIDGE_SEARCH_ERROR_FETCH_STATUS_PREFIX, hub_status, allocator = allocator)
		if hub_status < 0 do return strings.clone(contracts.BRIDGE_SEARCH_ERROR_FETCH_CONFIG, allocator)
		return strings.clone(contracts.BRIDGE_SEARCH_ERROR_FETCH_TRANSPORT, allocator)
	case .Parse:      return strings.clone(contracts.BRIDGE_SEARCH_ERROR_PARSE, allocator)
	case .Decrypt:    return strings.clone(contracts.BRIDGE_SEARCH_ERROR_DECRYPT, allocator)
	case .Apply:      return strings.clone(contracts.BRIDGE_SEARCH_ERROR_APPLY, allocator)
	case .Generation: return strings.clone(contracts.BRIDGE_SEARCH_ERROR_GENERATION, allocator)
	}
	return strings.clone(contracts.BRIDGE_SEARCH_ERROR_PARSE, allocator)
}

// task_chain_search_log_id returns chain_id when it looks like an id
// ([A-Za-z0-9_-], at most TASK_CHAIN_SEARCH_LOG_ID_MAX bytes), "none" when empty
// and "invalid" otherwise, so a malformed document can never put ciphertext or
// text into the log through its id field.
task_chain_search_log_id :: proc(chain_id: string) -> string {
	if chain_id == "" do return "none"
	if len(chain_id) > TASK_CHAIN_SEARCH_LOG_ID_MAX do return "invalid"
	for ch in transmute([]byte)chain_id {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case:
			return "invalid"
		}
	}
	return chain_id
}

// task_chain_search_log_detail is the local-only suffix of a stage log line:
// the chain id (when one document was skipped) and the lines held back since the
// last one. Never plaintext or ciphertext. Allocated with `allocator`.
task_chain_search_log_detail :: proc(document: bool, chain_id: string, suppressed: int, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	if document {
		strings.write_string(&b, "chain_id=")
		strings.write_string(&b, task_chain_search_log_id(chain_id))
	}
	if suppressed > 0 {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, ' ')
		strings.write_string(&b, "suppressed=")
		strings.write_int(&b, suppressed)
	}
	return strings.to_string(b)
}

// task_chain_search_health_fail records a failing stage as the last error and
// logs it, at most once per stage per TASK_CHAIN_SEARCH_LOG_INTERVAL. `skip` is
// set for one skipped document, whose chain id the line then names. Returns
// whether a line was written.
task_chain_search_health_fail :: proc(h: ^Task_Chain_Search_Health, stage: Task_Chain_Search_Stage, skip := false, chain_id := "",
	hub_status := 0, reason: Blog_Sym = .other, now := time.Time{}) -> (logged: bool) {
	at := now if now != (time.Time{}) else time.now()
	value := task_chain_search_error_value(stage, hub_status)
	suppressed := 0
	{
		sync.mutex_lock(&h.mu)
		defer sync.mutex_unlock(&h.mu)
		task_chain_search_health_set_error_locked(h, value)
		last := h.last_logged[stage]
		if last != (time.Time{}) && time.diff(last, at) < TASK_CHAIN_SEARCH_LOG_INTERVAL {
			h.suppressed[stage] += 1
			return false
		}
		h.last_logged[stage] = at
		suppressed = h.suppressed[stage]
		h.suppressed[stage] = 0
	}
	syms := TASK_CHAIN_SEARCH_STAGE_SYMS
	fields := make([dynamic]Blog_Field, 0, 3, context.temp_allocator)
	append(&fields, blog_sym(.stage, syms[stage]))
	if stage == .Fetch {
		append(&fields, blog_int(.hub_status, i64(max(hub_status, 0))))
		append(&fields, blog_sym(.reason, reason))
	}
	detail := task_chain_search_log_detail(skip, chain_id, suppressed)
	blog_emit_with_local_detail(.Warn, .search_index_error, fields[:], detail)
	return true
}

// task_chain_search_backoff is the wait after `failures` consecutive failures:
// 5 s, 10 s, 20 s, then the steady 30 s.
task_chain_search_backoff :: proc(failures: int) -> time.Duration {
	if failures <= 0 do return TASK_CHAIN_SEARCH_BACKOFF_MAX
	delay := TASK_CHAIN_SEARCH_BACKOFF_MIN
	for _ in 1 ..< min(failures, 8) do delay *= 2
	return min(delay, TASK_CHAIN_SEARCH_BACKOFF_MAX)
}

// task_chain_search_next_delay is the wait before the next refresh after
// `outcome`; it updates the consecutive-failure count. Success and an idle (locked)
// vault keep the steady cadence; a failure backs off; the first generation change
// in a row retries at once (later ones back off, so a flapping vault cannot spin).
task_chain_search_next_delay :: proc(outcome: Task_Chain_Search_Refresh_Outcome, failures: ^int) -> time.Duration {
	switch outcome {
	case .Ok, .Idle:
		failures^ = 0
		return TASK_CHAIN_SEARCH_BACKOFF_MAX
	case .Busy:
		return TASK_CHAIN_SEARCH_BACKOFF_MIN
	case .Generation:
		failures^ += 1
		if failures^ == 1 do return 0
		return task_chain_search_backoff(failures^ - 1)
	case .Failed:
		failures^ += 1
		return task_chain_search_backoff(failures^)
	}
	return TASK_CHAIN_SEARCH_BACKOFF_MAX
}

// Task_Chain_Search_Wake lets an unlock, a vault-generation change or a Hub
// reconnect cut the refresh worker's wait short.
Task_Chain_Search_Wake :: struct {
	mu:      sync.Mutex,
	cond:    sync.Cond,
	pending: bool,
}

bridge_task_chain_search_wake: Task_Chain_Search_Wake

task_chain_search_wake_signal :: proc(w: ^Task_Chain_Search_Wake) {
	sync.mutex_lock(&w.mu)
	w.pending = true
	sync.cond_signal(&w.cond)
	sync.mutex_unlock(&w.mu)
}

// task_chain_search_wake_wait waits up to `delay` for a signal. A signal that
// arrived before the wait (for example during the refresh) returns at once.
// Returns whether it was woken by a signal, and consumes it.
task_chain_search_wake_wait :: proc(w: ^Task_Chain_Search_Wake, delay: time.Duration) -> (woken: bool) {
	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	deadline := time.tick_add(time.tick_now(), delay)
	for !w.pending {
		remaining := time.tick_diff(time.tick_now(), deadline)
		if remaining <= 0 do break
		_ = sync.cond_wait_with_timeout(&w.cond, &w.mu, remaining)
	}
	woken = w.pending
	w.pending = false
	return woken
}

// bridge_task_chain_search_refresh_kick asks the refresh worker to run now and
// forget its backoff: after an unlock or keyring change, or a Hub reconnect.
bridge_task_chain_search_refresh_kick :: proc() {
	task_chain_search_wake_signal(&bridge_task_chain_search_wake)
}

// Called once per Hub connection after bridge_ready: a refresh that failed while
// the Hub was away retries now, not after its backoff.
bridge_task_chain_search_hub_reconnected :: proc() {
	bridge_task_chain_search_refresh_kick()
}

// task_chain_search_worker_wait is the worker's pause between refreshes: up to
// `delay`, cut short by a wake, which also forgets the failure count so the
// retry after it starts a fresh backoff.
task_chain_search_worker_wait :: proc(w: ^Task_Chain_Search_Wake, delay: time.Duration, failures: ^int) -> (woken: bool) {
	woken = task_chain_search_wake_wait(w, delay)
	if woken do failures^ = 0
	return woken
}

bridge_recall_ready :: proc() -> bool {
	sync.rw_mutex_shared_lock(&bridge_task_chain_search_state.mutex)
	defer sync.rw_mutex_shared_unlock(&bridge_task_chain_search_state.mutex)
	return !bridge_task_chain_search_state.vault_locked && bridge_task_chain_search_state.index.recall_ready
}
