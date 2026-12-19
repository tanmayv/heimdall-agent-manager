#+build !windows
package main

// Sandbox checkpoints beyond the agent's own heartbeats (REQ-SBX-RES-3, R3).
//
//   timer:      every SANDBOX_CHECKPOINT_TIMER_MS while a work box is seeded,
//               only when /work changed (bridge_sandbox_box_checkpoint exits 3
//               on an unchanged tree).
//   wall clock: the wrapper asks the bridge (agent.sandbox.pre_stop) at its
//               deadline and waits for this checkpoint before it stops the box.
//   reap:       at bridge start, before a leftover box is reaped, from the VCS
//               record persisted at seed time (the in-memory one died with the
//               old bridge process).
//   restore:    a fresh box seeded for the same instance and task restores the
//               latest ingested checkpoint (its local commits and uncommitted
//               files) when it still descends from the task's seed point.
//
// Persisted per instance under the bridge state dir (host files the box never
// sees): sandbox-vcs/<instance>.json (the seed record, removed on stop) and
// sandbox-checkpoints/<instance>.json (the latest ingested checkpoint: task,
// repo, commit; kept across stops so a relaunch can restore it, removed at
// bridge start once unwritten for the sandbox-logs retention).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

SANDBOX_CHECKPOINT_TIMER_MS     :: i64(10 * 60_000)
SANDBOX_CHECKPOINT_SWEEP_MS     :: i64(60_000)

// ---- persisted records -----------------------------------------------------------

Sandbox_Vcs_Persisted :: struct {
	task_id, repo, start, base, placement_workdir: string,
	review: bool,
}

Sandbox_Checkpoint_Index :: struct {
	task_id, repo, sha: string,
	at_ms: i64,
}

@(private = "file")
sandbox_persist_path :: proc(kind, instance_id: string) -> string {
	dir := sandbox_vcs_root(kind)
	if dir == "" || !sandbox_instance_id_safe(instance_id) do return ""
	p, _ := filepath.join({dir, strings.concatenate({instance_id, ".json"}, context.temp_allocator)}, context.temp_allocator)
	return p
}

// Instance ids name files: plain ids only.
@(private = "file")
sandbox_instance_id_safe :: proc(id: string) -> bool {
	if id == "" || len(id) > 128 do return false
	for c in id do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') do return false
	return true
}

@(private = "file")
sandbox_write_json_atomic :: proc(path: string, v: any) -> bool {
	if path == "" do return false
	data, err := json.marshal(v, allocator = context.temp_allocator)
	if err != nil do return false
	_ = os.make_directory_all(filepath.dir(path))
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if werr := os.write_entire_file(tmp, data); werr != nil do return false
	return os.rename(tmp, path) == nil
}

sandbox_vcs_persist :: proc(instance_id: string, st: Sandbox_Vcs_State) {
	// Only work boxes have anything to save; others leave no record.
	if st.review || st.repo == "" {
		sandbox_vcs_unpersist(instance_id)
		return
	}
	_ = sandbox_write_json_atomic(sandbox_persist_path("sandbox-vcs", instance_id), Sandbox_Vcs_Persisted{
		task_id = st.task_id, repo = st.repo, start = st.start, base = st.base, placement_workdir = st.placement_workdir, review = st.review,
	})
}

sandbox_vcs_unpersist :: proc(instance_id: string) {
	if p := sandbox_persist_path("sandbox-vcs", instance_id); p != "" do _ = os.remove(p)
}

// sandbox_vcs_persisted_ids: instances with a seed record (temp).
sandbox_vcs_persisted_ids :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	dir := sandbox_vcs_root("sandbox-vcs")
	if dir == "" do return out[:]
	fd, err := os.open(dir)
	if err != nil do return out[:]
	defer os.close(fd)
	entries, rerr := os.read_dir(fd, -1, context.temp_allocator)
	if rerr != nil do return out[:]
	for e in entries do if strings.has_suffix(e.name, ".json") do append(&out, strings.clone(e.name[:len(e.name) - len(".json")], context.temp_allocator))
	return out[:]
}

// sandbox_vcs_persisted_any: a previous bridge run left at least one seed record.
sandbox_vcs_persisted_any :: proc() -> bool {
	dir := sandbox_vcs_root("sandbox-vcs")
	if dir == "" do return false
	fd, err := os.open(dir)
	if err != nil do return false
	defer os.close(fd)
	entries, rerr := os.read_dir(fd, -1, context.temp_allocator)
	if rerr != nil do return false
	for e in entries do if strings.has_suffix(e.name, ".json") do return true
	return false
}

