package domain

import "core:testing"

@(private = "file")
ttu_usage :: proc(run: int, epoch: string, input, cache_read, cache_write, output: i64, tool_calls: i64 = 0, cost: i64 = 0) -> Agent_Token_Usage {
	u := Agent_Token_Usage{run_count = run, tool_calls = tool_calls, has_consumption = true}
	u.consumption = Agent_Token_Consumption{input = input, cache_read = cache_read, cache_write = cache_write, output = output, cost_usd_micros = cost, cost_source = "estimate", priced_all = true}
	u.consumption.epoch_len = copy(u.consumption.epoch_buf[:], epoch)
	return u
}

@(private = "file")
ttu_reading :: proc(run: int, epoch: string, m: Task_Token_Meter) -> Agent_Token_Reading {
	return Agent_Token_Reading{agent_instance_id = "inst_w", run_count = run, epoch = epoch, meter = m}
}

// A snapshot of an uncounted run with no stored reading is a first reading: the
// whole cumulative figure is the delta. Later snapshots add only the increase;
// a replayed snapshot adds nothing.
@(test)
test_task_token_delta_first_reading_increase_and_replay :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{has_totals = true, last_run = 2}
	first := task_token_delta(.Snapshot, ttu_usage(3, "e1", 100, 50, 10, 20, 2, 900), state, nil, false)
	testing.expect_value(t, first.outcome, Task_Token_Delta_Outcome.Applied)
	testing.expect_value(t, first.delta, Task_Token_Figures{consumed_input = 100, consumed_cache_read = 50, consumed_cache_write = 10, consumed_output = 20, cost_usd_micros = 900, cost_flags = AGENT_TOKEN_COST_ESTIMATE, tool_calls = 2})
	testing.expect_value(t, first.reading.run_count, 3)
	testing.expect_value(t, first.reading.epoch, "e1")
	testing.expect(t, !first.reset)

	// Never counted before (no totals): also a first reading; run_count 0 too.
	fresh := task_token_delta(.Snapshot, ttu_usage(1, "", 5, 0, 0, 1), Task_Token_Counted_State{}, nil, false)
	testing.expect_value(t, task_token_figures_total(fresh.delta), 6)
	unknown := task_token_delta(.Snapshot, ttu_usage(0, "", 5, 0, 0, 1), state, nil, false)
	testing.expect_value(t, unknown.outcome, Task_Token_Delta_Outcome.Applied)

	prev := first.reading
	more := task_token_delta(.Snapshot, ttu_usage(3, "e1", 130, 250, 10, 25, 3, 1000), state, prev, false)
	testing.expect_value(t, more.outcome, Task_Token_Delta_Outcome.Applied)
	testing.expect_value(t, more.delta, Task_Token_Figures{consumed_input = 30, consumed_cache_read = 200, consumed_output = 5, cost_usd_micros = 100, cost_flags = AGENT_TOKEN_COST_ESTIMATE, tool_calls = 1})
	testing.expect_value(t, more.reading.meter.cache_read, 250)

	replay := task_token_delta(.Snapshot, ttu_usage(3, "e1", 130, 250, 10, 25, 3, 1000), state, more.reading, false)
	testing.expect_value(t, replay.outcome, Task_Token_Delta_Outcome.Unchanged)
	testing.expect(t, task_token_figures_is_zero(replay.delta))
	testing.expect_value(t, replay.reading.meter, more.reading.meter)

	// A reading of another run is not this run's reading.
	other := task_token_delta(.Snapshot, ttu_usage(4, "e2", 7, 0, 0, 0), state, more.reading, false)
	testing.expect_value(t, task_token_figures_total(other.delta), 7)
}

// A snapshot of a counted run (run_count <= token_totals_last_run) is refused,
// with or without a reading: this is the zeroed snapshot a bridge sends after a
// final, and a pruned reading row can never turn it into a whole-run delta.
@(test)
test_task_token_delta_snapshot_of_counted_run_refused :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{has_totals = true, last_run = 3}
	for run in 1 ..= 3 {
		no_reading := task_token_delta(.Snapshot, ttu_usage(run, "e1", 1000, 0, 0, 10), state, nil, false)
		testing.expect_value(t, no_reading.outcome, Task_Token_Delta_Outcome.Refused)
		testing.expect(t, task_token_figures_is_zero(no_reading.delta))
		with_reading := task_token_delta(.Snapshot, ttu_usage(run, "e1", 1000, 0, 0, 10), state, ttu_reading(run, "e1", {input_uncached = 10}), false)
		testing.expect_value(t, with_reading.outcome, Task_Token_Delta_Outcome.Refused)
	}
	// Parity with chain_token_instance_from's snapshot_counted.
	testing.expect(t, task_token_run_counted(state, 3))
	testing.expect(t, !task_token_run_counted(state, 4))
	testing.expect(t, !task_token_run_counted(state, 0))
	testing.expect(t, !task_token_run_counted(Task_Token_Counted_State{}, 1))
	row := chain_token_instance_from(Agent_Instance{agent_instance_id = "i", kind = "agent", has_token_totals = true, token_totals_last_run = 3,
		token_usage_json = `{"tool_calls":0,"est_tokens_total":0,"run_count":3,"compactions":0,"updated_at_ms":1}`})
	testing.expect_value(t, row.snapshot_counted, task_token_run_counted(state, 3))
}

