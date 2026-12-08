package sqlite

import "core:testing"
import contracts "odin_test:contracts"

@(private = "file")
telemetry_test_count :: proc(t: ^testing.T, conn: ^Conn, query: cstring) -> i64 {
	stmt: sqlite3_stmt
	if !testing.expect_value(t, sqlite3_prepare_v2(conn.db, query, -1, &stmt, nil), SQLITE_OK) do return -1
	defer sqlite3_finalize(stmt)
	if !testing.expect_value(t, sqlite3_step(stmt), SQLITE_ROW) do return -1
	return sqlite3_column_int64(stmt, 0)
}

@(test)
test_telemetry_rollup_consent_rate_retention :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	store := telemetry_create_store(&conn)
	testing.expect(t, exec(&conn, `
	  INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES
	    ('fresh','owner','2026-01-01','2026-01-01'),
	    ('second','owner','2026-01-01','2026-01-01'),
	    ('other','other','2026-01-01','2026-01-01');
	`), "seed isolated bridges")
	testing.expect(t, !table_column_exists(&conn, "bridges", "telemetry_enabled"), "no per-bridge override column")
	rows :: `[{"metric":"recall.query_count","count":2,"sum":2,"min":1,"max":1},{"metric":"resource.rss_bytes","count":3,"sum":60,"min":10,"max":30}]`
	day :: i64(86_400_000)
	start :: 10 * day
	newer :: start + contracts.BRIDGE_TELEMETRY_WINDOW_MS
	enabled, lookup_ok := store.get_default(store.ctx, "owner")
	testing.expect(t, lookup_ok && !enabled, "missing preference is off")
	testing.expect(t, !store.ingest(store.ctx, "fresh", start, rows), "gate off: nothing stored")
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 0)
	testing.expect(t, store.set_default(store.ctx, "owner", true))
	// ingest reports a newly stored window: duplicates and gated bridges are false.
	// The switch is per account: every bridge of 'owner' is on, 'other' stays off.
	for bridge, i in ([]string{"fresh", "fresh", "second", "other"}) {
		testing.expectf(t, store.ingest(store.ctx, bridge, start, rows) == (i == 0 || i == 2), "ingest %d (%s)", i, bridge)
	}
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 4)
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT sum FROM metric_rollup WHERE bridge_id='fresh' AND metric='resource.rss_bytes'"), 60)
	recall, read_ok := store.recall(store.ctx, "owner", "fresh", start)
	testing.expect(t, read_ok && len(recall) == 1)
	foreign_rows, foreign_ok := store.recall(store.ctx, "other", "fresh", start)
	testing.expect(t, foreign_ok && len(foreign_rows) == 0, "another owner cannot read the bridge")
	// Another owner turning their switch on then off touches nothing of 'owner'.
	testing.expect(t, store.set_default(store.ctx, "other", true))
	testing.expect(t, store.set_default(store.ctx, "other", false))
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 4)
	// Off purges every bridge of the owner.
	testing.expect(t, store.set_default(store.ctx, "owner", false))
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 0)
	testing.expect(t, !store.ingest(store.ctx, "second", newer, rows), "switch off: nothing stored")
	testing.expect(t, store.set_default(store.ctx, "owner", true))
	testing.expect(t, !store.ingest(store.ctx, "fresh", start, rows), "the old receipt still fences this window")
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup WHERE bridge_id='fresh'"), 0)
	testing.expect(t, store.ingest(store.ctx, "fresh", newer, rows))
	testing.expect(t, store.ingest(store.ctx, "second", newer, rows))
	testing.expect(t, store.ingest(store.ctx, "fresh", start - contracts.BRIDGE_TELEMETRY_WINDOW_MS, rows), "an older window is still accepted")
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 6)
	// 90-day retention drops windows older than the cutoff.
	testing.expect(t, telemetry_prune(&conn, newer + contracts.BRIDGE_TELEMETRY_RETENTION_MS))
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 4)
	// Revocation still purges that one bridge.
	testing.expect(t, exec(&conn, "UPDATE bridges SET status='revoked' WHERE bridge_id='second'"))
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 2)
	testing.expect(t, !store.ingest(store.ctx, "second", newer + contracts.BRIDGE_TELEMETRY_WINDOW_MS, rows), "revoked bridge stores nothing")
}

@(test)
test_uptime_transitions_without_telemetry :: proc(t: ^testing.T) {
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	testing.expect(t, exec(&conn, `
	  INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES ('brg_test','owner','2026-01-01','2026-01-01');
	  UPDATE bridges SET status='online' WHERE bridge_id='brg_test';
	  UPDATE bridges SET status='online' WHERE bridge_id='brg_test';
	  UPDATE bridges SET status='offline' WHERE bridge_id='brg_test';
	`))
	store := telemetry_create_store(&conn)
	rows, read_ok := store.uptime(store.ctx, "owner", "brg_test", 0)
	if !testing.expect(t, read_ok && len(rows) == 2) do return
	testing.expect(t, rows[0].online && !rows[1].online)
	testing.expect_value(t, telemetry_test_count(t, &conn, "SELECT COUNT(*) FROM metric_rollup"), 0)
}
