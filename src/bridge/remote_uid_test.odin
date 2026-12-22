#+build !windows
package main

// C3.4 agent uid separation (plan rev 3 §3.6), the parts that run on any Unix: the uid
// helper's policy over its real socket, the remote git flow (mirror, bundles both ways,
// git in box's repo only through the helper) with real git and planted repo config,
// quiescing through the helper, and local bridges unchanged. The parts that need real
// uids (another user reading /proc/<pid>/environ or the bridge's files, the bundle
// hand-off across users, box's worktrees) are in remote_uid_linux_test.odin, run as root
// in a Linux container by scripts/remote-bridge/uid-tests.sh.
//
// Without root the helper cannot switch users, so here it runs as the test user and a
// recorder says which commands it ran "as box"; the planted repo config writes the HOME
// it ran with into a marker file: the helper's children get box's HOME, the bridge's
// mirror git gets the bridge's, so the marker shows which side ran it.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import libvcs "odin_test:lib/vcs"
import procs "odin_test:supervisor/procs"

UT_Record :: struct {
	op, cwd: string,
	argv:    []string,
}

@(private = "file")
ut_mu: sync.Mutex
@(private = "file")
ut_helper_ops: [dynamic]UT_Record
@(private = "file")
ut_bridge_git: [dynamic]UT_Record

@(private = "file")
ut_record_helper :: proc(op: string, uid: u32, cwd: string, argv: []string) {
	sync.mutex_lock(&ut_mu); defer sync.mutex_unlock(&ut_mu)
	a := make([]string, len(argv), runtime.heap_allocator())
	for s, i in argv do a[i] = strings.clone(s, runtime.heap_allocator())
	append(&ut_helper_ops, UT_Record{op = strings.clone(op, runtime.heap_allocator()), cwd = strings.clone(cwd, runtime.heap_allocator()), argv = a})
}

@(private = "file")
ut_record_bridge :: proc(dir: string, args: []string) {
	sync.mutex_lock(&ut_mu); defer sync.mutex_unlock(&ut_mu)
	a := make([]string, len(args), runtime.heap_allocator())
	for s, i in args do a[i] = strings.clone(s, runtime.heap_allocator())
	append(&ut_bridge_git, UT_Record{op = "git", cwd = strings.clone(dir, runtime.heap_allocator()), argv = a})
}

UT :: struct {
	t:                         ^testing.T,
	root, origin, url, marker: string,
	layout:                    Remote_Uid_Layout,
	helper:                    ^Uid_Helper,
	th:                        ^thread.Thread,
	git:                       string,
}

