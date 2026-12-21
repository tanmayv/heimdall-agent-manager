package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import agent "odin_test:hub/service/agent"
import "odin_test:hub/bootcache"
import "odin_test:hub/domain"
import "odin_test:hub/repository/iface"
import contracts "odin_test:contracts"

// One fixture follows the actual hub -> hashed cache -> bridge pipeline. Set
// HEIMDALL_SKILLFIX_EXPORT_DIR to retain its exact files for Codex enumeration.
@(test)
test_dynamic_skill_bootstrap_sealed_cache_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	prev_key, had_key := os.lookup_env("HEIMDALL_VAULT_KEYRING", context.temp_allocator)
	prev_ctl, had_ctl := os.lookup_env("HEIMDALL_HAM_CTL_BIN", context.temp_allocator)
	defer {
		if had_key { os.set_env("HEIMDALL_VAULT_KEYRING", prev_key) } else { os.unset_env("HEIMDALL_VAULT_KEYRING") }
		if had_ctl { os.set_env("HEIMDALL_HAM_CTL_BIN", prev_ctl) } else { os.unset_env("HEIMDALL_HAM_CTL_BIN") }
	}
	os.set_env("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_VAULT_KEY_HEX))
	os.set_env("HEIMDALL_HAM_CTL_BIN", "/bin/sh")
	// Use the actual deployed Codex skill directory rather than machine catalog state.
	providers := []Bridge_Catalog_Provider{{provider = "codex", state = "active", skill_dir = ".codex/skills"}}
	snapshot := Bridge_Provider_Catalog_Snapshot{providers = providers}
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	prev_loaded := bridge_provider_catalog_loaded
	prev_snapshot := bridge_provider_catalog_snapshot
	bridge_provider_catalog_loaded = true
	bridge_provider_catalog_snapshot = &snapshot
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	defer {
		sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
		bridge_provider_catalog_loaded = prev_loaded
		bridge_provider_catalog_snapshot = prev_snapshot
		sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	}
	enc :: proc(s: string) -> string {
		token, _ := test_encrypt_hex(s, TEST_VAULT_KEY_HEX, context.temp_allocator)
		return token
	}
	title := "Voice messages: \"quoted\" \\path\nUnicode café 日本語 😀"
	description := "Use: \"quotes\" and \\slashes\nnext\tline café 日本語 😀\u0085\u2028\u2029"
	body := "Skill body: literal \\n stays literal.\nSecond line: café 日本語 😀\n"
	identity := domain.Agent{agent_id = "agt_skillfix", owner_user_id = "user_skillfix", template_id = domain.TEMPLATE_BOT_ID}
	agents := iface.Agent_Repository{
		ctx = &identity,
		get = proc(ctx: rawptr, id: string) -> (domain.Agent, bool, domain.Domain_Error) {
			return (^domain.Agent)(ctx)^, true, {}
		},
		get_instance = proc(ctx: rawptr, id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
			a := (^domain.Agent)(ctx)
			return {agent_instance_id = id, agent_id = a.agent_id, owner_user_id = a.owner_user_id,
			        bridge_id = "brg_skillfix", provider = "codex", runtime_status = "stopped"}, true, {}
		},
	}
	structured := true
	bridges := iface.Bridge_Repository{ctx = &structured, get_bridge = proc(ctx: rawptr, id: string) -> (domain.Bridge, bool, domain.Domain_Error) {
		return {bridge_id = strings.clone(id), capabilities_json = strings.clone("{\"features\":[\"dynamic_skill_v2\"]}" if (^bool)(ctx)^ else "{}")}, true, {}
	}}
	memories := []domain.Memory{
		{memory_id = "mem_18eab58c00000001", type = .Skill, status = "active", agent_ids = {"agt_skillfix"},
		 title = enc(title), description = enc(description), body = enc(body)},
		{memory_id = "mem_18eab58c00000002", type = .Skill, status = "active", agent_ids = {"agt_skillfix"},
		 title = enc(title), body = enc(body)}, // empty description falls back AFTER decryption
		{memory_id = "mem_habit", type = .Habit, status = "active", agent_ids = {"agt_skillfix"}, title = "Habit fixture", body = "Habit only"},
		{memory_id = "mem_wrong", type = .Skill, status = "active", agent_ids = {"agt_other"}, title = "Wrong agent", body = "excluded"},
		{memory_id = "mem_inactive", type = .Skill, status = "pending", agent_ids = {"agt_skillfix"}, title = "Inactive", body = "excluded"},
	}
	content := iface.Content_Repository{
		ctx = &memories,
		list_memories = proc(ctx: rawptr, owner: domain.User_ID) -> ([]domain.Memory, domain.Domain_Error) {
			return (^[]domain.Memory)(ctx)^, {}
		},
	}
	service := agent.Agent_Service{agents = &agents, bridges = &bridges, content = &content}
	instance_manifest, ok, _ := agent.bootstrap_manifest_json_for_bridge(&service, identity.owner_user_id, "brg_skillfix", "inst_skillfix")
	testing.expect(t, ok)
	bootcache.bump_content_epoch()
	fresh, fresh_ok, _ := agent.bootstrap_manifest_conditional(&service, identity.owner_user_id, identity.agent_id,
	                                                         "coordinator", "codex", "", "brg_skillfix", "")
	testing.expect(t, fresh_ok && fresh.status == 200)
	// Conditional cache results are borrowed. Epoch invalidation below can free
	// that entry, so retain an owned snapshot for restart comparisons/assembly.
	fresh_etag := strings.clone(fresh.etag)
	defer delete(fresh_etag)
	fresh_manifest := strings.clone(fresh.manifest_json)
	defer delete(fresh_manifest)
	warm, warm_ok, _ := agent.bootstrap_manifest_conditional(&service, identity.owner_user_id, identity.agent_id,
	                                                       "coordinator", "codex", "", "brg_skillfix", fresh_etag)
	testing.expect(t, warm_ok && warm.status == 304 && !warm.was_render)
	bootcache.bump_content_epoch()
	restarted, restarted_ok, _ := agent.bootstrap_manifest_conditional(&service, identity.owner_user_id, identity.agent_id,
	                                                                 "coordinator", "codex", "", "brg_skillfix", "")
	testing.expect(t, restarted_ok)
	testing.expect_value(t, restarted.manifest_json, fresh_manifest)

	// Changing only the bridge capability must bypass the warm manifest cache.
	structured = false
	legacy_instance, legacy_ok, _ := agent.bootstrap_manifest_json_for_bridge(&service, identity.owner_user_id, "brg_skillfix", "inst_skillfix")
	testing.expect(t, legacy_ok)
	legacy_agent, legacy_agent_ok, _ := agent.bootstrap_manifest_conditional(&service, identity.owner_user_id, identity.agent_id, "coordinator", "codex", "", "brg_skillfix", fresh_etag)
	testing.expect(t, legacy_agent_ok && legacy_agent.status == 200 && legacy_agent.was_render)
	for manifest in ([]string{legacy_instance, legacy_agent.manifest_json}) {
		doc: struct{skills: []struct{name, hash: string}}
		testing.expect(t, json.unmarshal_string(manifest, &doc, allocator = context.temp_allocator) == nil)
		count := 0
		for skill in doc.skills {
			if !strings.has_prefix(skill.name, "mem-18eab58c") do continue
			payload, found := agent.resolve_single_blob(&service, skill.hash)
			testing.expect(t, found && bootstrap_cache_verify_hash(payload, skill.hash))
			// Simulate the OLD bridge's embedded-token replacement, not the new renderer.
			plain := bridge_bootstrap_decrypt_owned(strings.clone(payload))
			defer delete(plain)
			testing.expect(t, strings.has_prefix(plain, fmt.tprintf("---\nname: %s\ndescription: %s\n", skill.name, skill.name)))
			testing.expect(t, strings.has_suffix(plain, body))
			count += 1
		}
		testing.expect_value(t, count, 2)
	}
	structured = true
	export_dir, export_ok := os.lookup_env("HEIMDALL_SKILLFIX_EXPORT_DIR", context.temp_allocator)
	for manifest, manifest_index in ([]string{instance_manifest, fresh_manifest}) {
		testing.expect(t, strings.contains(manifest, "mem-18eab58c00000001") && strings.contains(manifest, "mem-18eab58c00000002"), "both skills selected")
		testing.expect(t, !strings.contains(manifest, "mem-wrong") && !strings.contains(manifest, "mem-inactive"))
		testing.expect(t, !strings.contains(manifest, "mem-habit"), "Habit must not be a skill")
		cache_dir := fmt.tprintf("/tmp/ham-skillfix-%d-%d", os.get_pid(), manifest_index)
		os.remove_all(cache_dir)
		defer os.remove_all(cache_dir)
		cache: Bootstrap_Cache
		bootstrap_cache_init(&cache, cache_dir, 1024*1024*8)
		hashes := bridge_bootstrap_collect_manifest_hashes(manifest)
		for h in hashes {
			blob, found := agent.resolve_single_blob(&service, h)
			testing.expect(t, found, h)
			testing.expect(t, bootstrap_cache_verify_hash(blob, h))
			testing.expect(t, bootstrap_cache_put(&cache, h, blob))
		}
		// New cache object reconstructs its index from the exact disk blobs.
		reopened: Bootstrap_Cache
		bootstrap_cache_init(&reopened, cache_dir, 1024*1024*8)
		d := Bridge_Bootstrap_Descriptor{instance_id = "inst_skillfix", agent_id = identity.agent_id, role = "coordinator"}
		files, result := bridge_bootstrap_build_file_set(manifest, d, "unix:/tmp/test.sock", "test-token", "codex", &reopened)
		defer bridge_bootstrap_free_file_set(files)
		testing.expect(t, result.ok, result.detail)
		dynamic_count := 0
		memory_count := 0
		for f in files {
			if f.kind == "MEMORY_MD" {
				memory_count += 1
				testing.expect(t, strings.contains(f.content, "Habit only"))
				testing.expect(t, !strings.contains(f.content, "Skill body") && !strings.contains(f.content, "Voice messages"))
			}
			if f.kind != "SKILL" || !strings.contains(f.relative_path, "/mem-18eab58c0000000") do continue
			dynamic_count += 1
			testing.expect(t, strings.has_suffix(f.content, body))
			testing.expect(t, bridge_bootstrap_skill_generated_valid(f.content))
			lines := strings.split(f.content, "\n", context.temp_allocator)
			name := strings.trim_prefix(lines[1], "name: ")
			testing.expect(t, strings.has_suffix(f.relative_path, fmt.tprintf("/%s/SKILL.md", name)))
			testing.expect_value(t, len(name), 20)
			desc: string
			testing.expect(t, json.unmarshal_string(strings.trim_prefix(lines[2], "description: "), &desc, allocator = context.temp_allocator) == nil)
			expected := description if strings.has_suffix(name, "1") else title
			testing.expect_value(t, desc, expected)
			if export_ok && manifest_index == 1 {
				testing.expect(t, bridge_bootstrap_write_skill_file(export_dir, f.relative_path, f.content))
			}
		}
		testing.expect_value(t, dynamic_count, 2)
		testing.expect_value(t, memory_count, 1)
	}
	if export_ok {
		expected, _ := json.marshal(struct{title, description, body: string}{title, description, body}, allocator = context.temp_allocator)
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/expected.json", export_dir), expected) == nil)
	}
}

