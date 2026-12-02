package speech

import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_speech_queue_precedence_and_expiry :: proc(t: ^testing.T) {
	q: Queue
	if !testing.expect(t, queue_acquire(&q, .Voice_Note) == "") do return
	Job :: struct {
		q: ^Queue,
		priority: Queue_Priority,
		sequence: ^int,
		position: int,
		err: Speech_Error,
	}
	expected := 0
	note := Job{q = &q, priority = .Voice_Note, sequence = &expected}
	live := Job{q = &q, priority = .Live_Call, sequence = &expected}
	work :: proc(raw: rawptr) {
		job := (^Job)(raw)
		job.err = queue_acquire(job.q, job.priority, timeout = 3*time.Second)
		if job.err != "" do return
		job.sequence^ += 1 // the queue slot protects this counter
		job.position = job.sequence^
		queue_release(job.q)
	}
	waiters :: proc(q: ^Queue, n: int) -> bool {
		sync.mutex_guard(&q.mu)
		start := time.tick_now()
		for q.count < n {
			left := 2*time.Second - time.tick_since(start)
			if left <= 0 do return false
			_ = sync.cond_wait_with_timeout(&q.changed, &q.mu, left)
		}
		return true
	}
	note_thread := thread.create_and_start_with_data(&note, work)
	testing.expect(t, waiters(&q, 1))
	live_thread := thread.create_and_start_with_data(&live, work)
	testing.expect(t, waiters(&q, 2))
	testing.expect_value(t, string(queue_acquire(&q, .Voice_Note, timeout = 10*time.Millisecond)), "voice_queue_timeout")
	queue_release(&q)
	thread.join(live_thread)
	thread.destroy(live_thread)
	thread.join(note_thread)
	thread.destroy(note_thread)
	testing.expect_value(t, string(live.err), "")
	testing.expect_value(t, string(note.err), "")
	testing.expect_value(t, live.position, 1)
	testing.expect_value(t, note.position, 2)
	cancelled := true
	testing.expect_value(t, string(queue_acquire(&q, .Live_Call, &cancelled)), "aborted")
	testing.expect(t, queue_acquire(&q, .Voice_Note) == "")
	queue_release(&q)
}