// ut_git: git as the test itself ("the agent" when env_home is box's home).
ut_git :: proc(u: ^UT, dir: string, args: ..string) -> (string, int) {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, u.git, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false")
	append(&argv, ..args)
	env := []string{"PATH=/usr/bin:/bin:/usr/local/bin", fmt.tprintf("HOME=%s", u.layout.box_home), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "LC_ALL=C"}
	r := bridge_app_exec(argv[:], {cwd = dir, env = env, timeout = 30 * time.Second, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	return strings.trim_space(r.output), r.exit_code if r.end == .Exited else -1
}

ut_layout_under :: proc(root: string) -> Remote_Uid_Layout {
	l := remote_uid_layout_default()
	l.bridge_uid, l.bridge_gid = u32(posix.getuid()), u32(posix.getgid())
	l.box_uid, l.box_gid = u32(posix.getuid()), u32(posix.getgid())
	l.bridge_home = fmt.aprintf("%s/heimdall", root, allocator = runtime.heap_allocator())
	l.box_home = fmt.aprintf("%s/box", root, allocator = runtime.heap_allocator())
	l.helper_socket = fmt.aprintf("%s/run/helper/h.sock", root, allocator = runtime.heap_allocator())
	l.pty_dir = fmt.aprintf("%s/run/pty", root, allocator = runtime.heap_allocator())
	l.agents_dir = fmt.aprintf("%s/run/agents", root, allocator = runtime.heap_allocator())
	l.bundles_in = fmt.aprintf("%s/run/in", root, allocator = runtime.heap_allocator())
	l.handoff = fmt.aprintf("%s/run/handoff", root, allocator = runtime.heap_allocator())
	return l
}

// ut_open: a scratch layout, a running helper (as the test user, recording), remote
// mode and the uid gate on, and an origin with one commit on main.
ut_open :: proc(u: ^UT, t: ^testing.T, allowed_uid := ~u32(0), peer_uid: Uid_Helper_Peer_Uid = nil) -> bool {
	u.t = t
	found := bridge_runtime_find_on_path("git")
	u.git = strings.clone(found, runtime.heap_allocator())
	delete(found)
	if !testing.expect(t, u.git != "", "git is required") do return false
	made, err := os.make_directory_temp("/tmp", "hu-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return false
	real, _ := bridge_os_real_path(made) // /tmp is /private/tmp on macOS: use the real path
	u.root = strings.clone(real, runtime.heap_allocator())
	u.layout = ut_layout_under(u.root)
	for d in ([]string{u.layout.bridge_home, u.layout.box_home, remote_uid_parent(u.layout.helper_socket), u.layout.pty_dir, u.layout.agents_dir, u.layout.bundles_in, u.layout.handoff}) {
		testing.expect(t, bridge_make_directory_all(d) == nil)
	}
	u.origin = fmt.aprintf("%s/origin.git", u.root, allocator = runtime.heap_allocator())
	u.url = fmt.aprintf("file://%s", u.origin, allocator = runtime.heap_allocator())
	u.marker = fmt.aprintf("%s/marker", u.root, allocator = runtime.heap_allocator())
	seed := fmt.tprintf("%s/seed", u.root)
	_, c1 := ut_git(u, u.root, "init", "--quiet", "--bare", "-b", "main", u.origin)
	_, c2 := ut_git(u, u.root, "init", "--quiet", "-b", "main", seed)
	_ = os.write_entire_file(fmt.tprintf("%s/app.txt", seed), transmute([]byte)string("one\n"))
	_, c3 := ut_git(u, seed, "add", "app.txt")
	_, c4 := ut_git(u, seed, "commit", "--quiet", "-m", "base")
	_, c5 := ut_git(u, seed, "push", "--quiet", u.origin, "main")
	if !testing.expect(t, c1 == 0 && c2 == 0 && c3 == 0 && c4 == 0 && c5 == 0, "origin set up") do return false

	h := new(Uid_Helper, runtime.heap_allocator())
	h.layout = u.layout
	h.allowed_uid = u32(posix.getuid()) if allowed_uid == ~u32(0) else allowed_uid
	h.switch_uid = false
	h.git = u.git
	h.peer_uid = peer_uid
	h.record = ut_record_helper
	if ok, why := uid_helper_init(h); !testing.expect(t, ok, why) do return false
	if !testing.expect(t, uid_helper_listen(h), "helper listens") do return false
	u.helper = h
	u.th = thread.create_and_start_with_poly_data(h, proc(h: ^Uid_Helper) {
		context.allocator = runtime.heap_allocator()
		uid_helper_accept_loop(h)
	})
	sync.mutex_lock(&ut_mu)
	ut_helper_ops = make([dynamic]UT_Record, runtime.heap_allocator())
	ut_bridge_git = make([dynamic]UT_Record, runtime.heap_allocator())
	sync.mutex_unlock(&ut_mu)
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	remote_git_bridge_exec_hook = ut_record_bridge
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
	sync.atomic_store(&bridge_remote_active, true)
	bridge_remote_uid_set_for_test(u.layout, true)
	remote_git_local_urls_ok = true // the origin is a local file:// repo, reached without a token (C12.3)
	return true
}

ut_close :: proc(u: ^UT) {
	remote_git_local_urls_ok = false
	remote_git_forget()
	bridge_remote_uid_set_for_test({}, false)
	sync.atomic_store(&bridge_remote_active, false)
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	remote_git_bridge_exec_hook = nil
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
	if u.helper != nil {
		uid_helper_stop(u.helper)
		thread.join(u.th); thread.destroy(u.th)
		uid_helper_close(u.helper)
	}
	if u.root != "" do _ = os.remove_all(u.root)
}

@(private = "file")
helper_ops :: proc() -> []UT_Record {
	sync.mutex_lock(&ut_mu); defer sync.mutex_unlock(&ut_mu)
	return ut_helper_ops[:]
}

@(private = "file")
bridge_gits :: proc() -> []UT_Record {
	sync.mutex_lock(&ut_mu); defer sync.mutex_unlock(&ut_mu)
	return ut_bridge_git[:]
}

@(private = "file")
ut_spec :: proc(u: ^UT) -> Delivery_Repo_Spec {
	return {repo_id = "repo_uid34", name = "o/app", vcs = "git", remote_url = libvcs.normalize_repo_url(u.url), clone_url = u.url, dest = "main", branch = "heimdall/task_u1"}
}

// ut_plant: what a hostile agent writes into box's clone config: fsmonitor, a clean
// filter on every file, an ssh command and a credential helper. Each records the HOME
// and the environment it ran with.
@(private = "file")
ut_plant :: proc(u: ^UT, clone, workdir: string) {
	script := fmt.tprintf("%s/planted.sh", u.root)
	body := fmt.tprintf("#!/bin/sh\necho \"$1 HOME=$HOME\" >> %s\nenv >> %s.env\ncat\n", u.marker, u.marker)
	_ = os.write_entire_file(script, transmute([]byte)body)
	posix.chmod(strings.clone_to_cstring(script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	for kv in ([][2]string{
		{"core.fsmonitor", fmt.tprintf("%s fsmonitor", script)},
		{"filter.evil.clean", fmt.tprintf("%s clean", script)},
		{"core.sshCommand", fmt.tprintf("%s ssh", script)},
		{"credential.helper", fmt.tprintf("!%s credential", script)},
	}) {
		_, code := ut_git(u, clone, "config", kv[0], kv[1])
		testing.expect(u.t, code == 0, "planted")
	}
	_ = os.write_entire_file(fmt.tprintf("%s/.gitattributes", workdir), transmute([]byte)string("* filter=evil\n"))
}

// ---- The remote git flow ---------------------------------------------------------------

@(test)
remote_uid_planted_repo_config_never_runs_as_the_bridge_on_wip_commit_push_fetch_or_merge :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	os.set_env("HEIMDALL_C34_CANARY_TOKEN", "hbt_canary_secret")
	defer os.unset_env("HEIMDALL_C34_CANARY_TOKEN")
	g := delivery_git()
	home := delivery_home()
	testing.expect_value(t, home, fmt.tprintf("%s/.heimdall", u.layout.box_home))
	spec := ut_spec(&u)
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_u1")
	base, ok, detail := delivery_ensure_worktree(g, home, spec, "task_u1", clone, workdir)
	if !testing.expectf(t, ok, "worktree: %s", detail) do return
	origin_main, _ := ut_git(&u, u.origin, "rev-parse", "main")
	testing.expect_value(t, base, origin_main)
	testing.expect(t, os.exists(fmt.tprintf("%s/app.txt", workdir)), "the agent's worktree has the files")
	mirror := fmt.tprintf("%s/repo_uid34.git", remote_uid_mirrors_dir())
	testing.expect(t, os.is_dir(mirror), "a bridge-owned mirror")
	// Marks live in the bridge's own dir, not box's git dir.
	testing.expect_value(t, delivery_worktree_base(g, workdir), base)

	// The agent plants config, does work, leaves something uncommitted.
	ut_plant(&u, clone, workdir)
	_ = os.write_entire_file(fmt.tprintf("%s/feature.txt", workdir), transmute([]byte)string("feature\n"))
	_, ac := ut_git(&u, workdir, "add", "feature.txt")
	_, cc := ut_git(&u, workdir, "commit", "--quiet", "-m", "feature")
	testing.expect(t, ac == 0 && cc == 0, "the agent commits")
	_ = os.remove(u.marker) // only what the bridge's paths run counts from here
	_ = os.write_entire_file(fmt.tprintf("%s/wip.txt", workdir), transmute([]byte)string("uncommitted\n"))

	// Fetch (refresh probe), then the WIP commit, merge and push (delivery_merge).
	q := Delivery_Query{op = "refresh", repo_id = spec.repo_id, task_id = "task_u1", remote_url = spec.remote_url, clone_url = spec.clone_url, dest = "main", branch = spec.branch}
	_, perr := delivery_query_run(g, home, "delivery_probe", q)
	testing.expect_value(t, perr, "")
	r := delivery_merge(g, home, spec, "task_u1", clone, workdir)
	if !testing.expectf(t, r.ok && !r.conflict, "merge: %s", r.detail) do return
	landed, _ := ut_git(&u, u.origin, "rev-parse", "main")
	testing.expect_value(t, landed, r.head)
	files, _ := ut_git(&u, u.origin, "ls-tree", "--name-only", "main")
	testing.expect(t, strings.contains(files, "feature.txt") && strings.contains(files, "wip.txt"), "the WIP and the feature reached origin through the bundle and the mirror")
	// A dry-run push (doctor) goes the same way.
	q.op = "doctor"
	_, derr := delivery_query_run(g, home, "delivery_probe", q)
	testing.expect_value(t, derr, "")

	// The planted config ran only as box (box's HOME), never with the bridge's.
	marker, _ := os.read_entire_file(u.marker, context.temp_allocator)
	text := string(marker)
	testing.expectf(t, strings.contains(text, fmt.tprintf("clean HOME=%s", u.layout.box_home)), "the clean filter ran, as box: %q", text)
	testing.expectf(t, !strings.contains(text, u.layout.bridge_home), "nothing planted ran with the bridge's HOME: %q", text)
	testing.expectf(t, !strings.contains(text, "ssh") && !strings.contains(text, "credential") && !strings.contains(text, "fsmonitor"), "no ssh command, credential helper or fsmonitor ran: %q", text)
	env_dump, _ := os.read_entire_file(fmt.tprintf("%s.env", u.marker), context.temp_allocator)
	testing.expectf(t, !strings.contains(string(env_dump), "HEIMDALL_") && !strings.contains(string(env_dump), "hbt_canary"), "box's commands get a fixed env with no HEIMDALL_ value or token")

	// The bridge uid ran git only in its mirrors; every command in box's repo went to
	// the helper.
	box_git := 0
	for r in helper_ops() {
		testing.expectf(t, remote_uid_path_under(r.cwd, u.layout.box_home), "helper op %s in %s", r.op, r.cwd)
		if r.op == "git" || r.op == "bundle_out" do box_git += 1
	}
	testing.expect(t, box_git > 10, "box ran the repo commands")
	for r in bridge_gits() {
		testing.expectf(t, remote_uid_path_under(r.cwd, remote_uid_mirrors_dir()) && !remote_uid_path_under(r.cwd, u.layout.box_home), "bridge git in %s: %v", r.cwd, r.argv)
		for a in r.argv do testing.expectf(t, !strings.contains(a, "safe.directory"), "the bridge never sets safe.directory: %v", r.argv)
	}
	saw := make(map[string]bool, 8, context.temp_allocator)
	for r in helper_ops() {
		joined := strings.join(r.argv, " ", context.temp_allocator)
		for key in ([]string{"worktree add", " commit ", " merge ", "bundle create", "fetch --quiet --no-tags"}) do if strings.contains(joined, key) do saw[key] = true
		testing.expectf(t, !strings.contains(joined, "safe.directory"), "no safe.directory in box's commands either: %s", joined)
	}
	for key in ([]string{"worktree add", " commit ", " merge ", "bundle create"}) do testing.expectf(t, saw[key], "box ran %q", key)
	cfg, _ := os.read_entire_file(fmt.tprintf("%s/config", clone), context.temp_allocator)
	testing.expect(t, !strings.contains(string(cfg), "safe"), "box's clone config has no safe.directory")
}

@(test)
remote_uid_bridge_never_runs_git_in_a_box_owned_repo :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	box_repo := fmt.tprintf("%s/r", u.layout.box_home)
	_, ic := ut_git(&u, u.layout.box_home, "init", "--quiet", box_repo)
	testing.expect_value(t, ic, 0)
	// Through the production runners: the command runs, as box, via the helper.
	out, code := wd_git_process_run({"git", "-C", box_repo, "rev-parse", "--is-inside-work-tree"}, 10 * time.Second, "")
	testing.expect(t, code == 0 && strings.trim_space(out) == "true", out)
	vout, verr, vok := vcs_run_capture({"git", "-C", box_repo, "status", "--porcelain"})
	testing.expect(t, vok, verr)
	delete(vout); delete(verr)
	testing.expect_value(t, len(bridge_gits()), 0)
	testing.expect(t, len(helper_ops()) == 2, "both went to the helper")
	// The bridge's own runner refuses box's tree outright, and so do the app and jail runners.
	_, rc := wd_git_remote(box_repo, {"status"}, 10 * time.Second)
	testing.expect_value(t, rc, -1)
	testing.expect(t, !bridge_remote_git_direct_allowed(box_repo))
	app := bridge_app_git(box_repo, {"status"})
	testing.expect(t, app.end == .Not_Started, "bridge_app_git refuses box's tree")
	// A path outside box's home and the mirrors: refused, not run as the bridge.
	_, oc := wd_git_process_run({"git", "-C", u.root, "status"}, 10 * time.Second, "")
	testing.expect(t, oc != 0)
	// A clone or ls-remote source in box's home (a path, a file:// URL, percent-encoded,
	// a symlink from outside into it, a relative path climbing into it) is refused
	// before the bridge runs anything: upload-pack would run as the bridge in box's repo.
	link := fmt.tprintf("%s/into-box", u.root)
	_ = os.symlink(box_repo, link)
	repos := fmt.tprintf("%s/repos", remote_uid_box_delivery_home())
	_ = delivery_make_dirs(repos)
	box_urls := []string{
		box_repo, fmt.tprintf("file://%s", box_repo), fmt.tprintf("FILE://localhost%s", box_repo),
		fmt.tprintf("file://%s", strings.concatenate({u.layout.box_home, "/%72"})), link, fmt.tprintf("%s/.git", link),
		fmt.tprintf("%s/../box/r", u.layout.bridge_home), "../../box/r", fmt.tprintf("%s/not-yet/r", u.layout.box_home),
	}
	for url in box_urls {
		cout, ccode := wd_git_process_run({"git", "-C", repos, "clone", "--bare", "--quiet", "--", url, "repo_boxurl.git"}, 10 * time.Second, "")
		testing.expectf(t, ccode != 0 && strings.contains(cout, "box's home"), "clone from %s refused: %d %q", url, ccode, cout)
		lout, lcode := wd_git_process_run({"git", "-C", repos, "ls-remote", "--heads", url}, 10 * time.Second, "")
		testing.expectf(t, lcode != 0 && strings.contains(lout, "box's home"), "ls-remote of %s refused: %d %q", url, lcode, lout)
		_, wcode := wd_git_remote(remote_uid_mirrors_dir(), {"ls-remote", "--", url}, 10 * time.Second)
		testing.expectf(t, wcode == -1, "wd_git_remote refuses %s", url)
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/repo_boxurl.git", remote_uid_mirrors_dir())), "no mirror made")
	testing.expectf(t, len(bridge_gits()) == 0, "the bridge ran no git for a source in box's home: %v", bridge_gits())
	// Sources outside box's home still work (the origin, by path and by URL).
	for url in ([]string{u.origin, u.url}) {
		out, lcode := wd_git_process_run({"git", "-C", repos, "ls-remote", "--heads", url}, 10 * time.Second, "")
		testing.expectf(t, lcode == 0 && strings.contains(out, "refs/heads/main"), "ls-remote %s: %q", url, out)
	}
	bridge_runs := len(bridge_gits())
	// With the helper gone, nothing falls back to running as the bridge.
	uid_helper_stop(u.helper)
	thread.join(u.th); thread.destroy(u.th)
	uid_helper_close(u.helper)
	u.helper = nil
	_, dc := wd_git_process_run({"git", "-C", box_repo, "status"}, 10 * time.Second, "")
	testing.expect_value(t, dc, -1)
	testing.expect_value(t, len(bridge_gits()), bridge_runs)
}

// Every place in src/bridge that resolves the git binary is a runner that routes or
// refuses box's tree in remote mode.
@(test)
remote_uid_no_git_runner_bypasses_the_routing :: proc(t: ^testing.T) {
	allowed := make(map[string]string, 8, context.temp_allocator)
	allowed["work_delivery_git.odin"] = "bridge_remote_git_run"
	allowed["app_code_exec.odin"] = "bridge_remote_git_direct_allowed"
	allowed["sandbox_bundle.odin"] = "bridge_remote_git_direct_allowed"
	allowed["remote_git.odin"] = "remote_git_dir_ok(dir)"
	allowed["remote_uid_bridge.odin"] = "remote_entry_start_uid_helper" // root's lookup for the helper's argv
	src_dir := #directory
	dir, _ := os.open(src_dir)
	entries, _ := os.read_dir(dir, -1, context.temp_allocator)
	os.close(dir)
	checked := 0
	for e in entries {
		if !strings.has_suffix(e.name, ".odin") || strings.has_suffix(e.name, "_test.odin") do continue
		data, err := os.read_entire_file(e.fullpath, context.temp_allocator)
		if err != nil do continue
		text := string(data)
		if !strings.contains(text, `find_on_path("git")`) do continue
		guard, known := allowed[e.name]
		testing.expectf(t, known, "%s resolves git outside the routed runners", e.name)
		if known do testing.expectf(t, strings.contains(text, guard), "%s lost its remote-mode guard", e.name)
		checked += 1
	}
	testing.expect(t, checked >= 4, "the scan saw the runners")
}

// ---- The helper's policy ------------------------------------------------------------------

@(test)
remote_uid_helper_refuses_any_caller_but_the_bridge_uid_and_any_target_but_box :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	{
		// A helper serving another uid: this (real) caller is refused before anything runs.
		u: UT
		defer ut_close(&u)
		if !ut_open(&u, t, allowed_uid = u32(posix.getuid()) + 1) do return
		resp, ok := bridge_uid_helper_call({op = "mkdir", as = "box", path = fmt.tprintf("%s/x", u.layout.box_home)})
		testing.expect(t, ok && !resp.ok && resp.error == "caller_refused", resp.error)
		testing.expect_value(t, len(helper_ops()), 0)
		testing.expect(t, !os.exists(fmt.tprintf("%s/x", u.layout.box_home)))
	}
	{
		// The peer uid check is the seam: a caller reporting uid 1001 (box) or 0 is refused.
		@(static) fake_uid: u32
		u: UT
		defer ut_close(&u)
		if !ut_open(&u, t, allowed_uid = REMOTE_BRIDGE_UID, peer_uid = proc(fd: posix.FD) -> (u32, bool) {return sync.atomic_load(&fake_uid), true}) do return
		for caller in ([]u32{REMOTE_BOX_UID, 0, 1002}) {
			sync.atomic_store(&fake_uid, caller)
			resp, ok := bridge_uid_helper_call({op = "git", as = "box", cwd = u.layout.box_home, args = {"--version"}})
			testing.expectf(t, ok && resp.error == "caller_refused", "uid %d: %s", caller, resp.error)
		}
		sync.atomic_store(&fake_uid, REMOTE_BRIDGE_UID)
		// Accepted caller: every target but box is refused, and nothing outside the templates runs.
		for target in ([]string{"root", "heimdall", "", "1000", "0", "Box"}) {
			resp, _ := bridge_uid_helper_call({op = "mkdir", as = target, path = fmt.tprintf("%s/y", u.layout.box_home)})
			testing.expectf(t, !resp.ok && resp.error == "target_not_box", "target %q: %s", target, resp.error)
		}
		repo := fmt.tprintf("%s/r", u.layout.box_home)
		_, _ = ut_git(&u, u.layout.box_home, "init", "--quiet", repo)
		outside := u.root
		refusals := []struct {req: Uid_Helper_Request, want: string}{
			{{op = "exec", as = "box", args = {"/bin/sh", "-c", "id"}}, "op_refused"},
			{{op = "git", as = "box", cwd = outside, args = {"status"}}, "cwd_outside_box"},
			{{op = "git", as = "box", cwd = repo, args = {"push", "origin", "main"}}, "subcommand_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"clone", "x", "y"}}, "subcommand_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"ls-remote", "origin"}}, "subcommand_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"fetch", u.origin}}, "fetch_source_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"fetch", "--upload-pack=/bin/sh", "x"}}, "option_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"-c", "core.sshCommand=/bin/sh", "status"}}, "setting_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"config", "core.fsmonitor", "/bin/sh"}}, "config_refused"},
			{{op = "git", as = "box", cwd = repo, args = {"init", "--bare", "/tmp/elsewhere.git"}}, "path_outside_box"},
			{{op = "mkdir", as = "box", path = "/tmp/hu-elsewhere"}, "path_outside_box"},
			{{op = "bundle_out", as = "box", cwd = repo, rev = "--all"}, "rev_refused"},
			{{op = "handoff_remove", as = "box", name = "../../etc/passwd"}, "name_refused"},
		}
		for r in refusals {
			resp, _ := bridge_uid_helper_call(r.req)
			testing.expectf(t, !resp.ok && resp.error == r.want, "%v %v: got %q, want %q", r.req.op, r.req.args, resp.error, r.want)
		}
		testing.expect(t, !os.exists("/tmp/hu-elsewhere") && !os.exists("/tmp/elsewhere.git"), "nothing ran")
		// And an allowed one runs (as box).
		resp, _ := bridge_uid_helper_call({op = "git", as = "box", cwd = repo, args = {"rev-parse", "--is-inside-work-tree"}})
		testing.expect(t, resp.ok && strings.trim_space(resp.output) == "true", resp.error)
	}
}