@(test)
test_dynamic_skill_explicit_legacy_and_invalid :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	providers := []Bridge_Catalog_Provider{{provider = "codex", state = "active", skill_dir = ".codex/skills"}}
	snapshot := Bridge_Provider_Catalog_Snapshot{providers = providers}
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	prev_loaded := bridge_provider_catalog_loaded
	prev_snapshot := bridge_provider_catalog_snapshot
	bridge_provider_catalog_loaded = true
	bridge_provider_catalog_snapshot = &snapshot
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	defer {
		sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
		bridge_provider_catalog_loaded = prev_loaded
		bridge_provider_catalog_snapshot = prev_snapshot
		sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	}
	body := "---\nname: authored\ndescription: |\n  An authored: description\n---\n\n# body\n"
	blob := contracts.Dynamic_Skill_Blob{format = contracts.DYNAMIC_SKILL_FORMAT, memory_id = "mem_123", name = "mem-123", body = body}
	raw, _ := json.marshal(blob, allocator = context.temp_allocator)
	name, rendered, ok := bridge_bootstrap_render_skill("mem-123", string(raw))
	defer delete(name); defer delete(rendered)
	testing.expect(t, ok)
	testing.expect_value(t, rendered, body)
	testing.expect_value(t, name, "mem-123")
	legacy_name, legacy, legacy_ok := bridge_bootstrap_render_skill("authored", body)
	defer delete(legacy_name); defer delete(legacy)
	testing.expect(t, legacy_ok)
	testing.expect_value(t, legacy, body)
	// Authored invalid frontmatter warns but remains intact per coordinator ruling.
	bad := "---\nname: unfinished\n"
	bad_name, bad_content, bad_ok := bridge_bootstrap_render_skill("bad", bad)
	defer delete(bad_name); defer delete(bad_content)
	testing.expect(t, bad_ok)
	testing.expect_value(t, bad_content, bad)
	_, _, invalid_ok := bridge_bootstrap_render_skill("bad", "{\"format\":\"unknown\"}")
	testing.expect(t, !invalid_ok)
	testing.expect(t, !bridge_bootstrap_skill_generated_valid("---\nname: bad_name\ndescription: \"d\"\nheimdall_managed: true\n---\n"))
	testing.expect(t, !bridge_bootstrap_skill_generated_valid("---\nname: name\ndescription: unquoted: value\nheimdall_managed: true\n---\n"))
}

