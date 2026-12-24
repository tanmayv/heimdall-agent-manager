package sqlite

import "core:fmt"
import "core:testing"

// The sandboxed-agents line numbered its migrations 389-402; at the merge with
// main they were renamed into the sandbox_ and remote_bridge_ namespaces. A test
// hub that applied them under the old names upgrades without re-running them,
// and records the new identities.
@(test)
test_sandboxed_agents_migrations_applied_under_old_names_are_not_rerun :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	// What a database on the old line holds: the numbered names in the ledger.
	for pair in SANDBOXED_AGENTS_MIGRATION_ALIASES {
		testing.expectf(t, migration_applied(&conn, pair[0]), "%s applied on a fresh database", pair[0])
		testing.expect(t, exec(&conn, fmt.tprintf("UPDATE schema_migrations SET version = '%s' WHERE version = '%s';", pair[1], pair[0])))
		testing.expect(t, !migration_applied(&conn, pair[0]))
	}
	// Re-running every renamed DDL (ALTER TABLE ADD COLUMN, CREATE TABLE) would fail.
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	for pair in SANDBOXED_AGENTS_MIGRATION_ALIASES {
		testing.expectf(t, migration_applied(&conn, pair[0]), "%s recorded from its alias %s", pair[0], pair[1])
		testing.expectf(t, migration_applied(&conn, pair[1]), "%s kept", pair[1])
	}
	testing.expect(t, table_column_exists(&conn, "projects", "execution_mode"), "the renamed schema is in place")
}

// Every aliased name is in migration_order, and the old names are not.
@(test)
test_sandboxed_agents_migration_aliases_match_the_order :: proc(t: ^testing.T) {
	for pair in SANDBOXED_AGENTS_MIGRATION_ALIASES {
		found_new, found_old := false, false
		for name in migration_order {
			if name == pair[0] do found_new = true
			if name == pair[1] do found_old = true
		}
		testing.expectf(t, found_new, "%s is in migration_order", pair[0])
		testing.expectf(t, !found_old, "%s is no longer in migration_order", pair[1])
	}
}
