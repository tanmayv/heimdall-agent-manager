package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import jsonx "odin_test:lib/jsonx"
import domain "odin_test:hub/domain"
import libvcs "odin_test:lib/vcs"

// Real Git against a bare "origin" reached through https://example.invalid/app
// (an insteadOf alias in a private global config), so clone, fetch and push
// behave as they would against a forge.

DW_URL :: "https://example.invalid/app"

DW :: struct {
	t: ^testing.T,
	root, git, origin, seed, home, gitconfig: string,
}

dw_run :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	d := (^DW)(user)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, d.git)
	append(&args, ..argv[1:])
	in_file, input_dir, ok := wd_git_input(input)
	if !ok do return "", -1
	defer wd_git_input_close(in_file, input_dir)
	env := bridge_app_env({fmt.tprintf("HOME=%s", d.root), "GIT_CONFIG_NOSYSTEM=1", fmt.tprintf("GIT_CONFIG_GLOBAL=%s", d.gitconfig),
		"GIT_TERMINAL_PROMPT=0", "GIT_ALLOW_PROTOCOL=file", "LC_ALL=C"})
	run := bridge_app_exec(args[:], {cwd = d.root, stdin = in_file, env = env, timeout = timeout, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	return run.output, run.exit_code if run.end == .Exited else -1
}

dw_g :: proc(d: ^DW) -> WD_Git { return {run = dw_run, run_errors = dw_run_errors, user = d} }

// dw_run_errors joins stderr like wd_git_process_errors.
dw_run_errors :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	d := (^DW)(user)
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "/bin/sh", "-c", `exec 2>&1; exec "$@"`, "sh", d.git)
	append(&args, ..argv[1:])
	env := bridge_app_env({fmt.tprintf("HOME=%s", d.root), "GIT_CONFIG_NOSYSTEM=1", fmt.tprintf("GIT_CONFIG_GLOBAL=%s", d.gitconfig),
		"GIT_TERMINAL_PROMPT=0", "GIT_ALLOW_PROTOCOL=file", "LC_ALL=C"})
	run := bridge_app_exec(args[:], {cwd = d.root, env = env, timeout = timeout, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	return run.output, run.exit_code if run.end == .Exited else -1
}

dw_cmd :: proc(d: ^DW, path: string, args: ..string) -> string {
	out, code := wd_git_call(dw_g(d), path, args)
	testing.expectf(d.t, code == 0, "git %v in %s returned %d: %s", args, path, code, out)
	return strings.trim_space(out)
}

dw_write :: proc(d: ^DW, path, name, content: string) {
	testing.expect(d.t, os.write_entire_file(fmt.tprintf("%s/%s", path, name), transmute([]byte)content) == nil)
}

dw_open :: proc(d: ^DW, t: ^testing.T) -> bool {
	d.t = t
	d.git = bridge_runtime_find_on_path("git")
	if !testing.expect(t, d.git != "", "git is required") do return false
	parent, _ := os.temp_directory(context.temp_allocator)
	root, err := os.make_directory_temp(parent, "ham-dw-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return false
	d.root, d.origin, d.seed, d.home = root, fmt.tprintf("%s/origin.git", root), fmt.tprintf("%s/seed", root), fmt.tprintf("%s/home", root)
	d.gitconfig = fmt.tprintf("%s/gitconfig", root)
	cfg := fmt.tprintf("[user]\n\tname = DW\n\temail = dw@example.invalid\n[commit]\n\tgpgSign = false\n[core]\n\thooksPath = /dev/null\n[url \"file://%s\"]\n\tinsteadOf = %s\n", d.origin, DW_URL)
	testing.expect(t, os.write_entire_file(d.gitconfig, transmute([]byte)cfg) == nil)
	_ = dw_cmd(d, root, "init", "--bare", "-b", "main", d.origin)
	_ = dw_cmd(d, root, "init", "-b", "main", d.seed)
	dw_write(d, d.seed, "app.txt", "one\n")
	_ = dw_cmd(d, d.seed, "add", "app.txt")
	_ = dw_cmd(d, d.seed, "commit", "-m", "base")
	_ = dw_cmd(d, d.seed, "remote", "add", "origin", DW_URL)
	_ = dw_cmd(d, d.seed, "push", "origin", "main")
	return true
}

dw_close :: proc(d: ^DW) {
	if d.root != "" do _ = os.remove_all(d.root)
	delete(d.git)
}

dw_spec :: proc() -> Delivery_Repo_Spec {
	return {repo_id = "repo_abc123", name = "tanmayv/app", vcs = "git", remote_url = DW_URL, clone_url = DW_URL, dest = "main", branch = "heimdall/task_1"}
}

dw_no_report :: proc(_: domain.Delivery_Worktree_Report) -> bool { return true }

@(test)
test_delivery_paths_are_stable_and_safe :: proc(t: ^testing.T) {
	testing.expect_value(t, delivery_slug("tanmayv/Heimdall Agent!", "repo_0123456789"), "heimdall-agent-456789")
	testing.expect_value(t, delivery_slug("", "repo_x"), "repo-repo_x")
	testing.expect_value(t, delivery_worktree_path("/h", dw_spec(), "task_1"), "/h/worktrees/app-abc123/task_1")
	testing.expect(t, !delivery_id_ok("../x"))
	testing.expect_value(t, delivery_parent("/a/b/c/"), "/a/b")
}

@(test)
test_delivery_rewrite_fills_paths_only_for_repo_placements :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	body := `{"data":{"pack_version":"7","pack":{"task_id":"task_1","placement":{"bridge_id":"b","directory_path":"","repo":{"repo_id":"repo_abc123","name":"tanmayv/app","vcs":"git","remote_url":"` + DW_URL + `","clone_url":"` + DW_URL + `","dest":"main","branch":"heimdall/task_1"}}}}}`
	out, changed := delivery_rewrite_lease_response(dw_g(&d), d.home, body)
	if !testing.expect(t, changed) do return
	data, _ := jsonx.extract_raw_object(out, "data", true, context.temp_allocator)
	pack, _ := jsonx.extract_raw_object(data, "pack", true, context.temp_allocator)
	place, _ := jsonx.extract_raw_object(pack, "placement", true, context.temp_allocator)
	testing.expect_value(t, jsonx.extract_string(place, "workdir", "", true, context.temp_allocator), fmt.tprintf("%s/worktrees/app-abc123/task_1", d.home))
	testing.expect_value(t, jsonx.extract_string(place, "directory_path", "", true, context.temp_allocator), fmt.tprintf("%s/repos/repo_abc123.git", d.home))
	testing.expect_value(t, jsonx.extract_string(place, "branch", "", true, context.temp_allocator), "heimdall/task_1")
	testing.expect_value(t, jsonx.extract_string(data, "pack_version", "", true, context.temp_allocator), "7")
	// Your own clone is used when its origin matches.
	hinted, _ := strings.replace_all(body, `"directory_path":""`, fmt.tprintf(`"directory_path":"%s"`, d.seed), context.temp_allocator)
	out2, _ := delivery_rewrite_lease_response(dw_g(&d), d.home, hinted)
	testing.expect(t, strings.contains(out2, fmt.tprintf(`"directory_path":"%s"`, d.seed)))
	// No destination from the hub: the clone's default branch is named.
	nodest, _ := strings.replace_all(hinted, `"dest":"main",`, "", context.temp_allocator)
	out3, _ := delivery_rewrite_lease_response(dw_g(&d), d.home, nodest)
	place3, _ := jsonx.extract_raw_object(out3, "placement", false, context.temp_allocator)
	repo3, _ := jsonx.extract_raw_object(place3, "repo", true, context.temp_allocator)
	testing.expect_value(t, jsonx.extract_string(place3, "destination_ref", "", true, context.temp_allocator), "main")
	testing.expect_value(t, jsonx.extract_string(repo3, "dest", "", true, context.temp_allocator), "main")
	// Chain-directory placements are left alone.
	plain := `{"data":{"pack":{"task_id":"task_1","placement":{"workdir":"/r/.heimdall/worktrees/task_1"}}}}`
	same, unchanged := delivery_rewrite_lease_response(dw_g(&d), d.home, plain)
	testing.expect(t, !unchanged && same == plain)
}

@(test)
test_delivery_links_only_accept_a_matching_clone :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	testing.expect(t, delivery_links_write(d.home, spec.repo_id, d.seed))
	path, exists := delivery_resolve_clone(dw_g(&d), d.home, spec, "")
	testing.expect(t, exists)
	testing.expect_value(t, path, d.seed)
	other := spec; other.remote_url = "https://example.invalid/other"
	path, exists = delivery_resolve_clone(dw_g(&d), d.home, other, "")
	testing.expect(t, !exists)
	testing.expect_value(t, path, fmt.tprintf("%s/repos/repo_abc123.git", d.home))
	// A local-only repo needs the link.
	local := spec; local.remote_url, local.clone_url = "", ""
	testing.expect(t, delivery_clone_matches(dw_g(&d), d.seed, local, true))
	testing.expect(t, !delivery_clone_matches(dw_g(&d), d.seed, local, false))
}

