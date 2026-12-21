package contracts

import "core:testing"

@(test)
test_skill_catalog_wire_names_round_trip :: proc(t: ^testing.T) {
	for name, v in SKILL_SOURCE_WIRE {
		got, ok := skill_source_parse(name)
		testing.expect(t, ok && got == v, name)
	}
	for name, v in SKILL_INSTALL_SCOPE_WIRE {
		got, ok := skill_install_scope_parse(name)
		testing.expect(t, ok && got == v, name)
	}
	for name, v in SKILL_DELIVERY_REASON_WIRE {
		got, ok := skill_delivery_reason_parse(name)
		testing.expect(t, ok && got == v, name)
	}
	_, ok := skill_kind_parse("plugin")
	testing.expect(t, !ok, "unknown kind rejected")
	_, ok = skill_usage_signal_parse("")
	testing.expect(t, !ok, "empty signal rejected")
	_, ok = skill_delivery_status_parse("Delivered")
	testing.expect(t, !ok, "wire names are case-sensitive")
}

@(test)
test_skill_catalog_slug_rule :: proc(t: ^testing.T) {
	testing.expect(t, skill_slug_valid("release-checklist-2"))
	testing.expect(t, skill_slug_valid("a"))
	testing.expect(t, !skill_slug_valid(""))
	testing.expect(t, !skill_slug_valid("Release"))
	testing.expect(t, !skill_slug_valid("a_b"))
	testing.expect(t, !skill_slug_valid("a/b"))
	long :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	testing.expect(t, len(long) == SKILL_SLUG_MAX && skill_slug_valid(long))
	testing.expect(t, !skill_slug_valid("a" + long))
}

@(test)
test_skill_usage_quality_defaults :: proc(t: ^testing.T) {
	// Only claude has recorded sessions with every rule firing: over PTY (T6
	// spike) and over ACP without the plugin hooks (T6b), §5.3. Nothing else
	// is Exact.
	for e in skill_usage_quality_table do testing.expect(t, e.quality != .Exact || e.provider == "claude", e.provider)
	testing.expect_value(t, skill_usage_quality("claude", "pty"), Skill_Usage_Quality.Exact)
	testing.expect_value(t, skill_usage_quality("claude", ""), Skill_Usage_Quality.Exact)
	testing.expect_value(t, skill_usage_quality("claude", "acp"), Skill_Usage_Quality.Exact)
	testing.expect_value(t, skill_usage_quality("codex", "pty"), Skill_Usage_Quality.Best_Effort)
	testing.expect_value(t, skill_usage_quality("codex", "acp"), Skill_Usage_Quality.Best_Effort)
	testing.expect_value(t, skill_usage_quality("pi", "pty"), Skill_Usage_Quality.Not_Tracked)
	testing.expect_value(t, skill_usage_quality("copilot", "pty"), Skill_Usage_Quality.Not_Tracked)
	testing.expect_value(t, skill_usage_quality("unknown", "acp"), Skill_Usage_Quality.Not_Tracked)
}
