package budget

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"

// Quota values (section 8.2), one JSON object per row:
//   rate:        {"rate": 50, "burst": 200}   unlimited {"rate": -1}, none {"rate": 0}
//   concurrency: {"max": 8}                    unlimited {"max": -1},  none {"max": 0}
//   stock:       {"max": 8}
//   feature:     {"enabled": true}
//   any kind:    {"mode": "observe"}           only in a '*' row (and in settings)
// HEIMDALL_BUDGETS_JSON additionally accepts "global" for concurrency resources.

MAX_QUOTA_INT :: 1 << 50
MAX_QUOTA_RATE :: f64(1 << 50)

Quota_Value :: struct {
	has_rate, has_burst, has_max, has_global, has_enabled, has_mode: bool,
	rate, burst: f64,
	max, global: int,
	enabled:     bool,
	mode:        Mode,
}

// parse_quota_value parses one value object. Strict: unknown keys, wrong types,
// non-integral counts, NaN/Inf and out-of-range numbers are refused.
parse_quota_value :: proc(text: string) -> (v: Quota_Value, ok: bool) {
	// The pinned core JSON tokenizer treats a raw NUL as end of input.
	if strings.index_byte(text, 0) >= 0 do return {}, false
	value, err := json.parse_string(text, .JSON, parse_integers = false, allocator = context.temp_allocator)
	if err != .None do return {}, false
	obj, is_obj := value.(json.Object)
	if !is_obj || len(obj) == 0 do return {}, false
	for key, item in obj {
		switch key {
		case "rate":
			f := number(item) or_return
			if f < 0 && f != -1 do return {}, false
			if f > MAX_QUOTA_RATE do return {}, false
			v.rate, v.has_rate = f, true
		case "burst":
			f := number(item) or_return
			if f < 0 || f > MAX_QUOTA_RATE do return {}, false
			v.burst, v.has_burst = f, true
		case "max":
			n := count(item) or_return
			v.max, v.has_max = n, true
		case "global":
			n := count(item) or_return
			if n < 0 do return {}, false
			v.global, v.has_global = n, true
		case "enabled":
			b, is_bool := item.(json.Boolean)
			if !is_bool do return {}, false
			v.enabled, v.has_enabled = bool(b), true
		case "mode":
			s, is_str := item.(json.String)
			if !is_str do return {}, false
			v.mode = parse_mode(string(s)) or_return
			v.has_mode = true
		case:
			return {}, false
		}
	}
	return v, true
}

@(private = "file")
number :: proc(item: json.Value) -> (x: f64, ok: bool) {
	f, is_f := item.(json.Float)
	if !is_f do return 0, false
	x = f64(f)
	if math.is_nan(x) || math.is_inf(x) do return 0, false
	return x, true
}

@(private = "file")
count :: proc(item: json.Value) -> (n: int, ok: bool) {
	x := number(item) or_return
	if x != math.floor(x) || x < -1 || x > MAX_QUOTA_INT do return 0, false
	return int(x), true
}

// value_fits reports whether v only sets fields that mean something for r's
// kind. settings=true also admits "global" (a Hub setting, never a row).
value_fits :: proc(r: ^Resource, v: Quota_Value, settings: bool) -> bool {
	if v.has_global && (!settings || r.kind != .Concurrency) do return false
	switch r.kind {
	case .Rate:
		if v.has_max || v.has_enabled do return false
	case .Concurrency, .Stock:
		if v.has_rate || v.has_burst || v.has_enabled do return false
	case .Feature:
		if v.has_rate || v.has_burst || v.has_max do return false
	}
	return true
}

// apply_value copies the limit fields v sets onto l. A rate without a burst
// gets a burst of one second's worth (at least one unit).
apply_value :: proc(l: ^Limit, v: Quota_Value) {
	if v.has_rate {
		l.rate = v.rate
		// rate 0 means none: no burst either, as for a declaration with rate 0.
		if !v.has_burst do l.burst = max(v.rate, 1) if v.rate > 0 else 0
	}
	if v.has_burst do l.burst = v.burst
	if v.has_max do l.max = v.max
	if v.has_enabled do l.enabled = v.enabled
}