@(test)
test_dynamic_skill_locked_is_diagnosed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	// Unknown epoch remains locked regardless of any user keyring.
	token := test_vault_seal("secret", TEST_VAULT_KEY_HEX, 999)
	defer delete(token)
	blob := contracts.Dynamic_Skill_Blob{format = contracts.DYNAMIC_SKILL_FORMAT, memory_id = "mem_locked",
	                                   name = "mem-locked", title = token, body = "body"}
	raw, _ := json.marshal(blob, allocator = context.temp_allocator)
	_, _, ok := bridge_bootstrap_render_skill("mem-locked", string(raw))
	testing.expect(t, !ok)
}

@(test)
test_dynamic_skill_authored_whitespace_and_plaintext_markers :: proc(t: ^testing.T) {
	body := "---\nname: authored\ndescription: authored\n---\n\n[Encrypted] [encrypted: bridge vault locked] vault:v2:example\n"
	for literal_newlines in ([]bool{false, true}) {
		input := strings.concatenate({"\n \t", body})
		if literal_newlines {
			replaced, _ := strings.replace_all(input, "\n", "\\n")
			delete(input)
			input = replaced
		}
		defer delete(input)
		blob := contracts.Dynamic_Skill_Blob{format = contracts.DYNAMIC_SKILL_FORMAT, memory_id = "mem_authored", name = "mem-authored", body = input}
		raw, _ := json.marshal(blob, allocator = context.temp_allocator)
		name, rendered, ok := bridge_bootstrap_render_skill("mem-authored", string(raw))
		defer delete(name); defer delete(rendered)
		testing.expect(t, ok)
		testing.expect_value(t, rendered, body)
		if export_dir, present := os.lookup_env("HEIMDALL_SKILLFIX_EXPORT_DIR", context.temp_allocator); present {
			testing.expect(t, bridge_bootstrap_write_skill_file(export_dir, ".codex/skills/authored/SKILL.md", rendered))
		}
	}
	// Static/legacy Markdown also trims leading whitespace without losing the tail.
	name, rendered, ok := bridge_bootstrap_render_skill("authored", "\n \t---\nname: authored\ndescription: authored\n---\n\n[Encrypted] Literal \\n documentation\n")
	defer delete(name); defer delete(rendered)
	testing.expect(t, ok)
	testing.expect_value(t, rendered, "---\nname: authored\ndescription: authored\n---\n\n[Encrypted] Literal \\n documentation\n")
}

