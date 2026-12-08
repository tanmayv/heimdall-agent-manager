package providergroup

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import placement "odin_test:hub/service/placement"
import project "odin_test:hub/service/project"
import provider "odin_test:hub/service/provider"

// ---- pure: selectors -------------------------------------------------------

pgt_entries :: proc() -> []contracts.Provider_Group_Entry {
	out := make([]contracts.Provider_Group_Entry, 3, context.temp_allocator)
	out[0] = {position = 0, provider = "claude", provider_profile = "claude", model = "a"}
	out[1] = {position = 1, provider = "codex", provider_profile = "codex", model = "b"}
	out[2] = {position = 2, provider = "pi", provider_profile = "pi", model = "c"}
	return out
}

pgt_candidates :: proc(entries: []contracts.Provider_Group_Entry, positions: ..int) -> []placement.Candidate {
	out := make([]placement.Candidate, len(positions), context.temp_allocator)
	for p, i in positions do out[i] = placement.Candidate{provider = entries[p].provider, provider_profile = entries[p].provider_profile, model = entries[p].model, rule_position = p}
	return out
}

pgt_usage :: proc(e: contracts.Provider_Group_Entry, at: string, seq: i64) -> domain.Provider_Group_Usage {
	return domain.Provider_Group_Usage{provider = e.provider, provider_profile = e.provider_profile, model = e.model, transport = e.transport, last_used_at = at, rr_seq = seq, use_count = 1}
}

pgt_pick :: proc(strategy: contracts.Provider_Group_Strategy, u: ^Usage_Context, candidates: []placement.Candidate) -> int {
	sel := strategy_selector(strategy, u)
	index, ok := sel.pick(sel.ctx, candidates, {})
	if !ok do return -1
	return candidates[index].rule_position
}

// REQ-PG-4: the four strategies over the valid subset, with usage.
@(test)
test_provider_group_selectors :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	entries := pgt_entries()
	all := pgt_candidates(entries, 0, 1, 2)
	u := Usage_Context{entries = entries}
	// No usage: every strategy takes the first valid entry; LRU too (all never used).
	for s in contracts.Provider_Group_Strategy do testing.expectf(t, pgt_pick(s, &u, all) == 0, "%v without usage", s)
	testing.expect_value(t, strategy_selector(.Ordered, &u).name, "first")
	testing.expect_value(t, strategy_selector(.Round_Robin, &u).name, "round_robin")

	// Round robin: after the last-used entry, wrapping; the cursor may be an
	// entry that is not valid now.
	u.usage = []domain.Provider_Group_Usage{pgt_usage(entries[0], "t1", 1)}
	testing.expect_value(t, pgt_pick(.Round_Robin, &u, all), 1)
	u.usage = []domain.Provider_Group_Usage{pgt_usage(entries[0], "t1", 1), pgt_usage(entries[1], "t2", 2)}
	testing.expect_value(t, pgt_pick(.Round_Robin, &u, all), 2)
	u.usage = []domain.Provider_Group_Usage{pgt_usage(entries[0], "t1", 1), pgt_usage(entries[1], "t2", 2), pgt_usage(entries[2], "t3", 3)}
	testing.expect_value(t, pgt_pick(.Round_Robin, &u, all), 0)
	u.usage = []domain.Provider_Group_Usage{pgt_usage(entries[1], "t2", 7)}
	testing.expect_value(t, pgt_pick(.Round_Robin, &u, pgt_candidates(entries, 0, 2)), 2)
	testing.expect_value(t, pgt_pick(.Round_Robin, &u, pgt_candidates(entries, 0)), 0)

	// LRU: never-used first, then the oldest. MRU: the newest, never-used last.
	u.usage = []domain.Provider_Group_Usage{pgt_usage(entries[0], "2026-12-07T02:00:00Z", 2), pgt_usage(entries[1], "2026-12-07T01:00:00Z", 1)}
	testing.expect_value(t, pgt_pick(.LRU, &u, all), 2)
	testing.expect_value(t, pgt_pick(.LRU, &u, pgt_candidates(entries, 0, 1)), 1)
	testing.expect_value(t, pgt_pick(.MRU, &u, all), 0)
	testing.expect_value(t, pgt_pick(.MRU, &u, pgt_candidates(entries, 1, 2)), 1)
	testing.expect_value(t, pgt_pick(.MRU, &u, pgt_candidates(entries, 2)), 2)
	// Ordered ignores usage.
	testing.expect_value(t, pgt_pick(.Ordered, &u, pgt_candidates(entries, 1, 2)), 1)
	// An empty candidate list picks nothing.
	for s in contracts.Provider_Group_Strategy do testing.expect_value(t, pgt_pick(s, &u, nil), -1)
}