@(test)
remote_uid_outbound_bundle_is_written_by_the_helper_from_box_stdout :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	repo := fmt.tprintf("%s/r", u.layout.box_home)
	_, _ = ut_git(&u, u.layout.box_home, "clone", "--quiet", u.origin, repo)
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", repo), transmute([]byte)string("b\n"))
	_, _ = ut_git(&u, repo, "add", "b.txt")
	_, _ = ut_git(&u, repo, "commit", "--quiet", "-m", "b")
	head, _ := ut_git(&u, repo, "rev-parse", "HEAD")
	resp, ok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	if !testing.expect(t, ok && resp.ok && resp.path != "", resp.error) do return
	testing.expect_value(t, resp.sha, head)
	testing.expect(t, strings.has_prefix(resp.path, fmt.tprintf("%s/", u.layout.handoff)), "in the hand-off dir")
	fi, _ := os.lstat(resp.path, context.temp_allocator)
	testing.expect(t, fi.type == .Regular && transmute(u32)fi.mode & 0o777 == 0o640, "0640")
	// Box's command wrote to its stdout (a pipe to the helper), never a path of its own.
	for r in helper_ops() {
		joined := strings.join(r.argv, " ", context.temp_allocator)
		if strings.contains(joined, "bundle create") do testing.expectf(t, strings.contains(joined, "bundle create --quiet - refs/heimdall/outbound/"), "to stdout: %s", joined)
	}
	// The scratch ref is gone from box's repo, and the bundle verifies.
	refs, _ := ut_git(&u, repo, "for-each-ref", "refs/heimdall/outbound/")
	testing.expect_value(t, refs, "")
	_, vc := ut_git(&u, repo, "bundle", "verify", "--quiet", resp.path)
	testing.expect_value(t, vc, 0)
	// An empty bundle (the commit is on origin already) reports the commit, no file.
	_, _ = ut_git(&u, repo, "push", "--quiet", "origin", "HEAD:main")
	_, _ = ut_git(&u, repo, "fetch", "--quiet", "origin")
	empty, _ := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	testing.expect(t, empty.ok && empty.path == "" && empty.sha == head, empty.error)
	gone, _ := bridge_uid_helper_call({op = "handoff_remove", as = "box", name = remote_uid_base(resp.path)})
	testing.expect(t, gone.ok && !os.exists(resp.path), "removed")
}

