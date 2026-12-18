#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

// M1.4 / spec §8 "Bundle ingest" and "Jailed git", with real git repositories.

@(private = "file")
sh :: proc(dir, script: string) -> (string, bool) {
	return vcs_run({"/bin/sh", "-c", strings.concatenate({"cd '", dir, "' && ", script}, context.temp_allocator)})
}

@(private = "file")
Fixture :: struct { root, host, box, out, staging, base: string }

// host repo with one base commit; the "box" is a clone of it (in production the
// box clone lives in the container; here it only produces bundles).
@(private = "file")
fixture :: proc(t: ^testing.T, name: string) -> (f: Fixture, ok: bool) {
	f.root = fmt.tprintf("/tmp/sbx-bundle-%s-%d", name, os.get_pid())
	_ = os.remove_all(f.root)
	f.host, _ = filepath.join({f.root, "host"}, context.temp_allocator)
	f.box, _ = filepath.join({f.root, "box"}, context.temp_allocator)
	f.out, _ = filepath.join({f.root, "out"}, context.temp_allocator)
	f.staging, _ = filepath.join({f.root, "staging"}, context.temp_allocator)
	_ = os.make_directory_all(f.out)
	_, ok = sh("/tmp", fmt.tprintf("git init -q '%s' && cd '%s' && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m base && git clone -q '%s' '%s'", f.host, f.host, f.host, f.box))
	if !testing.expect(t, ok, "fixture repos") do return
	base, _ := sh(f.host, "git rev-parse HEAD")
	f.base = strings.trim_space(base)
	return f, true
}

@(private = "file")
box_commit :: proc(f: Fixture, script: string) -> string {
	out, _ := sh(f.box, strings.concatenate({script, " && git -c user.name=b -c user.email=b@b commit -q -m work && git rev-parse HEAD"}, context.temp_allocator))
	return strings.trim_space(out)
}

@(private = "file")
ref_exists :: proc(repo, ref: string) -> bool {
	_, ok := sh(repo, fmt.tprintf("git rev-parse --verify -q '%s'", ref))
	return ok
}

@(private = "file")
cp_events: [dynamic]string

@(test)
test_sandbox_bundle_ingest_benign_checkpoint_and_ff :: proc(t: ^testing.T) {
	f, ok := fixture(t, "ok")
	if !ok do return
	defer os.remove_all(f.root)
	// The checkpoint seam is global: shared with sandbox_vcs_test.odin.
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	// The event as it reaches the sink (bridge_sandbox_event_emit's observer).
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	cp_events = make([dynamic]string, context.temp_allocator)
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		if instance_id == "inst_a" do append(&cp_events, strings.clone(fmt.tprintf("%s|%s|%s", kind, decision, detail), context.temp_allocator))
	}
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_x")
	head := box_commit(f, "echo hi > a.txt && git add a.txt")
	wip := box_commit(f, "echo wip > b.txt && git add b.txt")
	_, _ = sh(f.box, fmt.tprintf("git update-ref refs/checkpoints/inst_a %s && git reset -q --hard %s", wip, head))
	_, bok := sh(f.box, fmt.tprintf("git bundle create -q '%s/1.bundle' refs/heads/heimdall/task_x refs/checkpoints/inst_a ^%s", f.out, f.base))
	if !testing.expect(t, bok, "bundle create") do return
	staged, reason := bridge_sandbox_bundle_take(f.out, "1.bundle", f.staging)
	if !testing.expectf(t, reason == "", "take: %s", reason) do return
	info, _ := os.stat(f.staging, context.temp_allocator)
	testing.expect(t, info.mode & {.Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other} == {}, "staging dir is 0700")
	refs, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_a", "task_x", "chain_c", "proj_p")
	testing.expectf(t, ireason == "" && len(refs) == 2, "benign ingest: %s", ireason)
	got, _ := sh(f.host, "git rev-parse refs/sandbox/inst_a/heads/heimdall/task_x")
	testing.expect_value(t, strings.trim_space(got), head)
	testing.expect(t, ref_exists(f.host, "refs/sandbox/inst_a/checkpoints/inst_a"), "checkpoint ref ingested")
	want := fmt.tprintf(`checkpoint|ok|{{"ref":"refs/sandbox/inst_a/checkpoints/inst_a","head":"%s"}}`, wip[:12])
	testing.expectf(t, len(cp_events) == 1 && cp_events[0] == want, "one typed checkpoint event at the sink: %v", cp_events[:])
	// The checkpoint never reaches the task branch: only the head advances it.
	aok, areason := bridge_sandbox_advance_task_branch(f.host, "task_x", f.base, head)
	testing.expectf(t, aok, "fast-forward: %s", areason)
	tip, _ := sh(f.host, "git rev-parse heimdall/task_x")
	testing.expect_value(t, strings.trim_space(tip), head)
	_, wip_on_branch := sh(f.host, fmt.tprintf("git merge-base --is-ancestor %s heimdall/task_x", wip))
	testing.expect(t, !wip_on_branch, "checkpoint commit is not on the task branch")
	// Non-descendant heads are refused; the branch is untouched.
	other, _ := sh(f.host, "git -c user.name=t -c user.email=t@t commit-tree -m other $(git rev-parse HEAD^{tree})")
	nok, _ := bridge_sandbox_advance_task_branch(f.host, "task_x", f.base, strings.trim_space(other))
	testing.expect(t, !nok, "head not descending from base refused")
	files := bridge_sandbox_diff_files(f.host, f.base, head)
	testing.expect(t, strings.contains(files, "a.txt"), "files computed in the host repo")
}

