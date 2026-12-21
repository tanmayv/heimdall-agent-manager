package main

// Skill usage capture (docs/plans/skills-catalog-and-usage.md §5).
//
// Every provider hook tool.start that reaches bridge_ext_ingest, and every ACP
// or codex app-server tool call from its first non-terminal update with a
// non-empty rawInput until a rule matches (acp_events_tool; ACP input is
// streamed, so its tool.start may still be empty), is matched against the instance's
// delivered skill table, read from heimdall-bootstrap-manifest.json in its run
// directory. A match becomes one Skill_Usage_Event holding ids, provider,
// signal kind and a time only: never tool input, paths, command text or
// content (§5.5). Events wait in a bounded in-memory queue and are posted with
// the instance delivery reports to SKILL_USAGE_PATH from a worker started by
// the Hub heartbeat loop.
//
// Rules (§5.2), first rule that matches wins:
//   R1 skill_tool   the tool's name, kind or title contains "skill" and its
//                   input's skill / name / command string is a delivered slug
//                   (Claude's Skill tool, and the ACP form of R1);
//   R2 file_read    a read-type tool whose file_path / path / filePath /
//                   absolute_path input, or ACP location, is a delivered
//                   <run_dir>/<skill_dir>/<slug>/SKILL.md;
//   R3 command_read a tool whose command / cmd / CommandLine input contains a delivered
//                   <skill_dir>/<slug>/SKILL.md.
//
// Lock: bridge_skill_usage_mutex is a leaf. No file or network I/O runs under
// it; the manifest is read and parsed before the lock is taken.

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

SKILL_USAGE_COALESCE_SECONDS :: 60
SKILL_USAGE_QUEUE_MAX :: 1024
SKILL_USAGE_FLUSH_INTERVAL_MS :: 10_000
// Instances whose delivered table is cached; the least recently used goes.
SKILL_USAGE_TABLES_MAX :: 256
// Instances with a delivery report waiting to be sent; the oldest goes.
SKILL_USAGE_REPORTS_MAX :: 64
SKILL_USAGE_MANIFEST_FILE :: "heimdall-bootstrap-manifest.json"
SKILL_USAGE_MANIFEST_MAX_BYTES :: 4 * 1024 * 1024
// The matcher never looks at more than this many ACP locations or paths.
SKILL_USAGE_PATHS_MAX :: 16

// One delivered skill of an instance. Strings are owned.
Bridge_Skill_Row :: struct {
	slug:     string,
	kind:     contracts.Skill_Kind,
	ref:      string,
	revision: i64,
	path:     string, // relative to the run dir: <skill_dir>/<slug>/SKILL.md
}

// An instance's delivered skill table plus its coalescing state.
Bridge_Skill_Table :: struct {
	instance_id:  string,
	run_dir:      string,
	run_count:    int,
	launched_at:  i64, // unix seconds, from the manifest
	mtime_ns:     i64,
	size:         i64,
	rows:         [dynamic]Bridge_Skill_Row,
	// "<kind>|<ref>" -> unix seconds of the last emitted event (the anchor).
	last_emit:    map[string]i64,
	used_ms:      i64,
}

Bridge_Skill_Match :: struct {
	row:    int,
	signal: contracts.Skill_Usage_Signal,
}

Bridge_Skill_Report_Entry :: struct {
	report:     contracts.Skill_Delivery_Report, // owned
	generation: u64,
}

bridge_skill_usage_mutex: sync.Mutex
bridge_skill_usage_tables: [dynamic]^Bridge_Skill_Table
bridge_skill_usage_queue: [dynamic]contracts.Skill_Usage_Event // owned strings, oldest first
bridge_skill_usage_reports: [dynamic]Bridge_Skill_Report_Entry
bridge_skill_usage_report_generation: u64
bridge_skill_usage_dropped: int // events dropped for queue capacity since start
bridge_skill_usage_last_flush_ms: i64
bridge_skill_usage_flushing: bool

// Everything in the queue and the caches outlives a request.
@(private = "file")
skill_usage_heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// ---------------------------------------------------------------- matching

// skill_usage_contains_ci: ASCII case-insensitive search for a lowercase
// needle, without allocating (it runs on every tool.start).
@(private = "file")
skill_usage_contains_ci :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 || len(haystack) < len(needle) do return false
	outer: for i in 0..=len(haystack) - len(needle) {
		for j in 0..<len(needle) {
			ch := haystack[i + j]
			if ch >= 'A' && ch <= 'Z' do ch += 'a' - 'A'
			if ch != needle[j] do continue outer
		}
		return true
	}
	return false
}

