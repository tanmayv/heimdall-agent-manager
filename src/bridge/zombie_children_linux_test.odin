#+build linux
package main

import "core:testing"

// REQ-ZL-2 (Linux): /proc/<pid>/stat parsing for the zombie counter. comm may
// contain spaces and parentheses; state and ppid follow the LAST ')'.
@(test)
test_zombie_children_parse_proc_stat :: proc(t: ^testing.T) {
	state, ppid, comm, ok := zombie_children_parse_proc_stat("4242 (ps) Z 1000 4242 4242 0 -1 4228108 0")
	testing.expect(t, ok, "parsed")
	testing.expect_value(t, state, u8('Z'))
	testing.expect_value(t, ppid, i32(1000))
	testing.expect_value(t, comm, "ps")
	state, ppid, comm, ok = zombie_children_parse_proc_stat("7 (a (b) c) S 1 7 7")
	testing.expect(t, ok, "comm with parentheses")
	testing.expect_value(t, state, u8('S'))
	testing.expect_value(t, ppid, i32(1))
	testing.expect_value(t, comm, "a (b) c")
	_, _, _, ok = zombie_children_parse_proc_stat("garbage")
	testing.expect(t, !ok, "no parentheses refused")
	_, _, _, ok = zombie_children_parse_proc_stat("1 (x) Z")
	testing.expect(t, !ok, "missing ppid refused")
}
