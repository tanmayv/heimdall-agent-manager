package budget

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import metrics "odin_test:lib/metrics"

// Per test thread: the runner runs tests in parallel. Worker threads spawned by
// a test see 0, which only affects last-used stamps.
@(private = "file", thread_local)
fake_now: i64

@(private = "file")
fake_clock :: proc() -> i64 { return fake_now }

@(private = "file")
advance :: proc(d: time.Duration) { fake_now += i64(d) }

@(private = "file")
test_registry :: proc(reg: ^Registry) {
	registry_init(reg)
	fake_now = 1_000 * i64(time.Second)
	reg.now_ns = fake_clock
}

@(test)
test_bucket_refill_and_debt :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.rate", kind = .Rate, unit = "request", scope = .Owner, rate = 2, burst = 4, mode = .Enforce})
	p := owner("usr_a")
	for _ in 0 ..< 4 do testing.expect(t, take(r, p).ok)
	d := take(r, p)
	testing.expect(t, !d.ok, "fifth take must be refused")
	testing.expect_value(t, d.retry_after_ms, 500) // 1 token at 2/s
	testing.expect_value(t, d.allowed, 2)
	advance(500 * time.Millisecond)
	testing.expect(t, take(r, p).ok, "one token refilled after 500 ms")
	testing.expect(t, !take(r, p).ok)
	// Refill never exceeds the burst.
	advance(time.Hour)
	for _ in 0 ..< 4 do testing.expect(t, take(r, p).ok)
	testing.expect(t, !take(r, p).ok)
	testing.expect(t, sync.atomic_load(&reg.frozen), "the first account freezes the declarations")
}

@(test)
test_charge_debt_and_peek :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.ip", kind = .Rate, unit = "request", scope = .IP, rate = 10, burst = 20, mode = .Enforce})
	p := ip("10.0.0.1")
	testing.expect(t, peek(r, p).ok)
	charge(r, p, 100) // capped at minus one burst
	d := peek(r, p)
	testing.expect(t, !d.ok, "an IP in debt is refused")
	testing.expect_value(t, d.retry_after_ms, 2100) // from -20 to 1 at 10/s
	advance(2 * time.Second)
	testing.expect(t, !peek(r, p).ok, "still in debt after 2 s")
	advance(200 * time.Millisecond)
	testing.expect(t, peek(r, p).ok, "repaid")
	// Another IP is unaffected.
	testing.expect(t, peek(r, ip("10.0.0.2")).ok)
}

@(test)
test_observe_counts_but_never_refuses :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	mreg: metrics.Registry
	metrics.registry_init(&mreg, context.allocator)
	defer metrics.registry_destroy(&mreg)
	r := declare(&reg, {name = "t.obs", kind = .Rate, unit = "request", scope = .Owner, rate = 1, burst = 1, mode = .Observe})
	metrics_init(&reg, &mreg)
	p := owner("usr_a")
	testing.expect(t, take(r, p).ok)
	d := take(r, p)
	testing.expect(t, d.ok, "observe never refuses")
	testing.expect(t, d.observed_only, "but reports what enforce would do")
	testing.expect_value(t, metrics.counter_value(metrics.with(reg.metrics.decisions, "t.obs", "none", "would_refuse")), 1)
	testing.expect_value(t, metrics.counter_value(metrics.with(reg.metrics.decisions, "t.obs", "none", "ok")), 1)
}

@(test)
test_mode_off_admits_everything :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.off", kind = .Rate, rate = 0, burst = 0, scope = .Owner, mode = .Off})
	g := declare(&reg, {name = "t.gauge_off", kind = .Concurrency, max = 0, scope = .Owner, mode = .Off})
	p := owner("usr_a")
	for _ in 0 ..< 10 do testing.expect(t, take(r, p).ok)
	lease, d := acquire(g, p)
	testing.expect(t, d.ok)
	testing.expect(t, !lease.held, "off mode holds nothing")
}

