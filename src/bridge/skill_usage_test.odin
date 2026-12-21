package main

// Skill usage capture tests (plan §5, ticket T6). Fixtures live under
// src/ctl/extension/testdata; {{RUN_DIR}} stands for the instance run dir.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import ext "odin_test:ctl/extension"
import httpc "odin_test:lib/httpc"

// Serializes every test that touches the skill usage queues and caches
// (skill_usage_test.odin and the live skill sync tests in skill_sync_test.odin).
su_test_mu: sync.Mutex

SU_FIXTURE_CLAUDE_SKILL :: #load("../ctl/extension/testdata/claude/pre_tool_use_skill.json", string)
SU_FIXTURE_CLAUDE_SKILL_END :: #load("../ctl/extension/testdata/claude/post_tool_use_skill.json", string)
SU_FIXTURE_CLAUDE_READ :: #load("../ctl/extension/testdata/claude/pre_tool_use_read_skill_md.json", string)
SU_FIXTURE_CODEX_SHELL :: #load("../ctl/extension/testdata/codex/pre_tool_use_shell_read_skill_md.json", string)
SU_FIXTURE_CODEX_CLIPPED :: #load("../ctl/extension/testdata/codex/pre_tool_use_skill_md_past_clip.json", string)
SU_FIXTURE_ACP_NAMED :: #load("../ctl/extension/testdata/acp/tool_call_skill_named.json", string)
SU_FIXTURE_ACP_UNNAMED :: #load("../ctl/extension/testdata/acp/tool_call_skill_unnamed.json", string)
SU_FIXTURE_ACP_READ :: #load("../ctl/extension/testdata/acp/tool_call_read_skill_md.json", string)
SU_FIXTURE_CODEX_APP_SERVER :: #load("../ctl/extension/testdata/acp/codex_command_execution_skill_md.json", string)
// claude-agent-acp 0.108.0 streamed tool calls (T6b): a tool_call with
// rawInput {}, partial tool_call_updates, then the completion.
SU_FIXTURE_ACP_STREAM_SKILL :: #load("../ctl/extension/testdata/acp/claude_streamed_skill.json", string)
SU_FIXTURE_ACP_STREAM_READ :: #load("../ctl/extension/testdata/acp/claude_streamed_read_skill_md.json", string)
SU_FIXTURE_ACP_STREAM_BASH :: #load("../ctl/extension/testdata/acp/claude_streamed_bash_skill_md.json", string)

@(private = "file")
su_root :: proc(name: string) -> string {
	return fmt.tprintf("%s/.cache/heimdall-tests/t6-skill-usage-%s-%d", os.get_env("HOME", context.temp_allocator), name, time.tick_now()._nsec)
}

// su_write_manifest writes a T4-shaped heimdall-bootstrap-manifest.json for
// one provider: a built-in, a catalog skill (rev 3), a memory skill and a
// skipped catalog skill.
@(private = "file")
su_write_manifest :: proc(t: ^testing.T, run_dir, instance_id, skill_dir: string, run_count: int, launched_at: i64 = 1_700_000_000) {
	testing.expect(t, bridge_make_directory_all(run_dir) == nil)
	manifest := fmt.tprintf(`{{"agent_instance_id":"%s","managed_files":[],"run_count":%d,"launched_at":%d,"skills":[`+
		`{{"slug":"ham-ctl-reference","skill_kind":"builtin","skill_ref":"ham-ctl-reference","revision":0,"status":"delivered","reason":"","path":"%s/ham-ctl-reference/SKILL.md"}},`+
		`{{"slug":"deploy-notes","skill_kind":"catalog","skill_ref":"skl_deploy","revision":3,"status":"delivered","reason":"","path":"%s/deploy-notes/SKILL.md"}},`+
		`{{"slug":"mem-18aa","skill_kind":"memory","skill_ref":"mem_18aa","revision":0,"status":"delivered","reason":"","path":"%s/mem-18aa/SKILL.md"}},`+
		`{{"slug":"","skill_kind":"catalog","skill_ref":"skl_locked","revision":2,"status":"skipped","reason":"vault_locked","path":""}}]}}`,
		instance_id, run_count, launched_at, skill_dir, skill_dir, skill_dir)
	_ = os.write_entire_file(strings.concatenate({run_dir, "/heimdall-bootstrap-manifest.json"}, context.temp_allocator), manifest)
}

// su_hook_event maps one native hook fixture with a provider adapter and
// returns its single ham.ext.v1 event (raw JSON) and parsed form.
@(private = "file")
su_hook_event :: proc(t: ^testing.T, provider, fixture, run_dir: string) -> (raw: string, ev: contracts.Ext_Event) {
	native, _ := strings.replace_all(fixture, "{{RUN_DIR}}", run_dir, context.temp_allocator)
	mapped: ext.Hook_Mapped
	err: ext.Hook_Error
	if provider == "claude" do mapped, err = ext.claude_map_hook(native, "2026-12-21T10:00:00Z")
	else do mapped, err = ext.codex_map_hook(native, "2026-12-21T10:00:00Z")
	testing.expect_value(t, err, ext.Hook_Error.None)
	if len(mapped.events) == 0 do return
	raw = strings.clone(mapped.events[0], context.temp_allocator)
	perr: contracts.Ext_Error
	ev, perr = contracts.ext_parse_event(raw)
	testing.expect_value(t, perr, contracts.Ext_Error.None)
	return
}

