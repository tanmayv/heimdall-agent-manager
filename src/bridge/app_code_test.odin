package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// App code preparation against real, local git repositories. Everything lives in one directory
// per test under $HOME/.cache/heimdall-tests (never /tmp, where managed hosts kill new binaries).

@(private = "file")
Fixture :: struct {
	dir, origin, project, data: string, // temp
	source: Bridge_App_Source,
}

@(private = "file")
manifest_text :: proc(build: string) -> string {
	return bridge_app_join(`{"version":1,"name":"Demo","processes":{"web":{"run":"./run","role":"web","build":"`, build, `"}}}`)
}

@(private = "file")
git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "git", "-C", dir, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false")
	append(&argv, ..args)
	state, out, errs, err := os.process_exec({command = argv[:]}, context.temp_allocator)
	testing.expectf(t, err == nil && state.success, "git %v: %s", args, string(errs), loc = loc)
	return strings.trim_space(string(out))
}

@(private = "file")
put :: proc(t: ^testing.T, dir, rel, text: string, loc := #caller_location) {
	path := bridge_app_join(dir, "/", rel)
	if slash := strings.last_index_byte(path, '/'); slash > 0 do _ = os.make_directory_all(path[:slash])
	testing.expect(t, os.write_entire_file(path, text) == nil, "write failed", loc = loc)
}

@(private = "file")
text_at :: proc(dir, rel: string) -> string {
	bytes, err := os.read_entire_file(bridge_app_join(dir, "/", rel), context.temp_allocator)
	return string(bytes) if err == nil else "<missing>"
}

@(private = "file")
setup :: proc(t: ^testing.T, name: string, build := "echo built >> built.txt") -> (f: Fixture) {
	f.dir = fmt.tprintf("%s/.cache/heimdall-tests/app-code-%s-%d", os.get_env("HOME", context.temp_allocator), name, os.get_pid())
	vcs_test_rm(f.dir)
	f.origin, f.project, f.data = bridge_app_join(f.dir, "/origin.git"), bridge_app_join(f.dir, "/project"), bridge_app_join(f.dir, "/data")
	_ = os.make_directory_all(f.project)
	git(t, f.dir, "init", "-q", "--bare", "-b", "main", f.origin)
	git(t, f.dir, "init", "-q", "-b", "main", f.project)
	git(t, f.project, "remote", "add", "origin", f.origin)
	f.source = {f.data, "app_1", f.project, ".ninjy/apps/demo.json"}
	put(t, f.project, ".ninjy/apps/demo.json", manifest_text(build))
	put(t, f.project, "file.txt", "one")
	commit(t, f, "one")
	return f
}

@(private = "file")
commit :: proc(t: ^testing.T, f: Fixture, message: string, loc := #caller_location) -> string {
	git(t, f.project, "add", "-A", loc = loc)
	git(t, f.project, "commit", "-q", "--allow-empty", "-m", message, loc = loc)
	git(t, f.project, "push", "-q", "--force", "origin", "HEAD:main", loc = loc)
	return git(t, f.project, "rev-parse", "HEAD", loc = loc)
}

@(private = "file")
expect_ok :: proc(t: ^testing.T, err: Bridge_App_Error, loc := #caller_location) -> bool {
	defer bridge_app_error_destroy(err)
	return testing.expectf(t, err.code == "", "%s: %s %s", err.code, err.message, err.log_tail, loc = loc)
}

@(private = "file")
expect_code :: proc(t: ^testing.T, err: Bridge_App_Error, code: string, loc := #caller_location) {
	testing.expectf(t, err.code == code, "got %q (%s), wanted %q", err.code, err.message, code, loc = loc)
	bridge_app_error_destroy(err)
}

@(private = "file")
MAIN :: Bridge_App_Release{.Branch, "main"}

