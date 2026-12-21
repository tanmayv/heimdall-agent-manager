package main

// Live skill sync (docs/plans/skills-catalog-and-usage.md §4.2, ticket T5):
// the skills-only diff against a temp run dir, reconnect convergence through a
// stubbed Hub (304 does nothing, 200 applies), the frame queue and the races.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import agent_runtime "odin_test:lib/agent_runtime"
import httpc "odin_test:lib/httpc"

// Serializes the tests that use the sync queue or the stub Hub below.
@(private = "file") ss_test_mu: sync.Mutex

SS_AGENT :: "agt_t5"
SS_ROLE :: "worker"
SS_PROJECT :: "proj_t5"
SS_PROVIDER :: "claude"
SS_SKILLS :: ".claude/skills/"

@(private = "file")
ss_providers := [?]Bridge_Catalog_Provider{
	{provider = "claude", state = "active", skill_dir = ".claude/skills"},
	{provider = "codex", state = "active", skill_dir = ".codex/skills"},
	{provider = "opencode", state = "active", skill_dir = ".agents/skills"},
}
@(private = "file") ss_snapshot: Bridge_Provider_Catalog_Snapshot

// Ss_Seed pins the provider catalog (skill dirs) and the ham-ctl binary the
// bootstrap shim points at, like the T4 tests. Hold bridge_test_config_mutex.
@(private = "file")
Ss_Seed :: struct {
	prev_loaded:   bool,
	prev_snapshot: ^Bridge_Provider_Catalog_Snapshot,
	prev_ctl:      string,
	had_ctl:       bool,
}

@(private = "file")
ss_seed :: proc() -> (s: Ss_Seed) {
	s.prev_ctl, s.had_ctl = os.lookup_env("HEIMDALL_HAM_CTL_BIN", context.temp_allocator)
	os.set_env("HEIMDALL_HAM_CTL_BIN", "/bin/sh")
	ss_snapshot = Bridge_Provider_Catalog_Snapshot{providers = ss_providers[:]}
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	s.prev_loaded, s.prev_snapshot = bridge_provider_catalog_loaded, bridge_provider_catalog_snapshot
	bridge_provider_catalog_loaded = true
	bridge_provider_catalog_snapshot = &ss_snapshot
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	return
}

@(private = "file")
ss_unseed :: proc(s: Ss_Seed) {
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	bridge_provider_catalog_loaded, bridge_provider_catalog_snapshot = s.prev_loaded, s.prev_snapshot
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	if s.had_ctl { os.set_env("HEIMDALL_HAM_CTL_BIN", s.prev_ctl) } else { os.unset_env("HEIMDALL_HAM_CTL_BIN") }
}

@(private = "file")
Ss_Env :: struct {
	root, run_dir, state_dir, cache_dir: string,
	cache: Bootstrap_Cache,
}

@(private = "file")
ss_env :: proc(name: string) -> ^Ss_Env {
	e := new(Ss_Env)
	e.root = strings.clone(fmt.tprintf("%s/.cache/heimdall-tests/t5-skill-sync-%s-%d", os.get_env("HOME", context.temp_allocator), name, time.tick_now()._nsec))
	e.run_dir = strings.concatenate({e.root, "/run"})
	e.state_dir = strings.concatenate({e.root, "/state"})
	e.cache_dir = strings.concatenate({e.root, "/cache"})
	_ = bridge_make_directory_all(e.run_dir)
	bootstrap_cache_init(&e.cache, e.cache_dir, 64 * 1024 * 1024)
	tpl := contracts.AGENT_SCAFFOLD_AGENTS_TEMPLATE
	_ = bootstrap_cache_put(&e.cache, contracts.agent_scaffold_hash(tpl, context.temp_allocator), tpl)
	return e
}

@(private = "file")
ss_env_destroy :: proc(e: ^Ss_Env) {
	_ = os.remove_all(e.root)
	// There is no bootstrap_cache_destroy (production keeps one global cache).
	for key, item in e.cache.items { delete(key); delete(item.hash); delete(item.path) }
	delete(e.cache.items)
	delete(e.cache.base_dir)
	delete(e.cache.blobs_dir)
	delete(e.root); delete(e.run_dir); delete(e.state_dir); delete(e.cache_dir)
	free(e)
}

