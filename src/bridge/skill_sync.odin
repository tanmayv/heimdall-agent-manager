package main

// Live skill sync for running instances
// (docs/plans/skills-catalog-and-usage.md §4.2, ticket T5).
//
// The Hub sends skills_sync frames listing instance ids after an install or
// skill change; on every Hub (re)connect the bridge queues every instance it
// runs. Either way the frame handler only pushes ids into a bounded queue; a
// worker started from the Hub loop (bridge_skill_sync_tick) does the HTTP and
// file work, one instance at a time:
//
//   1. read the instance's sync state: the copy of its
//      heimdall-bootstrap-manifest.json the bridge keeps under
//      <data_dir>/skill-sync/<instance>.json (the run-dir copy is writable by
//      the agent, so it is never trusted for what to fetch or delete);
//   2. conditional manifest GET with the cached ETag. A manifest whose version
//      is the one the instance already has stops here: no blobs, no writes.
//      The ETag cache is per agent/role/provider/project, not per instance, so
//      a 304 alone cannot prove this instance is current; the version does;
//   3. render the manifest's skills exactly as a launch does and apply a
//      skills-only diff: write new or changed managed skill files (atomically),
//      then remove managed skill files that left the set. Paths outside the
//      managed set are never modified or removed; a new skill whose path is
//      taken by such a file is refused. AGENTS.md, MEMORY.md, TASK.md and the
//      ham-ctl shim are never written;
//   4. rewrite heimdall-bootstrap-manifest.json (same run_count and
//      launched_at) and the sync state; after a change queue the instance's
//      Skill_Delivery_Report and, when skills were added, one inbox notice.
//
// There is no Hub-side delivery state: a bridge that missed a frame converges
// at its next connect.
//
// Locks: bridge_skill_sync_mutex is a leaf guarding the queue only.
// bridge_skill_sync_apply_mutex serializes run-dir writes of a sync and of a
// launch (bridge_bootstrap_materialize_run_dir), so a sync never writes into a
// run dir that is being clean-slated; inside it only file I/O runs. Neither is
// held across HTTP.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import ws "odin_test:lib/ws"

BRIDGE_SKILL_SYNC_QUEUE_MAX :: 512
BRIDGE_SKILL_SYNC_STATE_DIR :: "skill-sync"
BRIDGE_SKILL_SYNC_READ_MAX :: 4 * 1024 * 1024
// Sync state of instances that no longer run is pruned after this long.
BRIDGE_SKILL_SYNC_STATE_MAX_AGE_S :: 7 * 24 * 60 * 60
BRIDGE_SKILL_SYNC_NOTICE_NAMES_MAX :: 8
BRIDGE_SKILL_SYNC_NOTICE_ORIGIN :: "skills_sync"
@(private = "file") SKILL_SYNC_NO_STATE :: "no live-sync state for this run"

// The manifest key a sync refetches with, and the version last applied.
Bridge_Skill_Sync_Key :: struct {
	agent_id, role, provider, project_id, manifest_version: string,
}

// The identity of the run a manifest belongs to; a sync keeps it.
Bridge_Skill_Sync_Run :: struct {
	run_count:   int,
	launched_at: i64,
}

Bridge_Skill_Sync_Managed :: struct {
	path, kind: string,
}

// One instance's sync state, parsed from its manifest copy. Temp-allocated.
Bridge_Skill_Sync_State :: struct {
	key:       Bridge_Skill_Sync_Key,
	run:       Bridge_Skill_Sync_Run,
	managed:   []Bridge_Skill_Sync_Managed,
	delivered: map[string]bool, // slugs of delivered Hub (non built-in) skills
	table:     string,          // the skills table, canonical, for change detection
}

Bridge_Skill_Sync_Fetch_Status :: enum { Unchanged, Changed, Failed }