// su_acp_event builds the tool.start event the ACP runtime emits for one
// session/update tool_call fixture (acp_events_native_tool is the runtime's
// own tool object builder).
@(private = "file")
su_acp_event :: proc(fixture, run_dir, provider: string) -> string {
	native, _ := strings.replace_all(fixture, "{{RUN_DIR}}", run_dir, context.temp_allocator)
	value, _ := json.parse_string(native, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	update, _ := value.(json.Object)
	input := ""
	if raw_input, has := update["rawInput"].(json.Object); has {
		bytes, _ := json.marshal(raw_input, allocator = context.temp_allocator)
		input = string(bytes)
	}
	str :: proc(o: json.Object, k: string) -> string { s, _ := o[k].(json.String); return string(s) }
	tool := acp_events_native_tool(str(update, "toolCallId"), str(update, "name"), str(update, "kind"), str(update, "title"), input, update)
	obj := make(json.Object, allocator = context.temp_allocator)
	obj["schema"] = json.String(contracts.EXT_SCHEMA_V1); obj["provider"] = json.String(provider)
	obj["event"] = json.String("tool.start"); obj["tool"] = tool
	bytes, _ := json.marshal(obj, allocator = context.temp_allocator)
	return string(bytes)
}

@(private = "file")
su_queue_snapshot :: proc(instance_id: string) -> []contracts.Skill_Usage_Event {
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	out := make([dynamic]contracts.Skill_Usage_Event, context.temp_allocator)
	for e in bridge_skill_usage_queue do if e.instance_id == instance_id {
		c := e
		c.event_id = strings.clone(e.event_id, context.temp_allocator); c.skill_kind = strings.clone(e.skill_kind, context.temp_allocator)
		c.skill_ref = strings.clone(e.skill_ref, context.temp_allocator); c.signal = strings.clone(e.signal, context.temp_allocator)
		c.provider = strings.clone(e.provider, context.temp_allocator); c.occurred_at = strings.clone(e.occurred_at, context.temp_allocator)
		append(&out, c)
	}
	return out[:]
}

@(test)
test_skill_usage_rules_fire_on_fixtures :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	root := su_root("rules"); defer os.remove_all(root)
	now := i64(1_800_000_000_000)

	Case :: struct { name, provider, instance, skill_dir: string, raw: string, ending: bool, signal: string, ref: string, revision: i64 }
	cases := make([dynamic]Case, context.temp_allocator)
	claude_dir := strings.concatenate({root, "/claude"}, context.temp_allocator)
	codex_dir := strings.concatenate({root, "/codex"}, context.temp_allocator)
	acp_dir := strings.concatenate({root, "/acp"}, context.temp_allocator)
	su_write_manifest(t, claude_dir, "inst_su_claude", ".claude/skills", 7)
	su_write_manifest(t, codex_dir, "inst_su_codex", ".codex/skills", 4)
	su_write_manifest(t, acp_dir, "inst_su_acp", ".claude/skills", 2)

	raw, ev := su_hook_event(t, "claude", SU_FIXTURE_CLAUDE_SKILL, claude_dir)
	testing.expect_value(t, ev.kind, contracts.Ext_Event_Kind.Tool_Start)
	contracts.ext_event_destroy(&ev)
	append(&cases, Case{"R1 claude Skill tool", "claude", "inst_su_claude", claude_dir, raw, false, "skill_tool", "skl_deploy", 3})
	raw, ev = su_hook_event(t, "claude", SU_FIXTURE_CLAUDE_SKILL_END, claude_dir)
	testing.expect_value(t, ev.kind, contracts.Ext_Event_Kind.Tool_End)
	contracts.ext_event_destroy(&ev)
	append(&cases, Case{"tool.end never counts", "claude", "inst_su_claude", claude_dir, raw, true, "", "", 0})
	raw, ev = su_hook_event(t, "claude", SU_FIXTURE_CLAUDE_READ, claude_dir)
	contracts.ext_event_destroy(&ev)
	append(&cases, Case{"R2 claude Read of SKILL.md", "claude", "inst_su_claude", claude_dir, raw, false, "file_read", "skl_deploy", 3})
	raw, ev = su_hook_event(t, "codex", SU_FIXTURE_CODEX_SHELL, codex_dir)
	contracts.ext_event_destroy(&ev)
	append(&cases, Case{"R3 codex shell read", "codex", "inst_su_codex", codex_dir, raw, false, "command_read", "skl_deploy", 3})
	raw, ev = su_hook_event(t, "codex", SU_FIXTURE_CODEX_CLIPPED, codex_dir)
	contracts.ext_event_destroy(&ev)
	append(&cases, Case{"R3 path past the 4,096-byte clip is a miss", "codex", "inst_su_codex", codex_dir, raw, false, "", "", 0})
	append(&cases, Case{"R1 ACP tool_call with a name", "claude", "inst_su_acp", acp_dir, su_acp_event(SU_FIXTURE_ACP_NAMED, acp_dir, "claude"), false, "skill_tool", "skl_deploy", 3})
	append(&cases, Case{"R1 ACP form, tool_call without a name", "claude", "inst_su_acp", acp_dir, su_acp_event(SU_FIXTURE_ACP_UNNAMED, acp_dir, "claude"), false, "skill_tool", "skl_deploy", 3})
	append(&cases, Case{"R2 ACP read location", "claude", "inst_su_acp", acp_dir, su_acp_event(SU_FIXTURE_ACP_READ, acp_dir, "claude"), false, "file_read", "skl_deploy", 3})
	append(&cases, Case{"R3 codex app-server commandExecution", "codex", "inst_su_codex", codex_dir, su_acp_event(SU_FIXTURE_CODEX_APP_SERVER, codex_dir, "codex"), false, "command_read", "skl_deploy", 3})

	for c, i in cases {
		// Each case is a new run second far from the last, so nothing coalesces.
		at := now + i64(i) * 1_000_000
		parsed, perr := contracts.ext_parse_event(c.raw)
		testing.expectf(t, perr == .None, "%s: parse %v", c.name, perr)
		rec := Bridge_Local_Agent_Token_Record{agent_instance_id = c.instance, run_count = 9, role = .Agent}
		before := len(su_queue_snapshot(c.instance))
		got := 0
		if parsed.kind == .Tool_Start {
			got = bridge_skill_usage_observe_in(c.instance, rec.run_count, c.skill_dir, c.provider, c.raw, at)
		} else {
			// The ingest hook itself refuses anything but tool.start.
			got = bridge_skill_usage_observe(rec, parsed, c.raw, at)
		}
		contracts.ext_event_destroy(&parsed)
		if c.signal == "" {
			testing.expectf(t, got == 0, "%s: expected no event, got %d", c.name, got)
			continue
		}
		testing.expectf(t, got == 1, "%s: expected one event, got %d", c.name, got)
		q := su_queue_snapshot(c.instance)
		if len(q) != before + 1 { testing.expectf(t, false, "%s: queue %d -> %d", c.name, before, len(q)); continue }
		e := q[len(q) - 1]
		testing.expectf(t, e.signal == c.signal, "%s: signal %q", c.name, e.signal)
		testing.expectf(t, e.skill_kind == "catalog" && e.skill_ref == c.ref && e.skill_revision == c.revision, "%s: %s/%s rev %d", c.name, e.skill_kind, e.skill_ref, e.skill_revision)
		testing.expectf(t, e.provider == c.provider, "%s: provider %q", c.name, e.provider)
		// Events hold ids only: never paths, commands or input.
		testing.expectf(t, !strings.contains(e.event_id, "SKILL") && strings.has_prefix(e.event_id, "sku_"), "%s: id %q", c.name, e.event_id)
	}

	// Built-in and memory skills are recorded with revision 0 and their own kind.
	builtin_raw := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Skill","use_id":"b1","input":{"skill":"ham-ctl-reference"}}}`
	testing.expect_value(t, bridge_skill_usage_observe_in("inst_su_claude", 9, claude_dir, "claude", builtin_raw, now + 50_000_000), 1)
	mem_raw := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Bash","use_id":"m1","input":{"command":"cat .claude/skills/mem-18aa/SKILL.md"}}}`
	testing.expect_value(t, bridge_skill_usage_observe_in("inst_su_claude", 9, claude_dir, "claude", mem_raw, now + 50_000_000), 1)
	q := su_queue_snapshot("inst_su_claude")
	testing.expect(t, len(q) >= 2)
	if len(q) >= 2 {
		testing.expect(t, q[len(q)-2].skill_kind == "builtin" && q[len(q)-2].skill_ref == "ham-ctl-reference" && q[len(q)-2].skill_revision == 0)
		testing.expect(t, q[len(q)-1].skill_kind == "memory" && q[len(q)-1].skill_ref == "mem_18aa" && q[len(q)-1].signal == "command_read")
	}
	// A skill that is not in the delivered table (skipped, or the user's own) never matches.
	other := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Skill","use_id":"o1","input":{"skill":"not-delivered"}}}`
	testing.expect_value(t, bridge_skill_usage_observe_in("inst_su_claude", 9, claude_dir, "claude", other, now + 90_000_000), 0)
	// Antigravity's run_command (ACP and hooks) carries CommandLine.
	agy := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"run_command","use_id":"a1","input":{"CommandLine":"head -n 3 .claude/skills/deploy-notes/SKILL.md","Cwd":"/x"}}}`
	testing.expect_value(t, bridge_skill_usage_observe_in("inst_su_claude", 9, claude_dir, "antigravity", agy, now + 93_000_000), 1)
	// A write to SKILL.md is not a read.
	write := strings.concatenate({`{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Write","use_id":"w1","input":{"file_path":"`, claude_dir, `/.claude/skills/deploy-notes/SKILL.md"}}}`}, context.temp_allocator)
	testing.expect_value(t, bridge_skill_usage_observe_in("inst_su_claude", 9, claude_dir, "claude", write, now + 95_000_000), 0)
}

