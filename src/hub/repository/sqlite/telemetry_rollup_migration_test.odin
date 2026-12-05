package sqlite

import "core:testing"

@(private = "file")
telemetry_migration_count :: proc(t: ^testing.T, conn: ^Conn, query: cstring) -> i64 {
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil), SQLITE_OK) do return -1
	defer sqlite3_finalize(stmt)
	if !testing.expect_value(t, sqlite3_step(stmt), SQLITE_ROW) do return -1
	return sqlite3_column_int64(stmt, 0)
}

// 331 follows the v0.5.123 release migration 330 and applies both on a fresh
// database and on one whose ledger already ends at 330.
@(test)
test_bridge_telemetry_rollup_migration_331_fresh_and_upgrade :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	name :: "331_bridge_telemetry_rollup.sql"
	release :: "330_extension_version_sync_0_5_123.sql"

	fresh, fresh_open, _ := open(":memory:")
	if !testing.expect(t, fresh_open) do return
	defer close(&fresh)
	migrated, err := run_migrations(&fresh)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, sqlite_object_exists(&fresh, "metric_rollup"))
	testing.expect(t, sqlite_object_exists(&fresh, "bridge_uptime_transition"))
	testing.expect_value(t, telemetry_migration_count(t, &fresh, "SELECT COUNT(*) FROM schema_migrations WHERE version IN ('330_extension_version_sync_0_5_123.sql','331_bridge_telemetry_rollup.sql')"), 2)
	testing.expect_value(t, telemetry_migration_count(t, &fresh, "SELECT COUNT(*) FROM telemetry_account_default"), 0)

	// v0.5.123-shaped: everything through the release migration, nothing of 331.
	old, old_open, _ := open(":memory:")
	if !testing.expect(t, old_open) do return
	defer close(&old)
	migrated, err = run_migrations(&old, stop_before = name)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect_value(t, telemetry_migration_count(t, &old, "SELECT COUNT(*) FROM schema_migrations WHERE version='330_extension_version_sync_0_5_123.sql'"), 1)
	testing.expect(t, !sqlite_object_exists(&old, "metric_rollup"))
	testing.expect(t, exec(&old, `
	  INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at,status,telemetry_enabled) VALUES
	    ('up','owner','2026-01-01','2026-01-01','online','inherit'),
	    ('down','owner','2026-01-01','2026-01-01','offline','enabled');
	`), "seed pre-331 bridges")
	migrated, err = run_migrations(&old)
	if !testing.expect(t, migrated, err.message) do return
	migrated, err = run_migrations(&old) // ledger + idempotency guard
	testing.expect(t, migrated, err.message)
	testing.expect(t, sqlite_object_exists(&old, "metric_rollup"))
	testing.expect_value(t, telemetry_migration_count(t, &old, "SELECT COUNT(*) FROM schema_migrations WHERE version='331_bridge_telemetry_rollup.sql'"), 1)
	// Existing accounts stay off; only the online bridge seeds an uptime row.
	testing.expect_value(t, telemetry_migration_count(t, &old, "SELECT COUNT(*) FROM telemetry_account_default"), 0)
	testing.expect_value(t, telemetry_migration_count(t, &old, "SELECT COUNT(*) FROM bridge_uptime_transition WHERE bridge_id='up' AND online=1"), 1)
	testing.expect_value(t, telemetry_migration_count(t, &old, "SELECT COUNT(*) FROM bridge_uptime_transition WHERE bridge_id='down'"), 0)

	testing.expect_value(t, migration_sql(name, ""), migration_sql(name, "src/hub/repository/sqlite/migrations"))
	testing.expect_value(t, migration_sql(release, ""), migration_sql(release, "src/hub/repository/sqlite/migrations"))
}
