package main

import "core:fmt"
import "core:strings"
import "core:time"

Taskv2_Work_Base :: struct {
	sha, source, destination: string,
}

taskv2_read_commit :: proc(g: WD_Git, path, ref: string) -> string {
	expr := strings.concatenate({ref, "^{commit}"}, context.temp_allocator)
	out, status := wd_git_call(g, path, {"rev-parse", "--verify", "--end-of-options", expr})
	sha := strings.trim_space(out)
	return sha if status == 0 && wd_sha(sha) else ""
}

taskv2_default_origin_branch :: proc(g: WD_Git, path: string) -> string {
	out, status := wd_git_call(g, path, {"ls-remote", "--symref", "--", "origin", "HEAD"}, 15*time.Second)
	if status != 0 do return ""
	for line in strings.split_lines_iterator(&out) {
		if strings.has_prefix(line, "ref: refs/heads/") && strings.has_suffix(line, "\tHEAD") {
			return strings.trim_suffix(strings.trim_prefix(line, "ref: refs/heads/"), "\tHEAD")
		}
	}
	return ""
}

// Named Git destination only. The worktree add never sees the shared
// checkout's HEAD, even if the owner is on a different branch or detached.
taskv2_select_work_base :: proc(g: WD_Git, path, configured_destination: string) -> Taskv2_Work_Base {
	destination := configured_destination
	_, remote_status := wd_git_call(g, path, {"config", "--get", "remote.origin.url"})
	if remote_status != 0 && remote_status != 1 do return {}
	remote := remote_status == 0 || strings.has_prefix(destination,"origin/") || strings.has_prefix(destination,"refs/remotes/origin/")
	branch: string
	if destination != "" {
		b, valid := wd_destination_branch(destination)
		if !valid do return {}
		branch = b
	} else if remote {
		branch = taskv2_default_origin_branch(g, path)
		if branch == "" {
			ref, status := wd_git_call(g, path, {"symbolic-ref", "-q", "refs/remotes/origin/HEAD"})
			if status == 0 do branch = strings.trim_prefix(strings.trim_space(ref), "refs/remotes/origin/")
		}
	}
	if branch == "" {
		ref, status := wd_git_call(g, path, {"symbolic-ref", "-q", "HEAD"})
		if status != 0 do return {}
		branch = strings.trim_prefix(strings.trim_space(ref), "refs/heads/")
	}
	if !wd_fetch_branch(branch) do return {}
	_, valid := wd_git_call(g,path,{"check-ref-format",fmt.tprintf("refs/heads/%s",branch)})
	if valid != 0 do return {}
	if remote {
		if destination == "" do destination = fmt.tprintf("origin/%s", branch)
		// A unique scratch ref gives us the exact result of this fetch without
		// racing FETCH_HEAD or changing the owner's tracking configuration.
		scratch := fmt.tprintf("refs/heimdall/provision/%d", time.to_unix_nanoseconds(time.now()))
		spec := fmt.tprintf("+refs/heads/%s:%s", branch, scratch)
		defer { _, _ = wd_git_call(g, path, {"update-ref", "-d", scratch}) }
		_, fetched := wd_git_call(g, path, {"fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--refmap=", "origin", spec}, 20*time.Second)
		if fetched == 0 {
			sha := taskv2_read_commit(g, path, scratch)
			if sha != "" do return {sha, "origin_fetched", destination}
		}
		last_known := taskv2_read_commit(g, path, fmt.tprintf("refs/remotes/origin/%s", branch))
		if last_known != "" do return {last_known, "remote_tracking_fallback", destination}
		return {}
	}
	// Local-only repositories have no origin tip to fetch. Use their named
	// local destination ref, not an implicit HEAD or an unborn branch.
	if destination == "" do destination = fmt.tprintf("refs/heads/%s", branch)
	return {taskv2_read_commit(g, path, fmt.tprintf("refs/heads/%s",branch)), "manual", destination}
}

// wd_fetch_branch reports whether branch is a plain Git branch name that is
// safe to put in a ref or refspec.
wd_fetch_branch :: proc(branch: string) -> bool {
	// The inventory may contain invalid Git names. Never let one become a
	// wildcard, refspec separator or negative pattern in an observation.
	if branch=="" || strings.has_prefix(branch,"-") || strings.contains_any(branch," ~^:?*[\\") ||
		strings.has_prefix(branch,"/") || strings.has_suffix(branch,"/") { return false }
	for c in transmute([]byte)branch do if c<=32 || c==127 do return false
	return true
}

wd_destination_branch :: proc(destination: string) -> (branch: string, ok: bool) {
	switch {
	case strings.has_prefix(destination,"refs/heads/"):
		branch=destination[len("refs/heads/"):]
	case strings.has_prefix(destination,"refs/remotes/origin/"):
		branch=destination[len("refs/remotes/origin/"):]
	case strings.has_prefix(destination,"refs/remotes/"):
		return // Only the configured origin is observed.
	case strings.has_prefix(destination,"origin/"):
		branch=destination[len("origin/"):]
	case:
		branch=destination
	}
	return branch,wd_fetch_branch(branch)
}
