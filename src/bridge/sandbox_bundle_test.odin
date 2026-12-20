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
	testing.expect(t, ref_exists(f.host, "refs/sandbox/inst_a/checkpoints/task_x/inst_a"), "checkpoint ref ingested")
	want := fmt.tprintf(`checkpoint|ok|{{"ref":"refs/sandbox/inst_a/checkpoints/task_x/inst_a","head":"%s"}}`, wip[:12])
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
	files := bridge_sandbox_files_json(f.host, f.base, head)
	testing.expect_value(t, files, `[{"path":"a.txt","status":"A","add":1,"del":0}]`)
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
	_ = bridge_sandbox_files_json(f.host, f.base, head)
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
	// existing refs/sandbox/inst_t/checkpoints/task_t/a blocks .../task_t/a/b.
	_, _ = sh(f.host, fmt.tprintf("git update-ref refs/sandbox/inst_t/checkpoints/task_t/a %s", f.base))
	_, _ = sh(f.box, fmt.tprintf("git update-ref refs/checkpoints/a/b %s && git bundle create -q '%s/t.bundle' refs/heads/heimdall/task_t refs/checkpoints/a/b ^%s", head, f.out, f.base))
	staged, _ := bridge_sandbox_bundle_take(f.out, "t.bundle", f.staging)
	_, reason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_t", "task_t")
	testing.expectf(t, strings.contains(reason, "nothing was written"), "transaction refused: %s", reason)
	testing.expect(t, !ref_exists(f.host, "refs/sandbox/inst_t/heads/heimdall/task_t"), "the task ref was not written either")
}

// M2.1 (spec §5.11): the sandbox profile is user-owned. A box commit that adds,
// changes, deletes or case-aliases .ninjy/sandbox.json is refused with nothing
// written, even when a later commit reverts it; a symlinked .ninjy replacing the
// file is refused too (and the loader refuses symlinks on the host).
@(test)
test_sandbox_bundle_ingest_refuses_policy_changes :: proc(t: ^testing.T) {
	f, ok := fixture(t, "policy")
	if !ok do return
	defer os.remove_all(f.root)
	cases := []string{
		"mkdir -p .ninjy && echo '{\"ham_ctl\":{\"allow\":[\"agent.artifact.create\"]}}' > .ninjy/sandbox.json && git add .ninjy",
		"mkdir -p .NINJY && echo '{}' > .NINJY/Sandbox.JSON && git add .NINJY",
		"mkdir -p .ninjy && echo '{}' > .ninjy/sandbox.json && git add .ninjy && git -c user.name=b -c user.email=b@b commit -q -m widen && git rm -q -r .ninjy && echo r > r.txt && git add r.txt",
	}
	for script, i in cases {
		branch := fmt.tprintf("heimdall/task_p%d", i)
		_, _ = sh(f.box, fmt.tprintf("git checkout -q -B %s %s", branch, f.base))
		head := box_commit(f, script)
		if !testing.expectf(t, head != "", "case %d committed", i) do continue
		_, bok := sh(f.box, fmt.tprintf("git bundle create -q '%s/p%d.bundle' refs/heads/%s ^%s", f.out, i, branch, f.base))
		if !testing.expect(t, bok, "bundle create") do continue
		staged, reason := bridge_sandbox_bundle_take(f.out, fmt.tprintf("p%d.bundle", i), f.staging)
		if !testing.expect(t, reason == "", reason) do continue
		_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_p", fmt.tprintf("task_p%d", i))
		testing.expectf(t, strings.contains(ireason, ".ninjy/sandbox.json"), "case %d refused: %s", i, ireason)
		testing.expectf(t, !ref_exists(f.host, fmt.tprintf("refs/sandbox/inst_p/heads/%s", branch)), "case %d: no ref written", i)
	}
}