// ---- pure: health ----------------------------------------------------------

@(test)
test_provider_group_health_cooldowns :: proc(t: ^testing.T) {
	h: Provider_Group_Health
	health_init(&h)
	defer health_destroy(&h)
	t0 := time.unix(1_800_000_000, 0)
	quota := contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry, reason_code = "claude_usage_limit", retry_after_ms = 60_000}
	testing.expect(t, health_record(&h, "b", "claude", "", "opus", quota, t0))
	c, cooling := health_cooling(&h, "b", "claude", "claude", "opus", time.time_add(t0, 30 * time.Second))
	testing.expect(t, cooling && c.kind == .Quota_Exhausted && c.scope == .Entry && c.reason_code == "claude_usage_limit", "entry cooled; '' profile equals the default profile")
	_, cooling = health_cooling(&h, "b", "claude", "claude", "sonnet", t0)
	testing.expect(t, !cooling, "another model of the profile is free")
	_, cooling = health_cooling(&h, "other", "claude", "claude", "opus", t0)
	testing.expect(t, !cooling, "another bridge is free")
	_, cooling = health_cooling(&h, "b", "claude", "claude", "opus", time.time_add(t0, 61 * time.Second))
	testing.expect(t, !cooling, "expired after retry_after")
	testing.expect_value(t, len(h.cooldowns), 0)

	// Auth at profile scope blocks every model of that login, with the
	// safety-probe default; another profile stays usable.
	auth := contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile, reason_code = "auth"}
	testing.expect(t, health_record(&h, "b", "claude", "work", "opus", auth, t0))
	_, cooling = health_cooling(&h, "b", "claude", "work", "sonnet", time.time_add(t0, 59 * time.Minute))
	testing.expect(t, cooling)
	_, cooling = health_cooling(&h, "b", "claude", "", "sonnet", t0)
	testing.expect(t, !cooling)
	_, cooling = health_cooling(&h, "b", "claude", "work", "sonnet", time.time_add(t0, AUTH_COOLDOWN + time.Second))
	testing.expect(t, !cooling)

	// Defaults: quota without a hint lasts QUOTA_COOLDOWN; a shorter record
	// does not shorten a longer one.
	testing.expect(t, health_record(&h, "b", "codex", "", "m", contracts.Provider_Fault{kind = .Rate_Limited, scope = .Provider}, t0))
	testing.expect(t, health_record(&h, "b", "codex", "", "m", contracts.Provider_Fault{kind = .Rate_Limited, scope = .Provider, retry_after_ms = 1000}, t0))
	_, cooling = health_cooling(&h, "b", "codex", "x", "y", time.time_add(t0, QUOTA_COOLDOWN - time.Second))
	testing.expect(t, cooling, "provider scope covers every profile and model; longer cooldown kept")
	// Faults the retry/hold path owns never cool down.
	for kind in ([]contracts.Provider_Fault_Kind{.None, .Transient, .Fatal}) do testing.expect(t, !health_record(&h, "b", "pi", "", "m", contracts.Provider_Fault{kind = kind}, t0))

	// Clearing: by profile (keeps the provider-scope one), by provider, by bridge.
	testing.expect(t, health_record(&h, "b", "codex", "work", "m", contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile}, t0))
	testing.expect(t, health_record(&h, "b", "codex", "work", "m", contracts.Provider_Fault{kind = .Model_Unavailable, scope = .Entry}, t0))
	testing.expect_value(t, health_clear(&h, "b", "codex", "work"), 2)
	_, cooling = health_cooling(&h, "b", "codex", "work", "m", t0)
	testing.expect(t, cooling, "provider-scope cooldown survives a profile clear")
	testing.expect_value(t, health_clear(&h, "b", "codex"), 1)
	testing.expect(t, health_record(&h, "b", "pi", "", "m", contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry}, t0))
	testing.expect(t, health_record(&h, "c", "pi", "", "m", contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry}, t0))
	testing.expect(t, health_clear_entry(&h, "b", "pi", "pi", "m"))
	testing.expect(t, !health_clear_entry(&h, "b", "pi", "pi", "m"))
	testing.expect_value(t, health_clear(&h, "c"), 1)
	testing.expect_value(t, len(h.cooldowns), 0)
}

