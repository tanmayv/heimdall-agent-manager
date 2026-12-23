#+private file
package sqlite

import "core:strings"
import "core:testing"

SCM_TABLES :: [6]string{"skills", "skill_revisions", "skill_installs", "skill_usage_events", "skill_usage_daily", "skill_deliveries"}
SCM_INDEXES :: [5]string{
	"idx_skill_revisions_blob",
	"idx_skill_installs_owner_scope",
	"idx_skill_usage_owner_skill",
	"idx_skill_usage_owner_agent",
	"idx_skill_deliveries_owner_skill",
}

scm_count :: proc(conn: ^Conn, query: string) -> i64 {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return -1
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -1
	return i64(sqlite3_column_int64(stmt, 0))
}

scm_expect_schema :: proc(t: ^testing.T, conn: ^Conn) {
	testing.expect(t, migration_applied(conn, "skills_001_catalog.sql"), "skills_001 recorded")
	testing.expect(t, migration_applied(conn, "skills_002_usage.sql"), "skills_002 recorded")
	for name in SCM_TABLES do testing.expectf(t, sqlite_object_exists(conn, name), "table %s exists", name)
	for name in SCM_INDEXES do testing.expectf(t, sqlite_object_exists(conn, name), "index %s exists", name)
}

SCM_SKILL :: `INSERT INTO skills(skill_id,owner_user_id,slug,source,created_at,updated_at) VALUES('skl_a','usr_a','release-checklist','user','t','t');`

@(test)
test_skill_catalog_migration_fresh_database_has_schema :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "skill_catalog_fresh")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)
	ok, err := run_migrations(&conn)
	if !testing.expect(t, ok, err.message) do return
	scm_expect_schema(t, &conn)
	// Re-running is a no-op on an up-to-date database.
	ok, err = run_migrations(&conn)
	testing.expect(t, ok, err.message)
	scm_expect_schema(t, &conn)
}

