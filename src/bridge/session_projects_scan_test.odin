package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file") scan_test_release: sync.Sema
@(private = "file") scan_test_calls: int

@(private = "file")
scan_test_result :: proc() -> Session_Projects_Result {
	r := Session_Projects_Result{type = "session_projects_result", ok = true}
	r.projects = make([dynamic]Session_Project, runtime.heap_allocator())
	append(&r.projects, Session_Project{source = strings.clone("Claude Code", runtime.heap_allocator()), path = strings.clone("-srv-app", runtime.heap_allocator()), sessions = 1})
	return r
}

// A scan that blocks (as open() on a macOS privacy-protected folder does until
// the permission prompt is answered) still gets a reply before the deadline;
// the finished scan is delivered to the next request and only one scan runs.
@(private = "file")
scan_case_blocked :: proc(t: ^testing.T) {
	session_projects_scan_reset_for_test()
	defer session_projects_scan_reset_for_test()
	prev := session_projects_scan_hook
	defer session_projects_scan_hook = prev
	scan_test_calls = 0
	session_projects_scan_hook = proc(_: i64) -> Session_Projects_Result {
		sync.atomic_add(&scan_test_calls, 1)
		sync.sema_wait(&scan_test_release)
		return scan_test_result()
	}

	start := time.tick_now()
	first, complete := session_projects_scan_bounded(time.to_unix_nanoseconds(time.now()) + i64(600 * time.Millisecond))
	testing.expect(t, !complete)
	testing.expect(t, first.pending && first.truncated && first.ok)
	testing.expect_value(t, len(first.projects), 0)
	testing.expect(t, time.tick_since(start) < 2 * time.Second, "reply waited past the deadline")
	session_projects_scan_destroy(&first)

	// Still blocked: a second request joins the running scan instead of starting another.
	second, complete2 := session_projects_scan_bounded(time.to_unix_nanoseconds(time.now()) + i64(400 * time.Millisecond))
	testing.expect(t, !complete2 && second.pending)
	session_projects_scan_destroy(&second)
	testing.expect_value(t, sync.atomic_load(&scan_test_calls), 1)

	// The prompt is answered: the next request collects the finished scan.
	sync.sema_post(&scan_test_release)
	third, complete3 := session_projects_scan_bounded(time.to_unix_nanoseconds(time.now()) + i64(3 * time.Second))
	defer session_projects_scan_destroy(&third)
	testing.expect(t, complete3)
	testing.expect(t, !third.pending)
	testing.expect_value(t, len(third.projects), 1)
	testing.expect_value(t, sync.atomic_load(&scan_test_calls), 1)
}

// A scan that finishes in time is returned directly, and each request scans afresh.
@(private = "file")
scan_case_completed :: proc(t: ^testing.T) {
	session_projects_scan_reset_for_test()
	defer session_projects_scan_reset_for_test()
	prev := session_projects_scan_hook
	defer session_projects_scan_hook = prev
	scan_test_calls = 0
	session_projects_scan_hook = proc(_: i64) -> Session_Projects_Result {
		sync.atomic_add(&scan_test_calls, 1)
		return scan_test_result()
	}
	for _ in 0 ..< 2 {
		r, complete := session_projects_scan_bounded(time.to_unix_nanoseconds(time.now()) + i64(3 * time.Second))
		testing.expect(t, complete && !r.pending && !r.truncated)
		testing.expect_value(t, len(r.projects), 1)
		session_projects_scan_destroy(&r)
	}
	testing.expect_value(t, sync.atomic_load(&scan_test_calls), 2)
}

// One test: the scan slot and hook are process-wide, and tests run in parallel.
@(test)
session_projects_scan_bounded_reply :: proc(t: ^testing.T) {
	scan_case_blocked(t)
	scan_case_completed(t)
}
