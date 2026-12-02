package budgets

import "base:runtime"
import "core:encoding/json"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import budget "odin_test:lib/budget"
import metrics "odin_test:lib/metrics"

// Budgets Q6 (design Q0 section 8.5): the storage.artifacts check, its
// refusal, the bot-media pre-check, the account usage list and the reconcile run.

Storage_Fake :: struct {
	rows:       []budget.Quota_Row,
	plan_label: string,
	used:       map[string]int, // user -> bytes, for both resources
	// reconcile batches handed out in order
	batches:    []iface.Usage_Reconcile_Batch,
	next:       int,
	afters:     [dynamic]string,
}

@(private = "file")
fake_lookup :: proc(ctx: rawptr, owner: string) -> ([]budget.Quota_Row, string, i64, bool) {
	f := (^Storage_Fake)(ctx)
	return f.rows, f.plan_label, 0, true
}

@(private = "file")
fake_used :: proc(ctx: rawptr, user_id, resource: string) -> (int, domain.Domain_Error) {
	f := (^Storage_Fake)(ctx)
	return f.used[user_id], {}
}

@(private = "file")
fake_reconcile :: proc(ctx: rawptr, resource, after: string, limit: int, now: string) -> (iface.Usage_Reconcile_Batch, domain.Domain_Error) {
	f := (^Storage_Fake)(ctx)
	append(&f.afters, after)
	if f.next >= len(f.batches) do return {done = true}, {}
	f.next += 1
	return f.batches[f.next - 1], {}
}

@(private = "file")
storage_catalog :: proc(c: ^Catalog, f: ^Storage_Fake, repo: ^iface.Usage_Repository) {
	catalog_init(c, {ctx = f, lookup = fake_lookup})
	repo^ = {ctx = f, used = fake_used, reconcile_batch = fake_reconcile}
	c.usage_repo = repo
}

@(test)
test_storage_artifacts_ship_in_observe_and_refuse_when_enforced :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Storage_Fake{used = make(map[string]int)}
	c: Catalog
	repo: iface.Usage_Repository
	storage_catalog(&c, &f, &repo)
	defer catalog_destroy(&c)
	check := storage_artifacts_check(&c)
	testing.expect(t, check.check != nil && check.fits != nil)
	testing.expect_value(t, c.storage_artifacts.mode, budget.Mode.Observe)
	testing.expect_value(t, c.storage_content.mode, budget.Mode.Observe)
	testing.expect_value(t, c.storage_artifacts.max, 5 * GIB)
	testing.expect_value(t, c.storage_content.max, 1 * GIB)

	// Observe (as shipped): over the built-in value is counted, never refused.
	err := check.check(check.ctx, "usr_a", 6 * GIB)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	f.used["usr_a"] = 6 * GIB
	testing.expect(t, check.fits(check.ctx, "usr_a", 1), "observe never refuses ahead either")

	// Enforced by an operator's '*' row, on the Free plan.
	f.rows = {{source = .Hub, resource = "storage.artifacts", value_json = `{"mode":"enforce"}`}, {source = .Plan, resource = "storage.artifacts", value_json = `{"max":1073741824}`}}
	f.plan_label = "Free"
	budget.invalidate(&c.reg)
	err = check.check(check.ctx, "usr_a", 1073741824)
	testing.expect_value(t, err.code, domain.Error_Code.None) // exactly at the cap fits
	err = check.check(check.ctx, "usr_a", 1073741825)
	testing.expect_value(t, err.code, domain.Error_Code.Plan_Limit_Reached)
	details: struct {limit: string, allowed: int, current: int, unit: string, plan_label: string, upgrade_path: string}
	testing.expect(t, json.unmarshal_string(err.details_json, &details) == nil, err.details_json)
	testing.expect_value(t, details.limit, "storage.artifacts")
	testing.expect_value(t, details.allowed, 1073741824)
	testing.expect_value(t, details.current, 1073741825)
	testing.expect_value(t, details.unit, "byte")
	testing.expect_value(t, details.plan_label, "Free")
	testing.expect_value(t, details.upgrade_path, "/settings/account")

	// The bot-media pre-check: usr_a holds 6 GiB, so nothing more fits.
	testing.expect(t, !check.fits(check.ctx, "usr_a", 1))
	f.used["usr_b"] = 1073741824 - 10
	testing.expect(t, check.fits(check.ctx, "usr_b", 10))
	testing.expect(t, !check.fits(check.ctx, "usr_b", 11))

	// A Hub without plan limits: a cap refusal is a 429, never a 402 (section 9).
	f.plan_label = ""
	budget.invalidate(&c.reg)
	err = check.check(check.ctx, "usr_a", 1073741825)
	testing.expect_value(t, err.code, domain.Error_Code.Rate_Limited)
}