@(test)
test_skill_catalog_migration_upgrades_existing_database :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "skill_catalog_upgrade")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)
	ok, err := run_migrations(&conn, stop_before = "skills_001_catalog.sql")
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, migration_applied(&conn, "390_extension_version_sync_0_5_163.sql"), "database is at the pre-skills tail")
	testing.expect(t, !migration_applied(&conn, "skills_001_catalog.sql") && !sqlite_object_exists(&conn, "skills"), "no skill schema before the migration")
	// Pre-existing rows elsewhere are untouched by the upgrade.
	testing.expect(t, exec(&conn, `INSERT INTO schema_migrations(version) VALUES('zz_scm_marker');`))
	ok, err = run_migrations(&conn)
	if !testing.expect(t, ok, err.message) do return
	scm_expect_schema(t, &conn)
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM schema_migrations WHERE version='zz_scm_marker';`), i64(1))
}

@(test)
test_skill_catalog_migration_constraints_and_cascade :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "skill_catalog_constraints")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)
	ok, err := run_migrations(&conn)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, scm_count(&conn, "PRAGMA foreign_keys;"), i64(1))

	// skills: source, status and (owner, slug) uniqueness.
	testing.expect(t, exec(&conn, SCM_SKILL), "valid skill inserts")
	testing.expect(t, !exec(&conn, `INSERT INTO skills(skill_id,owner_user_id,slug,source,created_at,updated_at) VALUES('skl_b','usr_a','x','builtin','t','t');`), "bad source rejected")
	testing.expect(t, !exec(&conn, `INSERT INTO skills(skill_id,owner_user_id,slug,source,status,created_at,updated_at) VALUES('skl_b','usr_a','x','user','deleted','t','t');`), "bad status rejected")
	testing.expect(t, !exec(&conn, `INSERT INTO skills(skill_id,owner_user_id,slug,source,created_at,updated_at) VALUES('skl_b','usr_a','release-checklist','imported','t','t');`), "duplicate (owner, slug) rejected")
	testing.expect(t, exec(&conn, `INSERT INTO skills(skill_id,owner_user_id,slug,source,created_at,updated_at) VALUES('skl_c','usr_b','release-checklist','memory','t','t');`), "same slug for another owner allowed")
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skills WHERE skill_id='skl_a' AND status='active' AND current_revision=1;`), i64(1))

	// skill_revisions and skill_installs: scope_kind and foreign keys.
	testing.expect(t, exec(&conn, `INSERT INTO skill_revisions(skill_id,revision,body,blob_hash,created_at) VALUES('skl_a',1,'b','sha256:aa','t');`))
	testing.expect(t, exec(&conn, `INSERT INTO skill_revisions(skill_id,revision,body,blob_hash,created_at) VALUES('skl_a',2,'b2','sha256:bb','t');`))
	testing.expect(t, !exec(&conn, `INSERT INTO skill_revisions(skill_id,revision,body,blob_hash,created_at) VALUES('skl_a',2,'b3','sha256:cc','t');`), "duplicate revision rejected")
	testing.expect(t, !exec(&conn, `INSERT INTO skill_revisions(skill_id,revision,body,blob_hash,created_at) VALUES('skl_missing',1,'b','sha256:dd','t');`), "revision of unknown skill rejected")
	testing.expect(t, exec(&conn, `INSERT INTO skill_installs(install_id,owner_user_id,skill_id,scope_kind,created_at,updated_at) VALUES('ski_1','usr_a','skl_a','global','t','t');`))
	testing.expect(t, exec(&conn, `INSERT INTO skill_installs(install_id,owner_user_id,skill_id,scope_kind,scope_id,enabled,created_at,updated_at) VALUES('ski_2','usr_a','skl_a','agent','agt_1',0,'t','t');`))
	testing.expect(t, !exec(&conn, `INSERT INTO skill_installs(install_id,owner_user_id,skill_id,scope_kind,scope_id,created_at,updated_at) VALUES('ski_3','usr_a','skl_a','bridge','brg_1','t','t');`), "bad scope_kind rejected")
	testing.expect(t, !exec(&conn, `INSERT INTO skill_installs(install_id,owner_user_id,skill_id,scope_kind,scope_id,created_at,updated_at) VALUES('ski_4','usr_a','skl_a','agent','agt_1','t','t');`), "duplicate install scope rejected")
	testing.expect_value(t, scm_count(&conn, `SELECT enabled + pinned_revision FROM skill_installs WHERE install_id='ski_1';`), i64(1))

	// Deleting a skill cascades to its revisions and installs only.
	testing.expect(t, exec(&conn, `INSERT INTO skill_installs(install_id,owner_user_id,skill_id,scope_kind,created_at,updated_at) VALUES('ski_5','usr_b','skl_c','global','t','t');`))
	testing.expect(t, exec(&conn, `DELETE FROM skills WHERE skill_id='skl_a';`))
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skill_revisions WHERE skill_id='skl_a';`), i64(0))
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skill_installs WHERE skill_id='skl_a';`), i64(0))
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skill_installs WHERE skill_id='skl_c';`), i64(1))

	// skill_usage_events: skill_kind, signal and event_id idempotency.
	EV :: `INSERT INTO skill_usage_events(event_id,owner_user_id,skill_kind,skill_ref,instance_id,bridge_id,provider,signal,occurred_at) VALUES(`
	testing.expect(t, exec(&conn, EV + `'ev_1','usr_a','catalog','skl_c','inst_1','brg_1','claude','skill_tool','t');`))
	testing.expect(t, !exec(&conn, EV + `'ev_2','usr_a','plugin','x','inst_1','brg_1','claude','skill_tool','t');`), "bad skill_kind rejected")
	testing.expect(t, !exec(&conn, EV + `'ev_3','usr_a','builtin','x','inst_1','brg_1','claude','hook','t');`), "bad signal rejected")
	testing.expect(t, !exec(&conn, EV + `'ev_1','usr_a','memory','mem_1','inst_1','brg_1','codex','file_read','t');`), "duplicate event_id rejected")
	testing.expect(t, exec(&conn, `INSERT OR IGNORE INTO skill_usage_events(event_id,owner_user_id,skill_kind,skill_ref,instance_id,bridge_id,provider,signal,occurred_at) VALUES('ev_1','usr_a','memory','mem_1','inst_1','brg_1','codex','file_read','t');`))
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skill_usage_events;`), i64(1))

	// skill_usage_daily: one row per (owner, day, kind, ref, agent, provider).
	DAY :: `INSERT INTO skill_usage_daily(owner_user_id,day,skill_kind,skill_ref,agent_id,provider,loads) VALUES('usr_a','2026-12-21','catalog','skl_c','agt_1','claude',1)`
	testing.expect(t, exec(&conn, DAY + ";"))
	testing.expect(t, !exec(&conn, DAY + ";"), "duplicate rollup key rejected")
	testing.expect(t, exec(&conn, DAY + " ON CONFLICT DO UPDATE SET loads = loads + 1;"))
	testing.expect_value(t, scm_count(&conn, `SELECT loads FROM skill_usage_daily;`), i64(2))

	// skill_deliveries: skill_kind, status, reason and one row per instance skill.
	DL :: `INSERT INTO skill_deliveries(instance_id,skill_kind,skill_ref,owner_user_id,bridge_id,status,reason,reported_at) VALUES(`
	testing.expect(t, exec(&conn, DL + `'inst_1','catalog','skl_c','usr_a','brg_1','delivered','','t');`))
	testing.expect(t, exec(&conn, DL + `'inst_1','memory','mem_1','usr_a','brg_1','skipped','vault_locked','t');`))
	testing.expect(t, !exec(&conn, DL + `'inst_1','plugin','x','usr_a','brg_1','delivered','','t');`), "bad delivery skill_kind rejected")
	testing.expect(t, !exec(&conn, DL + `'inst_1','builtin','x','usr_a','brg_1','pending','','t');`), "bad delivery status rejected")
	testing.expect(t, !exec(&conn, DL + `'inst_1','builtin','x','usr_a','brg_1','skipped','offline','t');`), "bad delivery reason rejected")
	testing.expect(t, !exec(&conn, DL + `'inst_1','catalog','skl_c','usr_a','brg_1','skipped','limit','t');`), "duplicate instance skill rejected")
	testing.expect_value(t, scm_count(&conn, `SELECT count(*) FROM skill_deliveries;`), i64(2))
}
