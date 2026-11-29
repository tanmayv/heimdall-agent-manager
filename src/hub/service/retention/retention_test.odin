package retention

import "core:fmt"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import metrics "odin_test:lib/metrics"

// A fake data type and unit of work: the worker's own rules, without SQLite.
// Deletes are staged and applied only on commit, so a rolled-back batch is
// visible as "nothing deleted".
Fake_Row :: struct {
	id, settled_at: string,
	keep, gone, staged: bool,
}

Fake :: struct {
	rows: [dynamic]Fake_Row,
	fail_check_id: string,
	fail_list, fail_delete, fail_commit: bool,
	check_sleep: time.Duration,
	open: bool,                // a unit of work is open
	outside: int,              // policy calls made with no unit of work open
	lists, begins, commits, rollbacks, max_batch: int,
}

#assert(BATCH_ROWS <= 200)
#assert(CHECK_BUDGET < 50 * time.Millisecond)

NOW :: "2026-11-30T00:00:00Z" // cutoff for 7 days: 2026-11-23T00:00:00Z
OLD :: "2026-11-01T00:00:00Z"

fk_now :: proc(ctx: platform.Clock_Context) -> string { return NOW }

fk_begin :: proc(ctx: rawptr) -> (iface.Unit_Of_Work, bool, domain.Domain_Error) {
	f := (^Fake)(ctx)
	f.begins += 1
	f.open = true
	return iface.Unit_Of_Work{ctx = ctx, commit = fk_commit, rollback = fk_rollback}, true, {}
}

fk_commit :: proc(ctx: rawptr) -> (bool, domain.Domain_Error) {
	f := (^Fake)(ctx)
	f.open = false
	f.commits += 1
	for &r in f.rows {
		if r.staged && !f.fail_commit do r.gone = true
		r.staged = false
	}
	if f.fail_commit do return false, domain.domain_error(.Internal_Error, "commit")
	return true, {}
}

fk_rollback :: proc(ctx: rawptr) {
	f := (^Fake)(ctx)
	f.open = false
	f.rollbacks += 1
	for &r in f.rows do r.staged = false
}

fk_list :: proc(ctx: rawptr, cutoff, after_settled_at, after_id: string, limit: int) -> ([]Candidate, domain.Domain_Error) {
	f := (^Fake)(ctx)
	f.lists += 1
	if !f.open do f.outside += 1
	if f.fail_list do return nil, domain.domain_error(.Internal_Error, "list")
	out := make([dynamic]Candidate)
	// Rows are seeded in (settled_at, id) order. No cutoff filter on purpose: the
	// worker must not trust the policy's query.
	for &r in f.rows {
		if r.gone do continue
		if r.settled_at < after_settled_at || (r.settled_at == after_settled_at && r.id <= after_id) do continue
		if len(out) == limit do break
		append(&out, Candidate{id = r.id, settled_at = r.settled_at, data = rawptr(&r)})
	}
	return out[:], {}
}

fk_check :: proc(ctx: rawptr, c: Candidate) -> (Verdict, domain.Domain_Error) {
	f := (^Fake)(ctx)
	if !f.open do f.outside += 1
	if f.check_sleep > 0 do time.sleep(f.check_sleep)
	if c.id == f.fail_check_id do return {delete_row = true}, domain.domain_error(.Internal_Error, "check")
	r := (^Fake_Row)(c.data)
	if r.keep do return {reason = "live"}, {}
	return {delete_row = true}, {}
}

fk_delete :: proc(ctx: rawptr, rows: []Candidate) -> (int, domain.Domain_Error) {
	f := (^Fake)(ctx)
	if !f.open do f.outside += 1
	f.max_batch = max(f.max_batch, len(rows))
	for c in rows do (^Fake_Row)(c.data).staged = true
	if f.fail_delete do return len(rows), domain.domain_error(.Internal_Error, "delete")
	return len(rows), {}
}

Fixture :: struct {
	f: Fake,
	factory: iface.Unit_Of_Work_Factory,
	clock: platform.Clock,
	w: Worker,
}

fk_open :: proc(fx: ^Fixture, mode: Mode, rows: int, name := "fake") -> ^Policy_State {
	for i in 0 ..< rows do append(&fx.f.rows, Fake_Row{id = fmt.tprintf("row_%04d", i), settled_at = OLD})
	fx.factory = {ctx = &fx.f, begin = fk_begin}
	fx.clock = {now = fk_now}
	fx.w = Worker{uow_factory = &fx.factory, clock = &fx.clock, check_budget = time.Minute}
	fx.w.sleep = fk_sleep
	register(&fx.w, Policy{name = name, retention_days = 7, ctx = &fx.f, list = fk_list, may_delete = fk_check, delete_batch = fk_delete})
	set_mode(&fx.w.policies[0], mode)
	return &fx.w.policies[0]
}

// The sleep seam has no context argument and tests run in parallel, so pauses are
// counted per thread.
@(thread_local)
tl_pauses: int

