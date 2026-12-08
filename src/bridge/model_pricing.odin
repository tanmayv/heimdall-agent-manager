package main

// Model pricing for the usage ledger's cost estimate (chain "Token usage
// accuracy review vs t3code", REQ-USE-6; user decision B). Every source uses
// LiteLLM's model_prices_and_context_window.json schema, so one loader reads
// all three layers, first hit wins:
//   1. a hand-edited user override file, <bridge data>/model_pricing_overrides.json;
//   2. when [bridge] model_pricing_refresh_enabled = true (default off): the
//      LiteLLM file, refreshed at most every 24 h into
//      <bridge data>/model_pricing_cache.json by a background thread. Ingestion
//      never waits for it; a failed refresh keeps the last good cache, or the
//      bundled snapshot when there is none;
//   3. the bundled snapshot shipped in the binary (model_pricing.json, trimmed
//      from LiteLLM by scripts/model-pricing-snapshot.py).
//
// Lookup follows t3code (apps/server/src/usage/usagePricing.ts): names are
// trimmed and lower-cased, a bracketed variant (`[1m]`) prices at the base
// tier, bare family aliases (`opus`, `default`) and synthetic messages stay
// unpriced, and a provider prefix is stripped (`anthropic/claude-x` falls back
// to `claude-x`). Each table also gets bare-name aliases for its prefixed
// entries; a first-party prefix (anthropic/, openai/, ...) beats a cloud or
// reseller, and two same-rank entries that disagree leave the alias unpriced.
//
// LiteLLM rates are USD per token; the bridge keeps them per million tokens,
// which is exactly USD micros per token, so cost_micros = sum(tokens * rate).
// A missing cache rate falls back to input, a missing 1-hour write to the
// 5-minute write. v1 has no long-context or fast-mode tiers.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

BRIDGE_MODEL_PRICING_EMBEDDED :: #load("model_pricing.json", string)
BRIDGE_MODEL_PRICING_LITELLM_URL :: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
BRIDGE_MODEL_PRICING_REFRESH_INTERVAL :: 24 * time.Hour
// A failed refresh is retried no sooner than this.
BRIDGE_MODEL_PRICING_RETRY_INTERVAL :: time.Hour
// The LiteLLM file is ~5 MiB today.
BRIDGE_MODEL_PRICING_FETCH_MAX :: 64 * 1024 * 1024
BRIDGE_MODEL_PRICING_OVERRIDES_MAX :: 1024 * 1024
// Sanity cap (USD per Mtok) so a typo cannot price one request at millions.
BRIDGE_MODEL_PRICING_RATE_MAX :: 10_000.0

Model_Rate :: struct {
	input, output, cache_read, cache_write_5m, cache_write_1h: f64,
}

// Normalized model name (and bare-name alias) -> rate.
Model_Pricing_Table :: struct {
	rates: map[string]Model_Rate,
}

// Fetches url's body (allocator). Tests replace bridge_pricing_fetch.
Model_Pricing_Fetch :: #type proc(url: string, allocator: runtime.Allocator) -> (body: []byte, ok: bool)

// LiteLLM's prefixes for the model makers' own APIs (t3code's list).
@(private = "file")
PRICING_FIRST_PARTY :: [?]string{"anthropic", "deepseek", "gemini", "meta", "mistral", "openai", "xai"}

// Synthetic messages are unbilled; bare family names are ambiguous.
@(private = "file")
PRICING_UNPRICEABLE :: [?]string{"<synthetic>", "synthetic", "opus", "sonnet", "haiku", "fable", "default"}

// One mutex guards every table and the refresh state. It never nests with
// another bridge lock.
bridge_pricing_mu: sync.Mutex
bridge_pricing_bundled: Model_Pricing_Table
bridge_pricing_bundled_loaded: bool
bridge_pricing_overrides: Model_Pricing_Table
bridge_pricing_overrides_loaded: bool
bridge_pricing_cache: Model_Pricing_Table
bridge_pricing_cache_loaded: bool
bridge_pricing_refresh_running: bool
bridge_pricing_next_check: time.Time
bridge_pricing_fetch: Model_Pricing_Fetch = pricing_http_fetch

