#+private file
// Hobbyist includes three bridges (was two in 103_plan_enforcement.sql). The
// forward migration bridge_plan_001_hobbyist_three.sql raises the plan row and
// the stored max_bridges snapshot of every account whose EFFECTIVE plan is
// Hobbyist (same formula as billing_refresh_parameters). Overrides, Free,
// custom-plan and lapsed accounts keep their stored values. Bridges the old
// limit turned off come back through the normal plan reconcile.
package sqlite

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

HB3_MIGRATION :: "bridge_plan_001_hobbyist_three.sql"
HB3_NOW :: "2027-01-02T10:00:00Z"
HB3_SEEN :: "2027-01-01T10:00:00Z"

// A realistic database as v0.5.177 left it: every migration through
// 404_extension_version_sync_0_5_177.sql, accounts of every status with the
// snapshots the old code stored, and bridges the old two-bridge limit reconciled.
hb3_old_database :: proc(t: ^testing.T, tag: string) -> (Conn, string, bool) {
	conn, path, opened := tmpl_open_file_prod(t, tag)
	if !opened do return conn, path, false
	before, before_err := run_migrations(&conn, "/nonexistent/hb3-migrations", stop_before = HB3_MIGRATION)
	if !testing.expect(t, before && before_err.code == .None, before_err.message) do return conn, path, false
	testing.expect(t, migration_applied(&conn, "404_extension_version_sync_0_5_177.sql"), "the old database includes v0.5.177")
	testing.expect(t, !migration_applied(&conn, HB3_MIGRATION))
	hobbyist, _ := hb3_scalar(&conn, "SELECT max_bridges FROM billing_plans WHERE plan_id = 'hobbyist';")
	testing.expect_value(t, hobbyist, "2")
	users := []string{"hb_active", "hb_trialing", "hb_grace", "hb_expired", "hb_canceled", "hb_paused", "hb_override", "hb_override_zero", "hb_custom_status", "custom_plan", "free_user", "hb_two"}
	for user in users {
		if !testing.expect(t, exec(&conn, fmt.tprintf("INSERT INTO users VALUES ('%s', '%s', '%s', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');", user, user, user))) do return conn, path, false
	}
	ok := exec(&conn, `INSERT INTO billing_plans (plan_id, plan_label, price_id, max_bridges, terminal_streaming_enabled) VALUES ('custom', 'Custom agreement', 'pri_custom', 7, 1);
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'active', subscription_id = 'sub_' || user_id WHERE user_id IN ('hb_active', 'hb_override', 'hb_override_zero', 'hb_two');
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'trialing' WHERE user_id = 'hb_trialing';
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'past_due', grace_until = '2999-01-01T00:00:00Z' WHERE user_id = 'hb_grace';
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'past_due', grace_until = '2000-01-01T00:00:00Z' WHERE user_id = 'hb_expired';
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'canceled' WHERE user_id = 'hb_canceled';
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'paused' WHERE user_id = 'hb_paused';
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'custom' WHERE user_id = 'hb_custom_status';
		UPDATE account_billing SET plan_id = 'custom', status = 'custom' WHERE user_id = 'custom_plan';
		UPDATE account_entitlements SET max_bridges = 2 WHERE user_id IN ('hb_active', 'hb_trialing', 'hb_grace', 'hb_custom_status', 'hb_two');
		UPDATE account_entitlements SET max_bridges = 7 WHERE user_id = 'custom_plan';
		UPDATE account_entitlements SET override_max_bridges = 5, max_bridges = 5, override_reason = 'agreement', override_updated_by = 'operator' WHERE user_id = 'hb_override';
		UPDATE account_entitlements SET override_max_bridges = 0, max_bridges = 0 WHERE user_id = 'hb_override_zero';`)
	if !testing.expect(t, ok, "seed accounts") do return conn, path, false
	// hb_active: three bridges, the third turned off by the old limit.
	// free_user and hb_canceled: two bridges, the second turned off by Free's one.
	// hb_two: a Hobbyist at the old cap with two enabled bridges.
	ok = exec(&conn, `INSERT INTO bridges (bridge_id, owner_user_id, created_at, updated_at, last_seen_at, plan_disabled_at) VALUES
		('hb_active_1', 'hb_active', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:03Z', ''),
		('hb_active_2', 'hb_active', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:02Z', ''),
		('hb_active_3', 'hb_active', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:01Z', '2026-12-01T00:00:00Z'),
		('free_user_1', 'free_user', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:02Z', ''),
		('free_user_2', 'free_user', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:01Z', '2026-12-01T00:00:00Z'),
		('hb_canceled_1', 'hb_canceled', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:02Z', ''),
		('hb_canceled_2', 'hb_canceled', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:01Z', '2026-12-01T00:00:00Z'),
		('hb_two_1', 'hb_two', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:02Z', ''),
		('hb_two_2', 'hb_two', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', '2027-01-01T10:00:01Z', '');`)
	if !testing.expect(t, ok, "seed bridges") do return conn, path, false
	return conn, path, true
}

