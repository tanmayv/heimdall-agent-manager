package budget

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:time"

// Decision is the answer for one charge. ok=false only in enforce mode;
// observe mode answers ok=true with observed_only=true where enforce would
// have refused. Plan_label is a temp-allocated copy ("" when plan limits are off).
Decision :: struct {
	ok:             bool,
	resource:       ^Resource,
	retry_after_ms: int,
	allowed:        int, // the limit: per second for a rate, the cap otherwise
	current:        int, // usage at the time of the decision
	observed_only:  bool,
	global:         bool, // refused by the global ceiling, not by the principal's cap
	plan_label:     string,
}

// limit_name is the name a refusal carries: the old entitlement name for
// migrated resources, otherwise the resource name.
limit_name :: proc(d: Decision) -> string {
	if d.resource == nil do return ""
	if d.resource.legacy != "" do return d.resource.legacy
	return d.resource.name
}

Result :: enum u8 {
	Ok,
	Refused,
	Would_Refuse,
	Evicted,
	Delayed,
}

// Lease is one admitted unit of a concurrency resource. It keeps a reference
// on the account until release.
Lease :: struct {
	account:     ^Account,
	resource:    ^Resource,
	held:        bool,
	global_held: bool,
}

LOG_INTERVAL :: time.Minute
NO_REFILL_RETRY_MS :: 60_000
CAP_RETRY_MS :: 1000

refill :: proc(c: ^Cell, l: Limit, t: i64) {
	if !c.init {
		c.tokens = l.burst
		c.last_ns = t
		c.init = true
		return
	}
	if t > c.last_ns && l.rate > 0 {
		c.tokens += l.rate * f64(t - c.last_ns) / f64(time.Second)
	}
	if t > c.last_ns do c.last_ns = t
	if c.tokens > l.burst do c.tokens = l.burst
}

@(private)
retry_ms :: proc(tokens, cost: f64, l: Limit) -> int {
	if l.rate <= 0 do return NO_REFILL_RETRY_MS
	need := min(cost, max(l.burst, 1)) - tokens
	if need <= 0 do return 1
	return max(int(math.ceil(need / l.rate * 1000)), 1)
}

@(private)
refusal_fill :: proc(d: ^Decision, a: ^Account, c: ^Cell, t: i64, mode: Mode, result: ^Result) {
	c.refused += 1
	if a.plan_label != "" do d.plan_label = strings.clone(a.plan_label, context.temp_allocator)
	if mode == .Observe {
		d.observed_only = true
		result^ = .Would_Refuse
	} else {
		d.ok = false
		result^ = .Refused
	}
	// At most one log line per principal and resource per minute.
	if c.last_log_ns == 0 || t - c.last_log_ns >= i64(LOG_INTERVAL) {
		c.last_log_ns = t
		fmt.eprintln(refusal_log_line(d^, a.key, mode))
	}
}

// refusal_log_line is the budget_refused log line. Inside a request scope that
// matched a route (HTTP dispatch), it names the route that hit the limit.
@(private)
refusal_log_line :: proc(d: Decision, principal: string, mode: Mode) -> string {
	line := fmt.tprintf("budget_refused resource=%s principal=%s mode=%s allowed=%d current=%d retry_after_ms=%d",
		d.resource.name, principal, mode_name(mode), d.allowed, d.current, d.retry_after_ms)
	if current_scope.active && current_scope.route != "" do line = fmt.tprintf("%s route=%s", line, current_scope.route)
	return line
}

// ---- rate -------------------------------------------------------------------

take :: proc {
	take_principal,
	take_scoped,
}