@(test)
test_gauge_under_concurrent_threads :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.gauge", kind = .Concurrency, unit = "request", scope = .Owner, max = 4, global = 6, mode = .Enforce})
	Shared :: struct {
		r:        ^Resource,
		inside:   int,
		peak:     int,
		admitted: int,
		refused:  int,
		mutex:    sync.Mutex,
	}
	shared := Shared{r = r}
	worker :: proc(s: ^Shared, owner_key: string) {
		for _ in 0 ..< 2000 {
			lease, d := acquire(s.r, owner(owner_key))
			if !d.ok {
				sync.atomic_add(&s.refused, 1)
				continue
			}
			n := sync.atomic_add(&s.inside, 1) + 1
			sync.mutex_lock(&s.mutex)
			if n > s.peak do s.peak = n
			sync.mutex_unlock(&s.mutex)
			sync.atomic_add(&s.admitted, 1)
			sync.atomic_sub(&s.inside, 1)
			release(&lease)
		}
	}
	threads: [16]^thread.Thread
	for i in 0 ..< len(threads) {
		key := "usr_a" if i % 2 == 0 else "usr_b"
		threads[i] = thread.create_and_start_with_poly_data2(&shared, key, worker)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect(t, shared.peak <= 6, "global ceiling holds")
	testing.expect_value(t, shared.admitted + shared.refused, 16 * 2000)
	testing.expect_value(t, sync.atomic_load(&r.global_used), 0)
	// Every lease was released: each owner can fill its cap again, and no more.
	leases: [4]Lease
	for i in 0 ..< 4 {
		d: Decision
		leases[i], d = acquire(r, owner("usr_a"))
		testing.expect(t, d.ok)
	}
	_, d5 := acquire(r, owner("usr_a"))
	testing.expect(t, !d5.ok, "owner cap is 4")
	testing.expect(t, !d5.global)
	_, db := acquire(r, owner("usr_b"))
	testing.expect(t, db.ok, "second owner within the global ceiling")
	_, db2 := acquire(r, owner("usr_b"))
	testing.expect(t, db2.ok)
	_, db3 := acquire(r, owner("usr_b"))
	testing.expect(t, !db3.ok && db3.global, "global ceiling of 6 refuses the 7th")
	for &l in leases do release(&l)
	release(&leases[0]) // idempotent
}

@(test)
test_partial_reserve :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 1000, burst = 4000, on_full = .Delay, mode = .Enforce})
	p := owner("usr_a")
	granted, wait := reserve(r, p, 3000)
	testing.expect_value(t, granted, 3000)
	testing.expect_value(t, wait, 0)
	granted, wait = reserve(r, p, 3000)
	testing.expect_value(t, granted, 1000)
	testing.expect_value(t, wait, 2000) // 2000 missing bytes at 1000/s
	granted, wait = reserve(r, p, 10)
	testing.expect_value(t, granted, 0)
	testing.expect_value(t, wait, 10)
	advance(time.Second)
	granted, wait = reserve(r, p, 10_000)
	testing.expect_value(t, granted, 1000)
	testing.expect_value(t, wait, 4000) // waits are capped at one burst
}

@(test)
test_reserve_observe_grants_everything :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.bytes_obs", kind = .Rate, unit = "byte", scope = .Owner, rate = 1000, burst = 1000, on_full = .Delay, mode = .Observe})
	granted, wait := reserve(r, owner("usr_a"), 5000)
	testing.expect_value(t, granted, 5000)
	testing.expect_value(t, wait, 0)
}

@(test)
test_idle_accounts_are_reaped :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.rate", kind = .Rate, scope = .Owner, rate = 1, burst = 10, mode = .Enforce})
	g := declare(&reg, {name = "t.gauge", kind = .Concurrency, scope = .Owner, max = 2, mode = .Enforce})
	_ = take(r, owner("usr_a"))
	lease, _ := acquire(g, owner("usr_b"))
	_ = take(r, owner("usr_c"))
	testing.expect_value(t, account_count(&reg), 3)
	advance(5 * time.Second)
	testing.expect_value(t, reap(&reg, now(&reg)), 0) // not idle long enough
	advance(DEFAULT_IDLE)
	// usr_a and usr_c are full and idle; usr_b still holds a lease.
	testing.expect_value(t, reap(&reg, now(&reg)), 2)
	testing.expect_value(t, account_count(&reg), 1)
	release(&lease)
	advance(DEFAULT_IDLE + time.Second)
	testing.expect_value(t, reap(&reg, now(&reg)), 1)
	testing.expect_value(t, account_count(&reg), 0)
	// A bucket that is not full is kept even when idle.
	for _ in 0 ..< 10 do _ = take(r, owner("usr_d"))
	reg.idle_ns = i64(time.Second)
	advance(2 * time.Second)
	testing.expect_value(t, reap(&reg, now(&reg)), 0)
}