// fingerprint covers everything the engine may not change in the owner's checkout.
@(private = "file")
fingerprint :: proc(f: Fixture) -> string {
	b := strings.builder_make(context.temp_allocator)
	for file in ([]string{".git/HEAD", ".git/index", ".git/config", ".git/packed-refs", ".git/FETCH_HEAD", "file.txt", "built.txt"}) {
		info, err := os.lstat(bridge_app_join(f.project, "/", file), context.temp_allocator)
		fmt.sbprintf(&b, "%s:%v:%d:%d;", file, err == nil, info.size, time.to_unix_nanoseconds(info.modification_time))
	}
	_, refs, _, _ := os.process_exec({command = {"git", "-C", f.project, "for-each-ref"}}, context.temp_allocator)
	_, trees, _, _ := os.process_exec({command = {"git", "-C", f.project, "worktree", "list"}}, context.temp_allocator)
	strings.write_string(&b, string(refs))
	strings.write_string(&b, string(trees))
	return strings.to_string(b)
}

@(test)
test_app_code_branch :: proc(t: ^testing.T) {
	f := setup(t, "branch")
	defer vcs_test_rm(f.dir)
	before := fingerprint(f)
	first, err := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&first)
	if !expect_ok(t, err) do return
	testing.expect_value(t, first.commit, git(t, f.project, "rev-parse", "HEAD"))
	testing.expect_value(t, first.ref, "main")
	testing.expect_value(t, first.path, bridge_app_join(f.data, "/apps/app_1/code/", first.commit))
	testing.expect_value(t, text_at(first.path, "file.txt"), "one")
	testing.expect_value(t, first.manifest.name, "Demo")
	testing.expect_value(t, len(first.manifest_hash), 64)
	testing.expect(t, !first.dirty)
	testing.expect_value(t, fingerprint(f), before)

	// A running process's changes to its code survive fetches and new versions.
	put(t, first.path, "runtime.txt", "running")
	put(t, f.project, "file.txt", "two")
	second_commit := commit(t, f, "two")
	second, err2 := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&second)
	if !expect_ok(t, err2) do return
	testing.expect_value(t, second.commit, second_commit)
	testing.expect_value(t, text_at(second.path, "file.txt"), "two")
	testing.expect_value(t, text_at(first.path, "file.txt"), "one")
	testing.expect_value(t, text_at(first.path, "runtime.txt"), "running")

	// An older commit of the branch can be prepared by id; other commits cannot.
	older, err3 := bridge_app_prepare_published(f.source, MAIN, first.commit)
	defer bridge_app_code_destroy(&older)
	expect_ok(t, err3)
	git(t, f.project, "checkout", "-q", "-b", "other")
	git(t, f.project, "commit", "-q", "--allow-empty", "-m", "local only")
	stranger := git(t, f.project, "rev-parse", "HEAD")
	_, err4 := bridge_app_prepare_published(f.source, MAIN, stranger)
	expect_code(t, err4, "commit_not_published")

	// A Dev checkout of that commit does not make it published.
	dev, err5 := bridge_app_prepare_dev(f.source, "other")
	defer bridge_app_code_destroy(&dev)
	expect_ok(t, err5)
	_, err6 := bridge_app_prepare_published(f.source, MAIN, stranger)
	expect_code(t, err6, "commit_not_published")

	// What was prepared before still works with no remote.
	vcs_test_rm(f.origin)
	offline, err7 := bridge_app_prepare_published(f.source, MAIN, first.commit)
	defer bridge_app_code_destroy(&offline)
	expect_ok(t, err7)
	_, err8 := bridge_app_prepare_published(f.source, MAIN)
	expect_code(t, err8, "fetch_failed")
}

