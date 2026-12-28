package dbtelemetry

import "core:sync"
import "core:testing"
import budget "odin_test:lib/budget"
import fairlock "odin_test:lib/fairlock"
import metrics "odin_test:lib/metrics"

// DB telemetry is process-wide: hold telemetry_test_mu (lock_holder_test.odin).
@(test)
test_fair_lock_wait_by_class :: proc(t: ^testing.T) {
	sync.lock(&telemetry_test_mu)
	defer sync.unlock(&telemetry_test_mu)
	old_mode := mode()
	defer set_mode(old_mode)
	set_mode(.Basic)
	reg := metrics.Registry{}
	metrics.registry_init(&reg, context.allocator)
	defer metrics.registry_destroy(&reg)
	saved := tm
	defer tm = saved
	tm = {}
	init(&reg)
	take :: proc(gate: ^fairlock.Fair_Lock) {
		tok := timed_fair_lock(gate, .Uow_Tx)
		timed_fair_unlock(gate, .Uow_Tx, tok)
	}
	gate: fairlock.Fair_Lock
	take(&gate) // global background work
	budget.scope_begin(nil, "")
	defer budget.scope_end()
	take(&gate) // first authentication lookup, before we know the owner
	{
		old_owner := budget.db_owner_push("verified-owner")
		defer budget.db_owner_restore(old_owner)
		take(&gate) // authenticated resolver does its follow-up DB work
		testing.expect_value(t, budget.scope_owner(), "") // no HTTP rate charge
	}
	take(&gate)
	budget.scope_set_owner("verified-owner", .User)
	take(&gate)
	testing.expect_value(t, metrics.histogram_count(tm.fair_wait[.System]), u64(1))
	testing.expect_value(t, metrics.histogram_count(tm.fair_wait[.Anonymous]), u64(2))
	testing.expect_value(t, metrics.histogram_count(tm.fair_wait[.Owner]), u64(2))
	testing.expect_value(t, metrics.histogram_count(tm.lock_wait[.Uow_Tx]), u64(5))
	testing.expect_value(t, metrics.histogram_count(tm.lock_hold[.Uow_Tx]), u64(5))
}
