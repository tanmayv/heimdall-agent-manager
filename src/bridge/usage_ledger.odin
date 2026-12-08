package main

// Usage_Ledger: the one place that turns provider Usage_Samples
// (src/contracts/usage.odin) into consumption totals and cost (chain "Token
// usage accuracy review vs t3code", REQ-USE-1/3/6). Adapters only parse; the
// ledger owns:
//   - Request dedup: Claude repeats a message's usage on every content block,
//     so per key the ledger keeps the max of each channel and counts only the
//     growth (max(new, seen) - seen). An empty key always counts. The seen map
//     is an LRU of USAGE_LEDGER_SEEN_LIMIT keys.
//   - Cumulative deltas: a running total (Codex thread usage) counts
//     cur - baseline[stream]. If any channel went backwards the counter was
//     reset, so the ledger counts `last` (the newest request) when the sample
//     has it, else nothing, and rebases. A stream marked with
//     usage_ledger_mark_resume takes its first sample as the baseline only, so
//     a resumed thread does not recount earlier usage.
//   - Cost: every counted delta is estimated with pricing_cost. A cost the
//     provider reports (Delta, or Cumulative against a per-stream baseline) is
//     tracked separately and, for that sample, wins over the estimate.
//     priced_all turns false once a non-empty delta had neither a rate nor a
//     reported cost.
//   - The run epoch: random per run, so the hub can tell a new run's totals
//     from a continued one. Persisted with the rest in
//     <bridge data>/usage/<instance_id>.json so a bridge restart mid-run loses
//     nothing.
// Occupancy samples never count as consumption. Sidechain (subagent) samples
// count like any other; keeping them out of context is the caller's job.
// A ledger is owned by one caller and is not locked.

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"

USAGE_LEDGER_SEEN_LIMIT :: 1024
USAGE_LEDGER_FILE_VERSION :: 1
USAGE_LEDGER_FILE_MAX :: 4 * 1024 * 1024

Usage_Cost_Source :: enum u8 {
	None,
	Estimate,
	Reported,
	Mixed,
}

usage_cost_source_name :: proc(source: Usage_Cost_Source) -> string {
	switch source {
	case .None:     return ""
	case .Estimate: return "estimate"
	case .Reported: return "reported"
	case .Mixed:    return "mixed"
	}
	return ""
}

Usage_Ledger_Seen :: struct {
	channels:    contracts.Usage_Channels,
	cost_micros: i64, // max reported Delta cost for the key
	tick:        u64,
}

Usage_Ledger :: struct {
	epoch:                string,
	totals:               contracts.Usage_Channels,
	requests:             i64,
	// Effective cost: per sample the reported cost when there is one, else the estimate.
	cost_micros:          i64,
	// Estimate over every counted delta, reported or not.
	cost_estimate_micros: i64,
	// Sum of provider-reported costs.
	cost_reported_micros: i64,
	estimated_any:        bool,
	reported_any:         bool,
	priced_all:           bool,
	seen:                 map[string]Usage_Ledger_Seen,
	tick:                 u64,
	baselines:            map[string]contracts.Usage_Channels,
	cost_baselines:       map[string]i64,
	resume_pending:       map[string]bool,
	// Transcript read positions (usage_transcript_cursor.odin). Persisted with
	// the totals so a bridge restart neither loses nor recounts a line; they
	// describe files, not the run, so usage_ledger_reset_run keeps them.
	cursors:              [dynamic]Usage_Transcript_Pos,
	allocator:            runtime.Allocator,
}

// What one apply added.
Usage_Ledger_Delta :: struct {
	channels:    contracts.Usage_Channels,
	cost_micros: i64,
	counted:     bool, // the sample added tokens or cost
	unpriced:    bool, // tokens with neither a rate nor a reported cost
}

@(private = "file")
usage_ledger_new_epoch :: proc(allocator: runtime.Allocator) -> string {
	raw: [8]byte
	crypto.rand_bytes(raw[:])
	return fmt.aprintf("%02x%02x%02x%02x%02x%02x%02x%02x", raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7], allocator = allocator)
}