@(private = "file")
skill_usage_obj_string :: proc(obj: json.Object, key: string) -> string {
	if obj == nil do return ""
	s, _ := obj[key].(json.String)
	return string(s)
}

// skill_usage_clean_path normalizes a tool path for comparison; macOS reports
// /var/... and /private/var/... for the same file.
@(private = "file")
skill_usage_clean_path :: proc(path: string) -> string {
	p := strings.trim_space(path)
	if p == "" do return ""
	if strings.has_prefix(p, "file://") do p = p[len("file://"):]
	cleaned, _ := filepath.clean(p, context.temp_allocator)
	if strings.has_prefix(cleaned, "/private/") do cleaned = cleaned[len("/private"):]
	return cleaned
}

// skill_usage_slug_value maps an R1 input value to a slug: "/slug" (slash
// command form) and "ns:slug" (plugin-qualified form) name slug.
@(private = "file")
skill_usage_slug_value :: proc(value: string) -> string {
	v := strings.trim_space(value)
	v = strings.trim_prefix(v, "/")
	if i := strings.last_index_byte(v, ':'); i >= 0 do v = v[i + 1:]
	if sp := strings.index_any(v, " \t\n"); sp >= 0 do v = v[:sp]
	return v
}

@(private = "file")
skill_usage_add :: proc(out: ^[dynamic]Bridge_Skill_Match, row: int, signal: contracts.Skill_Usage_Signal) {
	for m in out do if m.row == row do return
	append(out, Bridge_Skill_Match{row = row, signal = signal})
}

// bridge_skill_usage_match applies R1-R3 to one tool object of a ham.ext.v1
// event ({name, kind?, title?, input, locations?}) and appends the matched
// rows of the first rule that matched. out is caller-owned.
bridge_skill_usage_match :: proc(tool: json.Object, run_dir: string, rows: []Bridge_Skill_Row, out: ^[dynamic]Bridge_Skill_Match) {
	if tool == nil || len(rows) == 0 do return
	name := skill_usage_obj_string(tool, "name")
	kind := skill_usage_obj_string(tool, "kind")
	title := skill_usage_obj_string(tool, "title")
	input, _ := tool["input"].(json.Object)

	// R1: the Skill tool (hooks) or a tool the ACP adapter names, kinds or
	// titles as a skill, whose input names a delivered slug.
	if skill_usage_contains_ci(name, "skill") || skill_usage_contains_ci(kind, "skill") || skill_usage_contains_ci(title, "skill") {
		for key in ([]string{"skill", "name", "command"}) {
			slug := skill_usage_slug_value(skill_usage_obj_string(input, key))
			if slug == "" do continue
			for row, i in rows do if row.slug == slug do skill_usage_add(out, i, .Skill_Tool)
		}
		if len(out) > 0 do return
	}

	// R2: a read-type tool on a delivered SKILL.md.
	lname := strings.to_lower(name, context.temp_allocator)
	lkind := strings.to_lower(kind, context.temp_allocator)
	writes := strings.contains(lname, "write") || strings.contains(lname, "edit") || lkind == "edit" || lkind == "delete" || lkind == "move"
	reads := strings.contains(lname, "read") || strings.contains(lname, "view") || lkind == "read"
	if reads && !writes {
		paths := make([dynamic]string, 0, 4, context.temp_allocator)
		for key in ([]string{"file_path", "path", "filePath", "absolute_path"}) {
			if p := skill_usage_obj_string(input, key); p != "" do append(&paths, p)
		}
		if locations, has := tool["locations"].(json.Array); has {
			for loc, i in locations {
				if i >= SKILL_USAGE_PATHS_MAX do break
				if s, is_string := loc.(json.String); is_string do append(&paths, string(s))
				else if o, is_obj := loc.(json.Object); is_obj do append(&paths, skill_usage_obj_string(o, "path"))
			}
		}
		base := skill_usage_clean_path(run_dir)
		for raw_path, n in paths {
			if n >= SKILL_USAGE_PATHS_MAX do break
			p := skill_usage_clean_path(raw_path)
			if p == "" do continue
			for row, i in rows {
				rel := skill_usage_clean_path(row.path)
				if p == rel || (base != "" && p == skill_usage_clean_path(strings.concatenate({base, "/", row.path}, context.temp_allocator))) {
					skill_usage_add(out, i, .File_Read)
				}
			}
		}
		if len(out) > 0 do return
	}

	// R3: a command that names a delivered SKILL.md. Antigravity's run_command
	// names it CommandLine (src/ctl/extension/antigravity.odin).
	for key in ([]string{"command", "cmd", "CommandLine", "command_line"}) {
		text: string
		switch v in input[key] {
		case json.String:
			text = string(v)
		case json.Array:
			b := strings.builder_make(context.temp_allocator)
			for part in v {
				if s, ok := part.(json.String); ok { strings.write_string(&b, string(s)); strings.write_byte(&b, ' ') }
			}
			text = strings.to_string(b)
		case json.Null, json.Integer, json.Float, json.Boolean, json.Object:
		}
		if text == "" do continue
		for row, i in rows do if row.path != "" && strings.contains(text, row.path) do skill_usage_add(out, i, .Command_Read)
	}
}

