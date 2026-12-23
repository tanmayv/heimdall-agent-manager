package domain

// Task-level token usage (chain "Task-level token usage", REQ-TTU-1; plan
// sections 4-5). Pure records and functions only: no I/O. Storage and the
// recording transaction are REQ-TTU-2, the read handlers REQ-TTU-3.
//
// Model. Each run's usage ledger is an odometer. For every status frame the hub
// subtracts the last stored reading of (agent_instance_id, run_count) from the
// run's cumulative figures and adds the delta to one bucket
// (task_id, attempt_no, role, agent_instance_id). Bucket writes follow the
// instance lifetime guards exactly (task_token_delta), so buckets change only
// when the lifetime figure of chain_token_instance_from changes:
//   - a snapshot counts only while its run is uncounted (the snapshot_counted
//     test of chain_token_instance_from);
//   - a final counts only when the guarded totals UPDATE
//     (agent_add_token_totals_sqlite) reported that it added the run;
//   - a promoted stale snapshot was attributed when it arrived and adds
//     nothing (except a legacy run, which has no snapshot deltas and is
//     attributed once, when its run is counted).
// Usage that is on no task is never stored: Chain (no task) is derived per
// instance as lifetime - buckets + reset_excess (task_chain_token_by_task).

import "core:slice"
import "core:strings"

TASK_TOKEN_ROLE_WORK :: "work"
TASK_TOKEN_ROLE_REVIEW :: "review"

// task_token_role_valid: a bucket role is the claim kind, work or review.
task_token_role_valid :: proc(role: string) -> bool {
	return role == TASK_TOKEN_ROLE_WORK || role == TASK_TOKEN_ROLE_REVIEW
}

// Task_Token_Figures is the per-bucket figure: the consumption channels, cost,
// tool calls and the legacy figure of runs without consumption. Unlike
// Chain_Token_Figures it has no run counters and no context/output sizes: those
// cannot be split across buckets (plan section 6, Figures). Signed, because a
// derived Chain (no task) figure may (by a bug) go negative and is never
// clamped (plan section 5.3).
Task_Token_Figures :: struct {
	consumed_input:       i64, // uncached input
	consumed_cache_read:  i64,
	consumed_cache_write: i64,
	consumed_output:      i64,
	consumed_reasoning:   i64, // subset of consumed_output
	cost_usd_micros:      i64,
	cost_flags:           int, // AGENT_TOKEN_COST_* bits
	legacy_tokens:        i64, // context + output of runs without consumption
	tool_calls:           i64,
}

// task_token_figures_total is "tokens used": consumption plus the legacy figure,
// the same definition as chain_token_figures_total.
task_token_figures_total :: proc(f: Task_Token_Figures) -> i64 {
	return f.consumed_input + f.consumed_cache_read + f.consumed_cache_write + f.consumed_output + f.legacy_tokens
}

// task_token_figures_partial: part of the figure is the legacy estimate.
task_token_figures_partial :: proc(f: Task_Token_Figures) -> bool {
	return f.legacy_tokens > 0
}

// task_token_figures_cache_share is cache read / total, 0 to 1 (0 when empty).
task_token_figures_cache_share :: proc(f: Task_Token_Figures) -> f64 {
	total := task_token_figures_total(f)
	if total <= 0 || f.consumed_cache_read <= 0 do return 0
	return min(f64(f.consumed_cache_read) / f64(total), 1)
}

task_token_figures_is_zero :: proc(f: Task_Token_Figures) -> bool {
	return f == Task_Token_Figures{}
}

task_token_figures_add :: proc(dst: ^Task_Token_Figures, src: Task_Token_Figures) {
	dst.consumed_input += src.consumed_input
	dst.consumed_cache_read += src.consumed_cache_read
	dst.consumed_cache_write += src.consumed_cache_write
	dst.consumed_output += src.consumed_output
	dst.consumed_reasoning += src.consumed_reasoning
	dst.cost_usd_micros += src.cost_usd_micros
	dst.cost_flags |= src.cost_flags
	dst.legacy_tokens += src.legacy_tokens
	dst.tool_calls += src.tool_calls
}

