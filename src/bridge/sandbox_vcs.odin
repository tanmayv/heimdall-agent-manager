#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"

// taskv2 VCS bookkeeping for sandboxed instances (docs/specs/sandboxed-agents.md
// §5.4.1; M1.4). The box works in its OWN clone at /work, whose objects are
// borrowed read-only from the host repo (/host-objects, alternates). No host git
// process ever opens the box clone; every git step on it runs INSIDE the box
// (sandbox_box_git -> `podman exec`), and work leaves only as a bundle that the
// host copies and checks strictly (sandbox_bundle.odin).
//
//   lease next/switch/claim: placement paths are resolved as usual, but NO host
//     worktree is created; the box clone is seeded at the host's task branch tip
//     (rework, review) or the destination base, and the Workdir the box sees is
//     /work.
//   lease heartbeat: WIP is committed to refs/checkpoints/<instance> in the box
//     (a private index; the agent's index and branch are untouched), exported and
//     ingested to refs/sandbox/<instance>/checkpoints/*.
//   lease submit/handoff: the box exports heimdall/<task> (+ checkpoints) as a
//     bundle; the host ingests it; head = the ingested ref, branch = fixed,
//     files = diffed in the HOST repo, dirty = box-reported. Submit then advances
//     the host task branch fast-forward only, or is refused.

SANDBOX_BOX_OBJECTS :: "/host-objects"
SANDBOX_BOX_OUT     :: "/out"

// One record per sandboxed instance: what its box clone was seeded for.
// start: the commit the box clone was seeded at (the bundle prerequisite; the
// box's work must descend from it). base: the destination base (vcs_base, files).
Sandbox_Vcs_State :: struct {
	task_id, repo, start, base: string, // heap
	// The placement's host workdir as the hub named it: reported back in vcs so
	// the hub matches the placement. Never created for a box.
	placement_workdir: string, // heap
	seq: int,
}

@(private = "file")
sandbox_vcs_mutex: sync.Mutex
@(private = "file")
sandbox_vcs_states: map[string]Sandbox_Vcs_State

// Seam: runs git inside the instance's box, in /work (tests: a fake that maps
// /work, /out and /host-objects to local directories).
sandbox_box_git: proc(instance_id: string, args: []string) -> (out: string, ok: bool) = sandbox_box_git_podman

@(private = "file")
sandbox_box_git_podman :: proc(instance_id: string, args: []string) -> (string, bool) {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "podman", "exec", "--", bridge_sandbox_container_name(instance_id, context.temp_allocator), "git", "-C", SANDBOX_BOX_WORK)
	for a in args do append(&argv, a)
	out, ok := vcs_run(argv[:])
	s := strings.clone(out, context.temp_allocator)
	delete(out)
	return s, ok
}

sandbox_vcs_state_get :: proc(instance_id: string) -> (Sandbox_Vcs_State, bool) {
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	st, ok := sandbox_vcs_states[instance_id]
	if !ok do return {}, false
	ta := context.temp_allocator
	return Sandbox_Vcs_State{task_id = strings.clone(st.task_id, ta), repo = strings.clone(st.repo, ta), start = strings.clone(st.start, ta), base = strings.clone(st.base, ta), placement_workdir = strings.clone(st.placement_workdir, ta), seq = st.seq}, true
}

@(private = "file")
sandbox_vcs_state_set :: proc(instance_id, task_id, repo, start, base, placement_workdir: string) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	if sandbox_vcs_states == nil do sandbox_vcs_states = make(map[string]Sandbox_Vcs_State, heap)
	seq := 0
	if old, ok := sandbox_vcs_states[instance_id]; ok {
		seq = old.seq
		delete_key(&sandbox_vcs_states, instance_id)
		delete(old.task_id, heap); delete(old.repo, heap); delete(old.start, heap); delete(old.base, heap); delete(old.placement_workdir, heap)
	}
	sandbox_vcs_states[strings.clone(instance_id, heap)] = Sandbox_Vcs_State{task_id = strings.clone(task_id, heap), repo = strings.clone(repo, heap), start = strings.clone(start, heap), base = strings.clone(base, heap), placement_workdir = strings.clone(placement_workdir, heap), seq = seq}
}