// usage_ledger_init starts an empty ledger for a new run (fresh epoch).
usage_ledger_init :: proc(l: ^Usage_Ledger, allocator := context.allocator) {
	l^ = {}
	l.allocator = allocator
	l.priced_all = true
	l.seen = make(map[string]Usage_Ledger_Seen, allocator)
	l.baselines = make(map[string]contracts.Usage_Channels, allocator)
	l.cost_baselines = make(map[string]i64, allocator)
	l.resume_pending = make(map[string]bool, allocator)
	l.cursors = make([dynamic]Usage_Transcript_Pos, allocator)
	l.epoch = usage_ledger_new_epoch(allocator)
}

usage_ledger_destroy :: proc(l: ^Usage_Ledger) {
	alloc := l.allocator
	delete(l.epoch, alloc)
	for k in l.seen do delete(k, alloc)
	delete(l.seen)
	for k in l.baselines do delete(k, alloc)
	delete(l.baselines)
	for k in l.cost_baselines do delete(k, alloc)
	delete(l.cost_baselines)
	for k in l.resume_pending do delete(k, alloc)
	delete(l.resume_pending)
	for &c in l.cursors do usage_transcript_pos_destroy(&c, alloc)
	delete(l.cursors)
	l^ = {}
}

// usage_ledger_reset_run starts a new run (new epoch): totals, request count
// and cost go to zero. What was already counted stays known (Request dedup
// keys, Cumulative token and cost baselines, pending resumes, transcript
// cursors), so the new run counts only what happens from now on: a Codex
// thread's next running total adds its growth, not the whole thread, and a
// repeated content block of an already counted message adds nothing.
usage_ledger_reset_run :: proc(l: ^Usage_Ledger) {
	delete(l.epoch, l.allocator)
	l.epoch = usage_ledger_new_epoch(l.allocator)
	l.totals = {}
	l.requests = 0
	l.cost_micros, l.cost_estimate_micros, l.cost_reported_micros = 0, 0, 0
	l.estimated_any, l.reported_any = false, false
	l.priced_all = true
}

// usage_ledger_clone deep-copies src (allocator for every owned string/map).
usage_ledger_clone :: proc(src: Usage_Ledger, allocator := context.allocator) -> (out: Usage_Ledger) {
	usage_ledger_init(&out, allocator)
	delete(out.epoch, allocator)
	out.epoch = strings.clone(src.epoch, allocator)
	out.totals, out.requests = src.totals, src.requests
	out.cost_micros, out.cost_estimate_micros, out.cost_reported_micros = src.cost_micros, src.cost_estimate_micros, src.cost_reported_micros
	out.estimated_any, out.reported_any, out.priced_all = src.estimated_any, src.reported_any, src.priced_all
	out.tick = src.tick
	for k, v in src.seen do out.seen[strings.clone(k, allocator)] = v
	for k, v in src.baselines do out.baselines[strings.clone(k, allocator)] = v
	for k, v in src.cost_baselines do out.cost_baselines[strings.clone(k, allocator)] = v
	for k in src.resume_pending do out.resume_pending[strings.clone(k, allocator)] = true
	for c in src.cursors do append(&out.cursors, usage_transcript_pos_clone(c, allocator))
	return
}

// usage_ledger_prime records s as already counted without adding anything:
// a Request key is marked seen (per-channel max), a Cumulative stream's token
// and cost baselines move to the sample. Used for transcript history that a
// resumed session replays (usage_transcript_cursor.odin).
usage_ledger_prime :: proc(l: ^Usage_Ledger, s: contracts.Usage_Sample) {
	switch s.kind {
	case .Occupancy:
	case .Request:
		if s.key == "" do return
		entry, _ := seen_touch(l, s.key)
		entry.channels = channels_max(entry.channels, channels_clamp(s.channels))
		if s.cost_kind == .Delta do entry.cost_micros = max(entry.cost_micros, s.cost_micros)
	case .Cumulative:
		_ = stream_take_resume(l, s.stream)
		set_baseline(l, s.stream, channels_clamp(s.channels))
		if s.cost_kind == .Cumulative do set_cost_baseline(l, s.stream, max(s.cost_micros, 0))
	}
}