@(test)
test_skill_usage_ingest_hook_records_tool_start_only :: proc(t: ^testing.T) {
	// bridge_config is shared by every bridge test: change it only under the
	// config mutex, and point it at heap memory that outlives this test's
	// temp allocator (other code may read it until the config is restored).
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	root := strings.clone(su_root("ingest"), runtime.heap_allocator())
	defer delete(root, runtime.heap_allocator())
	defer os.remove_all(root)
	saved_config := bridge_config
	bridge_config.local_endpoint_run_dir = root
	defer bridge_config = saved_config
	id := "inst_su_ingest"
	run_dir := bridge_runtime_default_run_dir(id); defer delete(run_dir)
	su_write_manifest(t, run_dir, id, ".claude/skills", 3)
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = id, instance_token = "fixture-su", run_count = 3, role = .Agent}
	for fixture in ([]string{SU_FIXTURE_CLAUDE_SKILL, SU_FIXTURE_CLAUDE_SKILL_END}) {
		native, _ := strings.replace_all(fixture, "{{RUN_DIR}}", run_dir, context.temp_allocator)
		mapped, err := ext.claude_map_hook(native, "2026-12-21T10:00:00Z")
		testing.expect_value(t, err, ext.Hook_Error.None)
		res := bridge_ext_ingest(rec, ext.event_params(mapped.events[:]), bridge_runtime_now_ms())
		bridge_ext_ingest_result_destroy(&res)
	}
	q := su_queue_snapshot(id)
	testing.expect_value(t, len(q), 1)
	if len(q) == 1 do testing.expect(t, q[0].signal == "skill_tool" && q[0].skill_ref == "skl_deploy")
}