@(test)
test_app_code_tags :: proc(t: ^testing.T) {
	f := setup(t, "tags")
	defer vcs_test_rm(f.dir)
	rule := Bridge_App_Release{.Tag, "demo-v*"}
	_, missing := bridge_app_prepare_published(f.source, rule)
	expect_code(t, missing, "ref_not_found")

	one := git(t, f.project, "rev-parse", "HEAD")
	git(t, f.project, "tag", "demo-v9")
	git(t, f.project, "tag", "unrelated-v99")
	put(t, f.project, "file.txt", "ten")
	ten := commit(t, f, "ten")
	git(t, f.project, "tag", "-a", "demo-v10", "-m", "annotated")
	git(t, f.project, "push", "-q", "origin", "--tags")
	code, err := bridge_app_prepare_published(f.source, rule)
	defer bridge_app_code_destroy(&code)
	if !expect_ok(t, err) do return
	testing.expect_value(t, code.ref, "demo-v10") // version order, not text order
	testing.expect_value(t, code.commit, ten)
	nine, nine_err := bridge_app_prepare_published(f.source, rule, one)
	defer bridge_app_code_destroy(&nine)
	expect_ok(t, nine_err)

	// Moving the tag makes a new version; the prepared commit stays as it was.
	put(t, f.project, "file.txt", "moved")
	moved := commit(t, f, "moved")
	git(t, f.project, "tag", "-f", "demo-v10")
	git(t, f.project, "push", "-q", "--force", "origin", "--tags")
	again, again_err := bridge_app_prepare_published(f.source, rule)
	defer bridge_app_code_destroy(&again)
	expect_ok(t, again_err)
	testing.expect_value(t, again.commit, moved)
	testing.expect_value(t, text_at(code.path, "file.txt"), "ten")
	same, same_err := bridge_app_prepare_published(f.source, rule, ten)
	defer bridge_app_code_destroy(&same)
	expect_ok(t, same_err)
	testing.expect_value(t, same.commit, ten)

	// A deleted tag stops matching, and another rule can use a name that nests under an old one.
	git(t, f.project, "push", "-q", "origin", ":refs/tags/demo-v10")
	gone, gone_err := bridge_app_prepare_published(f.source, rule)
	defer bridge_app_code_destroy(&gone)
	expect_ok(t, gone_err)
	testing.expect_value(t, gone.ref, "demo-v9")
	git(t, f.project, "push", "-q", "origin", ":refs/tags/demo-v9")
	git(t, f.project, "tag", "-d", "demo-v9")
	git(t, f.project, "tag", "demo-v9/a")
	git(t, f.project, "push", "-q", "origin", "refs/tags/demo-v9/a")
	nested, nested_err := bridge_app_prepare_published(f.source, {.Tag, "demo-v9/*"})
	defer bridge_app_code_destroy(&nested)
	expect_ok(t, nested_err)
	testing.expect_value(t, nested.ref, "demo-v9/a")
}

@(test)
test_app_code_dev :: proc(t: ^testing.T) {
	f := setup(t, "dev")
	defer vcs_test_rm(f.dir)
	git(t, f.project, "checkout", "-q", "-b", "feature/x")
	put(t, f.project, "file.txt", "feature")
	git(t, f.project, "commit", "-q", "-am", "local")
	head := git(t, f.project, "rev-parse", "HEAD")
	git(t, f.project, "checkout", "-q", "main")
	put(t, f.project, "file.txt", "uncommitted")
	before := fingerprint(f)
	for ref in ([]string{"feature/x", head}) {
		code, err := bridge_app_prepare_dev(f.source, ref)
		defer bridge_app_code_destroy(&code)
		if !expect_ok(t, err) do return
		testing.expect_value(t, code.commit, head)
		testing.expect_value(t, text_at(code.path, "file.txt"), "feature")
		testing.expect_value(t, code.path, bridge_app_join(f.data, "/apps/app_1/dev/", head))
	}
	testing.expect_value(t, fingerprint(f), before)
	testing.expect_value(t, text_at(f.project, "file.txt"), "uncommitted")
	_, err := bridge_app_prepare_dev(f.source, "nope")
	expect_code(t, err, "ref_not_found")
}

