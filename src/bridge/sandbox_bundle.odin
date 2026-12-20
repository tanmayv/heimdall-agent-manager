#+build !windows
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Strict bundle ingest: the ONLY way work leaves a sandbox box
// (docs/specs/sandboxed-agents.md §5.4, S1 check 5; M1.4).
//
// The box makes a bundle inside the container (`git bundle create` in /work,
// written to its box-writable /out). The host then, without ever opening the
// box clone as a repository:
//   1. takes a host-owned copy: lstat the expected path, require a regular
//      file (not a symlink, not a directory) within the size cap, open it with
//      O_NOFOLLOW and copy it into a 0700 staging dir outside every box mount;
//   2. checks it under JAILED git in the host repo: `bundle verify` (header and
//      prerequisites only, NOT a safety check), then `index-pack --strict
//      --fsck-objects --fix-thin` on the pack with every listed fsck message an
//      error ON THE COMMAND LINE (index-pack ignores fsck.<id> config), which refuses
//      `.git` tree-entry aliases (git~1, case, Unicode/HFS+, NTFS) before the
//      pack is kept;
//   3. only then writes refs, taking each tip from the verified bundle's OWN ref
//      list and confirming the tip commit is now in the host repo:
//        refs/heads/heimdall/<task> -> refs/sandbox/<instance>/heads/heimdall/<task>
//        refs/checkpoints/<name>    -> refs/sandbox/<instance>/checkpoints/<task>/<name>
//      Any other ref in the bundle refuses the whole bundle.
// The host repo's own config is the host's and stays trusted; system and global
// config, hooks, fsmonitor and ext transports are off (jailed git).

SANDBOX_BUNDLE_MAX_BYTES :: i64(512 * 1024 * 1024)
SANDBOX_GIT_TIMEOUT      :: 2 * time.Minute

// The fixed jailed-git settings (spec §5.4 step 3), extending work_delivery_git.
SANDBOX_JAILED_GIT_CONFIG :: []string{
	"core.hooksPath=/dev/null", "core.fsmonitor=false", "protocol.ext.allow=never",
	"transfer.fsckObjects=true", "fetch.fsckObjects=true", "receive.fsckObjects=true",
	"gc.auto=0", "maintenance.auto=false", "submodule.recurse=false",
	"core.attributesFile=/dev/null", "core.pager=cat",
}

// Fsck messages made fatal for index-pack. index-pack does not read fsck.<id>
// config: severities only reach it as --strict=<id>=<sev> (review finding,
// checked with git 2.54). .git aliases (hasDotgit) are errors by default too.
SANDBOX_FSCK_ERRORS :: "hasDotgit=error,hasDotdot=error,gitmodulesSymlink=error,gitmodulesPath=error,gitmodulesUrl=error,gitmodulesName=error,gitattributesSymlink=error,gitignoreSymlink=error,mailmapSymlink=error,fullPathname=error,zeroPaddedFilemode=error,badTreeSha1=error,duplicateEntries=error"

SANDBOX_JAILED_GIT_ENV :: []string{
	"GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_TERMINAL_PROMPT=0",
	"GIT_OPTIONAL_LOCKS=0", "GIT_NO_REPLACE_OBJECTS=1", "GIT_GRAFT_FILE=/dev/null", "LC_ALL=C",
}

// bridge_sandbox_jailed_git_argv: git -C <repo> <fixed -c set> <args...>.
bridge_sandbox_jailed_git_argv :: proc(git, repo: string, args: []string, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, allocator)
	append(&out, git, "-C", repo)
	for s in SANDBOX_JAILED_GIT_CONFIG do append(&out, "-c", s)
	for a in args do append(&out, a)
	return out[:]
}

// sandbox_jailed_git runs jailed git in the host repo; stdin_path optional.
sandbox_jailed_git :: proc(repo: string, args: []string, stdin_path := "") -> (out: string, ok: bool) {
	git := bridge_runtime_find_on_path("git")
	defer delete(git)
	if git == "" do return "git not found", false
	in_file: ^os.File
	if stdin_path != "" {
		f, err := os.open(stdin_path)
		if err != nil do return "cannot open the staged pack", false
		in_file = f
	}
	defer if in_file != nil do os.close(in_file)
	r := bridge_app_exec(bridge_sandbox_jailed_git_argv(git, repo, args), {
		cwd = repo, stdin = in_file, env = bridge_app_env(SANDBOX_JAILED_GIT_ENV),
		timeout = SANDBOX_GIT_TIMEOUT, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT,
	})
	return r.output, r.end == .Exited && r.exit_code == 0
}

