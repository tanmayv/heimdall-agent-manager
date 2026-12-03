package events

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

Attention_Recorder :: struct {
	mutex:  sync.Mutex,
	owners: [dynamic]string,
	events: [dynamic]string,
}

attention_record :: proc(ctx: rawptr, owner, event_json: string) {
	r := (^Attention_Recorder)(ctx)
	sync.mutex_lock(&r.mutex)
	defer sync.mutex_unlock(&r.mutex)
	// Runs on the flush thread (default heap context): keep allocations on the
	// heap allocator explicitly so the test frees them with the same one.
	append(&r.owners, strings.clone(owner, runtime.heap_allocator()))
	append(&r.events, strings.clone(event_json, runtime.heap_allocator()))
}

attention_test_event :: proc(epoch, kinds: string, from, version: int, cards: string) -> string {
	return strings.concatenate({`{"type":"attention_changed","kinds":`, kinds, `,"epoch":"`, epoch, `","from":`, fmt.tprint(from), `,"version":`, fmt.tprint(version), cards, "}"}, context.temp_allocator)
}

@(test)
test_attention_debouncer_drops_the_list_when_it_cannot_name_every_card :: proc(t: ^testing.T) {
	rec: Attention_Recorder
	defer {
		for s in rec.owners do delete(s, runtime.heap_allocator())
		for s in rec.events do delete(s, runtime.heap_allocator())
		delete(rec.owners); delete(rec.events)
	}
	d: Attention_Debouncer
	init_attention_debouncer(&d, nil, 80 * time.Millisecond)
	defer attention_debouncer_destroy(&d)
	d.publish = attention_record
	d.publish_ctx = &rec
	for i in 0 ..= ATTENTION_EVENT_MAX_CARDS do attention_debouncer_note(&d, "many", "task", fmt.tprintf("crd_%d", i))
	attention_debouncer_note(&d, "odd", "agent_blocker", "blk:ok-1")
	attention_debouncer_note(&d, "odd", "agent_blocker", `blk:a,b"`)
	time.sleep(400 * time.Millisecond)
	sync.mutex_lock(&rec.mutex)
	defer sync.mutex_unlock(&rec.mutex)
	testing.expect_value(t, len(rec.events), 2)
	for owner, i in rec.owners {
		kinds, version := `["task"]`, ATTENTION_EVENT_MAX_CARDS + 1
		if owner == "odd" do kinds, version = `["agent_blocker"]`, 2
		testing.expect_value(t, rec.events[i], attention_test_event(d.epoch, kinds, 0, version, ""))
	}
}

@(test)
test_attention_debouncer_coalesces_per_owner :: proc(t: ^testing.T) {
	rec: Attention_Recorder
	defer {
		for s in rec.owners do delete(s, runtime.heap_allocator())
		for s in rec.events do delete(s, runtime.heap_allocator())
		delete(rec.owners); delete(rec.events)
	}
	d: Attention_Debouncer
	init_attention_debouncer(&d, nil, 80 * time.Millisecond)
	defer attention_debouncer_destroy(&d)
	d.publish = attention_record
	d.publish_ctx = &rec

	// A burst for alice (three writes, two kinds) and one write for bob.
	attention_debouncer_note(&d, "alice", "task", "crd_a")
	attention_debouncer_note(&d, "alice", "task", "crd_a")
	attention_debouncer_note(&d, "alice", "message", "crd_b")
	attention_debouncer_note(&d, "bob", "message") // unnamed: no card list
	// Unknown kinds and empty owners are ignored.
	attention_debouncer_note(&d, "alice", "nonsense")
	attention_debouncer_note(&d, "", "task")

	time.sleep(400 * time.Millisecond)
	sync.mutex_lock(&rec.mutex)
	defer sync.mutex_unlock(&rec.mutex)
	testing.expect_value(t, len(rec.events), 2) // exactly one event per owner
	for owner, i in rec.owners {
		switch owner {
		case "alice":
			testing.expect_value(t, rec.events[i], attention_test_event(d.epoch, `["message","task"]`, 0, 3, `,"cards":[{"card_id":"crd_a","kind":"task","version":2},{"card_id":"crd_b","kind":"message","version":3}]`))
		case "bob":
			testing.expect_value(t, rec.events[i], attention_test_event(d.epoch, `["message"]`, 0, 1, ""))
		case:         testing.fail_now(t, "event for an owner that never wrote")
		}
	}
	testing.expect_value(t, len(d.pending), 0)
}

