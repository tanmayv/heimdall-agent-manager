package main

// Per-instance consumption ledger wiring (chain "Token usage accuracy review
// vs t3code", REQ-USE-3/4/5): feeds Usage_Samples into the instance's
// Usage_Ledger (Bridge_Ext_Token_Usage.ledger) from
//   - the bridge's own incremental transcript cursors (PTY runtimes with
//     hooks: Claude, Codex), advanced on ingest of an event carrying
//     transcript_path, and
//   - ACP runtimes' protocol usage (bridge_ext_usage_samples_observe).
// File I/O (transcript reads, ledger load and save) never happens under
// bridge_ext_mutex: a per-instance usage_inflight flag keeps one cursor pass
// per instance at a time, and a bridge-wide sequence keeps an older serialization from
// overwriting a newer one.

import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"

bridge_usage_persist_mutex: sync.Mutex
// instance id -> newest serialization sequence written (heap allocated keys).
bridge_usage_persist_seq: map[string]u64
// Bridge-wide serialization sequence, taken under bridge_ext_mutex, so the
// order of sequence numbers is the order of ledger states even when an
// instance's state is recreated (a test's simulated restart).
bridge_usage_marshal_seq: u64

// bridge_ext_usage_persist writes a ledger serialization unless a newer one
// was already written. bytes come from usage_ledger_marshal; call it after
// releasing bridge_ext_mutex.
bridge_ext_usage_persist :: proc(instance_id: string, bytes: []byte, seq: u64) {
	if len(bytes) == 0 do return
	sync.mutex_lock(&bridge_usage_persist_mutex)
	defer sync.mutex_unlock(&bridge_usage_persist_mutex)
	if prev, ok := bridge_usage_persist_seq[instance_id]; ok && prev >= seq do return
	if !usage_ledger_write(instance_id, bytes) do return
	if e, ok := &bridge_usage_persist_seq[instance_id]; ok {
		e^ = seq
	} else {
		bridge_usage_persist_seq[strings.clone(instance_id, bridge_ext_heap())] = seq
	}
}

// bridge_ext_usage_marshal_locked serializes s's ledger (temp allocator) with
// the next bridge-wide sequence number. Caller holds bridge_ext_mutex.
@(private = "file")
bridge_ext_usage_marshal_locked :: proc(u: ^Bridge_Ext_Token_Usage) -> (bytes: []byte, seq: u64) {
	if !u.ledger_ready do return nil, 0
	b, ok := usage_ledger_marshal(&u.ledger, context.temp_allocator)
	if !ok do return nil, 0
	bridge_usage_marshal_seq += 1
	return b, bridge_usage_marshal_seq
}

// bridge_ext_usage_ledger_load installs the persisted ledger of instance_id
// (a bridge restart mid-run) the first time the instance needs one; with no
// file the ledger starts empty on first use. The read happens unlocked.
bridge_ext_usage_ledger_load :: proc(instance_id: string) {
	context.allocator = bridge_ext_heap()
	{
		sync.mutex_lock(&bridge_ext_mutex)
		ready := false
		for s in bridge_ext_states {
			if s.agent_instance_id == instance_id { ready = s.token_usage.ledger_ready; break }
		}
		sync.mutex_unlock(&bridge_ext_mutex)
		if ready do return
	}
	loaded: Usage_Ledger
	if !usage_ledger_load(&loaded, instance_id) do return
	sync.mutex_lock(&bridge_ext_mutex)
	s := bridge_ext_state_get_locked(instance_id)
	if s != nil && !s.token_usage.ledger_ready {
		s.token_usage.ledger = loaded
		s.token_usage.ledger_ready = true
	} else {
		usage_ledger_destroy(&loaded)
	}
	sync.mutex_unlock(&bridge_ext_mutex)
}

// Cursor work taken out of the lock for one pass.
@(private = "file")
Bridge_Usage_Cursor_Job :: struct {
	pos:    Usage_Transcript_Pos, // temp-allocated working copy
	result: Usage_Cursor_Result,
}

@(private = "file")
bridge_usage_cursor_find :: proc(l: ^Usage_Ledger, path: string, sidechain: bool) -> int {
	for c, i in l.cursors do if c.path == path && c.sidechain == sidechain do return i
	return -1
}

