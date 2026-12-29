package dbtelemetry

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// DB telemetry mode and tm are process-wide; tests that switch them hold this.
@(private)
telemetry_test_mu: sync.Mutex

@(private = "file")
Holder_Run :: struct {
	mu:      ^sync.Mutex,
	lock:    Lock,
	scope:   Scope,
	note:    bool, // name the site with lock_site_note (unit-of-work style)
	hold:    time.Duration,
	held:    bool, // set once the lock is held (atomic)
	site:    i32,  // the line the holder's site names
}

@(private = "file")
holder_run :: proc(data: rawptr) {
	r := (^Holder_Run)(data)
	scope_begin(r.scope)
	defer scope_end()
	tok: Lock_Token
	if r.note {
		loc := #location()
		lock_site_note(loc)
		r.site = loc.line
		tok = timed_lock(r.mu, r.lock) // a wrapper site; the note wins
		lock_site_clear()
	} else {
		loc := #location()
		r.site = loc.line
		tok = timed_lock(r.mu, r.lock, loc)
	}
	sync.atomic_store(&r.held, true)
	time.sleep(r.hold)
	timed_unlock(r.mu, r.lock, tok)
}

// Starts a holder thread and returns once it holds the lock.
@(private = "file")
holder_start :: proc(r: ^Holder_Run) -> ^thread.Thread {
	th := thread.create_and_start_with_data(r, holder_run)
	for !sync.atomic_load(&r.held) do time.sleep(time.Millisecond)
	return th
}

// N2: a request that waits for an app lock names who held it (lock, holder scope,
// holder file:line, how long), in fixed words only.
@(test)
test_nmu_n2_app_lock_wait_names_the_holder :: proc(t: ^testing.T) {
	sync.lock(&telemetry_test_mu)
	defer sync.unlock(&telemetry_test_mu)
	old_mode := mode()
	defer set_mode(old_mode)
	set_mode(.Basic)

	mu, other: sync.Mutex
	r := Holder_Run{mu = &mu, lock = .Vault, scope = .Timer, hold = 80 * time.Millisecond}
	th := holder_start(&r)
	// Another mutex with the same label never reports this holder.
	testing.expect(t, !holder_get(.Vault, &other).known, "same label, other mutex")
	testing.expect(t, holder_get(.Vault, &mu).known)

	scope_begin(.Http)
	tok := timed_lock(&mu, .Vault)
	timed_unlock(&mu, .Vault, tok)
	totals, ok := scope_end()
	thread.join(th); thread.destroy(th)
	testing.expect(t, ok)
	w := totals.holder_wait
	testing.expect_value(t, w.lock, Lock.Vault)
	testing.expect_value(t, w.contended, 1)
	testing.expect(t, w.holder.known)
	testing.expect_value(t, w.holder.scope, Scope.Timer)
	testing.expect_value(t, w.holder.line, r.site)
	testing.expectf(t, w.wait_ns >= 20 * 1_000_000 && w.held_ns >= w.wait_ns, "wait %d held %d", w.wait_ns, w.held_ns)
	testing.expect(t, !holder_get(.Vault, &mu).known, "released: record cleared")

	b := strings.builder_make(context.temp_allocator)
	format_holder_wait(&b, w)
	line := strings.to_string(b)
	testing.expectf(t, strings.has_prefix(line, " lock_holder=vault/timer/lock_holder_test.odin:") && strings.contains(line, "/held_ns=") && strings.contains(line, "/wait_ns=") && strings.has_suffix(line, " lock_contended=1"), "line: %q", line)
	testing.expectf(t, !strings.contains(line, "/Users/") && !strings.contains(line, "/home/") && !strings.contains(line, "src/"), "basename only: %q", line)

	// The unit-of-work style: the noted caller site wins over the wrapper's.
	gate: sync.Mutex
	u := Holder_Run{mu = &gate, lock = .Uow_Tx, scope = .Merge, note = true, hold = 40 * time.Millisecond}
	th = holder_start(&u)
	scope_begin(.Ws)
	tok = timed_lock(&gate, .Uow_Tx)
	timed_unlock(&gate, .Uow_Tx, tok)
	totals, ok = scope_end()
	thread.join(th); thread.destroy(th)
	testing.expect_value(t, totals.holder_wait.holder.scope, Scope.Merge)
	testing.expect_value(t, totals.holder_wait.holder.line, u.site)

	// Uncontended: no field. Below 1 ms: no field. No record: unknown.
	scope_begin(.Http)
	tok = timed_lock(&mu, .Vault)
	timed_unlock(&mu, .Vault, tok)
	totals, ok = scope_end()
	testing.expect_value(t, totals.holder_wait.contended, 0)
	b = strings.builder_make(context.temp_allocator)
	format_holder_wait(&b, totals.holder_wait)
	format_holder_wait(&b, Holder_Wait{lock = .Vault, wait_ns = HOLDER_REPORT_MIN_NS - 1, contended = 1})
	testing.expect_value(t, strings.to_string(b), "")
	format_holder_wait(&b, Holder_Wait{lock = .Uow_Tx, wait_ns = 2_000_000, contended = 3})
	testing.expect_value(t, strings.to_string(b), " lock_holder=uow_tx/unknown/held_ns=0/wait_ns=2000000 lock_contended=3")
}