// REQ-AGYQ-8: a user retry (health_clear with keep_known_quota_until) keeps a
// quota cooldown whose reset the provider stated until that reset; auth,
// model, rate-limit and default-duration quota cooldowns still go, and the
// manual clear (no keep time) drops everything.
@(test)
test_provider_group_health_user_retry_keeps_known_quota_reset :: proc(t: ^testing.T) {
	h: Provider_Group_Health
	health_init(&h)
	defer health_destroy(&h)
	t0 := time.unix(1_800_000_000, 0)
	two_hours :: i64(2 * 3600 * 1000)
	known_quota := contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted", retry_after_ms = two_hours, reset_known = true}
	record_all :: proc(t: ^testing.T, h: ^Provider_Group_Health, known_quota: contracts.Provider_Fault, t0: time.Time) {
		testing.expect(t, health_record(h, "b", "agy", "a", "m", known_quota, t0))
		testing.expect(t, health_record(h, "b", "agy", "b", "m", contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted"}, t0))
		testing.expect(t, health_record(h, "b", "agy", "c", "m", contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile, reason_code = "auth", retry_after_ms = 5000, reset_known = true}, t0))
		testing.expect(t, health_record(h, "b", "agy", "d", "m", contracts.Provider_Fault{kind = .Rate_Limited, scope = .Entry, reason_code = "rate", retry_after_ms = two_hours, reset_known = true}, t0))
		testing.expect(t, health_record(h, "b", "agy", "e", "m", contracts.Provider_Fault{kind = .Model_Unavailable, scope = .Entry, reason_code = "model", retry_after_ms = two_hours, reset_known = true}, t0))
	}
	record_all(t, &h, known_quota, t0)
	c, cooling := health_cooling(&h, "b", "agy", "a", "m", t0)
	testing.expect(t, cooling && c.reset_known, "the stated reset is stored")
	c, _ = health_cooling(&h, "b", "agy", "b", "m", t0)
	testing.expect(t, !c.reset_known, "a default-duration quota is not")
	c, _ = health_cooling(&h, "b", "agy", "c", "m", t0)
	testing.expect(t, !c.reset_known, "auth never keeps a hint")

	// A user retry an hour in: only the known-reset quota stays.
	at := time.time_add(t0, time.Hour)
	for p in ([]string{"a", "b", "c", "d", "e"}) do health_clear(&h, "b", "agy", p, keep_known_quota_until = at)
	_, cooling = health_cooling(&h, "b", "agy", "a", "m", at)
	testing.expect(t, cooling, "known-reset quota kept")
	for p in ([]string{"b", "c", "d", "e"}) {
		_, cooling = health_cooling(&h, "b", "agy", p, "m", at)
		testing.expectf(t, !cooling, "%s cleared by the user retry", p)
	}
	testing.expect_value(t, len(h.cooldowns), 1)
	// After the stated reset a user retry clears it too.
	testing.expect_value(t, health_clear(&h, "b", "agy", "a", keep_known_quota_until = time.time_add(t0, 2 * time.Hour)), 1)
	testing.expect_value(t, len(h.cooldowns), 0)
	// The manual clear (no keep time) drops every cooldown it matches.
	record_all(t, &h, known_quota, t0)
	testing.expect_value(t, health_clear(&h, "b", "agy"), 5)
	// A provider-wide user retry keeps it the same way.
	testing.expect(t, health_record(&h, "b", "agy", "a", "m", known_quota, t0))
	testing.expect_value(t, health_clear(&h, "b", keep_known_quota_until = t0), 0)
}

// ---- service against a migrated database -----------------------------------

PGT_OWNER :: "alice"
PGT_BRIDGE :: "b"

Pgt_Fixture :: struct {
	db:                    sqlite.Conn,
	ai:                    sqlite.Agent_Repo_SQLite,
	bi:                    sqlite.Bridge_Repo_SQLite,
	pi:                    sqlite.Provider_Repo_SQLite,
	gi:                    sqlite.Provider_Group_Repo_SQLite,
	agents:                iface.Agent_Repository,
	bridges:               iface.Bridge_Repository,
	providers:             iface.Provider_Repository,
	groups:                iface.Provider_Group_Repository,
	registry:              project.Bridge_Runtime_Registry,
	provider_service:      provider.Provider_Service,
	placement:             placement.Service,
	clock:                 platform.Clock,
	ids:                   platform.ID_Generator,
	service:               Service,
	models:                map[string]string, // provider -> first active catalog model
}

pgt_id_counter := 0
pgt_now_value: time.Time

pgt_ids :: proc(ctx: rawptr, prefix: string) -> string {
	pgt_id_counter += 1
	return fmt.tprintf("%s%04d", prefix, pgt_id_counter)
}
pgt_clock_now :: proc(ctx: rawptr) -> string {return platform.format_rfc3339_utc(pgt_now_value)}
pgt_now :: proc() -> time.Time {return pgt_now_value}

// pgt_ready_report is a bridge ACP report that is ready and bound to the
// provider's current catalog recipe.
pgt_ready_report :: proc(f: ^Pgt_Fixture, provider_id: string) -> string {
	entry, _, _ := iface.provider_catalog_get(&f.providers, provider_id)
	recipe: contracts.ACP_Recipe
	_ = json.unmarshal_string(entry.acp_recipe_json, &recipe, allocator = context.temp_allocator)
	return fmt.tprintf(`{{"installed":true,"state":"ready","checked_at":"2026-12-07T00:00:00Z","version":"%s","adapter_package":"%s","adapter_version":"%s"}}`, recipe.adapter_version, recipe.adapter_package, recipe.adapter_version)
}

// Bridge b (alice, online, live, ACP-capable) has claude present with a ready
// ACP adapter, codex present with no ACP report, and pi present (PTY only).
// copilot is absent. Every provider defaults to ACP except pi.
pgt_setup :: proc(t: ^testing.T, f: ^Pgt_Fixture) -> bool {
	db, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	f.db = db
	migrated, merr := sqlite.run_migrations(&f.db)
	if !testing.expect(t, migrated, merr.message) do return false
	f.agents = sqlite.new_agent_repository(&f.ai, &f.db)
	f.bridges = sqlite.new_bridge_repository(&f.bi, &f.db)
	f.providers = sqlite.new_provider_repository(&f.pi, &f.db)
	f.groups = sqlite.new_provider_group_repository(&f.gi, &f.db)
	f.provider_service = provider.Provider_Service{repo = &f.providers, bridges = &f.bridges}
	f.placement = placement.new_service(&f.bridges, &f.agents, &f.provider_service, &f.registry, {})
	pgt_now_value = time.unix(1_800_000_000, 0)
	f.clock = platform.Clock{now = pgt_clock_now}
	f.ids = platform.ID_Generator{generate = pgt_ids}
	f.service = new_service(&f.groups, &f.placement, &f.clock, &f.ids)
	f.service.now = pgt_now
	_, saved, e := iface.agent_save(&f.agents, {agent_id = "a", owner_user_id = PGT_OWNER, slug = "a", state = .Active})
	if !testing.expect(t, saved, e.message) do return false
	for id in ([]string{PGT_BRIDGE, "offline", "bobs"}) {
		b := domain.Bridge{bridge_id = id, owner_user_id = "bob" if id == "bobs" else PGT_OWNER, status = .Offline if id == "offline" else .Online, capabilities_json = `{"features":["acp_runtime_v1"]}`, created_at = "1"}
		_, saved, e = iface.bridge_save_bridge(&f.bridges, b)
		if !testing.expect(t, saved, e.message) do return false
	}
	if !testing.expect(t, project.bridge_runtime_registry_mark_live(&f.registry, PGT_BRIDGE, false, "")) do return false
	if !testing.expect(t, project.bridge_runtime_registry_mark_live(&f.registry, "bobs", false, "")) do return false
	for p in ([]string{"claude", "codex", "pi"}) {
		status := domain.Bridge_Provider_Status{bridge_id = PGT_BRIDGE, provider = p, profile_id = p, state = "present", checked_at = "2026-12-07T00:00:00Z"}
		if p == "claude" do status.acp_adapter_json = pgt_ready_report(f, "claude")
		_, serr := iface.bridge_provider_status_upsert(&f.providers, status)
		if !testing.expect(t, serr.code == .None, serr.message) do return false
	}
	f.models = make(map[string]string)
	for p in ([]string{"claude", "codex", "pi", "copilot"}) {
		entry, found, _ := iface.provider_catalog_get(&f.providers, p)
		if !testing.expectf(t, found, "%s in catalog", p) do return false
		for m in entry.models do if m.state == "active" {f.models[p] = m.model_id; break}
		if !testing.expectf(t, f.models[p] != "", "%s has an active model", p) do return false
	}
	return true
}

pgt_close :: proc(f: ^Pgt_Fixture) {
	service_destroy(&f.service)
	placement.service_destroy(&f.placement)
	project.bridge_runtime_registry_destroy(&f.registry)
	sqlite.close(&f.db)
}

pgt_entry :: proc(f: ^Pgt_Fixture, position: int, p: string, transport := "") -> contracts.Provider_Group_Entry {
	return contracts.Provider_Group_Entry{position = position, provider = p, model = f.models[p], transport = transport}
}

pgt_select :: proc(f: ^Pgt_Fixture, ref: contracts.Provider_Group_Ref, exclude: []contracts.Provider_Group_Entry = nil, bridge := PGT_BRIDGE) -> (Selection, domain.Domain_Error) {
	return select_for_bridge(&f.service, Select_Request{owner = PGT_OWNER, agent_id = "a", bridge_id = bridge, ref = ref, exclude = exclude})
}

// REQ-PG-1: CRUD, normalization and validation through the service.
@(test)
test_provider_group_service_crud_and_validation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	input := Group_Input{name = "  Main  ", entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 5, "pi"), {position = 1, provider = " claude ", provider_profile = "", model = f.models["claude"], transport = "acp"}}}
	g, err := create(&f.service, PGT_OWNER, input)
	if !testing.expect(t, err.code == .None, err.message) do return
	testing.expect(t, strings.has_prefix(g.provider_group_id, "pg_") && g.name == "Main" && g.revision == 1 && g.strategy == .Round_Robin)
	testing.expect(t, len(g.entries) == 2 && g.entries[0].provider == "claude" && g.entries[0].provider_profile == "claude" && g.entries[1].position == 5, "trimmed, default profile stored by id, position order")

	bad := []struct{entries: []contracts.Provider_Group_Entry, cause: string}{
		{nil, "provider_group_no_entries"},
		{[]contracts.Provider_Group_Entry{{position = 0, provider = "claude", model = "x"}, {position = 1, provider = "claude", provider_profile = "claude", model = "x"}}, "provider_group_entry_duplicate"},
		{[]contracts.Provider_Group_Entry{{position = 0, provider = "nope", model = "x"}}, "provider_group_entry_unknown_provider"},
		{[]contracts.Provider_Group_Entry{{position = 0, provider = "pi", model = "x", transport = "acp"}}, "provider_group_entry_invalid_transport"},
		{[]contracts.Provider_Group_Entry{{position = 0, provider = "pi", model = "x", transport = "ssh"}}, "provider_group_entry_invalid_transport"},
		{[]contracts.Provider_Group_Entry{{position = 0, provider = "pi"}, {position = 0, provider = "claude"}}, "provider_group_entry_duplicate_position"},
	}
	for b in bad {
		_, berr := create(&f.service, PGT_OWNER, Group_Input{name = "X", entries = b.entries})
		testing.expectf(t, berr.code == .Unprocessable_Entity && berr.cause == b.cause, "%s: got %v %s", b.cause, berr.code, berr.cause)
	}
	_, nerr := create(&f.service, PGT_OWNER, Group_Input{name = "  ", entries = input.entries})
	testing.expect_value(t, nerr.cause, "provider_group_name_required")
	_, dup := create(&f.service, PGT_OWNER, Group_Input{name = "Main", entries = input.entries})
	testing.expect_value(t, dup.code, domain.Error_Code.Conflict)

	updated, uerr := update(&f.service, PGT_OWNER, g.provider_group_id, 1, Group_Input{name = "Main", strategy = .MRU, entries = input.entries[:1]})
	testing.expect(t, uerr.code == .None && updated.revision == 2 && updated.strategy == .MRU && len(updated.entries) == 1, uerr.message)
	_, stale := update(&f.service, PGT_OWNER, g.provider_group_id, 1, Group_Input{name = "Main", entries = input.entries})
	testing.expect_value(t, stale.code, domain.Error_Code.Conflict)
	_, missing := get(&f.service, "bob", g.provider_group_id)
	testing.expect_value(t, missing.code, domain.Error_Code.Not_Found)
	listed, _ := list(&f.service, PGT_OWNER)
	testing.expect_value(t, len(listed), 1)
	testing.expect_value(t, delete_group(&f.service, PGT_OWNER, g.provider_group_id, 1).code, domain.Error_Code.Conflict)
	testing.expect_value(t, delete_group(&f.service, PGT_OWNER, g.provider_group_id, 2).code, domain.Error_Code.None)
	testing.expect_value(t, delete_group(&f.service, PGT_OWNER, g.provider_group_id).code, domain.Error_Code.Not_Found)
}