@(test)
test_delivery_new_machine_clones_and_creates_the_worktree :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	base, ok, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, ok, detail) do return
	testing.expect_value(t, base, dw_cmd(&d, d.seed, "rev-parse", "main"))
	testing.expect_value(t, dw_cmd(&d, workdir, "symbolic-ref", "--short", "HEAD"), "heimdall/task_1")
	testing.expect_value(t, dw_cmd(&d, clone, "rev-parse", "--is-bare-repository"), "true")
	testing.expect_value(t, dw_cmd(&d, workdir, "status", "--porcelain"), "")
	gitdir := dw_cmd(&d, workdir, "rev-parse", "--absolute-git-dir")
	marker, _ := os.read_entire_file(fmt.tprintf("%s/heimdall-task", gitdir), context.temp_allocator)
	testing.expect_value(t, string(marker), "task_1")
	// Submit counts the task's commits from the recorded base.
	testing.expect_value(t, delivery_worktree_base(dw_g(&d), workdir), base)
	head := dw_task_commit(&d, workdir, "a1.txt", "a1\n")
	evidence := bridge_taskv2_submitted_commits(dw_g(&d), workdir, delivery_worktree_base(dw_g(&d), workdir), head)
	testing.expect_value(t, evidence.state, "complete")
	testing.expect_value(t, len(evidence.commits), 1)
	// Repeating it keeps the worktree.
	dw_write(&d, workdir, "work.txt", "kept\n")
	_, again, _ := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	testing.expect(t, again)
	testing.expect(t, os.exists(fmt.tprintf("%s/work.txt", workdir)))
	// A local-only repo that is not linked explains the fix.
	local := spec; local.repo_id, local.remote_url, local.clone_url = "repo_local", "", ""
	_, lok, ldetail := delivery_ensure_worktree(dw_g(&d), d.home, local, "task_2", delivery_managed_clone_path(d.home, "repo_local"), delivery_worktree_path(d.home, local, "task_2"))
	testing.expect(t, !lok)
	testing.expect(t, strings.contains(ldetail, "ham-ctl repo link repo_local"))
}

