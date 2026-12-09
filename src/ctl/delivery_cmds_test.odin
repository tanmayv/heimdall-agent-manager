package main

import "core:testing"

@(test)
test_ctl_repos_request_shapes :: proc(t: ^testing.T) {
	add, ok := ctl_repos_request("add", {"--url", "https://github.com/a/b", "--project-id", "proj_1"})
	testing.expect(t, ok)
	testing.expect(t, add.method == .POST)
	testing.expect_value(t, len(add.path), 3)
	assign, aok := ctl_repos_request("assign", {"--task-id", "t1", "--repo-id", "repo_1", "--dest", "main"})
	testing.expect(t, aok)
	testing.expect(t, assign.method == .PUT)
	testing.expect_value(t, assign.path[len(assign.path) - 1], "repo")
	_, clear_ok := ctl_repos_request("assign", {"--task-id", "t1", "--clear"})
	testing.expect(t, clear_ok)
	// Exactly one of --repo-id and --clear; --dest needs a repo.
	_, both := ctl_repos_request("assign", {"--task-id", "t1", "--clear", "--repo-id", "r"})
	testing.expect(t, !both)
	_, neither := ctl_repos_request("assign", {"--task-id", "t1"})
	testing.expect(t, !neither)
	_, no_name := ctl_repos_request("add", {})
	testing.expect(t, !no_name)
	chain, cok := ctl_delivery_request("chain", {"--chain-id", "c1"})
	testing.expect(t, cok)
	testing.expect_value(t, chain.path[len(chain.path) - 1], "c1")
	_, unknown := ctl_delivery_request("nope", {})
	testing.expect(t, !unknown)
}
