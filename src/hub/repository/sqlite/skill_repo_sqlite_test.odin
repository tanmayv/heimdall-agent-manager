package sqlite

import "core:testing"
import bootcache "odin_test:hub/bootcache"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Plan §4.1 / T2a: every write to skills and skill_revisions must bump the
// bootstrap content epoch, or a cached manifest keeps being served. The epoch
// only grows (parallel tests may bump it too), so each write must leave it
// strictly greater than before, and a refused write proves nothing either way.

@(private = "file")
skill_repo_fixture :: proc(t: ^testing.T) -> (^Conn, iface.Skill_Repository, ^Skill_Repo_SQLite) {
	conn := new(Conn)
	opened, open_ok, _ := open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	conn^ = opened
	mig_ok, _ := run_migrations(conn)
	testing.expect(t, mig_ok, "migrations")
	impl := new(Skill_Repo_SQLite)
	return conn, new_skill_repository(impl, conn), impl
}

@(private = "file")
skill_repo_fixture_close :: proc(conn: ^Conn, impl: ^Skill_Repo_SQLite) {
	close(conn)
	free(conn)
	free(impl)
}

@(private = "file")
skill_fixture_row :: proc(id, owner, slug: string) -> (domain.Skill, domain.Skill_Revision) {
	now := "2026-12-21T00:00:00Z"
	return domain.Skill{
			skill_id = id, owner_user_id = domain.User_ID(owner), slug = slug, source = "user",
			title = "t1", description = "d1", current_revision = 1, status = "active", created_at = now, updated_at = now,
		}, domain.Skill_Revision{
			skill_id = id, revision = 1, title = "t1", description = "d1", body = "b1", blob_hash = "sha256:r1", created_at = now,
		}
}

@(test)
test_skill_repo_every_write_bumps_content_epoch :: proc(t: ^testing.T) {
	conn, repo, impl := skill_repo_fixture(t)
	defer skill_repo_fixture_close(conn, impl)

	row, rev := skill_fixture_row("skl_epoch_1", "owner_epoch", "epoch")
	before := bootcache.content_epoch()
	_, created, create_err := iface.skill_create(&repo, row, rev, 500)
	testing.expectf(t, created, "create: %v", create_err)
	testing.expect(t, bootcache.content_epoch() > before, "create bumps the epoch")

	rev2 := domain.Skill_Revision{skill_id = row.skill_id, revision = 2, title = "t2", description = "d2", body = "b2", blob_hash = "sha256:r2", created_at = row.created_at}
	before = bootcache.content_epoch()
	saved, updated, upd_err := iface.skill_add_revision(&repo, domain.Skill_Revision_Write{
		owner_user_id = row.owner_user_id, skill_id = row.skill_id, expected_revision = 1, revision = rev2, updated_at = "2026-12-21T00:00:01Z",
	})
	testing.expectf(t, updated, "add revision: %v", upd_err)
	testing.expect(t, bootcache.content_epoch() > before, "a new revision bumps the epoch")
	testing.expect_value(t, saved.current_revision, i64(2))
	testing.expect_value(t, saved.title, "t2") // skills row mirrors the current revision

	before = bootcache.content_epoch()
	archived, set_ok, _ := iface.skill_set_status(&repo, row.owner_user_id, row.skill_id, "archived", "2026-12-21T00:00:02Z")
	testing.expect(t, set_ok && archived.status == "archived", "archive")
	testing.expect(t, bootcache.content_epoch() > before, "archive bumps the epoch")

	before = bootcache.content_epoch()
	_, set_ok, _ = iface.skill_set_status(&repo, row.owner_user_id, row.skill_id, "active", "2026-12-21T00:00:03Z")
	testing.expect(t, set_ok, "restore")
	testing.expect(t, bootcache.content_epoch() > before, "restore bumps the epoch")
}