// A final the totals guard accepts adds final - reading (the whole final with no
// reading) and closes the reading; a final the guard refuses adds nothing.
@(test)
test_task_token_delta_final_and_totals_guard :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{has_totals = true, last_run = 1}
	final := ttu_usage(2, "e1", 500, 300, 20, 80, 9, 4000)
	prev := ttu_reading(2, "e1", {input_uncached = 400, cache_read = 300, cache_write = 20, consumed_output = 60, cost_usd_micros = 3000, tool_calls = 7})
	prev.reset_excess = Task_Token_Meter{input_uncached = 11}

	with_reading := task_token_delta(.Final, final, state, prev, true)
	testing.expect_value(t, with_reading.outcome, Task_Token_Delta_Outcome.Closed)
	testing.expect_value(t, with_reading.delta, Task_Token_Figures{consumed_input = 100, consumed_output = 20, cost_usd_micros = 1000, cost_flags = AGENT_TOKEN_COST_ESTIMATE, tool_calls = 2})
	testing.expect_value(t, with_reading.excess_to_instance, Task_Token_Meter{input_uncached = 11})

	without := task_token_delta(.Final, final, state, nil, true)
	testing.expect_value(t, without.outcome, Task_Token_Delta_Outcome.Closed)
	testing.expect_value(t, task_token_figures_total(without.delta), 900)
	testing.expect_value(t, without.delta.tool_calls, 9)

	refused := task_token_delta(.Final, final, state, prev, false)
	testing.expect_value(t, refused.outcome, Task_Token_Delta_Outcome.Refused)
	testing.expect(t, task_token_figures_is_zero(refused.delta))
	testing.expect_value(t, refused.excess_to_instance, Task_Token_Meter{})

	// Guard prediction mirrors the totals UPDATE's WHERE clause.
	testing.expect(t, task_token_totals_guard_accepts(state, 2, 2))
	testing.expect(t, !task_token_totals_guard_accepts(state, 2, 1), "already counted")
	testing.expect(t, !task_token_totals_guard_accepts(state, 2, 3), "beyond the instance's run_count")
	testing.expect(t, !task_token_totals_guard_accepts(state, 2, 0))
	testing.expect(t, task_token_totals_guard_accepts(Task_Token_Counted_State{}, 1, 1))
}

// A late or replayed final for a run at or below token_totals_last_run, after
// its reading row was deleted, is refused by the guard: never a first reading.
@(test)
test_task_token_delta_missing_reading_of_counted_run_is_not_first :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{has_totals = true, last_run = 4}
	final := ttu_usage(3, "e1", 999, 0, 0, 1)
	accepted := task_token_totals_guard_accepts(state, 5, 3)
	testing.expect(t, !accepted)
	d := task_token_delta(.Final, final, state, nil, accepted)
	testing.expect_value(t, d.outcome, Task_Token_Delta_Outcome.Refused)
	testing.expect(t, task_token_figures_is_zero(d.delta))
	p := task_token_delta(.Promotion, final, state, nil, accepted)
	testing.expect_value(t, p.outcome, Task_Token_Delta_Outcome.Refused)
	s := task_token_delta(.Snapshot, final, state, nil, false)
	testing.expect_value(t, s.outcome, Task_Token_Delta_Outcome.Refused)
}

