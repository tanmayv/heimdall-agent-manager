package budget

import "core:hash"
import "core:strings"
import "core:sync"

Principal_Kind :: enum u8 {
	None,
	Owner,
	IP,
	Custom,
	System, // Hub background work: never charged
}

Principal :: struct {
	kind: Principal_Kind,
	key:  string,
}

owner :: proc(user_id: string) -> Principal { return {.Owner, user_id} if user_id != "" else {} }
ip :: proc(addr: string) -> Principal { return {.IP, addr} if addr != "" else {} }
custom :: proc(key: string) -> Principal { return {.Custom, key} if key != "" else {} }

Cell :: struct {
	tokens:      f64,
	last_ns:     i64,
	count:       int,
	init:        bool,
	used:        u64, // units admitted since the account was created
	refused:     u64, // refusals (and would-refusals in observe)
	last_log_ns: i64,
}

// Account is the per-principal state: one cell per resource, plus the
// principal's resolved quotas. Every field below `mutex` is guarded by it.
Account :: struct {
	key:            string, // "<kind>:<principal key>", registry-owned
	kind:           Principal_Kind,
	refs:           int, // atomic; incremented only under the shard mutex
	mutex:          sync.Mutex,
	cells:          []Cell,
	limits:         []Limit,
	modes:          []Mode,
	plan_label:     string,
	quota_expires:  i64,
	quota_gen:      u64,
	quota_loaded:   bool,
	refreshing:     bool,
	invalidations:  u64, // per-owner invalidate() calls; a refresh that saw one start keeps the result expired
	last_used_ns:   i64,
}

@(private)
shard_for :: proc(reg: ^Registry, key: string) -> ^Shard {
	return &reg.shards[hash.fnv32a(transmute([]u8)key) % SHARD_COUNT]
}

@(private)
account_key :: proc(p: Principal, buf: []u8) -> (string, bool) {
	prefix: u8
	switch p.kind {
	case .Owner: prefix = 'o'
	case .IP: prefix = 'i'
	case .Custom: prefix = 'c'
	case .None, .System: return "", false
	}
	if p.key == "" || len(p.key) + 2 > len(buf) do return "", false
	buf[0] = prefix
	buf[1] = ':'
	copy(buf[2:], p.key)
	return string(buf[:len(p.key) + 2]), true
}

// account_get returns the principal's account with a reference held; release
// it with account_put. nil for None and System principals.
account_get :: proc(reg: ^Registry, p: Principal) -> ^Account {
	if reg == nil do return nil
	buf: [256]u8
	key, ok := account_key(p, buf[:])
	if !ok do return nil
	sync.atomic_store(&reg.frozen, true)
	maybe_reap(reg)
	t := now(reg)
	a := account_find_or_create(reg, key, p.kind, t)
	if a == nil && p.kind == .IP {
		// Above the IP cap, new addresses share one account (App_Link_Limiter pattern).
		others, _ := account_key(ip(IP_OTHERS_KEY), buf[:])
		a = account_find_or_create(reg, others, .IP, t, force = true)
	}
	if a == nil do return nil
	account_refresh_quotas(reg, a, p, t)
	return a
}

@(private)
account_find_or_create :: proc(reg: ^Registry, key: string, kind: Principal_Kind, t: i64, force := false) -> ^Account {
	s := shard_for(reg, key)
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	if a, found := s.accounts[key]; found {
		sync.atomic_add(&a.refs, 1)
		return a
	}
	if kind == .IP && !force {
		if sync.atomic_load(&reg.ip_accounts) >= reg.ip_account_cap do return nil
	}
	n := len(reg.resources)
	a := new(Account, reg.allocator)
	a.key = strings.clone(key, reg.allocator)
	a.kind = kind
	a.cells = make([]Cell, n, reg.allocator)
	a.limits = make([]Limit, n, reg.allocator)
	a.modes = make([]Mode, n, reg.allocator)
	for r, i in reg.resources {
		a.limits[i] = default_limit(r)
		a.modes[i] = r.mode
	}
	a.last_used_ns = t
	a.refs = 1
	s.accounts[a.key] = a
	if kind == .IP do sync.atomic_add(&reg.ip_accounts, 1)
	metrics_account_delta(reg, kind, 1)
	return a
}

account_put :: proc(a: ^Account) {
	if a == nil do return
	sync.atomic_sub(&a.refs, 1)
}