@(test)
test_skill_repo_conflicts_cap_and_owner_scope :: proc(t: ^testing.T) {
	conn, repo, impl := skill_repo_fixture(t)
	defer skill_repo_fixture_close(conn, impl)

	a, a_rev := skill_fixture_row("skl_scope_a", "owner_a", "shared")
	_, ok, _ := iface.skill_create(&repo, a, a_rev, 2)
	testing.expect(t, ok, "create a")

	dup, dup_rev := skill_fixture_row("skl_scope_dup", "owner_a", "shared")
	err: domain.Domain_Error
	_, ok, err = iface.skill_create(&repo, dup, dup_rev, 2)
	testing.expect(t, !ok && err.code == .Conflict, "duplicate (owner, slug) refused")
	_, dup_found, _ := iface.skill_get_by_slug(&repo, "owner_a", "shared")
	testing.expect(t, dup_found, "original kept")

	b, b_rev := skill_fixture_row("skl_scope_b", "owner_a", "second")
	_, ok, _ = iface.skill_create(&repo, b, b_rev, 2)
	testing.expect(t, ok, "second skill within cap")
	c, c_rev := skill_fixture_row("skl_scope_c", "owner_a", "third")
	_, ok, err = iface.skill_create(&repo, c, c_rev, 2)
	testing.expect(t, !ok && err.code == .Conflict, "cap refused")
	_, c_found, _ := iface.skill_get_by_slug(&repo, "owner_a", "third")
	testing.expect(t, !c_found, "a refused create leaves nothing behind")
	_, c_rev_found, _ := iface.skill_get_revision(&repo, "owner_a", "skl_scope_c", 1)
	testing.expect(t, !c_rev_found, "no orphan revision")

	// Stale compare-and-set: nothing changes.
	stale := domain.Skill_Revision{skill_id = a.skill_id, revision = 6, body = "x", blob_hash = "sha256:x", created_at = a.created_at}
	_, ok, err = iface.skill_add_revision(&repo, domain.Skill_Revision_Write{owner_user_id = "owner_a", skill_id = a.skill_id, expected_revision = 5, revision = stale, updated_at = a.updated_at})
	testing.expect(t, !ok && err.code == .Conflict, "stale expected_revision refused")
	cur, _, _ := iface.skill_get_by_slug(&repo, "owner_a", "shared")
	testing.expect_value(t, cur.current_revision, i64(1))

	// Owner scoping: owner_b sees nothing of owner_a.
	_, found, _ := iface.skill_get_by_slug(&repo, "owner_b", "shared")
	testing.expect(t, !found, "cross-owner get by slug")
	_, found, _ = iface.skill_get_revision(&repo, "owner_b", a.skill_id, 1)
	testing.expect(t, !found, "cross-owner revision read")
	revs, _ := iface.skill_list_revisions(&repo, "owner_b", a.skill_id)
	testing.expect_value(t, len(revs), 0)
	other_rev := domain.Skill_Revision{skill_id = a.skill_id, revision = 2, body = "x", blob_hash = "sha256:y", created_at = a.created_at}
	_, ok, err = iface.skill_add_revision(&repo, domain.Skill_Revision_Write{owner_user_id = "owner_b", skill_id = a.skill_id, expected_revision = 1, revision = other_rev, updated_at = a.updated_at})
	testing.expect(t, !ok && err.code == .Not_Found, "cross-owner edit")
	_, ok, err = iface.skill_set_status(&repo, "owner_b", a.skill_id, "archived", a.updated_at)
	testing.expect(t, !ok && err.code == .Not_Found, "cross-owner archive")
	list_b, _ := iface.skill_list(&repo, domain.Skill_Filter{owner_user_id = "owner_b"})
	testing.expect_value(t, len(list_b), 0)
	list_a, _ := iface.skill_list(&repo, domain.Skill_Filter{owner_user_id = "owner_a"})
	testing.expect_value(t, len(list_a), 2)
}

