package sqlite

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import provider "odin_test:hub/service/provider"

PGM_ATTACHED :: [7]string{"agent_instances", "bridge_fleet_settings", "bridge_fleet_agent_overrides", "task_chain_fleets", "task_leases", "action_target_rules", "bot_placement_candidates"}

pgm_text :: proc(conn: ^Conn, query: string) -> string {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return "<prepare failed>"
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return ""
	return strings.clone(column_text_unowned(stmt, 0), context.temp_allocator)
}

// REQ-ACP-DEF-1/2: provider_groups_003 makes ACP the catalog default for every
// active ACP-capable provider, keeps pi on PTY, and never touches a saved
// bridge profile transport, an instance override or an instance's frozen
// transport. 001/002 add the group tables and the attach columns.
@(test)
test_provider_groups_migrations_apply_and_preserve_explicit_transports :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "provider_groups_001_core.sql")
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, !sqlite_object_exists(&conn, "provider_groups"))
	for table in PGM_ATTACHED do testing.expectf(t, !table_column_exists(&conn, table, "provider_group_id"), "%s has no group column yet", table)
	testing.expect_value(t, pgm_text(&conn, "SELECT default_transport FROM provider_catalog WHERE provider='claude';"), "pty")

	// Explicit choices that must survive: a PTY pin on claude's default
	// profile, an ACP pin on a codex profile, a running claude instance
	// pinned to PTY and an unpinned one frozen on PTY.
	testing.expect(t, exec(&conn, "INSERT INTO bridges(bridge_id,owner_user_id,created_at,updated_at) VALUES('pgm','owner','','');"))
	testing.expect(t, exec(&conn, "INSERT INTO bridge_provider_profiles(bridge_id,profile_id,provider,state,enabled) VALUES('pgm','work','codex','ok',1);"))
	testing.expect(t, exec(&conn, "INSERT INTO bridge_provider_settings(bridge_id,profile_id,provider,enabled,updated_at,transport) VALUES('pgm','claude','claude',1,'','pty'),('pgm','work','codex',1,'','acp'),('pgm','copilot','copilot',1,'',NULL);"))
	testing.expect(t, exec(&conn, "INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,provider,runtime_status,runtime_transport,runtime_transport_override,created_at,updated_at) VALUES('pgm_pinned','owner','agent','pgm','claude','running','pty','pty','',''),('pgm_frozen','owner','agent','pgm','claude','running','pty','','','');"))

	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	for name in ([3]string{"provider_groups_001_core.sql", "provider_groups_002_attach.sql", "provider_groups_003_acp_default.sql"}) do testing.expectf(t, migration_applied(&conn, name), "%s applied", name)
	for name in ([3]string{"provider_groups", "provider_group_entries", "provider_group_usage"}) do testing.expectf(t, sqlite_object_exists(&conn, name), "%s exists", name)
	for table in PGM_ATTACHED {
		testing.expectf(t, table_column_exists(&conn, table, "provider_group_id"), "%s.provider_group_id", table)
		testing.expectf(t, table_column_exists(&conn, table, "provider_group_strategy"), "%s.provider_group_strategy", table)
	}
	// Existing rows read as inline 1-entry groups.
	testing.expect_value(t, pgm_text(&conn, "SELECT provider_group_id || '|' || provider_group_strategy || '|' || provider FROM agent_instances WHERE agent_instance_id='pgm_frozen';"), "||claude")

	impl: Provider_Repo_SQLite
	repo := new_provider_repository(&impl, &conn)
	want := [7][2]string{{"claude", "acp"}, {"codex", "acp"}, {"copilot", "acp"}, {"antigravity", "acp"}, {"kiro", "acp"}, {"opencode", "acp"}, {"pi", "pty"}}
	for pair in want {
		provider_id, transport := pair[0], pair[1]
		entry, found, entry_err := iface.provider_catalog_get(&repo, provider_id)
		if !testing.expectf(t, found && entry_err.code == .None, "%s in catalog", provider_id) do continue
		testing.expectf(t, entry.default_transport == transport, "%s default_transport %s, want %s", provider_id, entry.default_transport, transport)
		domain.provider_catalog_entry_destroy(entry)
	}
	testing.expect_value(t, pgm_text(&conn, "SELECT transports FROM provider_catalog WHERE provider='pi';"), `["pty"]`)
	settings, settings_err := iface.bridge_provider_setting_list(&repo, "pgm")
	testing.expect(t, settings_err.code == .None && len(settings) == 3)
	for s in settings {
		switch s.profile_id {
		case "claude":  testing.expect_value(t, s.transport, "pty")
		case "work":    testing.expect_value(t, s.transport, "acp")
		case "copilot": testing.expect_value(t, s.transport, "")
		case:           testing.expectf(t, false, "unexpected setting %s", s.profile_id)
		}
	}
	testing.expect_value(t, pgm_text(&conn, "SELECT runtime_transport || '|' || runtime_transport_override FROM agent_instances WHERE agent_instance_id='pgm_pinned';"), "pty|pty")
	testing.expect_value(t, pgm_text(&conn, "SELECT runtime_transport || '|' || runtime_transport_override FROM agent_instances WHERE agent_instance_id='pgm_frozen';"), "pty|")

	// The stored catalog etag is the one the Hub derives from the new catalog.
	stored, stored_err := iface.provider_catalog_etag(&repo)
	service := provider.Provider_Service{repo = &repo}
	derived, derived_err := provider.catalog_etag(&service)
	testing.expectf(t, stored_err.code == .None && derived_err.code == .None && stored == derived, "stored %s derived %s", stored, derived)
	// Embedded and on-disk copies are the same bytes.
	for name in ([3]string{"provider_groups_001_core.sql", "provider_groups_002_attach.sql", "provider_groups_003_acp_default.sql"}) {
		embedded := migration_sql(name, "")
		disk := migration_sql(name, "src/hub/repository/sqlite/migrations")
		testing.expectf(t, embedded != "" && embedded == disk, "%s embedded copy matches disk", name)
	}
	// Replaying the ledger is a no-op.
	migrated, err = run_migrations(&conn)
	testing.expect(t, migrated, err.message)
	testing.expect_value(t, pgm_text(&conn, "PRAGMA integrity_check;"), "ok")
}