@(test)
test_attention_debouncer_rearms_after_flush :: proc(t: ^testing.T) {
	rec: Attention_Recorder
	defer {
		for s in rec.owners do delete(s, runtime.heap_allocator())
		for s in rec.events do delete(s, runtime.heap_allocator())
		delete(rec.owners); delete(rec.events)
	}
	d: Attention_Debouncer
	init_attention_debouncer(&d, nil, 50 * time.Millisecond)
	defer attention_debouncer_destroy(&d)
	d.publish = attention_record
	d.publish_ctx = &rec

	attention_debouncer_note(&d, "carol", "task", "crd_a")
	time.sleep(250 * time.Millisecond)
	epoch, seen := attention_debouncer_version(&d, "carol")
	testing.expect(t, epoch == d.epoch && seen == 1, "a reader gets the latest noted version")
	attention_debouncer_note(&d, "carol", "task", "crd_a")
	time.sleep(250 * time.Millisecond)
	sync.mutex_lock(&rec.mutex)
	defer sync.mutex_unlock(&rec.mutex)
	testing.expect_value(t, len(rec.events), 2) // separate windows, separate hints
	// Contiguous: the second event starts where the first one ended.
	if len(rec.events) == 2 {
		testing.expect_value(t, rec.events[0], attention_test_event(d.epoch, `["task"]`, 0, 1, `,"cards":[{"card_id":"crd_a","kind":"task","version":1}]`))
		testing.expect_value(t, rec.events[1], attention_test_event(d.epoch, `["task"]`, 1, 2, `,"cards":[{"card_id":"crd_a","kind":"task","version":2}]`))
	}
}

// Regression (crashed a live hub): a note made from a request thread whose
// allocator is a per-request arena that is wiped before the flush fires. The
// debouncer must not keep anything in that arena -- neither the owner key nor
// the flush thread's own record.
@(test)
test_attention_debouncer_survives_reclaimed_request_arena :: proc(t: ^testing.T) {
	rec: Attention_Recorder
	defer {
		for s in rec.owners do delete(s, runtime.heap_allocator())
		for s in rec.events do delete(s, runtime.heap_allocator())
		delete(rec.owners); delete(rec.events)
	}
	d: Attention_Debouncer
	init_attention_debouncer(&d, nil, 100 * time.Millisecond)
	defer attention_debouncer_destroy(&d)
	d.publish = attention_record
	d.publish_ctx = &rec

	request :: proc(d: ^Attention_Debouncer) {
		buf := make([]byte, 64 * 1024, runtime.heap_allocator())
		defer delete(buf, runtime.heap_allocator())
		arena: mem.Arena
		mem.arena_init(&arena, buf)
		context.allocator = mem.arena_allocator(&arena)
		attention_debouncer_note(d, strings.clone("dave"), "task")
		// The request ends: its arena is scribbled over and released.
		for i in 0 ..< len(buf) do buf[i] = 0xAA
	}
	worker := thread.create_and_start_with_poly_data(&d, request)
	thread.join(worker)
	thread.destroy(worker)

	time.sleep(400 * time.Millisecond)
	sync.mutex_lock(&rec.mutex)
	defer sync.mutex_unlock(&rec.mutex)
	testing.expect_value(t, len(rec.events), 1)
	if len(rec.owners) == 1 do testing.expect_value(t, rec.owners[0], "dave")
}

@(test)
test_attention_arrival_is_an_additive_ids_only_hint :: proc(t: ^testing.T) {
	cards := make([dynamic]Attention_Changed_Card, context.temp_allocator)
	append(&cards, Attention_Changed_Card{card_id = "crd_question", bit = attention_kind_bit("task"), version = 2,
		arrival = {kind = "request_answer", request_id = "new_ask", message_id = "msg_question"}})
	append(&cards, Attention_Changed_Card{card_id = "crd_edited", bit = attention_kind_bit("task"), version = 3})
	pending := Attention_Pending{bits = attention_kind_bit("task"), from = 1, version = 3, cards = cards}
	event := attention_changed_json("live", &pending)
	defer delete(event)
	testing.expect_value(t, event, attention_test_event("live", `["task"]`, 1, 3,
		`,"cards":[{"card_id":"crd_question","kind":"task","version":2,"created":true,"sound_kind":"request_answer","request_id":"new_ask","message_id":"msg_question"},{"card_id":"crd_edited","kind":"task","version":3}]`))

	pending.unnamed = true
	pending.first_arrival = cards[0]
	saturated := attention_changed_json("live", &pending)
	defer delete(saturated)
	testing.expect_value(t, saturated, attention_test_event("live", `["task"]`, 1, 3,
		`,"first_arrival":{"card_id":"crd_question","kind":"task","version":2,"created":true,"sound_kind":"request_answer","request_id":"new_ask","message_id":"msg_question"}`))
}