// T2b: every write to skill_installs bumps the epoch (install, enable/disable,
// pin change, uninstall); refused writes and reads are owner-scoped, and the
// candidate query skips archived skills and installs outside the scope set.
@(test)
test_skill_install_writes_bump_content_epoch :: proc(t: ^testing.T) {
	conn, repo, impl := skill_repo_fixture(t)
	defer skill_repo_fixture_close(conn, impl)
	row, rev := skill_fixture_row("skl_inst_1", "owner_inst", "inst")
	_, created, create_err := iface.skill_create(&repo, row, rev, 500)
	testing.expectf(t, created, "create: %v", create_err)

	install := domain.Skill_Install{
		install_id = "ski_1", owner_user_id = row.owner_user_id, skill_id = row.skill_id, scope_kind = "project",
		scope_id = "proj_1", enabled = true, created_at = row.created_at, updated_at = row.created_at,
	}
	before := bootcache.content_epoch()
	saved, inserted, ins_err := iface.skill_install_upsert(&repo, install)
	testing.expectf(t, inserted && ins_err.code == .None, "insert: %v", ins_err)
	testing.expect(t, bootcache.content_epoch() > before, "install bumps the epoch")
	testing.expect(t, saved.slug == "inst" && saved.enabled, "saved row joins the slug")

	install.install_id = "ski_ignored"
	install.enabled = false
	install.pinned_revision = 1
	before = bootcache.content_epoch()
	updated, inserted_again, upd_err := iface.skill_install_upsert(&repo, install)
	testing.expectf(t, !inserted_again && upd_err.code == .None, "update: %v", upd_err)
	testing.expect(t, bootcache.content_epoch() > before, "disable/pin bumps the epoch")
	testing.expect(t, updated.install_id == "ski_1" && !updated.enabled && updated.pinned_revision == 1, "upsert keeps the id and applies the change")

	// Candidates: a project install applies only in its project.
	cands, _ := iface.skill_install_candidates(&repo, domain.Skill_Install_Scope_Set{owner_user_id = row.owner_user_id, project_id = "proj_1"})
	testing.expect_value(t, len(cands), 1)
	if len(cands) == 1 {
		testing.expect_value(t, cands[0].revision, i64(1))
		testing.expect_value(t, cands[0].blob_hash, "sha256:r1")
		testing.expect_value(t, cands[0].source, "user")
	}
	cands, _ = iface.skill_install_candidates(&repo, domain.Skill_Install_Scope_Set{owner_user_id = row.owner_user_id, project_id = "proj_2"})
	testing.expect_value(t, len(cands), 0)
	cands, _ = iface.skill_install_candidates(&repo, domain.Skill_Install_Scope_Set{owner_user_id = "owner_x", project_id = "proj_1"})
	testing.expect_value(t, len(cands), 0)
	_, _, _ = iface.skill_set_status(&repo, row.owner_user_id, row.skill_id, "archived", row.updated_at)
	cands, _ = iface.skill_install_candidates(&repo, domain.Skill_Install_Scope_Set{owner_user_id = row.owner_user_id, project_id = "proj_1"})
	testing.expect_value(t, len(cands), 0)

	// Refused writes: another owner's skill; another owner's delete.
	cross := install
	cross.owner_user_id = "owner_x"
	_, ok, err := iface.skill_install_upsert(&repo, cross)
	testing.expect(t, !ok && err.code == .Not_Found, "cannot install another owner's skill")
	_, ok, err = iface.skill_install_delete(&repo, "owner_x", "ski_1")
	testing.expect(t, !ok && err.code == .Not_Found, "cannot delete another owner's install")
	listed, _ := iface.skill_install_list(&repo, domain.Skill_Install_Filter{owner_user_id = "owner_x"})
	testing.expect_value(t, len(listed), 0)

	before = bootcache.content_epoch()
	deleted, del_ok, _ := iface.skill_install_delete(&repo, row.owner_user_id, "ski_1")
	testing.expect(t, del_ok && deleted.install_id == "ski_1", "delete")
	testing.expect(t, bootcache.content_epoch() > before, "uninstall bumps the epoch")
	listed, _ = iface.skill_install_list(&repo, domain.Skill_Install_Filter{owner_user_id = row.owner_user_id})
	testing.expect_value(t, len(listed), 0)
}
