package dbtelemetry

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"

// App-lock holder attribution (N2). app_lock_wait_ns says a request or pass waited
// for an application lock, not who held it. With telemetry on, every app lock keeps
// a record of its current holder: the holder thread's scope and the file:line that
// took the lock (for the unit-of-work gate, the unit_of_work_begin caller or the
// repository method). A thread that finds the lock held copies that record, and the
// slowest such wait in its scope is written on its db_slow_request / db_slow_scope
// line as
//
//   lock_holder=<lock>/<scope>/<file>:<line>/held_ns=<n>/wait_ns=<n> lock_contended=<n>
//
// held_ns is how long that holder had held the lock when this thread got it (other
// queued holders in between are included); wait_ns is this thread's wait. Only
// fixed words: lock and scope enums, a source file basename and line (compile-time
// strings), and numbers. Never SQL, ids or request data. Written only when the
// slowest wait is at least HOLDER_REPORT_MIN_NS, so ordinary lines are unchanged.

HOLDER_REPORT_MIN_NS :: 1_000_000 // 1 ms, the "waited" line of LOCK_WAIT_BUCKETS

Lock_Holder :: struct {
	mu:          rawptr, // the mutex this record describes (identity only)
	scope:       Scope,
	file:        string, // static source path (basename taken when formatted)
	line:        i32,
	acquired_ns: i64,
	known:       bool,
}

// The slowest contended app-lock wait of the thread's open scope.
Holder_Wait :: struct {
	lock:      Lock,
	holder:    Lock_Holder,
	held_ns:   i64,
	wait_ns:   i64,
	contended: int, // contended app-lock acquisitions in the scope
}

@(private)
holder_mu: [Lock]sync.Mutex
@(private)
holders: [Lock]Lock_Holder

// The site the next app-lock acquisition on this thread is attributed to, set by a
// caller that knows better than the wrapper that takes the lock (unit of work,
// repository scope). Cleared by the acquisition that uses it.
@(thread_local, private)
tl_site: runtime.Source_Code_Location
@(thread_local, private)
tl_site_set: bool

// lock_site_note names the caller site for the next app-lock acquisition on this
// thread. Pair with lock_site_clear when the acquisition may not happen.
lock_site_note :: #force_inline proc "contextless" (loc: runtime.Source_Code_Location) {
	if !enabled() do return
	tl_site, tl_site_set = loc, true
}

lock_site_clear :: #force_inline proc "contextless" () {
	tl_site_set = false
}

// One record per lock label, tagged with the mutex it describes: a few labels
// cover more than one mutex (billing read/write), and a record is only reported to
// a waiter of the same mutex, so a wrong holder is never named (at worst unknown).

// holder_set records this thread as the holder of mu (label l), just acquired.
@(private)
holder_set :: proc "contextless" (l: Lock, mu: rawptr, loc: runtime.Source_Code_Location, acquired_ns: i64) {
	if !is_app_lock(l) do return
	site := loc
	if tl_site_set {site = tl_site; tl_site_set = false}
	scope := tl.scope if tl.scope_depth > 0 else Scope.Other
	sync.mutex_lock(&holder_mu[l])
	holders[l] = Lock_Holder{mu = mu, scope = scope, file = site.file_path, line = site.line, acquired_ns = acquired_ns, known = true}
	sync.mutex_unlock(&holder_mu[l])
}

// holder_clear runs while the holder still holds mu, just before it releases it.
@(private)
holder_clear :: proc "contextless" (l: Lock, mu: rawptr) {
	if !is_app_lock(l) do return
	sync.mutex_lock(&holder_mu[l])
	if holders[l].mu == mu do holders[l] = {}
	sync.mutex_unlock(&holder_mu[l])
}

// holder_get copies mu's current holder (known=false when none is recorded).
@(private)
holder_get :: proc "contextless" (l: Lock, mu: rawptr) -> Lock_Holder {
	if !is_app_lock(l) do return {}
	sync.mutex_lock(&holder_mu[l])
	h := holders[l]
	sync.mutex_unlock(&holder_mu[l])
	if h.mu != mu do return {}
	return h
}

// holder_note_wait keeps the slowest contended wait of the thread's open scope.
// holder is the record copied when the wait began; acquired_ns is when this thread
// got the lock.
@(private)
holder_note_wait :: proc "contextless" (l: Lock, holder: Lock_Holder, wait_ns, acquired_ns: i64) {
	if !is_app_lock(l) || tl.scope_depth == 0 do return
	w := &tl.holder_wait
	w.contended += 1
	if wait_ns <= w.wait_ns do return
	held: i64 = 0
	if holder.known && acquired_ns > holder.acquired_ns do held = acquired_ns - holder.acquired_ns
	w.lock, w.holder, w.held_ns, w.wait_ns = l, holder, held, wait_ns
}

// format_holder_wait appends the lock_holder field when the scope's slowest app-lock
// wait reached HOLDER_REPORT_MIN_NS (nothing otherwise).
format_holder_wait :: proc(b: ^strings.Builder, w: Holder_Wait) {
	if w.wait_ns < HOLDER_REPORT_MIN_NS do return
	if !w.holder.known {
		fmt.sbprintf(b, " lock_holder=%s/unknown/held_ns=0/wait_ns=%d lock_contended=%d", LOCK_LABELS[w.lock], w.wait_ns, w.contended)
		return
	}
	file := w.holder.file
	if slash := strings.last_index_any(file, "/\\"); slash >= 0 do file = file[slash + 1:]
	if file == "" do file = "unknown"
	fmt.sbprintf(b, " lock_holder=%s/%s/%s:%d/held_ns=%d/wait_ns=%d lock_contended=%d", LOCK_LABELS[w.lock], SCOPE_LABELS[w.holder.scope], file, w.holder.line, w.held_ns, w.wait_ns, w.contended)
}