@(test)
test_ip_accounts_are_capped :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	reg.ip_account_cap = 2
	r := declare(&reg, {name = "t.ip", kind = .Rate, scope = .IP, rate = 1, burst = 1, mode = .Enforce})
	testing.expect(t, take(r, ip("1.1.1.1")).ok)
	testing.expect(t, take(r, ip("1.1.1.2")).ok)
	testing.expect(t, take(r, ip("1.1.1.3")).ok, "first address above the cap uses the shared account")
	testing.expect(t, !take(r, ip("1.1.1.4")).ok, "and shares its bucket")
	testing.expect_value(t, account_count(&reg), 3)
}

// ---- quotas -------------------------------------------------------------------

Fake_Billing :: struct {
	rows:  []Quota_Row,
	label: string,
	ttl:   i64,
	fail:  bool,
	calls: int,
	// Runs inside the lookup, after the rows were read: a webhook racing a refresh.
	during: proc(f: ^Fake_Billing),
	reg:    ^Registry,
	next:   []Quota_Row,
}

@(private = "file")
fake_lookup :: proc(ctx: rawptr, owner: string) -> ([]Quota_Row, string, i64, bool) {
	f := (^Fake_Billing)(ctx)
	f.calls += 1
	if f.fail do return nil, "", 0, false
	rows := f.rows
	if f.during != nil {
		during := f.during
		f.during = nil
		during(f)
	}
	return rows, f.label, f.ttl, true
}

@(test)
test_quota_precedence :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	w := declare(&reg, {name = "http.user.write", kind = .Rate, scope = .Owner, rate = 20, burst = 60, mode = .Observe})
	s := declare(&reg, {name = "ws.user", kind = .Concurrency, scope = .Owner, max = 8, mode = .Enforce})
	f := declare(&reg, {name = "shell.enabled", kind = .Feature, scope = .Owner, enabled = true, mode = .Enforce})
	rows := []Quota_Row{
		{.Hub, "http.user.write", `{"rate": 5, "burst": 5, "mode": "enforce"}`},
		{.Override, "ws.user", `{"max": 1}`},
		{.Plan, "ws.user", `{"max": 4}`},
		{.Hub, "ws.user", `{"max": 6}`},
		{.Plan, "shell.enabled", `{"enabled": false}`},
	}
	limits, modes := resolve_rows(&reg, rows)
	defer delete(limits, reg.allocator)
	defer delete(modes, reg.allocator)
	testing.expect_value(t, limits[w.id].rate, 5)
	testing.expect_value(t, limits[w.id].burst, 5)
	testing.expect_value(t, modes[w.id], Mode.Enforce)
	testing.expect_value(t, limits[s.id].max, 1) // override > plan > '*'
	testing.expect_value(t, modes[s.id], Mode.Enforce)
	testing.expect_value(t, limits[f.id].enabled, false)

	plan_only, _ := resolve_rows(&reg, rows[2:])
	defer delete(plan_only, reg.allocator)
	testing.expect_value(t, plan_only[s.id].max, 4) // plan > '*'
	hub_only, hub_modes := resolve_rows(&reg, rows[3:4])
	defer delete(hub_only, reg.allocator)
	defer delete(hub_modes, reg.allocator)
	testing.expect_value(t, hub_only[s.id].max, 6) // '*' > default
	none, none_modes := resolve_rows(&reg, nil)
	defer delete(none, reg.allocator)
	defer delete(none_modes, reg.allocator)
	testing.expect_value(t, none[s.id].max, 8) // built-in default
	testing.expect_value(t, none_modes[w.id], Mode.Observe)
}