hb3_scalar :: proc(conn: ^Conn, query: string) -> (string, bool) {
	view := Billing_Repo_SQLite{conn = conn^}
	return billing_scalar(&view, query)
}

// user=max_bridges:override for every seeded account, in user order.
hb3_snapshots :: proc(conn: ^Conn) -> string {
	value, _ := hb3_scalar(conn, "SELECT group_concat(user_id || '=' || max_bridges || ':' || COALESCE(override_max_bridges, 'null'), ',') FROM (SELECT user_id, max_bridges, override_max_bridges FROM account_entitlements ORDER BY user_id);")
	return value
}

hb3_enabled :: proc(conn: ^Conn, owner: string) -> string {
	value, _ := hb3_scalar(conn, fmt.tprintf("SELECT COALESCE(group_concat(bridge_id, ','), '') FROM (SELECT bridge_id FROM bridges WHERE owner_user_id = '%s' AND plan_disabled_at = '' AND revoked_at = '' ORDER BY bridge_id);", owner))
	return value
}

HB3_SNAPSHOTS_BEFORE :: "custom_plan=7:null,free_user=1:null,hb_active=2:null,hb_canceled=1:null,hb_custom_status=2:null,hb_expired=1:null,hb_grace=2:null,hb_override=5:5,hb_override_zero=0:0,hb_paused=1:null,hb_trialing=2:null,hb_two=2:null"
// Only effective-Hobbyist accounts without an override move from 2 to 3.
HB3_SNAPSHOTS_AFTER :: "custom_plan=7:null,free_user=1:null,hb_active=3:null,hb_canceled=1:null,hb_custom_status=3:null,hb_expired=1:null,hb_grace=3:null,hb_override=5:5,hb_override_zero=0:0,hb_paused=1:null,hb_trialing=3:null,hb_two=3:null"

