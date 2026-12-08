#+build linux
package main

import "core:testing"

@(test)
test_caller_identity_parse_proc_stat :: proc(t: ^testing.T) {
	// comm may hold spaces and ')' — fields come after the LAST ')'.
	line := "4242 (a) b (c)) S 77 4242 4242 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 10"
	p, ok := caller_process_parse_stat(4242, line)
	testing.expect(t, ok)
	testing.expect_value(t, p.pid, i32(4242))
	testing.expect_value(t, p.ppid, i32(77))
	testing.expect_value(t, p.start, i64(987654))
	_, zombie := caller_process_parse_stat(4242, "4242 (sh) Z 77 4242 4242 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 987654 0 0")
	testing.expect(t, !zombie, "a zombie is not a live caller")
	_, short := caller_process_parse_stat(4242, "4242 (sh) S 77")
	testing.expect(t, !short, "a truncated stat line is refused")
}