// A ledger reset (new epoch for the same run, or a counter going down) makes the
// new snapshot the reading and its delta, and records the old reading as
// reset_excess, which the final carries onto the instance total.
@(test)
test_task_token_delta_ledger_reset_records_excess :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{}
	prev := ttu_reading(1, "e1", {input_uncached = 100, cache_read = 40, consumed_output = 10, cost_usd_micros = 500, tool_calls = 3})

	epoch_change := task_token_delta(.Snapshot, ttu_usage(1, "e2", 200, 50, 0, 20, 4, 900), state, prev, false)
	testing.expect_value(t, epoch_change.outcome, Task_Token_Delta_Outcome.Applied)
	testing.expect(t, epoch_change.reset)
	testing.expect_value(t, epoch_change.reset_added, prev.meter)
	testing.expect_value(t, epoch_change.reading.reset_excess, prev.meter)
	testing.expect_value(t, epoch_change.reading.epoch, "e2")
	testing.expect_value(t, task_token_figures_total(epoch_change.delta), 270)

	decrease := task_token_delta(.Snapshot, ttu_usage(1, "e1", 30, 40, 0, 10, 3, 500), state, prev, false)
	testing.expect(t, decrease.reset)
	testing.expect_value(t, decrease.reading.meter.input_uncached, 30)
	testing.expect_value(t, task_token_figures_total(decrease.delta), 80)

	// A second reset accumulates; the final hands the sum to the instance.
	again := task_token_delta(.Snapshot, ttu_usage(1, "e3", 5, 0, 0, 0), state, epoch_change.reading, false)
	testing.expect_value(t, again.reading.reset_excess.input_uncached, 300)
	final := task_token_delta(.Final, ttu_usage(1, "e3", 8, 0, 0, 0), state, again.reading, true)
	testing.expect_value(t, final.outcome, Task_Token_Delta_Outcome.Closed)
	testing.expect_value(t, final.delta.consumed_input, 3)
	testing.expect_value(t, final.excess_to_instance, again.reading.reset_excess)
	// A final from another epoch than the reading is a reset too.
	cross := task_token_delta(.Final, ttu_usage(1, "e9", 8, 0, 0, 0), state, again.reading, true)
	testing.expect(t, cross.reset)
	testing.expect_value(t, cross.delta.consumed_input, 8)
	testing.expect_value(t, cross.excess_to_instance.input_uncached, 305)
	// An unknown epoch is not a change.
	unknown := task_token_delta(.Snapshot, ttu_usage(1, "", 110, 40, 0, 10, 3, 500), state, prev, false)
	testing.expect(t, !unknown.reset)
	testing.expect_value(t, unknown.delta.consumed_input, 10)
	testing.expect_value(t, unknown.reading.epoch, "e1")
}

// Legacy runs (no consumption): snapshots add nothing; the run is attributed
// once, when its run is counted, by a final or by promotion. A consumption run's
// promotion adds nothing (its reading was attributed when it arrived).
@(test)
test_task_token_delta_legacy_and_promotion :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{}
	legacy := Agent_Token_Usage{run_count = 1, tool_calls = 4, has_context = true, context_tokens = 1000, has_output_total = true, output_tokens_total = 50}
	snap := task_token_delta(.Snapshot, legacy, state, nil, false)
	testing.expect_value(t, snap.outcome, Task_Token_Delta_Outcome.Applied)
	testing.expect(t, task_token_figures_is_zero(snap.delta))
	again := task_token_delta(.Snapshot, legacy, state, snap.reading, false)
	testing.expect_value(t, again.outcome, Task_Token_Delta_Outcome.Unchanged)

	final := task_token_delta(.Final, legacy, state, snap.reading, true)
	testing.expect_value(t, final.outcome, Task_Token_Delta_Outcome.Closed)
	testing.expect_value(t, final.delta, Task_Token_Figures{legacy_tokens = 1050, tool_calls = 4})
	testing.expect(t, task_token_figures_partial(final.delta))
	testing.expect(t, !final.reset)

	promoted := task_token_delta(.Promotion, legacy, state, snap.reading, true)
	testing.expect_value(t, promoted.delta, Task_Token_Figures{legacy_tokens = 1050, tool_calls = 4})
	refused := task_token_delta(.Promotion, legacy, state, snap.reading, false)
	testing.expect_value(t, refused.outcome, Task_Token_Delta_Outcome.Refused)

	// Consumption run: promotion closes the reading and adds nothing.
	prev := ttu_reading(2, "e1", {input_uncached = 10})
	prev.reset_excess = Task_Token_Meter{cache_read = 2}
	cons := task_token_delta(.Promotion, ttu_usage(2, "e1", 10, 0, 0, 0), state, prev, true)
	testing.expect_value(t, cons.outcome, Task_Token_Delta_Outcome.Closed)
	testing.expect(t, task_token_figures_is_zero(cons.delta))
	testing.expect_value(t, cons.excess_to_instance, prev.reset_excess)

	// A run whose final lost its consumption: earlier deltas become reset excess.
	lost := task_token_delta(.Final, legacy, state, ttu_reading(1, "e1", {input_uncached = 70, tool_calls = 2}), true)
	testing.expect(t, lost.reset)
	testing.expect_value(t, lost.excess_to_instance, Task_Token_Meter{input_uncached = 70, tool_calls = 2})
	testing.expect_value(t, lost.delta, Task_Token_Figures{legacy_tokens = 1050, tool_calls = 4})
}

