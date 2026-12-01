package delivery

// DIAGNOSTIC ONLY (branch diag/revoke-hang, iss_18ed0850271b8344). Never merge.
// Each delivery thread publishes what it holds or waits on in one atomic word, so
// the revoke that is stuck in disable_forwarder can print the state of the others
// without taking any lock they use.

import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"

// WAIT_* / HOLD_* refer to conn_lock. FREE: running, conn_lock not held.
Diag_Op :: enum u8 {
	NONE,
	FREE,
	EXITED,
	PARKED, // worker: untimed sema wait
	PARKED_TIMED, // worker: timed sema wait
	LIVE_CHECK, // worker: registry lookup before conn_lock
	ROWS, // reader: bridge_rows unit of work before conn_lock
	BACKOFF, // supervisor: reconnect delay
	EXPIRE, // supervisor: expire_due
	WAIT_SH,
	WAIT_EX,
	// supervisor, shared
	HOLD_SH_QUEUE, // s.mutex
	HOLD_SH_DELETE, // queued consumer_delete
	HOLD_SH_FETCH,
	HOLD_SH_BATCH_DESTROY,
	HOLD_SH_DRAIN,
	HOLD_SH_DRAIN_STREAM_GET,
	HOLD_SH_DRAIN_UOW,
	HOLD_SH_DRAIN_STREAM_DELETE,
	HOLD_SH_DRAIN_ACK,
	// supervisor, exclusive
	HOLD_EX_DELETE_PULL_DESTROY,
	HOLD_EX_DELETE_CONSUMER,
	HOLD_EX_DISCONNECT_PULL,
	HOLD_EX_DISCONNECT_LONG_PULL,
	HOLD_EX_DISCONNECT_CONN,
	HOLD_EX_CONNECT,
	HOLD_EX_CONNECT_STREAM,
	HOLD_EX_CONNECT_CONSUMER,
	HOLD_EX_CONNECT_BIND,
	// worker, shared
	HOLD_SH_ENTER,
	HOLD_SH_UOW,
	HOLD_SH_ANSWERS,
	HOLD_SH_CONSUMER_ADD,
	HOLD_SH_BIND,
	HOLD_SH_NEXT,
	HOLD_SH_GATE,
	HOLD_SH_GATE_SEND,
	HOLD_SH_PULL_DESTROY,
	// retire_idle_pull, exclusive
	HOLD_EX_RETIRE,
	HOLD_EX_RETIRE_DESTROY,
	HOLD_EX_RETIRE_FLUSH,
}

// op (8 bits) | cycle (24 bits) | since, ms, wrapping (32 bits).
Diag_Crumb :: struct {
	word: u64,
}

diag_now_ms :: proc() -> u32 {
	return u32(u64(time.tick_now()._nsec / 1_000_000))
}

// One writer per crumb. The reader crumb can have two if two sockets of one bridge
// disconnect at once; the newer write wins.
diag_set :: proc(c: ^Diag_Crumb, op: Diag_Op, next_cycle := false) {
	cycle := (sync.atomic_load(&c.word) >> 32) & 0xff_ffff
	if next_cycle do cycle = (cycle + 1) & 0xff_ffff
	sync.atomic_store(&c.word, u64(op) << 56 | cycle << 32 | u64(diag_now_ms()))
}

Diag_View :: struct {
	op:    Diag_Op,
	cycle: u32,
	for_ms: u32,
}

diag_read :: proc(c: ^Diag_Crumb) -> (v: Diag_View) {
	word := sync.atomic_load(&c.word)
	v.op = Diag_Op(u8(word >> 56))
	v.cycle = u32(word >> 32) & 0xff_ffff
	if v.op != .NONE do v.for_ms = diag_now_ms() - u32(word)
	return
}

diag_elapsed_ms :: proc(start: time.Tick) -> i64 {
	return i64(time.tick_since(start) / time.Millisecond)
}

// No bridge id: these lines become public annotations.
diag_sample :: proc(f: ^Forwarder, event: string, at_s, elapsed_ms: i64) {
	s := f.service
	sup, wrk, rdr := diag_read(&s.diag_supervisor), diag_read(&f.diag_worker), diag_read(&f.diag_reader)
	fmt.eprintfln(
		"delivery-diag %s at=%ds ms=%d reconnect=%d sup=%v c=%d for=%dms | wrk=%v c=%d for=%dms | rdr=%v c=%d for=%dms",
		event, at_s, elapsed_ms, sync.atomic_load(&s.reconnect),
		sup.op, sup.cycle, sup.for_ms,
		wrk.op, wrk.cycle, wrk.for_ms,
		rdr.op, rdr.cycle, rdr.for_ms,
	)
}

DIAG_SAMPLES_S :: [5]i64{2, 10, 30, 60, 120}

// Replaces the bare thread.join: it still waits without a limit, but prints the
// other threads' state while it does. The caller holds f.lifecycle, as before.
diag_join_worker :: proc(f: ^Forwarder) {
	start := time.tick_now()
	diag_sample(f, "join-begin", 0, 0)
	samples := DIAG_SAMPLES_S
	pause: sync.Sema
	next := 0
	for !thread.is_done(f.worker) {
		_ = sync.sema_wait_with_timeout(&pause, 100 * time.Millisecond) // never posted
		elapsed := diag_elapsed_ms(start)
		if next < len(samples) && elapsed >= samples[next] * 1000 {
			diag_sample(f, "join-wait", samples[next], elapsed)
			next += 1
		}
	}
	done := diag_elapsed_ms(start)
	thread.join(f.worker)
	fmt.eprintfln("delivery-diag join-end ms=%d polled=%d", diag_elapsed_ms(start), done)
}