@(private = "file")
sandbox_vcs_next_seq :: proc(instance_id: string) -> int {
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	st, ok := &sandbox_vcs_states[instance_id]
	if !ok do return 0
	st.seq += 1
	return st.seq
}

// bridge_sandbox_vcs_forget drops an instance's record (stop).
bridge_sandbox_vcs_forget :: proc(instance_id: string) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	for k, v in sandbox_vcs_states {
		if k != instance_id do continue
		delete_key(&sandbox_vcs_states, k)
		delete(k, heap); delete(v.task_id, heap); delete(v.repo, heap); delete(v.start, heap); delete(v.base, heap); delete(v.placement_workdir, heap)
		return
	}
}

// bridge_sandbox_host_objects_dir: <git common dir>/objects of the host repo
// at path (absolute), or "" when path is not a git repo.
bridge_sandbox_host_objects_dir :: proc(path: string) -> string {
	if strings.trim_space(path) == "" do return ""
	out, ok := sandbox_jailed_git(path, {"rev-parse", "--path-format=absolute", "--git-common-dir"})
	if !ok do return ""
	common := strings.trim_space(out)
	if common == "" do return ""
	objects, _ := filepath.join({common, "objects"}, context.temp_allocator)
	return objects if os.is_dir(objects) else ""
}

// Test seam: a root for sandbox-out/ and sandbox-staging/ instead of the
// bridge state dir (other tests change bridge_config concurrently).
sandbox_vcs_root_override: string

@(private = "file")
sandbox_vcs_root :: proc(name: string) -> string {
	if sandbox_vcs_root_override != "" {
		p, _ := filepath.join({sandbox_vcs_root_override, name}, context.temp_allocator)
		return p
	}
	return bridge_sandbox_state_dir(name)
}

// bridge_sandbox_out_dir: the instance's host-side /out directory (box-writable).
bridge_sandbox_out_dir :: proc(instance_id: string) -> string {
	root := sandbox_vcs_root("sandbox-out")
	if root == "" do return ""
	p, _ := filepath.join({root, instance_id}, context.temp_allocator)
	return p
}

// bridge_sandbox_staging_dir: host-owned, never mounted into any box.
bridge_sandbox_staging_dir :: proc(instance_id: string) -> string {
	root := sandbox_vcs_root("sandbox-staging")
	if root == "" do return ""
	p, _ := filepath.join({root, instance_id}, context.temp_allocator)
	return p
}

// ---- seeding ----------------------------------------------------------------------

// bridge_sandbox_seed_box prepares /work for task at sha (idempotent: an
// existing box branch is never reset, so a repeated lease next keeps the box's
// work); refs/heimdall/base always moves to base (merge-conflict rework).
bridge_sandbox_seed_box :: proc(instance_id, task_id, sha, base: string) -> (ok: bool, reason: string) {
	branch := strings.concatenate({"refs/heads/heimdall/", task_id}, context.temp_allocator)
	if _, has := sandbox_box_git(instance_id, {"rev-parse", "--git-dir"}); !has {
		if out, iok := sandbox_box_git(instance_id, {"init", "-q", "."}); !iok do return false, fmt.tprintf("box git init failed: %s", strings.trim_space(out))
	}
	// Objects come from the host repo, read-only: cloning is instant.
	if _, wok := sandbox_box_write_alternates(instance_id); !wok do return false, "cannot point the box clone at the host objects"
	_, _ = sandbox_box_git(instance_id, {"config", "user.name", "Heimdall agent"})
	_, _ = sandbox_box_git(instance_id, {"config", "user.email", "agent@heimdall.local"})
	if _, has_branch := sandbox_box_git(instance_id, {"rev-parse", "-q", "--verify", branch}); !has_branch {
		if out, uok := sandbox_box_git(instance_id, {"update-ref", branch, sha}); !uok do return false, fmt.tprintf("cannot seed the task branch in the box: %s", strings.trim_space(out))
		if out, cok := sandbox_box_git(instance_id, {"checkout", "-q", "-f", strings.concatenate({"heimdall/", task_id}, context.temp_allocator)}); !cok do return false, fmt.tprintf("cannot check out the task branch in the box: %s", strings.trim_space(out))
	}
	if base != "" do _, _ = sandbox_box_git(instance_id, {"update-ref", "refs/heimdall/base", base})
	return true, ""
}

