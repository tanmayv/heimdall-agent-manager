package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import libvcs "odin_test:lib/vcs"
import "core:time"
import cfg_lib "odin_test:lib/config"
import jsonx "odin_test:lib/jsonx"
import httpc "odin_test:lib/httpc"
import domain "odin_test:hub/domain"
import ws "odin_test:lib/ws"

// Repo tasks (delivery records, checkpoint 3). The hub places a task with a
// repo by repo, not by chain directory: the lease pack's placement.repo names
// the repo, destination and task branch, and this machine decides the paths.
//
//   ~/.heimdall/repos.json                links: repo_id -> your own clone
//   ~/.heimdall/repos/<repo_id>.git       a bare clone Heimdall made
//   ~/.heimdall/worktrees/<slug>/<task>   the task's worktree
//
// Heimdall never checks out, merges or writes in your own clone's working
// tree: worktrees and merges use separate checkouts that share its objects.
// HEIMDALL_DELIVERY_HOME overrides ~/.heimdall (tests).

Delivery_Repo_Spec :: struct {
	repo_id, name, vcs, remote_url, clone_url, dest, branch: string,
}

DELIVERY_CLONE_TIMEOUT :: 10 * time.Minute
DELIVERY_NETWORK_TIMEOUT :: 2 * time.Minute

delivery_home :: proc() -> string {
	// Uid-separated remote mode (C3.4): clones and worktrees are box's.
	if bridge_remote_uid_active() do return remote_uid_box_delivery_home()
	if v := os.get_env("HEIMDALL_DELIVERY_HOME", context.temp_allocator); strings.trim_space(v) != "" {
		return strings.trim_right(v, "/")
	}
	expanded := cfg_lib.expand_home("~/.heimdall")
	defer delete(expanded)
	return strings.clone(strings.trim_right(expanded, "/"), context.temp_allocator)
}

// delivery_id_ok accepts a hub id or task id as one safe path segment.
delivery_id_ok :: proc(id: string) -> bool {
	return taskv2_pin_task_id_ok(id)
}

// delivery_slug is a readable, unique folder name for a repo. Pure.
delivery_slug :: proc(name, repo_id: string) -> string {
	base := name
	if i := strings.last_index_byte(base, '/'); i >= 0 do base = base[i+1:]
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)base {
		switch c {
		case 'a'..='z', '0'..='9', '-', '_': strings.write_byte(&b, c)
		case 'A'..='Z': strings.write_byte(&b, c + 32)
		case: strings.write_byte(&b, '-')
		}
		if strings.builder_len(b) >= 40 do break
	}
	slug := strings.trim(strings.to_string(b), "-_")
	if slug == "" do slug = "repo"
	suffix := repo_id[max(0, len(repo_id) - 6):]
	return strings.concatenate({slug, "-", suffix}, context.temp_allocator)
}

delivery_worktree_path :: proc(home: string, spec: Delivery_Repo_Spec, task: string) -> string {
	return strings.concatenate({home, "/worktrees/", delivery_slug(spec.name, spec.repo_id), "/", task}, context.temp_allocator)
}

delivery_managed_clone_path :: proc(home, repo_id: string) -> string {
	return strings.concatenate({home, "/repos/", repo_id, ".git"}, context.temp_allocator)
}

// ---- repos.json links ------------------------------------------------------

Delivery_Links :: struct { links: map[string]string }

delivery_links_path :: proc(home: string) -> string {
	return strings.concatenate({home, "/repos.json"}, context.temp_allocator)
}

delivery_links_read :: proc(home: string) -> map[string]string {
	data, err := os.read_entire_file(delivery_links_path(home), context.temp_allocator)
	out := make(map[string]string, 8, context.temp_allocator)
	if err != nil do return out
	v: Delivery_Links
	if json.unmarshal(data, &v, allocator = context.temp_allocator) != nil do return out
	for k, p in v.links do if delivery_id_ok(k) && filepath.is_abs(p) do out[k] = p
	return out
}