@(test)
test_delivery_ensure_reports_ready_with_base :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	place := fmt.tprintf(`{{"directory_path":"%s","workdir":"%s","repo":{{"repo_id":"%s","name":"%s","remote_url":"%s","clone_url":"%s","dest":"main","branch":"%s"}}}}`,
		delivery_managed_clone_path(d.home, spec.repo_id), delivery_worktree_path(d.home, spec, "task_1"), spec.repo_id, spec.name, DW_URL, DW_URL, spec.branch)
	Seen :: struct { states: [dynamic]string, base: string }
	@(static) seen: Seen
	seen = {states = make([dynamic]string, context.temp_allocator)}
	record :: proc(r: domain.Delivery_Worktree_Report) -> bool {
		append(&seen.states, strings.clone(r.state, context.temp_allocator))
		if r.state == "ready" do seen.base = strings.clone(r.base_sha, context.temp_allocator)
		return true
	}
	os.set_env("HEIMDALL_DELIVERY_HOME", d.home)
	defer os.unset_env("HEIMDALL_DELIVERY_HOME")
	testing.expect(t, delivery_ensure_with(dw_g(&d), place, "task_1", record))
	testing.expect_value(t, len(seen.states), 2)
	if len(seen.states) == 2 {
		testing.expect_value(t, seen.states[0], "preparing")
		testing.expect_value(t, seen.states[1], "ready")
	}
	testing.expect_value(t, seen.base, dw_cmd(&d, d.seed, "rev-parse", "main"))
}

dw_task_commit :: proc(d: ^DW, workdir, name, content: string) -> string {
	dw_write(d, workdir, name, content)
	_ = dw_cmd(d, workdir, "add", name)
	_ = dw_cmd(d, workdir, "commit", "-m", name)
	return dw_cmd(d, workdir, "rev-parse", "HEAD")
}

@(test)
test_delivery_merge_pushes_and_cleans_up :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	_, ok, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, ok, detail) do return
	head := dw_task_commit(&d, workdir, "feature.txt", "new\n")
	dw_write(&d, workdir, "left.txt", "uncommitted\n")
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, r.ok && !r.conflict, r.detail) do return
	testing.expect_value(t, r.mode, "fast-forward") // the uncommitted file became a commit on the task branch
	testing.expect_value(t, dw_cmd(&d, d.origin, "rev-parse", "main"), r.head)
	testing.expect(t, !os.exists(workdir))
	testing.expect(t, !delivery_branch_exists(dw_g(&d), clone, spec.branch))
	pins := dw_cmd(&d, clone, "for-each-ref", "--format=%(refname)", "refs/heimdall/tasks/task_1/")
	testing.expect(t, pins != "")
	_ = head
}

@(test)
test_delivery_merge_conflict_changes_nothing :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	_, ok, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, ok, detail) do return
	_ = dw_task_commit(&d, workdir, "app.txt", "task change\n")
	// Someone else changed the same line on origin.
	dw_write(&d, d.seed, "app.txt", "upstream change\n")
	_ = dw_cmd(&d, d.seed, "commit", "-am", "upstream")
	_ = dw_cmd(&d, d.seed, "push", "origin", "main")
	before := dw_cmd(&d, d.origin, "rev-parse", "main")
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	testing.expect(t, r.conflict && !r.ok)
	testing.expect_value(t, len(r.files), 1)
	testing.expect_value(t, dw_cmd(&d, d.origin, "rev-parse", "main"), before)
	testing.expect(t, os.exists(workdir))
	testing.expect(t, delivery_branch_exists(dw_g(&d), clone, spec.branch))
}

@(test)
test_delivery_merge_in_your_clone_only_fast_forwards_a_clean_checkout :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	testing.expect(t, delivery_links_write(d.home, spec.repo_id, d.seed))
	clone, exists := delivery_resolve_clone(dw_g(&d), d.home, spec, "")
	if !testing.expect(t, exists && clone == d.seed) do return
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	_, ok, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, ok, detail) do return
	_ = dw_task_commit(&d, workdir, "feature.txt", "new\n")
	// Your checkout of main has local changes: it is left alone, origin still gets the merge.
	dw_write(&d, d.seed, "notes.txt", "mine\n")
	before := dw_cmd(&d, d.seed, "rev-parse", "HEAD")
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, r.ok, r.detail) do return
	testing.expect_value(t, dw_cmd(&d, d.origin, "rev-parse", "main"), r.head)
	testing.expect_value(t, dw_cmd(&d, d.seed, "rev-parse", "HEAD"), before)
	testing.expect(t, os.exists(fmt.tprintf("%s/notes.txt", d.seed)))
}

