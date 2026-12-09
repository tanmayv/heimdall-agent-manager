package http

import "core:testing"

@(test)
test_repo_create_input_normalizes_and_names_from_url :: proc(t: ^testing.T) {
	repo, err := repo_create_input("alice", {url = "git@GitHub.com:tanmayv/heimdall-agent-manager.git"}, 5)
	if !testing.expect(t, err.code == .None, err.message) do return
	testing.expect_value(t, repo.remote_url_norm, "ssh://github.com/tanmayv/heimdall-agent-manager")
	testing.expect_value(t, repo.name, "tanmayv/heimdall-agent-manager")
	testing.expect_value(t, repo.vcs, "git")
	named, _ := repo_create_input("alice", {name = "scratch", default_branch = "refs/heads/main", vcs = "jj"}, 5)
	testing.expect_value(t, named.default_branch, "main")
	testing.expect_value(t, named.remote_url_norm, "")
	_, no_name := repo_create_input("alice", {}, 5)
	testing.expect(t, no_name.code == .Validation_Failed)
	_, local_url := repo_create_input("alice", {url = "/home/me/repo"}, 5)
	testing.expect(t, local_url.code == .Validation_Failed)
	_, bad_vcs := repo_create_input("alice", {name = "x", vcs = "svn"}, 5)
	testing.expect(t, bad_vcs.code == .Validation_Failed)
}

@(test)
test_delivery_ref_ok_rejects_unsafe_branch_names :: proc(t: ^testing.T) {
	for good in ([]string{"main", "release-0.9", "feature/x_y"}) do testing.expectf(t, delivery_ref_ok(good), "%s", good)
	for bad in ([]string{"", "-x", "a..b", "a b", "x.lock", "a:b", "/x", "x/", "a@{1}"}) do testing.expectf(t, !delivery_ref_ok(bad), "%q", bad)
}

@(test)
test_delivery_worktree_report_valid :: proc(t: ^testing.T) {
	testing.expect(t, delivery_worktree_report_valid({task_id = "task_1", state = "ready", path = "/h/w", branch = "heimdall/task_1", base_sha = "1111111111111111111111111111111111111111"}).code == .None)
	testing.expect(t, delivery_worktree_report_valid({task_id = "task_1", state = "done"}).code == .Validation_Failed)
	testing.expect(t, delivery_worktree_report_valid({task_id = "task_1", state = "ready", branch = "a..b"}).code == .Validation_Failed)
	testing.expect(t, delivery_worktree_report_valid({task_id = "task_1", state = "ready", base_sha = "abc"}).code == .Validation_Failed)
	repo, _ := repo_create_input("alice", {url = "git@github.com:a/b.git"}, 1)
	testing.expect_value(t, repo.clone_url, "git@github.com:a/b.git")
}