// Fetches the instance's manifest for key and makes every blob it names
// available in the cache. Unchanged when the manifest version equals
// key.manifest_version; Changed returns the manifest JSON (caller deletes).
Bridge_Skill_Sync_Fetch :: proc(ctx: rawptr, key: Bridge_Skill_Sync_Key, instance_id: string) -> (manifest_json: string, status: Bridge_Skill_Sync_Fetch_Status)

Bridge_Skill_Sync_Outcome :: enum { Skipped, Unchanged, Applied, Failed }

Bridge_Skill_Sync_Result :: struct {
	outcome:  Bridge_Skill_Sync_Outcome,
	detail:   string, // why Skipped or Failed
	written:  int,
	removed:  int,
	added:    []string, // slugs newly delivered (temp)
	notice:   string,   // the inbox notice to queue, "" for none (temp)
	reported: bool,     // a Skill_Delivery_Report was queued
}

bridge_skill_sync_mutex: sync.Mutex
bridge_skill_sync_queue: [dynamic]string // heap-owned instance ids, oldest first
bridge_skill_sync_running: bool
bridge_skill_sync_prune_due: bool
bridge_skill_sync_apply_mutex: sync.Mutex

// ------------------------------------------------------------------ queue

// bridge_hub_cmd_skills_sync handles a skills_sync frame on the WebSocket read
// thread: it only queues the ids (§4.2). The frame carries ids only.
bridge_hub_cmd_skills_sync :: proc(conn: ^ws.Connection, text: string) {
	ids, _ := bridge_provider_json_extract_string_array(text, "agent_instance_ids", context.temp_allocator)
	queued := bridge_skill_sync_request(ids)
	fmt.println("skills sync: hub frame queued", queued, "of", len(ids), "instance(s)")
}

// bridge_skill_sync_request queues instance ids for a sync, each at most once;
// ids beyond BRIDGE_SKILL_SYNC_QUEUE_MAX are dropped (the next connect syncs
// every running instance again). Returns how many were queued.
bridge_skill_sync_request :: proc(ids: []string) -> (queued: int) {
	context.allocator = runtime.heap_allocator()
	dropped := 0
	{
		sync.mutex_lock(&bridge_skill_sync_mutex)
		defer sync.mutex_unlock(&bridge_skill_sync_mutex)
		next: for id in ids {
			if !bridge_runtime_instance_id_safe(id) || len(id) > 256 do continue
			for q in bridge_skill_sync_queue do if q == id do continue next
			if len(bridge_skill_sync_queue) >= BRIDGE_SKILL_SYNC_QUEUE_MAX {
				dropped += 1
				continue
			}
			append(&bridge_skill_sync_queue, strings.clone(id))
			queued += 1
		}
	}
	if dropped > 0 do fmt.eprintln("skills sync: queue full; dropped", dropped, "instance(s) until the next connect")
	return
}

// bridge_skill_sync_pop takes the oldest queued id; the caller deletes it.
bridge_skill_sync_pop :: proc() -> (string, bool) {
	sync.mutex_lock(&bridge_skill_sync_mutex)
	defer sync.mutex_unlock(&bridge_skill_sync_mutex)
	if len(bridge_skill_sync_queue) == 0 do return "", false
	id := bridge_skill_sync_queue[0]
	ordered_remove(&bridge_skill_sync_queue, 0)
	return id, true
}

// bridge_skill_sync_on_connect queues every instance this bridge runs: the
// launch registry plus PTY survivors the bridge has not adopted yet. Called
// once per Hub (re)connect, after bridge_ready.
bridge_skill_sync_on_connect :: proc(survivors: []string) {
	ids := make([dynamic]string, context.temp_allocator)
	sync.mutex_lock(&bridge_runtime_mutex)
	for launch in bridge_runtime_launches do append(&ids, strings.clone(launch.agent_instance_id, context.temp_allocator))
	sync.mutex_unlock(&bridge_runtime_mutex)
	append(&ids, ..survivors)
	bridge_skill_sync_request(ids[:])
	sync.atomic_store(&bridge_skill_sync_prune_due, true)
}