// ------------------------------------------------------- delivered table

// bridge_skill_usage_parse_manifest reads the delivered rows, run_count and
// launch time of one heimdall-bootstrap-manifest.json. Only delivered rows
// with an identity and a path can match; rows are heap-owned.
bridge_skill_usage_parse_manifest :: proc(raw: string) -> (rows: [dynamic]Bridge_Skill_Row, instance_id: string, run_count: int, launched_at: i64, ok: bool) {
	value, err := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None do return
	root, is_obj := value.(json.Object)
	if !is_obj do return
	instance_id = skill_usage_obj_string(root, "agent_instance_id")
	if n, has := root["run_count"].(json.Integer); has do run_count = int(n)
	if n, has := root["launched_at"].(json.Integer); has do launched_at = i64(n)
	skills, _ := root["skills"].(json.Array)
	rows = make([dynamic]Bridge_Skill_Row, allocator = skill_usage_heap())
	for item in skills {
		o, row_obj := item.(json.Object)
		if !row_obj do continue
		if skill_usage_obj_string(o, "status") != contracts.SKILL_DELIVERY_STATUS_WIRE[.Delivered] do continue
		kind, kind_ok := contracts.skill_kind_parse(skill_usage_obj_string(o, "skill_kind"))
		slug := skill_usage_obj_string(o, "slug")
		ref := skill_usage_obj_string(o, "skill_ref")
		path := skill_usage_obj_string(o, "path")
		if !kind_ok || slug == "" || ref == "" || path == "" do continue
		revision: i64
		if n, has := o["revision"].(json.Integer); has do revision = i64(n)
		append(&rows, Bridge_Skill_Row{
			slug = strings.clone(slug, skill_usage_heap()), kind = kind, ref = strings.clone(ref, skill_usage_heap()),
			revision = revision, path = strings.clone(path, skill_usage_heap()),
		})
		if len(rows) >= contracts.SKILL_DELIVERY_ITEMS_MAX * 2 do break
	}
	instance_id = strings.clone(instance_id, context.temp_allocator)
	ok = true
	return
}

@(private = "file")
skill_usage_rows_destroy :: proc(rows: ^[dynamic]Bridge_Skill_Row) {
	for r in rows {
		delete(r.slug, skill_usage_heap()); delete(r.ref, skill_usage_heap()); delete(r.path, skill_usage_heap())
	}
	delete(rows^)
	rows^ = nil
}

@(private = "file")
skill_usage_table_destroy :: proc(t: ^Bridge_Skill_Table) {
	context.allocator = skill_usage_heap()
	skill_usage_rows_destroy(&t.rows)
	for k in t.last_emit do delete(k)
	delete(t.last_emit)
	delete(t.instance_id)
	delete(t.run_dir)
	free(t)
}

@(private = "file")
skill_usage_table_find_locked :: proc(instance_id: string) -> (^Bridge_Skill_Table, int) {
	for t, i in bridge_skill_usage_tables do if t.instance_id == instance_id do return t, i
	return nil, -1
}

// bridge_skill_usage_forget drops an instance's cached table, so the next
// tool.start reads the manifest again (a new launch or a skill sync).
bridge_skill_usage_forget :: proc(instance_id: string) {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	if t, i := skill_usage_table_find_locked(instance_id); t != nil {
		ordered_remove(&bridge_skill_usage_tables, i)
		skill_usage_table_destroy(t)
	}
}