// sandbox_vcs_load_persisted: the seed record a previous bridge run left (temp).
sandbox_vcs_load_persisted :: proc(instance_id: string) -> (Sandbox_Vcs_State, bool) {
	p := sandbox_persist_path("sandbox-vcs", instance_id)
	if p == "" do return {}, false
	data, err := os.read_entire_file(p, context.temp_allocator)
	if err != nil do return {}, false
	rec: Sandbox_Vcs_Persisted
	if json.unmarshal(data, &rec, allocator = context.temp_allocator) != nil || rec.task_id == "" do return {}, false
	return Sandbox_Vcs_State{task_id = rec.task_id, repo = rec.repo, start = rec.start, base = rec.base, placement_workdir = rec.placement_workdir, review = rec.review}, true
}

sandbox_checkpoint_index_save :: proc(instance_id, task_id, repo, sha: string) {
	_ = sandbox_write_json_atomic(sandbox_persist_path("sandbox-checkpoints", instance_id), Sandbox_Checkpoint_Index{task_id = task_id, repo = repo, sha = sha, at_ms = bridge_sandbox_now_ms()})
}

// sandbox_checkpoint_index_prune drops index files not written for
// SANDBOX_LOG_RETENTION_DAYS (the sandbox-logs retention): the instance is gone
// or its task long done. Run at bridge start; a relaunch within the retention
// still finds its checkpoint (the refs themselves stay in the host repo).
sandbox_checkpoint_index_prune :: proc() {
	if dir := sandbox_vcs_root("sandbox-checkpoints"); dir != "" do bridge_sandbox_prune_logs(dir, time.now())
}

sandbox_checkpoint_index_load :: proc(instance_id: string) -> (Sandbox_Checkpoint_Index, bool) {
	p := sandbox_persist_path("sandbox-checkpoints", instance_id)
	if p == "" do return {}, false
	data, err := os.read_entire_file(p, context.temp_allocator)
	if err != nil do return {}, false
	rec: Sandbox_Checkpoint_Index
	if json.unmarshal(data, &rec, allocator = context.temp_allocator) != nil || rec.sha == "" do return {}, false
	return rec, true
}

// ---- restore ----------------------------------------------------------------------

// Seam (tests): the restore result is reported here.
sandbox_checkpoint_restored_hook: proc(instance_id, task_id, sha: string)

// bridge_sandbox_restore_checkpoint puts the latest checkpoint of (instance,
// task) into a FRESH work box seeded at `tip`: the task branch moves to the
// checkpoint's parent (the box's own commits, which descend from tip) and the
// working tree gets the checkpoint's files, left uncommitted. Nothing happens
// when there is no checkpoint for this task, or it does not descend from tip
// (the task moved on: a later handoff or rework). Returns the restored commit.
bridge_sandbox_restore_checkpoint :: proc(instance_id, task_id, repo, tip: string) -> string {
	idx, found := sandbox_checkpoint_index_load(instance_id)
	if !found || idx.task_id != task_id || idx.repo != repo do return ""
	// The commit must be in the host repo (the box sees it via alternates).
	if _, known := sandbox_jailed_git(repo, {"cat-file", "-e", strings.concatenate({idx.sha, "^{commit}"}, context.temp_allocator)}); !known do return ""
	parent_out, pok := sandbox_jailed_git(repo, {"rev-parse", "-q", "--verify", strings.concatenate({idx.sha, "^1"}, context.temp_allocator)})
	parent := strings.trim_space(parent_out)
	if !pok || parent == "" do return ""
	if _, ff := sandbox_jailed_git(repo, {"merge-base", "--is-ancestor", tip, parent}); !ff do return ""
	branch := strings.concatenate({"refs/heads/heimdall/", task_id}, context.temp_allocator)
	short := strings.concatenate({"heimdall/", task_id}, context.temp_allocator)
	if _, ok := sandbox_box_git(instance_id, {"update-ref", branch, parent}); !ok do return ""
	if _, ok := sandbox_box_git(instance_id, {"checkout", "-q", "-f", short}); !ok do return ""
	// Working tree = checkpoint, index = HEAD: the WIP is back, uncommitted.
	if _, ok := sandbox_box_git(instance_id, {"read-tree", "-m", "-u", "HEAD", idx.sha}); !ok do return ""
	_, _ = sandbox_box_git(instance_id, {"reset", "-q"})
	if sandbox_checkpoint_restored_hook != nil do sandbox_checkpoint_restored_hook(instance_id, task_id, idx.sha)
	chain, project := bridge_sandbox_launch_scope(instance_id)
	bridge_sandbox_event_emit("checkpoint", instance_id, chain, project, "ok", fmt.tprintf(`{"type":"restored","commit":"%s"}`, idx.sha))
	return strings.clone(idx.sha, context.temp_allocator)
}

// ---- checkpoint now ----------------------------------------------------------------

