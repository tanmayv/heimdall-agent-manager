package main

// The bridge-local waiter registry behind a FOREGROUND `ham-ctl shell run`
// (agent.run.wait in agent_run.odin, and the cross-bridge wait in
// agent_run_remote.odin).
//
// WHY THIS IS BRIDGE-LOCAL AND NOT A LONG HUB REQUEST. ham-ctl -> bridge local
// endpoint -> hub all use httpc.DEFAULT_TIMEOUT_MS = 20_000
// (src/lib/httpc/httpc.odin), so a 30-minute blocking call cannot ride a shared
// HTTP hop, and holding it hub-side would pin a hub request thread for the
// length of the run. The bridge that owns the process already receives the exit
// event, so the wait is a condvar signalled by that event with no hub round trip
// and no poller anywhere.
//
// It used to live in shell_run_wait.odin next to the retired agent.shell.wait
// RPC (Hub kind=run sessions); only the registry survived that path's removal.
//
//   W1  The long timeout is on THAT ONE CALL. Nothing here changes
//       DEFAULT_TIMEOUT_MS or any shared client path — a wait is bounded by the
//       timeout_ms the caller passes, capped at BRIDGE_SHELL_WAIT_MAX_MS.
//
//   W2  THE WAIT IS A CONVENIENCE, NEVER THE SOURCE OF TRUTH. A waiter owns
//       nothing: if ham-ctl dies, is Ctrl-C'd, or the local call times out, the
//       run keeps running and stays killable by id. This is why the registry
//       below is keyed by run id and holds no process handle.
//
//   W3  ONE EXIT EVENT, TWO CONSUMERS. bridge_shell_wait_signal_exit is purely
//       ADDITIVE at every call site and returns nothing the caller branches on.
//
//   W4  The 30-minute hard cap is enforced on the PROCESS, not here. A waiter
//       timing out does not kill anything.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"

// Ceiling on a single wait call. Slightly above the 30-minute agent_run cap so a
// foreground caller that asks for "as long as it takes" outlives the process cap
// and always gets a real terminal answer rather than a wait timeout — the cap
// kills the process, the exit signal wakes the waiter, and the caller learns it
// was killed. It is a ceiling on the CALL only (W1/W4); it bounds nothing about
// the process.
BRIDGE_SHELL_WAIT_MAX_MS :: 31 * 60 * 1000
BRIDGE_SHELL_WAIT_DEFAULT_MS :: BRIDGE_SHELL_WAIT_MAX_MS

// How a wait ended. The caller renders these; nothing in the lifecycle branches
// on them.
Bridge_Shell_Wait_Outcome :: enum {
	Exited,       // the run reached a terminal status
	Timed_Out,    // the wait call's own ceiling elapsed. The run is UNAFFECTED (W2/W4).
	Unknown,      // no such live session to wait on
}

// Bridge_Shell_Waiter is one blocked caller. Heap-allocated so the waiting thread
// keeps a valid pointer after the registry lock is released, and freed by that
// same waiting thread on its way out — the signaller never frees a waiter, so a
// signal racing a caller that has already walked away cannot free under it.
Bridge_Shell_Waiter :: struct {
	mu:           sync.Mutex,
	cond:         sync.Cond,
	done:         bool,
	outcome:      Bridge_Shell_Wait_Outcome,
	status:       Bridge_Shell_Session_Status,
	exit_code:    int,
	exit_code_set: bool,
}

@(private = "file")
_bridge_shell_waiters: map[string][dynamic]^Bridge_Shell_Waiter
@(private = "file")
_bridge_shell_waiters_mu: sync.Mutex

// bridge_shell_wait_register adds a waiter for session_id and returns it. A
// session may have several waiters (nothing forbids two callers waiting on the
// same id), so the registry holds a LIST per id and a signal wakes all of them —
// waking only the first would leave the others blocked until their own ceiling
// with no way to learn the run had finished.
// EVERY allocation the registry owns uses runtime.default_allocator(), never
// context.allocator, and this is load-bearing rather than stylistic.
//
// A waiter is registered on the thread serving the local RPC and can be freed on
// a different one; the registry itself is a package global outliving both. Under
// context.allocator the map, its keys and the waiter structs would be allocated
// from whichever thread happened to touch them first and freed against whichever
// allocator the freeing thread carries — which in the test runner is a per-thread
// tracking allocator, i.e. a genuine invalid free rather than a theoretical one.
// The session map states the same rule as a type: Bridge_Shell_Session_Map carries
// the allocator every entry is cloned from and freed through (REQ-SHELL-11), for
// exactly this reason. The waiter registry pins the heap directly instead, because
// it is a package global with no handle for a caller to pass.
bridge_shell_wait_register :: proc(session_id: string) -> ^Bridge_Shell_Waiter {
	if session_id == "" do return nil
	heap := runtime.default_allocator()
	w := new(Bridge_Shell_Waiter, heap)
	sync.mutex_lock(&_bridge_shell_waiters_mu)
	defer sync.mutex_unlock(&_bridge_shell_waiters_mu)
	if _bridge_shell_waiters == nil do _bridge_shell_waiters = make(map[string][dynamic]^Bridge_Shell_Waiter, allocator = heap)
	if _, ok := _bridge_shell_waiters[session_id]; !ok {
		_bridge_shell_waiters[strings.clone(session_id, heap)] = make([dynamic]^Bridge_Shell_Waiter, heap)
	}
	list := &_bridge_shell_waiters[session_id]
	append(list, w)
	return w
}