// task_token_figures_sub subtracts every counter (flags are kept from dst).
task_token_figures_sub :: proc(dst: ^Task_Token_Figures, src: Task_Token_Figures) {
	dst.consumed_input -= src.consumed_input
	dst.consumed_cache_read -= src.consumed_cache_read
	dst.consumed_cache_write -= src.consumed_cache_write
	dst.consumed_output -= src.consumed_output
	dst.consumed_reasoning -= src.consumed_reasoning
	dst.cost_usd_micros -= src.cost_usd_micros
	dst.legacy_tokens -= src.legacy_tokens
	dst.tool_calls -= src.tool_calls
}

// task_token_figures_from_chain projects an instance lifetime figure onto the
// bucket channels (run counters and context/output sizes are dropped).
task_token_figures_from_chain :: proc(f: Chain_Token_Figures) -> Task_Token_Figures {
	return Task_Token_Figures{
		consumed_input = f.consumed_input, consumed_cache_read = f.consumed_cache_read,
		consumed_cache_write = f.consumed_cache_write, consumed_output = f.consumed_output,
		consumed_reasoning = f.consumed_reasoning, cost_usd_micros = f.cost_usd_micros,
		cost_flags = f.cost_flags, legacy_tokens = f.legacy_tokens, tool_calls = f.tool_calls,
	}
}

// Task_Token_Meter is one cumulative reading of a run's ledger (what
// agent_token_readings stores), or the difference of two readings.
Task_Token_Meter :: struct {
	input_uncached:  i64,
	cache_read:      i64,
	cache_write:     i64,
	consumed_output: i64,
	reasoning:       i64,
	cost_usd_micros: i64,
	tool_calls:      i64,
}

// task_token_meter_from_usage is the cumulative reading of a snapshot or final
// that carries consumption.
task_token_meter_from_usage :: proc(u: Agent_Token_Usage) -> Task_Token_Meter {
	c := u.consumption
	// Clamped like agent_add_token_totals_sqlite binds them, so a bucket gains
	// exactly what the totals gain.
	return Task_Token_Meter{input_uncached = max(c.input, 0), cache_read = max(c.cache_read, 0), cache_write = max(c.cache_write, 0),
		consumed_output = max(c.output, 0), reasoning = max(c.reasoning, 0), cost_usd_micros = max(c.cost_usd_micros, 0), tool_calls = max(u.tool_calls, 0)}
}

// task_token_meter_decreased: some counter of next is below prev (a ledger reset
// or a provider resume replay).
task_token_meter_decreased :: proc(prev, next: Task_Token_Meter) -> bool {
	return next.input_uncached < prev.input_uncached || next.cache_read < prev.cache_read ||
		next.cache_write < prev.cache_write || next.consumed_output < prev.consumed_output ||
		next.reasoning < prev.reasoning || next.cost_usd_micros < prev.cost_usd_micros ||
		next.tool_calls < prev.tool_calls
}

task_token_meter_sub :: proc(a, b: Task_Token_Meter) -> Task_Token_Meter {
	return Task_Token_Meter{a.input_uncached - b.input_uncached, a.cache_read - b.cache_read, a.cache_write - b.cache_write,
		a.consumed_output - b.consumed_output, a.reasoning - b.reasoning, a.cost_usd_micros - b.cost_usd_micros, a.tool_calls - b.tool_calls}
}

task_token_meter_add :: proc(a, b: Task_Token_Meter) -> Task_Token_Meter {
	return Task_Token_Meter{a.input_uncached + b.input_uncached, a.cache_read + b.cache_read, a.cache_write + b.cache_write,
		a.consumed_output + b.consumed_output, a.reasoning + b.reasoning, a.cost_usd_micros + b.cost_usd_micros, a.tool_calls + b.tool_calls}
}

// task_token_meter_total is the consumption total of a meter (reasoning is
// inside output), the scalar reconciliation.reset_excess reports.
task_token_meter_total :: proc(m: Task_Token_Meter) -> i64 {
	return m.input_uncached + m.cache_read + m.cache_write + m.consumed_output
}

// task_token_figures_from_meter: a meter delta as bucket figures.
task_token_figures_from_meter :: proc(m: Task_Token_Meter, cost_flags: int = 0) -> Task_Token_Figures {
	return Task_Token_Figures{consumed_input = m.input_uncached, consumed_cache_read = m.cache_read,
		consumed_cache_write = m.cache_write, consumed_output = m.consumed_output, consumed_reasoning = m.reasoning,
		cost_usd_micros = m.cost_usd_micros, cost_flags = cost_flags, tool_calls = m.tool_calls}
}

