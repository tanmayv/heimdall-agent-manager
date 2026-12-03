package events

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Attention_Debouncer coalesces card writes into one attention_changed event
// per owner per window (attention deck v1):
//
//   {"type":"attention_changed","kinds":["task"],"epoch":"…","from":41,"version":43,
//    "cards":[{"card_id":"crd_task_x","kind":"task","version":43}]}
//
// VERSIONS. Every noted change takes the owner's next version. An event covers
// the versions after `from` up to `version`; consecutive events are contiguous,
// so a client that has seen everything up to `from` needs only the named cards
// (GET /attention/changes). A list read returns the version it is at least as
// new as. `epoch` names this hub process: versions are not comparable across
// epochs. A client with a gap, another epoch, or an event without `cards` (too
// many changed, or a card that cannot be named) refetches fully. Older clients
// read only `kinds` and refetch, as before.
//
// The first write for an owner arms a one-shot flush after `delay`; writes that
// land before it fires only join the pending event. Owners never share an entry,
// so one user's burst never delays or leaks to another's.

ATTENTION_EVENT_DELAY :: 500 * time.Millisecond

// More changed cards than this in one window are cheaper as one list read.
ATTENTION_EVENT_MAX_CARDS :: 20

ATTENTION_CARD_ID_MAX :: 200

// Attention kinds the event can name, as a small bit set per owner.
ATTENTION_KIND_BITS :: [?]string{"message", "task", "approval", "memory", "agent_blocker", "automation"}

Attention_Publish_Proc :: proc(ctx: rawptr, owner_user_id: string, event_json: string)

// Optional metadata for a newly actionable card, never inferred from a read
// or reconciliation. request_id distinguishes different asks on a reused card.
Attention_Card_Arrival :: struct {
	kind, request_id, message_id: string,
}

Attention_Changed_Card :: struct {
	card_id: string,
	bit:     u8,
	version: u64,
	arrival: Attention_Card_Arrival,
}

Attention_Pending :: struct {
	bits:    u8,
	from:    u64,
	version: u64,
	cards:   [dynamic]Attention_Changed_Card,
	first_arrival: Attention_Changed_Card, // preserve one cue if the burst needs a full deck refresh
	unnamed: bool, // some change cannot be listed: the event carries no cards
}

Attention_Debouncer :: struct {
	bus:         ^User_Event_Bus,
	delay:       time.Duration,
	mutex:       sync.Mutex,
	epoch:       string,
	versions:    map[string]u64, // owner -> latest noted version
	pending:     map[string]^Attention_Pending, // present = a flush is armed
	// publish defaults to publishing on bus; tests substitute a recorder.
	publish:     Attention_Publish_Proc,
	publish_ctx: rawptr,
}

init_attention_debouncer :: proc(d: ^Attention_Debouncer, bus: ^User_Event_Bus, delay := ATTENTION_EVENT_DELAY) {
	d.bus = bus
	d.delay = delay
	heap := runtime.heap_allocator()
	d.epoch = fmt.aprintf("%x", time.time_to_unix_nano(time.now()), allocator = heap)
	d.versions = make(map[string]u64, heap)
	d.pending = make(map[string]^Attention_Pending, heap)
}

// attention_debouncer_destroy frees an idle debouncer (no flush armed).
attention_debouncer_destroy :: proc(d: ^Attention_Debouncer) {
	heap := runtime.heap_allocator()
	for owner in d.versions do delete(owner, heap)
	delete(d.versions)
	delete(d.pending)
	delete(d.epoch, heap)
}

attention_kind_bit :: proc(kind: string) -> u8 {
	for k, i in ATTENTION_KIND_BITS do if k == kind do return u8(1) << u8(i)
	return 0
}

// attention_card_id_listable: safe in the event and in a comma-separated query.
attention_card_id_listable :: proc(id: string) -> bool {
	if id == "" || len(id) > ATTENTION_CARD_ID_MAX do return false
	for b in transmute([]u8)id {
		switch b {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-', '.', ':':
		case: return false
		}
	}
	return true
}

