package agent

// Catalog skills in the bootstrap manifest (docs/plans/skills-catalog-and-usage.md
// §4.1, ticket T3): feature gate, scope resolution, the cached path, the
// per-agent cap, and blobs served from the database rather than the fragment
// cache.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import skill_service "odin_test:hub/service/skill"
import vault "odin_test:lib/vault"

// Tests that read fragment-cache entries take this shared; the eviction test
// takes it exclusively while it overfills the cache.
fragment_cache_test_lock: sync.RW_Mutex

@(private = "file")
CATALOG_FEATURES :: `{"features":["dynamic_skill_v2","catalog_skill_v1"]}`
@(private = "file")
LEGACY_FEATURES :: `{"features":["dynamic_skill_v2"]}`

@(private = "file")
Catalog_Fixture :: struct {
	conn:          sqlite.Conn,
	skills_impl:   sqlite.Skill_Repo_SQLite,
	skills_repo:   iface.Skill_Repository,
	content_impl:  sqlite.Content_Repo_SQLite,
	content:       iface.Content_Repository,
	agents_impl:   sqlite.Agent_Repo_SQLite,
	agents:        iface.Agent_Repository,
	projects_impl: sqlite.Project_Repo_SQLite,
	projects:      iface.Project_Repository,
	bridges:       iface.Bridge_Repository,
	clock:         platform.Clock,
	ids:           platform.ID_Generator,
	skills:        skill_service.Skill_Service,
	service:       Agent_Service,
	owner:         domain.User_ID,
	dev:           domain.Agent,
	rev:           domain.Agent,
}

// The fake bridge repository answers every bridge id; ids starting with
// "brg_catalog" advertise catalog_skill_v1, every other id does not.
@(private = "file")
fixture_get_bridge :: proc(ctx: rawptr, id: string) -> (domain.Bridge, bool, domain.Domain_Error) {
	features := CATALOG_FEATURES if strings.has_prefix(id, "brg_catalog") else LEGACY_FEATURES
	return domain.Bridge{bridge_id = strings.clone(id), capabilities_json = strings.clone(features)}, true, {}
}

// catalog_setup builds a fixture whose ids carry tag, so tests running in
// parallel never share a manifest cache key.
@(private = "file")
catalog_setup :: proc(t: ^testing.T, tag: string) -> ^Catalog_Fixture {
	f := new(Catalog_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations")
	f.skills_repo = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.agents = sqlite.new_agent_repository(&f.agents_impl, &f.conn)
	f.projects = sqlite.new_project_repository(&f.projects_impl, &f.conn)
	f.bridges = iface.Bridge_Repository{get_bridge = fixture_get_bridge}
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	// nil vault directory: sealing enforced; the fixture sends sealed text.
	f.skills = skill_service.new_skill_service(&f.skills_repo, &f.content, nil, &f.clock, &f.ids)
	f.skills.agents = &f.agents
	f.skills.projects = &f.projects
	f.service = Agent_Service{agents = &f.agents, bridges = &f.bridges, projects = &f.projects, content = &f.content, skills = &f.skills}

	f.owner = domain.User_ID(fmt.aprintf("user_cat_%s", tag))
	f.dev = domain.Agent{agent_id = fmt.aprintf("agt_cat_dev_%s", tag), owner_user_id = f.owner, name = "Dev", slug = fmt.aprintf("dev-%s", tag), template_id = domain.TEMPLATE_WORKER_ID, state = .Active}
	f.rev = domain.Agent{agent_id = fmt.aprintf("agt_cat_rev_%s", tag), owner_user_id = f.owner, name = "Rev", slug = fmt.aprintf("rev-%s", tag), template_id = domain.TEMPLATE_REVIEWER_ID, state = .Active}
	for a in ([]domain.Agent{f.dev, f.rev}) {
		_, ok, err := iface.agent_save(&f.agents, a)
		testing.expectf(t, ok, "agent save %s: %v", a.agent_id, err)
	}
	for p in ([]string{"proj_a", "proj_b"}) {
		_, ok, err := iface.project_save(&f.projects, domain.Project{project_id = domain.Project_ID(p), owner_user_id = f.owner, name = p, slug = p})
		testing.expectf(t, ok, "project save %s: %v", p, err)
	}
	return f
}

@(private = "file")
catalog_teardown :: proc(f: ^Catalog_Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
catalog_sealed :: proc(plaintext: string) -> string {
	key: [vault.KEY_BYTES]byte
	for i in 0 ..< len(key) do key[i] = u8(i + 1)
	vid := vault.Vault_Id{1, 2, 3, 4, 5, 6, 7, 8}
	token, ok := vault.seal_with_key(transmute([]byte)plaintext, key[:], vid, 1, context.temp_allocator)
	assert(ok, "seal")
	return token
}

@(private = "file")
catalog_auth :: proc(f: ^Catalog_Fixture) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = string(f.owner)}
}