// bridge_usage_cursor_register records the transcripts named by ev in the
// ledger's cursor list. A new main transcript retires the previous one (it is
// read to its end, then dropped). resume: the session replays its history,
// so what the file holds when first opened is primed, not counted.
@(private = "file")
bridge_usage_cursor_register :: proc(l: ^Usage_Ledger, ev: contracts.Ext_Event, main_agent, resume: bool) {
	alloc := l.allocator
	path := strings.trim_space(ev.transcript_path)
	if main_agent && path != "" {
		if i := bridge_usage_cursor_find(l, path, false); i >= 0 {
			l.cursors[i].retired = false
		} else {
			for &c in l.cursors do if !c.sidechain do c.retired = true
			append(&l.cursors, Usage_Transcript_Pos{
				path = strings.clone(path, alloc),
				provider = strings.clone(ev.provider, alloc),
				stream = strings.clone(ev.session_id, alloc),
				prime_until = USAGE_CURSOR_PRIME_AT_OPEN if resume else 0,
			})
		}
	}
	sub := strings.trim_space(ev.agent_transcript_path)
	if ev.kind == .Subagent_Stop && sub != "" && sub != path && bridge_usage_cursor_find(l, sub, true) < 0 {
		// Read once to its end (the subagent is done), then dropped.
		append(&l.cursors, Usage_Transcript_Pos{
			path = strings.clone(sub, alloc),
			provider = strings.clone(ev.provider, alloc),
			stream = strings.clone(ev.agent_id, alloc),
			sidechain = true,
			retired = true,
		})
	}
	// Bound the list: drop the oldest retired cursors first.
	for len(l.cursors) > USAGE_TRANSCRIPT_CURSORS_MAX {
		victim := 0
		for c, i in l.cursors do if c.retired { victim = i; break }
		usage_transcript_pos_destroy(&l.cursors[victim], alloc)
		ordered_remove(&l.cursors, victim)
	}
}

// Passes one step may run back to back when events keep asking for a rerun;
// past it the flag stays set and the next event's step continues.
BRIDGE_USAGE_STEP_MAX_PASSES :: 4

// bridge_ext_usage_transcript_step registers the transcripts ev names and
// advances instance_id's cursors, folding what they found into the ledger and
// the context. Called outside bridge_ext_mutex; only for a runtime whose
// context comes from its extension. resume: the event's batch starts a resumed
// session. model_changed: the caller re-resolves the window.
//
// Ingest runs a thread per connection, so two events of one instance can
// arrive together. Registration always happens under the lock; only the
// file reads are single-flight (usage_inflight). An event that finds a pass
// running sets usage_rerun and returns, and the running pass reads again
// before it releases the flag, so a parallel subagent.stop or the turn's
// final Stop is never left unread.
bridge_ext_usage_transcript_step :: proc(instance_id: string, ev: contracts.Ext_Event, main_agent, resume: bool, now: i64) -> (token_changed, model_changed: bool) {
	context.allocator = bridge_ext_heap()
	format, has_format := contracts.usage_transcript_format_for(ev.provider)
	if !has_format do return
	path := strings.trim_space(ev.transcript_path)
	has_sub := ev.kind == .Subagent_Stop && strings.trim_space(ev.agent_transcript_path) != ""
	if !(main_agent && path != "") && !has_sub do return

	bridge_ext_usage_ledger_load(instance_id)

	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_ext_state_get_locked(instance_id)
		if s == nil do return
		u := &s.token_usage
		bridge_ext_token_usage_ledger_ensure(u)
		bridge_usage_cursor_register(&u.ledger, ev, main_agent, resume)
		u.ledger_seq += 1
		if s.usage_inflight {
			s.usage_rerun = true
			return
		}
		s.usage_inflight = true
	}
	for pass := 1; ; pass += 1 {
		changed, mchanged, rerun := bridge_ext_usage_transcript_pass(instance_id, format, ev.provider, now, pass >= BRIDGE_USAGE_STEP_MAX_PASSES)
		token_changed ||= changed
		model_changed ||= mchanged
		if !rerun do break
	}
	return
}

