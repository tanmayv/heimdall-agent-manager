package apps

import "core:encoding/json"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// The loop finds open runs that are due and gives each bridge's runs to one worker, so a slow or
// wedged bridge holds up only itself, and two steps of a run never overlap.

TICK :: time.Second
SOON_MS :: 2_000
LATER_MS :: 10_000

@(private)
package_encode :: proc(p: Package) -> (text: string, ok: bool) {
	bytes, err := json.marshal(p, allocator = context.temp_allocator)
	return string(bytes), err == nil && len(bytes) <= domain.APP_PACKAGE_MAX_BYTES
}

// nudge makes a run due now.
nudge :: proc(svc: ^Service, run_id: domain.App_Run_ID) {
	sync.mutex_guard(&svc.mu)
	if key, _ := delete_key(&svc.due, string(run_id)); key != "" do delete(key, runtime.heap_allocator())
}

@(private)
now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
schedule :: proc(svc: ^Service, run_id: domain.App_Run_ID, next: Next) {
	delay: i64
	switch next {
	case .Now, .Done: delay = 0
	case .Soon: delay = SOON_MS
	case .Later: delay = LATER_MS
	}
	if delay == 0 {
		nudge(svc, run_id)
		return
	}
	heap := runtime.heap_allocator()
	sync.mutex_guard(&svc.mu)
	if svc.due == nil do svc.due = make(map[string]i64, 16, heap)
	if string(run_id) not_in svc.due do svc.due[strings.clone(string(run_id), heap)] = now_ms() + delay
	else do svc.due[string(run_id)] = now_ms() + delay
}

@(private)
Work :: struct {
	svc:    ^Service,
	bridge: string,
	runs:   [dynamic][2]string, // owner, run id
}

// dispatch starts a worker for every bridge with due runs and no worker. The caller's allocators are
// its own; everything a worker keeps is on the process heap.
@(private)
dispatch :: proc(svc: ^Service) {
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return
	runs, err := uow.repos.apps.run_list_open(uow.repos.apps.ctx, OPEN_RUNS_MAX)
	tx_end(&uow)
	if err.code != .None do return
	heap := runtime.heap_allocator()
	works := make([dynamic]^Work)
	{
		sync.mutex_guard(&svc.mu)
		if svc.busy == nil do svc.busy = make(map[string]bool, 16, heap)
		now := now_ms()
		next: for run in runs {
			if svc.due[string(run.run_id)] > now do continue // absent is 0
			bridge := string(run.bridge_id)
			work: ^Work
			for candidate in works do if candidate.bridge == bridge do work = candidate
			if work == nil {
				if bridge in svc.busy do continue next
				work = new(Work, heap)
				work.svc, work.bridge = svc, strings.clone(bridge, heap)
				work.runs = make([dynamic][2]string, heap)
				svc.busy[strings.clone(bridge, heap)] = true
				append(&works, work)
			}
			append(&work.runs, [2]string{strings.clone(string(run.owner_user_id), heap), strings.clone(string(run.run_id), heap)})
		}
	}
	for work in works {
		context.allocator = runtime.heap_allocator()
		if thread.create_and_start_with_data(work, worker, self_cleanup = true) == nil do work_done(work)
	}
}

@(private)
worker :: proc(data: rawptr) {
	work := (^Work)(data)
	for pair in work.runs {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do break
		context.allocator, context.temp_allocator = virtual.arena_allocator(&scratch), virtual.arena_allocator(&scratch)
		run_id := domain.App_Run_ID(pair[1])
		next := Next.Now
		// A few steps at once, so a start does not wait a tick for each.
		for _ in 0 ..< 4 {
			next = reconcile_run(work.svc, domain.User_ID(pair[0]), run_id)
			if next != .Now do break
		}
		schedule(work.svc, run_id, next)
		virtual.arena_destroy(&scratch)
	}
	work_done(work)
}

@(private)
work_done :: proc(work: ^Work) {
	heap := runtime.heap_allocator()
	{
		sync.mutex_guard(&work.svc.mu)
		if key, _ := delete_key(&work.svc.busy, work.bridge); key != "" do delete(key, heap)
	}
	for pair in work.runs {
		delete(pair[0], heap)
		delete(pair[1], heap)
	}
	delete(work.runs)
	delete(work.bridge, heap)
	free(work, heap)
}

@(private)
worker_busy :: proc(svc: ^Service) -> bool {
	sync.mutex_guard(&svc.mu)
	return len(svc.busy) > 0
}

// reconcile_loop runs for the life of the process.
reconcile_loop :: proc(svc: ^Service) {
	for {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) == nil {
			allocator, temp := context.allocator, context.temp_allocator
			context.allocator, context.temp_allocator = virtual.arena_allocator(&scratch), virtual.arena_allocator(&scratch)
			dispatch(svc)
			context.allocator, context.temp_allocator = allocator, temp
			virtual.arena_destroy(&scratch)
		}
		time.sleep(TICK)
	}
}
