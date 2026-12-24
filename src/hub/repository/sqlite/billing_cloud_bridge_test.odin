package sqlite

import "core:testing"
import domain "odin_test:hub/domain"

// The cloud bridge is a Hobbyist feature: cloud_bridge_001_hobbyist.sql adds
// billing_plans.cloud_bridge_enabled (1 on every plan but free) and
// account_entitlements.override_cloud_bridge_enabled (NULL/0/1). The effective
// value is the override when set, else the entitled plan's value, so a lapsed
// subscription falls back to free and loses it, and re-subscribing restores it.
@(test)
test_cloud_bridge_entitlement_migration_plans_and_overrides :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "cloud_bridge_entitlement")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	before, before_err := run_migrations(&conn, "/nonexistent/billing-migrations", stop_before = "cloud_bridge_001_hobbyist.sql")
	if !testing.expect(t, before && before_err.code == .None, before_err.message) do return
	testing.expect(t, !table_column_exists(&conn, "billing_plans", "cloud_bridge_enabled"))
	// A Hobbyist and a free account, created before the migration.
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');
		UPDATE account_billing SET plan_id = 'hobbyist', status = 'active', subscription_id = 'sub_alice' WHERE user_id = 'alice';`))
	migrated, migration_err := run_migrations(&conn, "/nonexistent/billing-migrations")
	if !testing.expect(t, migrated && migration_err.code == .None, migration_err.message) do return
	testing.expect(t, migration_applied(&conn, "cloud_bridge_001_hobbyist.sql"))

	impl: Billing_Repo_SQLite
	repo, err := new_billing_repository(&impl, path, "sandbox", "pri_hobbyist", true)
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	defer close_billing_repository(&impl)
	plans, plans_err := repo.list_plans(repo.ctx)
	testing.expect_value(t, plans_err.code, domain.Error_Code.None)
	saw_free, saw_paid := false, false
	for plan in plans {
		if plan.plan_id == "free" {
			saw_free = true
			testing.expect(t, !plan.entitlements.cloud_bridge_enabled, "free has no cloud bridge")
		} else {
			saw_paid = true
			testing.expectf(t, plan.entitlements.cloud_bridge_enabled, "%s includes the cloud bridge", plan.plan_id)
		}
	}
	testing.expect(t, saw_free && saw_paid)
	// The snapshot rows of existing accounts follow their plan.
	existing, _ := billing_scalar(&impl, "SELECT group_concat(user_id || '=' || cloud_bridge_enabled, ',') FROM (SELECT user_id, cloud_bridge_enabled FROM account_entitlements ORDER BY user_id);")
	testing.expect_value(t, existing, "alice=1,bob=0")

	now := "2026-10-10T10:00:00Z"
	hobbyist, _ := repo.get_account(repo.ctx, "alice", now)
	testing.expect(t, hobbyist.entitlements.cloud_bridge_enabled)
	free, _ := repo.get_account(repo.ctx, "bob", now)
	testing.expect(t, !free.entitlements.cloud_bridge_enabled)

	// Downgrade: a cancelled subscription resolves to free and loses it...
	testing.expect(t, exec(&conn, "UPDATE account_billing SET status = 'canceled' WHERE user_id = 'alice';"))
	lapsed, _ := repo.get_account(repo.ctx, "alice", now)
	testing.expect(t, !lapsed.entitlements.cloud_bridge_enabled)
	testing.expect(t, billing_refresh_parameters(&impl, "alice", now))
	lapsed_snapshot, _ := billing_scalar(&impl, "SELECT cloud_bridge_enabled FROM account_entitlements WHERE user_id = 'alice';")
	testing.expect_value(t, lapsed_snapshot, "0")
	// ...and re-subscribing restores it.
	testing.expect(t, exec(&conn, "UPDATE account_billing SET status = 'active' WHERE user_id = 'alice';"))
	back, _ := repo.get_account(repo.ctx, "alice", now)
	testing.expect(t, back.entitlements.cloud_bridge_enabled)

	// New accounts start on free: no cloud bridge.
	testing.expect(t, exec(&conn, "INSERT INTO users VALUES ('fresh', 'fresh', 'Fresh', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');"))
	fresh, _ := billing_scalar(&impl, "SELECT whatsapp_enabled || ':' || cloud_bridge_enabled || ':' || COALESCE(override_cloud_bridge_enabled, 'null') FROM account_entitlements WHERE user_id = 'fresh';")
	testing.expect_value(t, fresh, "0:0:null")

	// An operator grant (override 1) wins over the free plan; override 0 wins over Hobbyist.
	testing.expect(t, exec(&conn, "UPDATE account_entitlements SET override_cloud_bridge_enabled = 1 WHERE user_id = 'bob';"))
	granted, _ := repo.get_account(repo.ctx, "bob", now)
	testing.expect(t, granted.entitlements.cloud_bridge_enabled)
	testing.expect(t, exec(&conn, "UPDATE account_entitlements SET override_cloud_bridge_enabled = 0 WHERE user_id = 'alice';"))
	denied, _ := repo.get_account(repo.ctx, "alice", now)
	testing.expect(t, !denied.entitlements.cloud_bridge_enabled)
	// Only NULL/0/1 are accepted.
	testing.expect(t, !exec(&conn, "UPDATE account_entitlements SET override_cloud_bridge_enabled = 2 WHERE user_id = 'alice';"))
	testing.expect(t, !exec(&conn, "UPDATE billing_plans SET cloud_bridge_enabled = 2 WHERE plan_id = 'free';"))
}

// A crash between the migration's COMMIT and its ledger row is recovered on restart.
@(test)
test_cloud_bridge_entitlement_migration_ledger_recovery :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version = 'cloud_bridge_001_hobbyist.sql';"))
	migrated, err = run_migrations(&conn)
	testing.expect(t, migrated, err.message)
	testing.expect(t, migration_applied(&conn, "cloud_bridge_001_hobbyist.sql"))
}