@(private = "file")
ttu_snapshot_input :: proc(claim: Maybe(Task_Token_Claim), reading: Maybe(Agent_Token_Reading), coordinator := false, activity := "busy") -> Task_Token_Bucket_Input {
	return Task_Token_Bucket_Input{kind = .Snapshot, instance_chain = "chain_a", claim = claim, coordinator = coordinator, activity_status = activity, reading = reading}
}

@(private = "file")
ttu_with_choice :: proc(r: Agent_Token_Reading, c: Task_Token_Bucket_Choice) -> Agent_Token_Reading {
	out := r
	out.tail_open, out.last = c.tail_open, c.last
	return out
}

// Worker: the claim's bucket while held; after a claim-ending verb (handoff)
// the run's deltas stay on that bucket (tail), also across idle frames, until a
// new claim takes over. A run that never held a claim writes no bucket.
@(test)
test_task_token_select_bucket_worker_tail :: proc(t: ^testing.T) {
	r := ttu_reading(1, "e1", {})
	held := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_1", attempt_no = 2, kind = "work"}, r))
	testing.expect_value(t, held.source, Task_Token_Bucket_Source.Claim)
	testing.expect_value(t, held.key, Task_Token_Bucket_Key{chain_id = "chain_a", task_id = "task_1", attempt_no = 2, role = "work"})
	testing.expect(t, held.tail_open)
	r = ttu_with_choice(r, held)

	tail := task_token_select_bucket(ttu_snapshot_input(nil, r))
	testing.expect_value(t, tail.source, Task_Token_Bucket_Source.Tail)
	testing.expect_value(t, tail.key, held.key)
	idle := task_token_select_bucket(ttu_snapshot_input(nil, r, false, "idle"))
	testing.expect_value(t, idle.source, Task_Token_Bucket_Source.Tail)
	testing.expect(t, idle.tail_open, "a worker's tail is not cut at idle")

	next := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_2", attempt_no = 1, kind = "work"}, ttu_with_choice(r, idle)))
	testing.expect_value(t, next.source, Task_Token_Bucket_Source.Claim)
	testing.expect_value(t, next.key.task_id, "task_2")

	never := task_token_select_bucket(ttu_snapshot_input(nil, ttu_reading(1, "e1", {})))
	testing.expect_value(t, never.source, Task_Token_Bucket_Source.None)
	none := task_token_select_bucket(ttu_snapshot_input(nil, nil))
	testing.expect_value(t, none.source, Task_Token_Bucket_Source.None)
	testing.expect(t, !none.tail_open)

	// A malformed claim is no claim.
	bad := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_1", attempt_no = 1, kind = "other"}, nil))
	testing.expect_value(t, bad.source, Task_Token_Bucket_Source.None)
}

// Reviewer: review claim -> review bucket of the attempt under review; after
// review post (claim deleted) the tail stays on that review bucket, idle or not.
@(test)
test_task_token_select_bucket_reviewer_tail :: proc(t: ^testing.T) {
	r := ttu_reading(5, "e1", {})
	held := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_1", attempt_no = 3, kind = "review"}, r))
	testing.expect_value(t, held.key.role, "review")
	testing.expect_value(t, held.key.attempt_no, 3)
	r = ttu_with_choice(r, held)
	for activity in ([]string{"busy", "idle", "idle"}) {
		c := task_token_select_bucket(ttu_snapshot_input(nil, r, false, activity))
		testing.expect_value(t, c.source, Task_Token_Bucket_Source.Tail)
		testing.expect_value(t, c.key, held.key)
		r = ttu_with_choice(r, c)
	}
}