// attention_debouncer_version is the owner's latest noted version. A reader
// takes it BEFORE its snapshot: a change it misses is always noted later.
attention_debouncer_version :: proc(d: ^Attention_Debouncer, owner_user_id: string) -> (epoch: string, version: u64) {
	if d == nil do return "", 0
	sync.mutex_lock(&d.mutex)
	defer sync.mutex_unlock(&d.mutex)
	return d.epoch, d.versions[owner_user_id]
}

// attention_debouncer_note records that an owner's card of kind changed. Cheap
// and non-blocking: at most it starts the owner's one-shot flush thread. A
// change whose card is not known (card_id "") makes clients refetch fully.
attention_debouncer_note :: proc(d: ^Attention_Debouncer, owner_user_id: string, kind: string, card_id := "", arrival: Attention_Card_Arrival = {}) {
	if d == nil || owner_user_id == "" do return
	bit := attention_kind_bit(kind)
	if bit == 0 do return
	// Callers are usually request threads, whose context.allocator is a
	// per-request arena reclaimed when the request ends -- but the flush thread
	// outlives the request. So: everything kept lives on the heap, and the thread
	// is CREATED with the heap allocator too, because core:thread allocates the
	// Thread record (and frees it on self-cleanup) with the creating context's
	// allocator. No init_context either: runtime.default_context() evaluated
	// here would hand the thread this thread's thread-local temp allocator,
	// which dies with the request thread. With none, the flush thread builds its
	// own default context. (Both mistakes crashed a live hub in smoke testing.)
	context.allocator = runtime.heap_allocator()
	owner := ""
	{
		sync.mutex_lock(&d.mutex)
		defer sync.mutex_unlock(&d.mutex)
		if owner_user_id not_in d.versions do d.versions[strings.clone(owner_user_id)] = 0
		version := d.versions[owner_user_id] + 1
		d.versions[owner_user_id] = version
		p, armed := d.pending[owner_user_id]
		if !armed {
			p = new(Attention_Pending)
			p.from = version - 1
			owner = strings.clone(owner_user_id)
			d.pending[owner] = p
		}
		p.bits |= bit
		p.version = version
		attention_pending_add(p, card_id, bit, version, arrival)
	}
	if owner != "" do thread.run_with_poly_data2(d, owner, attention_debouncer_flush_after)
}

@(private = "file")
attention_pending_add :: proc(p: ^Attention_Pending, card_id: string, bit: u8, version: u64, arrival: Attention_Card_Arrival = {}) {
	if p.first_arrival.card_id == "" && arrival.kind != "" && attention_card_id_listable(card_id) {
		p.first_arrival = {card_id = strings.clone(card_id), bit = bit, version = version, arrival = attention_arrival_clone(arrival)}
	}
	if p.unnamed do return
	for &c in p.cards do if c.card_id == card_id {
		c.bit, c.version = bit, version
		if arrival.kind != "" {
			attention_arrival_destroy(c.arrival)
			c.arrival = attention_arrival_clone(arrival)
		}
		return
	}
	if !attention_card_id_listable(card_id) || len(p.cards) >= ATTENTION_EVENT_MAX_CARDS {
		p.unnamed = true
		return
	}
	append(&p.cards, Attention_Changed_Card{card_id = strings.clone(card_id), bit = bit, version = version, arrival = attention_arrival_clone(arrival)})
}

@(private = "file")
attention_arrival_clone :: proc(a: Attention_Card_Arrival) -> Attention_Card_Arrival {
	return {strings.clone(a.kind), strings.clone(a.request_id), strings.clone(a.message_id)}
}

@(private = "file")
attention_arrival_destroy :: proc(a: Attention_Card_Arrival) {
	heap := runtime.heap_allocator()
	delete(a.kind, heap)
	delete(a.request_id, heap)
	delete(a.message_id, heap)
}

