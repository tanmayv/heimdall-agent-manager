package sandbox_events

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
Fake_Repo :: struct {
	fail_next:   int, // insert calls that fail before succeeding
	fail_always: bool,
	chunk_once:  int, // >0: the next call commits only this many rows, then errors
	calls:       int, // atomic: insert calls
	inserted:    [dynamic]string, // kinds persisted, in order
	prune_calls: int,
	prune_cut:   i64,
}

@(private = "file")
fake_insert :: proc(ctx: rawptr, events: []domain.Sandbox_Event) -> (int, domain.Domain_Error) {
	f := (^Fake_Repo)(ctx)
	sync.atomic_add(&f.calls, 1)
	if f.fail_always do return 0, domain.domain_error(.Conflict, "disk full")
	if f.chunk_once > 0 && len(events) > f.chunk_once {
		for e in events[:f.chunk_once] do append(&f.inserted, strings.clone(e.kind))
		n := f.chunk_once
		f.chunk_once = 0
		return n, domain.domain_error(.Conflict, "second chunk refused")
	}
	if f.fail_next > 0 {
		f.fail_next -= 1
		return 0, domain.domain_error(.Conflict, "busy")
	}
	for e in events do append(&f.inserted, strings.clone(e.kind))
	return len(events), {}
}

@(private = "file")
fake_prune :: proc(ctx: rawptr, before: i64) -> (int, domain.Domain_Error) {
	f := (^Fake_Repo)(ctx)
	f.prune_calls += 1
	f.prune_cut = before
	return 0, {}
}

@(private = "file")
fake_get_instance :: proc(ctx: rawptr, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	// inst_on_a lives on brg_a; every other id is unknown.
	if instance_id != "inst_on_a" do return {}, false, {}
	return domain.Agent_Instance{agent_instance_id = strings.clone(instance_id), bridge_id = strings.clone("brg_a")}, true, {}
}

@(private = "file")
make_event :: proc(bridge, inst, kind: string) -> domain.Sandbox_Event {
	context.allocator = runtime.heap_allocator() // the service owns heap events
	return domain.Sandbox_Event{bridge_id = strings.clone(bridge), agent_instance_id = strings.clone(inst), kind = strings.clone(kind), ts_ms = 1, received_at = 1}
}

@(private = "file")
fake_free :: proc(f: ^Fake_Repo) {
	for k in f.inserted do delete(k, runtime.heap_allocator()) // cloned inside flush_once
	delete(f.inserted)
}

// A repository error puts the batch back; the next flush persists it.
@(test)
test_sandbox_events_flush_requeues_on_error :: proc(t: ^testing.T) {
	fake := Fake_Repo{fail_next = 1}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	svc := new_service(&repo)
	defer service_free(&svc)
	testing.expect(t, enqueue(&svc, make_event("brg_a", "inst_on_a", "spawn")), "enqueued")
	testing.expect(t, enqueue(&svc, make_event("brg_a", "inst_on_a", "ready")), "enqueued")
	testing.expect(t, flush_once(&svc).failed, "first flush failed")
	testing.expect_value(t, len(svc.queue), 2)
	testing.expect_value(t, len(fake.inserted), 0)
	// Arrivals during the failure queue BEHIND the retried rows (arrival order).
	testing.expect(t, enqueue(&svc, make_event("brg_a", "inst_on_a", "stop")), "enqueued")
	testing.expect_value(t, flush_once(&svc).inserted, 3)
	testing.expect_value(t, len(svc.queue), 0)
	testing.expect_value(t, len(fake.inserted), 3)
	if len(fake.inserted) == 3 {
		testing.expect_value(t, fake.inserted[0], "spawn")
		testing.expect_value(t, fake.inserted[1], "ready")
		testing.expect_value(t, fake.inserted[2], "stop")
	}
}