// account_refresh_quotas reloads an owner's quotas through the lookup when they
// expired or were invalidated. The lookup runs without any budget lock held.
// IP and custom principals use the declarations (settings and built-ins).
@(private)
account_refresh_quotas :: proc(reg: ^Registry, a: ^Account, p: Principal, t: i64) {
	gen := sync.atomic_load(&reg.generation)
	sync.mutex_lock(&a.mutex)
	a.last_used_ns = t
	fresh := a.quota_loaded && t < a.quota_expires && a.quota_gen == gen
	if fresh || a.refreshing {
		sync.mutex_unlock(&a.mutex)
		return
	}
	a.refreshing = true
	invalidations := a.invalidations
	sync.mutex_unlock(&a.mutex)

	rows: []Quota_Row
	label := ""
	ttl := reg.quota_ttl_ns
	ok := true
	if p.kind == .Owner && reg.lookup.lookup != nil {
		lttl: i64
		rows, label, lttl, ok = reg.lookup.lookup(reg.lookup.ctx, p.key)
		if lttl > 0 && lttl < ttl do ttl = lttl
	}
	limits: []Limit
	modes: []Mode
	if ok do limits, modes = resolve_rows(reg, rows)

	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	a.refreshing = false
	if !ok {
		// A billing outage neither locks users out nor lifts the limits:
		// keep the last quotas (or the defaults) and ask again soon.
		a.quota_expires = t + i64(LOOKUP_RETRY)
		a.quota_loaded = true
		a.quota_gen = gen
		return
	}
	delete(a.limits, reg.allocator)
	delete(a.modes, reg.allocator)
	a.limits, a.modes = limits, modes
	if a.plan_label != label {
		delete(a.plan_label, reg.allocator)
		a.plan_label = strings.clone(label, reg.allocator) if label != "" else ""
	}
	a.quota_expires = t + ttl
	a.quota_loaded = true
	a.quota_gen = gen
	// Invalidated while the lookup ran: these rows may predate the change, so
	// use them only until the next call, which reads again.
	if a.invalidations != invalidations do a.quota_expires = 0
}

// invalidate drops cached quotas: one owner's, or every account's when
// user_id is "". Billing calls it wherever it invalidates its entitlement
// cache (webhooks, account settings refresh), so a change applies at once.
invalidate :: proc(reg: ^Registry, user_id := "") {
	if reg == nil do return
	if user_id == "" {
		sync.atomic_add(&reg.generation, 1)
		return
	}
	buf: [256]u8
	key, ok := account_key(owner(user_id), buf[:])
	if !ok do return
	s := shard_for(reg, key)
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	if a, found := s.accounts[key]; found {
		sync.mutex_lock(&a.mutex)
		a.quota_expires = 0
		a.invalidations += 1
		sync.mutex_unlock(&a.mutex)
	}
}

// maybe_reap sweeps idle accounts at most once per idle/10. An account is idle
// when nothing references it, every gauge is zero, every bucket is full and it
// was last used more than idle_ns ago.
maybe_reap :: proc(reg: ^Registry) {
	t := now(reg)
	last := sync.atomic_load(&reg.last_reap_ns)
	interval := max(reg.idle_ns / 10, 1)
	if last != 0 && t - last < interval do return
	if _, swapped := sync.atomic_compare_exchange_strong(&reg.last_reap_ns, last, t); !swapped do return
	if last == 0 do return // first call only arms the timer
	reap(reg, t)
}

// reap removes idle accounts now; returns how many were removed.
reap :: proc(reg: ^Registry, t: i64) -> int {
	removed := 0
	for &s in reg.shards {
		sync.mutex_lock(&s.mutex)
		victims := make([dynamic]string, context.temp_allocator)
		for key, a in s.accounts {
			if sync.atomic_load(&a.refs) != 0 do continue
			if account_idle(reg, a, t) do append(&victims, key)
		}
		for key in victims {
			a := s.accounts[key]
			delete_key(&s.accounts, key)
			if a.kind == .IP do sync.atomic_sub(&reg.ip_accounts, 1)
			metrics_account_delta(reg, a.kind, -1)
			account_free(reg, a)
			removed += 1
		}
		sync.mutex_unlock(&s.mutex)
	}
	return removed
}

@(private)
account_idle :: proc(reg: ^Registry, a: ^Account, t: i64) -> bool {
	sync.mutex_lock(&a.mutex)
	defer sync.mutex_unlock(&a.mutex)
	if t - a.last_used_ns < reg.idle_ns do return false
	for r, i in reg.resources {
		c := &a.cells[i]
		if !c.init do continue
		switch r.kind {
		case .Concurrency:
			if c.count != 0 do return false
		case .Rate:
			l := a.limits[i]
			if l.rate < 0 do continue
			refill(c, l, t)
			if c.tokens < l.burst do return false
		case .Stock, .Feature:
		}
	}
	return true
}

@(private)
account_free :: proc(reg: ^Registry, a: ^Account) {
	delete(a.cells, reg.allocator)
	delete(a.limits, reg.allocator)
	delete(a.modes, reg.allocator)
	delete(a.plan_label, reg.allocator)
	delete(a.key, reg.allocator)
	free(a, reg.allocator)
}

// account_count is the number of live accounts (tests and metrics).
account_count :: proc(reg: ^Registry) -> int {
	n := 0
	for &s in reg.shards {
		sync.mutex_lock(&s.mutex)
		n += len(s.accounts)
		sync.mutex_unlock(&s.mutex)
	}
	return n
}
