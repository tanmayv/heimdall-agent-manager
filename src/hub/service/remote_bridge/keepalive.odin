// Hub keepalive for the Worker's silence backstop (E8-F1; contract in
// docs/plans/c2-cloudflare-worker-increments.md "Keep-alive"). The Worker stops a
// container once the hub has made no start/status call for HUB_SILENCE_LIMIT_MS. A
// connected bridge makes no control calls, so without this a healthy bridge was cut
// off one limit after its start. While the hub wants a bridge up (starting or
// connected) it reads the status at least once per KEEPALIVE_INTERVAL_MS. A hub that
// is gone makes no reads, so the backstop still stops the container.
//
// Only starting and connected count: a draining, sleeping, needs_reenroll or disabled
// record must never keep a container alive (C5 §3.2). C5.2's monitor replaces this
// loop and keeps the same contract.
package remote_bridge

import "base:runtime"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// KEEPALIVE_INTERVAL_MS: well inside any sensible HUB_SILENCE_LIMIT_MS (default 6 h;
// the README asks for well above 5 min). Reads share the per-owner
// status limit (status.odin), which this pace never approaches.
KEEPALIVE_INTERVAL_MS :: 5 * 60 * 1000

// Keepalive reads run on the reaper thread, so a Worker outage must cost little: one
// attempt with a short timeout (a missed read is tolerated, the next is an interval
// later), and a sweep stops after KEEPALIVE_MAX_FAILED_PER_SWEEP unanswered reads.
// The owners it skipped are still due and are read on the next sweep. Worst case per
// sweep: KEEPALIVE_MAX_FAILED_PER_SWEEP x KEEPALIVE_TIMEOUT_MS.
KEEPALIVE_TIMEOUT_MS :: 5_000
KEEPALIVE_MAX_FAILED_PER_SWEEP :: 2

// keepalive_all reads the Worker status of every starting or connected record whose
// last keepalive read is KEEPALIVE_INTERVAL_MS old (reaper: every sweep). A read that
// was made counts even if the Worker did not answer: the next one is due an interval
// later, and the silence limit leaves room for several misses. Returns the reads made.
keepalive_all :: proc(svc: ^Service, worker: ^Worker_Client) -> (int, domain.Domain_Error) {
	if worker == nil || !worker.enabled do return 0, {}
	now, ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	if !ok do return 0, {}
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Starting, .Connected})
	if err.code != .None do return 0, err
	keepalive_forget_others(svc, rows)
	quick := worker^ // shares the key and URL; never destroyed
	quick.max_attempts = 1
	quick.timeout_ms = KEEPALIVE_TIMEOUT_MS
	reads, failed := 0, 0
	for r in rows {
		if failed >= KEEPALIVE_MAX_FAILED_PER_SWEEP do break
		if !keepalive_due(svc, r.owner_user_id, now) do continue
		_, answered, limited := read_status(svc, r.owner_user_id, &quick, .Monitor)
		if limited do continue // another read just happened; try again next sweep
		keepalive_note(svc, r.owner_user_id, now)
		reads += 1
		if !answered do failed += 1
	}
	return reads, {}
}

@(private = "file")
keepalive_due :: proc(svc: ^Service, owner: domain.User_ID, now: i64) -> bool {
	sync.mutex_lock(&svc.keepalive_mu)
	defer sync.mutex_unlock(&svc.keepalive_mu)
	at, found := svc.keepalive_at[string(owner)]
	return !found || now - at >= KEEPALIVE_INTERVAL_MS
}

@(private = "file")
keepalive_note :: proc(svc: ^Service, owner: domain.User_ID, now: i64) {
	sync.mutex_lock(&svc.keepalive_mu)
	defer sync.mutex_unlock(&svc.keepalive_mu)
	heap := runtime.heap_allocator()
	if svc.keepalive_at == nil do svc.keepalive_at = make(map[string]i64, 8, heap)
	if _, found := svc.keepalive_at[string(owner)]; found {
		svc.keepalive_at[string(owner)] = now
		return
	}
	svc.keepalive_at[strings.clone(string(owner), heap)] = now
}

// keepalive_forget_others drops owners no longer starting or connected, so a bridge
// that comes back gets its first read at once and the map stays bounded.
@(private = "file")
keepalive_forget_others :: proc(svc: ^Service, rows: []domain.Remote_Bridge) {
	sync.mutex_lock(&svc.keepalive_mu)
	defer sync.mutex_unlock(&svc.keepalive_mu)
	if svc.keepalive_at == nil do return
	gone := make([dynamic]string, 0, 4, context.temp_allocator)
	outer: for k in svc.keepalive_at {
		for r in rows do if string(r.owner_user_id) == k do continue outer
		append(&gone, k)
	}
	for k in gone {
		delete_key(&svc.keepalive_at, k)
		delete(k, runtime.heap_allocator())
	}
}

// keepalive_state_destroy frees the keepalive state (tests; production keeps it).
keepalive_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.keepalive_mu)
	defer sync.mutex_unlock(&svc.keepalive_mu)
	for k in svc.keepalive_at do delete(k, runtime.heap_allocator())
	delete(svc.keepalive_at)
	svc.keepalive_at = nil
}