@(private = "file")
make_catalog_skill :: proc(t: ^testing.T, f: ^Catalog_Fixture, slug: string, loc := #caller_location) {
	_, ok, err := skill_service.create_skill(&f.skills, catalog_auth(f), skill_service.Skill_Write_Input{slug = slug, body = catalog_sealed(slug), has_body = true})
	testing.expectf(t, ok, "create %s: %v", slug, err, loc = loc)
}

@(private = "file")
revise_catalog_skill :: proc(t: ^testing.T, f: ^Catalog_Fixture, slug, body: string, loc := #caller_location) {
	d, _, _ := skill_service.get_skill(&f.skills, catalog_auth(f), slug)
	_, ok, err := skill_service.update_skill(&f.skills, catalog_auth(f), slug, skill_service.Skill_Write_Input{body = catalog_sealed(body), has_body = true, expected_revision = d.current_revision, has_expected_revision = true})
	testing.expectf(t, ok, "revise %s: %v", slug, err, loc = loc)
}

@(private = "file")
put_catalog_install :: proc(t: ^testing.T, f: ^Catalog_Fixture, slug, scope_kind, scope_id: string, enabled: bool, pin: i64 = 0, loc := #caller_location) {
	_, _, err := skill_service.put_skill_install(&f.skills, catalog_auth(f), skill_service.Skill_Install_Input{
		slug = slug, scope_kind = scope_kind, scope_id = scope_id, enabled = enabled, has_enabled = true, pinned_revision = pin,
	})
	testing.expectf(t, err.code == .None, "install %s %s/%s: %v", slug, scope_kind, scope_id, err, loc = loc)
}

// blob_hash_of returns the hash of revision (0 = current) of a catalog skill.
@(private = "file")
blob_hash_of :: proc(t: ^testing.T, f: ^Catalog_Fixture, slug: string, revision: i64 = 0) -> string {
	d, ok, err := skill_service.get_skill(&f.skills, catalog_auth(f), slug, revision)
	testing.expectf(t, ok, "get %s@%d: %v", slug, revision, err)
	return d.blob_hash
}

// manifest_skill_hash finds the skills[] entry named name and returns its hash.
@(private = "file")
manifest_skill_hash :: proc(manifest, name: string) -> (string, bool) {
	needle := strings.concatenate({`{"kind":"SKILL","name":"`, name, `","target_hint":"`}, context.temp_allocator)
	at := strings.index(manifest, needle)
	if at < 0 do return "", false
	rest := manifest[at + len(needle):]
	HASH_KEY :: `","hash":"`
	key := strings.index(rest, HASH_KEY)
	if key < 0 do return "", false
	rest = rest[key + len(HASH_KEY):]
	end := strings.index_byte(rest, '"')
	if end < 0 do return "", false
	return rest[:end], true
}

@(private = "file")
manifest_skill_count :: proc(manifest: string) -> int {
	return strings.count(manifest, `{"kind":"SKILL",`)
}

@(private = "file")
manifest_skills_section :: proc(manifest: string) -> string {
	at := strings.index(manifest, `"skills":[`)
	if at < 0 do return ""
	return manifest[at:]
}

