package sqlite

import "core:testing"

@(private = "file")
telemetry_global_count :: proc(t: ^testing.T, conn: ^Conn, query: cstring) -> i64 {
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil), SQLITE_OK) do return -1
	defer sqlite3_finalize(stmt)
	if !testing.expect_value(t, sqlite3_step(stmt), SQLITE_ROW) do return -1
	return sqlite3_column_int64(stmt, 0)
}

// 360 drops the per-bridge override on a database that used it: the column and
// every trigger that referenced it go, consent never widens to a bridge its
// owner turned off, and rollups kept without the account switch are purged.
@(test)
test_bridge_telemetry_global_migration_360 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	name :: "360_bridge_telemetry_global.sql"

	fresh, fresh_open, _ := open(":memory:")
	if !testing.expect(t, fresh_open) do return
	defer close(&fresh)
	migrated, err := run_migrations(&fresh)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, !table_column_exists(&fresh, "bridges", "telemetry_enabled"))
	testing.expect_value(t, telemetry_global_count(t, &fresh, "SELECT COUNT(*) FROM schema_migrations WHERE version='360_bridge_telemetry_global.sql'"), 1)
	testing.expect_value(t, telemetry_global_count(t, &fresh, "SELECT COUNT(*) FROM telemetry_account_default"), 0)

	old, old_open, _ := open(":memory:")
	if !testing.expect(t, old_open) do return
	defer close(&old)
	migrated, err = run_migrations(&old, stop_before = name)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, table_column_exists(&old, "bridges", "telemetry_enabled"))
	// keep:  account on, bridges inherit -> stays on, rollups kept.
	// veto:  account on, one bridge 'disabled' -> switched off, rollups purged.
	// solo:  account off, one bridge 'enabled' -> off, its rollups purged.
	// none:  no account row -> off.
	testing.expect(t, exec(&old, `
	  INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at,status,telemetry_enabled) VALUES
	    ('k1','keep','2026-01-01','2026-01-01','online','inherit'),
	    ('k2','keep','2026-01-01','2026-01-01','offline','enabled'),
	    ('kr','keep','2026-01-01','2026-01-01','revoked','disabled'),
	    ('v1','veto','2026-01-01','2026-01-01','online','inherit'),
	    ('v2','veto','2026-01-01','2026-01-01','online','disabled'),
	    ('s1','solo','2026-01-01','2026-01-01','online','enabled'),
	    ('n1','none','2026-01-01','2026-01-01','online','enabled');
	  INSERT INTO telemetry_account_default(owner_user_id,enabled) VALUES ('keep',1),('veto',1),('solo',0);
	  INSERT INTO metric_rollup(owner_user_id,bridge_id,metric,window_start_ms,count,sum,min,max) VALUES
	    ('keep','k1','recall.query_count',0,1,1,1,1),
	    ('keep','k2','recall.query_count',0,1,1,1,1),
	    ('veto','v1','recall.query_count',0,1,1,1,1),
	    ('solo','s1','recall.query_count',0,1,1,1,1),
	    ('none','n1','recall.query_count',0,1,1,1,1);
	`), "seed pre-360 per-bridge overrides")
	migrated, err = run_migrations(&old)
	if !testing.expect(t, migrated, err.message) do return
	migrated, err = run_migrations(&old) // ledger + idempotency guard
	testing.expect(t, migrated, err.message)
	testing.expect(t, !table_column_exists(&old, "bridges", "telemetry_enabled"), "override column dropped")
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM bridges"), 7)
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT enabled FROM telemetry_account_default WHERE owner_user_id='keep'"), 1)
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT enabled FROM telemetry_account_default WHERE owner_user_id='veto'"), 0)
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM metric_rollup WHERE owner_user_id='keep'"), 2)
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM metric_rollup WHERE owner_user_id<>'keep'"), 0)
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND sql LIKE '%telemetry_enabled%'"), 0)

	// The recreated triggers: the switch gates intake, off purges, revoke purges.
	store := telemetry_create_store(&old)
	rows :: `[{"metric":"recall.query_count","count":1,"sum":1,"min":1,"max":1}]`
	testing.expect(t, store.ingest(store.ctx, "k1", 1_800_000, rows))
	testing.expect(t, !store.ingest(store.ctx, "v1", 1_800_000, rows), "veto owner is off")
	testing.expect(t, !store.ingest(store.ctx, "n1", 1_800_000, rows), "no row is off")
	testing.expect(t, exec(&old, "UPDATE bridges SET status='revoked' WHERE bridge_id='k2'"))
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM metric_rollup WHERE bridge_id='k2'"), 0)
	testing.expect(t, store.set_default(store.ctx, "keep", false))
	testing.expect_value(t, telemetry_global_count(t, &old, "SELECT COUNT(*) FROM metric_rollup"), 0)

	testing.expect_value(t, migration_sql(name, ""), migration_sql(name, "src/hub/repository/sqlite/migrations"))
}