// REQ-PG-2: a plain provider/model is the inline 1-entry group; a named ref
// loads the owner's group and may override its strategy.
@(test)
test_provider_group_resolve_spec_inline_and_named :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	spec, err := resolve_spec(&f.service, PGT_OWNER, contracts.Provider_Group_Ref{provider = "claude", provider_profile = "work", model = "m"})
	testing.expect(t, err.code == .None && spec.id == "" && spec.strategy == .Ordered && len(spec.entries) == 1)
	testing.expect(t, spec.entries[0].provider == "claude" && spec.entries[0].provider_profile == "work" && spec.entries[0].model == "m" && spec.entries[0].transport == "")
	_, err = resolve_spec(&f.service, PGT_OWNER, contracts.Provider_Group_Ref{})
	testing.expect_value(t, err.cause, "provider_required")
	g, _ := create(&f.service, PGT_OWNER, Group_Input{name = "G", strategy = .LRU, entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "pi")}})
	spec, err = resolve_spec(&f.service, PGT_OWNER, contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id})
	testing.expect(t, err.code == .None && spec.id == g.provider_group_id && spec.strategy == .LRU && len(spec.entries) == 1)
	spec, err = resolve_spec(&f.service, PGT_OWNER, contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id, strategy = contracts.Provider_Group_Strategy.Ordered})
	testing.expect(t, err.code == .None && spec.strategy == .Ordered, "the ref's strategy overrides")
	_, err = resolve_spec(&f.service, "bob", contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	_, err = resolve_spec(&f.service, PGT_OWNER, contracts.Provider_Group_Ref{provider_group_id = "not-a-group"})
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
}