// usage_ledger_has_usage reports whether the ledger counted anything this run.
usage_ledger_has_usage :: proc(l: Usage_Ledger) -> bool {
	return l.requests > 0 || !contracts.usage_channels_is_zero(l.totals) || l.cost_micros > 0
}

// usage_ledger_mark_resume flags stream as resumed: its first sample after
// this only sets the baseline. A stream that already has a baseline is
// unaffected.
usage_ledger_mark_resume :: proc(l: ^Usage_Ledger, stream: string) {
	if stream in l.baselines || stream in l.cost_baselines || stream in l.resume_pending do return
	l.resume_pending[strings.clone(stream, l.allocator)] = true
}

usage_ledger_cost_source :: proc(l: ^Usage_Ledger) -> Usage_Cost_Source {
	switch {
	case l.reported_any && l.estimated_any: return .Mixed
	case l.reported_any:                    return .Reported
	case l.estimated_any:                   return .Estimate
	}
	return .None
}

@(private = "file")
channels_max :: proc(a, b: contracts.Usage_Channels) -> contracts.Usage_Channels {
	return {
		input_uncached = max(a.input_uncached, b.input_uncached),
		cache_read     = max(a.cache_read, b.cache_read),
		cache_write    = max(a.cache_write, b.cache_write),
		cache_write_1h = max(a.cache_write_1h, b.cache_write_1h),
		output         = max(a.output, b.output),
		reasoning      = max(a.reasoning, b.reasoning),
	}
}

@(private = "file")
channels_sub :: proc(a, b: contracts.Usage_Channels) -> contracts.Usage_Channels {
	return {
		input_uncached = a.input_uncached - b.input_uncached,
		cache_read     = a.cache_read - b.cache_read,
		cache_write    = a.cache_write - b.cache_write,
		cache_write_1h = a.cache_write_1h - b.cache_write_1h,
		output         = a.output - b.output,
		reasoning      = a.reasoning - b.reasoning,
	}
}

@(private = "file")
channels_any_below :: proc(cur, base: contracts.Usage_Channels) -> bool {
	return cur.input_uncached < base.input_uncached || cur.cache_read < base.cache_read ||
		cur.cache_write < base.cache_write || cur.cache_write_1h < base.cache_write_1h ||
		cur.output < base.output || cur.reasoning < base.reasoning
}

// Negative counters from a malformed report count as zero.
@(private = "file")
channels_clamp :: proc(c: contracts.Usage_Channels) -> contracts.Usage_Channels {
	return channels_max(c, {})
}

// seen_touch returns the key's entry, inserting (and evicting the least
// recently used key past the limit) when new.
@(private = "file")
seen_touch :: proc(l: ^Usage_Ledger, key: string) -> (entry: ^Usage_Ledger_Seen, is_new: bool) {
	l.tick += 1
	if e, ok := &l.seen[key]; ok {
		e.tick = l.tick
		return e, false
	}
	for len(l.seen) >= USAGE_LEDGER_SEEN_LIMIT {
		oldest_key: string
		oldest_tick := max(u64)
		for k, v in l.seen do if v.tick < oldest_tick { oldest_key, oldest_tick = k, v.tick }
		delete_key(&l.seen, oldest_key)
		delete(oldest_key, l.allocator)
	}
	k := strings.clone(key, l.allocator)
	l.seen[k] = Usage_Ledger_Seen{tick = l.tick}
	return &l.seen[k], true
}

// stream_take_resume consumes a pending resume flag: true means this first
// sample of the stream is the baseline only.
@(private = "file")
stream_take_resume :: proc(l: ^Usage_Ledger, stream: string) -> bool {
	if !(stream in l.resume_pending) do return false
	k, _ := delete_key(&l.resume_pending, stream)
	delete(k, l.allocator)
	return true
}