// An event is kept only when its instance exists and is placed on the bridge
// that reported it: a bridge cannot write into another bridge's instance timeline.
@(test)
test_sandbox_events_flush_drops_misplaced :: proc(t: ^testing.T) {
	fake := Fake_Repo{}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	agents := iface.Agent_Repository{get_instance = fake_get_instance}
	svc := new_service(&repo, &agents)
	defer service_free(&svc)
	_ = enqueue(&svc, make_event("brg_a", "inst_on_a", "spawn"))     // placed: kept
	_ = enqueue(&svc, make_event("brg_b", "inst_on_a", "stop"))      // other bridge: dropped
	_ = enqueue(&svc, make_event("brg_a", "inst_unknown", "ready"))  // unknown instance: dropped
	testing.expect_value(t, flush_once(&svc).inserted, 1)
	testing.expect_value(t, svc.misplaced, 2)
	testing.expect_value(t, len(fake.inserted), 1)
	if len(fake.inserted) == 1 do testing.expect_value(t, fake.inserted[0], "spawn")
}

// Retention: prune cuts at now - RETENTION, in unix milliseconds.
@(test)
test_sandbox_events_prune_uses_retention_cutoff :: proc(t: ^testing.T) {
	fake := Fake_Repo{}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	svc := new_service(&repo)
	defer service_free(&svc)
	now := time.unix(40 * 24 * 3600, 0)
	_ = prune_once(&svc, now)
	testing.expect_value(t, fake.prune_calls, 1)
	testing.expect_value(t, fake.prune_cut, i64(10 * 24 * 3600 * 1000))
}

// A batch whose second chunk fails: the committed chunk is not requeued, so
// after the retry every event exists exactly once.
@(test)
test_sandbox_events_partial_chunk_failure_never_duplicates :: proc(t: ^testing.T) {
	fake := Fake_Repo{chunk_once = 256}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	svc := new_service(&repo)
	defer service_free(&svc)
	for i in 0..<300 do _ = enqueue(&svc, make_event("brg_a", "inst_on_a", fmt.tprintf("k%03d", i)))
	r := flush_once(&svc)
	testing.expect(t, r.failed && r.inserted == 256, "first chunk committed, second refused")
	testing.expect_value(t, len(svc.queue), 44)
	testing.expect_value(t, flush_once(&svc).inserted, 44)
	testing.expect_value(t, len(fake.inserted), 300)
	seen := make(map[string]int, context.temp_allocator)
	for k in fake.inserted do seen[k] += 1
	testing.expect_value(t, len(seen), 300)
	for _, c in seen do if c != 1 { testing.expect(t, false, "an event was inserted twice"); break }
}

// A batch the repository always refuses is dropped (and counted) after
// MAX_FLUSH_ATTEMPTS failures: no endless retry.
@(test)
test_sandbox_events_poison_batch_dropped_after_bounded_retries :: proc(t: ^testing.T) {
	fake := Fake_Repo{fail_always = true}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	svc := new_service(&repo)
	defer service_free(&svc)
	_ = enqueue(&svc, make_event("brg_a", "inst_on_a", "spawn"))
	_ = enqueue(&svc, make_event("brg_a", "inst_on_a", "ready"))
	for _ in 0..<MAX_FLUSH_ATTEMPTS do _ = flush_once(&svc)
	testing.expect_value(t, len(svc.queue), 0)
	testing.expect_value(t, svc.dropped, 2)
	testing.expect_value(t, fake.calls, MAX_FLUSH_ATTEMPTS)
	testing.expect_value(t, retry_backoff(1), FLUSH_INTERVAL)
	testing.expect_value(t, retry_backoff(3), 4 * FLUSH_INTERVAL)
	testing.expect_value(t, retry_backoff(50), RETRY_BACKOFF_MAX)
}

// The writer thread backs off after a failure instead of spinning: with a
// repository that always fails, only a handful of insert calls happen in ~1.2s.
@(test)
test_sandbox_events_writer_backs_off_on_persistent_error :: proc(t: ^testing.T) {
	fake := Fake_Repo{fail_always = true}
	defer fake_free(&fake)
	repo := iface.Sandbox_Event_Repository{ctx = &fake, insert_batch = fake_insert, prune_before = fake_prune}
	svc := new_service(&repo)
	defer service_free(&svc)
	start(&svc)
	_ = enqueue(&svc, make_event("brg_a", "inst_on_a", "spawn"))
	time.sleep(1200 * time.Millisecond)
	calls := sync.atomic_load(&fake.calls)
	stop(&svc)
	testing.expectf(t, calls >= 1 && calls <= 4, "bounded retries in 1.2s, got %d insert calls", calls)
}