// bridge_sandbox_bundle_take makes the host-owned copy of out_dir/name in
// staging_dir (created 0700). Refuses symlinks, directories, anything not a
// regular file, and files over max_bytes. Returns the staged path.
bridge_sandbox_bundle_take :: proc(out_dir, name, staging_dir: string, max_bytes := SANDBOX_BUNDLE_MAX_BYTES) -> (staged: string, reason: string) {
	if name == "" || strings.contains_any(name, "/\x00") || name == "." || name == ".." do return "", "invalid bundle name"
	src, _ := filepath.join({out_dir, name}, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(src, context.temp_allocator), &st) != .OK do return "", "no bundle at the expected path"
	if posix.S_ISLNK(st.st_mode) do return "", "the bundle path is a symlink"
	if posix.S_ISDIR(st.st_mode) do return "", "the bundle path is a directory"
	if !posix.S_ISREG(st.st_mode) do return "", "the bundle path is not a regular file"
	if i64(st.st_size) > max_bytes do return "", "the bundle is over the size cap"
	fd := posix.open(strings.clone_to_cstring(src, context.temp_allocator), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 do return "", "cannot open the bundle without following links"
	defer posix.close(fd)
	// Re-check what was actually opened (the path may have been swapped).
	fst: posix.stat_t
	if posix.fstat(fd, &fst) != .OK || !posix.S_ISREG(fst.st_mode) do return "", "the opened bundle is not a regular file"
	if os.make_directory_all(staging_dir, {.Read_User, .Write_User, .Execute_User}) != nil && !os.is_dir(staging_dir) do return "", "cannot create the staging dir"
	_ = os.chmod(staging_dir, {.Read_User, .Write_User, .Execute_User})
	dst, _ := filepath.join({staging_dir, name}, context.temp_allocator)
	_ = os.remove(dst)
	out := posix.open(strings.clone_to_cstring(dst, context.temp_allocator), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if out < 0 do return "", "cannot create the staged copy"
	defer posix.close(out)
	buf: [65536]byte
	total: i64
	for {
		n := posix.read(fd, raw_data(buf[:]), len(buf))
		if n < 0 && posix.errno() == .EINTR do continue
		if n < 0 do return "", "read failed"
		if n == 0 do break
		total += i64(n)
		if total > max_bytes {
			_ = os.remove(dst)
			return "", "the bundle is over the size cap"
		}
		written := 0
		for written < int(n) {
			w := posix.write(out, raw_data(buf[written:n]), uint(int(n) - written))
			if w <= 0 {
				_ = os.remove(dst)
				return "", "write failed"
			}
			written += int(w)
		}
	}
	// The box's copy is spent: remove it so /out never accumulates bundles.
	_ = os.remove(src)
	return strings.clone(dst, context.temp_allocator), ""
}

Sandbox_Bundle_Ref :: struct { sha, name, target: string }

// bridge_sandbox_bundle_target maps a bundle ref to the host ref it may write,
// or "" when the bundle may not carry it.
bridge_sandbox_bundle_target :: proc(instance_id, task_id, name: string, allocator := context.temp_allocator) -> string {
	if task_id != "" && name == strings.concatenate({"refs/heads/heimdall/", task_id}, context.temp_allocator) {
		return strings.concatenate({"refs/sandbox/", instance_id, "/heads/heimdall/", task_id}, allocator)
	}
	if strings.has_prefix(name, "refs/checkpoints/") {
		rest := name[len("refs/checkpoints/"):]
		if rest == "" || !sandbox_ref_component_ok(rest) do return ""
		// Kept per task (REQ-SBX-RES-4): a relaunched box restores only its own
		// task's checkpoint, never another task's WIP from the same instance.
		if task_id == "" || !sandbox_ref_component_ok(task_id) || strings.contains(task_id, "/") do return ""
		return strings.concatenate({bridge_sandbox_checkpoint_prefix(instance_id, task_id, context.temp_allocator), rest}, allocator)
	}
	return ""
}

// bridge_sandbox_checkpoint_prefix: where the host keeps one task's ingested
// checkpoints of one instance (trailing slash).
bridge_sandbox_checkpoint_prefix :: proc(instance_id, task_id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"refs/sandbox/", instance_id, "/checkpoints/", task_id, "/"}, allocator)
}

