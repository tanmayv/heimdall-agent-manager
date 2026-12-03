package budget

import "base:runtime"
import "core:encoding/json"
import "core:slice"
import "core:strings"
import "core:sync"
import metrics "odin_test:lib/metrics"

// Metrics (design section 10). No owner label on any series: owners appear
// only in the top-owners JSON on the private metrics listener and in the
// rate-limited budget_refused log line.
Budget_Metrics :: struct {
	decisions: ^metrics.Family, // {resource, plan, result}
	delay:     ^metrics.Family, // {resource}
	unknown:   ^metrics.Series,
	accounts:  [Principal_Kind]^metrics.Series,
}

RESULT_LABELS := [Result]string {
	.Ok           = "ok",
	.Refused      = "refused",
	.Would_Refuse = "would_refuse",
	.Evicted      = "evicted",
	.Delayed      = "delayed",
}

PRINCIPAL_LABELS := [Principal_Kind]string {
	.None   = "none",
	.Owner  = "owner",
	.IP     = "ip",
	.Custom = "custom",
	.System = "system",
}

DELAY_BUCKETS := [?]f64{0.001, 0.01, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

// metrics_init registers the budget families on mreg. Call once per registry,
// after the declarations (the peak gauge has one series per resource).
metrics_init :: proc(reg: ^Registry, mreg: ^metrics.Registry) {
	if reg == nil || mreg == nil do return
	m := &reg.metrics
	m.decisions = metrics.new_counter(mreg, "heimdall_budget_decisions_total",
		"Budget decisions by resource, plan and result (would_refuse is what observe mode counts).", {"resource", "plan", "result"})
	m.delay = metrics.new_histogram_seconds(mreg, "heimdall_budget_delay_seconds",
		"How long credit was withheld from a Delay resource.", {"resource"}, DELAY_BUCKETS[:])
	m.unknown = metrics.with(metrics.new_counter(mreg, "heimdall_budget_unknown_quota_total",
		"Quota rows ignored because they name an undeclared resource or carry a value that does not fit it. Must stay at zero."))
	accounts := metrics.new_gauge(mreg, "heimdall_budget_accounts", "Live budget accounts by principal kind.", {"scope"})
	for k in Principal_Kind do m.accounts[k] = metrics.with(accounts, PRINCIPAL_LABELS[k])
	// One collector per metrics registry, over every live budget registry: tests
	// build and destroy many Hubs in one process, and a collector must never
	// point at a destroyed registry.
	sync.mutex_lock(&live_mutex)
	defer sync.mutex_unlock(&live_mutex)
	if live == nil do live = make([dynamic]^Registry, runtime.heap_allocator())
	append(&live, reg)
	reg.metrics_live = true
	if collector_for != mreg {
		collector_for = mreg
		metrics.registry_add_collector(mreg, nil, peak_collect)
	}
}

@(private)
live_mutex: sync.Mutex
@(private)
live: [dynamic]^Registry
@(private)
collector_for: ^metrics.Registry

// metrics_forget drops a registry from the peak collector (registry_destroy).
@(private)
metrics_forget :: proc(reg: ^Registry) {
	if !reg.metrics_live do return
	sync.mutex_lock(&live_mutex)
	defer sync.mutex_unlock(&live_mutex)
	for r, i in live {
		if r == reg {
			unordered_remove(&live, i)
			break
		}
	}
	reg.metrics_live = false
}

@(private)
metrics_decision :: proc(r: ^Resource, plan: string, result: Result) {
	f := r.registry.metrics.decisions
	if f == nil do return
	label := plan if plan != "" else "none"
	metrics.counter_inc(metrics.with(f, r.name, label, RESULT_LABELS[result]))
}

@(private)
metrics_delay :: proc(r: ^Resource, wait_ms: int) {
	f := r.registry.metrics.delay
	if f == nil || wait_ms <= 0 do return
	metrics.observe(metrics.with(f, r.name), u64(wait_ms) * 1_000_000)
}

@(private)
metrics_unknown_quota :: proc(reg: ^Registry) {
	if reg.metrics.unknown != nil do metrics.counter_inc(reg.metrics.unknown)
}

@(private)
metrics_account_delta :: proc(reg: ^Registry, kind: Principal_Kind, delta: i64) {
	if s := reg.metrics.accounts[kind]; s != nil do metrics.gauge_add(s, delta)
}

// note_peak raises the resource's high-water used/limit ratio (per mille).
@(private)
note_peak :: proc(r: ^Resource, used, limit: f64) {
	if limit <= 0 do return
	v := i64(used / limit * 1000)
	for {
		cur := sync.atomic_load(&r.peak_milli)
		if v <= cur do return
		if _, ok := sync.atomic_compare_exchange_weak(&r.peak_milli, cur, v); ok do return
	}
}

// peak_collect exposes heimdall_budget_peak_usage_ratio: the highest used/limit
// of any principal since the previous scrape, then resets it.
@(private)
peak_collect :: proc(ctx: rawptr, e: ^metrics.Exposition) {
	name :: "heimdall_budget_peak_usage_ratio"
	metrics.expo_header(e, name, "Highest used/limit ratio of any principal since the previous scrape (reset on scrape).", .Gauge)
	labels := []string{"resource"}
	sync.mutex_lock(&live_mutex)
	defer sync.mutex_unlock(&live_mutex)
	for reg in live {
		for r in reg.resources {
			v := sync.atomic_exchange(&r.peak_milli, 0)
			metrics.expo_sample_i64(e, name, labels, []string{r.name}, v, 3)
		}
	}
}

// ---- top principals -----------------------------------------------------------

Top_Entry :: struct {
	principal: string `json:"principal"`,
	used:      u64    `json:"used"`,
	refused:   u64    `json:"refused"`,
	current:   int    `json:"current,omitempty"`,
	mode:      string `json:"mode"`, // this account's effective mode (quota rows applied)
}

Top_Resource :: struct {
	resource: string      `json:"resource"`,
	mode:     string      `json:"mode"`, // the catalog default; each entry carries its effective mode
	top:      []Top_Entry `json:"top"`,
}

// top_json answers GET /budgets/top on the private metrics listener: for each
// resource, the n principals with the most refusals, then the most use.
// Allocates with the given allocator (the listener's temp arena).
top_json :: proc(reg: ^Registry, n: int, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	out := make([dynamic]Top_Resource)
	if reg != nil {
		all := make([][dynamic]Top_Entry, len(reg.resources))
		for &list in all do list = make([dynamic]Top_Entry)
		for &s in reg.shards {
			sync.mutex_lock(&s.mutex)
			for _, a in s.accounts {
				sync.mutex_lock(&a.mutex)
				for c, i in a.cells {
					if c.used == 0 && c.refused == 0 && c.count == 0 do continue
					append(&all[i], Top_Entry{principal = strings.clone(a.key), used = c.used, refused = c.refused, current = c.count, mode = mode_name(a.modes[i])})
				}
				sync.mutex_unlock(&a.mutex)
			}
			sync.mutex_unlock(&s.mutex)
		}
		for r, i in reg.resources {
			list := all[i][:]
			slice.sort_by(list, proc(a, b: Top_Entry) -> bool {
				if a.refused != b.refused do return a.refused > b.refused
				return a.used > b.used
			})
			if len(list) > n do list = list[:n]
			append(&out, Top_Resource{resource = r.name, mode = mode_name(r.mode), top = list})
		}
	}
	data, err := json.marshal(out[:])
	if err != nil do return "[]"
	return string(data)
}
