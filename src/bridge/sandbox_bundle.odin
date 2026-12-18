#+build !windows
package main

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
//      --fsck-objects --fix-thin` on the pack with fsck.* errors, which refuses
//      `.git` tree-entry aliases (git~1, case, Unicode/HFS+, NTFS) before the
//      pack is kept;
//   3. only then writes refs, taking each tip from the verified bundle's OWN ref
//      list and confirming the tip commit is now in the host repo:
//        refs/heads/heimdall/<task> -> refs/sandbox/<instance>/heads/heimdall/<task>
//        refs/checkpoints/<name>    -> refs/sandbox/<instance>/checkpoints/<name>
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
	// Every fsck finding is fatal, .git aliases included.
	"fsck.hasDotgit=error", "fsck.hasDotdot=error", "fsck.gitmodulesSymlink=error",
	"fsck.gitmodulesPath=error", "fsck.gitmodulesUrl=error", "fsck.gitattributesSymlink=error",
	"fsck.gitignoreSymlink=error", "fsck.mailmapSymlink=error",
}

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
		return strings.concatenate({"refs/sandbox/", instance_id, "/checkpoints/", rest}, allocator)
	}
	return ""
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

// Seam: checkpoint events (tests substitute a fake sink).
sandbox_checkpoint_event: proc(instance_id, chain_id, project_id, detail: string) = proc(instance_id, chain_id, project_id, detail: string) {
	bridge_sandbox_event_emit("checkpoint", instance_id, chain_id, project_id, "ok", detail)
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
	if out, ok := sandbox_jailed_git(repo, {"index-pack", "--strict", "--fsck-objects", "--fix-thin", "--stdin"}, pack); !ok {
		detail := strings.trim_space(out)
		if len(detail) > 300 do detail = detail[:300]
		return nil, fmt.tprintf("objects failed the strict check: %s", detail)
	}
	for r in list {
		if _, ok := sandbox_jailed_git(repo, {"cat-file", "-e", strings.concatenate({r.sha, "^{commit}"}, context.temp_allocator)}); !ok {
			return nil, fmt.tprintf("tip %s of %s is not a commit in the host repo after indexing", r.sha[:12], r.name)
		}
	}
	for r in list {
		if _, ok := sandbox_jailed_git(repo, {"update-ref", r.target, r.sha}); !ok do return nil, fmt.tprintf("cannot write %s", r.target)
		if strings.has_prefix(r.name, "refs/checkpoints/") && sandbox_checkpoint_event != nil {
			sandbox_checkpoint_event(instance_id, chain_id, project_id, fmt.tprintf("%s %s", r.target, r.sha[:12]))
		}
	}
	return list[:], ""
}

// sandbox_bundle_split_pack writes the pack part of a staged bundle (after the
// header's first blank line) next to it.
@(private = "file")
sandbox_bundle_split_pack :: proc(staged: string) -> (pack: string, reason: string) {
	data, err := os.read_entire_file(staged, context.temp_allocator)
	if err != nil do return "", "cannot read the staged bundle"
	i := strings.index(string(data), "\n\n")
	if i < 0 do return "", "malformed bundle header"
	body := data[i + 2:]
	if len(body) < 12 || string(body[:4]) != "PACK" do return "", "the bundle carries no pack"
	pack = strings.concatenate({staged, ".pack"}, context.temp_allocator)
	if os.write_entire_file(pack, body) != nil do return "", "cannot stage the pack"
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

// bridge_sandbox_diff_files lists base..head changes computed in the HOST repo.
bridge_sandbox_diff_files :: proc(repo, base, head: string) -> string {
	out, ok := sandbox_jailed_git(repo, {"diff", "--no-ext-diff", "--no-textconv", "--numstat", "-z", "--no-renames", base, head})
	_ = ok
	return out
}