// Coordinator: after its submit deletes the claim the tail continues while busy;
// the frame reporting idle is still the tail (end of that turn) and closes it;
// later deltas go to no bucket.
@(test)
test_task_token_select_bucket_coordinator_cut_at_idle :: proc(t: ^testing.T) {
	r := ttu_reading(1, "e1", {})
	held := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_c", attempt_no = 1, kind = "work"}, r, true))
	r = ttu_with_choice(r, held)
	busy := task_token_select_bucket(ttu_snapshot_input(nil, r, true, "busy"))
	testing.expect_value(t, busy.source, Task_Token_Bucket_Source.Tail)
	testing.expect(t, busy.tail_open)
	r = ttu_with_choice(r, busy)
	idle := task_token_select_bucket(ttu_snapshot_input(nil, r, true, "idle"))
	testing.expect_value(t, idle.source, Task_Token_Bucket_Source.Tail)
	testing.expect_value(t, idle.key.task_id, "task_c")
	testing.expect(t, !idle.tail_open)
	r = ttu_with_choice(r, idle)
	after := task_token_select_bucket(ttu_snapshot_input(nil, r, true, "busy"))
	testing.expect_value(t, after.source, Task_Token_Bucket_Source.None)
	testing.expect_value(t, after.last.task_id, "task_c") // last bucket kept for a late final
	// A coordinator holding a claim is not cut by idle.
	still := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_c", attempt_no = 1, kind = "work"}, r, true, "idle"))
	testing.expect_value(t, still.source, Task_Token_Bucket_Source.Claim)
}

// Finals go to their own run's last bucket, not the claim held now; with no
// reading, to the claim held now; else nowhere.
@(test)
test_task_token_select_bucket_final_uses_run_last_bucket :: proc(t: ^testing.T) {
	r := ttu_reading(2, "e1", {})
	r.last = Task_Token_Bucket_Key{chain_id = "chain_a", task_id = "task_old", attempt_no = 1, role = "work"}
	r.tail_open = true
	in_ := Task_Token_Bucket_Input{kind = .Final, instance_chain = "chain_a", claim = Task_Token_Claim{task_id = "task_new", attempt_no = 1, kind = "work"}, reading = r}
	c := task_token_select_bucket(in_)
	testing.expect_value(t, c.source, Task_Token_Bucket_Source.Last_Run)
	testing.expect_value(t, c.key.task_id, "task_old")
	in_.kind = .Promotion
	testing.expect_value(t, task_token_select_bucket(in_).key.task_id, "task_old")
	in_.kind = .Final
	in_.reading = nil
	testing.expect_value(t, task_token_select_bucket(in_).key.task_id, "task_new")
	in_.claim = nil
	testing.expect_value(t, task_token_select_bucket(in_).source, Task_Token_Bucket_Source.None)
}

// A run that was seen (reading present) but never held a task goes to no bucket
// at its final or promotion, even when the instance holds a claim now: the
// final belongs to its own run, not to the current claim. Legacy runs too.
@(test)
test_task_token_select_bucket_final_of_run_without_task_is_none :: proc(t: ^testing.T) {
	r := ttu_reading(4, "e1", {input_uncached = 10})
	claim := Task_Token_Claim{task_id = "task_new", attempt_no = 1, kind = "work"}
	for kind in ([]Task_Token_Input_Kind{.Final, .Promotion}) {
		for legacy in ([]bool{false, true}) {
			c := task_token_select_bucket(Task_Token_Bucket_Input{kind = kind, instance_chain = "chain_a", claim = claim, reading = r, legacy = legacy})
			testing.expectf(t, c.source == .None, "kind=%v legacy=%v: got %v", kind, legacy, c.source)
			testing.expect(t, !task_token_bucket_key_set(c.key))
		}
	}
}

// Coordinator after its idle cut (tail closed, last kept): a consumption
// final's remainder is a later delta and goes nowhere; a legacy run is still
// attributed once, at count, to its last task (it had no snapshot deltas).
@(test)
test_task_token_select_bucket_coordinator_final_after_cut :: proc(t: ^testing.T) {
	r := ttu_reading(1, "e1", {})
	held := task_token_select_bucket(ttu_snapshot_input(Task_Token_Claim{task_id = "task_c", attempt_no = 1, kind = "work"}, r, true))
	r = ttu_with_choice(r, held)
	cut := task_token_select_bucket(ttu_snapshot_input(nil, r, true, "idle"))
	r = ttu_with_choice(r, cut)
	testing.expect(t, !r.tail_open)
	for kind in ([]Task_Token_Input_Kind{.Final, .Promotion}) {
		in_ := Task_Token_Bucket_Input{kind = kind, instance_chain = "chain_a", coordinator = true, activity_status = "idle", reading = r}
		testing.expect_value(t, task_token_select_bucket(in_).source, Task_Token_Bucket_Source.None)
		in_.legacy = true
		legacy := task_token_select_bucket(in_)
		testing.expect_value(t, legacy.source, Task_Token_Bucket_Source.Last_Run)
		testing.expect_value(t, legacy.key.task_id, "task_c")
	}
	// Before the cut (tail open) the remainder stays on the task.
	open := ttu_with_choice(r, held)
	c := task_token_select_bucket(Task_Token_Bucket_Input{kind = .Final, instance_chain = "chain_a", coordinator = true, reading = open})
	testing.expect_value(t, c.key.task_id, "task_c")
}

