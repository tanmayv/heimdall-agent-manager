package retention

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// Shared retention worker: one hub thread deletes finished rows a little at a
// time, using one Policy per data type. Adding a data type means writing a
// Policy and registering it; the loop, batching, modes, logging and metrics
// below are shared.
//
// SAFETY. Deletion fails closed:
//   - a policy starts in Dry_Run and deletes only when an operator sets Delete;
//   - a row goes only if its settled time parses AND is older than the cutoff
//     AND the policy's may_delete check says yes, all re-read inside the same
//     transaction that deletes it;
//   - any error (list, check, delete, commit) rolls the whole batch back and
//     ends that policy's run, so a failed check deletes nothing.
//
// LOCK ORDER. Each batch is one unit of work: tx_mutex is taken first, through
// the shared factory, and released before the pause. Policies run inside it and
// must not take state_mutex, do network I/O, or publish events.
//
// LOAD. A batch lists at most BATCH_ROWS rows and stops checking at
// CHECK_BUDGET; the remaining time of the ~50 ms target is left for the delete
// and commit. Between batches the worker sleeps BATCH_PAUSE with no lock held. A
// run stops after MAX_BATCHES and the next one continues from its cursor.

BATCH_ROWS     :: 200
CHECK_BUDGET   :: 30 * time.Millisecond
BATCH_PAUSE    :: 250 * time.Millisecond
MAX_BATCHES    :: 50
RUN_INTERVAL   :: 1 * time.Hour
START_DELAY    :: 2 * time.Minute
MAX_REASONS    :: 16
DAY_MS         :: i64(24 * 60 * 60 * 1000)

Mode :: enum { Dry_Run, Off, Delete }

// Candidate is one row a policy offers. `data` points at whatever the policy
// needs to check and delete it; it lives in the batch's scratch arena.
Candidate :: struct {
	id:         string,
	settled_at: string, // RFC3339 UTC; also the sort key
	data:       rawptr,
}

// Verdict: `reason` explains a kept row in logs and metrics. It must be a
// string literal (it outlives the batch) from a small fixed set.
Verdict :: struct {
	delete_row: bool,
	reason:     string,
}

// Policy describes how one data type is cleaned up. list returns at most limit
// rows settled before cutoff, ordered by (settled_at, id), strictly after the
// given cursor ("" = from the start).
Policy :: struct {
	name:           string, // literal; metric label and --retention key
	retention_days: int,
	ctx:            rawptr,
	list:           proc(ctx: rawptr, cutoff, after_settled_at, after_id: string, limit: int) -> ([]Candidate, domain.Domain_Error),
	may_delete:     proc(ctx: rawptr, c: Candidate) -> (Verdict, domain.Domain_Error),
	delete_batch:   proc(ctx: rawptr, rows: []Candidate) -> (deleted: int, err: domain.Domain_Error),
}

// Kept reasons the worker itself produces.
KEPT_BAD_TIMESTAMP :: "bad_timestamp"
KEPT_TOO_RECENT    :: "too_recent"
KEPT_CHANGED       :: "changed"

Reason_Count :: struct {
	reason: string,
	count:  int,
}

Run_Stats :: struct {
	batches:      int,
	examined:     int,
	deleted:      int,
	would_delete: int, // Dry_Run only
	kept:         int,
	reasons:      [MAX_REASONS]Reason_Count,
	complete:     bool, // reached the end of the data this run
	failed:       bool,
	failed_stage: string, // literal
	failed_code:  domain.Error_Code,
}

Policy_State :: struct {
	policy:           Policy,
	mode:             Mode,
	cursor_settled_at: string, // heap-owned
	cursor_id:         string, // heap-owned
	metrics:          Policy_Metrics,
}

Worker :: struct {
	uow_factory: ^iface.Unit_Of_Work_Factory,
	clock:       ^platform.Clock,
	policies:    [dynamic]Policy_State,
	// Test seams; zero values mean the constants above / time.sleep.
	sleep:        proc(d: time.Duration),
	check_budget: time.Duration,
	batch_rows:   int,
	max_batches:  int,
}