// take_principal takes cost units from the principal's bucket.
take_principal :: proc(r: ^Resource, p: Principal, cost: f64 = 1) -> Decision {
	d := Decision{ok = true, resource = r}
	if r == nil do return d
	reg := r.registry
	a := account_get(reg, p)
	if a == nil do return d
	defer account_put(a)
	t := now(reg)
	result := Result.Ok
	plan := ""
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		l, mode := a.limits[r.id], a.modes[r.id]
		c := &a.cells[r.id]
		if mode == .Off do return d
		plan = a.plan_label
		if l.rate < 0 {
			c.used += u64(cost)
		} else {
			refill(c, l, t)
			// A cost larger than the bucket is admitted from a full bucket (into
			// debt), so an oversized request is slowed, never refused for ever.
			if c.tokens >= cost || (cost > l.burst && l.burst > 0 && c.tokens >= l.burst) {
				c.tokens -= cost
				c.used += u64(cost)
				note_peak(r, l.burst - c.tokens, l.burst)
			} else {
				d.retry_after_ms = retry_ms(c.tokens, cost, l)
				d.allowed = int(math.ceil(l.rate))
				d.current = d.allowed
				note_peak(r, 1, 1)
				// Observe mode leaves the bucket as enforce would (nothing taken),
				// so would_refuse counts match what enforcing would refuse.
				refusal_fill(&d, a, c, t, mode, &result)
			}
		}
	}
	metrics_decision(r, plan, result)
	return d
}

take_scoped :: proc(r: ^Resource, cost: f64 = 1) -> Decision {
	return take_principal(r, scope_principal(r), cost)
}

// charge deducts cost unconditionally (after the fact). The bucket may go into
// debt, down to minus one burst; peek then refuses until it refills.
charge :: proc(r: ^Resource, p: Principal, cost: f64 = 1) {
	if r == nil do return
	reg := r.registry
	a := account_get(reg, p)
	if a == nil do return
	defer account_put(a)
	t := now(reg)
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	l, mode := a.limits[r.id], a.modes[r.id]
	c := &a.cells[r.id]
	if mode == .Off do return
	c.used += u64(cost)
	if l.rate < 0 do return
	refill(c, l, t)
	c.tokens = max(c.tokens - cost, -l.burst)
	note_peak(r, l.burst - c.tokens, l.burst)
}

// record_usage_account counts traffic already admitted without taking more
// tokens. For example, an app-stream peer can close before returning the
// credit for its last window, whose tokens were reserved ahead of time.
record_usage_account :: proc(r: ^Resource, a: ^Account, units: int) {
	if r == nil || a == nil || units <= 0 do return
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	if a.modes[r.id] != .Off do a.cells[r.id].used += u64(units)
}

// debit_account charges pre-issued credit without counting it as actual traffic.
debit_account :: proc(r: ^Resource, a: ^Account, cost: f64) {
	if r == nil || a == nil do return
	t := now(r.registry)
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	l, mode := a.limits[r.id], a.modes[r.id]
	if mode == .Off || l.rate < 0 do return
	c := &a.cells[r.id]
	refill(c, l, t)
	c.tokens = max(c.tokens - cost, -l.burst)
	note_peak(r, l.burst - c.tokens, l.burst)
}

// peek refuses when the bucket holds less than one unit (empty or in debt),
// without taking anything.
peek :: proc(r: ^Resource, p: Principal) -> Decision {
	d := Decision{ok = true, resource = r}
	if r == nil do return d
	reg := r.registry
	a := account_get(reg, p)
	if a == nil do return d
	defer account_put(a)
	t := now(reg)
	result := Result.Ok
	plan := ""
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		l, mode := a.limits[r.id], a.modes[r.id]
		c := &a.cells[r.id]
		if mode == .Off || l.rate < 0 do return d
		plan = a.plan_label
		refill(c, l, t)
		if c.tokens >= 1 do return d
		d.retry_after_ms = retry_ms(c.tokens, 1, l)
		d.allowed = int(math.ceil(l.rate))
		d.current = d.allowed
		refusal_fill(&d, a, c, t, mode, &result)
	}
	metrics_decision(r, plan, result)
	return d
}

// reserve grants up to want units of a Delay resource: what the bucket holds
// now, plus how long to wait for the rest (capped at one burst). Never fails.
// Observe mode grants everything and only counts the delay it would impose.
reserve :: proc {
	reserve_principal,
	reserve_scoped,
}