// skill_usage_table_refresh makes the cached table for instance_id current
// with the manifest on disk. Returns false when the instance has no readable
// manifest (nothing can match). Reads the file outside the lock.
@(private = "file")
skill_usage_table_refresh :: proc(instance_id, run_dir: string, now_ms: i64) -> bool {
	path := strings.concatenate({strings.trim_right(run_dir, "/"), "/", SKILL_USAGE_MANIFEST_FILE}, context.temp_allocator)
	info, serr := os.stat(path, context.temp_allocator)
	if serr != nil do return false
	mtime := time.to_unix_nanoseconds(info.modification_time)
	size := info.size

	sync.mutex_lock(&bridge_skill_usage_mutex)
	if t, _ := skill_usage_table_find_locked(instance_id); t != nil && t.mtime_ns == mtime && t.size == size && t.run_dir == run_dir {
		t.used_ms = now_ms
		sync.mutex_unlock(&bridge_skill_usage_mutex)
		return true
	}
	sync.mutex_unlock(&bridge_skill_usage_mutex)

	if size <= 0 || size > SKILL_USAGE_MANIFEST_MAX_BYTES do return false
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil do return false
	rows, manifest_instance, run_count, launched_at, ok := bridge_skill_usage_parse_manifest(string(data))
	if !ok || (manifest_instance != "" && manifest_instance != instance_id) {
		skill_usage_rows_destroy(&rows)
		return false
	}

	context.allocator = skill_usage_heap()
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	t, _ := skill_usage_table_find_locked(instance_id)
	if t == nil {
		if len(bridge_skill_usage_tables) >= SKILL_USAGE_TABLES_MAX {
			oldest := 0
			for c, i in bridge_skill_usage_tables do if c.used_ms < bridge_skill_usage_tables[oldest].used_ms do oldest = i
			skill_usage_table_destroy(bridge_skill_usage_tables[oldest])
			ordered_remove(&bridge_skill_usage_tables, oldest)
		}
		t = new(Bridge_Skill_Table)
		t.instance_id = strings.clone(instance_id)
		t.last_emit = make(map[string]i64)
		append(&bridge_skill_usage_tables, t)
	}
	// A new run starts a new coalescing window; a skill sync within the run
	// (same run_count, rewritten manifest) keeps it.
	if t.run_count != run_count || t.launched_at != launched_at {
		for k in t.last_emit do delete(k)
		clear(&t.last_emit)
	}
	skill_usage_rows_destroy(&t.rows)
	t.rows = rows
	delete(t.run_dir)
	t.run_dir = strings.clone(run_dir)
	t.run_count = run_count
	t.launched_at = launched_at
	t.mtime_ns = mtime
	t.size = size
	t.used_ms = now_ms
	return true
}

// ------------------------------------------------------------ observation

// bridge_skill_usage_event_id is the idempotency key of one event (§5.4):
// sha256 of instance|run|kind|ref|first_event_unix_seconds, hex. A run from
// an older Hub (run_count 0) is told apart by the manifest's launch time.
bridge_skill_usage_event_id :: proc(instance_id: string, run_count: int, launched_at: i64, kind: contracts.Skill_Kind, ref: string, first_unix: i64, allocator := context.allocator) -> string {
	run := fmt.tprintf("%d", run_count) if run_count > 0 else fmt.tprintf("0@%d", launched_at)
	key := strings.join({instance_id, run, contracts.SKILL_KIND_WIRE[kind], ref, fmt.tprintf("%d", first_unix)}, "|", context.temp_allocator)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]byte)key)
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.final(&ctx, digest[:])
	b := strings.builder_make(allocator)
	strings.write_string(&b, "sku_")
	for x in digest do fmt.sbprintf(&b, "%02x", x)
	return strings.to_string(b)
}

// skill_usage_enqueue_locked appends one event, dropping the oldest at
// capacity. Caller holds bridge_skill_usage_mutex; ev strings are cloned.
// log_dropped is the total dropped so far when a drop line is due (else 0);
// the caller logs it with skill_usage_log_dropped after unlocking.
@(private = "file")
skill_usage_enqueue_locked :: proc(ev: contracts.Skill_Usage_Event) -> (log_dropped: int) {
	context.allocator = skill_usage_heap()
	if len(bridge_skill_usage_queue) >= SKILL_USAGE_QUEUE_MAX {
		old := bridge_skill_usage_queue[0]
		skill_usage_event_destroy(&old)
		ordered_remove(&bridge_skill_usage_queue, 0)
		bridge_skill_usage_dropped += 1
		if bridge_skill_usage_dropped == 1 || bridge_skill_usage_dropped % 100 == 0 do log_dropped = bridge_skill_usage_dropped
	}
	append(&bridge_skill_usage_queue, contracts.Skill_Usage_Event{
		event_id = strings.clone(ev.event_id), instance_id = strings.clone(ev.instance_id),
		skill_kind = strings.clone(ev.skill_kind), skill_ref = strings.clone(ev.skill_ref),
		skill_revision = ev.skill_revision, provider = strings.clone(ev.provider),
		signal = strings.clone(ev.signal), occurred_at = strings.clone(ev.occurred_at),
	})
	return
}

// skill_usage_log_dropped writes the drop line; never under the leaf lock.
@(private = "file")
skill_usage_log_dropped :: proc(dropped: int) {
	if dropped > 0 do fmt.eprintfln("skill usage: queue full (%d); dropped %d oldest event(s) since start", SKILL_USAGE_QUEUE_MAX, dropped)
}

