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

@(test)
test_ctl_delivery_detail_requests :: proc(t: ^testing.T) {
	commits, ok := ctl_delivery_request("commits", {"--task-id", "t1"})
	testing.expect(t, ok && commits.method == .GET && commits.path[len(commits.path) - 1] == "commits" && commits.path[len(commits.path) - 2] == "t1")
	chain, cok := ctl_delivery_request("commits", {"--chain-id", "c1"})
	testing.expect(t, cok && chain.path[len(chain.path) - 3] == "chains")
	_, both := ctl_delivery_request("commits", {"--chain-id", "c1", "--task-id", "t1"})
	testing.expect(t, !both)
	refresh, rok := ctl_delivery_request("refresh", {"--task-id", "t1"})
	testing.expect(t, rok && refresh.method == .POST)
	diff, dok := ctl_delivery_request("diff", {"--task-id", "t1", "--path", "src/a b.odin"})
	testing.expect(t, dok && len(diff.query) == 1 && diff.query[0].value == "src/a b.odin")
	_, no_path := ctl_delivery_request("diff", {"--task-id", "t1"})
	testing.expect(t, !no_path)
	doctor, _ := ctl_delivery_request("doctor", {"--task-id", "t1", "--bridge-id", "brg_1"})
	testing.expect(t, len(doctor.query) == 1 && doctor.query[0].name == "bridge_id")
	machines, mok := ctl_repos_request("machines", {"--repo-id", "repo_1"})
	testing.expect(t, mok && machines.path[len(machines.path) - 1] == "machines")
}

@(test)
test_ctl_task_create_passes_repo_and_dest :: proc(t: ^testing.T) {
	fields := make([dynamic]string, context.temp_allocator)
	ctl_task_create_repo_fields(&fields, {"--title", "x", "--repo", "repo_1", "--dest", "release"})
	joined := strings.join(fields[:], ",", context.temp_allocator)
	testing.expect(t, strings.contains(joined, `"repo_id":"repo_1"`) && strings.contains(joined, `"dest_ref":"release"`), joined)
	plain := make([dynamic]string, context.temp_allocator)
	ctl_task_create_repo_fields(&plain, {"--chain", "chain_1"})
	testing.expect_value(t, len(plain), 0)
}
