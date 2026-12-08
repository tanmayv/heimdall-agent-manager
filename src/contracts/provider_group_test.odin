package contracts

import "core:testing"

@(test)
test_provider_group_strategy_names_round_trip :: proc(t: ^testing.T) {
	for name, s in PROVIDER_GROUP_STRATEGY_NAMES {
		testing.expect(t, name != "")
		got, ok := provider_group_strategy_parse(name)
		testing.expectf(t, ok && got == s, "%s parses to %v", name, got)
		testing.expect_value(t, provider_group_strategy_name(s), name)
	}
	testing.expect_value(t, provider_group_strategy_name(.Round_Robin), "round_robin")
	testing.expect_value(t, provider_group_strategy_name(.LRU), "lru")
	testing.expect_value(t, provider_group_strategy_name(.MRU), "mru")
	testing.expect_value(t, provider_group_strategy_name(.Ordered), "ordered")
	for bad in ([]string{"", "RoundRobin", "LRU", "random"}) {
		_, ok := provider_group_strategy_parse(bad)
		testing.expectf(t, !ok, "%q must not parse", bad)
	}
}

@(test)
test_provider_group_transport_valid_accepts_default_and_known_transports :: proc(t: ^testing.T) {
	for ok in ([]string{"", "pty", "acp"}) do testing.expectf(t, provider_group_transport_valid(ok), "%q is a valid entry transport", ok)
	for bad in ([]string{"PTY", "ACP", " pty", "acp ", "ssh", "codex_app_server"}) do testing.expectf(t, !provider_group_transport_valid(bad), "%q must be rejected", bad)
}

@(test)
test_provider_group_entries_validate :: proc(t: ^testing.T) {
	ok_entries := []Provider_Group_Entry{
		{position = 0, provider = "claude", provider_profile = "secondary", model = "opus"},
		{position = 1, provider = "claude", provider_profile = "secondary", model = "opus", transport = "pty"}, // differs by transport
		{position = 2, provider = "codex", transport = "acp"},
	}
	problem, idx := provider_group_entries_validate(ok_entries)
	testing.expect_value(t, problem, Provider_Group_Invalid.None)
	testing.expect_value(t, idx, -1)

	problem, _ = provider_group_entries_validate(nil)
	testing.expect_value(t, problem, Provider_Group_Invalid.No_Entries)

	too_many: [PROVIDER_GROUP_MAX_ENTRIES + 1]Provider_Group_Entry
	for &e, i in too_many do e = {position = i, provider = "claude", model = "m"}
	problem, _ = provider_group_entries_validate(too_many[:])
	testing.expect_value(t, problem, Provider_Group_Invalid.Too_Many_Entries)
	// Exactly the maximum is accepted (positions and choices unique).
	max_entries: [PROVIDER_GROUP_MAX_ENTRIES]Provider_Group_Entry
	models := [PROVIDER_GROUP_MAX_ENTRIES]string{
		"m00", "m01", "m02", "m03", "m04", "m05", "m06", "m07", "m08", "m09", "m10", "m11", "m12", "m13", "m14", "m15",
		"m16", "m17", "m18", "m19", "m20", "m21", "m22", "m23", "m24", "m25", "m26", "m27", "m28", "m29", "m30", "m31",
	}
	for &e, i in max_entries do e = {position = i, provider = "claude", model = models[i]}
	problem, _ = provider_group_entries_validate(max_entries[:])
	testing.expect_value(t, problem, Provider_Group_Invalid.None)

	Case :: struct {
		entries: []Provider_Group_Entry,
		want:    Provider_Group_Invalid,
		index:   int,
	}
	cases := []Case{
		{{{position = 0, provider = "  "}}, .Missing_Provider, 0},
		{{{position = 0, provider = "claude"}, {position = 1, provider = "codex", transport = "ssh"}}, .Invalid_Transport, 1},
		{{{position = 0, provider = "claude", transport = "ACP"}}, .Invalid_Transport, 0},
		{{{position = -1, provider = "claude"}}, .Negative_Position, 0},
		{{{position = 3, provider = "claude"}, {position = 3, provider = "codex"}}, .Duplicate_Position, 1},
		{{{position = 0, provider = "claude", model = "opus"}, {position = 1, provider = "claude", model = "opus"}}, .Duplicate_Entry, 1},
	}
	for c in cases {
		p, i := provider_group_entries_validate(c.entries)
		testing.expectf(t, p == c.want && i == c.index, "want %v@%d got %v@%d", c.want, c.index, p, i)
		testing.expect(t, provider_group_invalid_name(p) != "")
	}
	testing.expect_value(t, provider_group_invalid_name(.None), "")
}

@(test)
test_provider_group_id_and_spec_validate :: proc(t: ^testing.T) {
	testing.expect(t, provider_group_id_valid("pg_18ef096f55cbaadd"))
	testing.expect(t, provider_group_id_valid("pg_a-B_9"))
	for bad in ([]string{"", "pg_", "pg", "grp_1", "pg_has space", "pg_semi;colon"}) {
		testing.expectf(t, !provider_group_id_valid(bad), "%q must be invalid", bad)
	}
	entries := []Provider_Group_Entry{{position = 0, provider = "claude"}}
	p, _ := provider_group_spec_validate({id = "pg_1", strategy = .LRU, entries = entries})
	testing.expect_value(t, p, Provider_Group_Invalid.None)
	p, _ = provider_group_spec_validate({entries = entries}) // inline: id ""
	testing.expect_value(t, p, Provider_Group_Invalid.None)
	p, _ = provider_group_spec_validate({id = "bogus", entries = entries})
	testing.expect_value(t, p, Provider_Group_Invalid.Invalid_Id)
}

@(test)
test_provider_group_ref_inline_and_strategy :: proc(t: ^testing.T) {
	ref := Provider_Group_Ref{provider = "codex", provider_profile = "work", model = "gpt-5"}
	testing.expect(t, !provider_group_ref_is_named(ref))
	spec, ok := provider_group_spec_inline(ref, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, spec.id, "")
	testing.expect_value(t, spec.strategy, Provider_Group_Strategy.Ordered)
	testing.expect_value(t, len(spec.entries), 1)
	testing.expect_value(t, spec.entries[0], Provider_Group_Entry{position = 0, provider = "codex", provider_profile = "work", model = "gpt-5"})
	p, _ := provider_group_spec_validate(spec)
	testing.expect_value(t, p, Provider_Group_Invalid.None)

	named := Provider_Group_Ref{provider_group_id = "pg_x"}
	testing.expect(t, provider_group_ref_is_named(named))
	_, ok = provider_group_spec_inline(named, context.temp_allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, provider_group_ref_strategy(named, .MRU), Provider_Group_Strategy.MRU)
	named.strategy = Provider_Group_Strategy.Round_Robin // explicit zero value still overrides
	testing.expect_value(t, provider_group_ref_strategy(named, .MRU), Provider_Group_Strategy.Round_Robin)
}