@(test)
test_catalog_manifest_feature_gate_keeps_static_and_memory_entries :: proc(t: ^testing.T) {
	f := catalog_setup(t, "gate")
	defer catalog_teardown(f)
	make_catalog_skill(t, f, "release-checklist")
	put_catalog_install(t, f, "release-checklist", "global", "", true)
	_, mem_ok, mem_err := iface.content_save_memory(&f.content, domain.Memory{
		memory_id = "mem_cat_gate", owner_user_id = f.owner, type = .Skill, status = "active",
		title = "t", body = "memory skill body", created_at = "2026-12-21T00:00:00Z", updated_at = "2026-12-21T00:00:00Z",
	})
	testing.expectf(t, mem_ok, "memory save: %v", mem_err)
	want := blob_hash_of(t, f, "release-checklist")
	testing.expect(t, strings.has_prefix(want, "sha256:"), "revision has a blob hash")

	for path in 0 ..< 2 {
		on, off: string
		if path == 0 {
			on, _ = render_agent_manifest(&f.service, f.owner, f.dev, false, "claude", "proj_a", "brg_catalog_gate")
			off, _ = render_agent_manifest(&f.service, f.owner, f.dev, false, "claude", "proj_a", "brg_legacy_gate")
		} else {
			inst := domain.Agent_Instance{agent_instance_id = "inst_cat_gate", agent_id = f.dev.agent_id, owner_user_id = f.owner, bridge_id = "brg_catalog_gate", project_id = "proj_a"}
			_, saved, save_err := iface.agent_save_instance(&f.agents, inst)
			testing.expectf(t, saved, "instance save: %v", save_err)
			inst.agent_instance_id = "inst_legacy_gate"
			inst.bridge_id = "brg_legacy_gate"
			_, saved, save_err = iface.agent_save_instance(&f.agents, inst)
			testing.expectf(t, saved, "instance save: %v", save_err)
			on, _, _ = bootstrap_manifest_json_for_bridge(&f.service, f.owner, "brg_catalog_gate", "inst_cat_gate")
			off, _, _ = bootstrap_manifest_json_for_bridge(&f.service, f.owner, "brg_legacy_gate", "inst_legacy_gate")
		}
		got, has := manifest_skill_hash(on, "release-checklist")
		testing.expectf(t, has && got == want, "path %d: catalog bridge gets the entry hashed to the revision blob_hash (got %q)", path, got)
		_, leaked := manifest_skill_hash(off, "release-checklist")
		testing.expectf(t, !leaked, "path %d: a bridge without catalog_skill_v1 gets no catalog entry", path)
		_, mem_listed := manifest_skill_hash(off, "mem-cat-gate")
		testing.expectf(t, mem_listed, "path %d: memory skill listed", path)

		// Static and memory entries are the same, in the same order; the catalog
		// entry is appended after them.
		on_skills, off_skills := manifest_skills_section(on), manifest_skills_section(off)
		testing.expectf(t, manifest_skill_count(off) == len(contracts.AGENT_SCAFFOLD_SKILLS) + 1, "path %d: static + memory entries", path)
		testing.expectf(t, manifest_skill_count(on) == manifest_skill_count(off) + 1, "path %d: exactly one catalog entry", path)
		testing.expectf(t, len(off_skills) > 2 && strings.has_prefix(on_skills, off_skills[:len(off_skills) - 2]), "path %d: catalog entries follow unchanged static and memory entries", path)
	}

	// The catalog blob was never put into the fragment cache.
	_, cached := hub_fragment_cache_get(want)
	testing.expect(t, !cached, "catalog blobs never enter the fragment cache")
}