// register adds a policy in Dry_Run. Call it during startup wiring only.
register :: proc(w: ^Worker, p: Policy) {
	context.allocator = runtime.heap_allocator()
	if w.policies == nil do w.policies = make([dynamic]Policy_State)
	append(&w.policies, Policy_State{policy = p, mode = .Dry_Run, metrics = policy_metrics(p.name)})
	set_mode(&w.policies[len(w.policies) - 1], .Dry_Run)
}

destroy :: proc(w: ^Worker) {
	heap := runtime.heap_allocator()
	for &st in w.policies {
		if st.cursor_settled_at != "" do delete(st.cursor_settled_at, heap)
		if st.cursor_id != "" do delete(st.cursor_id, heap)
	}
	delete(w.policies)
	w.policies = nil
}

parse_mode :: proc(text: string) -> (Mode, bool) {
	switch text {
	case "off":     return .Off, true
	case "dry-run": return .Dry_Run, true
	case "delete":  return .Delete, true
	}
	return .Dry_Run, false
}

mode_string :: proc(mode: Mode) -> string {
	switch mode {
	case .Off:     return "off"
	case .Dry_Run: return "dry-run"
	case .Delete:  return "delete"
	}
	return "dry-run"
}

set_mode :: proc(st: ^Policy_State, mode: Mode) {
	st.mode = mode
	metrics_mode(st)
}

// apply_modes reads "name=mode[,name=mode...]" (--retention). Unknown names or
// modes are an error and change nothing, so a typo in an off switch can never be
// read as "leave it running".
apply_modes :: proc(w: ^Worker, spec: string) -> (ok: bool, message: string) {
	Change :: struct { st: ^Policy_State, mode: Mode }
	changes := make([dynamic]Change, context.temp_allocator)
	for part in strings.split(spec, ",", context.temp_allocator) {
		entry := strings.trim_space(part)
		if entry == "" do continue
		eq := strings.index_byte(entry, '=')
		if eq < 1 do return false, fmt.tprintf("retention setting %q must be <policy>=off|dry-run|delete", entry)
		name := strings.trim_space(entry[:eq])
		mode, mode_ok := parse_mode(strings.trim_space(entry[eq + 1:]))
		if !mode_ok do return false, fmt.tprintf("retention setting %q must be <policy>=off|dry-run|delete", entry)
		target: ^Policy_State
		for &st in w.policies do if st.policy.name == name { target = &st; break }
		if target == nil do return false, fmt.tprintf("unknown retention policy %q", name)
		append(&changes, Change{target, mode})
	}
	for c in changes do set_mode(c.st, c.mode)
	return true, ""
}

// mode_of is a policy's current mode. A worker that is not wired, or does not
// know the policy, is Off: it never deletes.
mode_of :: proc(w: ^Worker, name: string) -> Mode {
	if w == nil do return .Off
	for &st in w.policies do if st.policy.name == name do return st.mode
	return .Off
}

// record_source_cleanup counts rows removed (or, in a dry run, that would have
// been removed) because their source went away, outside the worker's own runs.
record_source_cleanup :: proc(name: string, mode: Mode, rows, kept: int) {
	metrics_source_cleanup(name, mode, rows, kept)
	fmt.eprintfln("ham-hub retention policy=%s mode=%s source_gone rows=%d kept=%d", name, mode_string(mode), rows, kept)
}

// loop is the worker thread body; it never returns.
loop :: proc(w: ^Worker) {
	time.sleep(START_DELAY)
	for {
		run_once(w)
		time.sleep(RUN_INTERVAL)
	}
}

// run_once runs every policy that is not Off, one after the other.
run_once :: proc(w: ^Worker) {
	for &st in w.policies do _ = run_policy(w, &st)
}