// bridge_shell_wait_unregister removes one waiter and frees it. Called by the
// waiting thread itself, always, on every exit path — including the timeout path,
// which is how a Ctrl-C'd or timed-out caller leaves nothing behind (W2).
bridge_shell_wait_unregister :: proc(session_id: string, w: ^Bridge_Shell_Waiter) {
	if session_id == "" || w == nil do return
	sync.mutex_lock(&_bridge_shell_waiters_mu)

	// Resolve the STORED key first, read-only. The map owns a clone of the id (see
	// register), and delete_key does not free it — so the clone has to be freed
	// here or a long-lived bridge accumulates one key per run it ever waited on.
	// Finding it before any mutation matters: looking it up by iterating AFTER a
	// delete_key would be iterating a map that is being modified, and the `list`
	// pointer below points into the map's own storage, so it is only valid until
	// the map is touched.
	stored_key := ""
	have_key := false
	for k in _bridge_shell_waiters {
		if k == session_id {
			stored_key = k
			have_key = true
			break
		}
	}

	now_empty := false
	if list, ok := &_bridge_shell_waiters[session_id]; ok {
		for entry, i in list {
			if entry == w {
				ordered_remove(list, i)
				break
			}
		}
		now_empty = len(list) == 0
		// Free the backing array while the pointer is still valid, before the map is
		// mutated below.
		if now_empty do delete(list^)
	}
	if now_empty && have_key {
		delete_key(&_bridge_shell_waiters, stored_key)
		delete(stored_key, runtime.default_allocator())
	}
	sync.mutex_unlock(&_bridge_shell_waiters_mu)
	free(w, runtime.default_allocator())
}

// bridge_shell_wait_block parks until the waiter is signalled or timeout_ms
// elapses.
//
// sync.cond_wait_with_timeout can wake spuriously, so the `done` flag — not the
// return of the wait — is what decides the outcome: we loop until done is set or
// the deadline has genuinely passed. Without that, a spurious wake would return
// Timed_Out on a run that was still going perfectly well, and the caller would be
// told its foreground run timed out seconds after starting it.
bridge_shell_wait_block :: proc(w: ^Bridge_Shell_Waiter, timeout_ms: int) -> (Bridge_Shell_Wait_Outcome, Bridge_Shell_Session_Status, int, bool) {
	if w == nil do return .Unknown, .Failed, 0, false
	ms := timeout_ms
	if ms <= 0 do ms = BRIDGE_SHELL_WAIT_DEFAULT_MS
	if ms > BRIDGE_SHELL_WAIT_MAX_MS do ms = BRIDGE_SHELL_WAIT_MAX_MS
	deadline := time.time_add(time.now(), time.Duration(ms) * time.Millisecond)

	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	for !w.done {
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do break
		_ = sync.cond_wait_with_timeout(&w.cond, &w.mu, remaining)
	}
	if !w.done do return .Timed_Out, .Running, 0, false
	return w.outcome, w.status, w.exit_code, w.exit_code_set
}

// bridge_shell_wait_signal is the one place a waiter is woken. Wakes EVERY waiter
// on the session and leaves the registry untouched — each waiting thread removes
// its own entry (see bridge_shell_wait_unregister), so a signal never frees a
// struct another thread is still parked on.
//
// Idempotent per waiter: `done` is set once and a second signal for the same
// session is a no-op for a waiter already marked done. That matters because a run
// killed by the hard cap is both killed and exited, and both paths signal.
@(private = "file")
bridge_shell_wait_signal :: proc(session_id: string, outcome: Bridge_Shell_Wait_Outcome, status: Bridge_Shell_Session_Status, exit_code: int, exit_code_set: bool) {
	if session_id == "" do return
	sync.mutex_lock(&_bridge_shell_waiters_mu)
	list, ok := _bridge_shell_waiters[session_id]
	// Snapshot the pointers under the registry lock: taking each waiter's own lock
	// while holding the registry lock would invert the order a waiter itself takes
	// them in and deadlock. The pointers stay valid because only the waiting thread
	// frees a waiter, and it does so after removing itself from this list.
	snapshot: [dynamic]^Bridge_Shell_Waiter
	if ok {
		snapshot = make([dynamic]^Bridge_Shell_Waiter, context.temp_allocator)
		for w in list do append(&snapshot, w)
	}
	sync.mutex_unlock(&_bridge_shell_waiters_mu)
	if !ok do return

	for w in snapshot {
		sync.mutex_lock(&w.mu)
		if !w.done {
			w.done          = true
			w.outcome       = outcome
			w.status        = status
			w.exit_code     = exit_code
			w.exit_code_set = exit_code_set
		}
		sync.cond_broadcast(&w.cond)
		sync.mutex_unlock(&w.mu)
	}
}

// bridge_shell_wait_signal_exit releases foreground callers because the run is
// over.
//
// ADDITIVE AT EVERY CALL SITE (W3). Call it ALONGSIDE the existing exit reporting
// (the agent_run notice, or bridge_shell_exited_enqueue for a session), never
// instead of it: the two are independent consumers of one exit, and a run with no
// waiter must behave exactly as it did before waiters existed. It returns nothing
// precisely so no caller can start branching on whether somebody was waiting.
bridge_shell_wait_signal_exit :: proc(session_id: string, status: Bridge_Shell_Session_Status, exit_code: int, exit_code_set: bool) {
	bridge_shell_wait_signal(session_id, .Exited, status, exit_code, exit_code_set)
}

// bridge_shell_wait_count is a test seam: how many waiters are parked on a
// session. Used to assert that a dropped waiter actually leaves nothing behind
// (W2) rather than trusting that it does.
bridge_shell_wait_count :: proc(session_id: string) -> int {
	sync.mutex_lock(&_bridge_shell_waiters_mu)
	defer sync.mutex_unlock(&_bridge_shell_waiters_mu)
	if list, ok := _bridge_shell_waiters[session_id]; ok do return len(list)
	return 0
}