@(test)
test_app_code_working_tree :: proc(t: ^testing.T) {
	f := setup(t, "dirty")
	defer vcs_test_rm(f.dir)
	put(t, f.project, ".gitignore", "secret.env\n")
	put(t, f.project, "gone.txt", "x")
	put(t, f.project, "dir/inner.txt", "inner")
	put(t, f.project, "run", "#!/bin/sh\n")
	_ = os.chmod(bridge_app_join(f.project, "/run"), {.Read_User, .Write_User, .Execute_User})
	head := commit(t, f, "two")
	clean, clean_err := bridge_app_prepare_working_tree(f.source)
	defer bridge_app_code_destroy(&clean)
	if !expect_ok(t, clean_err) do return
	testing.expect(t, !clean.dirty && clean.commit == head && clean.skipped_links == 0)

	put(t, f.project, "secret.env", "hunter2")
	put(t, f.project, "new.txt", "untracked")
	put(t, f.project, "file.txt", "edited")
	put(t, f.dir, "outside/inner.txt", "outside")
	_ = os.remove(bridge_app_join(f.project, "/gone.txt"))
	// A tracked directory replaced by a link out of the project.
	vcs_test_rm(bridge_app_join(f.project, "/dir"))
	_ = os.symlink(bridge_app_join(f.dir, "/outside"), bridge_app_join(f.project, "/dir"))
	_ = os.symlink("../outside/inner.txt", bridge_app_join(f.project, "/escape"))
	_ = os.symlink("file.txt", bridge_app_join(f.project, "/inside"))
	before := fingerprint(f)
	code, err := bridge_app_prepare_working_tree(f.source)
	defer bridge_app_code_destroy(&code)
	if !expect_ok(t, err) do return
	testing.expect(t, code.dirty && code.commit == head && code.area == "work")
	testing.expect_value(t, text_at(code.path, "file.txt"), "edited")
	testing.expect_value(t, text_at(code.path, "new.txt"), "untracked")
	testing.expect_value(t, text_at(code.path, "inside"), "edited")
	for absent in ([]string{"secret.env", "gone.txt", "dir/inner.txt", "escape", ".git/HEAD"}) {
		testing.expectf(t, text_at(code.path, absent) == "<missing>", "%s is in the snapshot", absent)
	}
	testing.expect_value(t, code.skipped_links, 2)
	run, run_err := os.lstat(bridge_app_join(code.path, "/run"), context.temp_allocator)
	testing.expect(t, run_err == nil && .Execute_User in run.mode)
	testing.expect_value(t, fingerprint(f), before)

	// Building happens in the copy.
	expect_ok(t, bridge_app_build(f.data, "app_1", &code, "web"))
	testing.expect_value(t, text_at(code.path, "built.txt"), "built\n")
	testing.expect_value(t, fingerprint(f), before)

	// A failed snapshot leaves nothing behind.
	put(t, f.project, ".ninjy/apps/demo.json", "{")
	_, bad := bridge_app_prepare_working_tree(f.source)
	expect_code(t, bad, "manifest_invalid")
	left, _ := os.read_all_directory_by_path(bridge_app_join(f.data, "/apps/app_1/work"), context.temp_allocator)
	testing.expect_value(t, len(left), 2)
}

@(test)
test_app_code_snapshot_limits :: proc(t: ^testing.T) {
	f := setup(t, "limits")
	defer vcs_test_rm(f.dir)
	_ = os.make_directory_all(f.data)
	_, few := bridge_app_snapshot(f.project, bridge_app_join(f.data, "/a"), max_files = 1)
	testing.expect_value(t, few, "The working tree has too many files.")
	_, small := bridge_app_snapshot(f.project, bridge_app_join(f.data, "/b"), max_bytes = 8)
	testing.expect(t, small != "")
	Case :: struct {rel, target: string, inside: bool}
	for c in ([]Case{
		{"a", "b", true}, {"d/a", "../b", true}, {"d/a", "./../b/c", true}, {"d/e/a", "../../b", true},
		{"a", "../b", false}, {"d/a", "../../b", false}, {"a", "/etc/passwd", false}, {"a", "b/../../c", false},
		{"d/a", "b/../c", false}, {"a", "", false}, {"a", "..", false}, {"d/a", "..", true},
	}) {
		testing.expectf(t, bridge_app_link_stays_inside(c.rel, c.target) == c.inside, "%s -> %s", c.rel, c.target)
	}
	for bad in ([]string{"", "/a", "../a", "a/../b", "a//b", ".git/config", "a/.GIT/x", "./a"}) {
		testing.expectf(t, !bridge_app_relative_path_valid(bad), "%q", bad)
	}
}