@(private = "file")
ttu_bucket :: proc(task, role, inst, agent: string, attempt: int, input, cache_read: i64, at: string = "2026-12-01T00:00:00Z") -> Task_Token_Bucket {
	return Task_Token_Bucket{chain_id = "chain_a", task_id = task, attempt_no = attempt, role = role, agent_instance_id = inst, agent_id = agent,
		figures = Task_Token_Figures{consumed_input = input, consumed_cache_read = cache_read}, first_at = at, last_at = at}
}

// One task: work and review totals are separate at task, attempt and reviewer
// level; per-reviewer rounds; other tasks' buckets are ignored.
@(test)
test_task_token_usage_aggregate_work_review_attempts_reviewers :: proc(t: ^testing.T) {
	buckets := []Task_Token_Bucket{
		ttu_bucket("task_1", "work", "inst_w1", "agt_w", 1, 100, 300),
		ttu_bucket("task_1", "review", "inst_r1", "agt_ra", 1, 10, 30),
		ttu_bucket("task_1", "review", "inst_r2", "agt_rb", 1, 20, 0),
		ttu_bucket("task_1", "work", "inst_w2", "agt_w", 2, 50, 50),
		ttu_bucket("task_1", "review", "inst_r3", "agt_ra", 2, 5, 5),
		ttu_bucket("task_2", "work", "inst_w1", "agt_w", 1, 9999, 0),
		ttu_bucket("task_1", "bogus", "inst_x", "agt_x", 1, 7777, 0),
	}
	u := task_token_usage_aggregate("task_1", buckets, context.temp_allocator)
	testing.expect(t, u.has_data)
	testing.expect_value(t, task_token_figures_total(u.work), 500)
	testing.expect_value(t, task_token_figures_total(u.review), 70)
	testing.expect_value(t, task_token_figures_total(u.total), 570)
	testing.expect_value(t, len(u.attempts), 2)
	a1, a2 := u.attempts[0], u.attempts[1]
	testing.expect_value(t, a1.attempt_no, 1)
	testing.expect_value(t, task_token_figures_total(a1.work), 400)
	testing.expect_value(t, task_token_figures_total(a1.review), 60)
	testing.expect_value(t, len(a1.review_by), 2)
	testing.expect_value(t, a1.review_by[0].agent_id, "agt_ra") // 40 > 20
	testing.expect_value(t, a1.review_by[0].holders[0].agent_instance_id, "inst_r1")
	testing.expect_value(t, a2.attempt_no, 2)
	testing.expect_value(t, task_token_figures_total(a2.work), 100)
	testing.expect_value(t, a2.work_holders[0].agent_instance_id, "inst_w2")
	testing.expect_value(t, len(u.reviewers), 2)
	testing.expect_value(t, u.reviewers[0].agent_id, "agt_ra")
	testing.expect_value(t, task_token_figures_total(u.reviewers[0].figures), 50)
	testing.expect_value(t, len(u.reviewers[0].rounds), 2)
	testing.expect_value(t, u.reviewers[0].rounds[1].attempt_no, 2)
	testing.expect_value(t, task_token_figures_total(u.reviewers[0].rounds[1].figures), 10)
	testing.expect_value(t, task_token_figures_total(u.reviewers[1].figures), 20)
	testing.expect_value(t, task_token_figures_cache_share(u.total), f64(385) / f64(570))

	empty := task_token_usage_aggregate("task_none", buckets, context.temp_allocator)
	testing.expect(t, !empty.has_data)
	testing.expect_value(t, empty.work, Task_Token_Figures{})
	testing.expect_value(t, empty.review, Task_Token_Figures{})
	testing.expect_value(t, task_token_figures_cache_share(empty.total), 0)
}

@(private = "file")
ttu_instance :: proc(id, agent: string, input, cache_read: i64, cost: i64 = 0) -> Agent_Instance {
	return Agent_Instance{agent_instance_id = id, agent_id = agent, kind = "agent", runtime_status = "stopped",
		has_token_totals = true, token_runs_counted = 1, token_consumption_runs = 1, token_totals_last_run = 1,
		token_total_input_uncached = input, token_total_cache_read = cache_read, token_total_cost_usd_micros = cost}
}