@(test)
test_storage_usage_rows_show_used_and_allowed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Storage_Fake{used = make(map[string]int)}
	c: Catalog
	repo: iface.Usage_Repository
	storage_catalog(&c, &f, &repo)
	defer catalog_destroy(&c)
	f.used["usr_a"] = 734003200
	f.rows = {{source = .Plan, resource = "storage.artifacts", value_json = `{"max":1073741824}`}, {source = .Override, resource = "storage.content", value_json = `{"max":-1}`}}
	rows, err := usage_rows(&c, "usr_a")
	testing.expect_value(t, err.code, domain.Error_Code.None)
	if !testing.expect_value(t, len(rows), 2) do return
	testing.expect_value(t, rows[0], domain.Usage_Row{resource = "storage.artifacts", label = "Artifact storage", used = 734003200, allowed = 1073741824, unit = "byte"})
	testing.expect_value(t, rows[1], domain.Usage_Row{resource = "storage.content", label = "Messages and notes", used = 734003200, allowed = -1, unit = "byte"})
	// Without a usage repository (tests, old wiring) there is no list.
	c.usage_repo = nil
	rows, _ = usage_rows(&c, "usr_a")
	testing.expect_value(t, len(rows), 0)
}

@(private = "file")
no_sleep :: proc(d: time.Duration) {}

@(test)
test_storage_reconcile_run_walks_batches_and_counts_drift :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := Storage_Fake{used = make(map[string]int)}
	f.batches = {
		{last_user_id = "usr_b", users = 2, backfilled = 1, drifted = 1, drift_bytes = 50, total_bytes = 300, max_bytes = 200},
		{last_user_id = "usr_d", users = 2, drifted = 2, drift_bytes = 7, total_bytes = 20, max_bytes = 15},
		{last_user_id = "usr_e", users = 1, total_bytes = 5, max_bytes = 5, done = true},
	}
	repo := iface.Usage_Repository{ctx = &f, used = fake_used, reconcile_batch = fake_reconcile}
	mreg: metrics.Registry
	metrics.registry_init(&mreg, runtime.heap_allocator())
	defer metrics.registry_destroy(&mreg)
	w := Usage_Reconciler{repo = &repo, sleep = no_sleep, batch_rows = 2}
	usage_metrics_init(&w, &mreg)
	run := usage_reconcile_run(&w, iface.USAGE_STORAGE_ARTIFACTS)
	testing.expect(t, run.complete && !run.failed)
	testing.expect_value(t, run.batches, 3)
	testing.expect_value(t, run.users, 5)
	testing.expect_value(t, run.backfilled, 1)
	testing.expect_value(t, run.drifted, 3)
	testing.expect_value(t, run.drift_bytes, 57)
	testing.expect_value(t, run.total_bytes, 325)
	testing.expect_value(t, run.max_bytes, 200)
	testing.expect_value(t, len(f.afters), 3)
	testing.expect_value(t, f.afters[0], "")
	testing.expect_value(t, f.afters[1], "usr_b")
	testing.expect_value(t, f.afters[2], "usr_d")
	testing.expect_value(t, metrics.counter_value(w.drift[0]), 3)
	testing.expect_value(t, metrics.counter_value(w.drift[1]), 0)
}
