package main

// C5.4 review: `ham-hub remote-bridges` must never widen a per-account command to
// every account on a typo.

import "core:testing"
import app "odin_test:hub/app"

@(test)
test_remote_bridges_args_refuse_scope_widening_typos :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	ok_cases := [][]string{
		{"ham-hub", "remote-bridges", "pause"},
		{"ham-hub", "remote-bridges", "resume", "--owner", "usr_1"},
		{"ham-hub", "remote-bridges", "pause", "--owner=usr_1"},
		{"ham-hub", "remote-bridges", "status"},
		{"ham-hub", "remote-bridges", "pause", "--db", "/x/hub.db", "--owner", "usr_1"},
	}
	for argv in ok_cases {
		_, ok, msg := remote_bridges_args(argv)
		testing.expectf(t, ok, "%v: %s", argv, msg)
	}
	a, _, _ := remote_bridges_args({"ham-hub", "remote-bridges", "pause", "--db", "/x/hub.db", "--owner", "usr_1"})
	testing.expect_value(t, a.owner, "usr_1")
	testing.expect_value(t, len(a.global), 3) // program, --db, its value
	bad_cases := [][]string{
		{"ham-hub", "remote-bridges", "resume", "--owner"},            // value forgotten
		{"ham-hub", "remote-bridges", "resume", "--owner", ""},        // empty value
		{"ham-hub", "remote-bridges", "resume", "--owner="},           // empty value
		{"ham-hub", "remote-bridges", "resume", "--owner", "--db"}, // a flag, not an id
		{"ham-hub", "remote-bridges", "pause", "--owner", "a", "--owner", "b"},
		{"ham-hub", "remote-bridges", "status", "--owner", "usr_1"},
		{"ham-hub", "remote-bridges", "pause", "usr_1"},               // a stray word
		{"ham-hub", "remote-bridges", "stop"},                         // unknown action
		{"ham-hub", "remote-bridges"},
	}
	for argv in bad_cases {
		_, ok, _ := remote_bridges_args(argv)
		testing.expectf(t, !ok, "%v must be refused", argv)
	}
	// A mistyped flag (--user for --owner) passes this parse as a hub flag and is then
	// refused by the strict hub flag parser, so it never reaches the switch.
	m, ok, _ := remote_bridges_args({"ham-hub", "remote-bridges", "resume", "--user", "usr_1"})
	testing.expect(t, ok && m.owner == "", "parsed as a hub flag")
	config := app.default_config()
	gok, _ := parse_arg_list(&config, m.global, true)
	testing.expect(t, !gok, "the strict hub flag parser refuses --user")
}