@(test)
test_skill_usage_coalescing_ids_and_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	root := su_root("coalesce"); defer os.remove_all(root)
	id := "inst_su_coalesce"
	su_write_manifest(t, root, id, ".claude/skills", 7)
	skill := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Skill","use_id":"s1","input":{"skill":"deploy-notes"}}}`
	read := strings.concatenate({`{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Read","use_id":"r1","input":{"file_path":"`, root, `/.claude/skills/deploy-notes/SKILL.md"}}}`}, context.temp_allocator)
	// Anchored on the first event: a Skill call at second 59 of a minute and
	// its Read at second 61 are one load; 61 s after the first is a second one.
	first := i64(1_800_000_059)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", skill, first * 1000), 1)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", read, (first + 2) * 1000), 0)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", read, (first + 59) * 1000 + 999), 0)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", read, (first + 61) * 1000), 1)
	q := su_queue_snapshot(id)
	testing.expect_value(t, len(q), 2)
	if len(q) != 2 do return
	want0 := bridge_skill_usage_event_id(id, 7, 1_700_000_000, .Catalog, "skl_deploy", first, context.temp_allocator)
	want1 := bridge_skill_usage_event_id(id, 7, 1_700_000_000, .Catalog, "skl_deploy", first + 61, context.temp_allocator)
	testing.expect_value(t, q[0].event_id, want0)
	testing.expect_value(t, q[1].event_id, want1)
	testing.expect(t, q[0].event_id != q[1].event_id)
	testing.expect_value(t, q[0].occurred_at, "2027-01-15T08:00:59Z")

	// Bridge restart with a surviving PTY host: the coalescing times are lost,
	// the run (token record run_count) is not. The worst case is one extra
	// event with a new id of the same run; no id repeats.
	saved := make([dynamic]string, context.temp_allocator)
	for e in q do append(&saved, e.event_id)
	bridge_skill_usage_reset()
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", skill, (first + 63) * 1000), 1)
	after := su_queue_snapshot(id)
	testing.expect_value(t, len(after), 1)
	if len(after) == 1 {
		testing.expect_value(t, after[0].event_id, bridge_skill_usage_event_id(id, 7, 1_700_000_000, .Catalog, "skl_deploy", first + 63, context.temp_allocator))
		for s in saved do testing.expect(t, s != after[0].event_id)
	}
	// The same second in another run is another event.
	testing.expect(t, bridge_skill_usage_event_id(id, 8, 1_700_000_000, .Catalog, "skl_deploy", first, context.temp_allocator) != want0)
	// A record from an older Hub (run_count 0) falls back to the manifest's
	// run_count; with none there either, the launch time tells runs apart.
	bridge_skill_usage_reset()
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 0, root, "claude", skill, first * 1000), 1)
	fallback := su_queue_snapshot(id)
	if len(fallback) == 1 do testing.expect_value(t, fallback[0].event_id, want0)
	a := bridge_skill_usage_event_id(id, 0, 1_700_000_000, .Catalog, "skl_deploy", first, context.temp_allocator)
	b := bridge_skill_usage_event_id(id, 0, 1_700_000_500, .Catalog, "skl_deploy", first, context.temp_allocator)
	testing.expect(t, a != b && a != want0)
	// A new launch (run 8) resets coalescing at once.
	bridge_skill_usage_reset()
	su_write_manifest(t, root, id, ".claude/skills", 7)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 7, root, "claude", skill, first * 1000), 1)
	su_write_manifest(t, root, id, ".claude/skills", 8, 1_700_000_900)
	bridge_skill_usage_forget(id)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 8, root, "claude", skill, (first + 1) * 1000), 1)
}

@(private = "file") su_fetch_status: int
@(private = "file") su_fetch_err: httpc.Error
@(private = "file") su_fetch_bodies: [dynamic]string

@(private = "file")
su_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	body, _ := req.body.(httpc.Json_Body)
	append(&su_fetch_bodies, strings.clone(string(body.encoded), runtime.heap_allocator()))
	if su_fetch_err != .None do return {}, su_fetch_err
	return httpc.Response{status = su_fetch_status}, .None
}