// Chain By task: task rows split work/review; Chain (no task) is lifetime minus
// buckets per instance (coordinator overhead, pre-upgrade usage, an instance
// that never held a task) and task rows + no_task = chain total.
@(test)
test_task_chain_token_by_task_no_task_and_conservation :: proc(t: ^testing.T) {
	instances := []Agent_Instance{
		ttu_instance("inst_w1", "agt_w", 1000, 500, 2000),
		ttu_instance("inst_r1", "agt_r", 100, 0),
		ttu_instance("inst_c", "agt_c", 300, 0), // coordinator: part on its own task
		ttu_instance("inst_idle", "agt_w", 40, 0), // never held a task
		{agent_instance_id = "tool_1", kind = "tool"},
	}
	buckets := []Task_Token_Bucket{
		ttu_bucket("task_1", "work", "inst_w1", "agt_w", 1, 600, 400),
		ttu_bucket("task_2", "work", "inst_w1", "agt_w", 1, 300, 0),
		ttu_bucket("task_1", "review", "inst_r1", "agt_r", 1, 100, 0),
		ttu_bucket("task_1", "work", "inst_w1", "agt_w", 2, 50, 0),
		ttu_bucket("task_3", "work", "inst_c", "agt_c", 1, 120, 0),
	}
	buckets[0].figures.cost_usd_micros = 1500
	u := task_chain_token_by_task(instances, buckets, nil, context.temp_allocator)
	testing.expect_value(t, len(u.tasks), 3)
	testing.expect_value(t, u.tasks[0].task_id, "task_1")
	testing.expect_value(t, task_token_figures_total(u.tasks[0].work), 1050)
	testing.expect_value(t, task_token_figures_total(u.tasks[0].review), 100)
	testing.expect_value(t, u.tasks[0].attempts, 2)
	testing.expect_value(t, u.tasks[1].task_id, "task_2")
	testing.expect_value(t, task_token_figures_total(u.work), 1470)
	testing.expect_value(t, task_token_figures_total(u.review), 100)
	testing.expect_value(t, task_token_figures_total(u.chain_total), 1940)
	// no_task: w1 1500-1350=150, r1 0, c 180, idle 40.
	testing.expect_value(t, task_token_figures_total(u.no_task), 370)
	testing.expect_value(t, u.no_task.cost_usd_micros, 500)
	testing.expect_value(t, task_token_figures_total(u.work) + task_token_figures_total(u.review) + task_token_figures_total(u.no_task), task_token_figures_total(u.chain_total))
	testing.expect(t, !u.has_reconciliation)

	// Pre-upgrade chain: no buckets, everything is Chain (no task).
	old := task_chain_token_by_task(instances, nil, nil, context.temp_allocator)
	testing.expect_value(t, len(old.tasks), 0)
	testing.expect_value(t, old.no_task, old.chain_total)
	testing.expect(t, !old.has_reconciliation)
}

// Reconciliation: a ledger reset leaves buckets above lifetime by the recorded
// excess (reported, not clamped, no_task stays exact per channel); buckets
// above lifetime without an excess are reported as unexplained.
@(test)
test_task_chain_token_by_task_reconciliation :: proc(t: ^testing.T) {
	// The run attributed 100 input + 10 cost before a reset, then 30 input + 5
	// cost after it; the lifetime now shows only the post-reset 30 / 5.
	instances := []Agent_Instance{ttu_instance("inst_w", "agt_w", 30, 0, 5)}
	buckets := []Task_Token_Bucket{ttu_bucket("task_1", "work", "inst_w", "agt_w", 1, 130, 0)}
	buckets[0].figures.cost_usd_micros = 15
	excess := make(map[string]Task_Token_Meter, 1, context.temp_allocator)
	excess["inst_w"] = Task_Token_Meter{input_uncached = 100, cost_usd_micros = 10}
	u := task_chain_token_by_task(instances, buckets, excess, context.temp_allocator)
	testing.expect(t, u.has_reconciliation)
	testing.expect_value(t, u.reconciliation, Chain_Task_Token_Reconciliation{chain_total = 30, attributed_total = 130, reset_excess = 100, unexplained = 0})
	testing.expect_value(t, u.no_task.consumed_input, 0)
	testing.expect_value(t, u.no_task.cost_usd_micros, 0)

	// Same buckets without the excess: a bug, reported as unexplained.
	bug := task_chain_token_by_task(instances, buckets, nil, context.temp_allocator)
	testing.expect(t, bug.has_reconciliation)
	testing.expect_value(t, bug.reconciliation.unexplained, -100)
	testing.expect_value(t, task_token_figures_total(bug.no_task), -100)

	// A bucket of an instance that is not listed has no lifetime here.
	stray := []Task_Token_Bucket{ttu_bucket("task_1", "work", "inst_gone", "agt_w", 1, 7, 0)}
	s := task_chain_token_by_task(instances, stray, nil, context.temp_allocator)
	testing.expect(t, s.has_reconciliation)
	testing.expect_value(t, s.reconciliation.unexplained, -7)
	testing.expect_value(t, task_token_figures_total(s.no_task), 23)
}