// The alternates file names the read-only host objects mount (fixed text).
@(private = "file")
sandbox_box_write_alternates :: proc(instance_id: string) -> (string, bool) {
	// git has no command that writes it: a fixed shell line in the box does.
	return sandbox_box_sh(instance_id, "printf '%s\\n' /host-objects > /work/.git/objects/info/alternates")
}

// Seam: runs a FIXED shell line inside the box (never interpolated input).
sandbox_box_sh: proc(instance_id, line: string) -> (string, bool) = proc(instance_id, line: string) -> (string, bool) {
	out, ok := vcs_run({"podman", "exec", "--", bridge_sandbox_container_name(instance_id, context.temp_allocator), "sh", "-c", line})
	s := strings.clone(out, context.temp_allocator)
	delete(out)
	return s, ok
}

// bridge_sandbox_lease_pack_for_box handles a lease pack for a sandboxed caller:
// it seeds the box clone (no host worktree is created) and returns the response
// body with the pack's Workdir rewritten to /work. Packs without a directory or
// repo placement pass unchanged. reason != "" refuses the lease reply.
bridge_sandbox_lease_pack_for_box :: proc(instance_id, body: string) -> (out: string, reason: string) {
	root, perr := json.parse_string(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return body, ""
	obj, is_obj := root.(json.Object)
	if !is_obj do return body, ""
	data, in_data := obj["data"].(json.Object)
	holder := data if in_data else obj
	pack, has_pack := holder["pack"].(json.Object)
	if !has_pack do return body, ""
	place, has_place := pack["placement"].(json.Object)
	if !has_place do return body, ""
	task_id, _ := pack["task_id"].(json.String)
	repo, _ := place["directory_path"].(json.String)
	if string(task_id) == "" || string(repo) == "" do return body, ""
	// The box can only borrow the objects mounted at launch.
	if mounted := bridge_sandbox_launch_objects(instance_id); mounted == "" || mounted != bridge_sandbox_host_objects_dir(string(repo)) {
		return "", "this task's repository is not the one mounted into the sandbox (relaunch the instance for this project)"
	}
	destination, _ := place["destination_ref"].(json.String)
	host_branch := strings.concatenate({"refs/heads/heimdall/", string(task_id)}, context.temp_allocator)
	base := taskv2_select_work_base(WD_Git{run = wd_git_process}, string(repo), string(destination)).sha
	tip := base
	if out, ok := sandbox_jailed_git(string(repo), {"rev-parse", "-q", "--verify", host_branch}); ok && strings.trim_space(out) != "" {
		// Rework or review: the box starts from the host's task branch; base
		// stays the destination's (a merge-conflict rework merges it in the box).
		tip = strings.trim_space(out)
	}
	if tip == "" do return "", "no base commit for the task in the host repo"
	if ok, why := bridge_sandbox_seed_box(instance_id, string(task_id), tip, base); !ok do return "", why
	host_workdir, _ := place["workdir"].(json.String)
	sandbox_vcs_state_set(instance_id, string(task_id), string(repo), tip, base if base != "" else tip, string(host_workdir))
	place["workdir"] = json.String(SANDBOX_BOX_WORK)
	place["directory_path"] = json.String(SANDBOX_BOX_WORK)
	pack["placement"] = place
	holder["pack"] = pack
	if in_data do obj["data"] = holder
	marshalled, merr := json.marshal(json.Value(in_data ? obj : holder), allocator = context.temp_allocator)
	if merr != nil do return "", "cannot rewrite the lease pack for the box"
	return string(marshalled), ""
}

// ---- export, checkpoint, submit ----------------------------------------------------

// bridge_sandbox_box_checkpoint commits the box's uncommitted work to
// refs/checkpoints/<instance> with a PRIVATE index (the agent's index, HEAD
// and branch are untouched). false when there is nothing to checkpoint.
bridge_sandbox_box_checkpoint :: proc(instance_id: string) -> bool {
	line := "set -e; cd /work; export GIT_INDEX_FILE=/tmp/heimdall-checkpoint.idx; rm -f \"$GIT_INDEX_FILE\"; " +
		"git read-tree HEAD; git add -A; t=$(git write-tree); " +
		"if [ \"$t\" = \"$(git rev-parse 'HEAD^{tree}')\" ]; then exit 3; fi; " +
		"c=$(git commit-tree -p HEAD -m 'heimdall checkpoint' \"$t\"); git update-ref \"refs/checkpoints/$HEIMDALL_AGENT_INSTANCE_ID\" \"$c\""
	_, ok := sandbox_box_sh(instance_id, line)
	return ok
}

// bridge_sandbox_export_and_ingest makes the box bundle (task branch and/or
// checkpoints beyond base), copies it host-side and ingests it strictly.
// Returns the ingested task head ("" when the box branch has nothing new).
bridge_sandbox_export_and_ingest :: proc(instance_id: string, st: Sandbox_Vcs_State, include_task: bool, chain_id := "", project_id := "") -> (head: string, reason: string) {
	refs := make([dynamic]string, context.temp_allocator)
	task_ref := strings.concatenate({"refs/heads/heimdall/", st.task_id}, context.temp_allocator)
	box_head := ""
	if include_task {
		if out, ok := sandbox_box_git(instance_id, {"rev-parse", "-q", "--verify", task_ref}); ok do box_head = strings.trim_space(out)
		if box_head == "" do return "", "the box has no task branch"
		if box_head != st.start do append(&refs, task_ref)
	}
	if cps, ok := sandbox_box_git(instance_id, {"for-each-ref", "--format=%(refname)", "refs/checkpoints/"}); ok {
		for l in strings.split_lines(cps, context.temp_allocator) do if strings.trim_space(l) != "" do append(&refs, strings.trim_space(l))
	}
	if len(refs) == 0 do return box_head, "" // nothing beyond base
	name := fmt.tprintf("%d.bundle", sandbox_vcs_next_seq(instance_id))
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "bundle", "create", "-q", strings.concatenate({SANDBOX_BOX_OUT, "/", name}, context.temp_allocator))
	for r in refs do append(&args, r)
	append(&args, strings.concatenate({"^", st.start}, context.temp_allocator))
	if out, ok := sandbox_box_git(instance_id, args[:]); !ok {
		// Every listed ref already in base (an unchanged checkpoint): nothing to move.
		if strings.contains(out, "empty bundle") do return box_head, ""
		return "", fmt.tprintf("the box could not create its bundle: %s", strings.trim_space(out))
	}
	out_dir := bridge_sandbox_out_dir(instance_id)
	staged, treason := bridge_sandbox_bundle_take(out_dir, name, bridge_sandbox_staging_dir(instance_id))
	if treason != "" {
		bridge_sandbox_event_emit("checkpoint", instance_id, chain_id, project_id, "refused", fmt.tprintf("bundle %s refused: %s", name, treason))
		return "", treason
	}
	defer os.remove(staged)
	ingested, ireason := bridge_sandbox_bundle_ingest(st.repo, staged, instance_id, st.task_id, chain_id, project_id)
	if ireason != "" {
		bridge_sandbox_event_emit("checkpoint", instance_id, chain_id, project_id, "refused", fmt.tprintf("bundle %s refused: %s", name, ireason))
		return "", ireason
	}
	for r in ingested do if r.name == task_ref do head = r.sha
	if include_task && head == "" do head = box_head
	return head, ""
}

