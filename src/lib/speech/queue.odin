package speech

import "core:sync"
import "core:time"

Queue_Priority :: enum { Voice_Note, Live_Call }
NOTE_QUEUE_TIMEOUT :: 60 * time.Second
QUEUE_CAPACITY :: 32

Queue :: struct {
	mu: sync.Mutex,
	changed: sync.Cond,
	active: bool,
	waiters: [QUEUE_CAPACITY]^Waiter,
	count: int,
}

@(private)
Waiter :: struct {
	priority: Queue_Priority,
	enqueued: time.Tick,
}

@(private)
queue_head :: proc(q: ^Queue) -> ^Waiter {
	if q.count == 0 do return nil
	for w in q.waiters[:q.count] do if w.priority == .Live_Call do return w
	return q.waiters[0]
}

@(private)
queue_remove :: proc(q: ^Queue, waiter: ^Waiter) {
	for w, i in q.waiters[:q.count] {
		if w != waiter do continue
		copy(q.waiters[i:], q.waiters[i+1:q.count])
		q.count -= 1
		q.waiters[q.count] = nil
		break
	}
	sync.cond_broadcast(&q.changed)
}

// Acquire one engine slot. Live jobs jump ahead of waiting notes without
// interrupting a transfer in progress. Each caller that succeeds must release.
queue_acquire :: proc(q: ^Queue, priority: Queue_Priority, flag: ^bool = nil,
                      timeout := NOTE_QUEUE_TIMEOUT) -> Speech_Error {
	sync.mutex_guard(&q.mu)
	if q.count >= QUEUE_CAPACITY do return "voice_queue_full"
	waiter := Waiter{priority, time.tick_now()}
	q.waiters[q.count] = &waiter
	q.count += 1
	sync.cond_broadcast(&q.changed)
	defer queue_remove(q, &waiter)
	for {
		if cancelled(flag) do return "aborted"
		left := timeout-time.tick_since(waiter.enqueued)
		if left <= 0 do return "voice_queue_timeout"
		if !q.active && queue_head(q) == &waiter {
			q.active = true
			return ""
		}
		// Only cancellable callers need a periodic wake independent of the slot.
		if flag != nil do left = min(left, 100*time.Millisecond)
		_ = sync.cond_wait_with_timeout(&q.changed, &q.mu, left)
	}
}

// Advisory work must not jump the queue or wait for an occupied engine.
queue_try_acquire :: proc(q: ^Queue, flag: ^bool = nil) -> bool {
	sync.mutex_guard(&q.mu)
	if q.active || q.count != 0 || cancelled(flag) do return false
	q.active = true
	return true
}

queue_release :: proc(q: ^Queue) {
	sync.mutex_guard(&q.mu)
	q.active = false
	sync.cond_broadcast(&q.changed)
}
