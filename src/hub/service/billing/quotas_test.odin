package billing

import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import budget "odin_test:lib/budget"

// Quota rows held by the fake repository: overrides for alice, plan rows per
// plan id, and '*' rows. It answers like BILLING_LIST_QUOTA_ROWS_SQL.
@(thread_local) quota_fixture_overrides: []domain.Quota_Row
@(thread_local) quota_fixture_plans: map[string][]domain.Quota_Row
@(thread_local) quota_fixture_calls: int
@(thread_local) quota_fixture_last_plan: string
@(thread_local) quota_fixture_fail: bool

quota_fixture_rows :: proc(ctx: rawptr, user_id, plan_id: string) -> ([]domain.Quota_Row, domain.Domain_Error) {
	quota_fixture_calls += 1
	quota_fixture_last_plan = plan_id
	if quota_fixture_fail do return nil, domain.domain_error(.Internal_Error, "storage unavailable")
	rows := make([dynamic]domain.Quota_Row, context.temp_allocator)
	if user_id == "alice" do append(&rows, ..quota_fixture_overrides)
	if plan_id != "" do append(&rows, ..quota_fixture_plans[plan_id])
	append(&rows, ..quota_fixture_plans["*"])
	return rows[:], {}
}

@(private = "file")
quota_setup :: proc(fixture: ^Fixture, repo: ^iface.Billing_Repository, clock: ^platform.Clock) -> Service {
	service := fixture_setup(fixture, repo, clock)
	repo.list_quota_rows = quota_fixture_rows
	quota_fixture_overrides = nil
	quota_fixture_plans = make(map[string][]domain.Quota_Row, context.temp_allocator)
	quota_fixture_calls = 0
	quota_fixture_fail = false
	return service
}

@(private = "file")
quota_catalog :: proc(reg: ^budget.Registry, service: ^Service) -> (^budget.Resource, ^budget.Resource) {
	budget.registry_init(reg)
	reg.lookup = budget_limit_lookup(service)
	service.quotas_invalidated_ctx = reg
	service.on_quotas_invalidated = proc(ctx: rawptr, user_id: string) { budget.invalidate((^budget.Registry)(ctx), user_id) }
	sockets := budget.declare(reg, {name = "ws.user", kind = .Concurrency, unit = "socket", scope = .Owner, max = 8, mode = .Enforce})
	writes := budget.declare(reg, {name = "http.user.write", kind = .Rate, unit = "request", scope = .Owner, rate = 20, burst = 60, mode = .Observe})
	return sockets, writes
}

@(test)
test_quotas_override_beats_plan_beats_hub_beats_default :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fixture: Fixture; repo: iface.Billing_Repository; clock: platform.Clock
	service := quota_setup(&fixture, &repo, &clock)
	defer service_free(&service)
	reg: budget.Registry
	sockets, _ := quota_catalog(&reg, &service)
	defer budget.registry_destroy(&reg)
	alice := budget.owner("alice")

	allowed :: proc(r: ^budget.Resource, p: budget.Principal) -> int {
		lease, d := budget.acquire(r, p)
		budget.release(&lease)
		return d.allowed
	}
	testing.expect_value(t, allowed(sockets, alice), 8) // built-in default
	quota_fixture_plans["*"] = {{.Hub, "ws.user", `{"max":6}`}}
	invalidate_entitlements(&service)
	testing.expect_value(t, allowed(sockets, alice), 6) // '*' > default
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":4}`}}
	invalidate_entitlements(&service, "alice")
	testing.expect_value(t, allowed(sockets, alice), 4) // plan > '*'
	testing.expect_value(t, quota_fixture_last_plan, "free")
	quota_fixture_overrides = {{.Override, "ws.user", `{"max":12}`}}
	invalidate_entitlements(&service, "alice")
	testing.expect_value(t, allowed(sockets, alice), 12) // override > plan

	// A paid, active subscription reads its own plan's rows.
	quota_fixture_overrides = nil
	quota_fixture_plans["hobbyist"] = {{.Plan, "ws.user", `{"max":10}`}}
	fixture.account.plan_id, fixture.account.plan_label, fixture.account.status = "hobbyist", "Hobbyist", "active"
	invalidate_entitlements(&service, "alice")
	_, d := budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 10)
	testing.expect_value(t, quota_fixture_last_plan, "hobbyist")
	// Cancelled: quotas follow the downgrade to Free.
	fixture.account.status = "canceled"
	invalidate_entitlements(&service, "alice")
	testing.expect_value(t, allowed(sockets, alice), 4)
}