@(test)
test_catalog_manifest_resolves_scopes :: proc(t: ^testing.T) {
	f := catalog_setup(t, "scopes")
	defer catalog_teardown(f)
	for slug in ([]string{"everywhere", "proj-only", "not-reviewers", "dev-only", "pinned", "archived-one"}) do make_catalog_skill(t, f, slug)
	put_catalog_install(t, f, "everywhere", "global", "", true)
	put_catalog_install(t, f, "proj-only", "project", "proj_a", true)
	put_catalog_install(t, f, "not-reviewers", "global", "", true)
	put_catalog_install(t, f, "not-reviewers", "template", domain.TEMPLATE_REVIEWER_ID, false)
	put_catalog_install(t, f, "dev-only", "agent", f.dev.agent_id, true)
	revise_catalog_skill(t, f, "pinned", "pinned two")
	put_catalog_install(t, f, "pinned", "global", "", true)
	put_catalog_install(t, f, "pinned", "agent", f.dev.agent_id, true, 1)
	put_catalog_install(t, f, "archived-one", "global", "", true)
	_, archived, arch_err := skill_service.archive_skill(&f.skills, catalog_auth(f), "archived-one")
	testing.expectf(t, archived, "archive: %v", arch_err)

	dev_a, _ := render_agent_manifest(&f.service, f.owner, f.dev, false, "claude", "proj_a", "brg_catalog_scopes")
	rev_b, _ := render_agent_manifest(&f.service, f.owner, f.rev, false, "codex", "proj_b", "brg_catalog_scopes")

	expect_entry :: proc(t: ^testing.T, manifest, slug: string, want: bool, loc := #caller_location) {
		_, has := manifest_skill_hash(manifest, slug)
		testing.expectf(t, has == want, "%s listed=%v, want %v", slug, has, want, loc = loc)
	}
	expect_entry(t, dev_a, "everywhere", true)
	expect_entry(t, dev_a, "proj-only", true)
	expect_entry(t, dev_a, "not-reviewers", true)
	expect_entry(t, dev_a, "dev-only", true)
	expect_entry(t, dev_a, "archived-one", false)
	expect_entry(t, rev_b, "everywhere", true)
	expect_entry(t, rev_b, "proj-only", false)
	expect_entry(t, rev_b, "not-reviewers", false) // the disabled template install excludes it
	expect_entry(t, rev_b, "dev-only", false)
	expect_entry(t, rev_b, "archived-one", false)

	dev_pinned, _ := manifest_skill_hash(dev_a, "pinned")
	rev_pinned, _ := manifest_skill_hash(rev_b, "pinned")
	testing.expect_value(t, dev_pinned, blob_hash_of(t, f, "pinned", 1))
	testing.expect_value(t, rev_pinned, blob_hash_of(t, f, "pinned", 2))
	testing.expect(t, dev_pinned != rev_pinned, "the pin selects an older revision's blob")

	// Catalog entries come in slug order.
	order := []string{"dev-only", "everywhere", "not-reviewers", "pinned", "proj-only"}
	last := -1
	for slug in order {
		at := strings.index(dev_a, fmt.tprintf(`"name":"%s"`, slug))
		testing.expectf(t, at > last, "%s is in slug order", slug)
		last = at
	}
}