@(private = "file", thread_local)
dw_launch_reports: [dynamic]string

// Finding 4: a launched worker's pack names its repo but no paths. The
// launch path fills them, and the worktree step fills any it still lacks.
@(test)
test_delivery_launch_pack_gets_paths_and_a_worktree :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	repo_json := strings.concatenate({`"repo":{"repo_id":"repo_abc123","name":"tanmayv/app","vcs":"git","remote_url":"`, DW_URL, `","clone_url":"`, DW_URL, `","dest":"main","branch":"heimdall/task_1"}`}, context.temp_allocator)
	pack := strings.concatenate({`{"task_id":"task_1","lease":{"lease_id":"l1","kind":"work","placement":{"bridge_id":"b","directory_id":"",`, repo_json, `}}}`}, context.temp_allocator)
	filled := delivery_fill_pack(dw_g(&d), d.home, pack)
	testing.expect(t, filled != pack)
	want := delivery_worktree_path(d.home, dw_spec(), "task_1")
	testing.expect(t, strings.contains(filled, want), filled)
	testing.expect(t, strings.contains(filled, delivery_managed_clone_path(d.home, "repo_abc123")), filled)
	// The unfilled placement still gets its worktree.
	place := strings.concatenate({"{", repo_json, "}"}, context.temp_allocator)
	dw_launch_reports = make([dynamic]string, context.temp_allocator)
	os.set_env("HEIMDALL_DELIVERY_HOME", d.home)
	defer os.unset_env("HEIMDALL_DELIVERY_HOME")
	ok := delivery_ensure_with(dw_g(&d), place, "task_1", proc(r: domain.Delivery_Worktree_Report) -> bool {
		append(&dw_launch_reports, r.state)
		return true
	})
	testing.expect(t, ok)
	testing.expect(t, os.is_dir(want))
	testing.expect(t, len(dw_launch_reports) > 0 && dw_launch_reports[len(dw_launch_reports) - 1] == "ready", fmt.tprintf("%v", dw_launch_reports))
	// A pack without a repo is left alone.
	plain := `{"task_id":"task_2","placement":{"directory_path":"/x"}}`
	testing.expect_value(t, delivery_fill_pack(dw_g(&d), d.home, plain), plain)
}

// Finding 1: a repo whose remote is a plain path on this machine.
@(test)
test_delivery_local_path_remote_works_end_to_end :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	spec.clone_url = d.origin // a bare path, no alias
	spec.remote_url = libvcs.normalize_repo_url(d.origin)
	testing.expect(t, strings.has_prefix(spec.remote_url, "file:///"), spec.remote_url)
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	_, made, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, made, detail) do return
	testing.expect(t, delivery_has_origin(dw_g(&d), clone))
	testing.expect_value(t, delivery_origin_identity(dw_g(&d), clone), spec.remote_url)
	head := dw_task_commit(&d, workdir, "local.txt", "x\n")
	q := Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = spec.remote_url, clone_url = d.origin, dest = "main", branch = spec.branch, task_id = "task_1", head = head}
	_ = dw_cmd(&d, workdir, "push", "origin", "heimdall/task_1")
	r: Delivery_Refresh
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) do testing.expect_value(t, r.state, "pushed")
	doc: Delivery_Doctor
	if dq_run(t, &d, "delivery_probe", "doctor", q, &doc) {
		for c in doc.checks do if c.name == "origin" do testing.expect(t, c.ok, c.detail)
	}
}

@(test)
test_delivery_repo_urls_accept_local_and_keep_paths_exact :: proc(t: ^testing.T) {
	for example in ([][2]string{
		{"/srv/git/origin.git", "file:///srv/git/origin.git"},
		{"file:///srv/git/origin.git/", "file:///srv/git/origin.git"},
		{"file://localhost/srv/git/origin", "file:///srv/git/origin"},
		{"/srv/./git//origin", "file:///srv/git/origin"},
		{"/srv/../etc", ""},
		{"relative/path", ""},
		{"localhost:/srv/git/origin.git", "ssh://localhost/srv/git/origin.git"},
		{"localhost:/srv/git/origin", "ssh://localhost/srv/git/origin"},
		{"git@GitHub.com:o/r.git", "ssh://github.com/o/r"},
		{"git://localhost/origin.git", "git://localhost/origin"},
		{"https://u:p@Example.com/o/r.git", "https://example.com/o/r"},
	}) {
		testing.expect_value(t, libvcs.normalize_repo_url(example[0]), example[1])
	}
	// Remote normalisation never reports local paths; host:/path no longer
	// doubles its slash.
	testing.expect_value(t, libvcs.normalize_remote_url("/srv/git/origin"), "")
	testing.expect_value(t, libvcs.normalize_remote_url("localhost:/srv/git/origin.git"), "ssh://localhost/srv/git/origin")
}

// #19: a failed push says why (Git writes its errors to stderr, which the
// process starter discards unless the runner joins it).
@(test)
test_delivery_git_errors_keep_the_reason :: proc(t: ^testing.T) {
	missing := "/nonexistent-heimdall-dir"
	quiet, qcode := wd_git_call(delivery_git(), missing, {"status"})
	loud, lcode := wd_git_call_errors(delivery_git(), missing, {"status"})
	testing.expect(t, qcode != 0 && lcode != 0)
	testing.expect_value(t, strings.trim_space(quiet), "")
	testing.expect(t, strings.contains(loud, "cannot change to"), loud)
	// A runner without run_errors behaves like wd_git_call.
	_, plain := wd_git_call_errors(WD_Git{run = wd_git_process}, missing, {"status"})
	testing.expect(t, plain != 0)
}