@(test)
test_app_code_build :: proc(t: ^testing.T) {
	f := setup(t, "build")
	defer vcs_test_rm(f.dir)
	code, err := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&code)
	if !expect_ok(t, err) do return
	expect_ok(t, bridge_app_build(f.data, "app_1", &code, "web"))
	expect_ok(t, bridge_app_build(f.data, "app_1", &code, "web"))
	testing.expect_value(t, text_at(code.path, "built.txt"), "built\n") // once
	expect_code(t, bridge_app_build(f.data, "app_1", &code, "nope"), "unknown_process")
	// Code of one app cannot be built as another app's.
	expect_code(t, bridge_app_build(f.data, "app_2", &code, "web"), "not_prepared")
}

@(test)
test_app_code_build_failures :: proc(t: ^testing.T) {
	f := setup(t, "fail", build = "echo one; echo two >&2; test -f ok.txt || exit 3")
	defer vcs_test_rm(f.dir)
	code, err := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&code)
	if !expect_ok(t, err) do return
	failed := bridge_app_build(f.data, "app_1", &code, "web")
	testing.expect_value(t, failed.log_tail, "one\ntwo\n")
	testing.expect(t, strings.contains(failed.message, "code 3"))
	expect_code(t, failed, "build_failed")
	put(t, code.path, "ok.txt", "")
	expect_ok(t, bridge_app_build(f.data, "app_1", &code, "web")) // a failure is tried again

	// Time and output limits end the whole process group.
	pid_file := bridge_app_join(f.dir, "/pid")
	code.manifest.processes[0].build = bridge_app_join("sleep 60 & echo $! > ", pid_file, "; echo waiting; wait")
	started := time.now()
	expect_code(t, bridge_app_build(f.data, "app_1", &code, "web", timeout = 500 * time.Millisecond), "build_timeout")
	testing.expect(t, time.since(started) < 20 * time.Second)
	pid := strings.trim_space(text_at(f.dir, "pid"))
	gone := false
	for _ in 0 ..< 100 {
		state, _, _, exec_err := os.process_exec({command = {"kill", "-0", pid}}, context.temp_allocator)
		if exec_err == nil && !state.success {
			gone = true
			break
		}
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, gone, "a build's background process outlived it")
	code.manifest.processes[0].build = "yes aaaaaaaaaaaaaaa"
	noisy := bridge_app_build(f.data, "app_1", &code, "web", output_limit = 100_000)
	testing.expect(t, len(noisy.log_tail) > 0 && len(noisy.log_tail) <= BRIDGE_APP_LOG_TAIL_BYTES)
	expect_code(t, noisy, "build_output_limit")

	// A build that exits leaves no background process and does not wait for one.
	code.manifest.processes[0].build = "sleep 60 & echo done"
	started = time.now()
	expect_ok(t, bridge_app_build(f.data, "app_1", &code, "web"))
	testing.expect(t, time.since(started) < 20 * time.Second)
}

@(test)
test_app_code_env :: proc(t: ^testing.T) {
	for entry in bridge_app_env({"TMPDIR=/x"}) {
		for prefix in ([]string{"HEIMDALL_", "HAM_", "GIT_"}) do testing.expectf(t, !strings.has_prefix(entry, prefix), "%s", prefix)
		if strings.has_prefix(entry, "TMPDIR=") do testing.expect_value(t, entry, "TMPDIR=/x")
	}
}