@(private = "file")
sandbox_ref_component_ok :: proc(s: string) -> bool {
	if len(s) > 200 || strings.contains(s, "..") || strings.has_prefix(s, "/") || strings.has_suffix(s, "/") || strings.has_suffix(s, ".lock") do return false
	for c in s do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '/') do return false
	return true
}

@(private = "file")
sandbox_is_sha :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 do return false
	for c in s do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// sandbox_checkpoint_event_detail is the typed detail of a 'checkpoint' event.
sandbox_checkpoint_event_detail :: proc(ref, sha: string) -> string {
	out, _ := json.marshal(struct{ref, head: string}{ref, sha[:min(12, len(sha))]}, allocator = context.temp_allocator)
	return string(out)
}

// bridge_sandbox_bundle_ingest checks a STAGED (host-owned) bundle in the host
// repo and, only if every check passes, writes its refs under
// refs/sandbox/<instance>/. Nothing is written on any failure.
bridge_sandbox_bundle_ingest :: proc(repo, staged, instance_id, task_id: string, chain_id := "", project_id := "") -> (refs: []Sandbox_Bundle_Ref, reason: string) {
	if !sandbox_ref_component_ok(instance_id) || strings.contains(instance_id, "/") do return nil, "invalid instance id"
	if _, ok := sandbox_jailed_git(repo, {"bundle", "verify", "-q", staged}); !ok do return nil, "bundle verify failed (bad header or missing prerequisites)"
	heads, hok := sandbox_jailed_git(repo, {"bundle", "list-heads", staged})
	if !hok do return nil, "cannot list the bundle's refs"
	list := make([dynamic]Sandbox_Bundle_Ref, context.temp_allocator)
	for line in strings.split_lines(heads, context.temp_allocator) {
		l := strings.trim_space(line)
		if l == "" do continue
		sp := strings.index_byte(l, ' ')
		if sp < 0 do return nil, "malformed bundle ref list"
		sha, name := l[:sp], l[sp + 1:]
		if !sandbox_is_sha(sha) do return nil, "malformed bundle ref list"
		target := bridge_sandbox_bundle_target(instance_id, task_id, name)
		if target == "" do return nil, fmt.tprintf("the bundle carries a ref it may not (%s)", name)
		append(&list, Sandbox_Bundle_Ref{sha = strings.clone(sha, context.temp_allocator), name = strings.clone(name, context.temp_allocator), target = target})
	}
	if len(list) == 0 do return nil, "the bundle carries no refs"
	// The pack follows the header's blank line; index it strictly into the repo.
	pack, preason := sandbox_bundle_split_pack(staged)
	if preason != "" do return nil, preason
	defer os.remove(pack)
	strict := strings.concatenate({"--strict=", SANDBOX_FSCK_ERRORS}, context.temp_allocator)
	fsck := strings.concatenate({"--fsck-objects=", SANDBOX_FSCK_ERRORS}, context.temp_allocator)
	if out, ok := sandbox_jailed_git(repo, {"index-pack", strict, fsck, "--fix-thin", "--stdin"}, pack); !ok {
		detail := strings.trim_space(out)
		if len(detail) > 300 do detail = detail[:300]
		return nil, fmt.tprintf("objects failed the strict check: %s", detail)
	}
	for r in list {
		if _, ok := sandbox_jailed_git(repo, {"cat-file", "-e", strings.concatenate({r.sha, "^{commit}"}, context.temp_allocator)}); !ok {
			return nil, fmt.tprintf("tip %s of %s is not a commit in the host repo after indexing", r.sha[:12], r.name)
		}
	}
	// The sandbox profile is user-owned (spec §5.11, REQ-SBX-14): no commit the
	// box adds may touch the policy file, in any letter case (a case-insensitive
	// host checkout would read .NINJY/Sandbox.json). History the host already
	// has (every existing ref) is not re-judged; nothing is written on refusal.
	// Two checks per tip. History: no new commit touches the file (refuses even
	// add-then-revert). State (review finding): history simplification lets a
	// merge take the file from a side branch off an OLDER host commit, so the
	// policy entries at the tip must equal those at the tip's merge-base with
	// the host's checked-out branch (where the work merges). That still allows a
	// box branch that merged the user's own policy change.
	policy_spec := strings.concatenate({":(icase)", SANDBOX_POLICY_FILE}, context.temp_allocator)
	for r in list {
		touched, ok := sandbox_jailed_git(repo, {"rev-list", "--max-count=1", r.sha, "--not", "--all", "--", policy_spec})
		if !ok do return nil, "cannot check the bundle for sandbox policy changes"
		if strings.trim_space(touched) != "" {
			return nil, fmt.tprintf("commit %s changes %s: the sandbox profile is owned by the user and cannot be changed from a box", strings.trim_space(touched)[:12], SANDBOX_POLICY_FILE)
		}
		// State rule (review findings, rounds 1-2): merging the tip into the host
		// branch cannot change the policy when the tip's policy state equals
		// (a) the host branch's current state (both sides agree), or (b) the
		// state at EVERY merge base (the box side did not change it; with
		// criss-cross history git picks one base by date and a recursive merge
		// uses a virtual base, so one base is not enough). Anything else is a
		// rollback or a change and is refused.
		got, gok := sandbox_policy_state(repo, r.sha)
		head_state, hok := sandbox_policy_state(repo, "HEAD")
		if !gok || !hok do return nil, "cannot check the bundle for sandbox policy changes"
		bases, bok := sandbox_jailed_git(repo, {"merge-base", "--all", r.sha, "HEAD"})
		nbases, bases_agree := 0, true
		for line in strings.split_lines(bases, context.temp_allocator) {
			base := strings.trim_space(line)
			if base == "" do continue
			if !sandbox_is_sha(base) do return nil, "cannot check the bundle for sandbox policy changes"
			nbases += 1
			want, wok := sandbox_policy_state(repo, base)
			if !wok do return nil, "cannot check the bundle for sandbox policy changes"
			if want != got do bases_agree = false
		}
		if !bok || nbases == 0 do return nil, fmt.tprintf("cannot check %s against the host branch: the tip shares no history with it", SANDBOX_POLICY_FILE)
		if got != head_state && !bases_agree {
			return nil, fmt.tprintf("tip %s of %s changes %s relative to the host branch: the sandbox profile is owned by the user and cannot be changed from a box", r.sha[:12], r.name, SANDBOX_POLICY_FILE)
		}
	}
	// One transaction: every ref or none.
	txn := strings.builder_make(context.temp_allocator)
	strings.write_string(&txn, "start\n")
	for r in list do fmt.sbprintf(&txn, "update %s %s\n", r.target, r.sha)
	strings.write_string(&txn, "prepare\ncommit\n")
	txn_path := strings.concatenate({staged, ".txn"}, context.temp_allocator)
	if os.write_entire_file(txn_path, strings.to_string(txn)) != nil do return nil, "cannot stage the ref transaction"
	defer os.remove(txn_path)
	if out, ok := sandbox_jailed_git(repo, {"update-ref", "--stdin"}, txn_path); !ok {
		return nil, fmt.tprintf("the ref transaction failed; nothing was written: %s", strings.trim_space(out))
	}
	// Events only once the refs are committed.
	for r in list {
		if strings.has_prefix(r.name, "refs/checkpoints/") {
			bridge_sandbox_event_emit("checkpoint", instance_id, chain_id, project_id, "ok", sandbox_checkpoint_event_detail(r.target, r.sha))
		}
	}
	return list[:], ""
}