// Task_Token_Bucket_Key names the bucket a delta goes to. chain_id is always
// the INSTANCE's chain (the key of the chain total), not the task's chain.
Task_Token_Bucket_Key :: struct {
	chain_id:   string,
	task_id:    string,
	attempt_no: int,
	role:       string, // TASK_TOKEN_ROLE_*
}

task_token_bucket_key_set :: proc(k: Task_Token_Bucket_Key) -> bool {
	return k.task_id != ""
}

// Task_Token_Bucket is one task_token_usage row: one holder's usage on one
// (task, attempt, role). Strings are borrowed from the source.
Task_Token_Bucket :: struct {
	owner_user_id:     string,
	chain_id:          string,
	task_id:           string,
	attempt_no:        int,
	role:              string,
	agent_instance_id: string,
	agent_id:          string,
	figures:           Task_Token_Figures,
	first_at:          string,
	last_at:           string,
}

// Agent_Token_Reading is one agent_token_readings row: the last cumulative
// reading of an uncounted run, its tail state and the bucket of its last
// delta. The row is deleted when its run is counted. Strings are borrowed.
Agent_Token_Reading :: struct {
	agent_instance_id: string,
	run_count:         int,
	epoch:             string,
	meter:             Task_Token_Meter,
	// tail_open: deltas of this run without a claim still go to last (plan 4.1.3).
	tail_open:         bool,
	// reset_excess: readings attributed before a ledger reset that the lifetime
	// figure no longer contains (plan 4.1.4). Per channel, so the derived
	// Chain (no task) figure stays exact for cost as well as tokens.
	reset_excess:      Task_Token_Meter,
	last:              Task_Token_Bucket_Key,
	updated_at:        string,
}

// Task_Token_Input_Kind is the member of a status frame being applied.
Task_Token_Input_Kind :: enum {
	Snapshot,  // agent_instance_status.token_usage
	Final,     // agent_instance_status.token_usage_final
	Promotion, // a stale uncounted stored snapshot counted as its run's final
}

// Task_Token_Counted_State is the instance's counted-totals state BEFORE the
// frame (agent_instances.has_token_totals / token_totals_last_run).
Task_Token_Counted_State :: struct {
	has_totals: bool,
	last_run:   int,
}

// task_token_run_counted mirrors snapshot_counted in chain_token_instance_from
// exactly: run_count 0 (generation unknown) is never counted.
task_token_run_counted :: proc(state: Task_Token_Counted_State, run_count: int) -> bool {
	return run_count > 0 && state.has_totals && run_count <= state.last_run
}

// task_token_totals_guard_accepts mirrors the WHERE clause of
// agent_add_token_totals_sqlite (COALESCE(token_totals_last_run, 0) < run AND
// run <= run_count, run > 0) for callers and tests that need the prediction.
// The recording path must use the UPDATE's own result, not this prediction.
task_token_totals_guard_accepts :: proc(state: Task_Token_Counted_State, instance_run_count, run: int) -> bool {
	last := state.last_run if state.has_totals else 0
	return run > 0 && last < run && run <= instance_run_count
}

Task_Token_Delta_Outcome :: enum {
	Refused,   // the guards refuse the input: write nothing at all
	// Unchanged: replay; the delta is zero and the meter is current. The caller
	// still saves tail_open / last when bucket selection changed them.
	Unchanged,
	Applied,   // add delta to the selected bucket (it may be zero) and save the reading
	Closed,    // the run is counted: add delta (may be zero), delete the reading
}

// Task_Token_Delta is what one input adds.
Task_Token_Delta :: struct {
	outcome:       Task_Token_Delta_Outcome,
	// Figures to add to the run's bucket (Applied / Closed). Zero is valid.
	delta:         Task_Token_Figures,
	// Applied: the reading to store (meter, epoch, reset_excess); the caller
	// sets tail_open / last from task_token_select_bucket.
	reading:       Agent_Token_Reading,
	// reset: a ledger reset was detected on this input.
	reset:         bool,
	reset_added:   Task_Token_Meter,
	// Closed: reset_excess to move onto the instance total
	// (agent_instances.token_reset_excess*) before the reading is deleted.
	excess_to_instance: Task_Token_Meter,
}