reserve_principal :: proc(r: ^Resource, p: Principal, want: int, meter := true, observe_only := false) -> (granted: int, wait_ms: int) {
	if r == nil || want <= 0 do return want, 0
	a := account_get(r.registry, p)
	defer account_put(a)
	return reserve_account(r, a, want, meter, observe_only)
}

// reserve_account uses a retained account with cached quotas. It never calls the
// quota resolver, which may acquire the DB lock. Retry only the ungranted part
// with meter=false so usage counts the incoming units exactly once.
reserve_account :: proc(r: ^Resource, a: ^Account, want: int, meter := true, observe_only := false, defer_grant := false) -> (granted: int, wait_ms: int) {
	granted = want
	if r == nil || a == nil || want <= 0 do return
	t := now(r.registry)
	result := Result.Ok
	plan := ""
	would_wait := 0
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		l, mode := a.limits[r.id], a.modes[r.id]
		c := &a.cells[r.id]
		if mode == .Off do return
		plan = a.plan_label
		if meter do c.used += u64(want)
		if l.rate < 0 do return
		refill(c, l, t)
		// If siblings already wait, do not let a new return jump the queue.
		if defer_grant && mode == .Enforce && !observe_only do return 0, 0
		avail := max(int(math.floor(c.tokens)), 0)
		if avail >= want {
			c.tokens -= f64(want)
			note_peak(r, l.burst - c.tokens, l.burst)
			return
		}
		missing := f64(want - avail)
		would_wait = NO_REFILL_RETRY_MS if l.rate <= 0 else max(int(math.ceil(min(missing, max(l.burst, 1)) / l.rate * 1000)), 1)
		note_peak(r, 1, 1)
		if mode == .Observe || observe_only {
			c.tokens = max(c.tokens - f64(want), -l.burst)
			result = .Would_Refuse
		} else {
			c.tokens -= f64(avail)
			granted = avail
			wait_ms = would_wait
			result = .Delayed
		}
	}
	metrics_decision(r, plan, result)
	metrics_delay(r, would_wait)
	return
}

reserve_scoped :: proc(r: ^Resource, want: int) -> (granted: int, wait_ms: int) {
	return reserve_principal(r, scope_principal(r), want)
}

// ---- concurrency -------------------------------------------------------------

acquire :: proc {
	acquire_principal,
	acquire_scoped,
}

// evict_on_full (On_Full = Evict_Oldest, enforce mode): a principal over its own cap
// gets ok=false WITHOUT the refusal being counted or logged, because the caller will
// evict one of the principal's units instead; it then records the outcome with
// note_evicted, or note_refused when nothing could be evicted. A global refusal is
// always counted here.
acquire_principal :: proc(r: ^Resource, p: Principal, evict_on_full := false) -> (lease: Lease, d: Decision) {
	d = Decision{ok = true, resource = r}
	if r == nil do return
	reg := r.registry
	a := account_get(reg, p)
	if a == nil do return
	t := now(reg)
	result := Result.Ok
	plan := ""
	keep := false
	counted := false
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		l, mode := a.limits[r.id], a.modes[r.id]
		c := &a.cells[r.id]
		c.init = true
		if mode != .Off {
			counted = true
			plan = a.plan_label
			over := l.max >= 0 && c.count >= l.max
			global_over := false
			if r.global > 0 do global_over = sync.atomic_add(&r.global_used, 1) + 1 > r.global
			d.allowed = l.max
			d.current = c.count
			if over || global_over {
				d.retry_after_ms = CAP_RETRY_MS
				d.global = global_over && !over
				if d.global {
					d.allowed = r.global
					d.current = sync.atomic_load(&r.global_used) - 1
				}
				if evict_on_full && !d.global && mode == .Enforce {
					d.ok = false
					if a.plan_label != "" do d.plan_label = strings.clone(a.plan_label, context.temp_allocator)
					counted = false
				} else {
					refusal_fill(&d, a, c, t, mode, &result)
				}
			}
			if d.ok {
				c.count += 1
				c.used += 1
				lease = Lease{account = a, resource = r, held = true, global_held = r.global > 0}
				keep = true
				if l.max > 0 do note_peak(r, f64(c.count), f64(l.max))
			} else if r.global > 0 {
				sync.atomic_sub(&r.global_used, 1)
			}
		}
	}
	if !keep do account_put(a)
	if counted do metrics_decision(r, plan, result)
	return
}