@(private = "file")
su_fetch_reset :: proc() {
	for b in su_fetch_bodies do delete(b, runtime.heap_allocator())
	delete(su_fetch_bodies)
	su_fetch_bodies = nil
	su_fetch_status = 200
	su_fetch_err = .None
}

@(private = "file")
su_body_ids :: proc(body: string) -> []string {
	b: contracts.Skill_Usage_Batch
	_ = json.unmarshal_string(body, &b, allocator = context.temp_allocator)
	ids := make([dynamic]string, context.temp_allocator)
	for e in b.events do append(&ids, e.event_id)
	return ids[:]
}

@(test)
test_skill_usage_flush_retry_keeps_ids_and_queue_is_bounded :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	su_fetch_reset(); defer su_fetch_reset()
	root := su_root("flush"); defer os.remove_all(root)
	id := "inst_su_flush"
	su_write_manifest(t, root, id, ".claude/skills", 5)
	skill := `{"schema":"ham.ext.v1","event":"tool.start","tool":{"name":"Skill","use_id":"s1","input":{"skill":"deploy-notes","args":"SECRET-INPUT-TEXT"}}}`
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 5, root, "claude", skill, 1_800_000_000_000), 1)
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 5, root, "claude", skill, 1_800_000_100_000), 1)

	// 5xx: kept; the retry carries the same ids.
	su_fetch_status = 503
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Retry)
	testing.expect_value(t, len(su_queue_snapshot(id)), 2)
	su_fetch_err = .Timeout
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Retry)
	su_fetch_err = .None
	su_fetch_status = 200
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Sent)
	testing.expect_value(t, len(su_queue_snapshot(id)), 0)
	testing.expect_value(t, len(su_fetch_bodies), 3)
	if len(su_fetch_bodies) == 3 {
		first_ids := su_body_ids(su_fetch_bodies[0])
		last_ids := su_body_ids(su_fetch_bodies[2])
		testing.expect_value(t, len(first_ids), 2)
		testing.expect_value(t, len(last_ids), 2)
		for x, i in first_ids do if i < len(last_ids) do testing.expect_value(t, last_ids[i], x)
		// The wire batch holds no tool input text.
		testing.expect(t, !strings.contains(su_fetch_bodies[2], "SECRET-INPUT-TEXT"))
		testing.expect(t, !strings.contains(su_fetch_bodies[2], "SKILL.md"))
	}

	// A non-retryable refusal drops the batch instead of wedging the queue.
	testing.expect_value(t, bridge_skill_usage_observe_in(id, 5, root, "claude", skill, 1_800_000_200_000), 1)
	su_fetch_status = 400
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Dropped)
	testing.expect_value(t, len(su_queue_snapshot(id)), 0)

	// The queue is bounded and drops the oldest.
	for i in 0..<contracts.SKILL_USAGE_BATCH_MAX * 4 + 10 {
		bridge_skill_usage_enqueue_event({event_id = fmt.tprintf("sku_bound_%04d", i), instance_id = "inst_su_bound", skill_kind = "builtin",
			skill_ref = "ham-ctl-reference", provider = "claude", signal = "skill_tool", occurred_at = "2026-12-21T10:00:00Z"})
	}
	bounded := su_queue_snapshot("inst_su_bound")
	testing.expect_value(t, len(bounded), SKILL_USAGE_QUEUE_MAX)
	if len(bounded) > 0 {
		testing.expect_value(t, bounded[0].event_id, "sku_bound_0010")
		testing.expect_value(t, bounded[len(bounded)-1].event_id, fmt.tprintf("sku_bound_%04d", contracts.SKILL_USAGE_BATCH_MAX * 4 + 9))
	}
	sync.mutex_lock(&bridge_skill_usage_mutex)
	dropped := bridge_skill_usage_dropped
	sync.mutex_unlock(&bridge_skill_usage_mutex)
	testing.expect(t, dropped >= 10)
	// One flush sends at most one batch.
	clear(&su_fetch_bodies)
	su_fetch_status = 200
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Sent)
	testing.expect_value(t, len(su_queue_snapshot("inst_su_bound")), SKILL_USAGE_QUEUE_MAX - contracts.SKILL_USAGE_BATCH_MAX)
}

// Every tick decision runs the same path as bridge_skill_usage_tick
// (flush_due), with the worker's flush and outcome inline instead of on a thread.
@(private = "file")
su_tick :: proc(now_ms: i64) -> bool {
	if !bridge_skill_usage_flush_due(now_ms) do return false
	bridge_skill_usage_note_outcome(bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), now_ms)
	return true
}

