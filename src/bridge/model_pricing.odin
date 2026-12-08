package main

// Model pricing for the usage ledger's cost estimate (chain "Token usage
// accuracy review vs t3code", REQ-USE-6). Copies the context_window.odin
// pattern: a read-only table shipped inside the binary (model_pricing.json:
// ordered {provider, model_regex, rates}, first match wins, regex anchored to
// the whole model id) plus a hand-edited user override file in the bridge data
// directory (model_pricing_overrides.json, same entry format), whose entries
// are tried first. No live price fetch.
//
// Rates are USD per million tokens, which is exactly USD micros per token, so
// cost_micros = sum(tokens * rate). A rate the table leaves out falls back:
// cache_read and cache_write_5m to input, cache_write_1h to cache_write_5m.
// v1 has no long-context tiers.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:text/regex"
import contracts "odin_test:contracts"

BRIDGE_MODEL_PRICING_EMBEDDED :: #load("model_pricing.json", string)
BRIDGE_MODEL_PRICING_OVERRIDES_LIMIT :: 256
// Sanity cap (USD per Mtok) so a typo cannot price one request at millions.
BRIDGE_MODEL_PRICING_RATE_MAX :: 10_000.0

Model_Rate :: struct {
	input, output, cache_read, cache_write_5m, cache_write_1h: f64,
}

Model_Pricing_Entry :: struct {
	provider:    string,
	model_regex: string,
	rate:        Model_Rate,
	re:          regex.Regular_Expression,
}

Model_Pricing_Table :: struct {
	entries: [dynamic]Model_Pricing_Entry,
}

// One mutex guards both tables (regex VMs run under it). It never nests with
// another bridge lock.
bridge_pricing_mu: sync.Mutex
bridge_pricing_shipped: Model_Pricing_Table
bridge_pricing_shipped_loaded: bool
bridge_pricing_overrides: Model_Pricing_Table
bridge_pricing_overrides_loaded: bool

@(private = "file")
pricing_allocator :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

@(private = "file")
pricing_rate_field :: proc(obj: json.Object, key: string) -> (value: f64, present, valid: bool) {
	raw, ok := obj[key]
	if !ok do return 0, false, true
	#partial switch v in raw {
	case json.Float:   value = f64(v)
	case json.Integer: value = f64(v)
	case json.Null:    return 0, false, true
	case:              return 0, true, false
	}
	if math.is_nan(value) || value < 0 || value > BRIDGE_MODEL_PRICING_RATE_MAX do return 0, true, false
	return value, true, true
}

// pricing_parse_entry validates one entry and applies the rate fallbacks.
@(private = "file")
pricing_parse_entry :: proc(value: json.Value) -> (provider, model_regex: string, rate: Model_Rate, ok: bool) {
	obj, is_obj := value.(json.Object)
	if !is_obj do return
	p, _ := obj["provider"].(json.String)
	m, _ := obj["model_regex"].(json.String)
	provider, model_regex = strings.trim_space(string(p)), string(m)
	if provider == "" || model_regex == "" do return
	in_present, out_present, cr_present, cw_present, cw1_present: bool
	valid: [5]bool
	rate.input, in_present, valid[0] = pricing_rate_field(obj, "input")
	rate.output, out_present, valid[1] = pricing_rate_field(obj, "output")
	rate.cache_read, cr_present, valid[2] = pricing_rate_field(obj, "cache_read")
	rate.cache_write_5m, cw_present, valid[3] = pricing_rate_field(obj, "cache_write_5m")
	rate.cache_write_1h, cw1_present, valid[4] = pricing_rate_field(obj, "cache_write_1h")
	for v in valid do if !v do return
	if !in_present || !out_present do return
	if !cr_present do rate.cache_read = rate.input
	if !cw_present do rate.cache_write_5m = rate.input
	if !cw1_present do rate.cache_write_1h = rate.cache_write_5m
	ok = true
	return
}

// pricing_parse_table parses a pricing document into out (allocator: out's
// owner). Invalid entries (missing input/output, a negative or absurd rate, a
// regex that does not compile) are skipped so one bad line cannot hide the
// rest. Returns false only when the document itself is unusable.
pricing_parse_table :: proc(text: string, out: ^Model_Pricing_Table, limit := -1, allocator := context.allocator) -> bool {
	root, perr := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != .None do return false
	obj, is_obj := root.(json.Object)
	if !is_obj do return false
	entries, _ := obj["entries"].(json.Array)
	out.entries = make([dynamic]Model_Pricing_Entry, allocator)
	for e in entries {
		if limit >= 0 && len(out.entries) >= limit do break
		provider, model_regex, rate, ok := pricing_parse_entry(e)
		if !ok {
			fmt.eprintln("bridge model pricing: skipping invalid entry", provider, model_regex)
			continue
		}
		anchored := strings.concatenate({"^(", model_regex, ")$"}, context.temp_allocator)
		re, err := regex.create(anchored, {.No_Capture}, allocator)
		if err != nil {
			fmt.eprintln("bridge model pricing: skipping entry with bad regex", model_regex, err)
			continue
		}
		append(&out.entries, Model_Pricing_Entry{
			provider = strings.clone(provider, allocator),
			model_regex = strings.clone(model_regex, allocator),
			rate = rate,
			re = re,
		})
	}
	return true
}