// bridge_sandbox_files_json renders base..head as the vcs files array, computed
// in the HOST repo.
bridge_sandbox_files_json :: proc(repo, base, head: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '[')
	n := 0
	if base != "" && head != "" && base != head {
		stat, _ := sandbox_jailed_git(repo, {"diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", base, head})
		status, _ := sandbox_jailed_git(repo, {"diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-status", base, head})
		kinds := make(map[string]string, allocator = context.temp_allocator)
		for l in strings.split_lines(status, context.temp_allocator) {
			tab := strings.index_byte(l, '\t')
			if tab <= 0 do continue
			kinds[l[tab + 1:]] = l[:1]
		}
		for l in strings.split_lines(stat, context.temp_allocator) {
			parts := strings.split(l, "\t", context.temp_allocator)
			if len(parts) != 3 do continue
			add, _ := strconv.parse_int(parts[0])
			del, _ := strconv.parse_int(parts[1])
			k := kinds[parts[2]] or_else "M"
			if n > 0 do strings.write_byte(&b, ',')
			bridge_taskv2_write_file_change(&b, parts[2], k, add, del)
			n += 1
		}
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// bridge_sandbox_enrich_lease_params replaces the host enrichment for a
// sandboxed caller. Submit/handoff carry vcs from the ingested bundle; submit
// advances the host task branch fast-forward only (refused otherwise);
// heartbeat checkpoints. Other verbs relay unchanged.
bridge_sandbox_enrich_lease_params :: proc(method, params, instance_id: string) -> (out: string, refused: string) {
	switch method {
	case "agent.lease.heartbeat":
		st, ok := sandbox_vcs_state_get(instance_id)
		if ok && bridge_sandbox_box_checkpoint(instance_id) {
			chain, project := bridge_sandbox_launch_scope(instance_id)
			_, _ = bridge_sandbox_export_and_ingest(instance_id, st, false, chain, project)
		}
		return strings.clone(params), ""
	case "agent.lease.submit", "agent.lease.handoff":
		st, ok := sandbox_vcs_state_get(instance_id)
		if !ok do return strings.clone(params), "" // no seeded clone (no repo placement)
		chain, project := bridge_sandbox_launch_scope(instance_id)
		_ = bridge_sandbox_box_checkpoint(instance_id)
		head, reason := bridge_sandbox_export_and_ingest(instance_id, st, true, chain, project)
		if reason != "" do return "", fmt.tprintf("the box's work could not be brought out: %s", reason)
		if method == "agent.lease.submit" && head != st.start {
			// Fast-forward only, from where the box started (the host branch tip).
			if aok, why := bridge_sandbox_advance_task_branch(st.repo, st.task_id, st.start, head); !aok do return "", why
		}
		dirty_out, _ := sandbox_box_git(instance_id, {"status", "--porcelain"})
		dirty := strings.trim_space(dirty_out) != ""
		files := bridge_sandbox_files_json(st.repo, st.base, head)
		// branch is fixed by the bridge, never read from the box.
		obj := bridge_taskv2_vcs_object_json(head, dirty, files, st.placement_workdir if st.placement_workdir != "" else st.repo, strings.concatenate({"heimdall/", st.task_id}, context.temp_allocator))
		defer delete(obj)
		with_base := bridge_taskv2_params_inject(params, "vcs_base", strings.concatenate({"\"", st.base, "\""}, context.temp_allocator))
		defer delete(with_base)
		return bridge_taskv2_params_inject(with_base, "vcs", obj), ""
	}
	return strings.clone(params), ""
}