// bridge_skill_usage_enqueue_event queues one event (strings are cloned),
// dropping the oldest at capacity.
bridge_skill_usage_enqueue_event :: proc(ev: contracts.Skill_Usage_Event) {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	dropped := skill_usage_enqueue_locked(ev)
	sync.mutex_unlock(&bridge_skill_usage_mutex)
	skill_usage_log_dropped(dropped)
}

@(private = "file")
skill_usage_event_destroy :: proc(ev: ^contracts.Skill_Usage_Event) {
	context.allocator = skill_usage_heap()
	delete(ev.event_id); delete(ev.instance_id); delete(ev.skill_kind); delete(ev.skill_ref)
	delete(ev.provider); delete(ev.signal); delete(ev.occurred_at)
	ev^ = {}
}

// bridge_skill_usage_observe is the bridge_ext_ingest hook: it records a skill
// load for a provider hook tool.start event (never tool.end) of a delivered
// skill. ACP runtime events (ext_version acp-*) are skipped here: their
// tool.start often precedes the streamed input, so acp_events_tool matches
// them itself through bridge_skill_usage_observe_tool once the input arrives.
bridge_skill_usage_observe :: proc(rec: Bridge_Local_Agent_Token_Record, ev: contracts.Ext_Event, raw: string, now_ms: i64) -> int {
	if ev.kind != .Tool_Start || strings.has_prefix(ev.ext_version, ACP_EXT_VERSION_PREFIX) do return 0
	return bridge_skill_usage_observe_tool(rec, ev.provider, raw, now_ms)
}

// bridge_skill_usage_observe_tool matches one tool.start-shaped ham.ext.v1
// event (raw JSON with a tool object) of rec's instance; returns the number of
// events queued. matched, when given, is set when a rule matched a delivered
// skill, whether the load was queued or coalesced into an earlier event.
bridge_skill_usage_observe_tool :: proc(rec: Bridge_Local_Agent_Token_Record, provider, raw: string, now_ms: i64, matched: ^bool = nil) -> int {
	if rec.agent_instance_id == "" do return 0
	// Cheap pre-filter: every rule needs "skill" or "SKILL.md" in the event.
	if !strings.contains(raw, "SKILL.md") && !skill_usage_contains_ci(raw, "skill") do return 0
	run_dir := bridge_taskv2_lease_run_dir(rec)
	if run_dir == "" do return 0
	return bridge_skill_usage_observe_in(rec.agent_instance_id, rec.run_count, run_dir, provider, raw, now_ms, matched)
}

// bridge_skill_usage_observe_in is bridge_skill_usage_observe_tool with its
// inputs resolved: it returns the number of events queued.
bridge_skill_usage_observe_in :: proc(instance_id: string, rec_run_count: int, run_dir, provider, raw: string, now_ms: i64, matched: ^bool = nil) -> (queued: int) {
	value, err := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None do return 0
	root, _ := value.(json.Object)
	tool, has_tool := root["tool"].(json.Object)
	if !has_tool do return 0
	if !skill_usage_table_refresh(instance_id, run_dir, now_ms) do return 0

	now_s := now_ms / 1000
	occurred := bridge_format_rfc3339_utc_ms(now_s * 1000) // temp
	dropped := 0
	defer skill_usage_log_dropped(dropped) // runs after the unlock below
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	t, _ := skill_usage_table_find_locked(instance_id)
	if t == nil do return 0
	matches := make([dynamic]Bridge_Skill_Match, context.temp_allocator)
	bridge_skill_usage_match(tool, run_dir, t.rows[:], &matches)
	if matched != nil do matched^ = len(matches) > 0
	run_count := rec_run_count if rec_run_count > 0 else t.run_count
	for m in matches {
		row := t.rows[m.row]
		key := fmt.tprintf("%s|%s", contracts.SKILL_KIND_WIRE[row.kind], row.ref)
		// The window is anchored on the last emitted event, not on a clock
		// bucket: a Skill call at 59 s and its Read at 61 s are one load.
		if last, seen := t.last_emit[key]; seen && now_s - last < SKILL_USAGE_COALESCE_SECONDS do continue
		if _, seen := t.last_emit[key]; seen {
			t.last_emit[key] = now_s
		} else {
			t.last_emit[strings.clone(key, skill_usage_heap())] = now_s
		}
		id := bridge_skill_usage_event_id(instance_id, run_count, t.launched_at, row.kind, row.ref, now_s, context.temp_allocator)
		revision := row.revision if row.kind == .Catalog else 0
		if n := skill_usage_enqueue_locked({
			event_id = id, instance_id = instance_id, skill_kind = contracts.SKILL_KIND_WIRE[row.kind], skill_ref = row.ref,
			skill_revision = revision, provider = provider, signal = contracts.SKILL_USAGE_SIGNAL_WIRE[m.signal], occurred_at = occurred,
		}); n > 0 do dropped = n
		queued += 1
	}
	return
}

