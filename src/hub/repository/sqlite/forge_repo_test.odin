package sqlite

import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_forge_repo_links_states_and_deliveries :: proc(t: ^testing.T) {
	conn, opened, _ := open(":memory:")
	defer close(&conn)
	if !testing.expect(t, opened) do return
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	r := new_forge_repository(&conn)

	for owner in ([]string{"alice", "bob"}) {
		testing.expect(t, r.link_github(r.ctx, domain.Forge_GitHub_Installation{owner_user_id = owner, installation_id = 42, account_login = "acme", created_at = 1, updated_at = 1}).code == .None)
	}
	// Relinking refreshes, it doesn't duplicate.
	testing.expect(t, r.link_github(r.ctx, {owner_user_id = "alice", installation_id = 42, account_login = "acme-renamed", created_at = 2, updated_at = 2}).code == .None)
	rows, _ := r.list_github(r.ctx, "alice")
	testing.expect_value(t, len(rows), 1)
	testing.expect_value(t, rows[0].account_login, "acme-renamed")
	owners, _ := r.github_owners(r.ctx, 42)
	testing.expect_value(t, len(owners), 2)
	gone, _ := r.unlink_github(r.ctx, "bob", 42)
	testing.expect(t, gone)
	again, _ := r.unlink_github(r.ctx, "bob", 42)
	testing.expect(t, !again)
	testing.expect(t, r.drop_github(r.ctx, 42).code == .None)
	owners, _ = r.github_owners(r.ctx, 42)
	testing.expect_value(t, len(owners), 0)

	// A state is used once, and only before it expires.
	testing.expect(t, r.put_state(r.ctx, "h1", "alice", "github", 1000).code == .None)
	owner, ok, _ := r.take_state(r.ctx, "h1", "github", 999)
	testing.expect(t, ok && owner == "alice")
	_, ok, _ = r.take_state(r.ctx, "h1", "github", 999)
	testing.expect(t, !ok, "used up")
	testing.expect(t, r.put_state(r.ctx, "h2", "alice", "github", 1000).code == .None)
	_, ok, _ = r.take_state(r.ctx, "h2", "github", 1001)
	testing.expect(t, !ok, "expired")

	first, _ := r.note_delivery(r.ctx, "d1", 10)
	testing.expect(t, first)
	first, _ = r.note_delivery(r.ctx, "d1", 11)
	testing.expect(t, !first)
	testing.expect(t, r.forget_delivery(r.ctx, "d1").code == .None)
	first, _ = r.note_delivery(r.ctx, "d1", 12)
	testing.expect(t, first, "forgotten after a failure, applied on redelivery")
}
