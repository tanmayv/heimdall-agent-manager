package main

import "core:os"
import "core:strings"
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

@(test)
test_ctl_repo_link_write_merges_links :: proc(t: ^testing.T) {
	parent, _ := os.temp_directory(context.temp_allocator)
	home, err := os.make_directory_temp(parent, "ham-link-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(home)
	_, ok1 := ctl_repo_link_write(home, "repo_a", "/src/a")
	_, ok2 := ctl_repo_link_write(home, "repo_b", "/src/b")
	testing.expect(t, ok1 && ok2)
	data, _ := os.read_entire_file(strings.concatenate({home, "/repos.json"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, strings.contains(string(data), `"repo_a"`) && strings.contains(string(data), `"/src/b"`))
	_, bad := ctl_repo_link_write(home, "../x", "/src/x")
	testing.expect(t, !bad)
}