fk_sleep :: proc(d: time.Duration) {
	tl_pauses += 1
	assert(d == BATCH_PAUSE)
}

fk_close :: proc(fx: ^Fixture) {
	destroy(&fx.w)
	delete(fx.f.rows)
}

fk_gone :: proc(fx: ^Fixture) -> int {
	n := 0
	for r in fx.f.rows do if r.gone do n += 1
	return n
}

@(test)
test_new_policy_starts_in_dry_run_and_deletes_nothing :: proc(t: ^testing.T) {
	zero: Policy_State
	testing.expect_value(t, zero.mode, Mode.Dry_Run)
	fx: Fixture
	defer fk_close(&fx)
	fk_open(&fx, .Delete, 0)
	register(&fx.w, Policy{name = "second", retention_days = 7, ctx = &fx.f, list = fk_list, may_delete = fk_check, delete_batch = fk_delete})
	testing.expect_value(t, fx.w.policies[1].mode, Mode.Dry_Run)
	for i in 0 ..< 3 do append(&fx.f.rows, Fake_Row{id = fmt.tprintf("r%d", i), settled_at = OLD})
	stats := run_policy(&fx.w, &fx.w.policies[1])
	testing.expect_value(t, stats.would_delete, 3)
	testing.expect_value(t, stats.deleted, 0)
	testing.expect_value(t, fk_gone(&fx), 0)
	testing.expect_value(t, fx.f.commits, 0)
	testing.expect(t, !fx.f.open, "dry run closes its transaction")
}

// Two policies share one loop: run_once needs nothing per type.
@(test)
test_run_once_runs_every_policy_and_off_touches_nothing :: proc(t: ^testing.T) {
	fx, other: Fixture
	defer fk_close(&fx)
	defer fk_close(&other)
	fk_open(&fx, .Delete, 2)
	fk_open(&other, .Delete, 3)
	append(&fx.w.policies, other.w.policies[0])
	fx.w.policies[1].policy.name = "other"
	defer pop(&fx.w.policies)
	set_mode(&fx.w.policies[0], .Off)
	// The second policy's rows live in `other`, its transaction in fx's factory.
	other.f.open = true
	run_once(&fx.w)
	testing.expect_value(t, fx.f.lists, 0)
	testing.expect_value(t, other.f.lists, 1)
	for r in other.f.rows do testing.expect(t, r.staged, "other policy deleted through the shared loop")
}

@(test)
test_batches_are_bounded_paused_and_transactional :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 2 * BATCH_ROWS + 50)
	tl_pauses = 0
	stats := run_policy(&fx.w, st)
	testing.expect_value(t, stats.deleted, 2 * BATCH_ROWS + 50)
	testing.expect_value(t, stats.batches, 3)
	testing.expect_value(t, fx.f.max_batch, BATCH_ROWS)
	testing.expect_value(t, fx.f.commits, 3)
	testing.expect_value(t, tl_pauses, 2)
	testing.expect_value(t, fx.f.outside, 0)
	testing.expect(t, stats.complete, "reached the end")
}

@(test)
test_time_budget_ends_a_batch_early_and_still_progresses :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 6)
	fx.w.check_budget = time.Nanosecond
	fx.f.check_sleep = time.Millisecond
	stats := run_policy(&fx.w, st)
	testing.expect_value(t, fx.f.max_batch, 1)
	testing.expect_value(t, stats.deleted, 6)
	testing.expect(t, stats.batches >= 6, "one row per batch")
}

@(test)
test_batch_cap_continues_next_run_past_kept_rows :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 10)
	for &r, i in fx.f.rows do r.keep = i < 4
	fx.w.batch_rows, fx.w.max_batches = 2, 2
	first := run_policy(&fx.w, st)
	testing.expect_value(t, first.kept, 4)
	testing.expect_value(t, kept_for(first, "live"), 4)
	testing.expect_value(t, first.deleted, 0)
	testing.expect(t, !first.complete, "capped")
	second := run_policy(&fx.w, st)
	testing.expect_value(t, second.deleted, 4)
	third := run_policy(&fx.w, st)
	testing.expect_value(t, third.deleted, 2)
	testing.expect(t, third.complete, "done")
	testing.expect_value(t, st.cursor_id, "") // next run starts over
}

@(test)
test_age_rule_does_not_trust_the_policy_query :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 0)
	append(&fx.f.rows, Fake_Row{id = "empty", settled_at = ""})
	append(&fx.f.rows, Fake_Row{id = "old", settled_at = "2026-11-22T23:59:59Z"})
	append(&fx.f.rows, Fake_Row{id = "exact", settled_at = "2026-11-23T00:00:00Z"})
	append(&fx.f.rows, Fake_Row{id = "future", settled_at = "2027-01-01T00:00:00Z"})
	append(&fx.f.rows, Fake_Row{id = "junk", settled_at = "yesterday"})
	stats := run_policy(&fx.w, st)
	testing.expect_value(t, stats.deleted, 1)
	testing.expect(t, fx.f.rows[1].gone, "only the row past 7 days")
	testing.expect_value(t, kept_for(stats, KEPT_BAD_TIMESTAMP), 2)
	testing.expect_value(t, kept_for(stats, KEPT_TOO_RECENT), 2)
}