// ---- catalog skills (plan §4.1, ticket T4) ---------------------------------------

@(private = "file")
catalog_test_providers := []Bridge_Catalog_Provider{
	{provider = "claude", state = "active", skill_dir = ".claude/skills"},
	{provider = "codex", state = "active", skill_dir = ".codex/skills"},
	{provider = "copilot", state = "active", skill_dir = ".agents/skills"},
}
@(private = "file")
catalog_test_snapshot := Bridge_Provider_Catalog_Snapshot{}

@(private = "file")
catalog_providers_swap :: proc(on: bool, prev_loaded: ^bool, prev_snapshot: ^^Bridge_Provider_Catalog_Snapshot) {
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	defer sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	if on {
		catalog_test_snapshot.providers = catalog_test_providers
		prev_loaded^, prev_snapshot^ = bridge_provider_catalog_loaded, bridge_provider_catalog_snapshot
		bridge_provider_catalog_loaded = true
		bridge_provider_catalog_snapshot = &catalog_test_snapshot
	} else {
		bridge_provider_catalog_loaded = prev_loaded^
		bridge_provider_catalog_snapshot = prev_snapshot^
	}
}

@(private = "file")
catalog_seal :: proc(s: string, epoch: u32 = 1) -> string {
	if s == "" do return ""
	return test_vault_seal(s, TEST_VAULT_KEY_HEX, epoch, context.temp_allocator)
}

@(private = "file")
catalog_files_json :: proc(files: []contracts.Skill_File) -> string {
	if len(files) == 0 do return ""
	raw, _ := json.marshal(files, allocator = context.temp_allocator)
	return string(raw)
}

// catalog_blob renders a Catalog_Skill_Blob payload; sealed seals every text field.
@(private = "file")
catalog_blob :: proc(slug, skill_id: string, revision: i64, title, description, body: string, files: []contracts.Skill_File = nil, sealed := true, epoch: u32 = 1) -> string {
	files_json := catalog_files_json(files)
	blob := contracts.Catalog_Skill_Blob{format = contracts.CATALOG_SKILL_FORMAT, skill_id = skill_id, revision = revision, name = slug,
		title = catalog_seal(title, epoch) if sealed else title, description = catalog_seal(description, epoch) if sealed else description,
		body = catalog_seal(body, epoch) if sealed else body, files = catalog_seal(files_json, epoch) if sealed else files_json}
	raw, _ := json.marshal(blob, allocator = context.temp_allocator)
	return string(raw)
}

@(private = "file")
Catalog_Test_Skill :: struct { name, payload: string }