// End to end over the pure pieces: a run spanning a work claim, a handoff tail,
// idle time with no claim (coordinator-like cut does not apply), a review claim
// on another task and its final. sum(buckets) - reset_excess == lifetime gain.
@(test)
test_task_token_delta_and_selection_conserve_run :: proc(t: ^testing.T) {
	state := Task_Token_Counted_State{}
	reading: Maybe(Agent_Token_Reading)
	sums := make(map[string]Task_Token_Figures, 4, context.temp_allocator)
	apply :: proc(sums: ^map[string]Task_Token_Figures, reading: ^Maybe(Agent_Token_Reading), kind: Task_Token_Input_Kind, u: Agent_Token_Usage, state: Task_Token_Counted_State, claim: Maybe(Task_Token_Claim), coordinator: bool, activity: string) {
		// The instance is on run 1; the guard result is what the totals UPDATE would report.
		d := task_token_delta(kind, u, state, reading^, kind != .Snapshot && task_token_totals_guard_accepts(state, 1, u.run_count))
		c := task_token_select_bucket(Task_Token_Bucket_Input{kind = kind, instance_chain = "chain_a", claim = claim, coordinator = coordinator, activity_status = activity, reading = reading^, legacy = !u.has_consumption})
		if d.outcome == .Refused do return
		key := "none"
		if c.source != .None do key = c.key.task_id
		f := sums[key]
		task_token_figures_add(&f, d.delta)
		sums[key] = f
		if d.outcome == .Closed {
			reading^ = nil
			return
		}
		r := d.reading
		r.tail_open, r.last = c.tail_open, c.last
		reading^ = r
	}
	work := Task_Token_Claim{task_id = "task_1", attempt_no = 1, kind = "work"}
	review := Task_Token_Claim{task_id = "task_2", attempt_no = 1, kind = "review"}
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 10, 0, 0, 0), state, nil, true, "busy") // before any claim
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 40, 0, 0, 0), state, work, true, "busy")
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 40, 0, 0, 0), state, work, true, "busy") // replay
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 55, 0, 0, 0), state, nil, true, "idle") // tail, cut
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 70, 0, 0, 0), state, nil, true, "busy") // no task
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 100, 0, 0, 0), state, review, true, "busy")
	apply(&sums, &reading, .Final, ttu_usage(1, "e", 120, 0, 0, 0), state, nil, true, "idle")
	testing.expect_value(t, sums["none"].consumed_input, 25)
	testing.expect_value(t, sums["task_1"].consumed_input, 45)
	testing.expect_value(t, sums["task_2"].consumed_input, 50)
	testing.expect(t, reading == nil)
	// A replayed final after the run is counted adds nothing anywhere.
	counted := Task_Token_Counted_State{has_totals = true, last_run = 1}
	apply(&sums, &reading, .Final, ttu_usage(1, "e", 120, 0, 0, 0), counted, nil, true, "idle")
	apply(&sums, &reading, .Snapshot, ttu_usage(1, "e", 0, 0, 0, 0), counted, nil, true, "idle")
	testing.expect_value(t, sums["none"].consumed_input + sums["task_1"].consumed_input + sums["task_2"].consumed_input, 120)
}

// Negative channels (a malformed final) are clamped exactly as the totals
// UPDATE binds them, so a bucket gains what the totals gain.
@(test)
test_task_token_delta_clamps_like_totals_update :: proc(t: ^testing.T) {
	bad := ttu_usage(1, "e1", -5, 10, -1, 3, -2, -7)
	d := task_token_delta(.Final, bad, Task_Token_Counted_State{}, nil, true)
	testing.expect_value(t, d.delta, Task_Token_Figures{consumed_cache_read = 10, consumed_output = 3, cost_flags = AGENT_TOKEN_COST_ESTIMATE})
	legacy := Agent_Token_Usage{run_count = 1, tool_calls = -3, has_context = true, context_tokens = -100, has_output_total = true, output_tokens_total = 20}
	l := task_token_delta(.Final, legacy, Task_Token_Counted_State{}, nil, true)
	testing.expect_value(t, l.delta, Task_Token_Figures{})
}