// task_token_delta computes what one input adds to buckets. u is the parsed
// input (for Promotion, the stored snapshot being promoted). existing is the
// stored reading of u's run, if any. guard_accepted is the result of the
// guarded totals UPDATE for Final and Promotion (ignored for Snapshot).
//
// Rules (plan 4.1.1):
//   Snapshot: refused when its run is counted (task_token_run_counted). Else,
//     with no reading the whole reading is the delta (a first reading of an
//     uncounted run); with a reading the delta is the increase. A new epoch or
//     a decreased counter is a ledger reset: the delta is the new reading and
//     the old reading is added to reset_excess. Snapshots without consumption
//     (legacy) add nothing.
//   Final: refused unless guard_accepted. Then delta = final - reading (the
//     whole final with no reading), or for a legacy run its legacy figure plus
//     tool calls. The reading is closed.
//   Promotion: refused unless guard_accepted. A consumption run adds nothing
//     (its reading was attributed when it arrived); a legacy run adds its
//     legacy figure once. The reading is closed.
// A missing reading for a run at or below last_run is never a first reading:
// the snapshot test refuses it, and a Final/Promotion of such a run is refused
// by the totals guard (guard_accepted false).
// The returned reading's epoch is allocated with allocator (other strings are
// borrowed from existing); clone it before keeping it past that allocator.
task_token_delta :: proc(kind: Task_Token_Input_Kind, u: Agent_Token_Usage, state: Task_Token_Counted_State, existing: Maybe(Agent_Token_Reading), guard_accepted: bool, allocator := context.temp_allocator) -> Task_Token_Delta {
	prev, has_prev := existing.?
	if has_prev && prev.run_count != u.run_count do has_prev, prev = false, {}
	switch kind {
	case .Snapshot:
		if task_token_run_counted(state, u.run_count) do return Task_Token_Delta{outcome = .Refused}
		out := Task_Token_Delta{outcome = .Applied}
		out.reading = prev
		out.reading.run_count = u.run_count
		if !u.has_consumption {
			// Legacy: no snapshot deltas; the run is attributed when counted.
			// The reading still records the run's bucket (task_token_select_bucket).
			if has_prev do out.outcome = .Unchanged
			return out
		}
		c := u.consumption
		// The epoch lives in u's fixed buffer: clone it, the reading outlives this call.
		epoch := strings.clone(agent_token_consumption_epoch(&c), allocator)
		next := task_token_meter_from_usage(u)
		if !has_prev {
			out.reading.epoch = epoch
			out.reading.meter = next
			out.delta = task_token_figures_from_meter(next, agent_token_cost_flags(c))
			return out
		}
		if task_token_ledger_reset(prev, epoch, next) {
			out.reset = true
			out.reset_added = prev.meter
			out.reading.reset_excess = task_token_meter_add(prev.reset_excess, prev.meter)
			out.reading.epoch = epoch
			out.reading.meter = next
			out.delta = task_token_figures_from_meter(next, agent_token_cost_flags(c))
			return out
		}
		diff := task_token_meter_sub(next, prev.meter)
		if diff == (Task_Token_Meter{}) && (epoch == prev.epoch || epoch == "") {
			out.outcome = .Unchanged
			return out
		}
		if epoch != "" do out.reading.epoch = epoch
		out.reading.meter = next
		out.delta = task_token_figures_from_meter(diff, agent_token_cost_flags(c))
		return out
	case .Final, .Promotion:
		if !guard_accepted do return Task_Token_Delta{outcome = .Refused}
		out := Task_Token_Delta{outcome = .Closed}
		excess := prev.reset_excess if has_prev else Task_Token_Meter{}
		if !u.has_consumption {
			// Legacy run: attributed once, now, with its tool calls. Consumption
			// deltas attributed earlier in the run (a bridge that stopped
			// reporting it) are no longer in the lifetime figure: reset excess.
			// The totals gain the legacy figure and all of the run's tool calls;
			// so does the bucket. A legacy run's reading meter is zero.
			totals := agent_token_run_totals_from(u)
			out.delta = Task_Token_Figures{legacy_tokens = max(agent_token_run_legacy_tokens(totals), 0), tool_calls = max(u.tool_calls, 0)}
			if has_prev && prev.meter != (Task_Token_Meter{}) {
				out.reset, out.reset_added = true, prev.meter
				excess = task_token_meter_add(excess, prev.meter)
			}
			out.excess_to_instance = excess
			return out
		}
		if kind == .Promotion {
			// The promoted snapshot is the stored one, already attributed when it
			// arrived; nothing is added.
			out.excess_to_instance = excess
			return out
		}
		c := u.consumption
		epoch := agent_token_consumption_epoch(&c)
		next := task_token_meter_from_usage(u)
		flags := agent_token_cost_flags(c)
		if !has_prev {
			out.delta = task_token_figures_from_meter(next, flags)
		} else if task_token_ledger_reset(prev, epoch, next) {
			out.reset, out.reset_added = true, prev.meter
			excess = task_token_meter_add(excess, prev.meter)
			out.delta = task_token_figures_from_meter(next, flags)
		} else {
			out.delta = task_token_figures_from_meter(task_token_meter_sub(next, prev.meter), flags)
		}
		out.excess_to_instance = excess
		return out
	}
	return Task_Token_Delta{outcome = .Refused}
}