@(private = "file")
Ss_Skill :: struct {
	slug, skill_id: string,
	revision:       i64,
	body:           string,
	files:          []contracts.Skill_File,
}

// ss_blob renders a plain (vaultless) Catalog_Skill_Blob.
@(private = "file")
ss_blob :: proc(s: Ss_Skill) -> string {
	files_json := ""
	if len(s.files) > 0 {
		raw, _ := json.marshal(s.files, allocator = context.temp_allocator)
		files_json = string(raw)
	}
	blob := contracts.Catalog_Skill_Blob{format = contracts.CATALOG_SKILL_FORMAT, skill_id = s.skill_id, revision = s.revision, name = s.slug,
		title = s.slug, description = strings.concatenate({"Use ", s.slug}, context.temp_allocator), body = s.body, files = files_json}
	raw, _ := json.marshal(blob, allocator = context.temp_allocator)
	return string(raw)
}

// ss_manifest is the Hub's manifest data object at version. With cached, every
// skill blob is put in the env's cache (as a fetch would have).
@(private = "file")
ss_manifest :: proc(t: ^testing.T, e: ^Ss_Env, version: string, skills: []Ss_Skill, cached := true) -> string {
	entries := strings.builder_make(context.temp_allocator)
	for s, i in skills {
		payload := ss_blob(s)
		h := contracts.agent_scaffold_hash(payload, context.temp_allocator)
		if cached do testing.expect(t, bootstrap_cache_put(&e.cache, h, payload), "cache put")
		if i > 0 do strings.write_byte(&entries, ',')
		fmt.sbprintf(&entries, `{{"kind":"SKILL","name":"%s","hash":"%s"}}`, s.slug, h)
	}
	tpl_hash := contracts.agent_scaffold_hash(contracts.AGENT_SCAFFOLD_AGENTS_TEMPLATE, context.temp_allocator)
	return fmt.tprintf(`{{"protocol":2,"version":"%s","agent_id":"%s","template_id":"%s","files":[{{"kind":"AGENTS_MD","relative_path":"AGENTS.md","assembly":[{{"section":"header","inline":"x"}}]}}],"template":{{"kind":"AGENTS_TEMPLATE","hash":"%s"}},"variables":[],"skills":[%s]}}`,
		version, SS_AGENT, contracts.AGENT_TEMPLATE_WORKER_ID, tpl_hash, strings.to_string(entries))
}

@(private = "file")
ss_descriptor :: proc(instance_id: string) -> Bridge_Bootstrap_Descriptor {
	return Bridge_Bootstrap_Descriptor{instance_id = instance_id, agent_id = SS_AGENT, agent_name = "T5", role = SS_ROLE, project_id = SS_PROJECT, provider = SS_PROVIDER}
}

// ss_launch materializes manifest into run_dir as a launch does: the file set
// is written, the sync state recorded and the manifest cached under its ETag.
@(private = "file")
ss_launch :: proc(t: ^testing.T, e: ^Ss_Env, run_dir, instance_id, manifest: string) {
	files, res := bridge_bootstrap_build_file_set(manifest, ss_descriptor(instance_id), "unix:/tmp/test.sock", "tok", SS_PROVIDER, &e.cache)
	if !testing.expect(t, res.ok, res.detail) do return
	defer bridge_bootstrap_free_file_set(files)
	_ = bridge_make_directory_all(run_dir)
	sync.mutex_lock(&bridge_skill_sync_apply_mutex)
	for f in files do testing.expectf(t, bridge_bootstrap_place_file(run_dir, f), "place %s", f.relative_path)
	bridge_skill_sync_note_launch_locked(e.state_dir, instance_id, files[:])
	sync.mutex_unlock(&bridge_skill_sync_apply_mutex)
	version := bridge_skill_sync_manifest_version(manifest, context.temp_allocator)
	etag := strings.join({SS_AGENT, SS_ROLE, SS_PROVIDER, SS_PROJECT, version}, ":", context.temp_allocator)
	testing.expect(t, bootstrap_manifest_store_save(&e.cache, SS_AGENT, SS_ROLE, SS_PROVIDER, SS_PROJECT, etag, manifest), "manifest store")
}

