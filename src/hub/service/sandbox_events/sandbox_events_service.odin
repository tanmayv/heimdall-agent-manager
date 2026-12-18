package sandbox_events

import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Sandbox audit events (docs/specs/sandboxed-agents.md §5.10). The WebSocket
// handler validates and enqueues; one writer thread persists, checks that each
// event's instance is placed on the reporting bridge, and prunes old rows. The
// bridge socket thread never touches SQLite (same rule as the bridge_log relay).

QUEUE_CAPACITY  :: 4096
FLUSH_INTERVAL  :: 500 * time.Millisecond
RETENTION       :: 30 * 24 * time.Hour
PRUNE_EVERY     :: time.Hour

Service :: struct {
	repo:           ^iface.Sandbox_Event_Repository,
	// agents (optional): when set, an event is kept only if its instance exists
	// and is placed on the bridge that reported it.
	agents:         ^iface.Agent_Repository,
	mu:             sync.Mutex,
	cond:           sync.Cond,
	queue:          [dynamic]domain.Sandbox_Event, // mu; heap-owned events
	dropped:        int,                           // mu: queue full
	misplaced:      int,                           // writer: instance not on the reporting bridge
	stop_requested: bool,                          // mu
	worker:         ^thread.Thread,
	next_prune:     time.Time,
}

new_service :: proc(repo: ^iface.Sandbox_Event_Repository, agents: ^iface.Agent_Repository = nil) -> Service {
	return Service{repo = repo, agents = agents, queue = make([dynamic]domain.Sandbox_Event, runtime.heap_allocator())}
}

// enqueue takes ownership of ev (strings on runtime.heap_allocator(), as the
// ingest allocates them; the service always frees them there). A full queue drops the event,
// counts it and says so in the log: a lossy audit trail must be visibly lossy.
enqueue :: proc(svc: ^Service, ev: domain.Sandbox_Event) -> bool {
	context.allocator = runtime.heap_allocator() // queued events are heap-owned
	ev := ev
	if svc == nil {
		domain.sandbox_event_destroy(&ev)
		return false
	}
	sync.lock(&svc.mu)
	defer sync.unlock(&svc.mu)
	if len(svc.queue) >= QUEUE_CAPACITY {
		svc.dropped += 1
		if svc.dropped == 1 || svc.dropped % 1000 == 0 do fmt.eprintfln("sandbox_events: queue full, %d event(s) dropped", svc.dropped)
		domain.sandbox_event_destroy(&ev)
		return false
	}
	append(&svc.queue, ev)
	sync.cond_signal(&svc.cond)
	return true
}

// flush_once persists the queued batch. On a repository error the batch is put
// back (bounded by QUEUE_CAPACITY) instead of being lost.
flush_once :: proc(svc: ^Service) -> int {
	if svc == nil do return 0
	context.allocator = runtime.heap_allocator() // queued events are heap-owned
	sync.lock(&svc.mu)
	if len(svc.queue) == 0 {
		sync.unlock(&svc.mu)
		return 0
	}
	batch := svc.queue
	svc.queue = make([dynamic]domain.Sandbox_Event, runtime.heap_allocator())
	sync.unlock(&svc.mu)
	keep := make([dynamic]domain.Sandbox_Event, 0, len(batch), runtime.heap_allocator())
	for &e in batch {
		if svc.agents != nil {
			inst, found, _ := iface.agent_get_instance(svc.agents, e.agent_instance_id)
			placed := found && inst.bridge_id == e.bridge_id
			if found do domain.agent_instance_destroy(&inst)
			if !placed {
				svc.misplaced += 1
				domain.sandbox_event_destroy(&e)
				continue
			}
		}
		append(&keep, e)
	}
	delete(batch)
	n, err := iface.sandbox_event_insert_batch(svc.repo, keep[:])
	if err.code != .None {
		sync.lock(&svc.mu)
		for &e in keep {
			if len(svc.queue) < QUEUE_CAPACITY do append(&svc.queue, e)
			else { svc.dropped += 1; domain.sandbox_event_destroy(&e) }
		}
		sync.unlock(&svc.mu)
		delete(keep)
		return 0
	}
	for &e in keep do domain.sandbox_event_destroy(&e)
	delete(keep)
	return n
}

// prune_once deletes events older than RETENTION (received time).
prune_once :: proc(svc: ^Service, now: time.Time) -> int {
	if svc == nil do return 0
	cutoff := time.to_unix_nanoseconds(time.time_add(now, -RETENTION)) / 1_000_000
	n, _ := iface.sandbox_event_prune_before(svc.repo, cutoff)
	return n
}

start :: proc(svc: ^Service) {
	if svc == nil || svc.worker != nil do return
	svc.stop_requested = false
	svc.worker = thread.create_and_start_with_data(rawptr(svc), writer_entry, init_context = context)
}

stop :: proc(svc: ^Service) {
	if svc == nil || svc.worker == nil do return
	sync.lock(&svc.mu)
	svc.stop_requested = true
	sync.cond_broadcast(&svc.cond)
	sync.unlock(&svc.mu)
	thread.join(svc.worker)
	thread.destroy(svc.worker)
	svc.worker = nil
	_ = flush_once(svc)
}

service_free :: proc(svc: ^Service) {
	if svc == nil do return
	stop(svc)
	context.allocator = runtime.heap_allocator() // queued events are heap-owned
	sync.lock(&svc.mu)
	for &e in svc.queue do domain.sandbox_event_destroy(&e)
	delete(svc.queue)
	svc.queue = nil
	sync.unlock(&svc.mu)
}

@(private = "file")
writer_entry :: proc(data: rawptr) {
	svc := (^Service)(data)
	for {
		sync.lock(&svc.mu)
		if !svc.stop_requested && len(svc.queue) == 0 {
			_ = sync.cond_wait_with_timeout(&svc.cond, &svc.mu, FLUSH_INTERVAL)
		}
		stopping := svc.stop_requested
		sync.unlock(&svc.mu)
		if stopping do return
		_ = flush_once(svc)
		if now := time.now(); time.diff(svc.next_prune, now) >= 0 {
			_ = prune_once(svc, now)
			svc.next_prune = time.time_add(now, PRUNE_EVERY)
		}
		free_all(context.temp_allocator)
	}
}