// bridge_skill_sync_tick runs on the Hub loop and starts the worker when ids
// wait; HTTP and file I/O never run on the socket thread.
bridge_skill_sync_tick :: proc() {
	if bridge_hub_is_enroll_only_runtime() do return
	sync.mutex_lock(&bridge_skill_sync_mutex)
	pending := len(bridge_skill_sync_queue) > 0
	sync.mutex_unlock(&bridge_skill_sync_mutex)
	if !pending && !sync.atomic_load(&bridge_skill_sync_prune_due) do return
	if _, ok := sync.atomic_compare_exchange_strong(&bridge_skill_sync_running, false, true); !ok do return
	context.allocator = runtime.heap_allocator()
	if thread.create_and_start(bridge_skill_sync_worker, self_cleanup = true) == nil {
		sync.atomic_store(&bridge_skill_sync_running, false)
	}
}

bridge_skill_sync_worker :: proc() {
	context.allocator = runtime.heap_allocator()
	defer sync.atomic_store(&bridge_skill_sync_running, false)
	defer free_all(context.temp_allocator)
	for {
		id, ok := bridge_skill_sync_pop()
		if !ok do break
		bridge_skill_sync_run_one(id)
		delete(id)
		free_all(context.temp_allocator)
	}
	if _, due := sync.atomic_compare_exchange_strong(&bridge_skill_sync_prune_due, true, false); due {
		bridge_skill_sync_prune_states(bridge_skill_sync_state_dir(), time.to_unix_seconds(time.now()))
	}
}

// The Hub half of a sync: the conditional manifest GET and the blob fetch of
// a launch, over http (the seam tests stub).
Bridge_Skill_Sync_Hub :: struct {
	hub_url, credential: string,
	cache:               ^Bootstrap_Cache,
	http:                Bridge_Hub_Fetch,
}

// bridge_skill_sync_hub_fetch is the production Bridge_Skill_Sync_Fetch
// (ctx: ^Bridge_Skill_Sync_Hub). A 304 answers with the cached manifest; when
// its version is the one the instance has, nothing else is fetched.
bridge_skill_sync_hub_fetch :: proc(ctx: rawptr, key: Bridge_Skill_Sync_Key, instance_id: string) -> (string, Bridge_Skill_Sync_Fetch_Status) {
	hub := (^Bridge_Skill_Sync_Hub)(ctx)
	http: Bridge_Hub_Fetch = bridge_hub_http_send
	if hub.http != nil do http = hub.http
	d := Bridge_Bootstrap_Descriptor{instance_id = instance_id, agent_id = key.agent_id, role = key.role, project_id = key.project_id, provider = key.provider}
	manifest_json, res := bridge_bootstrap_manifest_get(hub.hub_url, hub.credential, key.provider, d, hub.cache, fetch = http)
	if !res.ok {
		fmt.eprintln("skills sync:", instance_id, "manifest", res.stage, "failed: HTTP", res.http_status, res.detail)
		return "", .Failed
	}
	if key.manifest_version != "" && bridge_skill_sync_manifest_version(manifest_json, context.temp_allocator) == key.manifest_version {
		delete(manifest_json)
		return "", .Unchanged
	}
	if blob_res := bridge_bootstrap_fetch_missing_blobs(hub.hub_url, httpc.bearer(hub.credential), manifest_json, hub.cache, fetch = http); !blob_res.ok {
		fmt.eprintln("skills sync:", instance_id, "blob fetch failed: HTTP", blob_res.http_status, blob_res.detail)
		delete(manifest_json)
		return "", .Failed
	}
	return manifest_json, .Changed
}