// task_token_ledger_reset: the bridge lost its ledger inside the run (a new
// epoch for the same run_count, or a counter decreased). An empty epoch on
// either side is unknown, not a change.
@(private = "file")
task_token_ledger_reset :: proc(prev: Agent_Token_Reading, epoch: string, next: Task_Token_Meter) -> bool {
	if prev.epoch != "" && epoch != "" && prev.epoch != epoch do return true
	return task_token_meter_decreased(prev.meter, next)
}

// Task_Token_Claim is the claim an instance holds when the frame arrives
// (task_leases by holder; any phase). kind is the lease kind (work | review).
Task_Token_Claim :: struct {
	task_id:    string,
	attempt_no: int,
	kind:       string,
}

Task_Token_Bucket_Source :: enum {
	None,     // no bucket: the usage stays in Chain (no task)
	Claim,    // the claim held now (rule 1)
	Tail,     // the run's last bucket after a claim-ending verb (rule 2, plan 4.1.3)
	Last_Run, // a final/promotion: its own run's last bucket
}

Task_Token_Bucket_Choice :: struct {
	source:    Task_Token_Bucket_Source,
	key:       Task_Token_Bucket_Key, // set unless source == .None
	// New reading state to store with the reading.
	tail_open: bool,
	last:      Task_Token_Bucket_Key,
}

// Task_Token_Bucket_Input is what bucket selection reads; all of it is known
// before the recording transaction.
Task_Token_Bucket_Input :: struct {
	kind:            Task_Token_Input_Kind,
	instance_chain:  string, // the instance's chain: every bucket's chain_id
	claim:           Maybe(Task_Token_Claim),
	// coordinator: the instance is its chain's coordinator. Only a
	// coordinator's tail is cut at the end of its turn.
	coordinator:     bool,
	// activity_status of the same status frame ("idle" ends a coordinator's turn).
	activity_status: string,
	// The stored reading of the input's run, if any.
	reading:         Maybe(Agent_Token_Reading),
	// legacy: the Final/Promotion carries no consumption. A legacy run is
	// attributed once, at count, to its last task even after a coordinator's
	// tail was cut (it had no snapshot deltas).
	legacy:          bool,
}

TASK_TOKEN_ACTIVITY_IDLE :: "idle"

// task_token_select_bucket picks the bucket of one input (plan 4.1.2, 4.1.3).
// Snapshot:
//   1. a claim is held (any phase): that claim; the tail opens.
//   2. no claim, the run's tail is open: the run's last bucket. For a
//      coordinator a frame reporting idle closes the tail: that frame's delta is
//      still the end of the turn that ran the verb, later deltas go nowhere.
//      Workers and reviewers keep the tail until the run ends.
//   3. otherwise no bucket.
// Final / Promotion: the run's own last bucket, never the claim held now:
//   - with a reading: its last bucket while the tail is open; after a
//     coordinator's idle cut only a legacy run (attributed once, at count)
//     still goes there, a consumption remainder is a later delta and goes
//     nowhere; a run that never held a task (last empty) goes nowhere.
//   - with no reading (the hub never saw a snapshot of the run): the claim
//     held now, the run's only known claim; else no bucket.
// A claim without a task id or with an unknown kind is treated as no claim.
task_token_select_bucket :: proc(in_: Task_Token_Bucket_Input) -> Task_Token_Bucket_Choice {
	reading, has_reading := in_.reading.?
	claim, has_claim := in_.claim.?
	if has_claim && (claim.task_id == "" || !task_token_role_valid(claim.kind)) do has_claim = false
	claim_key := Task_Token_Bucket_Key{chain_id = in_.instance_chain, task_id = claim.task_id, attempt_no = claim.attempt_no, role = claim.kind}
	last := reading.last if has_reading else Task_Token_Bucket_Key{}
	switch in_.kind {
	case .Snapshot:
		if has_claim do return Task_Token_Bucket_Choice{source = .Claim, key = claim_key, tail_open = true, last = claim_key}
		if has_reading && reading.tail_open && task_token_bucket_key_set(last) {
			still_open := !(in_.coordinator && in_.activity_status == TASK_TOKEN_ACTIVITY_IDLE)
			return Task_Token_Bucket_Choice{source = .Tail, key = last, tail_open = still_open, last = last}
		}
		return Task_Token_Bucket_Choice{source = .None, last = last}
	case .Final, .Promotion:
		if has_reading {
			if task_token_bucket_key_set(last) && (reading.tail_open || in_.legacy) do return Task_Token_Bucket_Choice{source = .Last_Run, key = last, last = last}
			return Task_Token_Bucket_Choice{source = .None, last = last}
		}
		if has_claim do return Task_Token_Bucket_Choice{source = .Last_Run, key = claim_key, last = claim_key}
		return Task_Token_Bucket_Choice{source = .None}
	}
	return Task_Token_Bucket_Choice{source = .None}
}