@(private = "file")
pricing_allocator :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// pricing_per_token reads a LiteLLM per-token rate as USD per Mtok.
@(private = "file")
pricing_per_token :: proc(obj: json.Object, key: string) -> (per_mtok: f64, present, valid: bool) {
	raw, ok := obj[key]
	if !ok do return 0, false, true
	value: f64
	#partial switch v in raw {
	case json.Float:   value = f64(v)
	case json.Integer: value = f64(v)
	case json.Null:    return 0, false, true
	case:              return 0, true, false
	}
	per_mtok = value * 1_000_000
	if math.is_nan(per_mtok) || math.is_inf(per_mtok) || per_mtok < 0 || per_mtok > BRIDGE_MODEL_PRICING_RATE_MAX do return 0, true, false
	return per_mtok, true, true
}

// pricing_entry_rate reads one LiteLLM entry. ok=false when input or output is
// missing or any rate is malformed (an understated cost is worse than none).
@(private = "file")
pricing_entry_rate :: proc(value: json.Value) -> (rate: Model_Rate, ok: bool) {
	obj, is_obj := value.(json.Object)
	if !is_obj do return
	in_p, out_p, cr_p, cw_p, cw1_p: bool
	valid: [5]bool
	rate.input, in_p, valid[0] = pricing_per_token(obj, "input_cost_per_token")
	rate.output, out_p, valid[1] = pricing_per_token(obj, "output_cost_per_token")
	rate.cache_read, cr_p, valid[2] = pricing_per_token(obj, "cache_read_input_token_cost")
	rate.cache_write_5m, cw_p, valid[3] = pricing_per_token(obj, "cache_creation_input_token_cost")
	rate.cache_write_1h, cw1_p, valid[4] = pricing_per_token(obj, "cache_creation_input_token_cost_above_1hr")
	for v in valid do if !v do return
	if !in_p || !out_p do return
	if !cr_p do rate.cache_read = rate.input
	if !cw_p do rate.cache_write_5m = rate.input
	if !cw1_p do rate.cache_write_1h = rate.cache_write_5m
	return rate, true
}

@(private = "file")
pricing_normalize :: proc(name: string, allocator: runtime.Allocator) -> string {
	return strings.to_lower(strings.trim_space(name), allocator)
}

@(private = "file")
pricing_first_party :: proc(prefix: string) -> bool {
	for p in PRICING_FIRST_PARTY do if p == prefix do return true
	return false
}

// pricing_parse_table parses a LiteLLM-format document into out (allocator:
// out's owner). Entries without usable rates are skipped. Returns false only
// when the document itself is not a JSON object.
pricing_parse_table :: proc(text: string, out: ^Model_Pricing_Table, allocator := context.allocator) -> bool {
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return false
	defer vm.arena_destroy(&arena)
	scratch := vm.arena_allocator(&arena)
	root, perr := json.parse_string(text, json.DEFAULT_SPECIFICATION, true, scratch)
	if perr != .None do return false
	doc, is_obj := root.(json.Object)
	if !is_obj do return false
	out.rates = make(map[string]Model_Rate, allocator)
	for name, value in doc {
		rate, ok := pricing_entry_rate(value)
		if !ok do continue
		key := pricing_normalize(name, scratch)
		if key == "" || key in out.rates do continue
		out.rates[strings.clone(key, allocator)] = rate
	}

	// Bare-name aliases for prefixed (and Bedrock "anthropic.") entries.
	Alias :: struct { rate: Model_Rate, first_party, conflict: bool }
	aliases := make(map[string]Alias, scratch)
	for key, rate in out.rates {
		slash := strings.last_index_byte(key, '/')
		alias := key[slash + 1:] if slash >= 0 else strings.trim_prefix(key, "anthropic.")
		if alias == "" || alias == key || alias in out.rates do continue
		first_party := slash >= 0 && pricing_first_party(key[:strings.index_byte(key, '/')])
		held, seen := aliases[alias]
		switch {
		case !seen, first_party && !held.first_party:
			aliases[alias] = {rate, first_party, false}
		case first_party == held.first_party && held.rate != rate:
			aliases[alias] = {held.rate, first_party, true}
		}
	}
	for alias, a in aliases do if !a.conflict do out.rates[strings.clone(alias, allocator)] = a.rate
	return true
}