@(test)
test_hobbyist_three_bridges_migration_recomputes_effective_hobbyist_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, ok := hb3_old_database(t, "hb3_migration")
	defer tmpl_remove_db(path)
	defer close(&conn)
	if !ok do return
	testing.expect_value(t, hb3_snapshots(&conn), HB3_SNAPSHOTS_BEFORE)
	other_plans_before, _ := hb3_scalar(&conn, "SELECT group_concat(plan_id || '=' || max_bridges, ',') FROM (SELECT plan_id, max_bridges FROM billing_plans WHERE plan_id != 'hobbyist' ORDER BY plan_id);")
	migrated, err := run_migrations(&conn, "/nonexistent/hb3-migrations")
	if !testing.expect(t, migrated && err.code == .None, err.message) do return
	testing.expect(t, migration_applied(&conn, HB3_MIGRATION))
	// The plan row: Hobbyist 3; Free, custom and every other plan unchanged.
	hobbyist, _ := hb3_scalar(&conn, "SELECT max_bridges FROM billing_plans WHERE plan_id = 'hobbyist';")
	testing.expect_value(t, hobbyist, "3")
	free_plan, _ := hb3_scalar(&conn, "SELECT max_bridges FROM billing_plans WHERE plan_id = 'free';")
	testing.expect_value(t, free_plan, "1")
	other_plans_after, _ := hb3_scalar(&conn, "SELECT group_concat(plan_id || '=' || max_bridges, ',') FROM (SELECT plan_id, max_bridges FROM billing_plans WHERE plan_id != 'hobbyist' ORDER BY plan_id);")
	testing.expect_value(t, other_plans_after, other_plans_before)
	// Stored snapshots: effective Hobbyist (active, trialing, custom status, past_due
	// in grace) -> 3; overrides (5 and 0), Free, custom plan, canceled, paused and
	// past_due out of grace unchanged. Override metadata survives.
	testing.expect_value(t, hb3_snapshots(&conn), HB3_SNAPSHOTS_AFTER)
	reason, _ := hb3_scalar(&conn, "SELECT override_reason || ':' || override_updated_by FROM account_entitlements WHERE user_id = 'hb_override';")
	testing.expect_value(t, reason, "agreement:operator")
	// The migration changes data only, never bridges.
	testing.expect_value(t, hb3_enabled(&conn, "hb_active"), "hb_active_1,hb_active_2")

	// Reads agree with the snapshots.
	impl: Billing_Repo_SQLite
	repo, repo_err := new_billing_repository(&impl, path, "sandbox", "pri_hobbyist", true)
	if !testing.expect_value(t, repo_err.code, domain.Error_Code.None) do return
	defer close_billing_repository(&impl)
	expected := [][2]string{{"hb_active", "3"}, {"hb_trialing", "3"}, {"hb_grace", "3"}, {"hb_custom_status", "3"}, {"hb_two", "3"},
		{"hb_expired", "1"}, {"hb_canceled", "1"}, {"hb_paused", "1"}, {"free_user", "1"},
		{"hb_override", "5"}, {"hb_override_zero", "0"}, {"custom_plan", "7"}}
	for pair in expected {
		account, get_err := repo.get_account(repo.ctx, pair[0], HB3_NOW)
		testing.expect_value(t, get_err.code, domain.Error_Code.None)
		testing.expectf(t, fmt.tprint(account.entitlements.max_bridges) == pair[1], "%s reads max_bridges %d, want %s", pair[0], account.entitlements.max_bridges, pair[1])
	}
	plans, plans_err := repo.list_plans(repo.ctx)
	testing.expect_value(t, plans_err.code, domain.Error_Code.None)
	saw_hobbyist := false
	for plan in plans {
		if plan.plan_id != "hobbyist" do continue
		saw_hobbyist = true
		testing.expect_value(t, plan.entitlements.max_bridges, 3)
	}
	testing.expect(t, saw_hobbyist)
	// New accounts still start on Free (one bridge).
	testing.expect(t, exec(&conn, "INSERT INTO users VALUES ('fresh', 'fresh', 'Fresh', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');"))
	fresh, _ := hb3_scalar(&conn, "SELECT max_bridges FROM account_entitlements WHERE user_id = 'fresh';")
	testing.expect_value(t, fresh, "1")
}