// bridge_skill_sync_run_one syncs one instance against the Hub and queues its
// notice.
bridge_skill_sync_run_one :: proc(instance_id: string) {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if credential == "" {
		fmt.eprintln("skills sync:", instance_id, "skipped: no bridge credential (the next connect retries)")
		return
	}
	hub := Bridge_Skill_Sync_Hub{hub_url = bridge_config.daemon_url, credential = credential, cache = &bootstrap_global_cache}
	r := bridge_skill_sync_instance(instance_id, bridge_skill_sync_run_dir(instance_id), bridge_skill_sync_state_dir(), bridge_skill_sync_hub_fetch, &hub, &bootstrap_global_cache)
	switch r.outcome {
	case .Unchanged:
	case .Skipped:
		// Runs launched before live sync (no state) are common after an update; quiet.
		if r.detail != SKILL_SYNC_NO_STATE do fmt.println("skills sync:", instance_id, "skipped:", r.detail)
	case .Failed:
		fmt.eprintln("skills sync:", instance_id, "failed:", r.detail)
	case .Applied:
		fmt.println("skills sync:", instance_id, "applied: wrote", r.written, "file(s), removed", r.removed)
	}
	if r.notice == "" do return
	notice_id := fmt.tprintf("skills_sync:%s:%d", instance_id, time.tick_now()._nsec)
	if !bridge_task_notice_enqueue(instance_id, Runtime_Input{kind = .Notification, id = notice_id, text = r.notice, origin = BRIDGE_SKILL_SYNC_NOTICE_ORIGIN}) {
		fmt.eprintln("skills sync:", instance_id, "notice not queued (no inbox)")
	}
}

// ------------------------------------------------------------ state files

// "" when the bridge has no data dir (tests): nothing is recorded or synced.
bridge_skill_sync_state_dir :: proc() -> string {
	if strings.trim_space(bridge_config.data_dir) == "" do return ""
	return strings.concatenate({strings.trim_right(bridge_config.data_dir, "/"), "/", BRIDGE_SKILL_SYNC_STATE_DIR}, context.temp_allocator)
}

@(private = "file")
skill_sync_state_path :: proc(state_dir, instance_id: string) -> string {
	return strings.concatenate({strings.trim_right(state_dir, "/"), "/", instance_id, ".json"}, context.temp_allocator)
}

bridge_skill_sync_run_dir :: proc(instance_id: string) -> string {
	if launch, ok := bridge_runtime_get_launch(instance_id); ok && strings.trim_space(launch.run_dir) != "" {
		return strings.clone(launch.run_dir, context.temp_allocator)
	}
	dir := bridge_runtime_default_run_dir(instance_id)
	defer delete(dir)
	return strings.clone(dir, context.temp_allocator)
}

bridge_skill_sync_manifest_version :: proc(manifest_json: string, allocator := context.allocator) -> string {
	return jsonx.extract_string(manifest_json, "version", "", true, allocator)
}

// bridge_skill_sync_note_launch records a launch's manifest file as the
// instance's sync state. Call it with bridge_skill_sync_apply_mutex held, in
// the same critical section that wrote the run dir, so a sync never pairs a
// new run dir with the previous run's state.
bridge_skill_sync_note_launch_locked :: proc(state_dir, instance_id: string, files: []Bridge_Bootstrap_File) {
	if !bridge_runtime_instance_id_safe(instance_id) || strings.trim_space(state_dir) == "" do return
	for f in files {
		if f.kind != "MANIFEST" do continue
		if !bridge_retry_atomic_write(skill_sync_state_path(state_dir, instance_id), transmute([]byte)f.content) {
			fmt.eprintln("skills sync:", instance_id, "could not record the sync state; live sync is off for this run")
		}
		return
	}
}

// bridge_skill_sync_prune_states removes the state of instances that have
// no launch record here and whose state is older than the max age.
bridge_skill_sync_prune_states :: proc(state_dir: string, now_unix: i64) {
	entries, err := os.read_all_directory_by_path(state_dir, context.temp_allocator)
	if err != nil do return
	for e in entries {
		if e.type != .Regular || !strings.has_suffix(e.name, ".json") do continue
		if now_unix - time.to_unix_seconds(e.modification_time) < BRIDGE_SKILL_SYNC_STATE_MAX_AGE_S do continue
		if _, running := bridge_runtime_get_launch(e.name[:len(e.name) - len(".json")]); running do continue
		_ = os.remove(e.fullpath)
	}
}