pricing_table_destroy :: proc(t: ^Model_Pricing_Table, allocator := context.allocator) {
	for k in t.rates do delete(k, allocator)
	delete(t.rates)
	t^ = {}
}

// pricing_table_lookup resolves model in one table (rules in the file header).
pricing_table_lookup :: proc(t: ^Model_Pricing_Table, model: string) -> (Model_Rate, bool) {
	key := pricing_normalize(model, context.temp_allocator)
	if bracket := strings.index_byte(key, '['); bracket >= 0 do key = key[:bracket]
	bare := key[strings.last_index_byte(key, '/') + 1:]
	if bare == "" do return {}, false
	for u in PRICING_UNPRICEABLE do if bare == u do return {}, false
	if rate, ok := t.rates[key]; ok do return rate, true
	if bare != key {
		if rate, ok := t.rates[bare]; ok do return rate, true
	}
	return {}, false
}

@(private = "file")
pricing_data_path :: proc(name: string, allocator := context.allocator) -> string {
	paths := bridge_provider_paths_path()
	defer delete(paths)
	return strings.concatenate({paths[:strings.last_index_byte(paths, '/')], "/", name}, allocator)
}

bridge_model_pricing_overrides_path :: proc(allocator := context.allocator) -> string {
	return pricing_data_path("model_pricing_overrides.json", allocator)
}

bridge_model_pricing_cache_path :: proc(allocator := context.allocator) -> string {
	return pricing_data_path("model_pricing_cache.json", allocator)
}

// pricing_read_table loads a table from a file; false when absent or unusable.
@(private = "file")
pricing_read_table :: proc(path: string, limit: int, out: ^Model_Pricing_Table) -> bool {
	bytes, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(bytes) > limit do return false
	if !pricing_parse_table(string(bytes), out, pricing_allocator()) {
		fmt.eprintln("bridge model pricing: ignoring unreadable", path)
		return false
	}
	return true
}

@(private = "file")
pricing_load_locked :: proc() {
	if !bridge_pricing_bundled_loaded {
		bridge_pricing_bundled_loaded = true
		if !pricing_parse_table(BRIDGE_MODEL_PRICING_EMBEDDED, &bridge_pricing_bundled, pricing_allocator()) {
			fmt.eprintln("bridge model pricing: bundled snapshot unreadable; costs are unpriced")
		}
	}
	if !bridge_pricing_overrides_loaded {
		bridge_pricing_overrides_loaded = true
		_ = pricing_read_table(bridge_model_pricing_overrides_path(context.temp_allocator), BRIDGE_MODEL_PRICING_OVERRIDES_MAX, &bridge_pricing_overrides)
	}
	if !bridge_pricing_cache_loaded && bridge_config.model_pricing_refresh_enabled {
		bridge_pricing_cache_loaded = true
		_ = pricing_read_table(bridge_model_pricing_cache_path(context.temp_allocator), BRIDGE_MODEL_PRICING_FETCH_MAX, &bridge_pricing_cache)
	}
}

// bridge_model_pricing_reload_for_test drops the override and cache tables
// and the refresh schedule (simulates a bridge restart).
bridge_model_pricing_reload_for_test :: proc() {
	sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
	pricing_table_destroy(&bridge_pricing_overrides, pricing_allocator())
	pricing_table_destroy(&bridge_pricing_cache, pricing_allocator())
	bridge_pricing_overrides_loaded = false
	bridge_pricing_cache_loaded = false
	bridge_pricing_next_check = {}
}

