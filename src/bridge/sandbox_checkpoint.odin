#+build !windows
package main

// Sandbox checkpoints beyond the agent's own heartbeats (REQ-SBX-RES-3, R3).
//
//   timer:      every SANDBOX_CHECKPOINT_TIMER_MS while a work box is seeded,
//               only when /work changed (bridge_sandbox_box_checkpoint exits 3
//               on an unchanged tree).
//   wall clock: once, SANDBOX_CHECKPOINT_WALL_LEAD_MS before the launch's wall
//               clock stops the box (the Mac/Linux wrapper owns the stop).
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
// repo, commit; kept across stops so a relaunch can restore it).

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
SANDBOX_CHECKPOINT_WALL_LEAD_MS :: i64(3 * 60_000)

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
	_ = sandbox_write_json_atomic(sandbox_persist_path("sandbox-vcs", instance_id), Sandbox_Vcs_Persisted{
		task_id = st.task_id, repo = st.repo, start = st.start, base = st.base, placement_workdir = st.placement_workdir, review = st.review,
	})
}

sandbox_vcs_unpersist :: proc(instance_id: string) {
	if p := sandbox_persist_path("sandbox-vcs", instance_id); p != "" do _ = os.remove(p)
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
	if !bridge_sandbox_box_checkpoint(instance_id) do return false
	chain, project := bridge_sandbox_launch_scope(instance_id)
	_, why := bridge_sandbox_export_and_ingest(instance_id, st, false, chain, project)
	if why != "" do return false
	fmt.println("bridge sandbox: checkpoint of", instance_id, "(", reason, ")")
	return true
}

// ---- the sweep ---------------------------------------------------------------------

Sandbox_Checkpoint_Clock :: struct {
	last_ms:   i64,  // last timer checkpoint (or first sighting)
	wall_done: bool, // the pre-wall-clock checkpoint ran for this launch
	launch_ms: i64,  // which launch wall_done belongs to
}

@(private = "file")
sandbox_checkpoint_clock_mutex: sync.Mutex
@(private = "file")
sandbox_checkpoint_clocks: map[string]Sandbox_Checkpoint_Clock

Sandbox_Checkpoint_Due :: enum { None, Timer, Wall_Clock }

// sandbox_checkpoint_due decides (and claims) the next checkpoint for one box.
// launch_ms/wall_s: the current launch's start and wall clock (0: unknown).
sandbox_checkpoint_due :: proc(instance_id: string, now_ms, launch_ms: i64, wall_s: int) -> Sandbox_Checkpoint_Due {
	sync.mutex_lock(&sandbox_checkpoint_clock_mutex)
	defer sync.mutex_unlock(&sandbox_checkpoint_clock_mutex)
	heap := runtime.heap_allocator()
	if sandbox_checkpoint_clocks == nil do sandbox_checkpoint_clocks = make(map[string]Sandbox_Checkpoint_Clock, heap)
	c, seen := sandbox_checkpoint_clocks[instance_id]
	if !seen {
		sandbox_checkpoint_clocks[strings.clone(instance_id, heap)] = Sandbox_Checkpoint_Clock{last_ms = now_ms, launch_ms = launch_ms}
		c = sandbox_checkpoint_clocks[instance_id]
	}
	if c.launch_ms != launch_ms do c.launch_ms, c.wall_done = launch_ms, false
	due := Sandbox_Checkpoint_Due.None
	if wall_s > 0 && launch_ms > 0 && !c.wall_done && now_ms >= launch_ms + i64(wall_s) * 1000 - SANDBOX_CHECKPOINT_WALL_LEAD_MS {
		c.wall_done = true
		c.last_ms = now_ms
		due = .Wall_Clock
	} else if now_ms - c.last_ms >= SANDBOX_CHECKPOINT_TIMER_MS {
		c.last_ms = now_ms
		due = .Timer
	}
	sandbox_checkpoint_clocks[instance_id] = c
	return due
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
		launch_ms, wall_s, _ := bridge_sandbox_launch_wall_clock(id)
		switch sandbox_checkpoint_due(id, now_ms, launch_ms, wall_s) {
		case .None:
		case .Timer:      _ = bridge_sandbox_checkpoint_now(id, st, "timer")
		case .Wall_Clock: _ = bridge_sandbox_checkpoint_now(id, st, "before the wall clock")
		}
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