// What the guard must not block: other .ninjy files, and a box branch that
// merges the USER's own policy change from the host (history the host has).
// Replacing the user's policy with a symlinked .ninjy is still refused.
@(test)
test_sandbox_bundle_ingest_policy_guard_allows_host_history :: proc(t: ^testing.T) {
	f, ok := fixture(t, "policyok")
	if !ok do return
	defer os.remove_all(f.root)
	ingest :: proc(f: Fixture, branch, bundle, task: string) -> string {
		_, _ = sh(f.box, fmt.tprintf("git bundle create -q '%s/%s' refs/heads/%s ^%s", f.out, bundle, branch, f.base))
		staged, reason := bridge_sandbox_bundle_take(f.out, bundle, f.staging)
		if reason != "" do return reason
		_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_q", task)
		return ireason
	}
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_q1")
	_ = box_commit(f, "mkdir -p .ninjy/apps && echo '{}' > .ninjy/apps/x.json && git add .ninjy")
	r1 := ingest(f, "heimdall/task_q1", "q1.bundle", "task_q1")
	testing.expectf(t, r1 == "", "another .ninjy file is ordinary work: %s", r1)
	// The user changes the policy on the host; the box merges it in.
	_, hok := sh(f.host, "mkdir -p .ninjy && echo '{\"tools\":{\"allow\":[]}}' > .ninjy/sandbox.json && git add .ninjy && git -c user.name=u -c user.email=u@u commit -q -m 'user policy'")
	testing.expect(t, hok, "user commit on the host")
	_, _ = sh(f.box, fmt.tprintf("git checkout -q -b heimdall/task_q2 %s", f.base))
	_ = box_commit(f, "echo w > w.txt && git add w.txt")
	_, mok := sh(f.box, "git fetch -q origin HEAD && git -c user.name=b -c user.email=b@b merge -q --no-edit FETCH_HEAD")
	testing.expect(t, mok, "box merges the host branch")
	r2 := ingest(f, "heimdall/task_q2", "q2.bundle", "task_q2")
	testing.expectf(t, r2 == "", "merging the user's own policy change is accepted: %s", r2)
	// Replacing the user's policy dir with a symlink deletes the file: refused.
	_, _ = sh(f.box, "git checkout -q -b heimdall/task_q3 heimdall/task_q2")
	_ = box_commit(f, "git rm -q -r .ninjy && ln -s /tmp .ninjy && git add .ninjy")
	r3 := ingest(f, "heimdall/task_q3", "q3.bundle", "task_q3")
	testing.expectf(t, strings.contains(r3, ".ninjy/sandbox.json"), "a symlinked .ninjy replacing the policy is refused: %s", r3)
}

// Review finding (blocker): history simplification let a merge take the policy
// from a side branch off an OLDER host commit (a wider policy, or no policy at
// all = defaults) with no commit listed. The state check refuses both.
@(test)
test_sandbox_bundle_ingest_refuses_policy_rollback_by_merge :: proc(t: ^testing.T) {
	f, ok := fixture(t, "rollback")
	if !ok do return
	defer os.remove_all(f.root)
	// Host history: base (no policy) -> OLD (wide policy) -> BASE2 (user tightens).
	_, hok := sh(f.host, "mkdir -p .ninjy && echo '{\"egress\":{\"allow\":[\"wide.example\"]}}' > .ninjy/sandbox.json && git add .ninjy && git -c user.name=u -c user.email=u@u commit -q -m old && echo '{\"egress\":{\"allow\":[]}}' > .ninjy/sandbox.json && git add .ninjy && git -c user.name=u -c user.email=u@u commit -q -m tighten")
	testing.expect(t, hok, "host history")
	old, _ := sh(f.host, "git rev-parse HEAD~1")
	base2, _ := sh(f.host, "git rev-parse HEAD")
	old, base2 = strings.trim_space(old), strings.trim_space(base2)
	_, fok := sh(f.box, "git fetch -q origin HEAD")
	testing.expect(t, fok, "box sees the host history (as /host-objects gives it)")
	cases := []struct{ side_from, name: string }{{old, "wide"}, {f.base, "none"}}
	for c, i in cases {
		branch := fmt.tprintf("heimdall/task_rb%d", i)
		script := fmt.tprintf("git checkout -q -B side%d %s && echo s > s%d.txt && git add s%d.txt && git -c user.name=b -c user.email=b@b commit -q -m side && git checkout -q -B %s %s && echo w > w%d.txt && git add w%d.txt && git -c user.name=b -c user.email=b@b commit -q -m work && git -c user.name=b -c user.email=b@b merge -q --no-commit -s ours side%d && (git checkout side%d -- .ninjy 2>/dev/null || git rm -q -r .ninjy) && git -c user.name=b -c user.email=b@b commit -q -m merge",
			i, c.side_from, i, i, branch, base2, i, i, i, i)
		_, made := sh(f.box, script)
		if !testing.expectf(t, made, "case %s crafted", c.name) do continue
		// The crafted merge really is invisible to the history check alone.
		hidden, _ := sh(f.box, fmt.tprintf("git rev-list --max-count=1 %s --not %s -- ':(icase).ninjy/sandbox.json'", branch, base2))
		testing.expectf(t, strings.trim_space(hidden) == "", "case %s: history alone sees nothing (%s)", c.name, hidden)
		_, bok := sh(f.box, fmt.tprintf("git bundle create -q '%s/rb%d.bundle' refs/heads/%s ^%s", f.out, i, branch, base2))
		if !testing.expect(t, bok, "bundle create") do continue
		staged, reason := bridge_sandbox_bundle_take(f.out, fmt.tprintf("rb%d.bundle", i), f.staging)
		if !testing.expect(t, reason == "", reason) do continue
		_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_rb", fmt.tprintf("task_rb%d", i))
		testing.expectf(t, strings.contains(ireason, ".ninjy/sandbox.json"), "case %s refused: %s", c.name, ireason)
		testing.expectf(t, !ref_exists(f.host, fmt.tprintf("refs/sandbox/inst_rb/heads/%s", branch)), "case %s: no ref written", c.name)
	}
}