// 001 and 002 commit before their ledger rows; a crash in between must not
// make the next start fail on CREATE TABLE / duplicate column.
@(test)
test_provider_groups_migration_ledger_repair :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version IN ('provider_groups_001_core.sql','provider_groups_002_attach.sql','provider_groups_003_acp_default.sql');"))
	migrated, err = run_migrations(&conn)
	testing.expect(t, migrated, err.message)
	for name in ([3]string{"provider_groups_001_core.sql", "provider_groups_002_attach.sql", "provider_groups_003_acp_default.sql"}) do testing.expectf(t, migration_applied(&conn, name), "%s re-recorded", name)
}

// The schema backs the service's validation.
@(test)
test_provider_groups_schema_constraints :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	testing.expect(t, exec(&conn, "INSERT INTO provider_groups(provider_group_id,owner_user_id,name,created_at,updated_at) VALUES('pg_a','o','A','','');"))
	testing.expect(t, exec(&conn, "INSERT INTO agent_instances(agent_instance_id,owner_user_id,agent_id,bridge_id,provider,runtime_status,runtime_transport,created_at,updated_at) VALUES('pgm_row','o','agent','b','claude','stopped','pty','','');"))
	testing.expect_value(t, pgm_text(&conn, "SELECT strategy || ':' || revision FROM provider_groups WHERE provider_group_id='pg_a';"), "round_robin:1")
	for sql in ([]string{
		"INSERT INTO provider_groups(provider_group_id,owner_user_id,name,created_at,updated_at) VALUES('xx_b','o','B','','');",
		"INSERT INTO provider_groups(provider_group_id,owner_user_id,name,created_at,updated_at) VALUES('pg_','o','C','','');",
		"INSERT INTO provider_groups(provider_group_id,owner_user_id,name,created_at,updated_at) VALUES('pg_c','o','A','','');",
		"INSERT INTO provider_groups(provider_group_id,owner_user_id,name,created_at,updated_at) VALUES('pg_d','','D','','');",
		"INSERT INTO provider_groups(provider_group_id,owner_user_id,name,strategy,created_at,updated_at) VALUES('pg_e','o','E','random','','');",
		"UPDATE provider_groups SET owner_user_id='other' WHERE provider_group_id='pg_a';",
		"INSERT INTO provider_group_entries(provider_group_id,position,provider,transport) VALUES('pg_a',0,'claude','ssh');",
		"INSERT INTO provider_group_entries(provider_group_id,position,provider) VALUES('pg_a',-1,'claude');",
		"INSERT INTO provider_group_entries(provider_group_id,position,provider) VALUES('pg_missing',0,'claude');",
		"UPDATE agent_instances SET provider_group_strategy='random' WHERE agent_instance_id='pgm_row';",
	}) {testing.expectf(t, !exec(&conn, sql), "rejected: %s", sql)}
	testing.expect(t, exec(&conn, "UPDATE agent_instances SET provider_group_id='pg_a', provider_group_strategy='lru' WHERE agent_instance_id='pgm_row';"))
	testing.expect(t, exec(&conn, "INSERT INTO provider_group_entries(provider_group_id,position,provider,model,transport) VALUES('pg_a',0,'claude','opus','acp'),('pg_a',1,'claude','opus','pty');"))
	testing.expect(t, !exec(&conn, "INSERT INTO provider_group_entries(provider_group_id,position,provider,model,transport) VALUES('pg_a',2,'claude','opus','acp');"), "duplicate choice")
	testing.expect(t, !exec(&conn, "INSERT INTO provider_group_entries(provider_group_id,position,provider) VALUES('pg_a',1,'codex');"), "duplicate position")
	// Deleting a group cascades to its entries and usage.
	testing.expect(t, exec(&conn, "INSERT INTO provider_group_usage(provider_group_id,bridge_id,provider,model,transport) VALUES('pg_a','b','claude','opus','acp');"))
	testing.expect(t, exec(&conn, "DELETE FROM provider_groups WHERE provider_group_id='pg_a';"))
	testing.expect_value(t, pgm_text(&conn, "SELECT (SELECT count(*) FROM provider_group_entries) + (SELECT count(*) FROM provider_group_usage);"), "0")
}
