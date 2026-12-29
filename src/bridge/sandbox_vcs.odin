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
//   launch / wake with a pack: NO host worktree; TASK.md names /work
//     (bridge_sandbox_box_pack).
//   lease next/switch/claim: the box clone is seeded at the host's task branch
//     tip (rework, review) or the destination base; the reply names /work. Only
//     directory placements: a repo placement is refused for a box in M1.
//   lease heartbeat (work leases, at most every SANDBOX_CHECKPOINT_MIN_INTERVAL):
//     WIP is committed to refs/checkpoints/<instance> with a private index and
//     ingested to refs/sandbox/<instance>/checkpoints/*.
//   lease submit/handoff (work leases): the box exports heimdall/<task> (+
//     checkpoints) as a bundle; the host ingests it; head/branch/files come from
//     the host, dirty is box-reported. A submit is checked for fast-forward
//     BEFORE it is relayed, and the host task branch moves only AFTER the hub
//     accepted it (bridge_sandbox_after_submit).
//   review leases: the box is seeded at the submitted head; it never exports,
//     and nothing it writes leaves it.

SANDBOX_BOX_OBJECTS :: "/host-objects"
SANDBOX_BOX_OUT     :: "/out"
// Heartbeat checkpoints per box are at most this frequent, and a checkpoint-only
// bundle is capped well below the submit cap (box-driven host work is bounded).
SANDBOX_CHECKPOINT_MIN_INTERVAL_MS :: i64(5 * 60_000)
SANDBOX_CHECKPOINT_MAX_BYTES       :: i64(64 * 1024 * 1024)

// One record per sandboxed instance: what its box clone was seeded for.
// start: the commit the box clone was seeded at (the bundle prerequisite; the
// box's work must descend from it). base: the destination base (vcs_base, files).
Sandbox_Vcs_State :: struct {
	task_id, repo, start, base: string, // heap
	// The placement's host workdir as the hub named it: reported back in vcs so
	// the hub matches the placement. Never created for a box.
	placement_workdir: string, // heap
	review:            bool,   // a review lease: never exports
	seq:               int,
	last_checkpoint_ms: i64,
}

@(private = "file")
sandbox_vcs_mutex: sync.Mutex
@(private = "file")
sandbox_vcs_states: map[string]Sandbox_Vcs_State

// Seam: runs git inside the instance's box, in /work (tests: a fake that maps
// /work, /out and /host-objects to local directories).
sandbox_box_git: proc(instance_id: string, args: []string) -> (out: string, ok: bool) = sandbox_box_git_podman

// Seam: the delivery home a repo placement resolves its clone links under
// (tests: a fixture directory, never the real ~/.heimdall).
sandbox_delivery_home: proc() -> string = delivery_home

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

// Seam: runs a FIXED shell line inside the box (never interpolated input).
sandbox_box_sh: proc(instance_id, line: string) -> (string, bool) = proc(instance_id, line: string) -> (string, bool) {
	out, ok := vcs_run({"podman", "exec", "--", bridge_sandbox_container_name(instance_id, context.temp_allocator), "sh", "-c", line})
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
	out := st
	out.task_id, out.repo, out.start, out.base = strings.clone(st.task_id, ta), strings.clone(st.repo, ta), strings.clone(st.start, ta), strings.clone(st.base, ta)
	out.placement_workdir = strings.clone(st.placement_workdir, ta)
	return out, true
}

@(private = "file")
sandbox_vcs_state_free :: proc(v: Sandbox_Vcs_State) {
	heap := runtime.heap_allocator()
	delete(v.task_id, heap); delete(v.repo, heap); delete(v.start, heap); delete(v.base, heap); delete(v.placement_workdir, heap)
}

@(private = "file")
sandbox_vcs_state_set :: proc(instance_id: string, st: Sandbox_Vcs_State) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	if sandbox_vcs_states == nil do sandbox_vcs_states = make(map[string]Sandbox_Vcs_State, heap)
	n := st
	n.task_id, n.repo, n.start, n.base = strings.clone(st.task_id, heap), strings.clone(st.repo, heap), strings.clone(st.start, heap), strings.clone(st.base, heap)
	n.placement_workdir = strings.clone(st.placement_workdir, heap)
	for k, v in sandbox_vcs_states {
		if k != instance_id do continue
		n.seq = v.seq
		delete_key(&sandbox_vcs_states, k)
		sandbox_vcs_state_free(v)
		delete(k, heap)
		break
	}
	sandbox_vcs_states[strings.clone(instance_id, heap)] = n
	// Survives a bridge restart: the start-up reap checkpoints from it (R3).
	sandbox_vcs_persist(instance_id, n)
}

