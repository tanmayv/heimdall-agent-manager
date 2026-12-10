package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Delivery details against real Git (see delivery_workspace_test.odin for the
// origin alias): commits, files, diff, branches, refresh and doctor.

dq_setup :: proc(d: ^DW, t: ^testing.T) -> (q: Delivery_Query, clone, workdir: string, ok: bool) {
	if !dw_open(d, t) do return
	spec := dw_spec()
	clone = delivery_managed_clone_path(d.home, spec.repo_id)
	workdir = delivery_worktree_path(d.home, spec, "task_1")
	base, ready, detail := delivery_ensure_worktree(dw_g(d), d.home, spec, "task_1", clone, workdir)
	if !testing.expect(t, ready, detail) do return
	q = Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = DW_URL, clone_url = DW_URL, dest = "main", branch = spec.branch, task_id = "task_1", base = base}
	return q, clone, workdir, true
}

dq_run :: proc(t: ^testing.T, d: ^DW, type, op: string, q: Delivery_Query, out: ^$T) -> bool {
	qq := q
	qq.op = op
	data, err := delivery_query_run(dw_g(d), d.home, type, qq)
	if !testing.expectf(t, err == "", "%s %s: %s", type, op, err) do return false
	return testing.expect(t, json.unmarshal_string(data, out, json.DEFAULT_SPECIFICATION, context.temp_allocator) == nil, data)
}

@(test)
test_delivery_parsers_read_git_output :: proc(t: ^testing.T) {
	files, adds, dels := delivery_parse_shortstat(" 3 files changed, 10 insertions(+), 2 deletions(-)")
	testing.expect(t, files == 3 && adds == 10 && dels == 2)
	files, adds, dels = delivery_parse_shortstat(" 1 file changed, 1 deletion(-)")
	testing.expect(t, files == 1 && adds == 0 && dels == 1)
	sha := strings.repeat("a", 40, context.temp_allocator)
	log := fmt.tprintf("\x1e%s\x1f%s\x1fAda\x1fada@x\x1f1700000000\x1fAdd the thing\n\n 2 files changed, 5 insertions(+)\n", sha, strings.repeat("b", 40, context.temp_allocator))
	commits := delivery_parse_log(log)
	if testing.expect_value(t, len(commits), 1) {
		c := commits[0]
		testing.expect(t, c.sha == sha && c.author == "Ada" && c.at == 1700000000 && c.subject == "Add the thing")
		testing.expect(t, c.files == 2 && c.adds == 5 && c.dels == 0 && len(c.parents) == 1)
	}
	numstat := delivery_parse_numstat("4\t1\tsrc/a.odin\x00-\t-\tlogo.png\x00")
	if testing.expect_value(t, len(numstat), 2) {
		testing.expect(t, numstat[0].path == "src/a.odin" && numstat[0].adds == 4 && numstat[0].dels == 1)
		testing.expect(t, numstat[1].binary)
	}
	heads := delivery_parse_ls_remote(fmt.tprintf("%s\trefs/heads/main\n%s\trefs/heads/heimdall/task_1\n%s\trefs/heads/dev\n", sha, sha, sha))
	testing.expect(t, len(heads) == 2 && heads[0].name == "dev" && heads[1].name == "main")
	testing.expect(t, !delivery_path_ok("../etc/passwd") && !delivery_path_ok("/abs") && !delivery_path_ok("-x") && delivery_path_ok("src/a b.txt"))
}

@(test)
test_delivery_refresh_state_order :: proc(t: ^testing.T) {
	testing.expect_value(t, delivery_refresh_state({landed_via = "patch", commits = 2}), "landed")
	testing.expect_value(t, delivery_refresh_state({commits = 2, pushed = true}), "pushed")
	testing.expect_value(t, delivery_refresh_state({commits = 2, dirty = true}), "not_pushed")
	testing.expect_value(t, delivery_refresh_state({dirty = true, worktree = "ready"}), "uncommitted")
	testing.expect_value(t, delivery_refresh_state({worktree = "ready"}), "working")
	testing.expect_value(t, delivery_refresh_state({}), "no_changes")
}