@(test)
test_unknown_and_invalid_rows_are_counted_and_ignored :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	mreg: metrics.Registry
	metrics.registry_init(&mreg, context.allocator)
	defer metrics.registry_destroy(&mreg)
	s := declare(&reg, {name = "ws.user", kind = .Concurrency, scope = .Owner, max = 8, mode = .Enforce})
	metrics_init(&reg, &mreg)
	rows := []Quota_Row{
		{.Plan, "ws.usr", `{"max": 1}`},            // typo
		{.Plan, "ws.user", `{"rate": 1}`},          // wrong kind
		{.Plan, "ws.user", `{"max": 1.5}`},         // not an integer
		{.Plan, "ws.user", `{"max": -2}`},          // out of range
		{.Plan, "ws.user", `{"max": 1, "x": 1}`},   // unknown key
		{.Plan, "ws.user", "{\"max\": 1\x00}"},     // raw NUL
		{.Override, "ws.user", `{"mode": "off"}`},  // mode outside a '*' row
	}
	limits, modes := resolve_rows(&reg, rows)
	defer delete(limits, reg.allocator)
	defer delete(modes, reg.allocator)
	testing.expect_value(t, limits[s.id].max, 8)
	testing.expect_value(t, modes[s.id], Mode.Enforce)
	testing.expect_value(t, metrics.counter_value(reg.metrics.unknown), 7)
}

@(test)
test_quota_ttl_invalidation_and_lookup_failure :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	fb := Fake_Billing{rows = []Quota_Row{{.Plan, "t.gauge", `{"max": 1}`}}, label = "Free"}
	reg.lookup = {ctx = &fb, lookup = fake_lookup}
	g := declare(&reg, {name = "t.gauge", kind = .Concurrency, scope = .Owner, max = 3, mode = .Enforce})
	p := owner("usr_a")
	l1, d1 := acquire(g, p)
	testing.expect(t, d1.ok)
	_, d2 := acquire(g, p)
	testing.expect(t, !d2.ok, "plan row caps at 1")
	testing.expect_value(t, d2.plan_label, "Free")
	testing.expect_value(t, d2.allowed, 1)
	testing.expect_value(t, fb.calls, 1)

	// An operator raises the cap; the account picks it up within the TTL.
	fb.rows = []Quota_Row{{.Override, "t.gauge", `{"max": 2}`}}
	advance(10 * time.Second)
	_, d3 := acquire(g, p)
	testing.expect(t, !d3.ok, "cached quota still applies inside the TTL")
	advance(DEFAULT_QUOTA_TTL - 10 * time.Second)
	l4, d4 := acquire(g, p)
	testing.expect(t, d4.ok, "the change applies once the TTL has passed (30 s)")

	// The lookup's own remaining TTL shortens the account's.
	fb.rows = []Quota_Row{{.Override, "t.gauge", `{"max": 3}`}}
	fb.ttl = i64(time.Second)
	invalidate(&reg, "usr_a") // a webhook: applies at once
	l5, d5 := acquire(g, p)
	testing.expect(t, d5.ok, "invalidate applies the new quota at once")
	release(&l5)
	fb.rows = []Quota_Row{{.Override, "t.gauge", `{"max": 2}`}}
	advance(2 * time.Second)
	_, d6 := acquire(g, p)
	testing.expect(t, !d6.ok, "short lookup TTL respected")

	// Billing fails: the last quota stays (2), it is neither lifted nor zeroed.
	fb.fail = true
	advance(time.Minute)
	_, d7 := acquire(g, p)
	testing.expect(t, !d7.ok)
	testing.expect_value(t, d7.allowed, 2)
	release(&l1)
	l8, d8 := acquire(g, p)
	testing.expect(t, d8.ok)

	// Invalidate everything.
	fb.fail = false
	fb.ttl = 0
	fb.rows = nil
	invalidate(&reg)
	l9, d9 := acquire(g, p)
	testing.expect(t, d9.ok, "back to the built-in 3")
	testing.expect_value(t, d9.allowed, 3)
	release(&l4); release(&l8); release(&l9)

	// A new account with a failing lookup uses the built-in default.
	fb.fail = true
	_, d10 := acquire(g, owner("usr_new"))
	testing.expect(t, d10.ok)
	testing.expect_value(t, d10.allowed, 3)
}