// sandbox_policy_state describes, for commit, every top-level entry named
// .ninjy in any letter case: a non-tree entry by its mode and object (a
// symlink or file standing in for the dir), a tree by its sandbox.json entries
// in any letter case. Two commits with equal states give the host loader the
// same policy. Other .ninjy files do not count.
@(private = "file")
sandbox_policy_state :: proc(repo, commit: string) -> (state: string, ok: bool) {
	top, tok := sandbox_jailed_git(repo, {"ls-tree", "-z", commit})
	if !tok do return "", false
	b := strings.builder_make(context.temp_allocator)
	for entry in strings.split(top, "\x00", context.temp_allocator) {
		mode, kind, oid, name, parsed := sandbox_ls_tree_entry(entry)
		if !parsed || strings.to_lower(name, context.temp_allocator) != ".ninjy" do continue
		if kind != "tree" {
			fmt.sbprintf(&b, "%s %s %s %s;", name, mode, kind, oid)
			continue
		}
		inner, iok := sandbox_jailed_git(repo, {"ls-tree", "-z", oid})
		if !iok do return "", false
		for e in strings.split(inner, "\x00", context.temp_allocator) {
			m, k, o, n, p := sandbox_ls_tree_entry(e)
			if p && strings.to_lower(n, context.temp_allocator) == "sandbox.json" do fmt.sbprintf(&b, "%s/%s %s %s %s;", name, n, m, k, o)
		}
	}
	return strings.to_string(b), true
}