@(test)
test_app_code_prune :: proc(t: ^testing.T) {
	f := setup(t, "prune")
	defer vcs_test_rm(f.dir)
	commits: [5]string
	for &c, i in commits {
		put(t, f.project, "file.txt", fmt.tprintf("v%d", i))
		c = commit(t, f, "v")
		code, err := bridge_app_prepare_published(f.source, MAIN)
		expect_ok(t, err)
		bridge_app_code_destroy(&code)
		time.sleep(5 * time.Millisecond) // distinct ready times
	}
	dev, dev_err := bridge_app_prepare_dev(f.source, "main")
	defer bridge_app_code_destroy(&dev)
	expect_ok(t, dev_err)
	work, work_err := bridge_app_prepare_working_tree(f.source)
	defer bridge_app_code_destroy(&work)
	expect_ok(t, work_err)
	put(t, f.data, "apps/app_1/code/not-ours/x", "x")

	_, bad := bridge_app_prune(f.data, "app_1", {code = {commits[0], "../../x"}})
	expect_code(t, bad, "invalid_keep")
	code_dir := bridge_app_join(f.data, "/apps/app_1/code")
	for c in commits do testing.expect(t, os.is_dir(bridge_app_join(code_dir, "/", c)))

	// Running = v0, previous = v1, plus the newest other one (v4).
	removed, err := bridge_app_prune(f.data, "app_1", {code = {commits[0], commits[1]}, recent = 1, work = {work.name}})
	expect_ok(t, err)
	testing.expect_value(t, removed, 3) // v2, v3 and the Dev checkout
	for c, i in commits {
		kept := i == 0 || i == 1 || i == 4
		testing.expectf(t, os.is_dir(bridge_app_join(code_dir, "/", c)) == kept, "v%d", i)
	}
	testing.expect_value(t, text_at(bridge_app_join(code_dir, "/", commits[0]), "file.txt"), "v0")
	testing.expect(t, !os.is_dir(dev.path) && os.is_dir(work.path))
	testing.expect_value(t, text_at(f.data, "apps/app_1/code/not-ours/x"), "x")

	// Pruned code can be prepared again, and a checkout that never finished is redone.
	again, again_err := bridge_app_prepare_published(f.source, MAIN, commits[2])
	defer bridge_app_code_destroy(&again)
	expect_ok(t, again_err)
	testing.expect_value(t, text_at(again.path, "file.txt"), "v2")
	_ = os.remove(bridge_app_join(f.data, "/apps/app_1/state/code-", commits[2], "/ready"))
	put(t, again.path, "file.txt", "half")
	redone, redone_err := bridge_app_prepare_published(f.source, MAIN, commits[2])
	defer bridge_app_code_destroy(&redone)
	expect_ok(t, redone_err)
	testing.expect_value(t, text_at(redone.path, "file.txt"), "v2")
}