// pricing_lookup: user override > refreshed cache (when enabled) > bundled.
// ok=false means unpriced. May start a background refresh; never waits for one.
// provider is accepted for the cost contract; LiteLLM names are global.
pricing_lookup :: proc(provider, model: string) -> (rate: Model_Rate, ok: bool) {
	_ = provider
	if strings.trim_space(model) == "" do return {}, false
	{
		sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
		pricing_load_locked()
		rate, ok = pricing_table_lookup(&bridge_pricing_overrides, model)
		if !ok && bridge_config.model_pricing_refresh_enabled do rate, ok = pricing_table_lookup(&bridge_pricing_cache, model)
		if !ok do rate, ok = pricing_table_lookup(&bridge_pricing_bundled, model)
	}
	pricing_refresh_maybe_start()
	return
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

// --- optional 24 h LiteLLM refresh ----------------------------------------

pricing_http_fetch :: proc(url: string, allocator: runtime.Allocator) -> (body: []byte, ok: bool) {
	u, uerr := httpc.parse_url(url)
	if uerr != .None do return nil, false
	req := httpc.Request{
		method = .GET, url = u, timeout_ms = 120_000, connect_timeout_ms = 15_000,
		max_redirects = 3, max_response_bytes = BRIDGE_MODEL_PRICING_FETCH_MAX,
		headers = {httpc.user_agent("ham-bridge")},
	}
	resp, err := httpc.send(req, allocator)
	if err != .None || resp.status != 200 do return nil, false
	return resp.body, true
}

// pricing_refresh_run fetches the LiteLLM file once, validates it with the
// same loader, stores it as the cache and swaps it in. On any failure the
// current tables stay as they are. Returns true when a new table is in use.
pricing_refresh_run :: proc(fetch: Model_Pricing_Fetch) -> bool {
	body, ok := fetch(BRIDGE_MODEL_PRICING_LITELLM_URL, context.temp_allocator)
	if !ok || len(body) == 0 || len(body) > BRIDGE_MODEL_PRICING_FETCH_MAX {
		fmt.eprintln("bridge model pricing: refresh failed; keeping the current table")
		return false
	}
	fresh: Model_Pricing_Table
	if !pricing_parse_table(string(body), &fresh, pricing_allocator()) || len(fresh.rates) == 0 {
		pricing_table_destroy(&fresh, pricing_allocator())
		fmt.eprintln("bridge model pricing: refreshed file unusable; keeping the current table")
		return false
	}
	if !bridge_retry_atomic_write(bridge_model_pricing_cache_path(context.temp_allocator), body) {
		fmt.eprintln("bridge model pricing: could not store the refreshed cache; using it for this run")
	}
	sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
	pricing_table_destroy(&bridge_pricing_cache, pricing_allocator())
	bridge_pricing_cache = fresh
	bridge_pricing_cache_loaded = true
	bridge_pricing_next_check = time.time_add(time.now(), BRIDGE_MODEL_PRICING_REFRESH_INTERVAL)
	return true
}

// pricing_refresh_due decides (under the lock) whether to refresh now: the
// setting is on, none is running, the retry window has passed and the cache
// is missing or older than 24 h. Claims the run when it says yes.
pricing_refresh_due :: proc(now: time.Time) -> bool {
	if !bridge_config.model_pricing_refresh_enabled do return false
	sync.mutex_lock(&bridge_pricing_mu); defer sync.mutex_unlock(&bridge_pricing_mu)
	if bridge_pricing_refresh_running || time.diff(now, bridge_pricing_next_check) > 0 do return false
	if info, err := os.stat(bridge_model_pricing_cache_path(context.temp_allocator), context.temp_allocator); err == nil {
		fresh_until := time.time_add(info.modification_time, BRIDGE_MODEL_PRICING_REFRESH_INTERVAL)
		if time.diff(now, fresh_until) > 0 {
			bridge_pricing_next_check = fresh_until
			return false
		}
	}
	bridge_pricing_refresh_running = true
	bridge_pricing_next_check = time.time_add(now, BRIDGE_MODEL_PRICING_RETRY_INTERVAL)
	return true
}

@(private = "file")
pricing_refresh_maybe_start :: proc() {
	if !pricing_refresh_due(time.now()) do return
	thread.run(proc() {
		defer free_all(context.temp_allocator)
		_ = pricing_refresh_run(bridge_pricing_fetch)
		sync.mutex_lock(&bridge_pricing_mu)
		bridge_pricing_refresh_running = false
		sync.mutex_unlock(&bridge_pricing_mu)
	})
}