// ---------------------------------------------------------------------------
// Aggregation (read side)

// Task_Token_Holder is one instance's usage on one (attempt, role).
Task_Token_Holder :: struct {
	agent_instance_id: string,
	agent_id:          string,
	figures:           Task_Token_Figures,
	first_at:          string,
	last_at:           string,
}

// Task_Token_Reviewer is one reviewing agent (durable agent_id) with the
// instances that reviewed for it underneath.
Task_Token_Reviewer :: struct {
	agent_id: string,
	figures:  Task_Token_Figures,
	holders:  [dynamic]Task_Token_Holder,
}

// Task_Token_Round is one reviewer's usage on one attempt (a review round).
Task_Token_Round :: struct {
	attempt_no: int,
	figures:    Task_Token_Figures,
}

Task_Token_Reviewer_Total :: struct {
	agent_id: string,
	figures:  Task_Token_Figures,
	rounds:   [dynamic]Task_Token_Round, // by attempt_no ascending
}

Task_Token_Attempt :: struct {
	attempt_no:     int,
	work:           Task_Token_Figures,
	work_holders:   [dynamic]Task_Token_Holder,
	review:         Task_Token_Figures,
	review_by:      [dynamic]Task_Token_Reviewer,
}

// Task_Token_Usage is one task's usage: work and review are separate totals
// at task, attempt and reviewer level; total = work + review (derived).
Task_Token_Usage :: struct {
	task_id:   string,
	has_data:  bool,
	total:     Task_Token_Figures,
	work:      Task_Token_Figures,
	review:    Task_Token_Figures,
	reviewers: [dynamic]Task_Token_Reviewer_Total, // by review total desc, then agent_id
	attempts:  [dynamic]Task_Token_Attempt,       // by attempt_no ascending
}

// task_token_usage_aggregate folds the buckets of one task. Buckets of other
// tasks are ignored. Allocated with allocator; strings borrowed from buckets.
task_token_usage_aggregate :: proc(task_id: string, buckets: []Task_Token_Bucket, allocator := context.allocator) -> Task_Token_Usage {
	out := Task_Token_Usage{task_id = task_id, reviewers = make([dynamic]Task_Token_Reviewer_Total, allocator), attempts = make([dynamic]Task_Token_Attempt, allocator)}
	for b in buckets {
		if b.task_id != task_id || !task_token_role_valid(b.role) do continue
		out.has_data = true
		task_token_figures_add(&out.total, b.figures)
		attempt := task_token_attempt_slot(&out.attempts, b.attempt_no, allocator)
		holder := Task_Token_Holder{agent_instance_id = b.agent_instance_id, agent_id = b.agent_id, figures = b.figures, first_at = b.first_at, last_at = b.last_at}
		if b.role == TASK_TOKEN_ROLE_WORK {
			task_token_figures_add(&out.work, b.figures)
			task_token_figures_add(&attempt.work, b.figures)
			append(&attempt.work_holders, holder)
			continue
		}
		task_token_figures_add(&out.review, b.figures)
		task_token_figures_add(&attempt.review, b.figures)
		rv := task_token_reviewer_slot(&attempt.review_by, b.agent_id, allocator)
		task_token_figures_add(&rv.figures, b.figures)
		append(&rv.holders, holder)
		total := task_token_reviewer_total_slot(&out.reviewers, b.agent_id, allocator)
		task_token_figures_add(&total.figures, b.figures)
		round := task_token_round_slot(&total.rounds, b.attempt_no)
		task_token_figures_add(&round.figures, b.figures)
	}
	slice.sort_by(out.attempts[:], proc(a, b: Task_Token_Attempt) -> bool { return a.attempt_no < b.attempt_no })
	for &a in out.attempts {
		slice.sort_by(a.work_holders[:], task_token_holder_less)
		slice.sort_by(a.review_by[:], proc(a, b: Task_Token_Reviewer) -> bool { return task_token_figures_less(a.agent_id, a.figures, b.agent_id, b.figures) })
		for &r in a.review_by do slice.sort_by(r.holders[:], task_token_holder_less)
	}
	slice.sort_by(out.reviewers[:], proc(a, b: Task_Token_Reviewer_Total) -> bool { return task_token_figures_less(a.agent_id, a.figures, b.agent_id, b.figures) })
	for &r in out.reviewers do slice.sort_by(r.rounds[:], proc(a, b: Task_Token_Round) -> bool { return a.attempt_no < b.attempt_no })
	return out
}