delivery_links_write :: proc(home, repo_id, path: string) -> bool {
	if bridge_remote_mode_active() do return false // a cloud bridge uses its managed clones only
	if !delivery_id_ok(repo_id) || !filepath.is_abs(path) do return false
	links := delivery_links_read(home)
	links[repo_id] = path
	body, err := json.marshal(Delivery_Links{links}, {pretty = true}, context.temp_allocator)
	if err != nil do return false
	_ = bridge_make_directory_all(home)
	tmp := strings.concatenate({delivery_links_path(home), ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, body) != nil do return false
	return os.rename(tmp, delivery_links_path(home)) == nil
}

// ---- finding the clone -----------------------------------------------------

// delivery_clone_matches: the folder is a Git repo whose origin is this repo.
// A local-only repo (no remote) only matches through an explicit link.
delivery_clone_matches :: proc(g: WD_Git, path: string, spec: Delivery_Repo_Spec, linked: bool) -> bool {
	if path == "" || !os.is_dir(path) do return false
	if _, located := wd_git_common_directory(g, path); !located do return false
	if spec.remote_url == "" do return linked
	return delivery_origin_identity(g, path) == spec.remote_url
}

// delivery_origin_url is the clone's origin URL as configured ("" when there
// is none). It keeps local paths: a repo record
// may live on this machine's disk.
delivery_origin_url :: proc(g: WD_Git, clone: string) -> string {
	// Uid-separated remote mode (C3.4): box can rewrite its clone's config; the origin
	// is the bridge's mirror's.
	if bridge_remote_uid_active() {
		if mirror, ok := remote_git_mirror_for(clone); ok && os.is_dir(mirror) do return remote_git_mirror_url(mirror)
	}
	out, code := wd_git_call(g, clone, {"config", "--get", "remote.origin.url"})
	if code != 0 do return ""
	return strings.trim_space(out)
}

// delivery_origin_identity: the origin as the hub keys repos
// (vcs.normalize_repo_url). A relative local origin is resolved against the
// clone, as Git does.
delivery_origin_identity :: proc(g: WD_Git, clone: string) -> string {
	raw := delivery_origin_url(g, clone)
	if raw == "" do return ""
	if strings.has_prefix(raw, "./") || strings.has_prefix(raw, "../") {
		raw = strings.concatenate({clone, "/", raw}, context.temp_allocator)
	}
	return libvcs.normalize_repo_url(raw)
}

// delivery_hint_is_the_repo: a local-only repo (no remote) is the folder its
// clone_url names; the hub's hint naming that same folder is the repo itself.
delivery_hint_is_the_repo :: proc(hint: string, spec: Delivery_Repo_Spec) -> bool {
	if spec.remote_url != "" || spec.clone_url == "" do return false
	a, b := libvcs.normalize_repo_url(hint), libvcs.normalize_repo_url(spec.clone_url)
	return a != "" && a == b
}

// delivery_origin_absolute is the clone's origin URL as configured, with a
// relative path resolved against the clone ("" without an origin).
delivery_origin_absolute :: proc(g: WD_Git, clone: string) -> string {
	raw := delivery_origin_url(g, clone)
	if strings.has_prefix(raw, "./") || strings.has_prefix(raw, "../") {
		if abs, err := filepath.abs(strings.concatenate({clone, "/", raw}, context.temp_allocator), context.temp_allocator); err == nil do return abs
	}
	return raw
}

// delivery_resolve_clone picks the clone for spec: your linked clone, the
// chain directory the hub suggested, else Heimdall's managed bare clone
// (exists=false when it still has to be cloned).
delivery_resolve_clone :: proc(g: WD_Git, home: string, spec: Delivery_Repo_Spec, hint: string) -> (path: string, exists: bool) {
	if bridge_remote_mode_active() {
		// A cloud bridge has no clones of yours: only the managed clone (box's with
		// uid separation). Its network git names the repo by that path (C12.3).
		managed := delivery_managed_clone_path(home, spec.repo_id)
		return managed, os.is_dir(managed)
	}
	links := delivery_links_read(home)
	if linked, ok := links[spec.repo_id]; ok && delivery_clone_matches(g, linked, spec, true) do return linked, true
	if hint != "" && delivery_clone_matches(g, hint, spec, delivery_hint_is_the_repo(hint, spec)) do return hint, true
	managed := delivery_managed_clone_path(home, spec.repo_id)
	return managed, os.is_dir(managed)
}

delivery_spec_from_placement :: proc(place: string) -> (Delivery_Repo_Spec, bool) {
	repo, ok := jsonx.extract_raw_object(place, "repo", true, context.temp_allocator)
	if !ok do return {}, false
	s := Delivery_Repo_Spec{
		repo_id    = jsonx.extract_string(repo, "repo_id", "", true, context.temp_allocator),
		name       = jsonx.extract_string(repo, "name", "", true, context.temp_allocator),
		vcs        = jsonx.extract_string(repo, "vcs", "git", true, context.temp_allocator),
		remote_url = jsonx.extract_string(repo, "remote_url", "", true, context.temp_allocator),
		clone_url  = jsonx.extract_string(repo, "clone_url", "", true, context.temp_allocator),
		dest       = jsonx.extract_string(repo, "dest", "", true, context.temp_allocator),
		branch     = jsonx.extract_string(repo, "branch", "", true, context.temp_allocator),
	}
	return s, delivery_id_ok(s.repo_id) && s.branch != ""
}

// ---- rewriting lease responses ---------------------------------------------

// delivery_rewrite_lease_response fills a repo placement's paths in a lease
// response (lease next, peek, claim, switch): directory_path is the clone,
// workdir the task worktree, branch and destination_ref from the repo. Every
// reader downstream (TASK.md, ham-ctl, submit) then sees real paths.
delivery_rewrite_lease_response :: proc(g: WD_Git, home, body: string) -> (string, bool) {
	if !strings.contains(body, `"repo"`) do return body, false
	root, perr := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return body, false
	obj, is_obj := root.(json.Object)
	if !is_obj do return body, false
	// The pack sits at data.pack or pack. Maps are copied by header: write
	// every level back.
	data, in_data := delivery_json_obj(obj, "data")
	holder := data if in_data else obj
	pack, has_pack := delivery_json_obj(holder, "pack")
	if !has_pack || !delivery_fill_pack_object(g, home, &pack) do return body, false
	holder["pack"] = pack
	out_obj := obj
	if in_data do obj["data"] = holder
	else do out_obj = holder
	out, oerr := json.marshal(json.Value(out_obj), allocator = context.temp_allocator)
	if oerr != nil do return body, false
	return string(out), true
}

// delivery_fill_pack fills a bare lease pack (the one a launch or wake
// delivers) the same way, so the worktree step and TASK.md see real paths.
// Packs without a repo placement come back unchanged.
delivery_fill_pack :: proc(g: WD_Git, home, pack_json: string) -> string {
	if !strings.contains(pack_json, `"repo"`) do return pack_json
	root, perr := json.parse_string(pack_json, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return pack_json
	pack, is_obj := root.(json.Object)
	if !is_obj || !delivery_fill_pack_object(g, home, &pack) do return pack_json
	out, oerr := json.marshal(json.Value(pack), allocator = context.temp_allocator)
	if oerr != nil do return pack_json
	return string(out)
}

delivery_fill_pack_json :: proc(pack_json: string) -> string {
	return delivery_fill_pack(delivery_git(), delivery_home(), pack_json)
}

// delivery_fill_pack_object sets the repo placement's directory_path (the
// clone), workdir (the task worktree), branch and destination_ref. The
// placement sits at pack.placement or pack.lease.placement.
delivery_fill_pack_object :: proc(g: WD_Git, home: string, pack: ^json.Object) -> bool {
	task := ""
	if t, ok := pack["task_id"].(json.String); ok do task = string(t)
	place, in_pack := delivery_json_obj(pack^, "placement")
	lease, in_lease := json.Object{}, false
	if !in_pack {
		lease, in_lease = delivery_json_obj(pack^, "lease")
		if !in_lease do return false
		place, in_lease = delivery_json_obj(lease, "placement")
		if !in_lease do return false
		if task == "" {
			if t, ok := lease["task_id"].(json.String); ok do task = string(t)
		}
	}
	if _, has_repo := place["repo"]; !has_repo do return false
	place_raw, merr := json.marshal(place, allocator = context.temp_allocator)
	if merr != nil do return false
	spec, ok := delivery_spec_from_placement(string(place_raw))
	if !ok || !delivery_id_ok(task) {
		fmt.eprintfln("delivery: pack for task %q has an unusable repo placement", task)
		return false
	}
	hint := ""
	if h, hok := place["directory_path"].(json.String); hok do hint = string(h)
	clone, _ := delivery_resolve_clone(g, home, spec, hint)
	place["directory_path"] = json.String(clone)
	// A task already checked out (a chain-folder worktree from before the
	// task had a repo) keeps working where it is.
	workdir := delivery_worktree_path(home, spec, task)
	if os.is_dir(clone) {
		if at := delivery_checked_out_at(g, clone, spec.branch); at != "" && at != clone do workdir = at
	}
	place["workdir"] = json.String(workdir)
	place["branch"] = json.String(spec.branch)
	dest := spec.dest
	// No destination from the hub (the task has none and the repo's default
	// branch is not known there yet): name the clone's default, so TASK.md
	// and the conflict instructions give a real branch.
	if dest == "" && os.is_dir(clone) {
		dest = delivery_default_dest(g, clone)
		if repo, rok := place["repo"].(json.Object); rok && dest != "" {
			repo["dest"] = json.String(dest)
			place["repo"] = repo
		}
	}
	if dest != "" do place["destination_ref"] = json.String(dest)
	if in_pack {
		pack["placement"] = place
	} else {
		lease["placement"] = place
		pack["lease"] = lease
	}
	return true
}

delivery_json_obj :: proc(o: json.Object, key: string) -> (json.Object, bool) {
	v, has := o[key]
	if !has do return nil, false
	out, ok := v.(json.Object)
	return out, ok
}

delivery_parent :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/")
	i := strings.last_index_byte(trimmed, '/')
	if i <= 0 do return "/"
	return trimmed[:i]
}

// ---- creating the worktree -------------------------------------------------

delivery_branch_exists :: proc(g: WD_Git, clone, branch: string) -> bool {
	_, code := wd_git_call(g, clone, {"rev-parse", "--verify", "--quiet", strings.concatenate({"refs/heads/", branch}, context.temp_allocator)})
	return code == 0
}

delivery_rev :: proc(g: WD_Git, path, ref: string) -> string {
	out, code := wd_git_call(g, path, {"rev-parse", "--verify", "--quiet", strings.concatenate({ref, "^{commit}"}, context.temp_allocator)})
	sha := strings.trim_space(out)
	if code != 0 || !wd_sha(sha) do return ""
	return strings.clone(sha, context.temp_allocator)
}

// delivery_default_dest: the remote's default branch, else the clone's HEAD branch.
delivery_default_dest :: proc(g: WD_Git, clone: string) -> string {
	out, code := wd_git_call(g, clone, {"symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"})
	if code == 0 && strings.has_prefix(strings.trim_space(out), "origin/") do return strings.clone(strings.trim_prefix(strings.trim_space(out), "origin/"), context.temp_allocator)
	out, code = wd_git_call(g, clone, {"symbolic-ref", "--quiet", "--short", "HEAD"})
	if code == 0 && strings.trim_space(out) != "" do return strings.clone(strings.trim_space(out), context.temp_allocator)
	return ""
}

// delivery_has_origin: the clone has an origin remote configured.
delivery_has_origin :: proc(g: WD_Git, clone: string) -> bool {
	return delivery_origin_url(g, clone) != ""
}

// delivery_fetch_dest brings origin's destination branch up to date and
// returns its tip, or "" when there is no origin. A failed fetch falls back
// to the last fetched tip, so an offline machine can still start work.
delivery_fetch_dest :: proc(g: WD_Git, clone, dest: string) -> (tip: string, origin: bool, detail: string) {
	if !delivery_has_origin(g, clone) do return "", false, ""
	refspec := strings.concatenate({"+refs/heads/", dest, ":refs/remotes/origin/", dest}, context.temp_allocator)
	out, code := wd_git_call_errors(g, clone, {"fetch", "--quiet", "origin", refspec}, DELIVERY_NETWORK_TIMEOUT)
	tip = delivery_rev(g, clone, strings.concatenate({"refs/remotes/origin/", dest}, context.temp_allocator))
	if code != 0 && tip == "" do return "", true, strings.concatenate({"could not fetch ", dest, " from origin: ", strings.trim_space(out)}, context.temp_allocator)
	return tip, true, ""
}

// delivery_marker_path is where a worktree's marker (heimdall-task, -base, -dest)
// lives: its private Git directory, invisible to git status. In uid-separated remote
// mode it is the bridge's own marks dir keyed by the workdir the bridge names
// (remote_uid_marker_path): never a path that git, run as box in box's worktree,
// reports. ok is false when workdir is not a worktree (or not box's, remote).
delivery_marker_path :: proc(g: WD_Git, workdir, name: string) -> (path: string, ok: bool) {
	if bridge_remote_uid_active() do return remote_uid_marker_path(workdir, name)
	out, code := wd_git_call(g, workdir, {"rev-parse", "--absolute-git-dir"})
	if code != 0 do return "", false
	return strings.concatenate({strings.trim_space(out), "/", name}, context.temp_allocator), true
}

// delivery_mark_task writes the task id beside the worktree (delivery_marker_path):
// invisible to git status, readable by doctor later.
delivery_mark_task :: proc(g: WD_Git, workdir, task: string) {
	path, ok := delivery_marker_path(g, workdir, "heimdall-task")
	if !ok do return
	_ = delivery_marker_write(path, task)
}

// delivery_mark_base records the commit a new task branch starts from beside the
// worktree, so submit can count the task's own commits and files (taskv2 checkouts
// keep theirs in heimdall-work-bases instead).
// An existing record is kept: the base never moves for a branch.
delivery_mark_base :: proc(g: WD_Git, workdir, base: string) {
	if !wd_sha(base) do return
	path, ok := delivery_marker_path(g, workdir, "heimdall-base")
	if !ok do return
	if _, exists := delivery_marker_read(path); exists do return
	_ = delivery_marker_write(path, base)
}

// delivery_mark_dest records the destination branch the worktree delivers
// into (rewritten on every ensure: the destination may change before start).
delivery_mark_dest :: proc(g: WD_Git, workdir, dest: string) {
	if dest == "" || strings.contains_any(dest, "\n\x00") do return
	path, ok := delivery_marker_path(g, workdir, "heimdall-dest")
	if !ok do return
	_ = delivery_marker_write(path, dest)
}

// delivery_worktree_base is where a delivery worktree's own work starts: the
// merge-base of HEAD and the destination's tip, so commits already in the
// destination (merged in to resolve a conflict, or landed before) are not
// counted, and a worktree re-created on an existing branch still has a base.
// Falls back to the base recorded when the branch was made; "" when workdir
// is not a delivery worktree.
delivery_worktree_base :: proc(g: WD_Git, workdir: string) -> string {
	if dest_path, ok := delivery_marker_path(g, workdir, "heimdall-dest"); ok {
		if dest_raw, found := delivery_marker_read(dest_path); found {
			// Only a branch name the bridge would have written goes into a git argv.
			if dest := strings.trim_space(dest_raw); wd_fetch_branch(dest) {
				if tip := delivery_dest_tip(g, workdir, dest); tip != "" {
					mb, mcode := wd_git_call(g, workdir, {"merge-base", tip, "HEAD"})
					if mcode == 0 && wd_sha(strings.trim_space(mb)) do return strings.clone(strings.trim_space(mb), context.temp_allocator)
				}
			}
		}
	}
	base_path, ok := delivery_marker_path(g, workdir, "heimdall-base")
	if !ok do return ""
	data, found := delivery_marker_read(base_path)
	if !found do return ""
	base := strings.trim_space(data)
	return base if wd_sha(base) else ""
}

// delivery_ensure_worktree makes workdir a worktree of spec.branch, cloning
// and fetching as needed. Safe to repeat: an existing worktree is kept.
delivery_ensure_worktree :: proc(g: WD_Git, home: string, spec: Delivery_Repo_Spec, task, clone, workdir: string) -> (base: string, ok: bool, detail: string) {
	remote_git_note_work(spec.repo_id, spec.clone_url) // the hub gave this bridge work for the repo (C12.3)
	if bridge_taskv2_is_checkout_root(workdir) do return "", true, ""
	if !os.is_dir(clone) {
		if spec.clone_url == "" {
			return "", false, fmt.tprintf("repo %s has no remote and is not linked on this machine: run ham-ctl repo link %s <folder>", spec.name, spec.repo_id)
		}
		_ = delivery_make_dirs(delivery_parent(clone))
		out, code := wd_git_call_errors(g, delivery_parent(clone), {"clone", "--bare", "--quiet", "--", spec.clone_url, filepath.base(clone)}, DELIVERY_CLONE_TIMEOUT)
		if code != 0 {
			_ = os.remove_all(clone)
			return "", false, strings.concatenate({"could not clone ", spec.clone_url, ": ", strings.trim_space(out)}, context.temp_allocator)
		}
		_, _ = wd_git_call(g, clone, {"config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"})
		if !delivery_clone_matches(g, clone, spec, false) && spec.remote_url != "" {
			return "", false, "the cloned repo's origin does not match the repo record"
		}
	}
	dest := spec.dest if spec.dest != "" else delivery_default_dest(g, clone)
	if dest == "" do return "", false, "no destination branch: set one on the repo or the task"
	tip, has_origin, fetch_detail := delivery_fetch_dest(g, clone, dest)
	if fetch_detail != "" do return "", false, fetch_detail
	base = tip if has_origin else delivery_rev(g, clone, strings.concatenate({"refs/heads/", dest}, context.temp_allocator))
	if base == "" do return "", false, strings.concatenate({"destination branch ", dest, " not found"}, context.temp_allocator)
	_ = delivery_make_dirs(delivery_parent(workdir))
	_, _ = wd_git_call(g, clone, {"worktree", "prune"})
	args: []string
	new_branch := !delivery_branch_exists(g, clone, spec.branch)
	if new_branch {
		args = {"worktree", "add", "--quiet", "-b", spec.branch, workdir, base}
	} else {
		args = {"worktree", "add", "--quiet", workdir, spec.branch}
	}
	out, code := wd_git_call_errors(g, clone, args, DELIVERY_NETWORK_TIMEOUT)
	if code != 0 do return "", false, strings.concatenate({"could not create the worktree: ", strings.trim_space(out)}, context.temp_allocator)
	delivery_set_remote_identity(g, clone)
	delivery_mark_task(g, workdir, task)
	if new_branch do delivery_mark_base(g, workdir, base)
	delivery_mark_dest(g, workdir, dest)
	return base, true, ""
}

// ---- reporting to the hub --------------------------------------------------

delivery_report_worktree :: proc(report: domain.Delivery_Worktree_Report) -> bool {
	token, _ := bridge_credential_peek(context.temp_allocator)
	if token == "" do return false
	headers := [?]httpc.Header{httpc.bearer(token)}
	response, err := bridge_hub_http_send({
		method = .POST, url = bridge_hub_url(), path = {"api", "v1", "bridges", "delivery", "worktree"},
		headers = headers[:], body = httpc.json_body(report), timeout_ms = 10_000,
	})
	defer httpc.response_destroy(&response)
	return err == .None && response.status == 200
}

// delivery_ensure_from_placement runs on lease next for a repo placement the
// response rewrite already resolved. Reports progress; never blocks on it.
Delivery_Report_Proc :: #type proc(report: domain.Delivery_Worktree_Report) -> bool

delivery_ensure_from_placement :: proc(place, task: string, report: Delivery_Report_Proc = delivery_report_worktree) -> bool {
	return delivery_ensure_with(delivery_git(), place, task, report)
}

delivery_ensure_with :: proc(g: WD_Git, place, task: string, report: Delivery_Report_Proc) -> bool {
	spec, ok := delivery_spec_from_placement(place)
	if !ok || !delivery_id_ok(task) {
		fmt.eprintfln("delivery: task %q worktree failed: the repo placement has no repo id or branch", task)
		return false
	}
	workdir := jsonx.extract_string(place, "workdir", "", true, context.temp_allocator)
	clone := jsonx.extract_string(place, "directory_path", "", true, context.temp_allocator)
	if workdir == "" || clone == "" {
		// A pack that skipped delivery_fill_pack: fill the paths here.
		home := delivery_home()
		resolved, _ := delivery_resolve_clone(g, home, spec, clone)
		if clone == "" do clone = resolved
		if workdir == "" do workdir = delivery_worktree_path(home, spec, task)
	}
	if bridge_taskv2_is_checkout_root(workdir) do return true
	home := delivery_home()
	if !os.is_dir(clone) do _ = report({task_id = task, state = "preparing", path = workdir, branch = spec.branch, detail = "cloning repo"})
	base, made, detail := delivery_ensure_worktree(g, home, spec, task, clone, workdir)
	if !made {
		_ = report({task_id = task, state = "failed", path = workdir, branch = spec.branch, detail = detail})
		fmt.eprintfln("delivery: task %s worktree failed: %s", task, detail)
		return false
	}
	_ = report({task_id = task, state = "ready", path = workdir, branch = spec.branch, base_sha = base,
		clone_path = clone, clone_kind = delivery_clone_kind(home, spec.repo_id, clone), clone_origin_url = delivery_origin_absolute(g, clone), default_branch = delivery_default_dest(g, clone)})
	return true
}

// ---- merging ---------------------------------------------------------------

// delivery_checked_out_at returns the worktree path where branch is checked out, if any.
delivery_checked_out_at :: proc(g: WD_Git, clone, branch: string) -> string {
	out, code := wd_git_call(g, clone, {"worktree", "list", "--porcelain"})
	if code != 0 do return ""
	path := ""
	want := strings.concatenate({"branch refs/heads/", branch}, context.temp_allocator)
	for line in strings.split_lines_iterator(&out) {
		if strings.has_prefix(line, "worktree ") {
			path = line[len("worktree "):]
		} else if line == want {
			return strings.clone(path, context.temp_allocator)
		}
	}
	return ""
}

// delivery_set_remote_identity (E8-F2): on a cloud bridge, agents commit in worktrees
// of this clone and the box has no identity, so git refused every commit. Set the
// owner's GitHub login and noreply address in the clone's config, only when no
// user.email is configured (repo or global). Local bridges are unchanged.
delivery_set_remote_identity :: proc(g: WD_Git, clone: string) {
	if !bridge_remote_mode_active() do return
	name, email, ok := remote_git_identity()
	if !ok do return
	if out, code := wd_git_call(g, clone, {"config", "user.email"}); code == 0 && strings.trim_space(out) != "" do return
	for kv in ([][2]string{{"user.name", name}, {"user.email", email}}) {
		if out, code := wd_git_call(g, clone, {"config", kv[0], kv[1]}); code != 0 {
			fmt.eprintfln("delivery: could not set %s on %s (exit %d): %s", kv[0], clone, code, strings.trim_space(out))
		}
	}
}

delivery_identity_args :: proc(g: WD_Git, clone: string) -> []string {
	out, code := wd_git_call(g, clone, {"config", "user.email"})
	if code == 0 && strings.trim_space(out) != "" do return nil
	args := make([]string, 4, context.temp_allocator)
	args[0], args[1], args[2], args[3] = "-c", "user.name=Heimdall", "-c", "user.email=heimdall@localhost"
	return args
}

delivery_git_with :: proc(g: WD_Git, path: string, pre: []string, args: ..string) -> (string, int) {
	all := make([dynamic]string, context.temp_allocator)
	append(&all, ..pre)
	append(&all, ..args)
	return wd_git_call(g, path, all[:], DELIVERY_NETWORK_TIMEOUT)
}

// delivery_merge merges the task branch into the destination in a temporary
// worktree and pushes it. Your own checkout is only ever fast-forwarded, and
// only when it has no local changes. Conflicts leave everything as it was.
// delivery_merge lands a repo task. head is the commit the reviewer approved
// (the hub sends it): that exact commit is merged, whatever the task branch
// points to now, so the branch may be gone. A commit already in the
// destination (merged or cherry-picked by hand) is reported as landed without
// a merge commit. Without head (an older hub) the task branch is merged.
delivery_merge :: proc(g: WD_Git, home: string, spec: Delivery_Repo_Spec, task, clone, workdir: string, head := "") -> Bridge_Taskv2_Merge_Result {
	r := Bridge_Taskv2_Merge_Result{files = make([dynamic]string, context.temp_allocator)}
	remote_git_note_work(spec.repo_id, spec.clone_url) // the hub's merge for this repo: work, after Done (C12.3)
	ident := delivery_identity_args(g, clone)
	if bridge_taskv2_is_checkout_root(workdir) {
		if dirty, dok := bridge_taskv2_git_dirty(workdir); dok && dirty {
			_, _ = delivery_git_with(g, workdir, nil, "add", "-A")
			_, _ = delivery_git_with(g, workdir, ident, "commit", "--quiet", "-m", fmt.tprintf("heimdall: uncommitted work left in %s", task))
		}
	}
	tip := ""
	if wd_sha(head) {
		tip = delivery_rev(g, clone, head)
		if tip == "" {
			r.detail = fmt.tprintf("the approved commit %s is not on this machine (it was submitted elsewhere, or the clone was replaced): run ham-ctl delivery doctor --task-id %s", head[:7], task)
			return r
		}
	} else {
		if !delivery_branch_exists(g, clone, spec.branch) {
			r.ok, r.mode, r.detail = true, "none", "branch not found; nothing to merge"
			return r
		}
		tip = delivery_rev(g, clone, strings.concatenate({"refs/heads/", spec.branch}, context.temp_allocator))
	}
	_ = taskv2_pin_submission(g, clone, task, tip)
	dest := spec.dest if spec.dest != "" else delivery_default_dest(g, clone)
	if dest == "" { r.detail = "no destination branch"; return r }
	for attempt in 0..<2 {
		target, has_origin, fetch_detail := delivery_fetch_dest(g, clone, dest)
		if fetch_detail != "" { r.detail = fetch_detail; return r }
		if !has_origin do target = delivery_rev(g, clone, strings.concatenate({"refs/heads/", dest}, context.temp_allocator))
		if target == "" { r.detail = strings.concatenate({"destination branch ", dest, " not found"}, context.temp_allocator); return r }
		// No commits of its own (the branch never moved past where it started,
		// or nothing was submitted and the branch sits inside the destination):
		// nothing to merge, and nothing landed (R4-6).
		if delivery_branch_has_no_work(g, clone, workdir, tip, target, head) {
			r.ok, r.mode, r.detail = true, "none", "the task has no commits of its own: nothing to merge"
			break
		}
		// Already there (merged, fast-forwarded or cherry-picked by hand):
		// record how, and make no merge commit.
		if sha, via := delivery_landed(g, clone, "", tip, target); via != "" {
			r.ok, r.mode, r.head, r.landed_via = true, "already", sha, via
			break
		}
		temp := fmt.tprintf("%s/tmp/merge-%s-%d", home, task, time.to_unix_nanoseconds(time.now()))
		_ = delivery_make_dirs(delivery_parent(temp))
		if out, code := wd_git_call_errors(g, clone, {"worktree", "add", "--quiet", "--detach", temp, target}); code != 0 {
			r.detail = strings.concatenate({"could not create a merge worktree: ", strings.trim_space(out)}, context.temp_allocator)
			return r
		}
		merged := ""
		{
			defer { _, _ = wd_git_call(g, clone, {"worktree", "remove", "--force", temp}) }
			out, code := delivery_git_with(g, temp, ident, "merge", "--no-edit", "-m", fmt.tprintf("Merge %s (%s)", spec.branch, task), tip)
			if code != 0 {
				r.conflict = true
				if u, ucode := wd_git_call(g, temp, {"diff", "--name-only", "--diff-filter=U"}); ucode == 0 {
					for line in strings.split_lines_iterator(&u) do if f := strings.trim_space(line); f != "" do append(&r.files, strings.clone(f, context.temp_allocator))
				}
				_, _ = wd_git_call(g, temp, {"merge", "--abort"})
				r.detail = strings.clone(strings.trim_space(out), context.temp_allocator)
				return r
			}
			merged = delivery_rev(g, temp, "HEAD")
		}
		if merged == "" { r.detail = "merge produced no commit"; return r }
		if has_origin {
			out, code := wd_git_call_errors(g, clone, {"push", "--quiet", "origin", strings.concatenate({merged, ":refs/heads/", dest}, context.temp_allocator)}, DELIVERY_NETWORK_TIMEOUT)
			if code != 0 {
				if attempt == 0 do continue // origin moved: fetch and merge once more
				r.detail = strings.concatenate({"push to origin failed: ", strings.trim_space(out)}, context.temp_allocator)
				return r
			}
		}
		// Bring the local destination along without touching anyone's work.
		where_ := delivery_checked_out_at(g, clone, dest)
		if where_ == "" {
			_, _ = wd_git_call(g, clone, {"update-ref", strings.concatenate({"refs/heads/", dest}, context.temp_allocator), merged})
		} else if dirty, dok := bridge_taskv2_git_dirty(where_); dok && !dirty {
			_, _ = wd_git_call(g, where_, {"merge", "--ff-only", "--quiet", merged})
		} else if !has_origin {
			r.detail = strings.concatenate({dest, " is checked out with local changes in ", where_, "; commit or stash them, then retry"}, context.temp_allocator)
			return r
		}
		r.ok, r.head = true, merged
		switch {
		case merged == target: r.mode = "none"
		case merged == tip: r.mode = "fast-forward"
		case: r.mode = "merge"
		}
		break
	}
	if !r.ok do return r
	// Keep the task's head reachable after its branch goes, then tidy up: the
	// worktree (or the record of a deleted one) and the branch.
	if tip := delivery_rev(g, clone, strings.concatenate({"refs/heads/", spec.branch}, context.temp_allocator)); tip != "" {
		_ = taskv2_pin_submission(g, clone, task, tip)
	}
	if bridge_taskv2_is_checkout_root(workdir) do _, _ = wd_git_call(g, clone, {"worktree", "remove", "--force", workdir})
	_, _ = wd_git_call(g, clone, {"worktree", "prune"})
	_, _ = wd_git_call(g, clone, {"branch", "-D", spec.branch})
	return r
}

// delivery_branch_has_no_work: nothing was submitted and the task branch is
// already inside the destination, so it made no commits of its own. Work
// that was submitted is judged by the landed check instead (already merged
// or cherry-picked outside).
delivery_branch_has_no_work :: proc(g: WD_Git, clone, workdir, tip, target, submitted: string) -> bool {
	if tip == "" || wd_sha(submitted) do return false
	_, code := wd_git_call(g, clone, {"merge-base", "--is-ancestor", tip, target})
	return code == 0
}

// delivery_handle_merge serves a hub merge command for a repo task. Returns
// false when the command is not a repo merge (the chain-directory merge runs).
delivery_handle_merge :: proc(text: string) -> (Bridge_Taskv2_Merge_Result, bool) {
	if jsonx.extract_string(text, "repo_id", "", true, context.temp_allocator) == "" do return {}, false
	spec := Delivery_Repo_Spec{
		repo_id    = jsonx.extract_string(text, "repo_id", "", true, context.temp_allocator),
		remote_url = jsonx.extract_string(text, "remote_url", "", true, context.temp_allocator),
		clone_url  = jsonx.extract_string(text, "clone_url", "", true, context.temp_allocator),
		dest       = jsonx.extract_string(text, "dest", "", true, context.temp_allocator),
		branch     = jsonx.extract_string(text, "branch", "", true, context.temp_allocator),
	}
	task := jsonx.extract_string(text, "task_id", "", true, context.temp_allocator)
	if !delivery_id_ok(spec.repo_id) || !delivery_id_ok(task) || spec.branch == "" {
		return {detail = "invalid repo merge command"}, true
	}
	g := delivery_git()
	home := delivery_home()
	// The hub names the folder it last saw this repo in on this machine.
	clone, exists := delivery_resolve_clone(g, home, spec, jsonx.extract_string(text, "clone_hint", "", true, context.temp_allocator))
	if !exists do return {detail = "the repo's clone is not on this machine"}, true
	// The worktree folder name uses the repo name, which merges do not carry;
	// find it by branch instead.
	workdir := delivery_checked_out_at(g, clone, spec.branch)
	r := delivery_merge(g, home, spec, task, clone, workdir, jsonx.extract_string(text, "head", "", true, context.temp_allocator))
	r.worktree_gone = workdir == ""
	return r, true
}


// delivery_merge_command answers a repo merge with the same durable receipt
// as the chain-directory merge, kept under ~/.heimdall/merge-results.
delivery_merge_command :: proc(conn: ^ws.Connection, command_id, text: string) -> bool {
	if command_id == "" || !delivery_id_ok(command_id) {
		out := bridge_taskv2_merge_result_json(command_id, Bridge_Taskv2_Merge_Result{detail = "invalid merge command identity"})
		defer delete(out)
		_ = bridge_hub_send(conn, out)
		return true
	}
	receipt_dir := strings.concatenate({delivery_bridge_home(), "/merge-results"}, context.temp_allocator)
	receipt_path := strings.concatenate({receipt_dir, "/", command_id, ".json"}, context.temp_allocator)
	if stored, err := os.read_entire_file(receipt_path, context.temp_allocator); err == nil {
		_ = bridge_hub_send(conn, string(stored))
		return true
	}
	r, _ := delivery_handle_merge(text)
	out := bridge_taskv2_merge_result_json(command_id, r)
	defer delete(out)
	_ = bridge_make_directory_all(receipt_dir)
	if err := os.write_entire_file(receipt_path, transmute([]byte)out); err != nil {
		failure := bridge_taskv2_merge_result_json(command_id, Bridge_Taskv2_Merge_Result{detail = "merge outcome could not be persisted; settle before retry"})
		defer delete(failure)
		_ = bridge_hub_send(conn, failure)
		return true
	}
	bridge_runtime_cache_command(command_id, out)
	_ = bridge_hub_send(conn, out)
	return true
}

// delivery_scratch_path is the work folder for a task with no repo and no
// project folder: ~/.heimdall/scratch/<task>. Nothing there is tracked.
delivery_scratch_path :: proc(home, task_id: string) -> string {
	if home == "" || !delivery_id_ok(task_id) do return ""
	return strings.concatenate({home, "/scratch/", task_id}, context.temp_allocator)
}

// delivery_git is the production runner: Git's error text is kept for the
// commands whose failures people read (wd_git_call_errors).
delivery_git :: proc() -> WD_Git {
	return WD_Git{run = wd_git_process, run_errors = wd_git_process_errors}
}

// ---- a project's checkout (projects that live in their repos) ---------------

// bridge_project_repo_workdir turns a launch's project path into a folder.
// A plain folder comes back as it is (is_repo false). A repo path
// (domain.PROJECT_REPO_PATH_PREFIX) is the machine's own checkout of the repo
// when one is linked and is a working tree, else a worktree of the managed
// clone on its own branch heimdall/project-<project>, made once and reused.
PROJECT_REPO_CONVERSATION_NEEDS_TASK :: "Conversations in a private repository need a task on a cloud bridge for now: start the work as a task, or start this conversation on a local bridge"

bridge_project_repo_workdir :: proc(project_path, project_id: string) -> (path: string, is_repo: bool, ok: bool, detail: string) {
	return bridge_project_repo_workdir_with(delivery_git(), delivery_home(), project_path, project_id)
}

bridge_project_repo_workdir_with :: proc(g: WD_Git, home, project_path, project_id: string) -> (path: string, is_repo: bool, ok: bool, detail: string) {
	if !domain.project_path_is_repo(project_path) do return project_path, false, true, ""
	r: domain.Project_Repo_Path
	if json.unmarshal(transmute([]u8)project_path[len(domain.PROJECT_REPO_PATH_PREFIX):], &r, allocator = context.temp_allocator) != nil || !delivery_id_ok(r.repo_id) {
		return "", true, false, "the project's repository is not readable"
	}
	if !delivery_id_ok(project_id) do return "", true, false, "the project id is not valid"
	spec := Delivery_Repo_Spec{repo_id = r.repo_id, name = r.name, vcs = r.vcs if r.vcs != "" else "git", remote_url = r.remote_url,
		clone_url = r.clone_url, dest = r.dest, branch = strings.concatenate({"heimdall/project-", project_id}, context.temp_allocator)}
	// The user's own checkout (ham-ctl repo link, or a folder project that
	// became a repo) is used as it is.
	links := delivery_links_read(home)
	if linked, has := links[spec.repo_id]; has && delivery_clone_matches(g, linked, spec, true) && bridge_taskv2_is_checkout_root(linked) {
		return strings.clone(linked, context.temp_allocator), true, true, ""
	}
	// A local-only repo (no remote) is the folder its clone URL names.
	hint := spec.clone_url if spec.remote_url == "" else ""
	clone, _ := delivery_resolve_clone(g, home, spec, hint)
	if hint != "" && clone == hint && bridge_taskv2_is_checkout_root(clone) do return strings.clone(clone, context.temp_allocator), true, true, ""
	workdir := delivery_worktree_path(home, spec, strings.concatenate({"project-", project_id}, context.temp_allocator))
	if _, eok, edetail := delivery_ensure_worktree(g, home, spec, "", clone, workdir); !eok {
		// E8-F3: a cloud bridge gets a repo token only for a task's work, so a
		// conversation cannot clone or fetch the project's private repo.
		if bridge_remote_mode_active() && strings.contains(edetail, REMOTE_GIT_NO_WORK) do return "", true, false, PROJECT_REPO_CONVERSATION_NEEDS_TASK
		return "", true, false, strings.concatenate({"could not prepare a checkout of ", spec.name, ": ", edetail}, context.temp_allocator)
	}
	return workdir, true, true, ""
}
