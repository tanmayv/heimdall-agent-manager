package contracts

import json "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
codex_context_tokens_subtracts_reasoning_and_clamps :: proc(t: ^testing.T) {
	testing.expect_value(t, codex_context_tokens(31000, 500), i64(30500))
	testing.expect_value(t, codex_context_tokens(31000, 0), i64(31000))
	testing.expect_value(t, codex_context_tokens(31000, -7), i64(31000))
	testing.expect_value(t, codex_context_tokens(100, 500), i64(0))
}

// Every capability has a distinct, non-empty wire name (the hello vocabulary).
@(test)
ext_capability_names_are_distinct :: proc(t: ^testing.T) {
	seen: map[string]bool
	defer delete(seen)
	for c in Ext_Capability {
		name := ext_capability_name(c)
		testing.expectf(t, name != "", "%v has no wire name", c)
		testing.expectf(t, !seen[name], "%v reuses %q", c, name)
		seen[name] = true
	}
	testing.expect_value(t, ext_capability_name(.Usage), "usage")
}

@(test)
ext_normalize_diff_preserves_short_and_owns_truncated_payload :: proc(t: ^testing.T) {
	prefix := strings.repeat("x", EXT_DIFF_MAX_BYTES, context.temp_allocator)
	large := strings.concatenate({prefix, "end"}, context.temp_allocator)
	want_large := strings.concatenate({prefix, EXT_TRUNCATED_MARKER}, context.temp_allocator)
	cases := [?]struct {
		diff, flag, want: string,
		truncated: bool,
	}{
		{"short", `,"diff_truncated":false`, "short", false},
		{large, "", want_large, true},
		{large, `,"diff_truncated":"old"`, want_large, true},
	}
	for c in cases {
		raw := strings.concatenate({`{"payload":{"diff":"`, c.diff, `"`, c.flag, `}}`}, context.temp_allocator)
		events, err := ext_split_events(raw)
		defer ext_split_events_destroy(events)
		testing.expect(t, err == .None && len(events) == 1)
		if len(events) != 1 do continue
		value, parse_err := json.parse_string(events[0], allocator = context.temp_allocator)
		testing.expect(t, parse_err == .None)
		root, _ := value.(json.Object)
		payload, _ := root["payload"].(json.Object)
		got, _ := payload["diff"].(json.String)
		testing.expect(t, string(got) == c.want, "normalization must preserve the expected diff")
		truncated, ok := payload["diff_truncated"].(json.Boolean)
		testing.expect(t, ok && bool(truncated) == c.truncated)
	}
}