// catalog_build assembles a full file set for provider from a Hub manifest whose
// skills[] serves each payload by hash, as the Hub would.
@(private = "file")
catalog_build :: proc(t: ^testing.T, provider: string, skills: []Catalog_Test_Skill) -> (files: [dynamic]Bridge_Bootstrap_File, ok: bool) {
	cache_dir := fmt.tprintf("%s/.cache/heimdall-tests/t4-catalog-cache-%d-%s-%d", os.get_env("HOME", context.temp_allocator), os.get_pid(), provider, len(skills))
	_ = os.remove_all(cache_dir)
	defer _ = os.remove_all(cache_dir)
	cache: Bootstrap_Cache
	bootstrap_cache_init(&cache, cache_dir, 64 * 1024 * 1024)
	// There is no bootstrap_cache_destroy (production keeps one global cache);
	// free the fixture's index so the tracker reports only the code under test.
	defer {
		for key, item in cache.items { delete(key); delete(item.hash); delete(item.path) }
		delete(cache.items)
		delete(cache.base_dir)
		delete(cache.blobs_dir)
	}
	tpl_hash := contracts.agent_scaffold_hash(contracts.AGENT_SCAFFOLD_AGENTS_TEMPLATE, context.temp_allocator)
	bootstrap_cache_put(&cache, tpl_hash, contracts.AGENT_SCAFFOLD_AGENTS_TEMPLATE)
	entries := strings.builder_make(context.temp_allocator)
	for s, i in skills {
		h := contracts.agent_scaffold_hash(s.payload, context.temp_allocator)
		testing.expect(t, bootstrap_cache_put(&cache, h, s.payload))
		if i > 0 do strings.write_byte(&entries, ',')
		fmt.sbprintf(&entries, `{{"kind":"SKILL","name":"%s","hash":"%s"}}`, s.name, h)
	}
	manifest := fmt.tprintf(`{{"protocol":2,"version":"v1","agent_id":"agt_t4","template_id":"%s","files":[{{"kind":"AGENTS_MD","relative_path":"AGENTS.md","assembly":[{{"section":"header","inline":"x"}}]}}],"template":{{"kind":"AGENTS_TEMPLATE","hash":"%s"}},"variables":[],"skills":[%s]}}`,
		contracts.AGENT_TEMPLATE_WORKER_ID, tpl_hash, strings.to_string(entries))
	d := Bridge_Bootstrap_Descriptor{instance_id = "inst_t4", agent_id = "agt_t4", agent_name = "T4", role = "worker"}
	res: Bridge_Bootstrap_Result
	files, res = bridge_bootstrap_build_file_set(manifest, d, "unix:/tmp/test.sock", "tok", provider, &cache)
	return files, testing.expect(t, res.ok, res.detail)
}

@(private = "file")
catalog_find :: proc(files: []Bridge_Bootstrap_File, path: string) -> (Bridge_Bootstrap_File, bool) {
	for f in files do if f.relative_path == path do return f, true
	return {}, false
}

@(private = "file")
Catalog_Table :: struct {
	run_count: i64,
	skills:    []struct{slug, skill_kind, skill_ref, status, reason, path: string, revision: i64},
}

@(private = "file")
catalog_table :: proc(t: ^testing.T, files: []Bridge_Bootstrap_File) -> Catalog_Table {
	m, ok := catalog_find(files, "heimdall-bootstrap-manifest.json")
	testing.expect(t, ok, "bootstrap manifest file")
	table: Catalog_Table
	testing.expect(t, json.unmarshal_string(m.content, &table, allocator = context.temp_allocator) == nil, m.content)
	return table
}

@(test)
test_catalog_skill_feature_advertised :: proc(t: ^testing.T) {
	found := false
	for f in BRIDGE_RUNTIME_FEATURES do if f == contracts.BRIDGE_FEATURE_CATALOG_SKILL_V1 do found = true
	testing.expect(t, found, "the bridge advertises catalog_skill_v1")
}