// sandbox_ls_tree_entry parses "<mode> <type> <oid>\t<name>".
@(private = "file")
sandbox_ls_tree_entry :: proc(line: string) -> (mode, kind, oid, name: string, ok: bool) {
	tab := strings.index_byte(line, '\t')
	if tab < 0 do return
	fields := strings.fields(line[:tab], context.temp_allocator)
	if len(fields) != 3 do return
	return fields[0], fields[1], fields[2], line[tab + 1:], true
}

// sandbox_bundle_split_pack streams the pack part of a staged bundle (after the
// header's first blank line) into a file next to it, never loading the bundle.
@(private = "file")
sandbox_bundle_split_pack :: proc(staged: string) -> (pack: string, reason: string) {
	f, err := os.open(staged)
	if err != nil do return "", "cannot read the staged bundle"
	defer os.close(f)
	head: [64 * 1024]byte
	n, _ := os.read(f, head[:])
	if n <= 0 do return "", "empty bundle"
	i := strings.index(string(head[:n]), "\n\n")
	if i < 0 do return "", "malformed bundle header"
	offset := i + 2
	if n - offset < 4 || string(head[offset:offset + 4]) != "PACK" do return "", "the bundle carries no pack"
	pack = strings.concatenate({staged, ".pack"}, context.temp_allocator)
	out, oerr := os.open(pack, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if oerr != nil do return "", "cannot stage the pack"
	defer os.close(out)
	if _, werr := os.write(out, head[offset:n]); werr != nil do return "", "cannot stage the pack"
	buf: [64 * 1024]byte
	for {
		m, rerr := os.read(f, buf[:])
		if m > 0 {
			if _, werr := os.write(out, buf[:m]); werr != nil do return "", "cannot stage the pack"
		}
		if rerr != nil || m <= 0 do break
	}
	return pack, ""
}

// bridge_sandbox_advance_task_branch fast-forwards the host's own
// refs/heads/heimdall/<task> to head only when head descends from base (and the
// current branch tip, if any). Never a non-fast-forward.
bridge_sandbox_advance_task_branch :: proc(repo, task_id, base, head: string) -> (ok: bool, reason: string) {
	if !sandbox_is_sha(head) || !sandbox_is_sha(base) do return false, "invalid head or base"
	if _, anc := sandbox_jailed_git(repo, {"merge-base", "--is-ancestor", base, head}); !anc do return false, "the submitted head does not descend from the task's base"
	branch := strings.concatenate({"refs/heads/heimdall/", task_id}, context.temp_allocator)
	cur, has := sandbox_jailed_git(repo, {"rev-parse", "--verify", "-q", branch})
	cur = strings.trim_space(cur)
	if has && cur != "" {
		if _, ff := sandbox_jailed_git(repo, {"merge-base", "--is-ancestor", cur, head}); !ff do return false, "the submitted head is not a fast-forward of the host task branch"
		if _, w := sandbox_jailed_git(repo, {"update-ref", branch, head, cur}); !w do return false, "cannot advance the host task branch"
		return true, ""
	}
	if _, w := sandbox_jailed_git(repo, {"update-ref", branch, head, ""}); !w do return false, "cannot create the host task branch"
	return true, ""
}