@(private = "file")
ss_read :: proc(dir, rel: string) -> (string, bool) {
	data, err := os.read_entire_file(strings.concatenate({dir, "/", rel}, context.temp_allocator), context.temp_allocator)
	return string(data), err == nil
}

@(private = "file")
ss_write :: proc(t: ^testing.T, dir, rel, content: string) {
	full := strings.concatenate({dir, "/", rel}, context.temp_allocator)
	if slash := strings.last_index_byte(full, '/'); slash > 0 do _ = bridge_make_directory_all(full[:slash])
	testing.expectf(t, os.write_entire_file(full, transmute([]byte)content) == nil, "write %s", rel)
}

@(private = "file")
ss_exists :: proc(dir, rel: string) -> bool {
	return os.exists(strings.concatenate({dir, "/", rel}, context.temp_allocator))
}

@(private = "file")
Ss_Table :: struct {
	run_count:   i64,
	launched_at: i64,
	sync:        struct{agent_id, role, provider, project_id, manifest_version: string},
	skills:      []struct{slug, skill_kind, skill_ref, status, reason, path: string, revision: i64},
}

@(private = "file")
ss_table :: proc(t: ^testing.T, run_dir: string) -> Ss_Table {
	raw, ok := ss_read(run_dir, SKILL_USAGE_MANIFEST_FILE)
	testing.expect(t, ok, "bootstrap manifest file")
	table: Ss_Table
	testing.expect(t, json.unmarshal_string(raw, &table, allocator = context.temp_allocator) == nil, raw)
	return table
}

// ss_row finds a skills row by slug, or by ref for a skipped row (no slug).
@(private = "file")
ss_row :: proc(table: Ss_Table, slug_or_ref: string) -> (status, reason: string, revision: i64, found: bool) {
	for r in table.skills do if r.slug == slug_or_ref || (r.slug == "" && r.skill_ref == slug_or_ref) do return r.status, r.reason, r.revision, true
	return "", "", 0, false
}

// The diff stub: the Hub is at version and serves manifest.
@(private = "file")
Ss_Stub :: struct {
	manifest, version: string,
	calls:             int,
	// When set, the call rewrites the instance's sync state first (a relaunch
	// racing the sync).
	relaunch_state:    string,
	relaunch_path:     string,
}

@(private = "file")
ss_stub_fetch :: proc(ctx: rawptr, key: Bridge_Skill_Sync_Key, instance_id: string) -> (string, Bridge_Skill_Sync_Fetch_Status) {
	s := (^Ss_Stub)(ctx)
	s.calls += 1
	if s.relaunch_path != "" do _ = os.write_entire_file(s.relaunch_path, transmute([]byte)s.relaunch_state)
	if key.manifest_version == s.version do return "", .Unchanged
	return strings.clone(s.manifest), .Changed
}

@(private = "file")
ss_report_items :: proc(instance_id: string) -> (items: map[string]string, found: bool) {
	items = make(map[string]string, allocator = context.temp_allocator)
	sync.mutex_lock(&bridge_skill_usage_mutex)
	defer sync.mutex_unlock(&bridge_skill_usage_mutex)
	for e in bridge_skill_usage_reports do if e.report.instance_id == instance_id {
		for it in e.report.items do items[strings.clone(it.skill_ref, context.temp_allocator)] = strings.concatenate({it.status, "/", it.reason}, context.temp_allocator)
		return items, true
	}
	return items, false
}

