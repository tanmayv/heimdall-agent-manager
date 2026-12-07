package sqlite

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

pgr_group :: proc(id, owner, name: string, entries: []contracts.Provider_Group_Entry) -> domain.Provider_Group {
	return domain.Provider_Group{provider_group_id = id, owner_user_id = owner, name = name, strategy = .LRU, entries = entries, created_at = "2026-12-07T00:00:00Z", updated_at = "2026-12-07T00:00:00Z"}
}

// CRUD with owner scoping, entry replacement and optimistic revisions (REQ-PG-1).
@(test)
test_provider_group_repo_crud_revision_and_owner_scope :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Provider_Group_Repo_SQLite
	repo := new_provider_group_repository(&impl, &conn)
	entries := []contracts.Provider_Group_Entry{
		{position = 2, provider = "codex", provider_profile = "codex", model = "gpt-5"},
		{position = 0, provider = "claude", provider_profile = "claude", model = "opus", transport = "acp"},
	}
	testing.expect_value(t, iface.provider_group_create(&repo, pgr_group("pg_1", "alice", "Primary", entries)).code, domain.Error_Code.None)
	dup := iface.provider_group_create(&repo, pgr_group("pg_2", "alice", "Primary", entries))
	testing.expect_value(t, dup.code, domain.Error_Code.Conflict)
	// Another owner may reuse the name.
	testing.expect_value(t, iface.provider_group_create(&repo, pgr_group("pg_3", "bob", "Primary", entries[:1])).code, domain.Error_Code.None)

	got, found, err := iface.provider_group_get(&repo, "alice", "pg_1")
	if !testing.expect(t, found && err.code == .None) do return
	testing.expect_value(t, got.revision, 1)
	testing.expect_value(t, got.strategy, contracts.Provider_Group_Strategy.LRU)
	testing.expect_value(t, len(got.entries), 2)
	testing.expect(t, got.entries[0].position == 0 && got.entries[0].provider == "claude" && got.entries[0].transport == "acp", "entries in position order")
	testing.expect(t, got.entries[1].position == 2 && got.entries[1].model == "gpt-5")
	_, found, _ = iface.provider_group_get(&repo, "bob", "pg_1")
	testing.expect(t, !found, "another owner cannot read the group")

	listed, list_err := iface.provider_group_list(&repo, "alice")
	testing.expect(t, list_err.code == .None && len(listed) == 1 && len(listed[0].entries) == 2)

	// Usage rows of entries removed by an update are pruned; kept ones stay.
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_1", "b1", got.entries[0], "2026-12-07T01:00:00Z").code, domain.Error_Code.None)
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_1", "b1", got.entries[1], "2026-12-07T02:00:00Z").code, domain.Error_Code.None)

	update := pgr_group("pg_1", "alice", "Renamed", []contracts.Provider_Group_Entry{{position = 0, provider = "codex", provider_profile = "codex", model = "gpt-5"}, {position = 1, provider = "pi", provider_profile = "pi", model = "m"}})
	update.strategy = .Ordered
	rev, uerr := iface.provider_group_update(&repo, update, 1)
	testing.expect(t, uerr.code == .None && rev == 2, uerr.message)
	stale, serr := iface.provider_group_update(&repo, update, 1)
	testing.expect(t, stale == 0 && serr.code == .Conflict && serr.cause == "provider_group_revision_conflict", serr.message)
	_, missing := iface.provider_group_update(&repo, pgr_group("pg_404", "alice", "X", entries), 1)
	testing.expect_value(t, missing.code, domain.Error_Code.Not_Found)
	_, other_owner := iface.provider_group_update(&repo, pgr_group("pg_1", "bob", "X", entries), 2)
	testing.expect_value(t, other_owner.code, domain.Error_Code.Not_Found)
	// A duplicate entry list is rejected and leaves the group as it was.
	_, dup_entries := iface.provider_group_update(&repo, pgr_group("pg_1", "alice", "Renamed", []contracts.Provider_Group_Entry{{position = 0, provider = "pi", model = "m"}, {position = 1, provider = "pi", model = "m"}}), 2)
	testing.expect_value(t, dup_entries.code, domain.Error_Code.Unprocessable_Entity)

	after, _, _ := iface.provider_group_get(&repo, "alice", "pg_1")
	testing.expect(t, after.name == "Renamed" && after.revision == 2 && after.strategy == .Ordered && len(after.entries) == 2 && after.entries[1].provider == "pi")
	usage, usage_err := iface.provider_group_usage_list(&repo, "pg_1", "b1")
	testing.expect(t, usage_err.code == .None && len(usage) == 1 && usage[0].provider == "codex", "only the kept entry's usage remains")

	// Delete honours the revision, then removes children.
	deleted, derr := iface.provider_group_delete(&repo, "alice", "pg_1", 1)
	testing.expect(t, !deleted && derr.code == .Conflict)
	deleted, derr = iface.provider_group_delete(&repo, "bob", "pg_1", 0)
	testing.expect(t, !deleted && derr.code == .None, "another owner cannot delete")
	deleted, derr = iface.provider_group_delete(&repo, "alice", "pg_1", 2)
	testing.expect(t, deleted && derr.code == .None)
	_, found, _ = iface.provider_group_get(&repo, "alice", "pg_1")
	testing.expect(t, !found)
	usage, _ = iface.provider_group_usage_list(&repo, "pg_1", "b1")
	testing.expect_value(t, len(usage), 0)
	deleted, derr = iface.provider_group_delete(&repo, "alice", "pg_1", 0)
	testing.expect(t, !deleted && derr.code == .None)
}

// usage_record keeps one row per (group, bridge, entry): use_count grows and
// rr_seq is the next per-(group, bridge) sequence value.
@(test)
test_provider_group_repo_usage_sequence_per_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, ok := tmpl_clone_migrated(t)
	if !ok do return
	defer close(&conn)
	impl: Provider_Group_Repo_SQLite
	repo := new_provider_group_repository(&impl, &conn)
	a := contracts.Provider_Group_Entry{position = 0, provider = "claude", provider_profile = "claude", model = "opus"}
	b := contracts.Provider_Group_Entry{position = 1, provider = "codex", provider_profile = "codex", model = "gpt-5"}
	testing.expect_value(t, iface.provider_group_create(&repo, pgr_group("pg_u", "alice", "U", []contracts.Provider_Group_Entry{a, b})).code, domain.Error_Code.None)
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_u", "b1", a, "t1").code, domain.Error_Code.None)
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_u", "b1", b, "t2").code, domain.Error_Code.None)
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_u", "b1", a, "t3").code, domain.Error_Code.None)
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_u", "b2", b, "t4").code, domain.Error_Code.None)
	rows, err := iface.provider_group_usage_list(&repo, "pg_u", "b1")
	if !testing.expect(t, err.code == .None && len(rows) == 2) do return
	// Ordered by rr_seq: b (2) then a (3).
	testing.expect(t, rows[0].provider == "codex" && rows[0].rr_seq == 2 && rows[0].use_count == 1 && rows[0].last_used_at == "t2")
	testing.expect(t, rows[1].provider == "claude" && rows[1].rr_seq == 3 && rows[1].use_count == 2 && rows[1].last_used_at == "t3")
	other, _ := iface.provider_group_usage_list(&repo, "pg_u", "b2")
	testing.expect(t, len(other) == 1 && other[0].rr_seq == 1, "each bridge has its own sequence")
	// A usage row needs its group.
	testing.expect_value(t, iface.provider_group_usage_record(&repo, "pg_missing", "b1", a, "t5").code, domain.Error_Code.Not_Found)
}