pricing_table_destroy :: proc(t: ^Model_Pricing_Table, allocator := context.allocator) {
	for e in t.entries {
		delete(e.provider, allocator); delete(e.model_regex, allocator)
		regex.destroy_regex(e.re, allocator)
	}
	delete(t.entries)
	t^ = {}
}

// pricing_table_lookup: first entry for provider whose regex matches model.
pricing_table_lookup :: proc(t: ^Model_Pricing_Table, provider, model: string) -> (Model_Rate, bool) {
	for e in t.entries {
		if e.provider != provider do continue
		if _, ok := regex.match_and_allocate_capture(e.re, model, context.temp_allocator); ok do return e.rate, true
	}
	return {}, false
}

bridge_model_pricing_overrides_path :: proc(allocator := context.allocator) -> string {
	paths := bridge_provider_paths_path()
	defer delete(paths)
	return strings.concatenate({paths[:strings.last_index_byte(paths, '/')], "/model_pricing_overrides.json"}, allocator)
}

@(private = "file")
pricing_load_locked :: proc() {
	alloc := pricing_allocator()
	if !bridge_pricing_shipped_loaded {
		bridge_pricing_shipped_loaded = true
		if !pricing_parse_table(BRIDGE_MODEL_PRICING_EMBEDDED, &bridge_pricing_shipped, allocator = alloc) {
			fmt.eprintln("bridge model pricing: shipped table unreadable; costs are unpriced")
		}
	}
	if !bridge_pricing_overrides_loaded {
		bridge_pricing_overrides_loaded = true
		path := bridge_model_pricing_overrides_path(context.temp_allocator)
		bytes, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil || len(bytes) > 1024 * 1024 do return
		if !pricing_parse_table(string(bytes), &bridge_pricing_overrides, BRIDGE_MODEL_PRICING_OVERRIDES_LIMIT, alloc) {
			fmt.eprintln("bridge model pricing: ignoring unreadable", path)
		}
	}
}

// bridge_model_pricing_reload_for_test drops the cached overrides so the next
// lookup re-reads them from disk (simulates a bridge restart).
bridge_model_pricing_reload_for_test :: proc() {
	sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
	if bridge_pricing_overrides_loaded do pricing_table_destroy(&bridge_pricing_overrides, pricing_allocator())
	bridge_pricing_overrides_loaded = false
}

// pricing_lookup: user override > shipped table. ok=false means unpriced.
pricing_lookup :: proc(provider, model: string) -> (rate: Model_Rate, ok: bool) {
	provider, model := strings.trim_space(provider), strings.trim_space(model)
	if provider == "" || model == "" do return {}, false
	sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
	pricing_load_locked()
	if rate, ok = pricing_table_lookup(&bridge_pricing_overrides, provider, model); ok do return
	return pricing_table_lookup(&bridge_pricing_shipped, provider, model)
}

// pricing_cost_with prices delta at rate, in USD micros (rounded). The 1-hour
// cache writes are a subset of cache_write; reasoning is inside output.
pricing_cost_with :: proc(rate: Model_Rate, delta: contracts.Usage_Channels) -> i64 {
	one_hour := clamp(delta.cache_write_1h, 0, max(delta.cache_write, 0))
	micros := f64(delta.input_uncached) * rate.input +
		f64(delta.cache_read) * rate.cache_read +
		f64(delta.cache_write - one_hour) * rate.cache_write_5m +
		f64(one_hour) * rate.cache_write_1h +
		f64(delta.output) * rate.output
	return i64(math.round(micros))
}

// pricing_cost estimates delta's cost for provider/model in USD micros.
// ok=false when the model has no rate (the cost is then 0 and unpriced).
pricing_cost :: proc(provider, model: string, delta: contracts.Usage_Channels) -> (micros: i64, ok: bool) {
	rate: Model_Rate
	rate, ok = pricing_lookup(provider, model)
	if !ok do return 0, false
	return pricing_cost_with(rate, delta), true
}
