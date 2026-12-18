package main

// The setup wizard's project discovery must answer within the command's
// deadline even when a filesystem call blocks. On macOS, opening or listing a
// privacy-protected folder (Desktop, Documents, Downloads, iCloud Drive) from
// the bridge can block in the kernel until the user answers a permission
// prompt, and a deadline check between steps cannot interrupt that. So the
// scan runs on its own thread: the command waits for it until its deadline and
// otherwise replies "pending" at once. A later request picks up the finished
// scan (one scan at a time; a blocked scan is never started twice).

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

// Generous bound for the background scan itself; the reply is bounded separately.
SESSION_SCAN_BUDGET :: 60 * time.Second
// Reply wait when the command carries no worker deadline (direct dispatch).
SESSION_SCAN_FALLBACK_WAIT :: 7 * time.Second
// Left for marshalling and sending the reply before the command deadline.
SESSION_SCAN_REPLY_MARGIN :: 300 * time.Millisecond
SESSION_SCAN_POLL :: 25 * time.Millisecond

Session_Scan :: struct {
	done: bool, // atomic; set by the scan thread once result is complete
	result: Session_Projects_Result,
}

// Test seam: the scan body.
session_projects_scan_hook: proc(deadline_ns: i64) -> Session_Projects_Result = session_projects_scan_default

@(private = "file") session_scan_mu: sync.Mutex
@(private = "file") session_scan_current: ^Session_Scan

session_projects_scan_default :: proc(deadline_ns: i64) -> Session_Projects_Result {
	return session_projects_discover(nil, bridge_fs_root, deadline_ns)
}

@(private = "file")
session_scan_run :: proc(scan: ^Session_Scan) {
	context.allocator = runtime.heap_allocator()
	defer free_all(context.temp_allocator)
	scan.result = session_projects_scan_hook(time.to_unix_nanoseconds(time.now()) + i64(SESSION_SCAN_BUDGET))
	sync.atomic_store(&scan.done, true)
}

// session_projects_scan_bounded returns the scan result (complete=true) or,
// when the scan has not finished by the deadline, an empty result marked
// pending and truncated (complete=false). The returned result is heap
// allocated: free it with session_projects_scan_destroy.
session_projects_scan_bounded :: proc(deadline_ns: i64) -> (result: Session_Projects_Result, complete: bool) {
	now := time.to_unix_nanoseconds(time.now())
	wait_until := now + i64(SESSION_SCAN_FALLBACK_WAIT)
	if deadline_ns > 0 do wait_until = deadline_ns - i64(SESSION_SCAN_REPLY_MARGIN)

	sync.mutex_lock(&session_scan_mu)
	scan := session_scan_current
	if scan == nil {
		scan = new(Session_Scan, runtime.heap_allocator())
		if thread.create_and_start_with_poly_data(scan, session_scan_run, self_cleanup = true) == nil {
			free(scan, runtime.heap_allocator())
			sync.mutex_unlock(&session_scan_mu)
			return session_scan_pending(), false
		}
		session_scan_current = scan
	}
	sync.mutex_unlock(&session_scan_mu)

	for !sync.atomic_load(&scan.done) && time.to_unix_nanoseconds(time.now()) < wait_until {
		time.sleep(SESSION_SCAN_POLL)
	}

	sync.mutex_lock(&session_scan_mu)
	defer sync.mutex_unlock(&session_scan_mu)
	// Deliver a finished scan once; another waiter that loses the race reports
	// pending and its retry starts a fresh scan.
	if session_scan_current == scan && sync.atomic_load(&scan.done) {
		session_scan_current = nil
		result = scan.result
		free(scan, runtime.heap_allocator())
		return result, true
	}
	return session_scan_pending(), false
}

@(private = "file")
session_scan_pending :: proc() -> Session_Projects_Result {
	return Session_Projects_Result{type = "session_projects_result", ok = true, truncated = true, pending = true, projects = make([dynamic]Session_Project, runtime.heap_allocator())}
}

session_projects_scan_destroy :: proc(result: ^Session_Projects_Result) {
	context.allocator = runtime.heap_allocator()
	session_projects_destroy(result)
}

// Test helper: forget a scan left running by a test (its thread keeps the memory).
session_projects_scan_reset_for_test :: proc() {
	sync.mutex_lock(&session_scan_mu)
	session_scan_current = nil
	sync.mutex_unlock(&session_scan_mu)
}