@(test)
test_catalog_manifest_cached_version_changes_on_every_write :: proc(t: ^testing.T) {
	f := catalog_setup(t, "cached")
	defer catalog_teardown(f)
	make_catalog_skill(t, f, "alpha")
	bridge :: "brg_catalog_cached"

	versions := make([dynamic]string, context.temp_allocator)
	fetch :: proc(t: ^testing.T, f: ^Catalog_Fixture, versions: ^[dynamic]string, step: string, loc := #caller_location) -> string {
		r, ok, err := bootstrap_manifest_conditional(&f.service, f.owner, f.dev.agent_id, "worker", "claude", "proj_a", bridge, "")
		testing.expectf(t, ok && r.status == 200, "%s: manifest %v", step, err, loc = loc)
		// Each step changes the delivered set, so the version differs from the
		// previous step (a later step may return to an earlier set and version).
		if len(versions) > 0 do testing.expectf(t, versions[len(versions) - 1] != r.version, "%s: the manifest version changes", step, loc = loc)
		append(versions, strings.clone(r.version, context.temp_allocator))
		return r.manifest_json
	}

	m := fetch(t, f, &versions, "before install")
	_, has := manifest_skill_hash(m, "alpha")
	testing.expect(t, !has, "not installed yet")

	// Nothing changed: same version (other tests may bump the shared epoch, so
	// whether this re-renders is not asserted).
	warm, _, _ := bootstrap_manifest_conditional(&f.service, f.owner, f.dev.agent_id, "worker", "claude", "proj_a", bridge, "")
	testing.expect(t, warm.version == versions[0], "unchanged inputs keep the version")

	put_catalog_install(t, f, "alpha", "global", "", true)
	m = fetch(t, f, &versions, "install")
	got, _ := manifest_skill_hash(m, "alpha")
	testing.expect_value(t, got, blob_hash_of(t, f, "alpha"))

	put_catalog_install(t, f, "alpha", "global", "", false)
	m = fetch(t, f, &versions, "disable")
	_, has = manifest_skill_hash(m, "alpha")
	testing.expect(t, !has, "disabled install removes the entry")

	put_catalog_install(t, f, "alpha", "global", "", true)
	revise_catalog_skill(t, f, "alpha", "alpha two")
	m = fetch(t, f, &versions, "enable + revision")
	got, _ = manifest_skill_hash(m, "alpha")
	testing.expect_value(t, got, blob_hash_of(t, f, "alpha", 2))

	put_catalog_install(t, f, "alpha", "global", "", true, 1)
	m = fetch(t, f, &versions, "pin")
	got, _ = manifest_skill_hash(m, "alpha")
	testing.expect_value(t, got, blob_hash_of(t, f, "alpha", 1))

	_, archived, arch_err := skill_service.archive_skill(&f.skills, catalog_auth(f), "alpha")
	testing.expectf(t, archived, "archive: %v", arch_err)
	m = fetch(t, f, &versions, "archive")
	_, has = manifest_skill_hash(m, "alpha")
	testing.expect(t, !has, "archived skill leaves the manifest")

	// The capability is part of the cache key: a bridge without the feature
	// never receives a cached catalog manifest.
	_, restored, restore_err := skill_service.restore_skill(&f.skills, catalog_auth(f), "alpha")
	testing.expectf(t, restored, "restore: %v", restore_err)
	m = fetch(t, f, &versions, "restore")
	_, has = manifest_skill_hash(m, "alpha")
	testing.expect(t, has, "restored skill is back")
	legacy, legacy_ok, _ := bootstrap_manifest_conditional(&f.service, f.owner, f.dev.agent_id, "worker", "claude", "proj_a", "brg_legacy_cached", "")
	testing.expect(t, legacy_ok, "legacy manifest")
	_, has = manifest_skill_hash(legacy.manifest_json, "alpha")
	testing.expect(t, !has, "legacy bridge gets no catalog entry")
}

@(test)
test_catalog_manifest_cap_is_deterministic_by_slug :: proc(t: ^testing.T) {
	f := catalog_setup(t, "cap")
	defer catalog_teardown(f)
	total := contracts.SKILL_DELIVERED_PER_AGENT_MAX + 3
	// Created in reverse slug order so the cap cannot follow creation order.
	for i := total - 1; i >= 0; i -= 1 do make_catalog_skill(t, f, fmt.tprintf("cap-%03d", i))
	for i in 0 ..< total do put_catalog_install(t, f, fmt.tprintf("cap-%03d", i), "global", "", true)
	for id in ([]string{"mem_cap_1", "mem_cap_2"}) {
		_, ok, err := iface.content_save_memory(&f.content, domain.Memory{
			memory_id = id, owner_user_id = f.owner, type = .Skill, status = "active",
			title = "t", body = "b", created_at = "2026-12-21T00:00:00Z", updated_at = "2026-12-21T00:00:00Z",
		})
		testing.expectf(t, ok, "memory save: %v", err)
	}
	memory_count := 2
	budget := contracts.SKILL_DELIVERED_PER_AGENT_MAX - memory_count

	for round in 0 ..< 2 {
		m, _ := render_agent_manifest(&f.service, f.owner, f.dev, false, "claude", "", "brg_catalog_cap")
		testing.expectf(t, manifest_skill_count(m) == len(contracts.AGENT_SCAFFOLD_SKILLS) + contracts.SKILL_DELIVERED_PER_AGENT_MAX, "round %d: memory + catalog stop at the cap", round)
		for i in 0 ..< total {
			_, has := manifest_skill_hash(m, fmt.tprintf("cap-%03d", i))
			testing.expectf(t, has == (i < budget), "round %d: cap-%03d listed=%v", round, i, has)
		}
		_, mem_kept := manifest_skill_hash(m, "mem-cap-2")
		testing.expectf(t, mem_kept, "round %d: memory skills are never dropped for catalog skills", round)
	}

	items, err := skill_service.manifest_catalog_skills(&f.skills, domain.Skill_Install_Scope_Set{owner_user_id = f.owner, agent_id = f.dev.agent_id, template_id = f.dev.template_id}, 0)
	testing.expect(t, err.code == .None && len(items) == 0, "a spent budget yields no catalog entries")
}