// Every .git alias crafted in a tree is refused with no ref written (S1 check 5).
@(test)
test_sandbox_bundle_ingest_refuses_dotgit_aliases :: proc(t: ^testing.T) {
	f, ok := fixture(t, "alias")
	if !ok do return
	defer os.remove_all(f.root)
	for name, i in ([]string{".git", "git~1", ".GIT", "GIT~1", ".git.", ".g‌it"}) {
		script := fmt.tprintf(`blob=$(echo pwn | git hash-object -w --stdin) && sub=$(printf "100644 blob %%s\thooks-post-checkout\n" $blob | git mktree) && tree=$(printf "040000 tree %%s\t%%s\n" $sub '%s' | git mktree) && c=$(git -c user.name=b -c user.email=b@b commit-tree $tree -p %s -m evil) && git update-ref refs/heads/heimdall/task_e $c && git bundle create -q '%s/e%d.bundle' refs/heads/heimdall/task_e ^%s`, name, f.base, f.out, i, f.base)
		if _, made := sh(f.box, script); !made {
			testing.expectf(t, false, "could not craft %q", name)
			continue
		}
		staged, reason := bridge_sandbox_bundle_take(f.out, fmt.tprintf("e%d.bundle", i), f.staging)
		if !testing.expect(t, reason == "", reason) do continue
		_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_e", "task_e")
		testing.expectf(t, ireason != "", "%q refused", name)
		testing.expectf(t, !ref_exists(f.host, "refs/sandbox/inst_e/heads/heimdall/task_e"), "%q: no ref written", name)
	}
}

@(test)
test_sandbox_bundle_take_refuses_symlink_dir_oversize_and_foreign_refs :: proc(t: ^testing.T) {
	f, ok := fixture(t, "take")
	if !ok do return
	defer os.remove_all(f.root)
	secret, _ := filepath.join({f.root, "secret"}, context.temp_allocator)
	_ = os.write_entire_file(secret, "host secret")
	_, _ = sh(f.out, fmt.tprintf("ln -s '%s' link.bundle && mkdir dir.bundle && head -c 4096 /dev/zero > big.bundle", secret))
	_, r1 := bridge_sandbox_bundle_take(f.out, "link.bundle", f.staging)
	testing.expectf(t, strings.contains(r1, "symlink"), "symlink refused: %s", r1)
	_, r2 := bridge_sandbox_bundle_take(f.out, "dir.bundle", f.staging)
	testing.expectf(t, strings.contains(r2, "directory"), "directory refused: %s", r2)
	_, r3 := bridge_sandbox_bundle_take(f.out, "big.bundle", f.staging, max_bytes = 1024)
	testing.expectf(t, strings.contains(r3, "size cap"), "oversize refused: %s", r3)
	_, r4 := bridge_sandbox_bundle_take(f.out, "../secret", f.staging)
	testing.expect(t, r4 != "", "path traversal refused")
	// A bundle carrying any other ref (here the destination branch) is refused whole.
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_f")
	head := box_commit(f, "echo x > x && git add x")
	_, _ = sh(f.box, fmt.tprintf("git update-ref refs/heads/main %s; git update-ref refs/heads/master %s; git bundle create -q '%s/f.bundle' refs/heads/heimdall/task_f refs/heads/master ^%s", head, head, f.out, f.base))
	staged, _ := bridge_sandbox_bundle_take(f.out, "f.bundle", f.staging)
	_, r5 := bridge_sandbox_bundle_ingest(f.host, staged, "inst_f", "task_f")
	testing.expectf(t, strings.contains(r5, "may not"), "foreign ref refused: %s", r5)
	testing.expect(t, !ref_exists(f.host, "refs/sandbox/inst_f/heads/heimdall/task_f"), "nothing written")
}