// bridge_ext_usage_transcript_pass reads every cursor of instance_id once
// (the caller holds usage_inflight) and applies the result. rerun: another
// event asked for a pass meanwhile; the caller runs again. last: release
// usage_inflight even if a rerun is pending (the next event continues).
@(private = "file")
bridge_ext_usage_transcript_pass :: proc(instance_id: string, format: contracts.Usage_Transcript_Format, provider: string, now: i64, last: bool) -> (token_changed, model_changed, rerun: bool) {
	// Take the work out of the lock.
	jobs := make([dynamic]Bridge_Usage_Cursor_Job, context.temp_allocator)
	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_ext_state_get_locked(instance_id)
		if s == nil do return
		s.usage_rerun = false
		bridge_ext_token_usage_ledger_ensure(&s.token_usage)
		for c in s.token_usage.ledger.cursors {
			append(&jobs, Bridge_Usage_Cursor_Job{pos = usage_transcript_pos_clone(c, context.temp_allocator)})
		}
	}

	for &j in jobs do j.result = usage_transcript_advance(&j.pos, USAGE_CURSOR_READ_MAX, context.temp_allocator)

	bytes: []byte
	seq: u64
	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_ext_state_get_locked(instance_id)
		if s == nil do return
		rerun = s.usage_rerun && !last
		if !rerun do s.usage_inflight = false
		u := &s.token_usage
		bridge_ext_token_usage_ledger_ensure(u)
		l := &u.ledger
		ctx_sample: contracts.Usage_Sample
		has_ctx := false
		main_seen, main_opened := false, false
		for &j in jobs {
			r := &j.result
			if r.lost_usage_line do usage_cursor_lost_line_log(instance_id, j.pos.path)
			bridge_ext_token_usage_prime_samples(u, r.samples[:r.primed])
			if bridge_ext_token_usage_apply_samples(u, provider, r.samples[r.primed:], now) do token_changed = true
			i := bridge_usage_cursor_find(l, j.pos.path, j.pos.sidechain)
			if i < 0 do continue // dropped meanwhile (the list bound)
			// Retired may have been set meanwhile by a newer transcript.
			retired := l.cursors[i].retired
			if !j.pos.sidechain && !retired {
				main_seen = true
				main_opened = r.opened
				// Occupancy: the newest main-chain sample (history included).
				for smp in r.samples do if smp.has_context && !smp.sidechain { ctx_sample = smp; has_ctx = true }
			}
			if retired && (!r.opened || !r.more) {
				usage_transcript_pos_destroy(&l.cursors[i], l.allocator)
				ordered_remove(&l.cursors, i)
				u.ledger_seq += 1
				continue
			}
			if r.opened {
				fresh := usage_transcript_pos_clone(j.pos, l.allocator)
				fresh.retired = retired
				usage_transcript_pos_destroy(&l.cursors[i], l.allocator)
				l.cursors[i] = fresh
				u.ledger_seq += 1
			}
		}
		if main_seen do u.transcript_ok = main_opened
		if has_ctx {
			observed := strings.trim_space(ctx_sample.model)
			model_changed = observed != "" && observed != u.observed_model
			bridge_ext_token_usage_observe_context(u, ctx_sample.context_tokens, format.source, ctx_sample.context_window, ctx_sample.model)
			u.updated_at_ms = now
			u.dirty = true
			token_changed = true
		}
		bytes, seq = bridge_ext_usage_marshal_locked(u)
	}
	for &j in jobs do usage_cursor_result_destroy(&j.result)
	bridge_ext_usage_persist(instance_id, bytes, seq)
	return
}

// bridge_ext_usage_samples_observe counts usage samples that did not come
// from a transcript (an ACP runtime's protocol usage) into the instance's
// ledger, persists it and queues the throttled push. The caller gates on the
// runtime's usage source (bridge_runtime_context_accepts). Sample strings may
// be borrowed; context/occupancy is not touched (use bridge_ext_usage_observe).
bridge_ext_usage_samples_observe :: proc(instance_id, provider: string, samples: []contracts.Usage_Sample, now: i64) {
	context.allocator = bridge_ext_heap()
	if strings.trim_space(instance_id) == "" || len(samples) == 0 do return
	bridge_ext_usage_ledger_load(instance_id)
	bytes: []byte
	seq: u64
	changed := false
	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_ext_state_get_locked(instance_id)
		if s == nil do return
		changed = bridge_ext_token_usage_apply_samples(&s.token_usage, provider, samples, now)
		bytes, seq = bridge_ext_usage_marshal_locked(&s.token_usage)
	}
	bridge_ext_usage_persist(instance_id, bytes, seq)
	if changed do bridge_ext_token_enqueue_due(now, instance_id)
}

// bridge_ext_usage_mark_resume flags a Cumulative stream of instance_id as
// resumed: its first sample only sets the baseline (usage_ledger_mark_resume).
bridge_ext_usage_mark_resume :: proc(instance_id, stream: string) {
	context.allocator = bridge_ext_heap()
	if strings.trim_space(instance_id) == "" do return
	bridge_ext_usage_ledger_load(instance_id)
	bytes: []byte
	seq: u64
	{
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		s := bridge_ext_state_get_locked(instance_id)
		if s == nil do return
		bridge_ext_token_usage_ledger_ensure(&s.token_usage)
		usage_ledger_mark_resume(&s.token_usage.ledger, stream)
		s.token_usage.ledger_seq += 1
		bytes, seq = bridge_ext_usage_marshal_locked(&s.token_usage)
	}
	bridge_ext_usage_persist(instance_id, bytes, seq)
}

// bridge_ext_usage_ledger_new_run_locked moves the live ledger to a new run
// (capture_final with reset_live) and returns its serialization for the
// caller to persist after unlocking. Caller holds bridge_ext_mutex.
bridge_ext_usage_ledger_new_run_locked :: proc(u: ^Bridge_Ext_Token_Usage) -> (bytes: []byte, seq: u64) {
	if !u.ledger_ready do return nil, 0
	usage_ledger_reset_run(&u.ledger)
	u.ledger_seq += 1
	return bridge_ext_usage_marshal_locked(u)
}