@(private = "file")
skill_sync_read_file :: proc(path: string) -> (string, bool) {
	info, serr := os.stat(path, context.temp_allocator)
	if serr != nil || info.type != .Regular || info.size <= 0 || info.size > BRIDGE_SKILL_SYNC_READ_MAX do return "", false
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return "", false
	return string(data), true
}

@(private = "file")
skill_sync_obj_string :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return string(s)
}

// bridge_skill_sync_table renders a manifest's skills table canonically.
bridge_skill_sync_table :: proc(skills: json.Array) -> string {
	b := strings.builder_make(context.temp_allocator)
	for item in skills {
		o, ok := item.(json.Object)
		if !ok do continue
		revision: i64
		if n, has := o["revision"].(json.Integer); has do revision = i64(n)
		fmt.sbprintf(&b, "%s|%s|%s|%d|%s|%s|%s\n", skill_sync_obj_string(o, "slug"), skill_sync_obj_string(o, "skill_kind"),
			skill_sync_obj_string(o, "skill_ref"), revision, skill_sync_obj_string(o, "status"), skill_sync_obj_string(o, "reason"),
			skill_sync_obj_string(o, "path"))
	}
	return strings.to_string(b)
}

// bridge_skill_sync_parse_state reads a manifest written by a launch or a
// sync. ok is false when it belongs to another instance or carries no sync
// key (a launch from before live sync). Temp-allocated.
bridge_skill_sync_parse_state :: proc(raw, instance_id: string) -> (st: Bridge_Skill_Sync_State, ok: bool) {
	context.allocator = context.temp_allocator
	value, err := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true)
	if err != .None do return
	root, is_obj := value.(json.Object)
	if !is_obj || skill_sync_obj_string(root, "agent_instance_id") != instance_id do return
	key, has_key := root["sync"].(json.Object)
	if !has_key do return
	st.key = {
		agent_id = skill_sync_obj_string(key, "agent_id"), role = skill_sync_obj_string(key, "role"),
		provider = skill_sync_obj_string(key, "provider"), project_id = skill_sync_obj_string(key, "project_id"),
		manifest_version = skill_sync_obj_string(key, "manifest_version"),
	}
	if st.key.agent_id == "" do return
	if n, has := root["run_count"].(json.Integer); has do st.run.run_count = int(n)
	if n, has := root["launched_at"].(json.Integer); has do st.run.launched_at = i64(n)
	managed := make([dynamic]Bridge_Skill_Sync_Managed)
	files, _ := root["managed_files"].(json.Array)
	for item in files {
		o, row := item.(json.Object)
		if !row do continue
		append(&managed, Bridge_Skill_Sync_Managed{path = skill_sync_obj_string(o, "relative_path"), kind = skill_sync_obj_string(o, "kind")})
	}
	st.managed = managed[:]
	st.delivered = make(map[string]bool)
	skills, _ := root["skills"].(json.Array)
	for item in skills {
		o, row := item.(json.Object)
		if !row || skill_sync_obj_string(o, "status") != contracts.SKILL_DELIVERY_STATUS_WIRE[.Delivered] do continue
		if skill_sync_obj_string(o, "skill_kind") == contracts.SKILL_KIND_WIRE[.Builtin] do continue
		if slug := skill_sync_obj_string(o, "slug"); slug != "" do st.delivered[slug] = true
	}
	st.table = bridge_skill_sync_table(skills)
	ok = true
	return
}

// ------------------------------------------------------------------- diff

// bridge_skill_sync_skill_root is "<skill_dir>/" for provider: the only
// directory a sync writes or removes under.
bridge_skill_sync_skill_root :: proc(provider: string) -> string {
	PROBE :: "skill-root-probe" // a valid slug, kept as is by the path builder
	probe := bridge_bootstrap_skill_relative_path(provider, PROBE)
	defer delete(probe)
	suffix :: PROBE + "/SKILL.md"
	if !strings.has_suffix(probe, suffix) || len(probe) == len(suffix) do return ""
	return strings.clone(probe[:len(probe) - len(suffix)], context.temp_allocator)
}