// Restart safety: a re-run is a no-op, and a crash between the migration's COMMIT
// and its ledger row re-applies it without error and with the same result.
@(test)
test_hobbyist_three_bridges_migration_rerun_and_ledger_recovery :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, ok := hb3_old_database(t, "hb3_rerun")
	defer tmpl_remove_db(path)
	defer close(&conn)
	if !ok do return
	migrated, err := run_migrations(&conn, "/nonexistent/hb3-migrations")
	if !testing.expect(t, migrated && err.code == .None, err.message) do return
	ledger, _ := hb3_scalar(&conn, "SELECT count(*) FROM schema_migrations;")
	migrated, err = run_migrations(&conn, "/nonexistent/hb3-migrations")
	testing.expect(t, migrated && err.code == .None, err.message)
	again_ledger, _ := hb3_scalar(&conn, "SELECT count(*) FROM schema_migrations;")
	testing.expect_value(t, again_ledger, ledger)
	testing.expect_value(t, hb3_snapshots(&conn), HB3_SNAPSHOTS_AFTER)
	testing.expect(t, exec(&conn, fmt.tprintf("DELETE FROM schema_migrations WHERE version = '%s';", HB3_MIGRATION)))
	migrated, err = run_migrations(&conn, "/nonexistent/hb3-migrations")
	testing.expect(t, migrated && err.code == .None, err.message)
	testing.expect(t, migration_applied(&conn, HB3_MIGRATION))
	testing.expect_value(t, hb3_snapshots(&conn), HB3_SNAPSHOTS_AFTER)
	hobbyist, _ := hb3_scalar(&conn, "SELECT max_bridges FROM billing_plans WHERE plan_id = 'hobbyist';")
	testing.expect_value(t, hobbyist, "3")
}

hb3_bridge :: proc(bridge_id, owner: string) -> domain.Bridge {
	return domain.Bridge{bridge_id = bridge_id, owner_user_id = domain.User_ID(owner), label = bridge_id, machine_hostname = "box",
		capabilities_json = "{}", status = .Online, created_at = HB3_SEEN, updated_at = HB3_SEEN, last_seen_at = HB3_SEEN}
}

hb3_max_bridges :: proc(t: ^testing.T, repo: iface.Billing_Repository, user: string) -> int {
	account, err := repo.get_account(repo.ctx, user, HB3_NOW)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	return account.entitlements.max_bridges
}

hb3_reconcile :: proc(t: ^testing.T, bridges: ^iface.Bridge_Repository, billing: iface.Billing_Repository, user: string) {
	err := bridges.reconcile_plan(bridges.ctx, domain.User_ID(user), hb3_max_bridges(t, billing, user), HB3_NOW, hb3_rank)
	testing.expect_value(t, err.code, domain.Error_Code.None)
}

// Same retention rule as bridge_service.bridge_plan_before (enabled first, then
// most recently seen); this package cannot import the service.
hb3_rank :: proc(a, b: domain.Bridge) -> bool {
	if (a.plan_disabled_at == "") != (b.plan_disabled_at == "") do return a.plan_disabled_at == ""
	if a.last_seen_at != b.last_seen_at do return a.last_seen_at > b.last_seen_at
	return a.bridge_id < b.bridge_id
}