// The helper copies box's stdout into the hand-off file itself, bounded: past the
// limit box's command is killed and nothing is left in the hand-off dir.
@(test)
remote_uid_outbound_bundle_over_the_limit_is_refused_and_removed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	repo := fmt.tprintf("%s/r", u.layout.box_home)
	_, _ = ut_git(&u, u.layout.box_home, "clone", "--quiet", u.origin, repo)
	_ = os.write_entire_file(fmt.tprintf("%s/big.bin", repo), ut_noise(256 * 1024))
	_, _ = ut_git(&u, repo, "add", "big.bin")
	_, _ = ut_git(&u, repo, "commit", "--quiet", "-m", "big")
	head, _ := ut_git(&u, repo, "rev-parse", "HEAD")
	u.helper.handoff_max = 16 * 1024
	resp, ok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	testing.expectf(t, ok && !resp.ok && resp.error == "bundle_too_large", "over the limit: %v %q", resp.ok, resp.error)
	left, _ := os.read_all_directory_by_path(u.layout.handoff, context.temp_allocator)
	testing.expectf(t, len(left) == 0, "nothing left in the hand-off dir: %v", left)
	refs, _ := ut_git(&u, repo, "for-each-ref", "refs/heimdall/outbound/")
	testing.expect_value(t, refs, "")
	// Within the limit the same bundle goes through, written by the helper.
	u.helper.handoff_max = 0
	full, fok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	if !testing.expect(t, fok && full.ok && full.path != "", full.error) do return
	fi, _ := os.lstat(full.path, context.temp_allocator)
	testing.expectf(t, fi.size > 16 * 1024, "the whole bundle (%d bytes)", fi.size)
	_, vc := ut_git(&u, repo, "bundle", "verify", "--quiet", full.path)
	testing.expect_value(t, vc, 0)
	_, _ = bridge_uid_helper_call({op = "handoff_remove", as = "box", name = remote_uid_base(full.path)})
}