// Eviction: a catalog blob is served from the database after the fragment
// cache has been filled past HUB_FRAGMENT_CACHE_MAX, its body hashes to the
// requested hash, and another owner (or no owner) cannot read it.
@(test)
test_catalog_blob_served_from_database_after_eviction_and_owner_scoped :: proc(t: ^testing.T) {
	f := catalog_setup(t, "evict")
	defer catalog_teardown(f)
	for slug in ([]string{"one", "two", "three"}) {
		make_catalog_skill(t, f, slug)
		put_catalog_install(t, f, slug, "global", "", true)
	}
	revise_catalog_skill(t, f, "two", "two again")
	m, _ := render_agent_manifest(&f.service, f.owner, f.dev, false, "claude", "", "brg_catalog_evict")
	hashes := make([dynamic]string, context.temp_allocator)
	for slug in ([]string{"one", "two", "three"}) {
		h, has := manifest_skill_hash(m, slug)
		testing.expectf(t, has, "%s listed", slug)
		append(&hashes, h)
	}
	append(&hashes, blob_hash_of(t, f, "two", 1)) // an older revision stays servable

	{
		sync.rw_mutex_lock(&fragment_cache_test_lock)
		defer sync.rw_mutex_unlock(&fragment_cache_test_lock)
		for i in 0 ..< HUB_FRAGMENT_CACHE_MAX + 16 {
			hub_fragment_cache_put(fmt.tprintf("sha256:catalog-evict-filler-%d", i), "filler")
		}
		// Drop the fillers again: a cache left full makes later puts in other
		// tests (the scaffold drift check) evict the entries they just wrote.
		hub_fragment_cache_test_drop_prefix("sha256:catalog-evict-filler-")
	}

	for h in hashes {
		_, cached := hub_fragment_cache_get(h)
		testing.expect(t, !cached, "catalog blob is not in the fragment cache")
		body, found := resolve_single_blob(&f.service, h, f.owner)
		testing.expectf(t, found, "blob %s served from the database", h)
		testing.expect_value(t, contracts.agent_scaffold_hash(body, context.temp_allocator), h)
		testing.expect(t, strings.contains(body, contracts.CATALOG_SKILL_FORMAT), "body is a Catalog_Skill_Blob")

		_, foreign_found := resolve_single_blob(&f.service, h, "user_cat_someone_else")
		testing.expect(t, !foreign_found, "another owner's bridge cannot fetch the blob")
		_, anon_found := resolve_single_blob(&f.service, h)
		testing.expect(t, !anon_found, "no owner, no database fallback")
	}
	_, unknown := resolve_single_blob(&f.service, "sha256:0000", f.owner)
	testing.expect(t, !unknown, "unknown hash")
}

// Test-only: removes every fragment cache entry whose hash starts with prefix.
hub_fragment_cache_test_drop_prefix :: proc(prefix: string) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&global_hub_fragment_cache.lock)
	defer sync.mutex_unlock(&global_hub_fragment_cache.lock)
	keys := make([dynamic]string, context.temp_allocator)
	for k in global_hub_fragment_cache.entries do if strings.has_prefix(k, prefix) do append(&keys, k)
	for k in keys {
		entry := global_hub_fragment_cache.entries[k]
		delete_key(&global_hub_fragment_cache.entries, k)
		delete(entry.body, heap)
		delete(entry.hash, heap)
	}
}
