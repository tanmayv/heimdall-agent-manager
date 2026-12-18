package sandbox_events

import "base:runtime"
import "core:strings"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
Fake_Repo :: struct {
	fail_next:   int, // insert calls that fail before succeeding
	inserted:    [dynamic]string, // kinds persisted, in order
	prune_calls: int,
	prune_cut:   i64,
}

@(private = "file")
fake_insert :: proc(ctx: rawptr, events: []domain.Sandbox_Event) -> (int, domain.Domain_Error) {
	f := (^Fake_Repo)(ctx)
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
	testing.expect_value(t, flush_once(&svc), 0)
	testing.expect_value(t, len(svc.queue), 2)
	testing.expect_value(t, len(fake.inserted), 0)
	testing.expect_value(t, flush_once(&svc), 2)
	testing.expect_value(t, len(svc.queue), 0)
	testing.expect_value(t, len(fake.inserted), 2)
	if len(fake.inserted) == 2 {
		testing.expect_value(t, fake.inserted[0], "spawn")
		testing.expect_value(t, fake.inserted[1], "ready")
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
	testing.expect_value(t, flush_once(&svc), 1)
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