@(private = "file")
set_baseline :: proc(l: ^Usage_Ledger, stream: string, cur: contracts.Usage_Channels) {
	if e, ok := &l.baselines[stream]; ok { e^ = cur; return }
	l.baselines[strings.clone(stream, l.allocator)] = cur
}

@(private = "file")
set_cost_baseline :: proc(l: ^Usage_Ledger, stream: string, cur: i64) {
	if e, ok := &l.cost_baselines[stream]; ok { e^ = cur; return }
	l.cost_baselines[strings.clone(stream, l.allocator)] = cur
}

// usage_ledger_apply counts one sample. provider + sample.model select the
// price. Returns what the sample added.
usage_ledger_apply :: proc(l: ^Usage_Ledger, provider: string, s: contracts.Usage_Sample) -> (d: Usage_Ledger_Delta) {
	if s.kind == .Occupancy do return

	cur := channels_clamp(s.channels)
	resume := false
	if s.kind == .Cumulative || s.cost_kind == .Cumulative {
		_, has_tokens := l.baselines[s.stream]
		_, has_cost := l.cost_baselines[s.stream]
		if !has_tokens && !has_cost do resume = stream_take_resume(l, s.stream)
	}

	// Tokens.
	new_request := false
	switch s.kind {
	case .Occupancy:
	case .Request:
		if s.key == "" {
			d.channels = cur
			new_request = true
		} else {
			entry, is_new := seen_touch(l, s.key)
			merged := channels_max(entry.channels, cur)
			d.channels = channels_sub(merged, entry.channels)
			entry.channels = merged
			new_request = is_new
		}
	case .Cumulative:
		base, has := l.baselines[s.stream]
		switch {
		case resume:
		case !has:
			d.channels = cur
		case channels_any_below(cur, base):
			if s.has_last do d.channels = channels_clamp(s.last)
		case:
			d.channels = channels_sub(cur, base)
		}
		set_baseline(l, s.stream, cur)
		new_request = !contracts.usage_channels_is_zero(d.channels)
	}

	// Provider-reported cost.
	reported: i64
	has_reported := false
	switch s.cost_kind {
	case .None:
	case .Delta:
		cost := max(s.cost_micros, 0)
		if resume {
			has_reported = true // the resume baseline recounts nothing
		} else if s.kind == .Request && s.key != "" {
			entry := &l.seen[s.key]
			reported = max(cost - entry.cost_micros, 0)
			entry.cost_micros = max(entry.cost_micros, cost)
		} else {
			reported = cost
		}
		has_reported = true
	case .Cumulative:
		cost := max(s.cost_micros, 0)
		base, has := l.cost_baselines[s.stream]
		switch {
		case resume:
			has_reported = true // baseline only; nothing to add
		case !has:
			reported, has_reported = cost, true
		case cost >= base:
			reported, has_reported = cost - base, true
		}
		// A counter that went backwards has no `last`: fall back to the estimate.
		set_cost_baseline(l, s.stream, cost)
	}

	// Estimate.
	estimate: i64
	priced := false
	if !contracts.usage_channels_is_zero(d.channels) {
		estimate, priced = pricing_cost(provider, s.model, d.channels)
		if priced {
			l.cost_estimate_micros += estimate
			l.estimated_any = l.estimated_any || !has_reported
		}
		if !priced && !has_reported {
			l.priced_all = false
			d.unpriced = true
		}
	}

	if has_reported {
		d.cost_micros = reported
		l.cost_reported_micros += reported
		l.reported_any = true
	} else {
		d.cost_micros = estimate
	}
	l.cost_micros += d.cost_micros
	l.totals = contracts.usage_channels_add(l.totals, d.channels)
	if new_request do l.requests += 1
	d.counted = !contracts.usage_channels_is_zero(d.channels) || d.cost_micros != 0
	return
}

// --- persistence ------------------------------------------------------------