@(test)
test_skill_usage_full_queue_backs_off_after_retryable_errors :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	su_fetch_reset(); defer su_fetch_reset()
	for i in 0..<contracts.SKILL_USAGE_BATCH_MAX + 44 {
		bridge_skill_usage_enqueue_event({event_id = fmt.tprintf("sku_storm_%04d", i), instance_id = "inst_su_storm", skill_kind = "builtin",
			skill_ref = "ham-ctl-reference", provider = "claude", signal = "skill_tool", occurred_at = "2026-12-21T10:00:00Z"})
	}
	start := i64(1_800_000_000_000)
	// A full queue flushes at once; the Hub answers 429.
	su_fetch_status = 429
	for step in 0..<2000 do su_tick(start + i64(step) * 5) // 10 s of 5 ms runtime ticks
	testing.expect_value(t, len(su_fetch_bodies), 1)
	// The first retry waits one interval (+10 s); its 503 doubles the wait to
	// 20 s (+30 s); that 503 doubles it again to 40 s (+70 s).
	su_fetch_status = 503
	for ms := i64(10_000); ms < 30_000; ms += 5 do su_tick(start + ms)
	testing.expect_value(t, len(su_fetch_bodies), 2)
	for ms := i64(30_000); ms < 70_000; ms += 5 do su_tick(start + ms)
	testing.expect_value(t, len(su_fetch_bodies), 3)
	sync.mutex_lock(&bridge_skill_usage_mutex)
	failures, retry_at := bridge_skill_usage_failures, bridge_skill_usage_retry_at_ms
	sync.mutex_unlock(&bridge_skill_usage_mutex)
	testing.expect_value(t, failures, 3)
	testing.expect_value(t, retry_at, start + 70_000)
	// Nothing left the queue while the Hub refused it.
	testing.expect_value(t, len(su_queue_snapshot("inst_su_storm")), contracts.SKILL_USAGE_BATCH_MAX + 44)
	// Recovery: the next attempt after the backoff succeeds and clears it.
	su_fetch_status = 200
	testing.expect(t, su_tick(retry_at))
	testing.expect_value(t, len(su_queue_snapshot("inst_su_storm")), 44)
	sync.mutex_lock(&bridge_skill_usage_mutex)
	testing.expect(t, bridge_skill_usage_failures == 0 && bridge_skill_usage_retry_at_ms == 0)
	sync.mutex_unlock(&bridge_skill_usage_mutex)
	// The cap holds however long the Hub stays down.
	bridge_skill_usage_note_outcome(.Retry, 0)
	for _ in 0..<20 do bridge_skill_usage_note_outcome(.Retry, 0)
	sync.mutex_lock(&bridge_skill_usage_mutex)
	testing.expect_value(t, bridge_skill_usage_retry_at_ms, i64(SKILL_USAGE_BACKOFF_MAX_MS))
	sync.mutex_unlock(&bridge_skill_usage_mutex)
}

@(test)
test_skill_usage_delivery_report_from_launch_manifest :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	su_fetch_reset(); defer su_fetch_reset()
	id := "inst_su_report"
	manifest := `{"agent_instance_id":"inst_su_report","managed_files":[],"run_count":4,"launched_at":1700000000,"skills":[` +
		`{"slug":"ham-ctl-reference","skill_kind":"builtin","skill_ref":"ham-ctl-reference","revision":0,"status":"delivered","reason":"","path":".claude/skills/ham-ctl-reference/SKILL.md"},` +
		`{"slug":"deploy-notes","skill_kind":"catalog","skill_ref":"skl_deploy","revision":3,"status":"delivered","reason":"","path":".claude/skills/deploy-notes/SKILL.md"},` +
		`{"slug":"","skill_kind":"catalog","skill_ref":"skl_locked","revision":2,"status":"skipped","reason":"vault_locked","path":""},` +
		`{"slug":"","skill_kind":"memory","skill_ref":"","revision":0,"status":"skipped","reason":"invalid","path":""}]}`
	files := []Bridge_Bootstrap_File{{kind = "AGENTS_MD", content = "x"}, {kind = "MANIFEST", content = manifest}}
	bridge_skill_usage_note_launch(id, files)
	// A second launch before the flush replaces the pending report.
	bridge_skill_usage_note_launch(id, files)
	testing.expect_value(t, bridge_skill_usage_flush("cred", su_fetch, "http://hub.invalid"), Bridge_Skill_Flush_Outcome.Sent)
	testing.expect_value(t, len(su_fetch_bodies), 1)
	if len(su_fetch_bodies) != 1 do return
	b: contracts.Skill_Usage_Batch
	testing.expect_value(t, json.unmarshal_string(su_fetch_bodies[0], &b, allocator = context.temp_allocator), nil)
	mine := 0
	for r in b.deliveries do if r.instance_id == id {
		mine += 1
		testing.expect_value(t, r.run_count, i64(4))
		// The item with no identity (a still-sealed name) is left out.
		testing.expect_value(t, len(r.items), 3)
		if len(r.items) == 3 {
			testing.expect(t, r.items[1].skill_ref == "skl_deploy" && r.items[1].revision == 3 && r.items[1].status == "delivered")
			testing.expect(t, r.items[2].status == "skipped" && r.items[2].reason == "vault_locked")
		}
	}
	testing.expect_value(t, mine, 1)
	// Sent reports leave the queue.
	sync.mutex_lock(&bridge_skill_usage_mutex)
	left := 0
	for e in bridge_skill_usage_reports do if e.report.instance_id == id do left += 1
	sync.mutex_unlock(&bridge_skill_usage_mutex)
	testing.expect_value(t, left, 0)
}

