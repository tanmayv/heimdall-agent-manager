package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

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
	_, local_url := repo_create_input("alice", {url = "ext::/bin/sh"}, 5)
	testing.expect(t, local_url.code == .Validation_Failed) // unsupported transports stay refused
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

@(test)
test_delivery_query_frames_name_the_repo_and_task_only :: proc(t: ^testing.T) {
	a := Delivery_Query_Args{op = "diff", path = "src/a.odin", task_id = "task_1",
		repo = {repo_id = "repo_a", name = "tanmayv/app", remote_url = "https://github.com/tanmayv/app", clone_url = "git@github.com:tanmayv/app.git", dest = "main"}}
	frame := delivery_query_command_json("cmd_1", a)
	testing.expect(t, strings.has_prefix(frame, `{"type":"delivery_query","command_id":"cmd_1","op":"diff"`), frame)
	testing.expect(t, strings.contains(frame, `"branch":"heimdall/task_1"`) && strings.contains(frame, `"head":""`), frame)
	a.op, a.path = "refresh", ""
	a.row = domain.Task_Delivery{branch = "feature/x", head_sha = "abc", base_sha = "def"}
	frame = delivery_query_command_json("cmd_2", a)
	testing.expect(t, strings.has_prefix(frame, `{"type":"delivery_probe"`), frame)
	testing.expect(t, strings.contains(frame, `"branch":"feature/x"`) && strings.contains(frame, `"head":"abc"`) && strings.contains(frame, `"base":"def"`), frame)
	testing.expect_value(t, delivery_query_timeout_ms("commits"), 25_000)
	testing.expect_value(t, delivery_query_timeout_ms("doctor"), 150_000)
}

@(test)
test_delivery_query_result_passes_data_or_the_machine_reason :: proc(t: ^testing.T) {
	data, err := delivery_query_result(`{"type":"delivery_query_result","command_id":"c","ok":true,"data":{"commits":[],"truncated":false}}`)
	testing.expect(t, err.code == .None)
	// extract_raw_object re-serializes from a map: compare values, not key order.
	Commits_Data :: struct { commits: []json.Value, truncated: bool }
	parsed: Commits_Data
	testing.expect(t, json.unmarshal_string(data, &parsed, allocator = context.temp_allocator) == nil, data)
	testing.expect(t, len(parsed.commits) == 0 && !parsed.truncated, data)
	_, err = delivery_query_result(`{"type":"delivery_query_result","command_id":"c","ok":false,"error":"the task's commit is not on this machine"}`)
	testing.expect_value(t, err.code, domain.Error_Code.Unprocessable_Entity)
	testing.expect_value(t, err.message, "the task's commit is not on this machine")
	_, err = delivery_query_result(`not json`)
	testing.expect_value(t, err.code, domain.Error_Code.Internal_Error)
}

@(test)
test_repo_create_input_accepts_repos_on_disk :: proc(t: ^testing.T) {
	local, err := repo_create_input("alice", {url = "/srv/git/origin.git"}, 5)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, local.remote_url_norm, "file:///srv/git/origin.git")
	testing.expect_value(t, local.clone_url, "/srv/git/origin.git")
	testing.expect_value(t, local.name, "origin")
	file_url, ferr := repo_create_input("alice", {url = "file:///srv/git/app"}, 5)
	testing.expect(t, ferr.code == .None && file_url.name == "app" && file_url.remote_url_norm == "file:///srv/git/app")
	scp, _ := repo_create_input("alice", {url = "localhost:/srv/git/origin.git"}, 5)
	testing.expect_value(t, scp.remote_url_norm, "ssh://localhost/srv/git/origin.git")
	testing.expect_value(t, scp.clone_url, "localhost:/srv/git/origin.git")
	_, bad := repo_create_input("alice", {url = "relative/dir"}, 5)
	testing.expect_value(t, bad.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_delivery_doctor_body_is_valid_json :: proc(t: ^testing.T) {
	body := delivery_doctor_body("brg_1", `{"ok":true,"checks":[]}`)
	testing.expect_value(t, body, `{"bridge_id":"brg_1","report":{"ok":true,"checks":[]}}`)
}