@(test)
test_app_code_rejects_bad_input :: proc(t: ^testing.T) {
	f := setup(t, "input")
	defer vcs_test_rm(f.dir)
	marker := bridge_app_join(f.dir, "/pwned")
	for ref in ([]string{
		"", "-x", "--upload-pack=touch", "a b", "a..b", "a~1", "a^", "a:b", "@{u}", "a@{1}", "@", "HEAD", "/a", "a/", "a//b", "a/.b", "a/-b", "a.lock", "a.",
		"a*", "a\n", "a\\b", "a?", "a[b", ":/x", "refs/heads/../x",
	}) {
		testing.expectf(t, !bridge_app_ref_valid(ref), "%q", ref)
		_, err := bridge_app_prepare_dev(f.source, ref)
		expect_code(t, err, "invalid_ref")
		_, err2 := bridge_app_prepare_published(f.source, {.Branch, ref})
		expect_code(t, err2, "invalid_ref")
	}
	testing.expect(t, bridge_app_ref_valid("v*", true) && !bridge_app_ref_valid("v**", true) && !bridge_app_ref_valid("-*", true))
	for bad in ([]string{"main", "abc", "--help", "ABCDEF0123456789abcdef0123456789abcdef01"}) {
		_, err := bridge_app_prepare_published(f.source, MAIN, bad)
		expect_code(t, err, "invalid_commit")
	}
	for path in ([]string{"", "demo.json", "/etc/passwd", ".ninjy/apps/../../x.json", ".ninjy/apps/a/b.json", ".ninjy/apps/.json", ".ninjy/apps/-a.json", ".ninjy/apps/A.json"}) {
		source := f.source
		source.manifest_path = path
		_, err := bridge_app_prepare_published(source, MAIN)
		expect_code(t, err, "invalid_manifest_path")
	}
	for id in ([]string{"", "..", "a/b", "-a", ".a", "a b"}) {
		source := f.source
		source.app_id = id
		_, err := bridge_app_prepare_published(source, MAIN)
		expect_code(t, err, "invalid_app")
		_, prune_err := bridge_app_prune(f.data, id, {})
		expect_code(t, prune_err, "invalid_app")
	}
	for path in ([]string{"", "relative", "/nope", bridge_app_join(f.project, "/../project")}) {
		source := f.source
		source.project_path = path
		_, err := bridge_app_prepare_published(source, MAIN)
		expect_code(t, err, "invalid_project_path")
	}
	nested := f.source
	nested.project_path = bridge_app_join(f.project, "/.ninjy")
	_, nested_err := bridge_app_prepare_published(nested, MAIN)
	expect_code(t, nested_err, "not_repository_root")

	// A remote that runs a command, and hooks in the owner's repository, never run.
	put(t, f.project, ".git/hooks/post-checkout", bridge_app_join("#!/bin/sh\ntouch ", marker, "\n"))
	_ = os.chmod(bridge_app_join(f.project, "/.git/hooks/post-checkout"), {.Read_User, .Write_User, .Execute_User})
	dev, dev_err := bridge_app_prepare_dev(f.source, "main")
	defer bridge_app_code_destroy(&dev)
	expect_ok(t, dev_err)
	git(t, f.project, "remote", "set-url", "origin", bridge_app_join("ext::touch ", marker))
	_, ext_err := bridge_app_prepare_published(f.source, MAIN)
	expect_code(t, ext_err, "remote_not_supported")
	git(t, f.project, "remote", "remove", "origin")
	_, none_err := bridge_app_prepare_published(f.source, MAIN)
	expect_code(t, none_err, "no_remote")
	testing.expect(t, !os.exists(marker))

	// A symlink is not a manifest, and a symlinked app directory is refused.
	_ = os.remove(bridge_app_join(f.project, "/.ninjy/apps/demo.json"))
	put(t, f.project, "real.json", manifest_text("true"))
	_ = os.symlink("../../real.json", bridge_app_join(f.project, "/.ninjy/apps/demo.json"))
	git(t, f.project, "add", "-A")
	git(t, f.project, "commit", "-q", "-m", "link")
	_, link_err := bridge_app_prepare_dev(f.source, "main")
	expect_code(t, link_err, "manifest_missing")
	_ = os.symlink(f.project, bridge_app_join(f.data, "/apps/linked"))
	linked := f.source
	linked.app_id = "linked"
	_, linked_err := bridge_app_prepare_dev(linked, "main")
	expect_code(t, linked_err, "storage_failed")
}

@(test)
test_app_code_one_step_at_a_time :: proc(t: ^testing.T) {
	f := setup(t, "lock")
	defer vcs_test_rm(f.dir)
	code, err := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&code)
	if !expect_ok(t, err) do return
	lock, state := acp_adapter_lock_acquire(bridge_app_join(f.data, "/apps/app_1/lock"))
	testing.expect_value(t, state, ACP_Adapter_Lock_State.Acquired)
	_, busy := bridge_app_prepare_published(f.source, MAIN)
	expect_code(t, busy, "busy")
	_, prune_busy := bridge_app_prune(f.data, "app_1", {})
	expect_code(t, prune_busy, "busy")
	acp_adapter_lock_release(lock)
	again, again_err := bridge_app_prepare_published(f.source, MAIN)
	defer bridge_app_code_destroy(&again)
	expect_ok(t, again_err)
}