// su_acp_updates parses a streamed ACP fixture: a JSON array of session/update
// update objects, with {{RUN_DIR}} filled in (temp-allocated).
@(private = "file")
su_acp_updates :: proc(fixture, run_dir: string) -> []json.Object {
	native, _ := strings.replace_all(fixture, "{{RUN_DIR}}", run_dir, context.temp_allocator)
	value, _ := json.parse_string(native, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	items, _ := value.(json.Array)
	out := make([dynamic]json.Object, context.temp_allocator)
	for item in items {
		o, _ := item.(json.Object)
		append(&out, o)
	}
	return out[:]
}

// su_acp_setup points the bridge run-dir root at a fresh test directory and
// writes the instance manifest there, so bridge_taskv2_lease_run_dir finds it
// the way the ACP runtime's token record does. Caller holds
// bridge_test_config_mutex; undo with su_acp_teardown.
@(private = "file")
su_acp_setup :: proc(t: ^testing.T, name, id: string) -> (root, run_dir: string, saved: Bridge_Config, rec: Bridge_Local_Agent_Token_Record) {
	root = strings.clone(su_root(name), runtime.heap_allocator())
	saved = bridge_config
	bridge_config.local_endpoint_run_dir = root
	run_dir = bridge_runtime_default_run_dir(id)
	su_write_manifest(t, run_dir, id, ".claude/skills", 3)
	rec = Bridge_Local_Agent_Token_Record{agent_instance_id = id, instance_token = "fixture-su-acp", run_count = 3, role = .Agent}
	return
}

@(private = "file")
su_acp_teardown :: proc(root, run_dir: string, saved: Bridge_Config) {
	bridge_config = saved
	os.remove_all(root)
	delete(run_dir)
	delete(root, runtime.heap_allocator())
}

@(private = "file")
su_acp_runtime_destroy :: proc(r: ^ACP_Runtime) {
	context.allocator = runtime.heap_allocator()
	acp_tools_destroy(r)
	acp_state_delete(&r.client.state)
	delete(r.d.error)
}

@(test)
test_skill_usage_acp_streamed_input_matches_once :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	prev_ingest := acp_events_ingest; acp_events_ingest = t5_ingest
	defer { acp_events_ingest = prev_ingest; t5_reset_events() }
	id := "inst_su_acp_stream"
	root, run_dir, saved, rec := su_acp_setup(t, "acp-stream", id)
	defer su_acp_teardown(root, run_dir, saved)

	inline :: proc(raw: string) -> []json.Object { return su_acp_updates(raw, "") }
	// fires_at: index of the update after which the one event is queued (-1: never).
	Case :: struct { name: string, updates: []json.Object, fires_at: int, signal: string }
	cases := []Case{
		{"R1 Skill tool, input streamed after an empty tool_call", su_acp_updates(SU_FIXTURE_ACP_STREAM_SKILL, run_dir), 1, "skill_tool"},
		{"R2 Read of SKILL.md, input streamed", su_acp_updates(SU_FIXTURE_ACP_STREAM_READ, run_dir), 1, "file_read"},
		{"R3 Bash read of SKILL.md, input streamed", su_acp_updates(SU_FIXTURE_ACP_STREAM_BASH, run_dir), 1, "command_read"},
		// The first partial field is not the command yet: the next update matches.
		{"R3 when the first partial field is not the command", inline(`[`+
			`{"sessionUpdate":"tool_call","toolCallId":"b2","name":"Bash","title":"Terminal","kind":"execute","status":"pending","rawInput":{}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"b2","title":"Terminal","kind":"execute","rawInput":{"description":"peek"}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"b2","kind":"execute","rawInput":{"description":"peek","command":"cat .claude/skills/deploy-notes/SKILL.md"}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"b2","status":"completed"}]`), 2, "command_read"},
		// Input that only arrives with the completion never counts.
		{"empty input until completion", inline(`[`+
			`{"sessionUpdate":"tool_call","toolCallId":"s2","name":"Skill","title":"Load skill","kind":"other","status":"pending","rawInput":{}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"s2","status":"completed","rawInput":{"skill":"deploy-notes"}}]`), -1, ""},
		{"a call first seen complete", inline(`[`+
			`{"sessionUpdate":"tool_call","toolCallId":"s3","name":"Skill","title":"Load skill","kind":"other","status":"completed","rawInput":{"skill":"deploy-notes"}}]`), -1, ""},
		{"a tool call on no skill", inline(`[`+
			`{"sessionUpdate":"tool_call","toolCallId":"b3","name":"Bash","title":"Terminal","kind":"execute","status":"pending","rawInput":{}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"b3","kind":"execute","rawInput":{"command":"ls"}},`+
			`{"sessionUpdate":"tool_call_update","toolCallId":"b3","status":"completed"}]`), -1, ""},
	}
	for c in cases {
		// Each case starts with empty coalescing state, so every load is visible.
		bridge_skill_usage_reset()
		client: ACP_RPC_Client
		r := ACP_Runtime{client = &client, session = "s", provider = "claude", rec = rec}
		testing.expectf(t, len(c.updates) > 0, "%s: fixture parsed", c.name)
		for u, i in c.updates {
			acp_events_tool(&r, u)
			want := 1 if c.fires_at >= 0 && i >= c.fires_at else 0
			got := len(su_queue_snapshot(id))
			testing.expectf(t, got == want, "%s: after update %d: %d event(s), want %d", c.name, i, got, want)
		}
		if c.signal != "" {
			q := su_queue_snapshot(id)
			if len(q) == 1 {
				testing.expectf(t, q[0].signal == c.signal, "%s: signal %q", c.name, q[0].signal)
				testing.expectf(t, q[0].provider == "claude" && q[0].skill_kind == "catalog" && q[0].skill_ref == "skl_deploy" && q[0].skill_revision == 3, "%s: %s %s/%s rev %d", c.name, q[0].provider, q[0].skill_kind, q[0].skill_ref, q[0].skill_revision)
			}
		}
		su_acp_runtime_destroy(&r)
	}
	// The runtime still emits one tool.start and one tool.end per call.
	testing.expect_value(t, t5_tool_event_count("tool.start", "toolu_acp_stream_skill_01"), 1)
	testing.expect_value(t, t5_tool_event_count("tool.end", "toolu_acp_stream_skill_01"), 1)

	// The decision is journaled: a runtime recovered after a bridge restart
	// (coalescing state lost) does not count the same call again.
	bridge_skill_usage_reset()
	updates := su_acp_updates(SU_FIXTURE_ACP_STREAM_SKILL, run_dir)
	client: ACP_RPC_Client
	r := ACP_Runtime{client = &client, session = "s", provider = "claude", rec = rec}
	defer su_acp_runtime_destroy(&r)
	acp_events_tool(&r, updates[0]); acp_events_tool(&r, updates[1])
	testing.expect_value(t, len(su_queue_snapshot(id)), 1)
	testing.expect(t, acp_tools_checkpoint(&r, &client.state))
	bridge_skill_usage_reset()
	restored := ACP_Runtime{client = &client, session = "s", provider = "claude", rec = rec}
	defer { context.allocator = runtime.heap_allocator(); acp_tools_destroy(&restored) }
	acp_events_tool(&restored, updates[2])
	testing.expect_value(t, len(su_queue_snapshot(id)), 0)
	if tool := restored.tools.entries["toolu_acp_stream_skill_01"]; tool != nil do testing.expect(t, tool.skill_checked)
}