@(test)
test_delivery_merge_push_failure_names_the_git_error :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	spec.clone_url = d.origin
	spec.remote_url = libvcs.normalize_repo_url(d.origin)
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	_, made, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, made, detail) do return
	_ = dw_task_commit(&d, workdir, "x.txt", "x\n")
	// The origin disappears: the merge cannot fetch or push, and says so.
	testing.expect(t, os.rename(d.origin, strings.concatenate({d.origin, ".gone"}, context.temp_allocator)) == nil)
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	testing.expect(t, !r.ok)
	testing.expect(t, strings.contains(r.detail, "does not appear to be a git repository") || strings.contains(r.detail, "not a git repository"), r.detail)
}

// #20: a read-only origin on disk fails the push-access check (a dry run
// cannot see it). Root writes everywhere, so this runs as a normal user only.
@(test)
test_delivery_doctor_sees_a_read_only_origin :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	testing.expect_value(t, delivery_unwritable(d.origin), "")
	when ODIN_OS != .Windows {
		if posix.geteuid() == 0 do return
		objects := strings.concatenate({d.origin, "/objects"}, context.temp_allocator)
		testing.expect(t, os.chmod(objects, {.Read_User, .Execute_User, .Read_Group, .Execute_Group}) == nil)
		defer _ = os.chmod(objects, {.Read_User, .Write_User, .Execute_User})
		testing.expect(t, strings.has_suffix(delivery_unwritable(d.origin), "/objects"), delivery_unwritable(d.origin))
	}
}

// #16 and re-created worktrees: a task's own work starts where its head
// leaves the destination, not where its branch began.
@(test)
test_delivery_worktree_base_follows_the_destination :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	clone := delivery_managed_clone_path(d.home, spec.repo_id)
	workdir := delivery_worktree_path(d.home, spec, "task_1")
	start, made, detail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, made, detail) do return
	testing.expect_value(t, delivery_worktree_base(dw_g(&d), workdir), start)
	_ = dw_task_commit(&d, workdir, "mine.txt", "mine\n")
	// Someone else lands on main; the task merges main in (as after a conflict).
	_ = dw_cmd(&d, d.seed, "fetch", "origin")
	dw_write(&d, d.seed, "theirs.txt", "theirs\n")
	_ = dw_cmd(&d, d.seed, "add", "theirs.txt")
	_ = dw_cmd(&d, d.seed, "commit", "-m", "theirs")
	_ = dw_cmd(&d, d.seed, "push", "origin", "HEAD:main")
	_ = dw_cmd(&d, workdir, "fetch", "origin", "+refs/heads/main:refs/remotes/origin/main")
	_ = dw_cmd(&d, workdir, "merge", "--no-edit", "origin/main")
	main_tip := dw_cmd(&d, workdir, "rev-parse", "origin/main")
	testing.expect_value(t, delivery_worktree_base(dw_g(&d), workdir), main_tip)
	testing.expect_value(t, dw_cmd(&d, workdir, "rev-list", "--count", strings.concatenate({main_tip, "..HEAD"}, context.temp_allocator)), "2") // mine + the merge
	// The worktree is deleted and made again on the existing branch.
	_ = os.remove_all(workdir)
	_, again, adetail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, again, adetail) do return
	testing.expect_value(t, delivery_worktree_base(dw_g(&d), workdir), main_tip)
}

@(private = "file")
dm_setup :: proc(d: ^DW, t: ^testing.T) -> (spec: Delivery_Repo_Spec, clone, workdir: string, ok: bool) {
	if !dw_open(d, t) do return
	spec = dw_spec()
	clone = delivery_managed_clone_path(d.home, spec.repo_id)
	workdir = delivery_worktree_path(d.home, spec, "task_1")
	_, made, detail := delivery_ensure_worktree(dw_g(d), d.home, spec, "task_1", clone, workdir)
	return spec, clone, workdir, testing.expect(t, made, detail)
}

@(private = "file")
dm_origin_main :: proc(d: ^DW) -> string {
	return dw_cmd(d, d.origin, "rev-parse", "refs/heads/main")
}

// #24a: the approved commit lands even when the task branch is gone.
@(test)
test_delivery_merge_lands_the_approved_commit_without_its_branch :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, workdir, ok := dm_setup(&d, t)
	if !ok do return
	approved := dw_task_commit(&d, workdir, "q.txt", "q\n")
	_ = dw_cmd(&d, clone, "worktree", "remove", "--force", workdir)
	_ = dw_cmd(&d, clone, "branch", "-D", spec.branch)
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, "", approved)
	testing.expect(t, r.ok, r.detail)
	testing.expect_value(t, r.mode, "fast-forward")
	testing.expect_value(t, dm_origin_main(&d), approved)
}