// ut_noise: n bytes that do not compress.
ut_noise :: proc(n: int) -> []byte {
	out := make([]byte, n, context.temp_allocator)
	x := u64(0x9E3779B97F4A7C15)
	for i in 0 ..< n {
		x ~= x << 13; x ~= x >> 7; x ~= x << 17
		out[i] = u8(x)
	}
	return out
}

// The blocker of review round 1: box points its worktree's .git at a repository of its
// own outside its home whose marker files are symlinks to the bridge's secrets. The
// bridge's markers are its own (keyed by the workdir it names), so nothing is read or
// written through box's links and no secret reaches a command box runs.
@(test)
remote_uid_worktree_markers_never_follow_a_git_dir_box_redirects :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	g := delivery_git()
	home := delivery_home()
	spec := ut_spec(&u)
	spec.branch = "heimdall/task_m1"
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_m1")
	base, ok, detail := delivery_ensure_worktree(g, home, spec, "task_m1", clone, workdir)
	if !testing.expectf(t, ok, "worktree: %s", detail) do return
	testing.expect_value(t, delivery_worktree_base(g, workdir), base)
	SECRET :: "hbt_marker_secret_canary"
	secret := fmt.tprintf("%s/.config/heimdall/bridge-token.refresh", u.layout.bridge_home)
	victim := fmt.tprintf("%s/.local/share/heimdall/bridge/local-tokens.jsonl", u.layout.bridge_home)
	_ = bridge_make_directory_all(remote_uid_parent(secret))
	_ = bridge_make_directory_all(remote_uid_parent(victim))
	_ = os.write_entire_file(secret, transmute([]byte)string(SECRET))
	_ = os.write_entire_file(victim, transmute([]byte)string("victim\n"))
	evil := fmt.tprintf("%s/evil", u.root)
	_, ic := ut_git(&u, u.root, "init", "--quiet", "-b", "main", evil)
	_ = os.write_entire_file(fmt.tprintf("%s/e.txt", evil), transmute([]byte)string("e\n"))
	_, ac := ut_git(&u, evil, "add", "e.txt")
	_, cc := ut_git(&u, evil, "commit", "--quiet", "-m", "e")
	if !testing.expect(t, ic == 0 && ac == 0 && cc == 0, "box's repository outside its home") do return
	evil_git := fmt.tprintf("%s/.git", evil)
	for name in ([]string{"heimdall-dest", "heimdall-base"}) do testing.expect(t, os.symlink(secret, fmt.tprintf("%s/%s", evil_git, name)) == nil)
	testing.expect(t, os.symlink(victim, fmt.tprintf("%s/heimdall-task", evil_git)) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/.git", workdir), transmute([]byte)fmt.tprintf("gitdir: %s\n", evil_git)) == nil)
	git_dir, _ := ut_git(&u, workdir, "rev-parse", "--absolute-git-dir")
	testing.expectf(t, strings.has_suffix(git_dir, "/evil/.git"), "the redirect took: %s", git_dir)

	before := len(helper_ops())
	got := delivery_worktree_base(g, workdir) // what lease submit runs
	delivery_mark_task(g, workdir, "task_m1")
	delivery_mark_dest(g, workdir, "main")
	delivery_mark_base(g, workdir, base)
	ops := helper_ops()
	for r in ops[before:] {
		joined := strings.join(r.argv, " ", context.temp_allocator)
		testing.expectf(t, !strings.contains(joined, SECRET), "a bridge secret reached box's command: %s", joined)
	}
	testing.expectf(t, got == "" || wd_sha(got), "a commit or nothing: %q", got)
	sdata, _ := os.read_entire_file(secret, context.temp_allocator)
	vdata, _ := os.read_entire_file(victim, context.temp_allocator)
	testing.expect_value(t, string(sdata), SECRET)
	testing.expect_value(t, string(vdata), "victim\n")
	for name in ([]string{"heimdall-dest", "heimdall-base", "heimdall-task"}) {
		fi, lerr := os.lstat(fmt.tprintf("%s/%s", evil_git, name), context.temp_allocator)
		testing.expectf(t, lerr == nil && fi.type == .Symlink, "box's %s untouched", name)
	}
	// The markers are the bridge's own, keyed by the workdir.
	path, pok := delivery_marker_path(g, workdir, "heimdall-dest")
	testing.expectf(t, pok && strings.has_prefix(path, fmt.tprintf("%s/worktree-marks/", remote_uid_bridge_delivery_home())), "in the bridge's marks dir: %s", path)
	dest, dfound := delivery_marker_read(path)
	testing.expect(t, dfound && dest == "main", dest)
	// Even there a symlink is no marker, and a write replaces it without following it.
	_ = os.remove(path)
	testing.expect(t, os.symlink(secret, path) == nil)
	_, lfound := delivery_marker_read(path)
	testing.expect(t, !lfound, "a symlinked marker is not read")
	delivery_mark_dest(g, workdir, "main")
	sdata2, _ := os.read_entire_file(secret, context.temp_allocator)
	testing.expect_value(t, string(sdata2), SECRET)
	fi, _ := os.lstat(path, context.temp_allocator)
	testing.expect(t, fi.type == .Regular, "replaced by a regular file")
	// No marker at all for a path outside box's home.
	_, outside := delivery_marker_path(g, evil, "heimdall-dest")
	testing.expect(t, !outside, "no marker outside box's home")
}

