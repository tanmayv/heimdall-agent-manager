package sandbox_events

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Sandbox audit events (docs/specs/sandboxed-agents.md §5.10). The WebSocket
// handler validates and enqueues; one writer thread persists. The bridge
// socket thread never touches SQLite (same rule as the bridge_log relay).

QUEUE_CAPACITY :: 4096
FLUSH_INTERVAL :: 500 * time.Millisecond

Service :: struct {
	repo:           ^iface.Sandbox_Event_Repository,
	mu:             sync.Mutex,
	cond:           sync.Cond,
	queue:          [dynamic]domain.Sandbox_Event, // mu; heap-owned events
	dropped:        int,                           // mu
	stop_requested: bool,                          // mu
	worker:         ^thread.Thread,
}

new_service :: proc(repo: ^iface.Sandbox_Event_Repository) -> Service {
	return Service{repo = repo, queue = make([dynamic]domain.Sandbox_Event, runtime.heap_allocator())}
}

// enqueue takes ownership of ev (heap strings). A full queue drops the event and
// counts it; the audit stream never back-pressures the bridge socket.
enqueue :: proc(svc: ^Service, ev: domain.Sandbox_Event) -> bool {
	ev := ev
	if svc == nil {
		domain.sandbox_event_destroy(&ev)
		return false
	}
	sync.lock(&svc.mu)
	defer sync.unlock(&svc.mu)
	if len(svc.queue) >= QUEUE_CAPACITY {
		svc.dropped += 1
		domain.sandbox_event_destroy(&ev)
		return false
	}
	append(&svc.queue, ev)
	sync.cond_signal(&svc.cond)
	return true
}

flush_once :: proc(svc: ^Service) -> int {
	if svc == nil do return 0
	sync.lock(&svc.mu)
	if len(svc.queue) == 0 {
		sync.unlock(&svc.mu)
		return 0
	}
	batch := svc.queue
	svc.queue = make([dynamic]domain.Sandbox_Event, runtime.heap_allocator())
	sync.unlock(&svc.mu)
	defer {
		for &e in batch do domain.sandbox_event_destroy(&e)
		delete(batch)
	}
	n, _ := iface.sandbox_event_insert_batch(svc.repo, batch[:])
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
		free_all(context.temp_allocator)
	}
}