@(test)
test_delivery_commits_files_and_diff_come_from_the_clone :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	q, _, workdir, ok := dq_setup(&d, t)
	if !ok do return
	_ = dw_task_commit(&d, workdir, "feature.txt", "one\ntwo\n")
	dw_write(&d, workdir, "app.txt", "one\nchanged\n")
	_ = dw_cmd(&d, workdir, "commit", "-am", "Change app")
	q.head = dw_cmd(&d, workdir, "rev-parse", "HEAD")

	commits: Delivery_Commits
	if !dq_run(t, &d, "delivery_query", "commits", q, &commits) do return
	if testing.expect_value(t, len(commits.commits), 2) {
		testing.expect_value(t, commits.commits[0].subject, "Change app")
		testing.expect_value(t, commits.commits[0].adds, 1)
		testing.expect_value(t, commits.commits[1].subject, "feature.txt")
		testing.expect_value(t, commits.commits[1].author, "DW")
	}
	testing.expect_value(t, commits.base, q.base)

	files: Delivery_Files
	if !dq_run(t, &d, "delivery_query", "files", q, &files) do return
	testing.expect_value(t, len(files.files), 2)

	patch: Delivery_Patch
	qd := q
	qd.path = "app.txt"
	if !dq_run(t, &d, "delivery_query", "diff", qd, &patch) do return
	testing.expect(t, strings.contains(patch.patch, "+changed"), patch.patch)
	testing.expect(t, !patch.truncated)

	// Results are cached by SHA; the task's worktree is not needed.
	testing.expect(t, os.exists(delivery_cache_dir(d.home)))
	_ = os.remove_all(workdir)
	again: Delivery_Commits
	if dq_run(t, &d, "delivery_query", "commits", q, &again) do testing.expect_value(t, len(again.commits), 2)
	// A bad path and a missing commit explain themselves.
	qd.path = "../x"
	_, err := delivery_query_run(dw_g(&d), d.home, "delivery_query", qd)
	testing.expect(t, err != "")
	qm := q
	qm.op, qm.head = "commits", strings.repeat("c", 40, context.temp_allocator)
	_, err = delivery_query_run(dw_g(&d), d.home, "delivery_query", qm)
	testing.expect_value(t, err, "the task's commit is not on this machine")
}

@(test)
test_delivery_refresh_sees_pushes_and_outside_landings :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	q, clone, workdir, ok := dq_setup(&d, t)
	if !ok do return
	r: Delivery_Refresh
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) {
		testing.expect_value(t, r.state, "working")
		testing.expect_value(t, r.worktree, "ready")
		testing.expect_value(t, r.clone_kind, "managed")
	}
	dw_write(&d, workdir, "draft.txt", "wip\n")
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) do testing.expect_value(t, r.state, "uncommitted")
	_ = dw_cmd(&d, workdir, "add", "draft.txt")
	_ = dw_cmd(&d, workdir, "commit", "-m", "draft")
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) {
		testing.expect_value(t, r.state, "not_pushed")
		testing.expect_value(t, r.commits, 1)
		testing.expect_value(t, r.files, 1)
	}
	_ = dw_cmd(&d, workdir, "push", "origin", "heimdall/task_1")
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) do testing.expect_value(t, r.state, "pushed")
	head := dw_cmd(&d, workdir, "rev-parse", "HEAD")

	// Someone cherry-picks it onto main outside Heimdall: landed by patch.
	_ = dw_cmd(&d, d.seed, "fetch", "origin")
	dw_write(&d, d.seed, "other.txt", "unrelated\n")
	_ = dw_cmd(&d, d.seed, "add", "other.txt")
	_ = dw_cmd(&d, d.seed, "commit", "-m", "unrelated")
	_ = dw_cmd(&d, d.seed, "cherry-pick", head)
	_ = dw_cmd(&d, d.seed, "push", "origin", "main")
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) {
		testing.expect_value(t, r.state, "landed")
		testing.expect_value(t, r.landed_via, "patch")
	}
	// Without a task dest the clone's default branch is measured instead.
	nodest := q
	nodest.dest = ""
	if dq_run(t, &d, "delivery_probe", "refresh", nodest, &r) {
		testing.expect_value(t, r.state, "landed")
		testing.expect_value(t, r.landed_via, "patch")
	}

	// The worktree is deleted; the submitted head is still found, and a real
	// merge of it lands by ancestry.
	_ = os.remove_all(workdir)
	_ = dw_cmd(&d, d.seed, "merge", "--no-edit", head)
	_ = dw_cmd(&d, d.seed, "push", "origin", "main")
	q.head = head
	if dq_run(t, &d, "delivery_probe", "refresh", q, &r) {
		testing.expect_value(t, r.worktree, "missing")
		testing.expect_value(t, r.state, "landed")
		testing.expect_value(t, r.landed_via, "ancestry")
		testing.expect_value(t, r.landed_sha, head)
	}
	_ = clone
}

