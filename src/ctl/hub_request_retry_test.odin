package main

import "base:runtime"
import "core:strings"
import "core:testing"
import httpc "odin_test:lib/httpc"

@(private = "file", thread_local) fake_statuses: []int
@(private = "file", thread_local) fake_bodies: []string
@(private = "file", thread_local) fake_calls: int
@(private = "file", thread_local) fake_slept: [dynamic]i64

@(private = "file")
fake_send :: proc(req: httpc.Request, allocator: runtime.Allocator) -> (httpc.Response, httpc.Error) {
	i := min(fake_calls, len(fake_statuses) - 1)
	fake_calls += 1
	body := strings.clone(fake_bodies[i], allocator)
	return httpc.Response{status = fake_statuses[i], body = transmute([]byte)body, _allocator = allocator}, .None
}

@(private = "file")
fake_setup :: proc(statuses: []int, bodies: []string) -> Ctl_Hub {
	fake_statuses, fake_bodies, fake_calls = statuses, bodies, 0
	fake_slept = make([dynamic]i64, context.temp_allocator)
	ctl_hub_send = fake_send
	ctl_retry_sleep = proc(ms: i64) { append(&fake_slept, ms) }
	return ctl_hub_make("http://127.0.0.1:1", "hlat_test")
}

@(private = "file")
fake_teardown :: proc() {
	ctl_hub_send = nil
	ctl_retry_sleep = nil
}

REFUSAL_250 :: `{"error":{"code":"rate_limited","class":"retriable","message":"Too many requests. Retry in 1 second.","retry_after_ms":250}}`

// Budgets Q1: ham-ctl waits out a 429 (retry_after_ms) and repeats the request.
@(test)
test_ctl_hub_fetch_retries_rate_limited :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	hub := fake_setup({429, 429, 200}, {REFUSAL_250, `{"error":{"code":"rate_limited"}}`, `{"data":{}}`})
	defer fake_teardown()
	body, status, ok := ctl_hub_fetch(hub, Ctl_Request{method = .POST, path = {"api", "v1", "tasks"}})
	testing.expect(t, ok)
	testing.expect_value(t, status, 200)
	testing.expect_value(t, body, `{"data":{}}`)
	testing.expect_value(t, fake_calls, 3)
	testing.expect_value(t, len(fake_slept), 2)
	if len(fake_slept) == 2 {
		testing.expect_value(t, fake_slept[0], i64(250))
		testing.expect_value(t, fake_slept[1], i64(CTL_RETRY_AFTER_DEFAULT_MS)) // no retry_after_ms
	}
}

// Bounded: after CTL_RATE_LIMIT_RETRIES the 429 is returned; a long wait is not slept.
@(test)
test_ctl_hub_fetch_rate_limit_retry_is_bounded :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	hub := fake_setup({429}, {REFUSAL_250})
	defer fake_teardown()
	_, status, ok := ctl_hub_fetch(hub, Ctl_Request{method = .GET, path = {"api", "v1", "me"}})
	testing.expect(t, ok)
	testing.expect_value(t, status, 429)
	testing.expect_value(t, fake_calls, CTL_RATE_LIMIT_RETRIES + 1)

	hub = fake_setup({429, 200}, {`{"error":{"code":"rate_limited","retry_after_ms":60000}}`, `{}`})
	body, long_status, _ := ctl_hub_fetch(hub, Ctl_Request{method = .GET, path = {"api", "v1", "me"}})
	testing.expect_value(t, long_status, 429)
	testing.expect(t, strings.contains(body, "60000"))
	testing.expect_value(t, fake_calls, 1)
	testing.expect_value(t, len(fake_slept), 0)
	// Other failures are never retried.
	hub = fake_setup({503, 200}, {`{"error":{"code":"bridge_busy","retry_after_ms":10}}`, `{}`})
	_, busy, _ := ctl_hub_fetch(hub, Ctl_Request{method = .GET, path = {"api", "v1", "me"}})
	testing.expect_value(t, busy, 503)
	testing.expect_value(t, fake_calls, 1)
}
