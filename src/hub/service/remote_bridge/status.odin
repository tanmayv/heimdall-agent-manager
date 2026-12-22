// Worker status reads (shared rules docs/plans/cloud-shared-rules.md §4, built in C3.2).
// read_status is the ONLY caller of worker_status. Every purpose shares one per-owner
// limit: at most 1 read per STATUS_READ_MIN_GAP_MS and STATUS_READS_PER_MINUTE per
// rolling minute. A read over the limit is not made: the caller gets rate_limited and
// uses its last answer (the report path refuses). A read that was made counts whether
// or not the Worker answered.
package remote_bridge

import "base:runtime"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"

STATUS_READ_MIN_GAP_MS :: 10_000
STATUS_READS_PER_MINUTE :: 6
STATUS_READ_WINDOW_MS :: 60_000

// Status_Purpose names why the status is read (logs only; the limit is shared).
Status_Purpose :: enum u8 {
	Report,  // C3.2: a report named a start_id the record does not hold
	Monitor, // C5.2: keepalive, state_lost, runs the hub did not start
}

// read_status reads the owner's Worker status once, unless the owner's limit is spent.
// ok: the Worker answered with the documented schema (strings are temp-allocated).
// rate_limited: no read was made.
read_status :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, purpose: Status_Purpose) -> (status: Worker_Status, ok: bool, rate_limited: bool) {
	if worker == nil || !worker.enabled do return {}, false, false
	if !status_read_admit(svc, owner) do return {}, false, true
	st, res := worker_status(worker, string(owner))
	return st, res.err == .None, false
}

// status_read_admit records a read for owner when the limit allows one.
@(private = "file")
status_read_admit :: proc(svc: ^Service, owner: domain.User_ID) -> bool {
	now, ok := platform.rfc3339_to_unix_ms(platform.clock_now(svc.clock))
	if !ok do return false // no clock, no reads: fail closed
	sync.mutex_lock(&svc.status_mu)
	defer sync.mutex_unlock(&svc.status_mu)
	heap := runtime.heap_allocator()
	if svc.status_reads == nil do svc.status_reads = make(map[string][dynamic]i64, 8, heap)
	reads, found := &svc.status_reads[string(owner)]
	if !found {
		svc.status_reads[strings.clone(string(owner), heap)] = make([dynamic]i64, 0, STATUS_READS_PER_MINUTE, heap)
		reads = &svc.status_reads[string(owner)]
	}
	keep := 0
	for at in reads^ do if now - at < STATUS_READ_WINDOW_MS {reads^[keep] = at; keep += 1}
	resize(reads, keep)
	if len(reads^) >= STATUS_READS_PER_MINUTE do return false
	if len(reads^) > 0 && now - reads^[len(reads^) - 1] < STATUS_READ_MIN_GAP_MS do return false
	append(reads, now)
	return true
}

// status_state_destroy frees the rate state (tests; production keeps it for life).
status_state_destroy :: proc(svc: ^Service) {
	sync.mutex_lock(&svc.status_mu)
	defer sync.mutex_unlock(&svc.status_mu)
	for k, v in svc.status_reads {delete(k, runtime.heap_allocator()); delete(v)}
	delete(svc.status_reads)
	svc.status_reads = nil
}