// A webhook that invalidates an owner while that owner's refresh is reading
// rows must not wait one TTL: the stale result is used for one call only.
@(test)
test_invalidate_during_refresh_applies_next_call :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	g := declare(&reg, {name = "t.gauge", kind = .Concurrency, scope = .Owner, max = 3, mode = .Enforce})
	fb := Fake_Billing{rows = []Quota_Row{{.Plan, "t.gauge", `{"max": 1}`}}, reg = &reg, next = []Quota_Row{{.Override, "t.gauge", `{"max": 2}`}}}
	fb.during = proc(f: ^Fake_Billing) {
		f.rows = f.next
		invalidate(f.reg, "usr_a")
	}
	reg.lookup = {ctx = &fb, lookup = fake_lookup}
	p := owner("usr_a")
	l1, d1 := acquire(g, p)
	testing.expect_value(t, d1.allowed, 1) // read before the change
	l2, d2 := acquire(g, p)
	testing.expect(t, d2.ok, "the next call reads again and sees max 2")
	testing.expect_value(t, d2.allowed, 2)
	testing.expect_value(t, fb.calls, 2)
	_, d3 := acquire(g, p)
	testing.expect_value(t, fb.calls, 2) // then cached as usual
	testing.expect(t, !d3.ok)
	release(&l1); release(&l2)
}

// {"rate": 0} means none: refused from the first request, like a declaration
// with rate 0 (no burst is implied).
@(test)
test_rate_zero_row_admits_nothing :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	fb := Fake_Billing{rows = []Quota_Row{{.Plan, "t.rate", `{"rate": 0}`}}}
	reg.lookup = {ctx = &fb, lookup = fake_lookup}
	r := declare(&reg, {name = "t.rate", kind = .Rate, scope = .Owner, rate = 5, burst = 10, mode = .Enforce})
	zero := declare(&reg, {name = "t.none", kind = .Rate, scope = .IP, rate = 0, mode = .Enforce})
	testing.expect(t, !take(r, owner("usr_a")).ok, "no request is admitted")
	advance(time.Hour)
	testing.expect(t, !take(r, owner("usr_a")).ok, "nothing refills")
	testing.expect(t, !take(zero, ip("1.2.3.4")).ok, "a rate-0 declaration agrees")
	limits, _ := resolve_rows(&reg, []Quota_Row{{.Plan, "t.rate", `{"rate": 0.5}`}})
	testing.expect_value(t, limits[r.id].burst, 1) // a slow rate still gets one token
}

@(test)
test_settings_json :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "http.ip", kind = .Rate, scope = .IP, rate = 10, burst = 60, mode = .Observe})
	g := declare(&reg, {name = "ws.user", kind = .Concurrency, scope = .Owner, max = 8, global = 256, mode = .Enforce})
	ok, msg := apply_settings_json(&reg, `{"http.ip": {"rate": 20, "burst": 100, "mode": "enforce"}, "ws.user": {"global": 512}}`)
	testing.expect(t, ok, msg)
	testing.expect_value(t, r.rate, 20)
	testing.expect_value(t, r.burst, 100)
	testing.expect_value(t, r.mode, Mode.Enforce)
	testing.expect_value(t, g.global, 512)
	testing.expect_value(t, g.max, 8)
	bad := []string{
		`{"http.nope": {"rate": 1}}`,
		`{"http.ip": {"max": 1}}`,
		`{"http.ip": {"global": 1}}`,
		`{"http.ip": {"mode": "loud"}}`,
		`{"ws.user": {"max": 1e300}}`,
		`[]`,
		`{"http.ip": {"rate": 1}`,
	}
	for raw in bad {
		bok, _ := apply_settings_json(&reg, raw)
		testing.expectf(t, !bok, "must refuse %s", raw)
	}
	testing.expect_value(t, r.rate, 20) // nothing applied by a failed document
}

@(test)
test_scope_charges_owner_and_ip :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	o := declare(&reg, {name = "t.owner", kind = .Rate, scope = .Owner, rate = 1, burst = 1, mode = .Enforce})
	i := declare(&reg, {name = "t.ip", kind = .Rate, scope = .IP, rate = 1, burst = 1, mode = .Enforce})
	scope_begin(nil, "192.0.2.1")
	testing.expect(t, scope_active())
	testing.expect(t, take(o).ok, "no owner yet: nothing to charge")
	testing.expect(t, take(o).ok)
	scope_set_owner("usr_a", .User)
	testing.expect(t, take(o).ok)
	testing.expect(t, !take(o).ok, "owner bucket now charged")
	testing.expect(t, take(i).ok)
	testing.expect(t, !take(i).ok, "IP bucket")
	closed := scope_end()
	testing.expect(t, !scope_active())
	testing.expect_value(t, string(closed.owner_buf[:closed.owner_len]), "usr_a")
	// A fresh scope carries nothing over.
	scope_begin(nil, "192.0.2.2")
	testing.expect_value(t, scope_owner(), "")
	_ = scope_end()
}

