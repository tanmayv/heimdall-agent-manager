// Package budget holds per-owner fairness budgets for the Hub (design Q0,
// sections 1-2): a registry of declared resources and one account per
// principal (an owner, an IP address or a caller-chosen key).
//
// A resource is a rate (token bucket), a concurrency cap (gauge), a stock cap
// (the feature supplies the count) or a feature switch. Each resource has a
// mode: off, observe (count what would be refused, refuse nothing) or enforce.
//
// Rules:
//   - Resources are declared at startup, before the first account exists. A
//     duplicate name or a declaration after the first account panics.
//   - The registry owns an explicit heap allocator and uses it for everything
//     it keeps (accounts, keys, labels). Hub handlers run on a per-request
//     arena, so context.allocator must never be used for retained memory here.
//   - The package imports nothing from the Hub. Quotas per owner arrive through
//     Limit_Lookup (section 8.3); a nil lookup means "built-in defaults".
package budget

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"

Kind :: enum u8 {
	Rate,        // events per second (token bucket)
	Concurrency, // things open at once (gauge)
	Stock,       // stored objects or bytes; the feature supplies the count
	Feature,     // on or off
}

Scope_Kind :: enum u8 {
	Owner,
	IP,
	Custom, // the caller passes its own key (a link id, a webhook id)
}

On_Full :: enum u8 {
	Refuse,
	Evict_Oldest, // the caller evicts; the gauge only reports full
	Delay,        // byte streams: reserve grants part and says how long to wait
}

Mode :: enum u8 {
	Off,
	Observe,
	Enforce,
}

// Refusal_Code selects the HTTP status a refusal maps to. Default chooses from
// the kind (section 9): 429 for rates, 402 for caps on a Hub with plan limits.
Refusal_Code :: enum u8 {
	Default,
	Conflict, // 409, kept by migrated stock caps
	Busy,     // 503, kept by migrated capacity caps
}

UNLIMITED :: -1

Resource :: struct {
	name:    string, // unique, dotted: "<area>.<what>"
	kind:    Kind,
	unit:    string, // "request", "socket", "byte", "item"
	scope:   Scope_Kind,
	rate:    f64,  // Rate: units per second; -1 = unlimited, 0 = none
	burst:   f64,  // Rate: bucket size
	max:     int,  // Concurrency / Stock: cap per principal; -1 = unlimited
	global:  int,  // Concurrency: ceiling across all principals, 0 = none
	enabled: bool, // Feature: default switch
	on_full: On_Full,
	mode:    Mode,
	refusal: Refusal_Code,
	legacy:  string, // old name kept in refusals, e.g. "max_bridges"

	// Set by declare.
	id:           int,
	registry:     ^Registry,
	global_used:  int, // atomic
	peak_milli:   i64, // atomic: highest used/limit * 1000 since the last scrape
}

// Limit is one resolved quota. Which fields matter depends on the kind.
Limit :: struct {
	rate:    f64,
	burst:   f64,
	max:     int,
	enabled: bool,
}

// Quota_Source orders quota rows by precedence, lowest first (section 8.3).
Quota_Source :: enum u8 {
	Hub,      // plan_id '*': every account on this Hub
	Plan,     // the account's effective plan (only when plan limits are enabled)
	Override, // account_quota_overrides
}

Quota_Row :: struct {
	source:     Quota_Source,
	resource:   string,
	value_json: string,
}

// Limit_Lookup is the seam to billing, shaped like domain.Entitlement_Lookup.
// rows: every quota row that applies to the owner (any source). plan_label:
// the effective plan's label, or "" when plan limits are disabled. ttl_ns: how
// long the answer stays valid (0 = the registry default); billing passes the
// time left on its own cache entry so a change never outlives one TTL.
// ok=false: the lookup failed; the account keeps its last quotas.
Limit_Lookup :: struct {
	ctx:    rawptr,
	lookup: proc(ctx: rawptr, owner: string) -> (rows: []Quota_Row, plan_label: string, ttl_ns: i64, ok: bool),
}

SHARD_COUNT :: 16
DEFAULT_QUOTA_TTL :: 30 * time.Second
DEFAULT_IDLE :: 10 * time.Minute
DEFAULT_IP_ACCOUNT_CAP :: 65_536
LOOKUP_RETRY :: 5 * time.Second
IP_OTHERS_KEY :: "others"

Shard :: struct {
	mutex:    sync.Mutex,
	accounts: map[string]^Account,
}

