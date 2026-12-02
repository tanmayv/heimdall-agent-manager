package sqlite

import "core:testing"
import domain "odin_test:hub/domain"

// Budgets Q1: migration budgets_001_quota_tables.sql adds plan_quotas and
// account_quota_overrides; list_quota_rows returns the rows that apply to one
// account (its overrides, its effective plan's rows when asked, and '*').
@(test)
test_quota_tables_migration_and_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "budget_quota_rows")
	if !opened do return
	defer tmpl_remove_db(path)
	defer close(&conn)
	migrated, migration_err := run_migrations(&conn, "/nonexistent/budget-migrations")
	if !testing.expect(t, migrated && migration_err.code == .None, migration_err.message) do return
	testing.expect(t, migration_applied(&conn, "budgets_001_quota_tables.sql"))
	testing.expect(t, exec(&conn, `INSERT INTO users VALUES ('alice', 'alice', 'Alice', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');
		INSERT INTO users VALUES ('bob', 'bob', 'Bob', '', 'active', '2026-10-10T10:00:00Z', '2026-10-10T10:00:00Z');`))
	// Values must be JSON objects; an override needs a billing account.
	testing.expect(t, !exec(&conn, `INSERT INTO plan_quotas VALUES ('*', 'ws.user', '{"max":');`))
	testing.expect(t, !exec(&conn, `INSERT INTO plan_quotas VALUES ('*', 'ws.user', '[1]');`))
	testing.expect(t, exec(&conn, `INSERT INTO plan_quotas VALUES ('*', 'ws.user', '{"max":6}'), ('*', 'http.user.write', '{"mode":"enforce"}'), ('hobbyist', 'ws.user', '{"max":10}');
		INSERT INTO account_quota_overrides (user_id, resource, value_json, reason, updated_by, updated_at)
			VALUES ('alice', 'ws.user', '{"max":12}', 'Agreed custom allowance', 'operator', '2026-12-03T00:00:00Z');`))

	impl: Billing_Repo_SQLite
	repo, err := new_billing_repository(&impl, path, "sandbox", "pri_hobbyist", true)
	if !testing.expect_value(t, err.code, domain.Error_Code.None) do return
	defer close_billing_repository(&impl)

	count :: proc(rows: []domain.Quota_Row, source: domain.Quota_Source, resource, value: string) -> int {
		n := 0
		for row in rows do if row.source == source && row.resource == resource && row.value_json == value do n += 1
		return n
	}
	// Alice on Free: her override, the seeded Free rows, the '*' rows.
	rows, rows_err := repo.list_quota_rows(repo.ctx, "alice", "free")
	testing.expect_value(t, rows_err.code, domain.Error_Code.None)
	testing.expect_value(t, count(rows, .Override, "ws.user", `{"max":12}`), 1)
	testing.expect_value(t, count(rows, .Plan, "ws.user", `{"max":4}`), 1) // seeded by the migration
	testing.expect_value(t, count(rows, .Hub, "ws.user", `{"max":6}`), 1)
	testing.expect_value(t, count(rows, .Hub, "http.user.write", `{"mode":"enforce"}`), 1)
	testing.expect_value(t, count(rows, .Plan, "ws.user", `{"max":10}`), 0) // another plan's row
	seeded := 0
	for row in rows do if row.source == .Plan do seeded += 1
	testing.expect_value(t, seeded, 16) // 14 from budgets_001, 2 storage rows from budgets_002
	// Bob on Hobbyist: no overrides, Hobbyist rows (his and the two storage
	// rows from budgets_002), '*' rows.
	rows, _ = repo.list_quota_rows(repo.ctx, "bob", "hobbyist")
	testing.expect_value(t, len(rows), 5)
	testing.expect_value(t, count(rows, .Plan, "ws.user", `{"max":10}`), 1)
	// Plan limits off: no plan rows at all.
	rows, _ = repo.list_quota_rows(repo.ctx, "alice", "")
	testing.expect_value(t, len(rows), 3)
	testing.expect_value(t, count(rows, .Override, "ws.user", `{"max":12}`), 1)
}