@(test)
test_delivery_merge_fails_when_the_approved_commit_is_gone :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, _, ok := dm_setup(&d, t)
	if !ok do return
	before := dm_origin_main(&d)
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, "", strings.repeat("c", 40, context.temp_allocator))
	testing.expect(t, !r.ok && !r.conflict)
	testing.expect(t, strings.contains(r.detail, "approved commit ccccccc is not on this machine"), r.detail)
	testing.expect_value(t, dm_origin_main(&d), before)
}

// #26: work already in the destination is recorded, not merged again.
@(test)
test_delivery_merge_reports_work_already_landed :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, workdir, ok := dm_setup(&d, t)
	if !ok do return
	approved := dw_task_commit(&d, workdir, "p.txt", "p\n")
	_ = dw_cmd(&d, workdir, "push", "origin", spec.branch)
	// Cherry-picked onto main by hand, after an unrelated commit.
	_ = dw_cmd(&d, d.seed, "fetch", "origin", spec.branch)
	dw_write(&d, d.seed, "other.txt", "other\n")
	_ = dw_cmd(&d, d.seed, "add", "other.txt")
	_ = dw_cmd(&d, d.seed, "commit", "-m", "other")
	_ = dw_cmd(&d, d.seed, "cherry-pick", approved)
	_ = dw_cmd(&d, d.seed, "push", "origin", "HEAD:main")
	picked := dm_origin_main(&d)
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir, approved)
	testing.expect(t, r.ok, r.detail)
	testing.expect(t, r.mode == "already" && r.landed_via == "patch", fmt.tprintf("%s %s", r.mode, r.landed_via))
	testing.expect_value(t, dm_origin_main(&d), picked) // no empty merge commit
	// Merged by hand: ancestry, and the approved commit is the landed sha.
	// (The landed merge tidied the task's worktree and branch away.)
	_, again, adetail := delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, again, adetail) do return
	approved2 := dw_task_commit(&d, workdir, "n.txt", "n\n")
	_ = dw_cmd(&d, workdir, "push", "--force", "origin", spec.branch)
	_ = dw_cmd(&d, d.seed, "fetch", "origin", spec.branch)
	_ = dw_cmd(&d, d.seed, "merge", "--no-edit", approved2)
	_ = dw_cmd(&d, d.seed, "push", "origin", "HEAD:main")
	merged := dm_origin_main(&d)
	r = delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, "", approved2)
	testing.expect(t, r.ok && r.mode == "already" && r.landed_via == "ancestry" && r.head == approved2, fmt.tprintf("%v", r))
	testing.expect_value(t, dm_origin_main(&d), merged)
}

// Unreviewed commits made after approval are not merged.
@(test)
test_delivery_merge_takes_only_the_approved_commit :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, workdir, ok := dm_setup(&d, t)
	if !ok do return
	approved := dw_task_commit(&d, workdir, "a.txt", "a\n")
	later := dw_task_commit(&d, workdir, "b.txt", "b\n")
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir, approved)
	testing.expect(t, r.ok, r.detail)
	testing.expect_value(t, dm_origin_main(&d), approved)
	_, reached := wd_git_call(dw_g(&d), d.origin, {"merge-base", "--is-ancestor", later, "refs/heads/main"})
	testing.expect(t, reached != 0, "an unapproved commit reached main")
}

// Phase 4: a folder chain moved to a local-only repo. The folder itself is
// the clone (the hub's hint names it), a task already checked out in the old
// chain-folder worktree keeps it, and the merge finds the folder by the hint.
@(test)
test_delivery_folder_chain_keeps_its_folder_and_worktree :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	folder := d.seed
	_ = dw_cmd(&d, folder, "remote", "remove", "origin")
	old := fmt.tprintf("%s/.heimdall/worktrees/task_1", folder)
	// Folder chains keep .heimdall/ out of the main checkout (as the old engine set up).
	dw_write(&d, folder, ".git/info/exclude", ".heimdall/\n")
	_ = dw_cmd(&d, folder, "worktree", "add", "-b", "heimdall/task_1", old, "main")
	dw_write(&d, old, "app.txt", "two\n")
	_ = dw_cmd(&d, old, "commit", "-am", "task work")
	head := dw_cmd(&d, old, "rev-parse", "HEAD")
	spec := Delivery_Repo_Spec{repo_id = "repo_local1", name = "seed", vcs = "git", clone_url = folder, dest = "main", branch = "heimdall/task_1"}
	testing.expect(t, delivery_hint_is_the_repo(folder, spec))
	testing.expect(t, !delivery_hint_is_the_repo(d.origin, spec))
	clone, exists := delivery_resolve_clone(dw_g(&d), d.home, spec, folder)
	testing.expect(t, exists)
	testing.expect_value(t, clone, folder)

	repo_json := strings.concatenate({`"repo":{"repo_id":"repo_local1","name":"seed","vcs":"git","remote_url":"","clone_url":"`, folder, `","dest":"main","branch":"heimdall/task_1"}`}, context.temp_allocator)
	pack := strings.concatenate({`{"task_id":"task_1","placement":{"directory_path":"`, folder, `",`, repo_json, `}}`}, context.temp_allocator)
	filled := delivery_fill_pack(dw_g(&d), d.home, pack)
	place, _ := jsonx.extract_raw_object(filled, "placement", true, context.temp_allocator)
	testing.expect_value(t, jsonx.extract_string(place, "workdir", "", true, context.temp_allocator), old)

	os.set_env("HEIMDALL_DELIVERY_HOME", d.home)
	defer os.unset_env("HEIMDALL_DELIVERY_HOME")
	cmd := strings.concatenate({`{"type":"taskv2_merge_worktree","task_id":"task_1","repo_id":"repo_local1","dest":"main","remote_url":"","clone_url":"`, folder,
		`","branch":"heimdall/task_1","head":"`, head, `","clone_hint":"`, folder, `"}`}, context.temp_allocator)
	r, handled := delivery_handle_merge(cmd)
	testing.expect(t, handled)
	testing.expect(t, r.ok, r.detail)
	testing.expect_value(t, dw_cmd(&d, folder, "rev-parse", "main"), head)
}