acquire_scoped :: proc(r: ^Resource) -> (Lease, Decision) {
	return acquire_principal(r, scope_principal(r))
}

// release returns the unit; safe to call twice.
release :: proc(lease: ^Lease) {
	if lease == nil || !lease.held do return
	a, r := lease.account, lease.resource
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		c := &a.cells[r.id]
		if c.count > 0 do c.count -= 1
		a.last_used_ns = now(r.registry)
	}
	if lease.global_held do sync.atomic_sub(&r.global_used, 1)
	account_put(a)
	lease^ = {}
}

// usage is the principal's current count of a concurrency resource (units held).
usage :: proc(r: ^Resource, p: Principal) -> int {
	if r == nil do return 0
	a := account_get(r.registry, p)
	if a == nil do return 0
	defer account_put(a)
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	return a.cells[r.id].count
}

// note_evicted counts an eviction made by the caller (On_Full = Evict_Oldest).
note_evicted :: proc(r: ^Resource, plan := "") {
	if r == nil do return
	metrics_decision(r, plan, .Evicted)
}

// note_refused counts a refusal that acquire left to the caller (evict_on_full) when
// the caller found nothing to evict.
note_refused :: proc(d: Decision) {
	if d.resource == nil do return
	metrics_decision(d.resource, d.plan_label, .Refused)
}

// ---- stock and feature -------------------------------------------------------

// check_stock compares the count the feature will have after the write (items
// or bytes) with the principal's cap.
check_stock :: proc(r: ^Resource, p: Principal, after: int) -> Decision {
	return check_cap(r, p, after, .Stock)
}

// stock_limit returns the principal's resolved cap for a stock or concurrency
// resource and its mode, deciding nothing and counting nothing: for showing
// "x of y" and for a caller that must know ahead whether a write would be
// refused (section 8.5). limit is -1 (unlimited) when the resource is off.
stock_limit :: proc(r: ^Resource, p: Principal) -> (limit: int, mode: Mode) {
	if r == nil do return UNLIMITED, .Off
	a := account_get(r.registry, p)
	if a == nil do return r.max, r.mode
	defer account_put(a)
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	mode = a.modes[r.id]
	if mode == .Off do return UNLIMITED, mode
	return a.limits[r.id].max, mode
}

// feature_enabled answers whether the principal's switch is on.
feature_enabled :: proc(r: ^Resource, p: Principal) -> Decision {
	return check_cap(r, p, 0, .Feature)
}

@(private)
check_cap :: proc(r: ^Resource, p: Principal, after: int, kind: Kind) -> Decision {
	d := Decision{ok = true, resource = r}
	if r == nil do return d
	reg := r.registry
	a := account_get(reg, p)
	if a == nil do return d
	defer account_put(a)
	t := now(reg)
	result := Result.Ok
	plan := ""
	{
		sync.mutex_lock(&a.mutex)
		defer sync.mutex_unlock(&a.mutex)
		l, mode := a.limits[r.id], a.modes[r.id]
		c := &a.cells[r.id]
		if mode == .Off do return d
		plan = a.plan_label
		refused := false
		if kind == .Feature {
			refused = !l.enabled
		} else {
			d.allowed, d.current = l.max, after
			refused = l.max >= 0 && after > l.max
			if l.max > 0 do note_peak(r, f64(after), f64(l.max))
		}
		if refused do refusal_fill(&d, a, c, t, mode, &result)
	}
	metrics_decision(r, plan, result)
	return d
}