@(private = "file")
skill_sync_is_skill_kind :: proc(kind: string) -> bool {
	return kind == "SKILL" || kind == "SKILL_FILE"
}

// skill_sync_content_is reports whether the file at full holds exactly content.
@(private = "file")
skill_sync_content_is :: proc(full, content: string) -> bool {
	info, serr := os.lstat(full, context.temp_allocator)
	if serr != nil || info.type != .Regular || info.size != i64(len(content)) do return false
	data, rerr := os.read_entire_file(full, context.temp_allocator)
	return rerr == nil && string(data) == content
}

// skill_sync_path_free reports whether a new managed file may be created at
// rel: no symlink on the way, no existing non-directory parent, and nothing at
// rel itself unless it already holds exactly content (a sync interrupted after
// writing it). Anything else there belongs to someone else.
@(private = "file")
skill_sync_path_free :: proc(run_dir, rel, content: string) -> bool {
	full, ok := bridge_bootstrap_run_dir_target(run_dir, rel)
	if !ok do return false
	defer delete(full)
	root_len := len(strings.trim_right(run_dir, "/")) + 1
	for i := root_len; i < len(full); i += 1 {
		if full[i] != '/' do continue
		info, err := os.lstat(full[:i], context.temp_allocator)
		if err != nil do break // the rest does not exist yet
		if info.type != .Directory do return false
	}
	if _, err := os.lstat(full, context.temp_allocator); err != nil do return true
	return skill_sync_content_is(full, content)
}