@(test)
test_skill_usage_acp_and_plugin_hook_coalesce_to_one_event :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	context.allocator = runtime.heap_allocator()
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	prev_ingest := acp_events_ingest; acp_events_ingest = t5_ingest
	defer { acp_events_ingest = prev_ingest; t5_reset_events() }
	id := "inst_su_acp_hook"
	root, run_dir, saved, rec := su_acp_setup(t, "acp-hook", id)
	defer su_acp_teardown(root, run_dir, saved)

	// An ACP child that loads the user's heimdall plugin sees the same Skill
	// call twice: as the plugin's PreToolUse hook and on the ACP stream.
	native, _ := strings.replace_all(SU_FIXTURE_CLAUDE_SKILL, "{{RUN_DIR}}", run_dir, context.temp_allocator)
	mapped, err := ext.claude_map_hook(native, "2026-12-21T10:00:00Z")
	testing.expect_value(t, err, ext.Hook_Error.None)
	hook_params := ext.event_params(mapped.events[:])
	updates := su_acp_updates(SU_FIXTURE_ACP_STREAM_SKILL, run_dir)
	for hook_first in ([]bool{true, false}) {
		bridge_skill_usage_reset()
		client: ACP_RPC_Client
		r := ACP_Runtime{client = &client, session = "s", provider = "claude", rec = rec}
		if hook_first { res := bridge_ext_ingest(rec, hook_params, bridge_runtime_now_ms()); bridge_ext_ingest_result_destroy(&res) }
		for u in updates[:len(updates) - 1] do acp_events_tool(&r, u)
		// Before the completion, only a match marks the call: the ACP path saw the
		// load itself (coalesced into the hook's event when the hook came first).
		tool := r.tools.entries["toolu_acp_stream_skill_01"]
		testing.expectf(t, tool != nil && tool.skill_checked && !tool.ended, "hook first %v: ACP call matched before completion", hook_first)
		acp_events_tool(&r, updates[len(updates) - 1])
		if !hook_first { res := bridge_ext_ingest(rec, hook_params, bridge_runtime_now_ms()); bridge_ext_ingest_result_destroy(&res) }
		q := su_queue_snapshot(id)
		testing.expectf(t, len(q) == 1, "hook first %v: %d event(s), want 1", hook_first, len(q))
		if len(q) == 1 do testing.expect(t, q[0].signal == "skill_tool" && q[0].skill_ref == "skl_deploy")
		su_acp_runtime_destroy(&r)
	}

	// bridge_ext_ingest leaves ACP events to the runtime: a complete ACP
	// tool.start records nothing there, while the same event from a hook does.
	acp_raw := `{"schema":"ham.ext.v1","provider":"claude","ext_version":"` + ACP_EXT_VERSION + `","event":"tool.start","ts":"2026-12-21T10:00:00Z","session_id":"s","payload":{},"tool":{"name":"Skill","use_id":"u1","input":{"skill":"deploy-notes"}}}`
	hook_raw := `{"schema":"ham.ext.v1","provider":"claude","ext_version":"0.1.0","event":"tool.start","ts":"2026-12-21T10:00:00Z","session_id":"s","payload":{},"tool":{"name":"Skill","use_id":"u1","input":{"skill":"deploy-notes"}}}`
	bridge_skill_usage_reset()
	res := bridge_ext_ingest(rec, acp_raw, bridge_runtime_now_ms()); bridge_ext_ingest_result_destroy(&res)
	testing.expect_value(t, len(su_queue_snapshot(id)), 0)
	res = bridge_ext_ingest(rec, hook_raw, bridge_runtime_now_ms()); bridge_ext_ingest_result_destroy(&res)
	testing.expect_value(t, len(su_queue_snapshot(id)), 1)
}