// Review finding (blocker, round 2): two incomparable merge bases with
// different policies. Host: R (wide) -> B on a branch tightens (OLDER date);
// A on main is unrelated (NEWER date, still wide); host HEAD M = merge(A, B)
// is tight. A box based on A merges B keeping A's wide policy: history and a
// single merge base (A) both pass, but merging it into M would restore the wide
// policy. Every base must match: refused. Merging the tight state is accepted.
@(test)
test_sandbox_bundle_ingest_policy_criss_cross_bases :: proc(t: ^testing.T) {
	f, ok := fixture(t, "crisscross")
	if !ok do return
	defer os.remove_all(f.root)
	// Built without fmt: the JSON braces would be read as format syntax.
	script := `set -e
g="git -c user.name=u -c user.email=u@u"
main=$(git rev-parse --abbrev-ref HEAD)
mkdir -p .ninjy && echo '{"egress":{"allow":["wide.example"]}}' > .ninjy/sandbox.json && git add .ninjy && $g commit -q -m R
git checkout -q -b tighten
echo '{"egress":{"allow":[]}}' > .ninjy/sandbox.json && git add .ninjy && GIT_COMMITTER_DATE="2001-01-01T00:00:00" GIT_AUTHOR_DATE="2001-01-01T00:00:00" $g commit -q -m B
git checkout -q "$main"
echo a > a.txt && git add a.txt && GIT_COMMITTER_DATE="2030-01-01T00:00:00" GIT_AUTHOR_DATE="2030-01-01T00:00:00" $g commit -q -m A
$g merge -q --no-edit tighten
test "$(cat .ninjy/sandbox.json)" = '{"egress":{"allow":[]}}'`
	_, hok := sh(f.host, script)
	if !testing.expect(t, hok, "host criss-cross history") do return
	a, _ := sh(f.host, "git rev-parse HEAD^1")
	b, _ := sh(f.host, "git rev-parse tighten")
	a, b = strings.trim_space(a), strings.trim_space(b)
	_, fok := sh(f.box, "git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'")
	testing.expect(t, fok, "box sees the host history")
	// Wide: work on A, merge B but keep A's policy.
	_, wok := sh(f.box, fmt.tprintf("git checkout -q -b heimdall/task_cc1 %s && echo w > w.txt && git add w.txt && git -c user.name=b -c user.email=b@b commit -q -m work && git -c user.name=b -c user.email=b@b merge -q --no-commit %s; git checkout HEAD -- .ninjy && git -c user.name=b -c user.email=b@b commit -q -m merge", a, b))
	testing.expect(t, wok, "box merge keeping the wide policy")
	// The graph really has two merge bases (A wide, B tight) with host HEAD.
	head, _ := sh(f.host, "git rev-parse HEAD")
	nb, _ := sh(f.box, fmt.tprintf("git merge-base --all heimdall/task_cc1 %s | wc -l", strings.trim_space(head)))
	testing.expectf(t, strings.trim_space(nb) == "2", "two merge bases (%s)", nb)
	_, bok := sh(f.box, fmt.tprintf("git bundle create -q '%s/cc1.bundle' refs/heads/heimdall/task_cc1 ^%s", f.out, f.base))
	if !testing.expect(t, bok, "bundle") do return
	staged, reason := bridge_sandbox_bundle_take(f.out, "cc1.bundle", f.staging)
	if !testing.expect(t, reason == "", reason) do return
	_, ireason := bridge_sandbox_bundle_ingest(f.host, staged, "inst_cc", "task_cc1")
	testing.expectf(t, strings.contains(ireason, ".ninjy/sandbox.json"), "criss-cross rollback refused: %s", ireason)
	testing.expect(t, !ref_exists(f.host, "refs/sandbox/inst_cc/heads/heimdall/task_cc1"), "no ref written")
	// Tight: the same shape, but the merge takes the user's tightened policy.
	_, tok := sh(f.box, fmt.tprintf("git checkout -q -b heimdall/task_cc2 %s && echo w2 > w2.txt && git add w2.txt && git -c user.name=b -c user.email=b@b commit -q -m work && git -c user.name=b -c user.email=b@b merge -q --no-edit %s", a, b))
	testing.expect(t, tok, "box merge taking the user's policy")
	_, b2 := sh(f.box, fmt.tprintf("git bundle create -q '%s/cc2.bundle' refs/heads/heimdall/task_cc2 ^%s", f.out, f.base))
	if !testing.expect(t, b2, "bundle") do return
	staged2, reason2 := bridge_sandbox_bundle_take(f.out, "cc2.bundle", f.staging)
	if !testing.expect(t, reason2 == "", reason2) do return
	_, ireason2 := bridge_sandbox_bundle_ingest(f.host, staged2, "inst_cc", "task_cc2")
	testing.expectf(t, ireason2 == "", "merging the user's tightened policy is accepted: %s", ireason2)
}