@(test)
test_skill_sync_diff_add_change_remove_unmanaged :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	seed := ss_seed(); defer ss_unseed(seed)
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = false // vaultless bridge: plain catalog skills
	e := ss_env("diff")
	defer ss_env_destroy(e)
	instance :: "inst_t5_diff"

	alpha1 := Ss_Skill{slug = "alpha", skill_id = "skl_alpha", revision = 1, body = "ALPHA-ONE", files = {{path = "scripts/run.sh", content = "echo one"}}}
	beta := Ss_Skill{slug = "beta", skill_id = "skl_beta", revision = 1, body = "BETA"}
	ss_launch(t, e, e.run_dir, instance, ss_manifest(t, e, "v1", {alpha1, beta}))
	before := ss_table(t, e.run_dir)
	agents_name := bridge_bootstrap_agents_md_name(SS_PROVIDER)
	agents_md, has_agents := ss_read(e.run_dir, agents_name)
	shim, has_shim := ss_read(e.run_dir, agent_runtime.CTL_SHIM_PATH)
	testing.expect(t, has_agents && has_shim, "the launch wrote the bootstrap files")
	// Files the bridge does not manage, including one inside a managed skill dir.
	ss_write(t, e.run_dir, "TASK.md", "task pack")
	ss_write(t, e.run_dir, "MEMORY.md", "memory")
	ss_write(t, e.run_dir, SS_SKILLS + "alpha/NOTES.md", "my notes")
	ss_write(t, e.run_dir, SS_SKILLS + "user-own/SKILL.md", "my own skill")
	ss_write(t, e.run_dir, "notes.txt", "scratch")

	// v2: alpha revised (extra file dropped), beta uninstalled, gamma installed.
	alpha2 := Ss_Skill{slug = "alpha", skill_id = "skl_alpha", revision = 2, body = "ALPHA-TWO"}
	gamma := Ss_Skill{slug = "gamma", skill_id = "skl_gamma", revision = 1, body = "GAMMA"}
	stub := Ss_Stub{manifest = ss_manifest(t, e, "v2", {alpha2, gamma}), version = "v2"}
	r := bridge_skill_sync_instance(instance, e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expectf(t, r.outcome == .Applied, "outcome %v (%s)", r.outcome, r.detail)
	testing.expect_value(t, r.written, 2) // alpha/SKILL.md, gamma/SKILL.md
	testing.expect_value(t, r.removed, 2) // alpha/scripts/run.sh, beta/SKILL.md
	alpha_md, _ := ss_read(e.run_dir, SS_SKILLS + "alpha/SKILL.md")
	testing.expect(t, strings.contains(alpha_md, "ALPHA-TWO") && !strings.contains(alpha_md, "ALPHA-ONE"), "a new revision replaces the files")
	testing.expect(t, !ss_exists(e.run_dir, SS_SKILLS + "alpha/scripts"), "the dropped extra file and its empty directory are removed")
	gamma_md, _ := ss_read(e.run_dir, SS_SKILLS + "gamma/SKILL.md")
	testing.expect(t, strings.contains(gamma_md, "GAMMA"), "the new skill is written")
	testing.expect(t, !ss_exists(e.run_dir, SS_SKILLS + "beta"), "an uninstalled skill's folder is removed")
	// Unmanaged files and the bootstrap files are untouched.
	for c in ([][2]string{{"TASK.md", "task pack"}, {"MEMORY.md", "memory"}, {SS_SKILLS + "alpha/NOTES.md", "my notes"}, {SS_SKILLS + "user-own/SKILL.md", "my own skill"}, {"notes.txt", "scratch"}, {agents_name, agents_md}, {agent_runtime.CTL_SHIM_PATH, shim}}) {
		got, ok := ss_read(e.run_dir, c[0])
		testing.expectf(t, ok && got == c[1], "%s is untouched", c[0])
	}
	// One notice, naming only the added skill; a delivery report is queued.
	testing.expect_value(t, len(r.added), 1)
	testing.expect_value(t, r.notice, "[skills] added: gamma. Read .claude/skills/gamma/SKILL.md when it applies.")
	testing.expect(t, r.reported, "a changing sync queues a delivery report")
	items, reported := ss_report_items(instance)
	testing.expect(t, reported, "report queued for the instance")
	testing.expect_value(t, items["skl_gamma"], "delivered/")
	testing.expect_value(t, items["skl_alpha"], "delivered/")
	_, beta_reported := items["skl_beta"]
	testing.expect(t, !beta_reported, "the uninstalled skill left the report")
	// The run keeps its identity; the table and the sync key move to v2.
	after := ss_table(t, e.run_dir)
	testing.expect_value(t, after.launched_at, before.launched_at)
	testing.expect_value(t, after.run_count, before.run_count)
	testing.expect_value(t, after.sync.manifest_version, "v2")
	testing.expect_value(t, after.sync.agent_id, SS_AGENT)
	_, _, alpha_rev, _ := ss_row(after, "alpha")
	testing.expect_value(t, alpha_rev, i64(2))
	_, _, _, beta_row := ss_row(after, "beta")
	testing.expect(t, !beta_row, "beta left the delivered table")
	state_raw, _ := ss_read(e.state_dir, instance + ".json")
	run_raw, _ := ss_read(e.run_dir, SKILL_USAGE_MANIFEST_FILE)
	testing.expect(t, state_raw == run_raw, "the sync state matches the run dir manifest")

	// Same version again: nothing to do.
	r = bridge_skill_sync_instance(instance, e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expect_value(t, r.outcome, Bridge_Skill_Sync_Outcome.Unchanged)

	// v3: gamma disabled (removed, no notice); a new skill whose folder holds an
	// unmanaged SKILL.md is refused, not overwritten.
	bridge_skill_usage_reset()
	user_own := Ss_Skill{slug = "user-own", skill_id = "skl_user_own", revision = 1, body = "HUB VERSION"}
	stub = Ss_Stub{manifest = ss_manifest(t, e, "v3", {alpha2, user_own}), version = "v3"}
	r = bridge_skill_sync_instance(instance, e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expectf(t, r.outcome == .Applied, "outcome %v (%s)", r.outcome, r.detail)
	testing.expect_value(t, r.notice, "")
	testing.expect_value(t, r.written, 0)
	testing.expect_value(t, r.removed, 1)
	testing.expect(t, !ss_exists(e.run_dir, SS_SKILLS + "gamma"), "a disabled skill's folder is removed")
	own, _ := ss_read(e.run_dir, SS_SKILLS + "user-own/SKILL.md")
	testing.expect_value(t, own, "my own skill")
	status, reason, _, found := ss_row(ss_table(t, e.run_dir), "skl_user_own")
	testing.expect(t, found && status == "skipped" && reason == "invalid", "the refused skill is reported as skipped/invalid")
	items, reported = ss_report_items(instance)
	testing.expect(t, reported && items["skl_user_own"] == "skipped/invalid", "the refusal is reported")
}

@(test)
test_skill_sync_other_provider_dirs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	seed := ss_seed(); defer ss_unseed(seed)
	testing.expect_value(t, bridge_skill_sync_skill_root("not-a-provider"), "")
	testing.expect_value(t, bridge_skill_sync_skill_root("claude"), ".claude/skills/")
	testing.expect_value(t, bridge_skill_sync_skill_root("codex"), ".codex/skills/")
	testing.expect_value(t, bridge_skill_sync_skill_root("opencode"), ".agents/skills/")
	testing.expect_value(t, bridge_skill_sync_notice({"a", "b"}, ".agents/skills/"), "[skills] added: a, b. Read .agents/skills/<name>/SKILL.md when one applies.")
	testing.expect_value(t, bridge_skill_sync_notice(nil, ".agents/skills/"), "")
}

@(test)
test_skill_sync_skips_relaunched_and_legacy_runs :: proc(t: ^testing.T) {
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	seed := ss_seed(); defer ss_unseed(seed)
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = false
	e := ss_env("race")
	defer ss_env_destroy(e)
	instance :: "inst_t5_race"
	alpha := Ss_Skill{slug = "alpha", skill_id = "skl_alpha", revision = 1, body = "ALPHA"}
	ss_launch(t, e, e.run_dir, instance, ss_manifest(t, e, "v1", {alpha}))
	gamma := Ss_Skill{slug = "gamma", skill_id = "skl_gamma", revision = 1, body = "GAMMA"}

	// A relaunch lands while the manifest is fetched: the sync backs off.
	state_path := strings.concatenate({e.state_dir, "/", instance, ".json"}, context.temp_allocator)
	raw, _ := ss_read(e.state_dir, instance + ".json")
	relaunched, _ := strings.replace(raw, `"launched_at":`, `"launched_at":1`, 1, context.temp_allocator)
	stub := Ss_Stub{manifest = ss_manifest(t, e, "v2", {alpha, gamma}), version = "v2", relaunch_path = state_path, relaunch_state = relaunched}
	r := bridge_skill_sync_instance(instance, e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expect_value(t, r.outcome, Bridge_Skill_Sync_Outcome.Skipped)
	testing.expect(t, !ss_exists(e.run_dir, SS_SKILLS + "gamma"), "nothing written into a relaunched run dir")

	// A run launched before live sync (no sync key) and an unknown instance are skipped.
	legacy, _ := strings.replace(raw, `"sync":{`, `"was_sync":{`, 1, context.temp_allocator)
	testing.expect(t, os.write_entire_file(state_path, transmute([]byte)legacy) == nil)
	stub = Ss_Stub{manifest = stub.manifest, version = "v2"}
	r = bridge_skill_sync_instance(instance, e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expect_value(t, r.outcome, Bridge_Skill_Sync_Outcome.Skipped)
	testing.expect_value(t, stub.calls, 0)
	r = bridge_skill_sync_instance("inst_t5_unknown", e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expect_value(t, r.outcome, Bridge_Skill_Sync_Outcome.Skipped)
	r = bridge_skill_sync_instance("../escape", e.run_dir, e.state_dir, ss_stub_fetch, &stub, &e.cache)
	testing.expect_value(t, r.outcome, Bridge_Skill_Sync_Outcome.Skipped)
}

// ── Reconnect through a stubbed Hub ─────────────────────────────────────────

// The stub Hub answers the manifest GET like the real one: 304 when
// If-None-Match is the ETag of its current version, else 200 with the
// manifest; blobs come from its blob table.
@(private = "file") ss_hub_manifest: string
@(private = "file") ss_hub_version: string
@(private = "file") ss_hub_blobs: map[string]string
@(private = "file") ss_hub_gets, ss_hub_304, ss_hub_blob_gets: int

@(private = "file")
Ss_Blob_Response :: struct {
	body: string,
}

@(private = "file")
ss_hub_http :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	if len(req.path) == 6 && req.path[5] == "bootstrap-manifest" {
		ss_hub_gets += 1
		role, provider, project: string
		for q in req.query {
			switch q.name {
			case "role": role = q.value
			case "provider": provider = q.value
			case "project": project = q.value
			}
		}
		etag := strings.concatenate({`"`, strings.join({req.path[4], role, provider, project, ss_hub_version}, ":", context.temp_allocator), `"`}, context.temp_allocator)
		for h in req.headers do if h.name == "If-None-Match" && h.value == etag {
			ss_hub_304 += 1
			return hub_test_response(304), .None
		}
		return hub_test_response(200, strings.concatenate({`{"data":`, ss_hub_manifest, `}`}, context.temp_allocator)), .None
	}
	if len(req.path) == 5 && req.path[3] == "blobs" {
		ss_hub_blob_gets += 1
		body, ok := ss_hub_blobs[req.path[4]]
		if !ok do return hub_test_response(404), .None
		raw, _ := json.marshal(Ss_Blob_Response{body = body}, allocator = context.temp_allocator)
		return hub_test_response(200, string(raw)), .None
	}
	return hub_test_response(404), .None
}

// ss_hub_publish makes the stub Hub serve version with skills; blobs are kept
// out of the bridge cache so the sync must fetch new ones.
@(private = "file")
ss_hub_publish :: proc(t: ^testing.T, e: ^Ss_Env, version: string, skills: []Ss_Skill) {
	ss_hub_version = version
	ss_hub_manifest = ss_manifest(t, e, version, skills, cached = false)
	for s in skills {
		payload := ss_blob(s)
		h := strings.clone(contracts.agent_scaffold_hash(payload, context.temp_allocator), context.temp_allocator)
		ss_hub_blobs[h] = payload
	}
}

@(test)
test_skill_sync_reconnect_converges_by_etag :: proc(t: ^testing.T) {
	sync.mutex_lock(&ss_test_mu); defer sync.mutex_unlock(&ss_test_mu)
	sync.mutex_lock(&su_test_mu); defer sync.mutex_unlock(&su_test_mu)
	bridge_skill_usage_reset(); defer bridge_skill_usage_reset()
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	seed := ss_seed(); defer ss_unseed(seed)
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = false
	e := ss_env("reconnect")
	defer ss_env_destroy(e)
	ss_hub_blobs = make(map[string]string, allocator = context.temp_allocator)
	ss_hub_gets, ss_hub_304, ss_hub_blob_gets = 0, 0, 0

	// Two running instances of one agent share the manifest ETag key.
	run_a := strings.concatenate({e.root, "/run_a"}, context.temp_allocator)
	run_b := strings.concatenate({e.root, "/run_b"}, context.temp_allocator)
	alpha := Ss_Skill{slug = "alpha", skill_id = "skl_alpha", revision = 1, body = "ALPHA"}
	ss_launch(t, e, run_a, "inst_t5_rc_a", ss_manifest(t, e, "v1", {alpha}))
	ss_launch(t, e, run_b, "inst_t5_rc_b", ss_manifest(t, e, "v1", {alpha}))

	// While the bridge was offline the Hub moved on twice (two frames missed).
	ss_hub_publish(t, e, "v2", {alpha, {slug = "beta", skill_id = "skl_beta", revision = 1, body = "BETA"}})
	gamma := Ss_Skill{slug = "gamma", skill_id = "skl_gamma", revision = 1, body = "GAMMA"}
	ss_hub_publish(t, e, "v3", {alpha, gamma})
	hub := Bridge_Skill_Sync_Hub{hub_url = "http://hub.test", credential = "tok", cache = &e.cache, http = ss_hub_http}
	// First reconnect: a converges with a 200; b, sharing the key, gets a 304
	// whose cached manifest is newer than what b has, so b converges too.
	ra := bridge_skill_sync_instance("inst_t5_rc_a", run_a, e.state_dir, bridge_skill_sync_hub_fetch, &hub, &e.cache)
	rb := bridge_skill_sync_instance("inst_t5_rc_b", run_b, e.state_dir, bridge_skill_sync_hub_fetch, &hub, &e.cache)
	testing.expectf(t, ra.outcome == .Applied && rb.outcome == .Applied, "a %v (%s), b %v (%s)", ra.outcome, ra.detail, rb.outcome, rb.detail)
	testing.expect_value(t, ss_hub_gets, 2)
	testing.expect_value(t, ss_hub_304, 1)
	testing.expect_value(t, ss_hub_blob_gets, 1) // gamma only, once
	for dir in ([]string{run_a, run_b}) {
		testing.expect(t, ss_exists(dir, SS_SKILLS + "gamma/SKILL.md"), "missed install converged")
		testing.expect(t, !ss_exists(dir, SS_SKILLS + "beta"), "the intermediate version never landed")
		testing.expect_value(t, ss_table(t, dir).sync.manifest_version, "v3")
	}

	// Second reconnect: 304 for both and nothing else: no blob GET, no write,
	// no report, no notice.
	bridge_skill_usage_reset()
	gamma_path := strings.concatenate({run_a, "/", SS_SKILLS, "gamma/SKILL.md"}, context.temp_allocator)
	before, _ := os.stat(gamma_path, context.temp_allocator)
	ra = bridge_skill_sync_instance("inst_t5_rc_a", run_a, e.state_dir, bridge_skill_sync_hub_fetch, &hub, &e.cache)
	rb = bridge_skill_sync_instance("inst_t5_rc_b", run_b, e.state_dir, bridge_skill_sync_hub_fetch, &hub, &e.cache)
	testing.expect_value(t, ra.outcome, Bridge_Skill_Sync_Outcome.Unchanged)
	testing.expect_value(t, rb.outcome, Bridge_Skill_Sync_Outcome.Unchanged)
	testing.expect_value(t, ss_hub_gets, 4)
	testing.expect_value(t, ss_hub_304, 3)
	testing.expect_value(t, ss_hub_blob_gets, 1)
	after, _ := os.stat(gamma_path, context.temp_allocator)
	testing.expect(t, before.modification_time == after.modification_time, "a 304 writes nothing")
	_, reported := ss_report_items("inst_t5_rc_a")
	testing.expect(t, !reported, "a 304 queues no report")
}

// ── Queue and frame handler ─────────────────────────────────────────────────

@(private = "file")
ss_drain :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for {
		id, ok := bridge_skill_sync_pop()
		if !ok do break
		append(&out, strings.clone(id, context.temp_allocator))
		delete(id, runtime.heap_allocator()) // the queue owns heap strings
	}
	return out[:]
}

@(test)
test_skill_sync_frame_only_queues_ids :: proc(t: ^testing.T) {
	sync.mutex_lock(&ss_test_mu); defer sync.mutex_unlock(&ss_test_mu)
	_ = ss_drain()
	defer _ = ss_drain()
	// The reader path: a known, inline (unqueued) command, then the command table.
	frame :: `{"type":"skills_sync","protocol_version":1,"agent_instance_ids":["inst_q1","inst_q2","inst_q1","../x",""]}`
	spec, known := bridge_command_spec(contracts.SKILLS_SYNC_FRAME)
	testing.expect(t, known && !spec.queued, "skills_sync is a known inline command")
	testing.expect(t, !bridge_command_dispatch(nil, frame, 0), "the dispatcher hands skills_sync to the command table")
	bridge_hub_handle_command(nil, frame)
	testing.expect(t, !sync.atomic_load(&bridge_skill_sync_running), "the handler starts no work on the socket thread")
	got := ss_drain()
	testing.expect_value(t, strings.join(got, ",", context.temp_allocator), "inst_q1,inst_q2")

	// Bounded: ids past the cap wait for the next connect.
	many := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< BRIDGE_SKILL_SYNC_QUEUE_MAX + 40 do append(&many, fmt.tprintf("inst_q_%d", i))
	testing.expect_value(t, bridge_skill_sync_request(many[:]), BRIDGE_SKILL_SYNC_QUEUE_MAX)
	testing.expect_value(t, bridge_skill_sync_request(many[:1]), 0) // already queued
	testing.expect_value(t, len(ss_drain()), BRIDGE_SKILL_SYNC_QUEUE_MAX)
}

@(test)
test_skill_sync_on_connect_queues_running_instances :: proc(t: ^testing.T) {
	sync.mutex_lock(&ss_test_mu); defer sync.mutex_unlock(&ss_test_mu)
	_ = ss_drain()
	defer _ = ss_drain()
	bridge_runtime_record_launch({agent_instance_id = "inst_t5_conn_launched", run_dir = "/nonexistent/run"})
	defer bridge_runtime_remove_launch("inst_t5_conn_launched")
	bridge_skill_sync_on_connect({"inst_t5_conn_survivor", "inst_t5_conn_launched"})
	got := ss_drain()
	queued := make(map[string]bool, allocator = context.temp_allocator)
	for id in got do queued[id] = true
	testing.expect(t, queued["inst_t5_conn_launched"] && queued["inst_t5_conn_survivor"], "every running instance is queued once")
	testing.expect_value(t, len(got), len(queued))
	testing.expect(t, sync.atomic_load(&bridge_skill_sync_prune_due), "a connect schedules the state prune")
	sync.atomic_store(&bridge_skill_sync_prune_due, false)
}