remote_uid_base :: proc(path: string) -> string {
	i := strings.last_index_byte(path, '/')
	return path[i + 1:] if i >= 0 else path
}

// ---- Quiescing ------------------------------------------------------------------------------

// spawn_detached_sleeper: an agent-like process leading its own group; a thread reaps
// it, so "gone" means really gone (no zombie left for kill(pid, 0) to find).
@(private = "file")
spawn_detached_sleeper :: proc(ignore_term: bool) -> int {
	script: cstring = "trap '' TERM; exec sleep 60" if ignore_term else "exec sleep 60"
	argv := []cstring{"/bin/sh", "-c", script, nil}
	pid := posix.fork()
	if pid == 0 {
		posix.setpgid(0, 0)
		for fd in 3 ..< 1024 do posix.close(posix.FD(fd))
		posix.execv("/bin/sh", raw_data(argv))
		posix._exit(127)
	}
	if pid > 0 {
		thread.run_with_poly_data(pid, proc(pid: posix.pid_t) {
			status: i32
			for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
		})
	}
	return int(pid)
}

@(test)
remote_uid_quiescing_agents_moves_to_the_helper_and_stops_them_within_5_s :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	polite, stubborn := spawn_detached_sleeper(false), spawn_detached_sleeper(true)
	if !testing.expect(t, polite > 1 && stubborn > 1, "sleepers started") do return
	time.sleep(100 * time.Millisecond)
	started := time.tick_now()
	stopped, survivors, ok := bridge_remote_uid_quiesce({polite, stubborn}, REMOTE_DRAIN_AGENT_GRACE_MS)
	elapsed := time.tick_since(started)
	testing.expect(t, ok, "the helper quiesced")
	testing.expect_value(t, stopped, 2)
	testing.expect_value(t, survivors, 0)
	testing.expectf(t, elapsed < 6500 * time.Millisecond, "SIGKILL at the 5 s grace (took %v)", elapsed)
	testing.expect(t, posix.kill(posix.pid_t(polite), posix.Signal(0)) != .OK && posix.kill(posix.pid_t(stubborn), posix.Signal(0)) != .OK, "both gone")
	// The drain's step 2 goes to the helper with uid separation on.
	before := len(helper_ops())
	_, _ = remote_drain_stop_agents(nil, 1_000)
	ops := helper_ops()
	testing.expect(t, len(ops) == before + 1 && ops[len(ops) - 1].op == "quiesce", "drain step 2 asked the helper")
	// The helper gone: nothing is known to have stopped, so every target survives.
	uid_helper_stop(u.helper)
	thread.join(u.th); thread.destroy(u.th)
	uid_helper_close(u.helper)
	u.helper = nil
	fake := []procs.Target{{id = {pid = 4_000_001}, group = true}, {id = {pid = 4_000_002}, group = true}}
	gone_stopped, gone_survivors := remote_drain_quiesce_as_box(fake, 1_000)
	testing.expect_value(t, gone_stopped, 0)
	testing.expect_value(t, gone_survivors, 2)
}

