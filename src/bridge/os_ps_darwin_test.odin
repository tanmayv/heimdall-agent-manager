#+build darwin
package main

import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// RT1 (REQ-ZL-1): on macOS bridge_os_ps reads the process table in process. It
// used to exec setuid /bin/ps, which returned ok=false and left one zombie child
// per call. Six calls must succeed, list this process with its real parent and
// a resident size, parse with both callers' parsers, and leave no zombie (nor
// any new) child behind.
@(test)
test_bridge_os_ps_no_zombie_darwin :: proc(t: ^testing.T) {
	// The zombie-children test makes a zombie on purpose; not while this counts.
	sync.mutex_lock(&bridge_test_children_mutex)
	defer sync.mutex_unlock(&bridge_test_children_mutex)
	self := i32(posix.getpid())
	parent := i32(posix.getppid())
	children_before, _, before_ok := darwin_ps_count_children(self)
	testing.expect(t, before_ok, "children listed before")

	for i in 0 ..< 5 {
		out, ok := bridge_os_ps(.Cputime, context.temp_allocator)
		testing.expectf(t, ok, "cputime call %d ok", i)
		rows := heartbeat_stats_parse_ps(out, context.temp_allocator)
		testing.expectf(t, len(rows) > 0, "cputime call %d has rows", i)
		lines := strings.count(out, "\n")
		testing.expectf(t, len(rows) == lines, "cputime call %d: every row parses (%d of %d)", i, len(rows), lines)
		found := false
		for p in rows {
			if p.pid != self do continue
			found = true
			testing.expect_value(t, p.ppid, parent)
			testing.expect(t, p.rss_bytes > 1 << 20 && p.rss_bytes < 1 << 40, "own rss sane")
			testing.expect(t, p.cpu_seconds >= 0 && p.cpu_seconds < 86400, "own cputime sane")
			testing.expect(t, len(p.args) > 0, "own args present")
		}
		testing.expectf(t, found, "cputime call %d lists this process", i)
	}

	out, ok := bridge_os_ps(.Percent, context.temp_allocator)
	testing.expect(t, ok, "percent call ok")
	procs := process_tree_parse_ps_output(out, context.temp_allocator)
	testing.expect(t, len(procs) > 0, "percent call has rows")
	testing.expect_value(t, len(procs), strings.count(out, "\n"))
	found := false
	for p in procs {
		if p.pid != self do continue
		found = true
		testing.expect_value(t, p.ppid, parent)
		testing.expect(t, p.rss_kb > 1024, "own rss sane")
		testing.expect(t, p.cpu_percent >= 0 && p.cpu_percent < 100_000, "own %cpu sane")
	}
	testing.expect(t, found, "percent call lists this process")
	log.infof("bridge_os_ps: %d rows (.Percent)", len(procs))
	for line in strings.split_lines(out, context.temp_allocator) {
		if strings.has_prefix(line, fmt.tprintf("%d ", self)) || strings.has_prefix(line, "1 ") do log.infof("row: %s", line)
	}

	children_after, zombies, after_ok := darwin_ps_count_children(self)
	testing.expect(t, after_ok, "children listed after")
	testing.expect_value(t, zombies, 0)
	testing.expectf(t, children_after <= children_before, "no new children (%d before, %d after)", children_before, children_after)
}

// darwin_ps_count_children counts parent's children and how many are zombies,
// from the same in-process table, so the check itself spawns nothing.
darwin_ps_count_children :: proc(parent: i32) -> (children: int, zombies: int, ok: bool) {
	procs, procs_ok := darwin_ps_list(context.temp_allocator)
	if !procs_ok do return 0, 0, false
	for kp in procs {
		if kp.ppid != parent do continue
		children += 1
		if kp.stat == DARWIN_SZOMB do zombies += 1
	}
	return children, zombies, true
}