@(test)
test_quotas_change_within_ttl_and_at_once_after_invalidation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fixture: Fixture; repo: iface.Billing_Repository; clock: platform.Clock
	service := quota_setup(&fixture, &repo, &clock)
	defer service_free(&service)
	now := "2026-10-10T10:00:00Z"
	clock = {ctx = &now, now = cache_test_clock}
	reg: budget.Registry
	sockets, _ := quota_catalog(&reg, &service)
	defer budget.registry_destroy(&reg)
	fake := i64(1_000) * i64(time.Second)
	@(static) budget_now: ^i64
	budget_now = &fake
	reg.now_ns = proc() -> i64 { return budget_now^ }
	alice := budget.owner("alice")

	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":4}`}}
	_, d := budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 4)
	// An operator changes the row by SQL (no invalidation): visible within 30 s.
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":3}`}}
	now = "2026-10-10T10:00:20Z"
	fake += 20 * i64(time.Second)
	_, d = budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 4)
	now = "2026-10-10T10:00:30Z"
	fake += 10 * i64(time.Second)
	_, d = budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 3)
	// Billing filled its entry at :30; the account must not outlive it, even if
	// the account itself refreshed later than billing did.
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":2}`}}
	now = "2026-10-10T10:01:00Z"
	fake += 30 * i64(time.Second)
	_, d = budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 2)
	// A webhook (or an application override write) applies at once.
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":1}`}}
	invalidate_entitlements(&service, "alice")
	_, d = budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 1)
	testing.expect_value(t, d.plan_label, "Free")
}

@(test)
test_quotas_lookup_failure_keeps_last_quota :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fixture: Fixture; repo: iface.Billing_Repository; clock: platform.Clock
	service := quota_setup(&fixture, &repo, &clock)
	defer service_free(&service)
	reg: budget.Registry
	sockets, _ := quota_catalog(&reg, &service)
	defer budget.registry_destroy(&reg)
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":2}`}}
	_, d := budget.acquire(sockets, budget.owner("alice"))
	testing.expect_value(t, d.allowed, 2)
	quota_fixture_fail = true
	invalidate_entitlements(&service)
	_, d = budget.acquire(sockets, budget.owner("alice"))
	testing.expect_value(t, d.allowed, 2) // kept: neither lifted nor zeroed
	// The entitlement lookup itself does not fail because quotas could not be read.
	_, ent_err := effective_entitlements(&service, "alice")
	testing.expect_value(t, ent_err.code, domain.Error_Code.None)
	// A new account with no last quota uses the built-in default.
	fixture.get_error = domain.domain_error(.Internal_Error, "storage unavailable")
	_, d = budget.acquire(sockets, budget.owner("bob"))
	testing.expect_value(t, d.allowed, 8)
}

@(test)
test_quotas_without_plan_limits_use_builtin_defaults :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fixture: Fixture; repo: iface.Billing_Repository; clock: platform.Clock
	service := quota_setup(&fixture, &repo, &clock)
	defer service_free(&service)
	// A self-hosted Hub: no Paddle settings and no explicit enforcement.
	service.config = Config{}
	reg: budget.Registry
	sockets, writes := quota_catalog(&reg, &service)
	defer budget.registry_destroy(&reg)
	alice := budget.owner("alice")
	quota_fixture_plans["free"] = {{.Plan, "ws.user", `{"max":1}`}}
	_, d := budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 8) // plan rows do not apply
	testing.expect_value(t, d.plan_label, "")
	testing.expect_value(t, quota_fixture_last_plan, "")
	testing.expect_value(t, fixture.get_calls, 0) // no account read at all
	// Overrides and '*' rows still apply, so an operator can tune the Hub.
	quota_fixture_plans["*"] = {{.Hub, "http.user.write", `{"rate":1,"burst":1,"mode":"enforce"}`}}
	quota_fixture_overrides = {{.Override, "ws.user", `{"max":3}`}}
	invalidate_entitlements(&service)
	_, d = budget.acquire(sockets, alice)
	testing.expect_value(t, d.allowed, 3)
	testing.expect(t, budget.take(writes, alice).ok)
	refused := budget.take(writes, alice)
	testing.expect(t, !refused.ok, "the '*' row switched the resource to enforce")
	testing.expect_value(t, refused.plan_label, "") // no plan to upgrade: a 429, never a 402
	// The six entitlements stay unlimited there, as before.
	ent, _ := effective_entitlements(&service, "alice")
	testing.expect_value(t, ent, domain.unlimited_entitlements())
}