@(private = "file")
attention_pending_destroy :: proc(p: ^Attention_Pending) {
	heap := runtime.heap_allocator()
	for c in p.cards {
		delete(c.card_id, heap)
		attention_arrival_destroy(c.arrival)
	}
	delete(p.first_arrival.card_id, heap)
	attention_arrival_destroy(p.first_arrival.arrival)
	delete(p.cards)
	free(p, heap)
}

// attention_debouncer_flush_after runs on the owner's one-shot thread. owner is
// the clone made when the flush was armed (also the map key); it is freed here.
attention_debouncer_flush_after :: proc(d: ^Attention_Debouncer, owner: string) {
	time.sleep(d.delay)
	attention_debouncer_flush(d, owner)
	delete(owner, runtime.heap_allocator())
}

// attention_debouncer_flush publishes and clears one owner's pending event. It
// never frees owner, so tests may call it directly.
attention_debouncer_flush :: proc(d: ^Attention_Debouncer, owner: string) {
	sync.mutex_lock(&d.mutex)
	p, armed := d.pending[owner]
	if armed do delete_key(&d.pending, owner)
	sync.mutex_unlock(&d.mutex)
	if !armed do return
	defer attention_pending_destroy(p)

	event := attention_changed_json(d.epoch, p)
	if d.publish != nil {
		d.publish(d.publish_ctx, owner, event)
		delete(event)
	} else {
		publish_owned(d.bus, owner, event)
	}
}

attention_changed_json :: proc(epoch: string, p: ^Attention_Pending) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"type":"attention_changed","kinds":[`)
	n := 0
	for k, i in ATTENTION_KIND_BITS {
		if p.bits & (u8(1) << u8(i)) == 0 do continue
		if n > 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, '"')
		strings.write_string(&b, k)
		strings.write_byte(&b, '"')
		n += 1
	}
	strings.write_string(&b, `],"epoch":"`)
	strings.write_string(&b, epoch)
	strings.write_string(&b, `","from":`)
	strings.write_u64(&b, p.from)
	strings.write_string(&b, `,"version":`)
	strings.write_u64(&b, p.version)
	if !p.unnamed {
		strings.write_string(&b, `,"cards":[`)
		for c, i in p.cards {
			if i > 0 do strings.write_byte(&b, ',')
			attention_write_changed_card(&b, c)
		}
		strings.write_byte(&b, ']')
	} else if p.first_arrival.card_id != "" {
		strings.write_string(&b, `,"first_arrival":`)
		attention_write_changed_card(&b, p.first_arrival)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
attention_write_changed_card :: proc(b: ^strings.Builder, c: Attention_Changed_Card) {
	// Listable ids need no JSON escaping.
	strings.write_string(b, `{"card_id":"`)
	strings.write_string(b, c.card_id)
	strings.write_string(b, `","kind":"`)
	for k, bit in ATTENTION_KIND_BITS do if c.bit == u8(1) << u8(bit) do strings.write_string(b, k)
	strings.write_string(b, `","version":`)
	strings.write_u64(b, c.version)
	if c.arrival.kind == "request_answer" || c.arrival.kind == "other" {
		strings.write_string(b, `,"created":true,"sound_kind":"`)
		strings.write_string(b, c.arrival.kind)
		strings.write_byte(b, '"')
		if attention_card_id_listable(c.arrival.request_id) {
			strings.write_string(b, `,"request_id":"`)
			strings.write_string(b, c.arrival.request_id)
			strings.write_byte(b, '"')
		}
		if attention_card_id_listable(c.arrival.message_id) {
			strings.write_string(b, `,"message_id":"`)
			strings.write_string(b, c.arrival.message_id)
			strings.write_byte(b, '"')
		}
	}
	strings.write_byte(b, '}')
}