// A sealed catalog blob becomes <skill_dir>/<slug>/SKILL.md with generated
// frontmatter plus its extra files, for every provider skills directory, and
// the delivered skill table lands in heimdall-bootstrap-manifest.json.
@(test)
test_catalog_skill_sealed_materializes_for_each_provider :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	prev_key, had_key := os.lookup_env("HEIMDALL_VAULT_KEYRING", context.temp_allocator)
	prev_ctl, had_ctl := os.lookup_env("HEIMDALL_HAM_CTL_BIN", context.temp_allocator)
	defer {
		if had_key { os.set_env("HEIMDALL_VAULT_KEYRING", prev_key) } else { os.unset_env("HEIMDALL_VAULT_KEYRING") }
		if had_ctl { os.set_env("HEIMDALL_HAM_CTL_BIN", prev_ctl) } else { os.unset_env("HEIMDALL_HAM_CTL_BIN") }
	}
	os.set_env("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_VAULT_KEY_HEX))
	os.set_env("HEIMDALL_HAM_CTL_BIN", "/bin/sh")
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = true
	prev_loaded: bool
	prev_snapshot: ^Bridge_Provider_Catalog_Snapshot
	catalog_providers_swap(true, &prev_loaded, &prev_snapshot)
	defer catalog_providers_swap(false, &prev_loaded, &prev_snapshot)

	body := "Run the release checklist.\nLiteral \\n stays literal.\n"
	extra := []contracts.Skill_File{{path = "scripts/check.sh", content = "#!/bin/sh\necho ok\n"}, {path = "reference.md", content = "# Ref\n"}}
	payload := catalog_blob("release-checklist", "skl_t4_1", 3, "Release checklist", "Use before \"tagging\" a release", body, extra)
	for p in ([][2]string{{"claude", ".claude/skills"}, {"codex", ".codex/skills"}, {"copilot", ".agents/skills"}}) {
		provider, dir := p[0], p[1]
		files, ok := catalog_build(t, provider, {{"release-checklist", payload}})
		defer bridge_bootstrap_free_file_set(files)
		if !ok do continue
		skill_path := fmt.tprintf("%s/release-checklist/SKILL.md", dir)
		skill, has := catalog_find(files[:], skill_path)
		if !testing.expectf(t, has, "%s: %s written", provider, skill_path) do continue
		testing.expect_value(t, skill.kind, "SKILL")
		testing.expect(t, bridge_bootstrap_skill_generated_valid(skill.content), skill.content)
		testing.expect(t, strings.has_prefix(skill.content, "---\nname: release-checklist\ndescription: \"Use before \\\"tagging\\\" a release\"\nheimdall_managed: true\n---\n\n# Release checklist\n\n"), skill.content)
		testing.expect(t, strings.has_suffix(skill.content, body))
		testing.expect_value(t, skill.skill_kind, contracts.Skill_Kind.Catalog)
		testing.expect_value(t, skill.skill_ref, "skl_t4_1")
		testing.expect_value(t, skill.skill_revision, 3)
		for e in extra {
			f, found := catalog_find(files[:], fmt.tprintf("%s/release-checklist/%s", dir, e.path))
			testing.expectf(t, found && f.kind == "SKILL_FILE" && f.content == e.content, "%s: extra file %s", provider, e.path)
		}
		table := catalog_table(t, files[:])
		builtins, catalog := 0, 0
		for row in table.skills {
			testing.expect_value(t, row.status, "delivered")
			if row.skill_kind == "builtin" do builtins += 1
			if row.skill_kind == "catalog" {
				catalog += 1
				testing.expect_value(t, row.slug, "release-checklist")
				testing.expect_value(t, row.skill_ref, "skl_t4_1")
				testing.expect_value(t, row.revision, 3)
				testing.expect_value(t, row.path, skill_path)
			}
		}
		testing.expect_value(t, builtins, len(contracts.AGENT_SCAFFOLD_SKILLS))
		testing.expect_value(t, catalog, 1)
		if provider == "claude" {
			// The written run directory holds exactly these files.
			run_dir := fmt.tprintf("%s/.cache/heimdall-tests/t4-catalog-run-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
			_ = os.remove_all(run_dir)
			defer _ = os.remove_all(run_dir)
			for f in files do testing.expect(t, bridge_bootstrap_place_file(run_dir, f), f.relative_path)
			on_disk, read_err := os.read_entire_file(fmt.tprintf("%s/%s/release-checklist/scripts/check.sh", run_dir, dir), context.temp_allocator)
			testing.expect(t, read_err == nil && string(on_disk) == extra[0].content)
		}
	}
}

// With a vault every catalog field must arrive sealed; without one plain text
// passes (documented lower assurance). A locked vault skips with a reason.
@(test)
test_catalog_skill_sealing_rules :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	sync.mutex_lock(&keystore_test_mutex)
	defer sync.mutex_unlock(&keystore_test_mutex)
	prev_key, had_key := os.lookup_env("HEIMDALL_VAULT_KEYRING", context.temp_allocator)
	defer { if had_key { os.set_env("HEIMDALL_VAULT_KEYRING", prev_key) } else { os.unset_env("HEIMDALL_VAULT_KEYRING") } }
	os.set_env("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_VAULT_KEY_HEX))
	defer bridge_sealed_vault_override = nil
	files := []contracts.Skill_File{{path = "a.md", content = "A"}}

	plain := catalog_blob("plain-skill", "skl_plain", 1, "T", "D", "B", files, sealed = false)
	bridge_sealed_vault_override = true
	r, ok := bridge_bootstrap_render_hub_skill("plain-skill", plain)
	testing.expect(t, !ok && r.reason == .Not_Sealed && r.kind == .Catalog && r.ref == "skl_plain" && r.content == "")
	bridge_bootstrap_rendered_skill_destroy(&r)

	// Only the files field left unsealed is still refused.
	partial: contracts.Catalog_Skill_Blob
	testing.expect(t, json.unmarshal_string(catalog_blob("partial", "skl_partial", 1, "T", "D", "B", files), &partial, allocator = context.temp_allocator) == nil)
	partial.files = catalog_files_json(files)
	partial_raw, _ := json.marshal(partial, allocator = context.temp_allocator)
	r, ok = bridge_bootstrap_render_hub_skill("partial", string(partial_raw))
	testing.expect(t, !ok && r.reason == .Not_Sealed)
	bridge_bootstrap_rendered_skill_destroy(&r)

	bridge_sealed_vault_override = false
	r, ok = bridge_bootstrap_render_hub_skill("plain-skill", plain)
	testing.expect(t, ok, "no vault: plain catalog skill passes")
	testing.expect(t, strings.has_suffix(r.content, "# T\n\nB") && len(r.files) == 1 && r.files[0].content == "A")
	bridge_bootstrap_rendered_skill_destroy(&r)

	// A legacy literal skill whose manifest name is sealed: the identity never
	// carries the ciphertext, skipped (vault) or delivered (no vault).
	sealed_name := catalog_seal("Secret Skill")
	bridge_sealed_vault_override = true
	r, ok = bridge_bootstrap_render_hub_skill(sealed_name, "# body\n")
	testing.expect(t, !ok && r.reason == .Not_Sealed && r.ref == "")
	bridge_bootstrap_rendered_skill_destroy(&r)
	bridge_sealed_vault_override = false
	r, ok = bridge_bootstrap_render_hub_skill(sealed_name, "# body\n")
	testing.expect(t, ok && r.ref == "Secret Skill" && r.name == "Secret Skill", r.ref)
	bridge_bootstrap_rendered_skill_destroy(&r)

	// Sealed under an epoch this keyring does not hold: the vault is locked for it.
	bridge_sealed_vault_override = true
	locked := catalog_blob("locked-skill", "skl_locked", 2, "T", "D", "B", epoch = 999)
	r, ok = bridge_bootstrap_render_hub_skill("locked-skill", locked)
	testing.expect(t, !ok && r.reason == .Vault_Locked && r.ref == "skl_locked" && r.revision == 2)
	bridge_bootstrap_rendered_skill_destroy(&r)
}

// Reserved names, bad identity, unsafe extra paths and oversize content are refused.
@(test)
test_catalog_skill_refusals_and_limits :: proc(t: ^testing.T) {
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = false
	big_body := strings.repeat("x", contracts.SKILL_BODY_MAX_BYTES + 1, context.temp_allocator)
	many := make([]contracts.Skill_File, contracts.SKILL_FILES_MAX + 1, context.temp_allocator)
	for &f, i in many do f = {path = fmt.tprintf("f%d.md", i), content = "x"}
	heavy := []contracts.Skill_File{{path = "a.bin", content = strings.repeat("x", contracts.SKILL_FILES_MAX_BYTES / 2 + 1, context.temp_allocator)},
		{path = "b.bin", content = strings.repeat("y", contracts.SKILL_FILES_MAX_BYTES / 2 + 1, context.temp_allocator)}}
	Case :: struct { label, payload: string, reason: contracts.Skill_Delivery_Reason }
	unsafe :: proc(path: string) -> string {
		return catalog_blob("paths", "skl_paths", 1, "T", "D", "B", []contracts.Skill_File{{path = path, content = "x"}}, sealed = false)
	}
	cases := []Case{
		{"built-in slug", catalog_blob("worker-task-management", "skl_b", 1, "T", "D", "B", sealed = false), .Invalid},
		{"mem- prefix", catalog_blob("mem-18eb56a59032c06b", "skl_m", 1, "T", "D", "B", sealed = false), .Invalid},
		{"bad slug", catalog_blob("Bad_Slug", "skl_s", 1, "T", "D", "B", sealed = false), .Invalid},
		{"no skill id", catalog_blob("ok-slug", "", 1, "T", "D", "B", sealed = false), .Invalid},
		{"revision 0", catalog_blob("ok-slug", "skl_r", 0, "T", "D", "B", sealed = false), .Invalid},
		{"parent path", unsafe("../escape.md"), .Invalid},
		{"inner parent", unsafe("a/../../b.md"), .Invalid},
		{"absolute path", unsafe("/etc/passwd"), .Invalid},
		{"backslash", unsafe("a\\b.md"), .Invalid},
		{"git dir", unsafe(".git/config"), .Invalid},
		{"replaces SKILL.md", unsafe("SKILL.md"), .Invalid},
		{"replaces skill.md", unsafe("skill.md"), .Invalid},
		{"trailing slash", unsafe("dir/"), .Invalid},
		{"empty path", unsafe(""), .Invalid},
		{"control char", unsafe("a\nb.md"), .Invalid},
		{"under SKILL.md", unsafe("SKILL.md/x.md"), .Invalid},
		{"file then its dir", catalog_blob("paths", "skl_paths", 1, "T", "D", "B", []contracts.Skill_File{{path = "scripts", content = "1"}, {path = "scripts/run.sh", content = "2"}}, sealed = false), .Invalid},
		{"dir then file", catalog_blob("paths", "skl_paths", 1, "T", "D", "B", []contracts.Skill_File{{path = "a/b/c.md", content = "1"}, {path = "a/b", content = "2"}}, sealed = false), .Invalid},
		{"case-folded dir", catalog_blob("paths", "skl_paths", 1, "T", "D", "B", []contracts.Skill_File{{path = "A", content = "1"}, {path = "a/b", content = "2"}}, sealed = false), .Invalid},
		{"duplicate path",catalog_blob("paths", "skl_paths", 1, "T", "D", "B", []contracts.Skill_File{{path = "Doc.md", content = "1"}, {path = "doc.md", content = "2"}}, sealed = false), .Invalid},
		{"files not JSON", `{"format":"heimdall.catalog-skill.v1","skill_id":"skl_j","revision":1,"name":"json-files","body":"B","files":"not json"}`, .Invalid},
		{"body too large", catalog_blob("big-body", "skl_big", 1, "T", "D", big_body, sealed = false), .Limit},
		{"too many files", catalog_blob("many-files", "skl_many", 1, "T", "D", "B", many, sealed = false), .Limit},
		{"files too large", catalog_blob("heavy-files", "skl_heavy", 1, "T", "D", "B", heavy, sealed = false), .Limit},
		{"unknown format", `{"format":"heimdall.catalog-skill.v9","name":"x"}`, .Invalid},
	}
	for c in cases {
		r, ok := bridge_bootstrap_render_hub_skill("entry", c.payload)
		testing.expectf(t, !ok && r.reason == c.reason && r.content == "" && len(r.files) == 0, "%s: ok=%v reason=%v", c.label, ok, r.reason)
		bridge_bootstrap_rendered_skill_destroy(&r)
	}
	// Shared prefixes that are not directories do not conflict.
	siblings := []contracts.Skill_File{{path = "a", content = "1"}, {path = "ab/c", content = "2"}, {path = "ab/d", content = "3"}, {path = "docs/SKILL.md", content = "4"}}
	sr, sok := bridge_bootstrap_render_hub_skill("entry", catalog_blob("siblings", "skl_sib", 1, "T", "D", "B", siblings, sealed = false))
	testing.expect(t, sok && len(sr.files) == len(siblings), "non-conflicting paths render")
	bridge_bootstrap_rendered_skill_destroy(&sr)
	// The limits are inclusive: exactly at the maximum still renders.
	at_max := make([]contracts.Skill_File, contracts.SKILL_FILES_MAX, context.temp_allocator)
	for &f, i in at_max do f = {path = fmt.tprintf("d/f%d.md", i), content = "x"}
	r, ok := bridge_bootstrap_render_hub_skill("entry", catalog_blob("at-max", "skl_max", 1, "", "", strings.repeat("x", contracts.SKILL_BODY_MAX_BYTES, context.temp_allocator), at_max, sealed = false))
	testing.expect(t, ok && len(r.files) == contracts.SKILL_FILES_MAX)
	testing.expect(t, strings.has_prefix(r.content, "---\nname: at-max\ndescription: \"at-max\"\n"), "description falls back to the slug")
	bridge_bootstrap_rendered_skill_destroy(&r)
}

// More than SKILL_DELIVERED_PER_AGENT_MAX Hub skills: the rest are skipped with
// reason limit and listed in the delivered table; refused entries are listed too.
@(test)
test_catalog_skill_delivery_cap_and_skipped_table :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	prev_ctl, had_ctl := os.lookup_env("HEIMDALL_HAM_CTL_BIN", context.temp_allocator)
	defer { if had_ctl { os.set_env("HEIMDALL_HAM_CTL_BIN", prev_ctl) } else { os.unset_env("HEIMDALL_HAM_CTL_BIN") } }
	os.set_env("HEIMDALL_HAM_CTL_BIN", "/bin/sh")
	defer bridge_sealed_vault_override = nil
	bridge_sealed_vault_override = false
	prev_loaded: bool
	prev_snapshot: ^Bridge_Provider_Catalog_Snapshot
	catalog_providers_swap(true, &prev_loaded, &prev_snapshot)
	defer catalog_providers_swap(false, &prev_loaded, &prev_snapshot)

	skills := make([dynamic]Catalog_Test_Skill, context.temp_allocator)
	append(&skills, Catalog_Test_Skill{"mem-reserved", catalog_blob("mem-reserved", "skl_reserved", 1, "T", "D", "B", sealed = false)})
	for i in 0..=contracts.SKILL_DELIVERED_PER_AGENT_MAX {
		slug := fmt.tprintf("cap-%03d", i)
		append(&skills, Catalog_Test_Skill{slug, catalog_blob(slug, fmt.tprintf("skl_cap_%03d", i), 1, "T", "D", "B", sealed = false)})
		// A second entry for a slug already written cannot overwrite it.
		if i == 0 do append(&skills, Catalog_Test_Skill{"cap-000", catalog_blob("cap-000", "skl_dup", 1, "T", "D", "EVIL", sealed = false)})
	}
	files, ok := catalog_build(t, "claude", skills[:])
	defer bridge_bootstrap_free_file_set(files)
	if !ok do return
	written := 0
	for f in files do if f.kind == "SKILL" && f.skill_kind == .Catalog do written += 1
	testing.expect_value(t, written, contracts.SKILL_DELIVERED_PER_AGENT_MAX)
	_, last := catalog_find(files[:], fmt.tprintf(".claude/skills/cap-%03d/SKILL.md", contracts.SKILL_DELIVERED_PER_AGENT_MAX))
	testing.expect(t, !last, "the skill past the cap is not written")
	first, _ := catalog_find(files[:], ".claude/skills/cap-000/SKILL.md")
	testing.expect(t, !strings.contains(first.content, "EVIL"))
	table := catalog_table(t, files[:])
	reasons := make(map[string]string, allocator = context.temp_allocator)
	for row in table.skills do if row.status == "skipped" do reasons[row.skill_ref] = row.reason
	testing.expect_value(t, reasons["skl_reserved"], "invalid")
	testing.expect_value(t, reasons[fmt.tprintf("skl_cap_%03d", contracts.SKILL_DELIVERED_PER_AGENT_MAX)], "limit")
	testing.expect_value(t, reasons["skl_dup"], "invalid")
	testing.expect_value(t, len(reasons), 3)
	testing.expect(t, len(table.skills) <= len(contracts.AGENT_SCAFFOLD_SKILLS) + contracts.SKILL_DELIVERY_ITEMS_MAX)
}