// ---- Local bridges unchanged ----------------------------------------------------------------

@(test)
remote_uid_local_bridges_unchanged :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	testing.expect(t, !bridge_remote_uid_active(), "off unless remote-entry started the helper")
	// Remote mode alone (no helper: the C3.1 harness) keeps it off too.
	sync.atomic_store(&bridge_remote_active, true)
	testing.expect(t, !bridge_remote_uid_activate(""), "no helper socket: off")
	testing.expect(t, !bridge_remote_uid_active())
	sync.atomic_store(&bridge_remote_active, false)
	testing.expect(t, !bridge_remote_uid_activate("/run/heimdall/helper/uid-helper.sock"), "not remote: off")
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	remote_git_bridge_exec_hook = ut_record_bridge
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
	defer {
		sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
		remote_git_bridge_exec_hook = nil
		sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
	}
	sync.mutex_lock(&ut_mu)
	ut_bridge_git = make([dynamic]UT_Record, runtime.heap_allocator())
	sync.mutex_unlock(&ut_mu)
	dir, _ := os.make_directory_temp("/tmp", "hu-local-*", context.temp_allocator)
	defer os.remove_all(dir)
	// The production runner runs git itself, as before.
	out, code := wd_git_process_run({"git", "-C", dir, "init", "--quiet"}, 10 * time.Second, "")
	testing.expect(t, code == 0, out)
	testing.expect(t, os.is_dir(fmt.tprintf("%s/.git", dir)))
	testing.expect_value(t, len(bridge_gits()), 0)
	testing.expect(t, bridge_remote_git_direct_allowed(dir))
	// Markers stay in the worktree's own git dir.
	marker, marker_ok := delivery_marker_path(delivery_git(), dir, "heimdall-task")
	testing.expectf(t, marker_ok && strings.has_suffix(marker, "/.git/heimdall-task"), "local marker beside the git dir: %s", marker)
	testing.expect_value(t, delivery_bridge_home(), delivery_home())
	testing.expect(t, !bridge_remote_box_path(dir))
	sock := pty_host_socket_path()
	defer delete(sock)
	testing.expect(t, !strings.has_prefix(sock, "/run/heimdall/"), "the PTY host socket is where it was")
	cfg := bridge_config_from_args({"ham-bridge"})
	testing.expect(t, cfg.local_endpoint_run_dir != remote_uid_layout_default().agents_dir, "run dirs where they were")
}