// run_policy runs one policy until its data is exhausted, a batch fails, or the
// per-run batch cap is reached. Off does not touch the database at all.
run_policy :: proc(w: ^Worker, st: ^Policy_State) -> Run_Stats {
	stats: Run_Stats
	if w == nil || st == nil || st.mode == .Off do return stats
	cutoff_ms: i64
	if !cutoff_for(w, st.policy, &cutoff_ms) {
		run_failed(&stats, "configuration", .Internal_Error)
	} else {
		max_batches := w.max_batches if w.max_batches > 0 else MAX_BATCHES
		for batch in 0 ..< max_batches {
			if batch > 0 do pause(w)
			more := run_batch(w, st, cutoff_ms, &stats)
			if stats.failed || !more do break
		}
	}
	metrics_run(st, stats)
	log_run(st, stats)
	return stats
}

@(private = "file")
pause :: proc(w: ^Worker) {
	if w.sleep != nil {
		w.sleep(BATCH_PAUSE)
	} else {
		time.sleep(BATCH_PAUSE)
	}
}

@(private = "file")
cutoff_for :: proc(w: ^Worker, p: Policy, cutoff_ms: ^i64) -> bool {
	if w.uow_factory == nil || w.clock == nil do return false
	if p.retention_days <= 0 || p.list == nil || p.may_delete == nil || p.delete_batch == nil do return false
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	now_ms, ok := platform.rfc3339_to_unix_ms(platform.clock_now(w.clock))
	if !ok do return false
	cutoff_ms^ = now_ms - i64(p.retention_days) * DAY_MS
	return true
}

// run_batch is one transaction. Returns whether there may be more rows.
@(private = "file")
run_batch :: proc(w: ^Worker, st: ^Policy_State, cutoff_ms: i64, stats: ^Run_Stats) -> bool {
	// Policies call the same repositories request handlers do, which return owned
	// rows; a private arena per batch keeps this long-lived thread from growing.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		run_failed(stats, "scratch arena", .Internal_Error)
		return false
	}
	defer virtual.arena_destroy(&scratch)
	context.allocator = virtual.arena_allocator(&scratch)
	context.temp_allocator = context.allocator

	p := st.policy
	rows_limit := w.batch_rows if w.batch_rows > 0 else BATCH_ROWS
	budget := w.check_budget if w.check_budget > 0 else CHECK_BUDGET
	cutoff := platform.format_rfc3339_utc(time.unix(cutoff_ms / 1000, 0))

	uow, opened, begin_err := iface.unit_of_work_begin(w.uow_factory)
	if !opened {
		run_failed(stats, "begin", begin_err.code)
		return false
	}
	finished := false
	defer if !finished do iface.unit_of_work_rollback(&uow)

	stats.batches += 1
	started := time.tick_now() // the lock is held from here
	rows, list_err := p.list(p.ctx, cutoff, st.cursor_settled_at, st.cursor_id, rows_limit)
	if list_err.code != .None {
		run_failed(stats, "list", list_err.code)
		return false
	}
	if len(rows) > rows_limit do rows = rows[:rows_limit]
	if len(rows) == 0 {
		set_cursor(st, "", "")
		stats.complete = true
		return false
	}

	// Counted locally and merged only once the batch is final: a rolled-back
	// batch must not report rows as deleted or kept.
	local: Run_Stats
	doomed := make([dynamic]Candidate, 0, len(rows))
	last: Candidate
	for row, i in rows {
		// At least one row per batch, so a slow check still makes progress.
		if i > 0 && time.tick_since(started) >= budget do break
		last = row
		local.examined += 1
		verdict, check_err := check_row(p, row, cutoff_ms)
		if check_err.code != .None {
			run_failed(stats, "check", check_err.code)
			// Resume after the failing row next run, so one unreadable source
			// does not stop every later row from ever being looked at.
			set_cursor(st, row.settled_at, row.id)
			return false
		}
		if verdict.delete_row {
			append(&doomed, row)
		} else {
			count_kept(&local, verdict.reason, 1)
		}
	}

	if st.mode == .Delete && len(doomed) > 0 {
		deleted, delete_err := p.delete_batch(p.ctx, doomed[:])
		if delete_err.code != .None {
			run_failed(stats, "delete", delete_err.code)
			return false
		}
		finished = true // COMMIT consumes the unit of work even on failure.
		if committed, commit_err := iface.unit_of_work_commit(&uow); !committed {
			run_failed(stats, "commit", commit_err.code)
			return false
		}
		local.deleted = deleted
		if deleted < len(doomed) do count_kept(&local, KEPT_CHANGED, len(doomed) - deleted)
	} else {
		// Nothing was written: end the transaction before releasing the thread.
		finished = true
		iface.unit_of_work_rollback(&uow)
		local.would_delete = len(doomed)
	}

	merge(stats, local)
	at_end := len(rows) < rows_limit && local.examined == len(rows)
	if at_end {
		set_cursor(st, "", "")
		stats.complete = true
	} else {
		set_cursor(st, last.settled_at, last.id)
	}
	return !at_end
}