// Box-defined filters, textconv and diff.external never run on the host: the
// box's config never travels in a bundle, and the host's own steps (ingest,
// diff, advance, merge) use jailed git or the host's own config.
@(test)
test_sandbox_bundle_box_filters_never_run_on_host :: proc(t: ^testing.T) {
	f, ok := fixture(t, "filter")
	if !ok do return
	defer os.remove_all(f.root)
	pwned, _ := filepath.join({f.root, "pwned"}, context.temp_allocator)
	_, _ = sh(f.box, fmt.tprintf("git config filter.x.clean 'touch %s; cat' && git config filter.x.smudge 'touch %s; cat' && git config diff.external 'touch %s' && git config diff.x.textconv 'touch %s; cat'", pwned, pwned, pwned, pwned))
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_g")
	_ = os.remove(pwned) // the box itself may have run its filter
	head := box_commit(f, "printf '* filter=x diff=x\\n' > .gitattributes && echo data > d.txt && git add .gitattributes d.txt")
	_ = os.remove(pwned)
	_, _ = sh(f.box, fmt.tprintf("git bundle create -q '%s/g.bundle' refs/heads/heimdall/task_g ^%s", f.out, f.base))
	_ = os.remove(pwned)
	staged, _ := bridge_sandbox_bundle_take(f.out, "g.bundle", f.staging)
	_, reason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_g", "task_g")
	testing.expectf(t, reason == "", "ingest: %s", reason)
	aok, _ := bridge_sandbox_advance_task_branch(f.host, "task_g", f.base, head)
	testing.expect(t, aok, "advance")
	_ = bridge_sandbox_diff_files(f.host, f.base, head)
	r := bridge_taskv2_merge_task_worktree(f.host, "", "heimdall/task_g", "task_g")
	testing.expectf(t, r.ok, "host merge: %s", r.detail)
	testing.expect(t, !os.exists(pwned), "no box-defined filter/diff command ran on the host")
}

// Review finding: fsck severities must reach index-pack on its command line.
// Symlinked .gitattributes/.gitignore/.mailmap/.gitmodules are refused, no ref.
@(test)
test_sandbox_bundle_ingest_refuses_special_file_symlinks :: proc(t: ^testing.T) {
	f, ok := fixture(t, "symlinks")
	if !ok do return
	defer os.remove_all(f.root)
	for name, i in ([]string{".gitattributes", ".gitignore", ".mailmap", ".gitmodules"}) {
		script := fmt.tprintf(`blob=$(printf /etc/passwd | git hash-object -w --stdin) && tree=$(printf "120000 blob %%s\t%%s\n" $blob '%s' | git mktree) && c=$(git -c user.name=b -c user.email=b@b commit-tree $tree -p %s -m sym) && git update-ref refs/heads/heimdall/task_s $c && git bundle create -q '%s/s%d.bundle' refs/heads/heimdall/task_s ^%s`, name, f.base, f.out, i, f.base)
		if _, made := sh(f.box, script); !made {
			testing.expectf(t, false, "could not craft %s", name)
			continue
		}
		staged, reason := bridge_sandbox_bundle_take(f.out, fmt.tprintf("s%d.bundle", i), f.staging)
		if !testing.expect(t, reason == "", reason) do continue
		testing.expectf(t, !os.exists(filepath.join({f.out, fmt.tprintf("s%d.bundle", i)}, context.temp_allocator) or_else ""), "%s: the box copy in /out is removed after the take", name)
		_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_s", "task_s")
		testing.expectf(t, ireason != "", "%s symlink refused", name)
		testing.expectf(t, !ref_exists(f.host, "refs/sandbox/inst_s/heads/heimdall/task_s"), "%s: no ref written", name)
	}
}

// Review finding: ref writes are one transaction. A directory/file conflict
// between two checkpoint names fails the ingest with NO ref written.
@(test)
test_sandbox_bundle_ingest_refs_all_or_nothing :: proc(t: ^testing.T) {
	f, ok := fixture(t, "txn")
	if !ok do return
	defer os.remove_all(f.root)
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_t")
	head := box_commit(f, "echo t > t.txt && git add t.txt")
	// Box-side refs cannot conflict, so plant the conflict on the host: an
	// existing refs/sandbox/inst_t/checkpoints/a blocks .../checkpoints/a/b.
	_, _ = sh(f.host, fmt.tprintf("git update-ref refs/sandbox/inst_t/checkpoints/a %s", f.base))
	_, _ = sh(f.box, fmt.tprintf("git update-ref refs/checkpoints/a/b %s && git bundle create -q '%s/t.bundle' refs/heads/heimdall/task_t refs/checkpoints/a/b ^%s", head, f.out, f.base))
	staged, _ := bridge_sandbox_bundle_take(f.out, "t.bundle", f.staging)
	_, reason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_t", "task_t")
	testing.expectf(t, strings.contains(reason, "nothing was written"), "transaction refused: %s", reason)
	testing.expect(t, !ref_exists(f.host, "refs/sandbox/inst_t/heads/heimdall/task_t"), "the task ref was not written either")
}