@(test)
test_top_json :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.rate", kind = .Rate, scope = .Owner, rate = 1, burst = 2, mode = .Enforce})
	for _ in 0 ..< 5 do _ = take(r, owner("usr_noisy"))
	_ = take(r, owner("usr_quiet"))
	out := top_json(&reg, 10)
	testing.expect(t, len(out) > 0)
	noisy := index_of(out, "usr_noisy")
	quiet := index_of(out, "usr_quiet")
	testing.expect(t, noisy >= 0 && quiet > noisy, out)
}

@(private = "file")
index_of :: proc(s, sub: string) -> int {
	for i in 0 ..= len(s) - len(sub) do if s[i:i + len(sub)] == sub do return i
	return -1
}

// evict_on_full (Q2a, ws.user): over the principal's own cap the refusal is left to the
// caller (not counted, global ceiling untouched); a global refusal is still counted, and
// observe mode admits as before. usage reports the units held.
@(test)
test_acquire_evict_on_full_leaves_the_refusal_to_the_caller :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	r := declare(&reg, {name = "t.sock", kind = .Concurrency, unit = "socket", scope = .Owner, max = 2, global = 3, on_full = .Evict_Oldest, mode = .Enforce})
	a, b := owner("usr_a"), owner("usr_b")
	l1, _ := acquire(r, a)
	l2, _ := acquire(r, a)
	testing.expect_value(t, usage(r, a), 2)
	_, over := acquire_principal(r, a, evict_on_full = true)
	testing.expect(t, !over.ok && !over.global, "over the owner's cap")
	testing.expect_value(t, sync.atomic_load(&r.global_used), 2)
	acc := account_get(&reg, a)
	testing.expect_value(t, acc.cells[r.id].refused, u64(0))
	account_put(acc)
	l3, _ := acquire(r, b)
	_, full := acquire_principal(r, b, evict_on_full = true)
	testing.expect(t, !full.ok && full.global, "the global ceiling refuses, also with evict_on_full")
	acc = account_get(&reg, b)
	testing.expect_value(t, acc.cells[r.id].refused, u64(1))
	account_put(acc)
	release(&l1); release(&l2); release(&l3)
	testing.expect_value(t, usage(r, a), 0)
	testing.expect_value(t, sync.atomic_load(&r.global_used), 0)
}

// /budgets/top reports each account's effective mode (a '*' row can enforce a
// resource the catalog declares in observe), and budget_refused names the
// route when the charge is made inside a request scope (lp2).
@(test)
test_top_json_effective_mode_and_refusal_route :: proc(t: ^testing.T) {
	reg: Registry
	test_registry(&reg)
	defer registry_destroy(&reg)
	fb := Fake_Billing{rows = []Quota_Row{{.Hub, "t.cap", `{"mode":"enforce","max":1}`}}}
	reg.lookup = {ctx = &fb, lookup = fake_lookup}
	r := declare(&reg, {name = "t.cap", kind = .Concurrency, unit = "request", scope = .Owner, max = 8, mode = .Observe})
	held, first := acquire(r, owner("usr_a"))
	testing.expect(t, first.ok)
	_, second := acquire(r, owner("usr_a"))
	testing.expect(t, !second.ok, "the '*' row enforces max 1")
	out := top_json(&reg, 10)
	testing.expect(t, strings.contains(out, `"resource":"t.cap","mode":"observe"`), out)
	testing.expect(t, strings.contains(out, `"principal":"o:usr_a","used":1,"refused":1,"current":1,"mode":"enforce"`), out)
	release(&held)

	d := Decision{resource = r, allowed = 1, current = 1, retry_after_ms = 1000}
	line := refusal_log_line(d, "o:usr_a", .Enforce)
	testing.expect_value(t, line, "budget_refused resource=t.cap principal=o:usr_a mode=enforce allowed=1 current=1 retry_after_ms=1000")
	scope_begin(nil, "192.0.2.1")
	scope_set_class(.Write, "/api/v1/agent-actions/events/next")
	line = refusal_log_line(d, "o:usr_a", .Enforce)
	testing.expect(t, strings.has_suffix(line, " route=/api/v1/agent-actions/events/next"), line)
	_ = scope_end()
}