// sandbox_vcs_instances: the instances with a seed record (temp copies).
sandbox_vcs_instances :: proc() -> []string {
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	out := make([dynamic]string, context.temp_allocator)
	for k, _ in sandbox_vcs_states do append(&out, strings.clone(k, context.temp_allocator))
	return out[:]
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

// sandbox_vcs_checkpoint_due claims a heartbeat checkpoint slot (rate bound).
// previous: the slot's earlier value, to give it back when nothing changed.
@(private = "file")
sandbox_vcs_checkpoint_due :: proc(instance_id: string, now_ms: i64) -> (due: bool, previous: i64) {
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	st, ok := &sandbox_vcs_states[instance_id]
	if !ok || st.review do return false, 0
	if st.last_checkpoint_ms != 0 && now_ms - st.last_checkpoint_ms < SANDBOX_CHECKPOINT_MIN_INTERVAL_MS do return false, 0
	previous = st.last_checkpoint_ms
	st.last_checkpoint_ms = now_ms
	return true, previous
}

// sandbox_vcs_checkpoint_release gives a heartbeat slot back: the box had
// nothing new, so the next heartbeat may checkpoint at once (R3: an agent's
// first heartbeat right after its lease must not block the next 5 minutes).
@(private = "file")
sandbox_vcs_checkpoint_release :: proc(instance_id: string, previous: i64) {
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	if st, ok := &sandbox_vcs_states[instance_id]; ok do st.last_checkpoint_ms = previous
}

// bridge_sandbox_vcs_forget drops an instance's record (stop).
bridge_sandbox_vcs_forget :: proc(instance_id: string) {
	heap := runtime.heap_allocator()
	sandbox_vcs_unpersist(instance_id)
	sandbox_checkpoint_clock_forget(instance_id)
	sync.mutex_lock(&sandbox_vcs_mutex)
	defer sync.mutex_unlock(&sandbox_vcs_mutex)
	for k, v in sandbox_vcs_states {
		if k != instance_id do continue
		delete_key(&sandbox_vcs_states, k)
		sandbox_vcs_state_free(v)
		delete(k, heap)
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

// ---- packs as the box sees them ------------------------------------------------------

// bridge_sandbox_box_pack rewrites a bare lease pack for a box: the placement's
// Workdir and directory are /work, and the repo object (dest, clone URL) is
// dropped, so no host path reaches the box. Used by launch and wake (no host
// worktree is created for a sandbox launch) and by lease next.
bridge_sandbox_box_pack :: proc(pack_json: string) -> (string, bool) {
	root, perr := json.parse_string(pack_json, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return pack_json, false
	pack, ok := root.(json.Object)
	if !ok do return pack_json, false
	sandbox_box_pack_object(&pack)
	out, merr := json.marshal(json.Value(pack), allocator = context.temp_allocator)
	if merr != nil do return pack_json, false
	return string(out), true
}

@(private = "file")
sandbox_box_pack_object :: proc(pack: ^json.Object) {
	if place, has := pack["placement"].(json.Object); has {
		sandbox_box_placement_object(&place)
		pack["placement"] = place
	}
	// The hub repeats the placement in the lease object (pack.lease.placement):
	// it carries the same host paths, so it is rewritten too.
	if lease, has_lease := pack["lease"].(json.Object); has_lease {
		if place, has := lease["placement"].(json.Object); has {
			sandbox_box_placement_object(&place)
			lease["placement"] = place
			pack["lease"] = lease
		}
	}
}

@(private = "file")
sandbox_box_placement_object :: proc(place: ^json.Object) {
	place["workdir"] = json.String(SANDBOX_BOX_WORK)
	place["directory_path"] = json.String(SANDBOX_BOX_WORK)
	delete_key(place, "repo")
}

// ---- seeding ----------------------------------------------------------------------

// bridge_sandbox_seed_box prepares /work for task at sha. Re-seeding the same
// task never resets an existing box branch (a repeated lease next keeps the
// box's work); a different task first checkpoints and cleans /work. The host's
// current tip is always visible as refs/heimdall/task-tip and the destination
// base as refs/heimdall/base (rework merges or rebases onto them in the box).
bridge_sandbox_seed_box :: proc(instance_id, task_id, sha, base: string, previous: Sandbox_Vcs_State, had_previous: bool, review := false) -> (ok: bool, reason: string) {
	branch := strings.concatenate({"refs/heads/heimdall/", task_id}, context.temp_allocator)
	if _, has := sandbox_box_git(instance_id, {"rev-parse", "--git-dir"}); !has {
		if out, iok := sandbox_box_git(instance_id, {"init", "-q", "."}); !iok do return false, fmt.tprintf("box git init failed: %s", strings.trim_space(out))
	} else if had_previous && previous.task_id != task_id {
		// Another task's leftovers: keep its WIP as a checkpoint, then clean.
		if !previous.review && bridge_sandbox_box_checkpoint(instance_id) {
			chain, project := bridge_sandbox_launch_scope(instance_id)
			_, _ = bridge_sandbox_export_and_ingest(instance_id, previous, false, chain, project)
		}
		_, _ = sandbox_box_git(instance_id, {"checkout", "-q", "-f", "--detach"})
		_, _ = sandbox_box_git(instance_id, {"clean", "-q", "-f", "-d", "-x"})
	}
	if _, wok := sandbox_box_sh(instance_id, "printf '%s\\n' /host-objects > /work/.git/objects/info/alternates"); !wok do return false, "cannot point the box clone at the host objects"
	_, _ = sandbox_box_git(instance_id, {"config", "user.name", "Heimdall agent"})
	_, _ = sandbox_box_git(instance_id, {"config", "user.email", "agent@heimdall.local"})
	short := strings.concatenate({"heimdall/", task_id}, context.temp_allocator)
	_, has_branch := sandbox_box_git(instance_id, {"rev-parse", "-q", "--verify", branch})
	if review || !has_branch {
		// A review box always shows exactly the submitted head (its writes are
		// discardable); a work box gets its branch only when it has none, so a
		// repeated lease next never loses the box's commits.
		if out, uok := sandbox_box_git(instance_id, {"update-ref", branch, sha}); !uok do return false, fmt.tprintf("cannot seed the task branch in the box: %s", strings.trim_space(out))
		if out, cok := sandbox_box_git(instance_id, {"checkout", "-q", "-f", short}); !cok do return false, fmt.tprintf("cannot check out the task branch in the box: %s", strings.trim_space(out))
		if review do _, _ = sandbox_box_git(instance_id, {"clean", "-q", "-f", "-d", "-x"})
	} else {
		// The branch exists: make sure HEAD is on it (a switch away and back
		// left HEAD detached on the other task's tree).
		cur, _ := sandbox_box_git(instance_id, {"symbolic-ref", "-q", "HEAD"})
		if strings.trim_space(cur) != branch {
			if out, cok := sandbox_box_git(instance_id, {"checkout", "-q", "-f", short}); !cok do return false, fmt.tprintf("cannot check out the task branch in the box: %s", strings.trim_space(out))
		}
	}
	_, _ = sandbox_box_git(instance_id, {"update-ref", "refs/heimdall/task-tip", sha})
	if base != "" do _, _ = sandbox_box_git(instance_id, {"update-ref", "refs/heimdall/base", base})
	return true, ""
}

// bridge_sandbox_lease_pack_for_box handles a lease reply for a sandboxed
// caller: it seeds the box clone (no host worktree, no delivery rewrite) and
// returns the reply with the pack rewritten for the box. reason != "" refuses.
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
	task_any, _ := pack["task_id"].(json.String)
	if !has_place {
		// No placement: a task without a checkout. Record it so submit knows the
		// box was given its task (no vcs is expected).
		if string(task_any) != "" do sandbox_vcs_state_set(instance_id, Sandbox_Vcs_State{task_id = string(task_any)})
		return body, ""
	}
	if _, is_repo := place["repo"]; is_repo {
		// A repo placement (a git chain folder is auto-linked as a project repo)
		// resolves on this machine exactly as for a host agent (linked clone,
		// the hub's folder hint, else the managed clone). The box can only use
		// it when that clone IS the repo mounted at launch (checked below on
		// directory_path); then it is the directory flow with the clone as the
		// repo. No host worktree is created: the repo merge needs none.
		if !delivery_fill_pack_object(WD_Git{run = wd_git_process}, sandbox_delivery_home(), &pack) {
			return "", "this task's repository placement cannot be resolved on this machine"
		}
		place, _ = pack["placement"].(json.Object)
	}
	task_id, _ := pack["task_id"].(json.String)
	repo, _ := place["directory_path"].(json.String)
	if string(task_id) != "" && string(repo) == "" do sandbox_vcs_state_set(instance_id, Sandbox_Vcs_State{task_id = string(task_id)})
	if string(task_id) == "" || string(repo) == "" do return body, ""
	// The box can only borrow the objects mounted at launch.
	if mounted := bridge_sandbox_launch_objects(instance_id); mounted == "" || mounted != bridge_sandbox_host_objects_dir(string(repo)) {
		return "", "this task's repository is not the one mounted into the sandbox"
	}
	review := false
	if lease, has_lease := pack["lease"].(json.Object); has_lease {
		if k, _ := lease["kind"].(json.String); string(k) == "review" do review = true
	}
	destination, _ := place["destination_ref"].(json.String)
	host_branch := strings.concatenate({"refs/heads/heimdall/", string(task_id)}, context.temp_allocator)
	base := taskv2_select_work_base(WD_Git{run = wd_git_process}, string(repo), string(destination)).sha
	tip := base
	if out, ok := sandbox_jailed_git(string(repo), {"rev-parse", "-q", "--verify", host_branch}); ok && strings.trim_space(out) != "" {
		tip = strings.trim_space(out) // rework or review: the host's task branch
	}
	if review {
		// A reviewer sees exactly the head the hub recorded for the submission.
		where_obj, _ := pack["where_you_are"].(json.Object)
		submitted, _ := where_obj["head"].(json.String)
		if !sandbox_is_full_sha(string(submitted)) do return "", "the review pack names no submitted head"
		if _, known := sandbox_jailed_git(string(repo), {"cat-file", "-e", strings.concatenate({string(submitted), "^{commit}"}, context.temp_allocator)}); !known {
			return "", "the submitted head is not in the host repo"
		}
		tip = string(submitted)
	}
	if tip == "" do return "", "no base commit for the task in the host repo"
	// Serialized with every other checkpoint or export of this box.
	ops := sandbox_box_ops_lock(instance_id)
	defer sync.mutex_unlock(ops)
	previous, had_previous := sandbox_vcs_state_get(instance_id)
	// A box that already has the task branch keeps its own work; a fresh one
	// (a relaunch) gets the latest checkpoint back after seeding (R3).
	_, had_branch := sandbox_box_git(instance_id, {"rev-parse", "-q", "--verify", strings.concatenate({"refs/heads/heimdall/", string(task_id)}, context.temp_allocator)})
	if ok, why := bridge_sandbox_seed_box(instance_id, string(task_id), tip, base, previous, had_previous, review); !ok do return "", why
	if !review && !had_branch do _ = bridge_sandbox_restore_checkpoint(instance_id, string(task_id), string(repo), tip)
	host_workdir, _ := place["workdir"].(json.String)
	sandbox_vcs_state_set(instance_id, Sandbox_Vcs_State{
		task_id = string(task_id), repo = string(repo), start = tip, base = base if base != "" else tip,
		placement_workdir = string(host_workdir), review = review,
	})
	sandbox_box_pack_object(&pack)
	holder["pack"] = pack
	if in_data do obj["data"] = holder
	marshalled, merr := json.marshal(json.Value(in_data ? obj : holder), allocator = context.temp_allocator)
	if merr != nil do return "", "cannot rewrite the lease pack for the box"
	return string(marshalled), ""
}

// ---- export, checkpoint, submit ----------------------------------------------------

// bridge_sandbox_box_checkpoint commits the box's uncommitted work to
// refs/checkpoints/<instance> with a PRIVATE index of its own (mktemp: no race
// with another checkpoint); the agent's index, HEAD and branch are untouched.
// false when there is nothing to checkpoint.
bridge_sandbox_box_checkpoint :: proc(instance_id: string) -> bool {
	// Unchanged = nothing a relaunch would lose: the tree equals HEAD's AND
	// HEAD is what the last checkpoint already holds (or the seed point,
	// refs/heimdall/task-tip, with no checkpoint yet). A clean tree with new
	// local commits IS checkpointed (tree = HEAD's, parent = HEAD), so the
	// commits leave the box and a restore never goes back to an older one.
	line := "set -e; cd /work; GIT_INDEX_FILE=$(mktemp /tmp/heimdall-checkpoint.XXXXXX); export GIT_INDEX_FILE; trap 'rm -f \"$GIT_INDEX_FILE\"' EXIT; " +
		"git read-tree HEAD; git add -A; t=$(git write-tree); h=$(git rev-parse HEAD); " +
		"last=$(git rev-parse -q --verify \"refs/checkpoints/$HEIMDALL_AGENT_INSTANCE_ID^{commit}\" 2>/dev/null || true); " +
		"if [ -n \"$last\" ]; then if [ \"$(git rev-parse \"$last^\")\" = \"$h\" ] && [ \"$(git rev-parse \"$last^{tree}\")\" = \"$t\" ]; then exit 3; fi; " +
		"elif [ \"$t\" = \"$(git rev-parse 'HEAD^{tree}')\" ] && [ \"$h\" = \"$(git rev-parse -q --verify refs/heimdall/task-tip 2>/dev/null || true)\" ]; then exit 3; fi; " +
		"c=$(git commit-tree -p HEAD -m 'heimdall checkpoint' \"$t\"); git update-ref \"refs/checkpoints/$HEIMDALL_AGENT_INSTANCE_ID\" \"$c\""
	_, ok := sandbox_box_sh(instance_id, line)
	return ok
}

@(private = "file")
sandbox_is_full_sha :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 do return false
	for c in s do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// bridge_sandbox_export_and_ingest makes the box bundle (task branch and/or
// checkpoints beyond the seed point), copies it host-side and ingests it
// strictly. head: the task head as the HOST knows it (the ingested ref, or the
// seed point when the box has nothing new).
bridge_sandbox_export_and_ingest :: proc(instance_id: string, st: Sandbox_Vcs_State, include_task: bool, chain_id := "", project_id := "") -> (head: string, reason: string) {
	if st.review do return "", "a review box never exports"
	refs := make([dynamic]string, context.temp_allocator)
	task_ref := strings.concatenate({"refs/heads/heimdall/", st.task_id}, context.temp_allocator)
	box_head := ""
	if include_task {
		if out, ok := sandbox_box_git(instance_id, {"rev-parse", "-q", "--verify", task_ref}); ok do box_head = strings.trim_space(out)
		if !sandbox_is_full_sha(box_head) do return "", "the box has no task branch"
		if box_head != st.start do append(&refs, task_ref)
	}
	if cps, ok := sandbox_box_git(instance_id, {"for-each-ref", "--format=%(refname)", "refs/checkpoints/"}); ok {
		for l in strings.split_lines(cps, context.temp_allocator) do if strings.trim_space(l) != "" do append(&refs, strings.trim_space(l))
	}
	if len(refs) == 0 do return st.start if include_task else "", "" // nothing beyond the seed point
	name := fmt.tprintf("%d.bundle", sandbox_vcs_next_seq(instance_id))
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "bundle", "create", "-q", strings.concatenate({SANDBOX_BOX_OUT, "/", name}, context.temp_allocator))
	for r in refs do append(&args, r)
	append(&args, strings.concatenate({"^", st.start}, context.temp_allocator))
	if out, ok := sandbox_box_git(instance_id, args[:]); !ok {
		if strings.contains(out, "empty bundle") {
			if include_task && box_head != st.start do return "", "the box's task branch is behind its seed point"
			return st.start if include_task else "", ""
		}
		return "", fmt.tprintf("the box could not create its bundle: %s", strings.trim_space(out))
	}
	cap := SANDBOX_BUNDLE_MAX_BYTES if include_task else SANDBOX_CHECKPOINT_MAX_BYTES
	staged, treason := bridge_sandbox_bundle_take(bridge_sandbox_out_dir(instance_id), name, bridge_sandbox_staging_dir(instance_id), cap)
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
	// The latest checkpoint of this task: what a relaunched box restores (R3).
	for r in ingested do if strings.has_prefix(r.name, "refs/checkpoints/") do sandbox_checkpoint_index_save(instance_id, st.task_id, st.repo, r.sha)
	if !include_task do return "", ""
	for r in ingested do if r.name == task_ref do return r.sha, ""
	// git drops a ref with nothing beyond the prerequisite (a checkpoint kept the
	// bundle non-empty): the box branch is AT the seed point, or it went behind.
	if box_head == st.start do return st.start, ""
	return "", "the box's task branch is not beyond its seed point"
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

// Sandbox_Pending_Advance: a submit's host branch move, applied only after the
// hub accepted the submit (bridge_sandbox_after_submit).
Sandbox_Pending_Advance :: struct { repo, task_id, start, head: string }

// bridge_sandbox_enrich_lease_params replaces the host enrichment for a
// sandboxed caller. Review leases never export. Submit/handoff carry vcs from
// the ingested bundle; a submit is checked for fast-forward here but the host
// branch moves only after the hub accepts it (advance). Heartbeat checkpoints,
// at most every SANDBOX_CHECKPOINT_MIN_INTERVAL_MS.
bridge_sandbox_enrich_lease_params :: proc(method, params, instance_id: string) -> (out: string, refused: string, advance: Sandbox_Pending_Advance) {
	st, seeded := sandbox_vcs_state_get(instance_id)
	if !seeded {
		// A box with a mounted repo must have been given its task (lease next)
		// before it can submit: otherwise the hub would record no head.
		if (method == "agent.lease.submit" || method == "agent.lease.handoff") && bridge_sandbox_launch_objects(instance_id) != "" {
			return "", "run `ham-ctl lease next` first: this sandbox has not been given its task checkout yet", {}
		}
		return strings.clone(params), "", {}
	}
	if st.review || st.repo == "" do return strings.clone(params), "", {}
	switch method {
	case "agent.lease.heartbeat":
		if due, previous := sandbox_vcs_checkpoint_due(instance_id, bridge_sandbox_now_ms()); due {
			ops := sandbox_box_ops_lock(instance_id)
			defer sync.mutex_unlock(ops)
			if bridge_sandbox_box_checkpoint(instance_id) {
				chain, project := bridge_sandbox_launch_scope(instance_id)
				_, _ = bridge_sandbox_export_and_ingest(instance_id, st, false, chain, project)
			} else {
				sandbox_vcs_checkpoint_release(instance_id, previous)
			}
		}
		return strings.clone(params), "", {}
	case "agent.lease.submit", "agent.lease.handoff":
		ops := sandbox_box_ops_lock(instance_id)
		defer sync.mutex_unlock(ops)
		chain, project := bridge_sandbox_launch_scope(instance_id)
		_ = bridge_sandbox_box_checkpoint(instance_id)
		head, reason := bridge_sandbox_export_and_ingest(instance_id, st, true, chain, project)
		if reason != "" do return "", fmt.tprintf("the box's work could not be brought out: %s", reason), {}
		if !sandbox_is_full_sha(head) do return "", "the box's task head is not a commit", {}
		if _, known := sandbox_jailed_git(st.repo, {"cat-file", "-e", strings.concatenate({head, "^{commit}"}, context.temp_allocator)}); !known {
			return "", "the box's task head is not in the host repo", {}
		}
		if head != st.start {
			// Submit and handoff: checked now, applied only once the hub accepted
			// it, so the next attempt (any box) starts from the handed-off work.
			if _, ff := sandbox_jailed_git(st.repo, {"merge-base", "--is-ancestor", st.start, head}); !ff {
				return "", "the submitted head does not descend from where the box started", {}
			}
			advance = {repo = st.repo, task_id = st.task_id, start = st.start, head = head}
		}
		dirty_out, _ := sandbox_box_git(instance_id, {"status", "--porcelain"})
		dirty := strings.trim_space(dirty_out) != ""
		files := bridge_sandbox_files_json(st.repo, st.base, head)
		// branch is fixed by the bridge, never read from the box.
		obj := bridge_taskv2_vcs_object_json(head, dirty, files, st.placement_workdir if st.placement_workdir != "" else st.repo, strings.concatenate({"heimdall/", st.task_id}, context.temp_allocator))
		defer delete(obj)
		// Whatever VCS facts the box sent are replaced by the host's own.
		clean := sandbox_params_without(params, {"vcs", "vcs_base"})
		with_base := bridge_taskv2_params_inject(clean, "vcs_base", strings.concatenate({"\"", st.base, "\""}, context.temp_allocator))
		defer delete(with_base)
		return bridge_taskv2_params_inject(with_base, "vcs", obj), "", advance
	}
	return strings.clone(params), "", {}
}

// bridge_sandbox_after_submit moves the host task branch once the hub accepted
// the submit (fast-forward only, from the box's seed point).
bridge_sandbox_after_submit :: proc(a: Sandbox_Pending_Advance) -> (ok: bool, reason: string) {
	if a.head == "" do return true, ""
	return bridge_sandbox_advance_task_branch(a.repo, a.task_id, a.start, a.head)
}

// sandbox_params_without drops top-level keys from a params object (temp).
@(private = "file")
sandbox_params_without :: proc(params: string, keys: []string) -> string {
	root, perr := json.parse_string(params, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil do return params
	obj, ok := root.(json.Object)
	if !ok do return params
	for k in keys do delete_key(&obj, k)
	out, merr := json.marshal(json.Value(obj), allocator = context.temp_allocator)
	if merr != nil do return params
	return string(out)
}