// The batch is all or nothing: a check that fails on its last row undoes the rows
// already approved, even though this check also answered "delete".
@(test)
test_any_error_deletes_nothing_in_the_batch :: proc(t: ^testing.T) {
	for stage in ([]string{"check", "list", "delete", "commit"}) {
		fx: Fixture
		defer fk_close(&fx)
		st := fk_open(&fx, .Delete, 5)
		switch stage {
		case "check":  fx.f.fail_check_id = "row_0004"
		case "list":   fx.f.fail_list = true
		case "delete": fx.f.fail_delete = true
		case "commit": fx.f.fail_commit = true
		}
		stats := run_policy(&fx.w, st)
		testing.expectf(t, stats.failed, "%s fails the run", stage)
		testing.expect_value(t, stats.failed_stage, stage)
		testing.expect_value(t, stats.deleted, 0)
		testing.expect_value(t, stats.kept, 0)
		testing.expectf(t, fk_gone(&fx) == 0, "%s error deleted rows", stage)
		testing.expectf(t, !fx.f.open, "%s error leaves no open transaction", stage)
	}
}

@(test)
test_failing_row_does_not_block_later_rows_forever :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 4)
	fx.w.batch_rows = 2
	fx.f.fail_check_id = "row_0001"
	first := run_policy(&fx.w, st)
	testing.expect(t, first.failed, "first run stops at the bad row")
	second := run_policy(&fx.w, st)
	testing.expect_value(t, second.deleted, 2)
	testing.expect(t, !fx.f.rows[1].gone, "the unreadable row itself is kept")
}

@(test)
test_misconfigured_policy_fails_closed :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 2)
	st.policy.retention_days = 0
	testing.expect(t, run_policy(&fx.w, st).failed, "no retention period")
	st.policy.retention_days = 7
	fx.clock.now = proc(ctx: platform.Clock_Context) -> string { return "not a time" }
	testing.expect(t, run_policy(&fx.w, st).failed, "no clock")
	st.policy.may_delete = nil
	testing.expect(t, run_policy(&fx.w, st).failed, "no check")
	testing.expect_value(t, fk_gone(&fx), 0)
	testing.expect_value(t, fx.f.begins, 0)
}

@(test)
test_apply_modes_is_strict_and_atomic :: proc(t: ^testing.T) {
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Dry_Run, 0)
	ok, _ := apply_modes(&fx.w, "")
	testing.expect(t, ok, "empty keeps the defaults")
	ok, _ = apply_modes(&fx.w, " fake = delete ")
	testing.expect(t, ok && st.mode == .Delete, "delete")
	for bad in ([]string{"fake", "fake=", "fake=on", "=off", "fake=off,nope=off", "fake=off,fake"}) {
		ok, _ = apply_modes(&fx.w, bad)
		testing.expectf(t, !ok, "%s must be refused", bad)
		testing.expectf(t, st.mode == .Delete, "%s must change nothing", bad)
	}
	ok, _ = apply_modes(&fx.w, "fake=off")
	testing.expect(t, ok && st.mode == .Off, "off")
}

@(test)
test_metrics_report_deleted_kept_last_run_and_errors :: proc(t: ^testing.T) {
	retention_metrics_init(metrics.init_global())
	fx: Fixture
	defer fk_close(&fx)
	st := fk_open(&fx, .Delete, 3, "metrics_policy")
	m := &retention_metrics
	fx.f.rows[0].keep = true
	_ = run_policy(&fx.w, st)
	testing.expect_value(t, metrics.counter_value(metrics.with(m.deleted, "metrics_policy")), u64(2))
	testing.expect_value(t, metrics.gauge_value(metrics.with(m.kept, "metrics_policy", "live")), i64(1))
	testing.expect(t, metrics.gauge_value(metrics.with(m.last_run, "metrics_policy")) > 0, "last run")
	testing.expect_value(t, metrics.gauge_value(metrics.with(m.mode, "metrics_policy")), i64(2))
	fx.f.rows[0].keep = false
	set_mode(st, .Dry_Run)
	_ = run_policy(&fx.w, st)
	testing.expect_value(t, metrics.gauge_value(metrics.with(m.would_delete, "metrics_policy")), i64(1))
	testing.expect_value(t, metrics.gauge_value(metrics.with(m.kept, "metrics_policy", "live")), i64(0))
	fx.f.fail_list = true
	_ = run_policy(&fx.w, st)
	testing.expect_value(t, metrics.counter_value(metrics.with(m.errors, "metrics_policy", "list")), u64(1))
	testing.expect_value(t, metrics.counter_value(metrics.with(m.runs, "metrics_policy", "error")), u64(1))
	set_mode(st, .Off)
	testing.expect_value(t, metrics.gauge_value(metrics.with(m.mode, "metrics_policy")), i64(0))
}