// REQ-PG-3, REQ-ACP-DEF-4: per-machine validity and the two passes.
@(test)
test_provider_group_select_per_machine_and_acp_passes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	entries := []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "copilot"), pgt_entry(&f, 1, "claude"), pgt_entry(&f, 2, "codex"), pgt_entry(&f, 3, "pi")}
	g, err := create(&f.service, PGT_OWNER, Group_Input{name = "G", strategy = .Ordered, entries = entries})
	if !testing.expect(t, err.code == .None, err.message) do return
	ref := contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id}

	// copilot is not on this bridge: skipped; claude's default ACP is ready.
	sel, serr := pgt_select(&f, ref)
	if !testing.expect(t, serr.code == .None, serr.message) do return
	testing.expect(t, sel.entry.provider == "claude" && sel.transport == "acp" && sel.transport_source == .Catalog_Default && !sel.acp_fallback && sel.provider_group_id == g.provider_group_id)
	testing.expect(t, len(sel.skipped) >= 1 && sel.skipped[0].position == 0 && sel.skipped[0].reason == .Not_Launchable)

	// Pass 1 skips codex (default ACP, not ready) for pi on PTY.
	sel, serr = pgt_select(&f, ref, entries[1:2])
	testing.expect(t, serr.code == .None && sel.entry.provider == "pi" && sel.transport == "pty", serr.message)
	codex_skipped := false
	for s in sel.skipped do if s.position == 2 && s.reason == .ACP_Not_Ready do codex_skipped = true
	testing.expect(t, codex_skipped, "codex left for Pass 2")

	// Pass 2: nothing ready in Pass 1, so codex falls back to PTY.
	sel, serr = pgt_select(&f, ref, []contracts.Provider_Group_Entry{entries[1], entries[3]})
	testing.expect(t, serr.code == .None && sel.entry.provider == "codex" && sel.transport == "pty" && sel.acp_fallback && sel.acp_fallback_reason != .Ready, serr.message)

	// An explicit ACP pin is never a Pass 2 candidate.
	pinned, _ := create(&f.service, PGT_OWNER, Group_Input{name = "Pinned", entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "codex", "acp")}})
	_, serr = pgt_select(&f, contracts.Provider_Group_Ref{provider_group_id = pinned.provider_group_id})
	testing.expect(t, serr.code == .Provider_Unavailable && serr.cause == "provider_group_no_valid_entry" && strings.contains(serr.details_json, `"reason":"transport_unavailable"`), serr.details_json)
	// A PTY pin on claude wins over its ACP default.
	pty, _ := create(&f.service, PGT_OWNER, Group_Input{name = "Pty", entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "claude", "pty")}})
	sel, serr = pgt_select(&f, contracts.Provider_Group_Ref{provider_group_id = pty.provider_group_id})
	testing.expect(t, serr.code == .None && sel.transport == "pty" && sel.transport_source == .Entry_Transport)

	// Inline 1-entry groups go through the same path.
	sel, serr = pgt_select(&f, contracts.Provider_Group_Ref{provider = "codex", model = f.models["codex"]})
	testing.expect(t, serr.code == .None && sel.provider_group_id == "" && sel.transport == "pty" && sel.acp_fallback, serr.message)
	_, serr = pgt_select(&f, contracts.Provider_Group_Ref{provider = "copilot", model = f.models["copilot"]})
	testing.expect(t, serr.code == .Provider_Unavailable && strings.contains(serr.details_json, `"reason":"not_launchable"`), serr.details_json)

	// An entry with no model takes the provider's first active model.
	nomodel, _ := create(&f.service, PGT_OWNER, Group_Input{name = "NoModel", entries = []contracts.Provider_Group_Entry{{position = 0, provider = "pi"}}})
	sel, serr = pgt_select(&f, contracts.Provider_Group_Ref{provider_group_id = nomodel.provider_group_id})
	testing.expect(t, serr.code == .None && sel.entry.model == "" && sel.model == f.models["pi"], serr.message)

	// The bridge must be the owner's, online and connected.
	_, serr = pgt_select(&f, ref, bridge = "offline")
	testing.expect_value(t, serr.code, domain.Error_Code.Bridge_Offline)
	_, serr = pgt_select(&f, ref, bridge = "bobs")
	testing.expect_value(t, serr.code, domain.Error_Code.Not_Found)
}

