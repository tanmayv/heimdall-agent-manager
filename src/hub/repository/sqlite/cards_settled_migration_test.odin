package sqlite

import "core:testing"

@(test)
test_cards_settled_index_upgrades_existing_cards :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, path, opened := tmpl_open_file_prod(t, "cards_settled_upgrade")
	defer tmpl_remove_db(path)
	if !opened do return
	defer close(&conn)

	name :: "282_cards_settled_index.sql"
	ok, err := run_migrations(&conn, stop_before = name)
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, !migration_applied(&conn, name) && !sqlite_object_exists(&conn, "idx_cards_settled"), "index and ledger entry are absent before the migration")
	repo_impl: Card_Repo_SQLite
	repo := new_card_repository(&repo_impl, &conn)
	_, created, create_err := repo.create(repo.ctx, {
		card_id = "crd_test", owner_user_id = "usr_test", title = "Existing card",
		status = "accepted", created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z",
	})
	if !testing.expect(t, created, create_err.message) do return

	ok, err = run_migrations(&conn)
	if !testing.expect(t, ok, err.message) do return
	testing.expect(t, migration_applied(&conn, name), "embedded migration recorded")
	attention_impl: Attention_Repo_SQLite
	_ = new_attention_repository(&attention_impl, &conn)
	rows, list_err := attention_list_settled_cards_sqlite(&attention_impl, "2026-11-01T00:00:00Z", "", "", 10)
	if testing.expect(t, list_err.code == .None && len(rows) == 1, "new index lists pre-existing settled cards") {
		testing.expect_value(t, string(rows[0].card_id), "crd_test")
	}
	ok, err = run_migrations(&conn)
	testing.expect(t, ok, err.message)
}