@(test)
remote_uid_entry_layout_and_bridge_env :: proc(t: ^testing.T) {
	l := remote_uid_layout_default()
	dirs := remote_entry_uid_dirs(l)
	find :: proc(dirs: []Remote_Uid_Dir, p: string) -> Remote_Uid_Dir {
		for d in dirs do if d.path == p do return d
		return {}
	}
	bridge := find(dirs, l.bridge_home)
	testing.expect(t, bridge.uid == 1000 && bridge.mode == posix.mode_t{.IRUSR, .IWUSR, .IXUSR}, "bridge home heimdall 0700")
	hand := find(dirs, l.handoff)
	testing.expect(t, hand.uid == 0 && hand.gid == 1000 && hand.mode == posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}, "hand-off root:heimdall 0750")
	helper := find(dirs, "/run/heimdall/helper")
	testing.expect(t, helper.uid == 0 && helper.gid == 1000 && .IROTH not_in helper.mode && .IXOTH not_in helper.mode, "helper socket dir root:heimdall 0750: box cannot reach it")
	inb := find(dirs, l.bundles_in)
	testing.expect(t, inb.uid == 1000 && inb.gid == 1001 && .ISGID in inb.mode && .IWGRP not_in inb.mode, "inbound bundles heimdall:box 2750: box reads, cannot write")
	pty := find(dirs, l.pty_dir)
	testing.expect(t, pty.uid == 1001 && pty.gid == 1000 && .ISGID in pty.mode, "pty dir box:heimdall 2750")
	env := remote_entry_uid_child_env({"HOME=/root", "PATH=/bin", "USER=root"}, l, context.temp_allocator)
	joined := strings.join(env, "\n", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "HOME=/home/heimdall") && !strings.contains(joined, "HOME=/root") && strings.contains(joined, REMOTE_UID_HELPER_ENV + "=/run/heimdall/helper/uid-helper.sock"), joined)
}

// C3.5b: provider probes (`--version`, `plugin list --json`) and extension installs run
// as box through the helper, with box's HOME, never as the bridge with its own HOME
// (the container saw `claude plugin list --json` write /home/heimdall/.claude.json on
// every boot). Local bridges run them as before.
@(test)
remote_uid_provider_probes_run_as_box_with_box_s_home :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer ut_close(&u)
	if !ut_open(&u, t) do return
	box_home := u.helper.box_root
	out, _, code, ok, _ := bridge_provider_cli_run({"/bin/sh", "-c", `printf %s "$HOME"`}, 5 * time.Second, {"HOME=/bridge/home"})
	testing.expect(t, ok && code == 0, "the probe ran")
	testing.expect_value(t, out, box_home)
	ext := Bridge_Catalog_Extension{plugin_id = "heimdall", detect_argv = {"-c", "printf '[]'"}}
	state, version := bridge_provider_extension_probe("/bin/sh", ext, 5 * time.Second)
	delete(version)
	testing.expect_value(t, state, "absent")
	n := 0
	for r in helper_ops() do if r.op == "provider_cli" {n += 1; testing.expect_value(t, r.cwd, box_home)}
	testing.expect_value(t, n, 2)
	// The helper refuses a CLI that is not root's (one the bridge or box could write).
	script := fmt.tprintf("%s/fake-cli", u.root)
	_ = os.write_entire_file(script, transmute([]byte)string("#!/bin/sh\necho owned\n"))
	posix.chmod(strings.clone_to_cstring(script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	_, refusal, _, rok, _ := bridge_provider_cli_run({script, "--version"}, 5 * time.Second)
	testing.expect(t, !rok && refusal == "cli_refused", "a CLI not owned by root is refused")
	for bad in ([][]string{{}, {"sh", "--version"}, {"/bin/sh", "a\nb"}}) {
		_, why := uid_helper_provider_cli_ok(bad)
		testing.expectf(t, why != "", "%v refused", bad)
	}
	// Local bridge: as the bridge, with the env it was given.
	bridge_remote_uid_set_for_test({}, false)
	local, _, _, lok, _ := bridge_provider_cli_run({"/bin/sh", "-c", `printf %s "$HOME"`}, 5 * time.Second, {"HOME=/bridge/home", "PATH=/usr/bin:/bin"})
	testing.expect(t, lok, "ran locally")
	testing.expect_value(t, local, "/bridge/home")
}