// REQ-PG-4 through the service: usage recorded per bridge drives round robin.
@(test)
test_provider_group_select_round_robin_and_cooldowns :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	entries := []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "claude"), pgt_entry(&f, 1, "copilot"), pgt_entry(&f, 2, "pi")}
	g, err := create(&f.service, PGT_OWNER, Group_Input{name = "RR", entries = entries})
	if !testing.expect(t, err.code == .None, err.message) do return
	ref := contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id}
	want := []string{"claude", "pi", "claude", "pi"}
	for provider_id, i in want {
		sel, serr := pgt_select(&f, ref)
		if !testing.expectf(t, serr.code == .None && sel.entry.provider == provider_id, "round %d: want %s got %s (%s)", i, provider_id, sel.entry.provider, serr.message) do return
		pgt_now_value = time.time_add(pgt_now_value, time.Second)
		testing.expect_value(t, record_use(&f.service, sel.provider_group_id, PGT_BRIDGE, sel.entry).code, domain.Error_Code.None)
	}
	// An inline group records nothing and needs no usage.
	testing.expect_value(t, record_use(&f.service, "", PGT_BRIDGE, entries[0]).code, domain.Error_Code.None)

	// A profile-scope auth fault on claude makes selection skip it.
	testing.expect(t, record_fault(&f.service, PGT_BRIDGE, "claude", "claude", f.models["claude"], contracts.Provider_Fault{kind = .Auth_Required, scope = .Profile, reason_code = "claude_auth"}))
	for _ in 0 ..< 2 {
		sel, serr := pgt_select(&f, ref)
		testing.expect(t, serr.code == .None && sel.entry.provider == "pi", serr.message)
		cooled := false
		for s in sel.skipped do if s.position == 0 && s.reason == .Cooling_Down && s.cause == "claude_auth" do cooled = true
		testing.expect(t, cooled)
		testing.expect_value(t, record_use(&f.service, sel.provider_group_id, PGT_BRIDGE, sel.entry).code, domain.Error_Code.None)
	}
	// Everything excluded or cooled: no valid entry, with every reason listed.
	testing.expect(t, record_fault(&f.service, PGT_BRIDGE, "pi", "", f.models["pi"], contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry, retry_after_ms = 60_000}))
	_, serr := pgt_select(&f, ref)
	testing.expect(t, serr.code == .Provider_Unavailable && serr.cause == "provider_group_no_valid_entry")
	testing.expect(t, strings.contains(serr.details_json, `"position":0,"reason":"cooling_down"`) && strings.contains(serr.details_json, `"position":1,"reason":"not_launchable"`) && strings.contains(serr.details_json, `"position":2,"reason":"cooling_down"`), serr.details_json)
	// REQ-AGYQ-8: the earliest cooldown end (pi's minute, before claude's
	// hour of auth) rides along as retry_after_ms.
	testing.expect(t, strings.contains(serr.details_json, `],"retry_after_ms":60000}`), serr.details_json)
	// The quota cooldown expires; clearing the bridge's claude cooldowns
	// (a healthy discovery report) brings claude back.
	pgt_now_value = time.time_add(pgt_now_value, 2 * time.Minute)
	testing.expect_value(t, health_clear(&f.service.health, PGT_BRIDGE, "claude"), 1)
	sel, serr2 := pgt_select(&f, ref)
	testing.expect(t, serr2.code == .None && sel.entry.provider == "claude", serr2.message)
}