// --------------------------------------------------------------- delivery

// bridge_skill_usage_report_from_manifest builds an instance's delivery report
// (its full delivered table, skipped skills included) from the manifest JSON
// the launch wrote. Strings are temp-allocated. Items without an identity
// (a skill whose name was still sealed) cannot be reported and are left out.
bridge_skill_usage_report_from_manifest :: proc(raw: string) -> (report: contracts.Skill_Delivery_Report, ok: bool) {
	value, err := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != .None do return
	root, is_obj := value.(json.Object)
	if !is_obj do return
	report.instance_id = skill_usage_obj_string(root, "agent_instance_id")
	if report.instance_id == "" do return
	if n, has := root["run_count"].(json.Integer); has do report.run_count = i64(n)
	skills, _ := root["skills"].(json.Array)
	items := make([dynamic]contracts.Skill_Delivery_Item, context.temp_allocator)
	for item in skills {
		if len(items) >= contracts.SKILL_DELIVERY_ITEMS_MAX do break
		o, row_obj := item.(json.Object)
		if !row_obj do continue
		ref := skill_usage_obj_string(o, "skill_ref")
		if ref == "" do continue
		revision: i64
		if n, has := o["revision"].(json.Integer); has do revision = i64(n)
		append(&items, contracts.Skill_Delivery_Item{
			skill_kind = skill_usage_obj_string(o, "skill_kind"), skill_ref = ref, revision = revision,
			status = skill_usage_obj_string(o, "status"), reason = skill_usage_obj_string(o, "reason"),
		})
	}
	report.items = items[:]
	ok = true
	return
}

// bridge_skill_usage_enqueue_delivery queues an instance's delivery report,
// replacing one not yet sent for the same instance (the table is state, so
// only the latest matters). Called after each materialization or sync.
bridge_skill_usage_enqueue_delivery :: proc(report: contracts.Skill_Delivery_Report) {
	if report.instance_id == "" do return
	context.allocator = skill_usage_heap()
	dropped_report := false
	defer if dropped_report do fmt.eprintln("skill usage: delivery report queue full; dropped the oldest report") // after the unlock
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	for e, i in bridge_skill_usage_reports {
		if e.report.instance_id != report.instance_id do continue
		entry := e
		skill_usage_report_destroy(&entry.report)
		ordered_remove(&bridge_skill_usage_reports, i)
		break
	}
	if len(bridge_skill_usage_reports) >= SKILL_USAGE_REPORTS_MAX {
		old := bridge_skill_usage_reports[0]
		skill_usage_report_destroy(&old.report)
		ordered_remove(&bridge_skill_usage_reports, 0)
		dropped_report = true
	}
	items := make([]contracts.Skill_Delivery_Item, min(len(report.items), contracts.SKILL_DELIVERY_ITEMS_MAX))
	for &it, i in items {
		src := report.items[i]
		it = {skill_kind = strings.clone(src.skill_kind), skill_ref = strings.clone(src.skill_ref), revision = src.revision,
			status = strings.clone(src.status), reason = strings.clone(src.reason)}
	}
	bridge_skill_usage_report_generation += 1
	append(&bridge_skill_usage_reports, Bridge_Skill_Report_Entry{
		report = {instance_id = strings.clone(report.instance_id), run_count = report.run_count, items = items},
		generation = bridge_skill_usage_report_generation,
	})
}

@(private = "file")
skill_usage_report_destroy :: proc(r: ^contracts.Skill_Delivery_Report) {
	context.allocator = skill_usage_heap()
	for it in r.items {
		delete(it.skill_kind); delete(it.skill_ref); delete(it.status); delete(it.reason)
	}
	delete(r.items)
	delete(r.instance_id)
	r^ = {}
}

// bridge_skill_usage_note_launch is called with a launch's finished file set:
// it queues the instance's delivery report and drops its cached table so the
// first tool.start of the new run reads the new manifest.
bridge_skill_usage_note_launch :: proc(instance_id: string, files: []Bridge_Bootstrap_File) {
	bridge_skill_usage_forget(instance_id)
	for f in files {
		if f.kind != "MANIFEST" do continue
		if report, ok := bridge_skill_usage_report_from_manifest(f.content); ok do bridge_skill_usage_enqueue_delivery(report)
		return
	}
}

