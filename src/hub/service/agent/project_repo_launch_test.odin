package agent

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import libvcs "odin_test:lib/vcs"

// A project with no folder launches in a checkout of its primary (oldest
// linked) repo; one with neither launches with no folder (chains set theirs).
@(test)
test_project_without_folder_launches_in_its_primary_repo :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	defer sqlite.close(&conn)
	if !testing.expect(t, opened) do return
	migrated, merr := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, merr.message) do return
	impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&impl, &conn)
	repos := sqlite.new_delivery_records_repository(&conn)
	service := Agent_Service{projects = &projects, delivery_repos = &repos}
	now := "2026-12-11T00:00:00Z"
	_, saved, serr := iface.project_save(&projects, domain.Project{project_id = "proj_r", owner_user_id = "alice", name = "R", slug = "r", state = .Active, created_at = now, updated_at = now})
	if !testing.expect(t, saved, serr.message) do return

	none, ok, err := resolve_project_path_for_launch(&service, "alice", "proj_r", "brg_1")
	testing.expect(t, ok, err.message)
	testing.expect_value(t, none, "")

	second, _ := repos.create_repo(repos.ctx, {owner_user_id = "alice", name = "later", vcs = "git", remote_url_norm = "https://github.com/acme/later", clone_url = "https://github.com/acme/later.git", default_branch = "dev", created_at = 20}, "proj_r")
	first, _ := repos.create_repo(repos.ctx, {owner_user_id = "alice", name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", clone_url = "https://github.com/acme/app.git", default_branch = "main", created_at = 10}, "proj_r")
	testing.expect(t, second.repo_id != "" && first.repo_id != "")
	path, rok, rerr := resolve_project_path_for_launch(&service, "alice", "proj_r", "brg_1")
	if !testing.expect(t, rok, rerr.message) do return
	testing.expect(t, domain.project_path_is_repo(path), path)
	testing.expect_value(t, domain.project_path_display(path), "a checkout of app")

	// A folder, when the project has one, still wins.
	p, _, _ := iface.project_get(&projects, "proj_r")
	p.default_path = "/srv/r"
	_, _, _ = iface.project_update(&projects, p)
	folder, fok, _ := resolve_project_path_for_launch(&service, "alice", "proj_r", "brg_1")
	testing.expect(t, fok && folder == "/srv/r", folder)
}

@(test)
test_project_repo_url_names_the_primary_repo :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	defer sqlite.close(&conn)
	if !testing.expect(t, opened) do return
	migrated, merr := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, merr.message) do return
	impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&impl, &conn)
	repos := sqlite.new_delivery_records_repository(&conn)
	service := Agent_Service{projects = &projects, delivery_repos = &repos}
	now := "2026-12-11T00:00:00Z"
	_, _, _ = iface.project_save(&projects, domain.Project{project_id = "proj_p", owner_user_id = "alice", name = "P", slug = "p", repo_url = "git@github.com:acme/later.git", state = .Active, created_at = now, updated_at = now})
	_, _ = repos.create_repo(repos.ctx, {owner_user_id = "alice", name = "app", vcs = "git", remote_url_norm = libvcs.normalize_repo_url("https://github.com/acme/app"), clone_url = "https://github.com/acme/app.git", created_at = 10}, "proj_p")
	_, _ = repos.create_repo(repos.ctx, {owner_user_id = "alice", name = "later", vcs = "git", remote_url_norm = libvcs.normalize_repo_url("https://github.com/acme/later.git"), clone_url = "https://github.com/acme/later.git", created_at = 20}, "proj_p")
	path, ok, _ := resolve_project_path_for_launch(&service, "alice", "proj_p", "brg_1")
	testing.expect(t, ok)
	testing.expect_value(t, domain.project_path_display(path), "a checkout of later")
}