Usage_Ledger_File_Seen :: struct {
	key:         string `json:"key"`,
	channels:    contracts.Usage_Channels `json:"channels"`,
	cost_micros: i64 `json:"cost_micros"`,
}

Usage_Ledger_File_Baseline :: struct {
	stream:   string `json:"stream"`,
	channels: contracts.Usage_Channels `json:"channels"`,
}

Usage_Ledger_File_Cost_Baseline :: struct {
	stream:      string `json:"stream"`,
	cost_micros: i64 `json:"cost_micros"`,
}

Usage_Ledger_File :: struct {
	version:              int `json:"version"`,
	epoch:                string `json:"epoch"`,
	totals:               contracts.Usage_Channels `json:"totals"`,
	requests:             i64 `json:"requests"`,
	cost_micros:          i64 `json:"cost_micros"`,
	cost_estimate_micros: i64 `json:"cost_estimate_micros"`,
	cost_reported_micros: i64 `json:"cost_reported_micros"`,
	estimated_any:        bool `json:"estimated_any"`,
	reported_any:         bool `json:"reported_any"`,
	priced_all:           bool `json:"priced_all"`,
	// Oldest first, so a reload keeps the LRU order.
	seen:                 []Usage_Ledger_File_Seen `json:"seen"`,
	baselines:            []Usage_Ledger_File_Baseline `json:"baselines"`,
	cost_baselines:       []Usage_Ledger_File_Cost_Baseline `json:"cost_baselines"`,
	resume_pending:       []string `json:"resume_pending"`,
	cursors:              []Usage_Transcript_Pos `json:"cursors"`,
}

// usage_ledger_instance_id_valid keeps the id a single safe path component.
usage_ledger_instance_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 || id[0] == '.' do return false
	for ch in id {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-', '.':
		case: return false
		}
	}
	return true
}

// usage_ledger_path is <bridge data>/usage/<instance_id>.json, beside
// context_window_overrides.json. "" for an unsafe id.
usage_ledger_path :: proc(instance_id: string, allocator := context.allocator) -> string {
	if !usage_ledger_instance_id_valid(instance_id) do return ""
	paths := bridge_provider_paths_path()
	defer delete(paths)
	return strings.concatenate({paths[:strings.last_index_byte(paths, '/')], "/usage/", instance_id, ".json"}, allocator)
}

// usage_ledger_save writes the ledger atomically (owner-only directory).
usage_ledger_save :: proc(l: ^Usage_Ledger, instance_id: string) -> bool {
	bytes, ok := usage_ledger_marshal(l, context.temp_allocator)
	return ok && usage_ledger_write(instance_id, bytes)
}

// usage_ledger_write stores bytes from usage_ledger_marshal for instance_id.
// Split from the marshal so a caller can serialize under its lock and do the
// file I/O after releasing it.
usage_ledger_write :: proc(instance_id: string, bytes: []byte) -> bool {
	path := usage_ledger_path(instance_id, context.temp_allocator)
	if path == "" do return false
	return bridge_retry_atomic_write(path, bytes)
}