@(test)
test_delivery_branches_list_destinations_only :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	_ = dw_cmd(&d, d.seed, "push", "origin", "main:release", "main:heimdall/task_9")
	spec := dw_spec()
	q := Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = DW_URL, clone_url = DW_URL, dest = "main"}
	// No clone yet: the remote is asked directly.
	b: Delivery_Branches
	if dq_run(t, &d, "delivery_probe", "branches", q, &b) {
		testing.expect_value(t, b.source, "remote")
		testing.expect_value(t, len(b.branches), 2)
		testing.expect(t, b.dest == "main" && b.dest_exists)
	}
	_, _, _ = delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", delivery_managed_clone_path(d.home, spec.repo_id), delivery_worktree_path(d.home, spec, "task_1"))
	if dq_run(t, &d, "delivery_probe", "branches", q, &b) {
		testing.expect_value(t, b.source, "clone")
		names := make([dynamic]string, context.temp_allocator)
		for br in b.branches do append(&names, br.name)
		testing.expectf(t, len(names) == 2, "branches: %v", names)
		for n in names do testing.expect(t, !strings.has_prefix(n, "heimdall/"))
	}
}

@(test)
test_delivery_doctor_names_each_problem_and_its_fix :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	q := Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = DW_URL, clone_url = DW_URL, dest = "main", branch = spec.branch, task_id = "task_1"}
	doc: Delivery_Doctor
	if dq_run(t, &d, "delivery_probe", "doctor", q, &doc) {
		testing.expect(t, !doc.ok)
		testing.expect(t, len(doc.checks) == 1 && doc.checks[0].name == "clone" && strings.contains(doc.checks[0].fix, "ham-ctl repo link repo_abc123"))
	}
	q2, _, workdir, ok := dq_setup(&d, t)
	if !ok do return
	q2.head = dw_task_commit(&d, workdir, "x.txt", "x\n")
	dw_write(&d, workdir, "y.txt", "y\n")
	if dq_run(t, &d, "delivery_probe", "doctor", q2, &doc) {
		failed := make(map[string]bool, context.temp_allocator)
		for c in doc.checks do if !c.ok do failed[c.name] = true
		testing.expectf(t, failed["committed"] && failed["pushed"] && len(failed) == 2, "checks: %v", doc.checks)
		for c in doc.checks do if c.name == "push access" do testing.expect(t, c.ok, c.detail)
	}
	// No destination from the hub: the destination and push checks still run,
	// against the clone's default branch.
	q2.dest = ""
	if dq_run(t, &d, "delivery_probe", "doctor", q2, &doc) {
		names := make(map[string]bool, context.temp_allocator)
		for c in doc.checks do names[c.name] = true
		testing.expectf(t, names["destination"] && names["push access"], "checks: %v", doc.checks)
	}
}

@(test)
test_delivery_cache_drops_the_oldest_over_its_limit :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	value := strings.repeat("x", 100, context.temp_allocator)
	for i in 0 ..< 5 do delivery_cache_put(d.home, fmt.tprintf("k%d", i), value, limit = 450, trim = 300)
	kept := 0
	for i in 0 ..< 5 do if _, ok := delivery_cache_get(d.home, fmt.tprintf("k%d", i)); ok do kept += 1
	testing.expect(t, kept >= 1 && kept <= 4)
	_, newest := delivery_cache_get(d.home, "k4")
	testing.expect(t, newest)
	testing.expect_value(t, delivery_query_reply("c1", "delivery_query_result", "", "boom"), `{"type":"delivery_query_result","command_id":"c1","ok":false,"error":"boom"}`)
}

// #17: a destination that origin does not have is reported, not presented
// as the repo default.
@(test)
test_delivery_branches_flag_a_missing_destination :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	_, _, _ = delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", delivery_managed_clone_path(d.home, spec.repo_id), delivery_worktree_path(d.home, spec, "task_1"))
	q := Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = DW_URL, clone_url = DW_URL, dest = "no-such-branch"}
	b: Delivery_Branches
	if dq_run(t, &d, "delivery_probe", "branches", q, &b) {
		testing.expect_value(t, b.dest, "no-such-branch")
		testing.expect(t, !b.dest_exists)
		testing.expect(t, b.default_branch != "no-such-branch", b.default_branch)
	}
}

// #31: an empty destination resolves to origin's default branch.
@(test)
test_delivery_branches_resolve_an_empty_destination :: proc(t: ^testing.T) {
	d: DW
	defer dw_close(&d)
	if !dw_open(&d, t) do return
	spec := dw_spec()
	_, _, _ = delivery_ensure_worktree(dw_g(&d), d.home, spec, "task_1", delivery_managed_clone_path(d.home, spec.repo_id), delivery_worktree_path(d.home, spec, "task_1"))
	q := Delivery_Query{repo_id = spec.repo_id, name = spec.name, remote_url = DW_URL, clone_url = DW_URL, dest = ""}
	b: Delivery_Branches
	if dq_run(t, &d, "delivery_probe", "branches", q, &b) {
		testing.expect(t, b.dest == "main" && b.dest_exists && b.default_branch == "main", fmt.tprintf("%v", b))
	}
}