// ------------------------------------------------------------------ flush

// After a retryable failure the next flush waits SKILL_USAGE_FLUSH_INTERVAL_MS
// doubled per consecutive failure, up to this cap.
SKILL_USAGE_BACKOFF_MAX_MS :: 5 * 60 * 1000

bridge_skill_usage_failures: int // consecutive retryable flush failures
bridge_skill_usage_retry_at_ms: i64 // no flush before this time (0 = none)

// bridge_skill_usage_flush_due decides (and records) whether a flush starts
// now: every SKILL_USAGE_FLUSH_INTERVAL_MS, or at once when a full batch waits
// and the last flush did not fail. After a retryable failure nothing is sent
// before the backoff ends, so a Hub answering 429/5xx is not hammered.
bridge_skill_usage_flush_due :: proc(now_ms: i64) -> bool {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	if len(bridge_skill_usage_queue) + len(bridge_skill_usage_reports) == 0 do return false
	if now_ms < bridge_skill_usage_retry_at_ms do return false
	full := len(bridge_skill_usage_queue) >= contracts.SKILL_USAGE_BATCH_MAX && bridge_skill_usage_failures == 0
	due := now_ms - bridge_skill_usage_last_flush_ms >= SKILL_USAGE_FLUSH_INTERVAL_MS
	if !(due || full) do return false
	bridge_skill_usage_last_flush_ms = now_ms
	return true
}

// bridge_skill_usage_note_outcome records a flush result: a retryable failure
// starts or doubles the backoff; a sent or dropped batch clears it.
bridge_skill_usage_note_outcome :: proc(outcome: Bridge_Skill_Flush_Outcome, now_ms: i64) {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	switch outcome {
	case .Retry:
		bridge_skill_usage_failures += 1
		delay := i64(SKILL_USAGE_FLUSH_INTERVAL_MS) << uint(min(bridge_skill_usage_failures - 1, 8))
		bridge_skill_usage_retry_at_ms = now_ms + min(delay, SKILL_USAGE_BACKOFF_MAX_MS)
	case .Sent, .Dropped:
		bridge_skill_usage_failures = 0
		bridge_skill_usage_retry_at_ms = 0
	case .Nothing:
	}
}

// bridge_skill_usage_tick runs on the Hub heartbeat loop and starts a flush
// worker when bridge_skill_usage_flush_due says so; HTTP never runs on the
// socket thread.
bridge_skill_usage_tick :: proc(now_ms: i64) {
	if bridge_hub_is_enroll_only_runtime() do return
	if !bridge_skill_usage_flush_due(now_ms) do return
	if _, ok := sync.atomic_compare_exchange_strong(&bridge_skill_usage_flushing, false, true); !ok do return
	context.allocator = skill_usage_heap()
	if thread.create_and_start(bridge_skill_usage_worker, self_cleanup = true) == nil {
		sync.atomic_store(&bridge_skill_usage_flushing, false)
	}
}

bridge_skill_usage_worker :: proc() {
	context.allocator = skill_usage_heap()
	defer sync.atomic_store(&bridge_skill_usage_flushing, false)
	defer free_all(context.temp_allocator)
	credential := bridge_credential_snapshot()
	defer delete(credential)
	// No credential yet (renewal, enrollment): back off like a refused batch.
	outcome := bridge_skill_usage_flush(credential) if credential != "" else Bridge_Skill_Flush_Outcome.Retry
	bridge_skill_usage_note_outcome(outcome, bridge_runtime_now_ms())
}

Bridge_Skill_Flush_Outcome :: enum { Nothing, Sent, Dropped, Retry }

// skill_usage_flush_retryable: a batch is kept for a later flush on a
// transport error, 401/403 (credential renewal), 408, 429 and any 5xx. Other
// 4xx mean the Hub will never accept it; it is dropped so it cannot wedge the
// queue.
@(private = "file")
skill_usage_flush_retryable :: proc(err: httpc.Error, status: int) -> bool {
	if err != .None do return true
	return status == 401 || status == 403 || status == 408 || status == 429 || status >= 500
}