@(private = "file")
task_token_figures_less :: proc(a_id: string, a: Task_Token_Figures, b_id: string, b: Task_Token_Figures) -> bool {
	ta, tb := task_token_figures_total(a), task_token_figures_total(b)
	if ta != tb do return ta > tb
	return strings.compare(a_id, b_id) < 0
}

@(private = "file")
task_token_holder_less :: proc(a, b: Task_Token_Holder) -> bool {
	if a.first_at != b.first_at do return strings.compare(a.first_at, b.first_at) < 0
	return strings.compare(a.agent_instance_id, b.agent_instance_id) < 0
}

@(private = "file")
task_token_attempt_slot :: proc(list: ^[dynamic]Task_Token_Attempt, attempt_no: int, allocator := context.allocator) -> ^Task_Token_Attempt {
	for &a in list do if a.attempt_no == attempt_no do return &a
	append(list, Task_Token_Attempt{attempt_no = attempt_no, work_holders = make([dynamic]Task_Token_Holder, allocator), review_by = make([dynamic]Task_Token_Reviewer, allocator)})
	return &list[len(list) - 1]
}

@(private = "file")
task_token_reviewer_slot :: proc(list: ^[dynamic]Task_Token_Reviewer, agent_id: string, allocator := context.allocator) -> ^Task_Token_Reviewer {
	for &r in list do if r.agent_id == agent_id do return &r
	append(list, Task_Token_Reviewer{agent_id = agent_id, holders = make([dynamic]Task_Token_Holder, allocator)})
	return &list[len(list) - 1]
}

@(private = "file")
task_token_reviewer_total_slot :: proc(list: ^[dynamic]Task_Token_Reviewer_Total, agent_id: string, allocator := context.allocator) -> ^Task_Token_Reviewer_Total {
	for &r in list do if r.agent_id == agent_id do return &r
	append(list, Task_Token_Reviewer_Total{agent_id = agent_id, rounds = make([dynamic]Task_Token_Round, allocator)})
	return &list[len(list) - 1]
}

@(private = "file")
task_token_round_slot :: proc(list: ^[dynamic]Task_Token_Round, attempt_no: int) -> ^Task_Token_Round {
	for &r in list do if r.attempt_no == attempt_no do return &r
	append(list, Task_Token_Round{attempt_no = attempt_no})
	return &list[len(list) - 1]
}

// Chain_Task_Token_Row is one task in a chain's By task view.
Chain_Task_Token_Row :: struct {
	task_id:  string,
	total:    Task_Token_Figures,
	work:     Task_Token_Figures,
	review:   Task_Token_Figures,
	attempts: int, // distinct attempts with usage
}

// Chain_Task_Token_Reconciliation explains a By task sum that differs from the
// chain total; present only when reset_excess > 0 or unexplained != 0.
// Scalars are total tokens (task_token_figures_total).
Chain_Task_Token_Reconciliation :: struct {
	chain_total:      i64,
	attributed_total: i64,
	reset_excess:     i64,
	// Sum of the negative Chain (no task) totals of instances: by the guards it
	// is always 0, so anything else is a bug, reported rather than clamped.
	unexplained:      i64,
}