// skill_sync_write_file writes one managed file atomically (temp + rename in
// the same directory), so the agent never reads a partial skill.
@(private = "file")
skill_sync_write_file :: proc(run_dir: string, f: Bridge_Bootstrap_File) -> bool {
	full, ok := bridge_bootstrap_run_dir_target(run_dir, f.relative_path)
	if !ok do return false
	defer delete(full)
	if skill_sync_content_is(full, f.content) do return true
	if slash := strings.last_index_byte(full, '/'); slash > 0 do _ = bridge_make_directory_all(full[:slash])
	tmp := strings.concatenate({full, ".heimdall-sync.tmp"}, context.temp_allocator)
	_ = os.remove(tmp)
	if os.write_entire_file(tmp, transmute([]byte)f.content) != nil {
		_ = os.remove(tmp)
		return false
	}
	if os.rename(tmp, full) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

// skill_sync_remove_file removes one managed file, then every directory left
// empty between it and the skill root. A directory that still holds anything
// (an unmanaged file) stays.
@(private = "file")
skill_sync_remove_file :: proc(run_dir, rel, skill_root: string) -> bool {
	full, ok := bridge_bootstrap_run_dir_target(run_dir, rel)
	if !ok do return false
	defer delete(full)
	info, serr := os.lstat(full, context.temp_allocator)
	if serr != nil do return true // already gone
	if info.type != .Regular || os.remove(full) != nil do return false
	stop := len(strings.trim_right(run_dir, "/")) + 1 + len(skill_root) - 1 // index of the root's trailing '/'
	for end := strings.last_index_byte(full, '/'); end > stop; end = strings.last_index_byte(full[:end], '/') {
		if os.remove(full[:end]) != nil do break
	}
	return true
}

@(private = "file")
skill_sync_skipped_has :: proc(skipped: []Bridge_Skill_Skipped, kind: contracts.Skill_Kind, ref: string) -> bool {
	for s in skipped do if s.kind == kind && s.ref == ref do return true
	return false
}

// bridge_skill_sync_instance syncs one running instance (steps 1-4 above).
// state_dir holds the sync state; fetch supplies the manifest and blobs.
bridge_skill_sync_instance :: proc(instance_id, run_dir, state_dir: string, fetch: Bridge_Skill_Sync_Fetch, fetch_ctx: rawptr, cache: ^Bootstrap_Cache) -> (r: Bridge_Skill_Sync_Result) {
	if !bridge_runtime_instance_id_safe(instance_id) || strings.trim_space(run_dir) == "" || strings.trim_space(state_dir) == "" {
		return {outcome = .Skipped, detail = "no run directory"}
	}
	state_path := skill_sync_state_path(state_dir, instance_id)
	raw, have := skill_sync_read_file(state_path)
	if !have do return {outcome = .Skipped, detail = SKILL_SYNC_NO_STATE}
	old, parsed := bridge_skill_sync_parse_state(raw, instance_id)
	if !parsed do return {outcome = .Skipped, detail = "the run predates live sync"}

	manifest_json, status := fetch(fetch_ctx, old.key, instance_id)
	switch status {
	case .Unchanged: return {outcome = .Unchanged}
	case .Failed:    return {outcome = .Failed, detail = "manifest fetch failed"}
	case .Changed:
	}
	defer delete(manifest_json)

	// Render the manifest's skills exactly as a launch would.
	files := make([dynamic]Bridge_Bootstrap_File)
	defer bridge_bootstrap_free_file_set(files)
	skipped := make([dynamic]Bridge_Skill_Skipped)
	defer bridge_bootstrap_free_skipped(skipped)
	{
		skills_array, _ := bridge_provider_json_extract_array(manifest_json, "skills")
		defer delete(skills_array)
		skill_objs := bridge_provider_json_top_level_objects(skills_array)
		defer bridge_bootstrap_free_object_slice(skill_objs)
		if res := bridge_bootstrap_append_skills(&files, &skipped, skill_objs, old.key.provider, cache); !res.ok {
			return {outcome = .Failed, detail = res.detail}
		}
	}
	new_key := old.key
	new_key.manifest_version = bridge_skill_sync_manifest_version(manifest_json, context.temp_allocator)

	sync.mutex_lock(&bridge_skill_sync_apply_mutex)
	defer sync.mutex_unlock(&bridge_skill_sync_apply_mutex)
	// A relaunch since the state was read owns the run dir now.
	cur_raw, still := skill_sync_read_file(state_path)
	if !still || cur_raw != raw do return {outcome = .Skipped, detail = "the instance was relaunched or synced meanwhile"}
	return skill_sync_apply_locked(instance_id, run_dir, state_path, &old, files[:], &skipped, new_key)
}

@(private = "file")
skill_sync_apply_locked :: proc(instance_id, run_dir, state_path: string, old: ^Bridge_Skill_Sync_State, files: []Bridge_Bootstrap_File, skipped: ^[dynamic]Bridge_Skill_Skipped, key: Bridge_Skill_Sync_Key) -> (r: Bridge_Skill_Sync_Result) {
	skill_root := bridge_skill_sync_skill_root(key.provider)
	if skill_root == "" do return {outcome = .Failed, detail = "no skills directory for the provider"}
	// The managed skill files of the current run. Only these may be replaced or
	// removed; entries outside the provider's skills directory are ignored.
	managed := make(map[string]bool, allocator = context.temp_allocator)
	for m in old.managed {
		if skill_sync_is_skill_kind(m.kind) && strings.has_prefix(m.path, skill_root) && bridge_bootstrap_relative_path_safe(m.path) do managed[m.path] = true
	}

	// A new skill whose path is taken by a file this bridge does not manage is
	// refused as a whole (reason invalid), never overwritten.
	refused := make(map[string]bool, allocator = context.temp_allocator)
	for f in files {
		if !skill_sync_is_skill_kind(f.kind) || f.relative_path in managed do continue
		if !skill_sync_path_free(run_dir, f.relative_path, f.content) do refused[f.skill_slug] = true
	}
	next := make([dynamic]Bridge_Bootstrap_File, context.temp_allocator)
	for m in old.managed do if !skill_sync_is_skill_kind(m.kind) {
		append(&next, Bridge_Bootstrap_File{relative_path = m.path, kind = m.kind})
	}
	desired := make(map[string]bool, allocator = context.temp_allocator)
	for f in files {
		if f.skill_slug in refused && f.skill_kind != .Builtin {
			if f.kind == "SKILL" && !skill_sync_skipped_has(skipped[:], f.skill_kind, f.skill_ref) && len(skipped) < contracts.SKILL_DELIVERY_ITEMS_MAX {
				fmt.eprintln("skills sync:", instance_id, f.relative_path, "refused: the path holds a file this bridge does not manage")
				append(skipped, Bridge_Skill_Skipped{kind = f.skill_kind, ref = strings.clone(f.skill_ref), revision = f.skill_revision, reason = .Invalid})
			}
			continue
		}
		desired[f.relative_path] = true
		append(&next, f)
	}

	// Writes first: on a failure nothing is removed and the state keeps the old
	// version, so the next sync retries the whole diff.
	for f in next {
		if !skill_sync_is_skill_kind(f.kind) do continue
		full, ok := bridge_bootstrap_run_dir_target(run_dir, f.relative_path)
		if !ok do return {outcome = .Failed, detail = "unsafe skill path"}
		same := skill_sync_content_is(full, f.content)
		delete(full)
		if same do continue
		if !skill_sync_write_file(run_dir, f) do return {outcome = .Failed, detail = fmt.tprintf("could not write %s", f.relative_path)}
		r.written += 1
	}
	for path in managed {
		if path in desired do continue
		if skill_sync_remove_file(run_dir, path, skill_root) do r.removed += 1
		else do fmt.eprintln("skills sync:", instance_id, "could not remove", path)
	}

	manifest := bridge_bootstrap_manifest_file(instance_id, next[:], skipped[:], key, old.run)
	defer { delete(manifest.file_id); delete(manifest.relative_path); delete(manifest.content) }
	if !skill_sync_write_file(run_dir, manifest) do return {outcome = .Failed, detail = "could not write the bootstrap manifest"}
	if !bridge_retry_atomic_write(state_path, transmute([]byte)manifest.content) {
		return {outcome = .Failed, detail = "could not record the sync state"}
	}

	cur, _ := bridge_skill_sync_parse_state(manifest.content, instance_id)
	r.outcome = .Applied
	if r.written == 0 && r.removed == 0 && cur.table == old.table do return
	// The delivered table changed: report it (§4.2 step 5, §5.4).
	if report, ok := bridge_skill_usage_report_from_manifest(manifest.content); ok {
		bridge_skill_usage_enqueue_delivery(report)
		r.reported = true
	}
	added := make([dynamic]string, context.temp_allocator)
	for f in next do if f.kind == "SKILL" && f.skill_kind != .Builtin && !(f.skill_slug in old.delivered) {
		append(&added, strings.clone(f.skill_slug, context.temp_allocator))
	}
	r.added = added[:]
	r.notice = bridge_skill_sync_notice(r.added, skill_root)
	return
}

// bridge_skill_sync_notice is the one short inbox notice for added skills
// (§4.2 step 3): a provider may have listed its skills at session start and
// will not rescan. "" when nothing was added; removal is silent.
bridge_skill_sync_notice :: proc(added: []string, skill_root: string) -> string {
	if len(added) == 0 do return ""
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "[skills] added: ")
	for slug, i in added {
		if i == BRIDGE_SKILL_SYNC_NOTICE_NAMES_MAX {
			fmt.sbprintf(&b, " and %d more", len(added) - i)
			break
		}
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, slug)
	}
	if len(added) == 1 {
		fmt.sbprintf(&b, ". Read %s%s/SKILL.md when it applies.", skill_root, added[0])
	} else {
		fmt.sbprintf(&b, ". Read %s<name>/SKILL.md when one applies.", skill_root)
	}
	return strings.to_string(b)
}