// bridge_skill_usage_flush posts one batch (at most SKILL_USAGE_BATCH_MAX
// events and SKILL_DELIVERY_REPORTS_MAX reports, oldest first). Sent entries
// leave the queue only after the Hub answered; a retried batch carries the
// same event ids, so the Hub's UNIQUE(event_id) makes it harmless.
bridge_skill_usage_flush :: proc(credential: string, fetch: Bridge_Hub_Fetch = bridge_hub_http_send, hub_url := "") -> Bridge_Skill_Flush_Outcome {
	batch: contracts.Skill_Usage_Batch
	generations := make([dynamic]u64, context.temp_allocator)
	{
		sync.mutex_lock(&bridge_skill_usage_mutex)
		defer sync.mutex_unlock(&bridge_skill_usage_mutex)
		n := min(len(bridge_skill_usage_queue), contracts.SKILL_USAGE_BATCH_MAX)
		events := make([]contracts.Skill_Usage_Event, n, context.temp_allocator)
		for &e, i in events {
			src := bridge_skill_usage_queue[i]
			e = src
			e.event_id = strings.clone(src.event_id, context.temp_allocator)
			e.instance_id = strings.clone(src.instance_id, context.temp_allocator)
			e.skill_kind = strings.clone(src.skill_kind, context.temp_allocator)
			e.skill_ref = strings.clone(src.skill_ref, context.temp_allocator)
			e.provider = strings.clone(src.provider, context.temp_allocator)
			e.signal = strings.clone(src.signal, context.temp_allocator)
			e.occurred_at = strings.clone(src.occurred_at, context.temp_allocator)
		}
		r := min(len(bridge_skill_usage_reports), contracts.SKILL_DELIVERY_REPORTS_MAX)
		reports := make([]contracts.Skill_Delivery_Report, r, context.temp_allocator)
		for &rep, i in reports {
			src := bridge_skill_usage_reports[i]
			rep.instance_id = strings.clone(src.report.instance_id, context.temp_allocator)
			rep.run_count = src.report.run_count
			rep.items = make([]contracts.Skill_Delivery_Item, len(src.report.items), context.temp_allocator)
			for &it, j in rep.items {
				s := src.report.items[j]
				it = {skill_kind = strings.clone(s.skill_kind, context.temp_allocator), skill_ref = strings.clone(s.skill_ref, context.temp_allocator),
					revision = s.revision, status = strings.clone(s.status, context.temp_allocator), reason = strings.clone(s.reason, context.temp_allocator)}
			}
			append(&generations, src.generation)
		}
		batch = {events = events, deliveries = reports}
	}
	if len(batch.events) == 0 && len(batch.deliveries) == 0 do return .Nothing

	resp, http_err := fetch({
		method = .POST, url = bridge_hub_url(hub_url), path = {"api", "v1", "bridge", "skill-usage"},
		headers = {httpc.bearer(credential)}, body = httpc.json_body(batch),
		timeout_ms = 5_000, connect_timeout_ms = 2_000, stall_timeout_ms = 5_000,
	})
	defer httpc.response_destroy(&resp)
	status := resp.status
	ok := http_err == .None && status >= 200 && status < 300
	if !ok && skill_usage_flush_retryable(http_err, status) do return .Retry
	if !ok do fmt.eprintfln("skill usage: Hub refused a batch of %d event(s) and %d report(s) (HTTP %d); dropped", len(batch.events), len(batch.deliveries), status)

	sent := make(map[string]bool, len(batch.events), context.temp_allocator)
	for e in batch.events do sent[e.event_id] = true
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	// The queue may have dropped its oldest entries meanwhile: remove by id.
	kept := 0
	for i in 0..<len(bridge_skill_usage_queue) {
		e := bridge_skill_usage_queue[i]
		if e.event_id in sent {
			skill_usage_event_destroy(&e)
			continue
		}
		bridge_skill_usage_queue[kept] = e
		kept += 1
	}
	resize(&bridge_skill_usage_queue, kept)
	// A report replaced since it was copied has a new generation and stays.
	for i := len(bridge_skill_usage_reports) - 1; i >= 0; i -= 1 {
		for g in generations do if bridge_skill_usage_reports[i].generation == g {
			entry := bridge_skill_usage_reports[i]
			skill_usage_report_destroy(&entry.report)
			ordered_remove(&bridge_skill_usage_reports, i)
			break
		}
	}
	return .Sent if ok else .Dropped
}

// bridge_skill_usage_reset clears every queue and cache (tests).
bridge_skill_usage_reset :: proc() {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	for t in bridge_skill_usage_tables do skill_usage_table_destroy(t)
	delete(bridge_skill_usage_tables)
	bridge_skill_usage_tables = nil
	for &e in bridge_skill_usage_queue do skill_usage_event_destroy(&e)
	delete(bridge_skill_usage_queue)
	bridge_skill_usage_queue = nil
	for &r in bridge_skill_usage_reports do skill_usage_report_destroy(&r.report)
	delete(bridge_skill_usage_reports)
	bridge_skill_usage_reports = nil
	bridge_skill_usage_dropped = 0
	bridge_skill_usage_last_flush_ms = 0
	bridge_skill_usage_failures = 0
	bridge_skill_usage_retry_at_ms = 0
}