// usage_ledger_marshal serializes the ledger file (allocator owns the bytes).
usage_ledger_marshal :: proc(l: ^Usage_Ledger, allocator := context.allocator) -> (bytes: []byte, ok: bool) {
	f := Usage_Ledger_File{
		version = USAGE_LEDGER_FILE_VERSION,
		epoch = l.epoch,
		totals = l.totals,
		requests = l.requests,
		cost_micros = l.cost_micros,
		cost_estimate_micros = l.cost_estimate_micros,
		cost_reported_micros = l.cost_reported_micros,
		estimated_any = l.estimated_any,
		reported_any = l.reported_any,
		priced_all = l.priced_all,
	}
	Ordered :: struct { key: string, v: Usage_Ledger_Seen }
	ordered := make([dynamic]Ordered, 0, len(l.seen), context.temp_allocator)
	for k, v in l.seen do append(&ordered, Ordered{k, v})
	slice.sort_by(ordered[:], proc(a, b: Ordered) -> bool { return a.v.tick < b.v.tick })
	seen := make([]Usage_Ledger_File_Seen, len(ordered), context.temp_allocator)
	for o, i in ordered do seen[i] = {o.key, o.v.channels, o.v.cost_micros}
	f.seen = seen
	baselines := make([dynamic]Usage_Ledger_File_Baseline, 0, len(l.baselines), context.temp_allocator)
	for k, v in l.baselines do append(&baselines, Usage_Ledger_File_Baseline{k, v})
	f.baselines = baselines[:]
	cost_baselines := make([dynamic]Usage_Ledger_File_Cost_Baseline, 0, len(l.cost_baselines), context.temp_allocator)
	for k, v in l.cost_baselines do append(&cost_baselines, Usage_Ledger_File_Cost_Baseline{k, v})
	f.cost_baselines = cost_baselines[:]
	pending := make([dynamic]string, 0, len(l.resume_pending), context.temp_allocator)
	for k in l.resume_pending do append(&pending, k)
	f.resume_pending = pending[:]
	f.cursors = l.cursors[:]
	out, err := json.marshal(f, {}, allocator)
	if err != nil do return nil, false
	return out, true
}

// usage_ledger_load replaces l with the persisted ledger for instance_id
// (keeping its epoch: the run continues). Returns false, leaving l untouched,
// when there is no file or it is unreadable or from another version.
usage_ledger_load :: proc(l: ^Usage_Ledger, instance_id: string, allocator := context.allocator) -> bool {
	path := usage_ledger_path(instance_id, context.temp_allocator)
	if path == "" do return false
	bytes, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil || len(bytes) > USAGE_LEDGER_FILE_MAX do return false
	f: Usage_Ledger_File
	if json.unmarshal(bytes, &f, allocator = context.temp_allocator) != nil {
		fmt.eprintln("bridge usage ledger: ignoring unreadable", path)
		return false
	}
	if f.version != USAGE_LEDGER_FILE_VERSION || f.epoch == "" do return false
	fresh: Usage_Ledger
	usage_ledger_init(&fresh, allocator)
	delete(fresh.epoch, allocator)
	fresh.epoch = strings.clone(f.epoch, allocator)
	fresh.totals = f.totals
	fresh.requests = f.requests
	fresh.cost_micros = f.cost_micros
	fresh.cost_estimate_micros = f.cost_estimate_micros
	fresh.cost_reported_micros = f.cost_reported_micros
	fresh.estimated_any = f.estimated_any
	fresh.reported_any = f.reported_any
	fresh.priced_all = f.priced_all
	// Keep the newest entries if a hand-edited file exceeds the limit.
	start := max(len(f.seen) - USAGE_LEDGER_SEEN_LIMIT, 0)
	for e in f.seen[start:] {
		if e.key == "" || e.key in fresh.seen do continue
		fresh.tick += 1
		fresh.seen[strings.clone(e.key, allocator)] = {e.channels, e.cost_micros, fresh.tick}
	}
	for b in f.baselines do if !(b.stream in fresh.baselines) do fresh.baselines[strings.clone(b.stream, allocator)] = b.channels
	for b in f.cost_baselines do if !(b.stream in fresh.cost_baselines) do fresh.cost_baselines[strings.clone(b.stream, allocator)] = b.cost_micros
	for s in f.resume_pending do if !(s in fresh.resume_pending) do fresh.resume_pending[strings.clone(s, allocator)] = true
	for c in f.cursors {
		if c.path == "" || len(fresh.cursors) >= USAGE_TRANSCRIPT_CURSORS_MAX do continue
		append(&fresh.cursors, usage_transcript_pos_clone(c, allocator))
	}
	usage_ledger_destroy(l)
	l^ = fresh
	return true
}

// usage_ledger_remove deletes the persisted ledger (the run is over).
usage_ledger_remove :: proc(instance_id: string) {
	path := usage_ledger_path(instance_id, context.temp_allocator)
	if path != "" do _ = os.remove(path)
}