// After the migration the plan reconcile gives a Hobbyist the bridge the old
// limit turned off (no re-enrolment); admission accepts a third bridge and
// refuses a fourth; Free -> Hobbyist re-enables, Hobbyist -> Free disables to one.
@(test)
test_hobbyist_three_bridges_reconcile_admission_and_transitions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, ok := hb3_old_database(t, "hb3_reconcile")
	defer tmpl_remove_db(path)
	defer close(&conn)
	if !ok do return
	migrated, err := run_migrations(&conn, "/nonexistent/hb3-migrations")
	if !testing.expect(t, migrated && err.code == .None, err.message) do return
	bridge_impl := Bridge_Repo_SQLite{conn = &conn}
	bridges := new_bridge_repository(&bridge_impl, &conn)
	billing_impl: Billing_Repo_SQLite
	billing, billing_err := new_billing_repository(&billing_impl, path, "sandbox", "pri_hobbyist", true)
	if !testing.expect_value(t, billing_err.code, domain.Error_Code.None) do return
	defer close_billing_repository(&billing_impl)

	// Re-enable: the third bridge comes back; Free and lapsed stay at one.
	for user in ([]string{"hb_active", "free_user", "hb_canceled", "hb_two"}) do hb3_reconcile(t, &bridges, billing, user)
	testing.expect_value(t, hb3_enabled(&conn, "hb_active"), "hb_active_1,hb_active_2,hb_active_3")
	testing.expect_value(t, hb3_enabled(&conn, "free_user"), "free_user_1")
	testing.expect_value(t, hb3_enabled(&conn, "hb_canceled"), "hb_canceled_1")
	testing.expect_value(t, hb3_enabled(&conn, "hb_two"), "hb_two_1,hb_two_2")

	// Admission: hb_two's third bridge is accepted, its fourth refused with the plan limit.
	third, third_ok, third_err := iface.bridge_create_limited_with_sunset(&bridges, hb3_bridge("hb_two_3", "hb_two"), hb3_max_bridges(t, billing, "hb_two"), {})
	testing.expect(t, third_ok, third_err.message)
	if third_ok do domain.bridge_destroy(&third)
	_, fourth_ok, fourth_err := iface.bridge_create_limited_with_sunset(&bridges, hb3_bridge("hb_two_4", "hb_two"), hb3_max_bridges(t, billing, "hb_two"), {})
	testing.expect(t, !fourth_ok)
	testing.expect_value(t, fourth_err.code, domain.Error_Code.Plan_Limit_Reached)
	testing.expectf(t, strings.contains(fourth_err.message, "max_bridges: 3 allowed, 3 current"), "fourth refusal: %s", fourth_err.message)
	testing.expectf(t, strings.contains(fourth_err.details_json, `"allowed":3`) && strings.contains(fourth_err.details_json, `"current":3`), "details: %s", fourth_err.details_json)
	// hb_active is full too.
	_, full_ok, full_err := iface.bridge_create_limited_with_sunset(&bridges, hb3_bridge("hb_active_4", "hb_active"), hb3_max_bridges(t, billing, "hb_active"), {})
	testing.expect(t, !full_ok)
	testing.expect_value(t, full_err.code, domain.Error_Code.Plan_Limit_Reached)

	// Downgrade Hobbyist -> Free: disabled down to one, the most recently seen kept.
	testing.expect(t, exec(&conn, "UPDATE account_billing SET status = 'canceled' WHERE user_id = 'hb_active';"))
	testing.expect_value(t, hb3_max_bridges(t, billing, "hb_active"), 1)
	hb3_reconcile(t, &bridges, billing, "hb_active")
	testing.expect_value(t, hb3_enabled(&conn, "hb_active"), "hb_active_1")
	// Back on Hobbyist: all three again, no re-enrolment.
	testing.expect(t, exec(&conn, "UPDATE account_billing SET status = 'active' WHERE user_id = 'hb_active';"))
	hb3_reconcile(t, &bridges, billing, "hb_active")
	testing.expect_value(t, hb3_enabled(&conn, "hb_active"), "hb_active_1,hb_active_2,hb_active_3")

	// Upgrade Free -> Hobbyist: the turned-off bridge returns, and a third is admitted.
	testing.expect(t, exec(&conn, "UPDATE account_billing SET plan_id = 'hobbyist', status = 'active' WHERE user_id = 'free_user';"))
	testing.expect_value(t, hb3_max_bridges(t, billing, "free_user"), 3)
	hb3_reconcile(t, &bridges, billing, "free_user")
	testing.expect_value(t, hb3_enabled(&conn, "free_user"), "free_user_1,free_user_2")
	upgraded, upgraded_ok, upgraded_err := iface.bridge_create_limited_with_sunset(&bridges, hb3_bridge("free_user_3", "free_user"), hb3_max_bridges(t, billing, "free_user"), {})
	testing.expect(t, upgraded_ok, upgraded_err.message)
	if upgraded_ok do domain.bridge_destroy(&upgraded)

	// Past-due: inside grace keeps three, after grace falls back to one.
	testing.expect(t, exec(&conn, "UPDATE account_billing SET status = 'past_due', grace_until = '2027-01-02T11:00:00Z' WHERE user_id = 'hb_active';"))
	testing.expect_value(t, hb3_max_bridges(t, billing, "hb_active"), 3)
	testing.expect(t, exec(&conn, "UPDATE account_billing SET grace_until = '2027-01-02T09:00:00Z' WHERE user_id = 'hb_active';"))
	testing.expect_value(t, hb3_max_bridges(t, billing, "hb_active"), 1)
}