// R3-2 / R3-1: a machine query names the folder (clone_hint), so refresh
// finds a folder repo without a link, and reports the folder's origin.
@(test)
test_delivery_refresh_uses_the_hint_and_reports_the_origin :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	q := Delivery_Query{op = "refresh", repo_id = "repo_fold1", name = "seed", clone_url = d.seed, dest = "main", branch = "heimdall/task_9", task_id = "task_9"}
	_, refused := delivery_probe_refresh(dw_g(&d), d.home, q)
	testing.expect_value(t, refused, "the repo is not cloned on this machine yet")
	q.clone_hint = d.seed
	data, err := delivery_probe_refresh(dw_g(&d), d.home, q)
	testing.expect_value(t, err, "")
	testing.expect_value(t, jsonx.extract_string(data, "clone_path", "", true, context.temp_allocator), d.seed)
	testing.expect_value(t, jsonx.extract_string(data, "clone_origin_url", "", true, context.temp_allocator), DW_URL)
}

// R4-6: completing a task that made no commits merges nothing and lands
// nothing, even when the destination moved on (another task's commit).
@(test)
test_delivery_merge_of_a_branch_with_no_work_lands_nothing :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, workdir, ok := dm_setup(&d, t)
	if !ok do return
	dw_write(&d, d.seed, "other.txt", "other\n")
	_ = dw_cmd(&d, d.seed, "add", "other.txt")
	_ = dw_cmd(&d, d.seed, "commit", "-m", "another task")
	_ = dw_cmd(&d, d.seed, "push", "origin", "HEAD:main")
	before := dm_origin_main(&d)
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir, "")
	testing.expect(t, r.ok, r.detail)
	testing.expect_value(t, r.mode, "none")
	testing.expect_value(t, r.head, "")
	testing.expect_value(t, r.landed_via, "")
	testing.expect_value(t, dm_origin_main(&d), before)
}

// R4-1: a done task whose branch was deleted after its merge is landed when
// the commit the hub knows is in the destination; never "no changes".
@(test)
test_delivery_refresh_of_a_merged_task_without_its_branch :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	spec, clone, workdir, ok := dm_setup(&d, t)
	if !ok do return
	head := dw_task_commit(&d, workdir, "done.txt", "done\n")
	r := delivery_merge(dw_g(&d), d.home, spec, "task_1", clone, workdir, head)
	if !testing.expect(t, r.ok, r.detail) do return
	testing.expect(t, !delivery_branch_exists(dw_g(&d), clone, spec.branch))
	q := Delivery_Query{op = "refresh", repo_id = spec.repo_id, name = spec.name, remote_url = spec.remote_url, clone_url = spec.clone_url,
		dest = "main", branch = spec.branch, task_id = "task_1", head = head}
	data, err := delivery_probe_refresh(dw_g(&d), d.home, q)
	testing.expect_value(t, err, "")
	testing.expect_value(t, jsonx.extract_string(data, "state", "", true, context.temp_allocator), "landed")
	testing.expect_value(t, jsonx.extract_string(data, "landed_via", "", true, context.temp_allocator), "ancestry")
	testing.expect_value(t, jsonx.extract_string(data, "default_branch", "", true, context.temp_allocator), "main")
}

// R7-1: an accepted submit pins its head on the task's own branch even when the
// old engine's registration (which carried submitted_commits) is gone. A
// shared checkout on another branch is not pinned.
@(test)
test_delivery_submit_pins_the_task_branch_head :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	head := dw_cmd(&d, d.seed, "rev-parse", "main")
	// The Hub's reply envelope, as relayed (R8-1).
	response := `{"data":{"outcome":"in_review","task":{"task_id":"task_pin","state":"in_review"}},"meta":{"request_id":"r"}}`
	shared := fmt.tprintf(`{{"vcs":{{"head":"%s","workdir":"%s","branch":"main"}}}}`, head, d.seed)
	testing.expect(t, !bridge_taskv2_pin_after_submit(dw_g(&d), shared, response), "another branch is not pinned")
	testing.expect_value(t, dw_cmd(&d, d.seed, "for-each-ref", "refs/heimdall/tasks/task_pin/"), "")
	own := fmt.tprintf(`{{"vcs":{{"head":"%s","workdir":"%s","branch":"refs/heads/heimdall/task_pin"}}}}`, head, d.seed)
	testing.expect(t, bridge_taskv2_pin_after_submit(dw_g(&d), own, response), "the task's branch is pinned")
	testing.expect(t, strings.contains(dw_cmd(&d, d.seed, "for-each-ref", "--format=%(refname)", "refs/heimdall/tasks/task_pin/"), head))
	other := fmt.tprintf(`{{"vcs":{{"head":"%s","workdir":"%s","branch":"heimdall/task_other"}}}}`, head, d.seed)
	testing.expect(t, !bridge_taskv2_pin_after_submit(dw_g(&d), other, response), "another task's branch is not pinned")
	carried := fmt.tprintf(`{{"vcs":{{"head":"%s","workdir":"%s","branch":"main","submitted_commits":{{"state":"complete"}}}}}}`, head, d.seed)
	testing.expect(t, bridge_taskv2_pin_after_submit(dw_g(&d), carried, `{"task":{"task_id":"task_placed"}}`), "a bare reply and placed evidence are pinned")
}