// check_row applies the rules common to every type before the policy's own: the
// row's settled time must be readable and older than the cutoff, whatever the
// policy's query returned.
@(private = "file")
check_row :: proc(p: Policy, row: Candidate, cutoff_ms: i64) -> (Verdict, domain.Domain_Error) {
	settled_ms, ok := platform.rfc3339_to_unix_ms(row.settled_at)
	if !ok do return {reason = KEPT_BAD_TIMESTAMP}, {}
	if settled_ms >= cutoff_ms do return {reason = KEPT_TOO_RECENT}, {}
	return p.may_delete(p.ctx, row)
}

@(private = "file")
set_cursor :: proc(st: ^Policy_State, settled_at, id: string) {
	heap := runtime.heap_allocator()
	old_settled_at, old_id := st.cursor_settled_at, st.cursor_id
	st.cursor_settled_at = strings.clone(settled_at, heap) if settled_at != "" else ""
	st.cursor_id = strings.clone(id, heap) if id != "" else ""
	if old_settled_at != "" do delete(old_settled_at, heap)
	if old_id != "" do delete(old_id, heap)
}

@(private = "file")
run_failed :: proc(stats: ^Run_Stats, stage: string, code: domain.Error_Code) {
	stats.failed = true
	stats.failed_stage = stage
	stats.failed_code = code
}

@(private = "file")
count_kept :: proc(stats: ^Run_Stats, reason: string, n: int) {
	stats.kept += n
	for &r in stats.reasons {
		if r.reason == "" do r.reason = reason
		if r.reason == reason {
			r.count += n
			return
		}
	}
	// More distinct reasons than slots: the total above is still exact.
}

@(private = "file")
merge :: proc(into: ^Run_Stats, from: Run_Stats) {
	into.examined += from.examined
	into.deleted += from.deleted
	into.would_delete += from.would_delete
	for r in from.reasons do if r.reason != "" do count_kept(into, r.reason, r.count)
}

// kept_for is the number of rows kept for one reason.
kept_for :: proc(stats: Run_Stats, reason: string) -> int {
	for r in stats.reasons do if r.reason == reason do return r.count
	return 0
}

// log_run audits every enabled run, including a final empty page.
@(private = "file")
log_run :: proc(st: ^Policy_State, stats: Run_Stats) {
	if stats.failed {
		fmt.eprintfln("ham-hub WARN retention policy=%s mode=%s failed stage=%s code=%v deleted=%d (the failing batch deleted nothing)", st.policy.name, mode_string(st.mode), stats.failed_stage, stats.failed_code, stats.deleted)
		return
	}
	fmt.eprintfln("ham-hub retention policy=%s mode=%s examined=%d deleted=%d would_delete=%d kept=%d batches=%d complete=%v", st.policy.name, mode_string(st.mode), stats.examined, stats.deleted, stats.would_delete, stats.kept, stats.batches, stats.complete)
}
