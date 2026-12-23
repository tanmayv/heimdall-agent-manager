package remote_bridge

// Hobbyist gate (2026-12-23): the cloud bridge needs the cloud_bridge_enabled
// entitlement. A fake entitlement source stands in for billing; the start-path and
// Enable tests live beside their fixtures (start_test.odin, enable_test.odin).

import "core:encoding/json"
import "core:testing"
import domain "odin_test:hub/domain"

Plan_Fake :: struct {
	cloud_bridge: bool,
	fail:         bool,
	label:        string,
}

plan_fake_lookup :: proc(ctx: rawptr, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
	p := (^Plan_Fake)(ctx)
	if p.fail do return {}, domain.domain_error(.Internal_Error, "entitlements could not be read")
	e := domain.unlimited_entitlements()
	e.cloud_bridge_enabled = p.cloud_bridge
	return e, {}
}

plan_fake_limit_error :: proc(ctx: rawptr, user_id, limit: string, allowed, current: int) -> domain.Domain_Error {
	return domain.plan_limit_error(limit, allowed, current, (^Plan_Fake)(ctx).label)
}

with_plan_fake :: proc(svc: ^Service, p: ^Plan_Fake) {
	svc.entitlements = {ctx = p, lookup = plan_fake_lookup, limit_error = plan_fake_limit_error}
}

@(test)
test_plan_gate_admission_follows_the_entitlement :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	svc: Service
	// No entitlement source (self-hosted without plan limits): allowed.
	a, err := admission(&svc, "usr_a")
	testing.expect(t, a.ok && err.code == .None)
	plan := Plan_Fake{label = "Free"}
	with_plan_fake(&svc, &plan)
	a, err = admission(&svc, "usr_a")
	testing.expect(t, !a.ok && a.reason == ADMISSION_PLAN_REQUIRED && err.code == .None, a.reason)
	plan.cloud_bridge = true
	a, err = admission(&svc, "usr_a")
	testing.expect(t, a.ok && err.code == .None)
	// A failed read fails closed with its error.
	plan.fail = true
	a, err = admission(&svc, "usr_a")
	testing.expect(t, !a.ok)
	testing.expect_value(t, err.code, domain.Error_Code.Internal_Error)
}

@(test)
test_plan_gate_refusal_has_the_plan_limit_shape :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	svc: Service
	plan := Plan_Fake{label = "Free"}
	with_plan_fake(&svc, &plan)
	e := plan_refusal(&svc, "usr_a")
	testing.expect_value(t, e.code, domain.Error_Code.Plan_Limit_Reached)
	testing.expect_value(t, e.cause, ADMISSION_PLAN_REQUIRED)
	d: struct {limit, plan_label, upgrade_path, reason: string}
	testing.expect(t, json.unmarshal_string(e.details_json, &d) == nil, e.details_json)
	testing.expect_value(t, d.limit, ENTITLEMENT_CLOUD_BRIDGE)
	testing.expect_value(t, d.reason, ADMISSION_PLAN_REQUIRED)
	testing.expect_value(t, d.plan_label, "Free")
	testing.expect_value(t, d.upgrade_path, "/settings/account")
}