@(test)
test_project_repo_workdir_uses_a_linked_checkout_or_makes_one :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	repo := domain.Repo{repo_id = "repo_abc123", name = "tanmayv/app", vcs = "git", remote_url_norm = DW_URL, clone_url = DW_URL, default_branch = "main"}
	path := domain.project_repo_launch_path(repo, context.temp_allocator)
	testing.expect(t, domain.project_path_is_repo(path))
	testing.expect_value(t, domain.project_path_display(path), "a checkout of tanmayv/app")

	// A folder is left alone.
	folder, is_repo, ok, _ := bridge_project_repo_workdir_with(dw_g(&d), d.home, "/srv/notes", "proj_1")
	testing.expect(t, ok && !is_repo && folder == "/srv/notes")

	// No checkout on this machine: a worktree of a managed clone, reused.
	got, is_repo2, ok2, detail := bridge_project_repo_workdir_with(dw_g(&d), d.home, path, "proj_1")
	if !testing.expect(t, ok2 && is_repo2, detail) do return
	testing.expect_value(t, got, delivery_worktree_path(d.home, dw_spec(), "project-proj_1"))
	testing.expect_value(t, dw_cmd(&d, got, "symbolic-ref", "--short", "HEAD"), "heimdall/project-proj_1")
	testing.expect(t, os.exists(fmt.tprintf("%s/app.txt", got)))
	dw_write(&d, got, "draft.txt", "kept\n")
	again, _, ok3, _ := bridge_project_repo_workdir_with(dw_g(&d), d.home, path, "proj_1")
	testing.expect(t, ok3 && again == got && os.exists(fmt.tprintf("%s/draft.txt", again)), "the same checkout is reused")

	// The user's own linked checkout wins.
	testing.expect(t, delivery_links_write(d.home, repo.repo_id, d.seed))
	linked, _, ok4, _ := bridge_project_repo_workdir_with(dw_g(&d), d.home, path, "proj_1")
	testing.expect(t, ok4 && linked == d.seed, linked)

	// A local-only repo is its own folder.
	local := domain.Repo{repo_id = "repo_local1", name = "notes", vcs = "git", clone_url = d.seed, default_branch = "main"}
	own, _, ok5, ldetail := bridge_project_repo_workdir_with(dw_g(&d), d.home, domain.project_repo_launch_path(local, context.temp_allocator), "proj_2")
	testing.expect(t, ok5 && own == d.seed, ldetail)

	// Garbage is refused, not launched somewhere else.
	_, bad_repo, bad_ok, _ := bridge_project_repo_workdir_with(dw_g(&d), d.home, "heimdall-repo:{nope", "proj_1")
	testing.expect(t, bad_repo && !bad_ok)
}

// E8-F3: on a cloud bridge a conversation's checkout of a private repo is refused
// (the hub mints a repo token only for a task's work). The launch fails at once and
// says what to do; any other checkout failure keeps its own text.
@(test)
test_project_repo_workdir_on_a_cloud_bridge_without_task_work_says_a_task_is_needed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	home := fmt.tprintf("%s/.cache/heimdall-tests/e8f3-%d", os.get_env("HOME", context.temp_allocator), time.to_unix_nanoseconds(time.now()))
	defer os.remove_all(home)
	defer {
		sync.atomic_store(&bridge_remote_active, false)
		remote_git_forget()
	}
	// The clone answers as wd_git_remote does when the hub refuses the token.
	refuse :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
		for a in argv do if a == "clone" do return strings.concatenate({"fatal: ", REMOTE_GIT_NO_WORK}, context.temp_allocator), 128
		return "", 1
	}
	g := WD_Git{run = refuse, run_errors = refuse}
	repo := domain.Repo{repo_id = "repo_priv1", name = "o/private", vcs = "git", remote_url_norm = "github.com/o/private", clone_url = "https://github.com/o/private.git", default_branch = "main"}
	path := domain.project_repo_launch_path(repo, context.temp_allocator)

	sync.atomic_store(&bridge_remote_active, true)
	_, is_repo, ok, detail := bridge_project_repo_workdir_with(g, home, path, "proj_1")
	testing.expect(t, is_repo && !ok, "the conversation launch fails")
	testing.expect_value(t, detail, PROJECT_REPO_CONVERSATION_NEEDS_TASK)

	sync.atomic_store(&bridge_remote_active, false)
	_, _, local_ok, local_detail := bridge_project_repo_workdir_with(g, home, path, "proj_1")
	testing.expect(t, !local_ok, "still fails")
	testing.expectf(t, strings.has_prefix(local_detail, "could not prepare a checkout of o/private: "), "its own text: %s", local_detail)
}
