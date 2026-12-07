package providergroup

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import placement "odin_test:hub/service/placement"

// REQ-PG-5: a group stored where a concrete runtime is needed (Fleet settings,
// a new instance) stands for its first entry launchable on the bridge.
@(test)
test_provider_group_representative :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	g, gerr := create(&f.service, PGT_OWNER, Group_Input{name = "R", strategy = .Round_Robin, entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "copilot"), pgt_entry(&f, 1, "pi"), pgt_entry(&f, 2, "claude")}})
	if !testing.expect(t, gerr.code == .None, gerr.message) do return
	ref := contracts.Provider_Group_Ref{provider_group_id = g.provider_group_id}
	p, profile, model, err := representative(&f.service, PGT_OWNER, "a", PGT_BRIDGE, ref)
	testing.expect(t, err.code == .None, err.message)
	testing.expect_value(t, p, "pi") // copilot is absent on the bridge
	testing.expect_value(t, profile, "pi")
	testing.expect_value(t, model, f.models["pi"])
	// Cooldowns do not move the representative: launch selection owns them.
	record_fault(&f.service, PGT_BRIDGE, "pi", "", f.models["pi"], contracts.Provider_Fault{kind = .Quota_Exhausted, scope = .Entry})
	p, _, _, err = representative(&f.service, PGT_OWNER, "a", PGT_BRIDGE, ref)
	testing.expect(t, err.code == .None && p == "pi")
	// Another owner's group is not found; a group with no launchable entry
	// names every skip.
	_, _, _, err = representative(&f.service, "bob", "a", PGT_BRIDGE, ref)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	only_absent, _ := create(&f.service, PGT_OWNER, Group_Input{name = "Absent", entries = []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "copilot")}})
	_, _, _, err = representative(&f.service, PGT_OWNER, "a", PGT_BRIDGE, contracts.Provider_Group_Ref{provider_group_id = only_absent.provider_group_id})
	testing.expect_value(t, err.cause, "provider_group_no_valid_entry")
}

// REQ-PG-5: action target rules and bot placement candidates that name a group
// place on its entries, carrying the group into the matched candidate.
@(test)
test_provider_group_expand_rules :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	entries := []contracts.Provider_Group_Entry{pgt_entry(&f, 0, "codex"), {position = 1, provider = "pi"}}
	g, gerr := create(&f.service, PGT_OWNER, Group_Input{name = "E", entries = entries})
	if !testing.expect(t, gerr.code == .None, gerr.message) do return

	plain := []placement.Rule{{position = 0, bridge_id = PGT_BRIDGE, provider = "claude", model = placement.ANY}}
	same, err := expand_rules(nil, PGT_OWNER, plain)
	testing.expect(t, err.code == .None && len(same) == 1 && raw_data(same) == raw_data(plain), "plain rules pass through without a service")

	rules := []placement.Rule{
		{position = 0, bridge_id = PGT_BRIDGE, provider = "claude", model = placement.ANY, tier = .Allowed},
		{position = 1, bridge_id = placement.ANY, provider = placement.ANY, model = placement.ANY, tier = .Preferred, provider_group_id = g.provider_group_id, provider_group_strategy = "lru"},
	}
	out: []placement.Rule
	out, err = expand_rules(&f.service, PGT_OWNER, rules)
	if !testing.expect(t, err.code == .None, err.message) || !testing.expect_value(t, len(out), 3) do return
	testing.expect(t, out[0].provider == "claude" && out[0].provider_group_id == "")
	testing.expect(t, out[1].position == 1 && out[1].tier == .Preferred && out[1].bridge_id == placement.ANY && out[1].provider == "codex" && out[1].model == f.models["codex"])
	testing.expect(t, out[2].provider == "pi" && out[2].model == placement.ANY, "an entry without a model matches any model")
	for r in out[1:] do testing.expect(t, r.provider_group_id == g.provider_group_id && r.provider_group_strategy == "lru")

	// The matched candidate carries the group of the rule it matched.
	all := []placement.Candidate{{bridge_id = PGT_BRIDGE, provider = "pi", model = f.models["pi"]}, {bridge_id = PGT_BRIDGE, provider = "claude", model = f.models["claude"]}}
	ordered := placement.match(out, all, context.temp_allocator)
	if testing.expect_value(t, len(ordered), 2) {
		testing.expect(t, ordered[0].provider == "pi" && ordered[0].provider_group_id == g.provider_group_id, "the preferred group rule ranks first")
		testing.expect(t, ordered[1].provider == "claude" && ordered[1].provider_group_id == "")
	}

	_, err = expand_rules(nil, PGT_OWNER, rules)
	testing.expect_value(t, err.code, domain.Error_Code.Provider_Unavailable)
	_, err = expand_rules(&f.service, "bob", rules)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
}

// REQ-DET-5: a healthy discovery clears only the auth cooldowns it answers.
@(test)
test_provider_group_health_clear_auth :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Pgt_Fixture
	defer pgt_close(&f)
	if !pgt_setup(t, &f) do return
	now := service_now(&f.service)
	h := &f.service.health
	testing.expect(t, health_record(h, PGT_BRIDGE, "claude", "", "m1", {kind = .Auth_Required, scope = .Profile}, now))
	testing.expect(t, health_record(h, PGT_BRIDGE, "claude", "work", "m1", {kind = .Auth_Required, scope = .Profile}, now))
	testing.expect(t, health_record(h, PGT_BRIDGE, "claude", "", "m2", {kind = .Quota_Exhausted, scope = .Entry}, now))
	testing.expect(t, health_record(h, "other", "claude", "", "m1", {kind = .Auth_Required, scope = .Provider}, now))

	testing.expect_value(t, health_clear_auth(&f.service, PGT_BRIDGE, "claude", "claude"), 1)
	_, cooling := health_cooling(h, PGT_BRIDGE, "claude", "", "m1", now)
	testing.expect(t, !cooling, "the default login's auth cooldown is cleared")
	_, cooling = health_cooling(h, PGT_BRIDGE, "claude", "work", "m1", now)
	testing.expect(t, cooling, "another login's auth cooldown stays")
	_, cooling = health_cooling(h, PGT_BRIDGE, "claude", "", "m2", now)
	testing.expect(t, cooling, "a quota cooldown stays")
	_, cooling = health_cooling(h, "other", "claude", "", "m1", now)
	testing.expect(t, cooling, "another bridge stays")
	testing.expect_value(t, health_clear_auth(nil, PGT_BRIDGE, "claude", ""), 0)
}
