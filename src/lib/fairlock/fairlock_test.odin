package fairlock

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_fair_lock_schedule :: proc(t: ^testing.T) {
	lock: Fair_Lock
	// A floods the queue, B and anonymous each have one request, and
	// system work has enough arrivals to use up the priority burst.
	a, b, anon := Key{.Owner, "a"}, Key{.Owner, "b"}, Key{.Anonymous, ""}
	waiters := [11]Waiter{
		{key = a}, {key = a}, {key = a}, {key = b}, {key = anon},
		{}, {}, {}, {}, {}, {},
	}
	for &w in waiters do enqueue(&lock, &w)
	order := []int{5, 6, 7, 8, 0, 9, 10, 3, 4, 1, 2}
	// Drive a known queue through actual handoffs, leaving the recipient
	// unscheduled until after a late arriver has tried to take the gate.
	lock.state = QUEUED
	for index in order {
		unlock(&lock)
		if !testing.expect(t, !try_lock(&lock), "cannot barge during handoff") do return
		if !testing.expect(t, sync.sema_wait_with_timeout(&waiters[index].wake, time.Second), "expected waiter was notified") do return
	}
	unlock(&lock)
	free := try_lock(&lock)
	testing.expect(t, free, "an empty queue frees the gate")
	if free do unlock(&lock)
}

@(test)
test_fair_lock_64_threads :: proc(t: ^testing.T) {
	Shared :: struct {
		gate: Fair_Lock,
		start, ready: sync.Sema,
		inside, overlap: int, // atomic
		count: int, // owned by the holder
	}
	shared: Shared
	owners := [8]string{"a", "b", "c", "d", "e", "f", "g", "h"}
	workers: [64]^thread.Thread
	rounds :: 512
	worker :: proc(s: ^Shared, owner: string) {
		sync.sema_post(&s.ready)
		sync.sema_wait(&s.start)
		for _ in 0..<rounds {
			lock(&s.gate, {.Owner, owner})
			if sync.atomic_add(&s.inside, 1) != 0 do sync.atomic_add(&s.overlap, 1)
			s.count += 1
			if try_lock(&s.gate) do sync.atomic_add(&s.overlap, 1)
			sync.atomic_sub(&s.inside, 1)
			unlock(&s.gate)
		}
	}
	lock(&shared.gate, {})
	n := 0
	for &th, i in workers {
		th = thread.create_and_start_with_poly_data2(&shared, owners[i % len(owners)], worker)
		if th == nil do break
		n += 1
	}
	for _ in 0..<n do sync.sema_wait(&shared.ready)
	if n > 0 do sync.sema_post(&shared.start, n)
	unlock(&shared.gate)
	for th in workers[:n] {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect_value(t, n, len(workers))
	testing.expect_value(t, shared.count, n * rounds)
	testing.expect_value(t, sync.atomic_load(&shared.overlap), 0)
	free := try_lock(&shared.gate)
	testing.expect(t, free, "last release returns the gate to idle")
	if free do unlock(&shared.gate)
}