has_limit :: proc(v: Quota_Value) -> bool {
	return v.has_rate || v.has_burst || v.has_max || v.has_enabled
}

// resolve_rows turns quota rows into one limit and one mode per declared
// resource. Precedence (section 8.3): account override > plan > '*' > startup
// settings and built-in default (both already folded into the declaration).
// Modes come only from '*' rows. Rows naming an undeclared resource, or with a
// value that does not fit the kind, are ignored, logged once and counted.
// The returned slices use the registry allocator.
resolve_rows :: proc(reg: ^Registry, rows: []Quota_Row) -> (limits: []Limit, modes: []Mode) {
	n := len(reg.resources)
	limits = make([]Limit, n, reg.allocator)
	modes = make([]Mode, n, reg.allocator)
	best := make([]int, n, context.temp_allocator)
	for r, i in reg.resources {
		limits[i] = default_limit(r)
		modes[i] = r.mode
		best[i] = -1
	}
	for row in rows {
		r := find(reg, row.resource)
		if r == nil {
			note_unknown(reg, row.resource, "undeclared resource")
			continue
		}
		v, ok := parse_quota_value(row.value_json)
		if !ok || !value_fits(r, v, false) {
			note_unknown(reg, row.resource, "value does not fit the resource")
			continue
		}
		if v.has_mode {
			if row.source == .Hub {
				modes[r.id] = v.mode
			} else {
				note_unknown(reg, row.resource, "mode is only read from a '*' row")
			}
		}
		if has_limit(v) && int(row.source) > best[r.id] {
			l := default_limit(r)
			apply_value(&l, v)
			limits[r.id] = l
			best[r.id] = int(row.source)
		}
	}
	return
}

@(private)
note_unknown :: proc(reg: ^Registry, name, why: string) {
	metrics_unknown_quota(reg)
	sync.mutex_lock(&reg.unknown_mutex)
	defer sync.mutex_unlock(&reg.unknown_mutex)
	key := fmt.tprintf("%s|%s", name, why)
	if key in reg.unknown_logged do return
	if len(reg.unknown_logged) < 1024 do reg.unknown_logged[strings.clone(key, reg.allocator)] = true
	fmt.eprintfln("budget: ignored quota row resource=%q reason=%s", name, why)
}

// apply_settings_json applies HEIMDALL_BUDGETS_JSON to the declarations:
// {"<resource>": {"rate":..,"burst":..,"max":..,"global":..,"enabled":..,"mode":".."}}.
// An unknown name or an invalid value fails the whole document (the Hub exits 2).
// Call after every declare and before the first account exists.
apply_settings_json :: proc(reg: ^Registry, raw: string) -> (ok: bool, message: string) {
	if strings.index_byte(raw, 0) >= 0 do return false, "contains a NUL byte"
	value, err := json.parse_string(raw, .JSON, parse_integers = false, allocator = context.temp_allocator)
	if err != .None do return false, "is not valid JSON"
	obj, is_obj := value.(json.Object)
	if !is_obj do return false, "must be a JSON object"
	// Validate everything first so a failure applies nothing.
	Pending :: struct { r: ^Resource, v: Quota_Value }
	pending := make([dynamic]Pending, context.temp_allocator)
	for name, item in obj {
		r := find(reg, name)
		if r == nil do return false, fmt.tprintf("names an unknown resource %q", name)
		text, merr := json.marshal(item, allocator = context.temp_allocator)
		if merr != nil do return false, fmt.tprintf("has an invalid value for %q", name)
		v, vok := parse_quota_value(string(text))
		if !vok || !value_fits(r, v, true) do return false, fmt.tprintf("has an invalid value for %q", name)
		append(&pending, Pending{r, v})
	}
	for p in pending {
		l := default_limit(p.r)
		apply_value(&l, p.v)
		p.r.rate, p.r.burst, p.r.max, p.r.enabled = l.rate, l.burst, l.max, l.enabled
		if p.v.has_global do p.r.global = p.v.global
		if p.v.has_mode do p.r.mode = p.v.mode
	}
	return true, ""
}