Chain_Task_Token_Usage :: struct {
	tasks:              [dynamic]Chain_Task_Token_Row, // by total desc, then task_id
	work:               Task_Token_Figures,
	review:             Task_Token_Figures,
	// no_task is Chain (no task): sum over instances of
	// lifetime - buckets + reset_excess, never clamped.
	no_task:            Task_Token_Figures,
	chain_total:        Task_Token_Figures,
	has_reconciliation: bool,
	reconciliation:     Chain_Task_Token_Reconciliation,
}

// task_chain_token_by_task builds a chain's By task view. instances are the
// chain's instances (agent_list_instances_by_chain); buckets are the rows whose
// chain_id is the chain (the instance's chain); reset_excess maps
// agent_instance_id -> that instance's reset excess (instance total plus open
// readings; nil = none). For every instance:
//   no_task_i = lifetime_i - sum(buckets_i) + reset_excess_i
// so task rows + no_task = chain total + reset_excess. Buckets of an instance
// that is not listed have no lifetime here and show up as unexplained.
task_chain_token_by_task :: proc(instances: []Agent_Instance, buckets: []Task_Token_Bucket, reset_excess: map[string]Task_Token_Meter, allocator := context.allocator) -> Chain_Task_Token_Usage {
	out := Chain_Task_Token_Usage{tasks = make([dynamic]Chain_Task_Token_Row, allocator)}
	per_instance := make(map[string]Task_Token_Figures, 8, context.temp_allocator)
	task_index := make(map[string]int, 8, context.temp_allocator)
	// Attempt numbers seen per task row (index-aligned with out.tasks).
	row_attempts := make([dynamic][dynamic]int, 0, 8, context.temp_allocator)
	for b in buckets {
		if b.task_id == "" || !task_token_role_valid(b.role) do continue
		slot, seen := task_index[b.task_id]
		if !seen {
			slot = len(out.tasks)
			task_index[b.task_id] = slot
			append(&out.tasks, Chain_Task_Token_Row{task_id = b.task_id})
			append(&row_attempts, make([dynamic]int, 0, 2, context.temp_allocator))
		}
		row := &out.tasks[slot]
		task_token_figures_add(&row.total, b.figures)
		if b.role == TASK_TOKEN_ROLE_WORK {
			task_token_figures_add(&row.work, b.figures)
			task_token_figures_add(&out.work, b.figures)
		} else {
			task_token_figures_add(&row.review, b.figures)
			task_token_figures_add(&out.review, b.figures)
		}
		if !slice.contains(row_attempts[slot][:], b.attempt_no) {
			append(&row_attempts[slot], b.attempt_no)
			row.attempts += 1
		}
		f := per_instance[b.agent_instance_id]
		task_token_figures_add(&f, b.figures)
		per_instance[b.agent_instance_id] = f
	}
	listed := make(map[string]bool, len(instances), context.temp_allocator)
	excess_total: i64
	unexplained: i64
	for inst in instances {
		if inst.kind != "" && inst.kind != "agent" do continue
		listed[inst.agent_instance_id] = true
		life := task_token_figures_from_chain(chain_token_instance_from(inst).lifetime)
		task_token_figures_add(&out.chain_total, life)
		no_task := life
		task_token_figures_sub(&no_task, per_instance[inst.agent_instance_id])
		if reset_excess != nil {
			if ex, ok := reset_excess[inst.agent_instance_id]; ok {
				task_token_figures_add(&no_task, task_token_figures_from_meter(ex))
				excess_total += task_token_meter_total(ex)
			}
		}
		if t := task_token_figures_total(no_task); t < 0 do unexplained += t
		task_token_figures_add(&out.no_task, no_task)
	}
	// Buckets of instances that are not listed: attributed with no lifetime.
	for id, f in per_instance {
		if listed[id] do continue
		neg := Task_Token_Figures{}
		task_token_figures_sub(&neg, f)
		task_token_figures_add(&out.no_task, neg)
		unexplained -= task_token_figures_total(f)
	}
	slice.sort_by(out.tasks[:], proc(a, b: Chain_Task_Token_Row) -> bool { return task_token_figures_less(a.task_id, a.total, b.task_id, b.total) })
	attributed := task_token_figures_total(out.work) + task_token_figures_total(out.review)
	if excess_total != 0 || unexplained != 0 {
		out.has_reconciliation = true
		out.reconciliation = Chain_Task_Token_Reconciliation{chain_total = task_token_figures_total(out.chain_total), attributed_total = attributed, reset_excess = excess_total, unexplained = unexplained}
	}
	return out
}