Registry :: struct {
	allocator:      mem.Allocator,
	resources:      [dynamic]^Resource,
	frozen:         bool, // atomic: set when the first account is created
	lookup:         Limit_Lookup,
	shards:         [SHARD_COUNT]Shard,
	ip_accounts:    int, // atomic
	ip_account_cap: int,
	quota_ttl_ns:   i64,
	idle_ns:        i64,
	last_reap_ns:   i64, // atomic
	generation:     u64, // atomic; bumped by invalidate(owner="")
	// Test seam; nil uses the wall clock.
	now_ns:         proc() -> i64,
	metrics:        Budget_Metrics,
	metrics_live:   bool,
	unknown_mutex:  sync.Mutex,
	unknown_logged: map[string]bool,
}

registry_init :: proc(reg: ^Registry, allocator: mem.Allocator = {}) {
	a := allocator
	if a.procedure == nil do a = runtime.heap_allocator()
	reg.allocator = a
	reg.resources = make([dynamic]^Resource, a)
	for &s in reg.shards do s.accounts = make(map[string]^Account, a)
	reg.unknown_logged = make(map[string]bool, a)
	reg.ip_account_cap = DEFAULT_IP_ACCOUNT_CAP
	reg.quota_ttl_ns = i64(DEFAULT_QUOTA_TTL)
	reg.idle_ns = i64(DEFAULT_IDLE)
}

// registry_destroy releases everything; only for tests and shutdown, after
// every lease is released.
registry_destroy :: proc(reg: ^Registry) {
	metrics_forget(reg)
	context.allocator = reg.allocator
	for &s in reg.shards {
		for _, a in s.accounts do account_free(reg, a) // frees the key too
		delete(s.accounts)
	}
	for r in reg.resources do free(r)
	delete(reg.resources)
	for key in reg.unknown_logged do delete(key)
	delete(reg.unknown_logged)
	reg^ = {}
}

// declare registers a resource and returns its stable handle. Startup only.
declare :: proc(reg: ^Registry, r: Resource) -> ^Resource {
	if sync.atomic_load(&reg.frozen) do panic("budget: declare after the first account")
	if !valid_name(r.name) do panic(fmt.tprintf("budget: invalid resource name %q", r.name))
	for existing in reg.resources {
		if existing.name == r.name do panic(fmt.tprintf("budget: duplicate resource %q", r.name))
	}
	out := new(Resource, reg.allocator)
	out^ = r
	out.name = strings.clone(r.name, reg.allocator)
	out.unit = strings.clone(r.unit, reg.allocator)
	out.legacy = strings.clone(r.legacy, reg.allocator)
	out.id = len(reg.resources)
	out.registry = reg
	if r.kind == .Rate && r.burst <= 0 && r.rate > 0 do out.burst = max(r.rate, 1)
	append(&reg.resources, out)
	return out
}

find :: proc(reg: ^Registry, name: string) -> ^Resource {
	if reg == nil do return nil
	for r in reg.resources do if r.name == name do return r
	return nil
}

// valid_name: lower-case dotted segments of [a-z0-9_].
valid_name :: proc(name: string) -> bool {
	if name == "" || len(name) > 64 || name[0] == '.' || name[len(name) - 1] == '.' do return false
	prev_dot := false
	for c in transmute([]u8)name {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '_': prev_dot = false
		case '.':
			if prev_dot do return false
			prev_dot = true
		case: return false
		}
	}
	return true
}

default_limit :: proc(r: ^Resource) -> Limit {
	return Limit{rate = r.rate, burst = r.burst, max = r.max, enabled = r.enabled}
}

now :: proc(reg: ^Registry) -> i64 {
	if reg != nil && reg.now_ns != nil do return reg.now_ns()
	return time.to_unix_nanoseconds(time.now())
}

mode_name :: proc(m: Mode) -> string {
	switch m {
	case .Off: return "off"
	case .Observe: return "observe"
	case .Enforce: return "enforce"
	}
	return "off"
}

parse_mode :: proc(s: string) -> (Mode, bool) {
	switch s {
	case "off": return .Off, true
	case "observe": return .Observe, true
	case "enforce": return .Enforce, true
	}
	return .Off, false
}

kind_name :: proc(k: Kind) -> string {
	switch k {
	case .Rate: return "rate"
	case .Concurrency: return "concurrency"
	case .Stock: return "stock"
	case .Feature: return "feature"
	}
	return ""
}