// bridge_sandbox_checkpoint_now checkpoints a work box and ingests it (false:
// nothing changed, a review box, or the box could not be reached).
bridge_sandbox_checkpoint_now :: proc(instance_id: string, st: Sandbox_Vcs_State, reason: string) -> bool {
	if st.review || st.repo == "" do return false
	ops := sandbox_box_ops_lock(instance_id)
	defer sync.mutex_unlock(ops)
	// The box may have been switched to another task since st was read.
	if cur, has := sandbox_vcs_state_get(instance_id); has && cur.task_id != st.task_id do return false
	if !bridge_sandbox_box_checkpoint(instance_id) do return false
	chain, project := bridge_sandbox_launch_scope(instance_id)
	_, why := bridge_sandbox_export_and_ingest(instance_id, st, false, chain, project)
	if why != "" do return false
	fmt.println("bridge sandbox: checkpoint of", instance_id, "(", reason, ")")
	return true
}

// ---- the sweep ---------------------------------------------------------------------

// Box git operations (seed, checkpoint, export and ingest) are serialized per
// instance: a timer, pre-stop or reap checkpoint never runs at the same time as
// the box's heartbeat checkpoint, submit or handoff export, graceful-stop
// checkpoint or a lease next switching it to another task. Instances hash
// onto SANDBOX_BOX_OPS_STRIPES mutexes, so another box waits only in the rare
// case that it shares a stripe (bounded memory, nothing to free).
SANDBOX_BOX_OPS_STRIPES :: 64

@(private = "file")
sandbox_box_ops_mutexes: [SANDBOX_BOX_OPS_STRIPES]sync.Mutex

// sandbox_box_ops_lock locks the instance's box operations; unlock the result.
sandbox_box_ops_lock :: proc(instance_id: string) -> ^sync.Mutex {
	m := sandbox_box_ops_lock_peek(instance_id)
	sync.mutex_lock(m)
	return m
}

// sandbox_box_ops_lock_peek: the instance's mutex, not locked.
sandbox_box_ops_lock_peek :: proc(instance_id: string) -> ^sync.Mutex {
	h: u32 = 2166136261 // FNV-1a
	for i in 0..<len(instance_id) {
		h ~= u32(instance_id[i])
		h *= 16777619
	}
	return &sandbox_box_ops_mutexes[h % SANDBOX_BOX_OPS_STRIPES]
}

@(private = "file")
sandbox_checkpoint_clock_mutex: sync.Mutex
@(private = "file")
sandbox_checkpoint_clocks: map[string]i64 // instance -> last timer checkpoint (or first sighting)

// sandbox_checkpoint_timer_due claims the instance's next timer checkpoint.
sandbox_checkpoint_timer_due :: proc(instance_id: string, now_ms: i64) -> bool {
	sync.mutex_lock(&sandbox_checkpoint_clock_mutex)
	defer sync.mutex_unlock(&sandbox_checkpoint_clock_mutex)
	heap := runtime.heap_allocator()
	if sandbox_checkpoint_clocks == nil do sandbox_checkpoint_clocks = make(map[string]i64, heap)
	last, seen := sandbox_checkpoint_clocks[instance_id]
	if !seen {
		sandbox_checkpoint_clocks[strings.clone(instance_id, heap)] = now_ms
		return false
	}
	if now_ms - last < SANDBOX_CHECKPOINT_TIMER_MS do return false
	sandbox_checkpoint_clocks[instance_id] = now_ms
	return true
}

sandbox_checkpoint_clock_forget :: proc(instance_id: string) {
	sync.mutex_lock(&sandbox_checkpoint_clock_mutex)
	defer sync.mutex_unlock(&sandbox_checkpoint_clock_mutex)
	for k, _ in sandbox_checkpoint_clocks {
		if k != instance_id do continue
		delete_key(&sandbox_checkpoint_clocks, k)
		delete(k, runtime.heap_allocator())
		return
	}
}

// bridge_sandbox_checkpoint_sweep runs one pass over the seeded work boxes.
bridge_sandbox_checkpoint_sweep :: proc(now_ms: i64) {
	for id in sandbox_vcs_instances() {
		st, ok := sandbox_vcs_state_get(id)
		if !ok || st.review || st.repo == "" do continue
		if sandbox_checkpoint_timer_due(id, now_ms) do _ = bridge_sandbox_checkpoint_now(id, st, "timer")
	}
}

bridge_sandbox_checkpoint_sweep_start :: proc() {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin do return
	thread.run(proc() {
		for {
			time.sleep(time.Duration(SANDBOX_CHECKPOINT_SWEEP_MS) * time.Millisecond)
			bridge_sandbox_checkpoint_sweep(bridge_sandbox_now_ms())
			free_all(context.temp_allocator)
		}
	})
}
