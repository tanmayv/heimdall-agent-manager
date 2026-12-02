#+build !windows
package appstream

import "base:runtime"
import "core:net"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import budget "odin_test:lib/budget"

@(private = "file")
relay_test_clock: i64 // atomic, used only by the loopback stall test

// Exercise the real endpoint's zero-credit wait for ten wall-clock seconds. The
// bucket clock is frozen independently, so a scheduler hiccup cannot leak credit.
@(test)
test_relay_throttling_stall_keeps_endpoint_alive :: proc(t: ^testing.T) {
	WINDOW :: contracts.APP_STREAM_WINDOW_BYTES
	SIZE :: WINDOW + 8192
	reg: budget.Registry
	budget.registry_init(&reg)
	defer budget.registry_destroy(&reg)
	sync.atomic_store(&relay_test_clock, i64(time.Second))
	reg.now_ns = proc() -> i64 { return sync.atomic_load(&relay_test_clock) }
	resource := budget.declare(&reg, {name = "relay.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = WINDOW, burst = WINDOW, on_full = .Delay, mode = .Enforce})
	svc: Service
	service_start(&svc, proc(_: ^Service, conn: net.TCP_Socket) {
		buf: [4096]byte
		for off := 0; off < SIZE; off += len(buf) {
			pattern(buf[:], u64(off))
			if !send_all(conn, buf[:]) do return
		}
	})
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port, resource)
	defer harness_stop(&h)
	c := harness_connect(&h)
	defer net.close(c)
	_ = net.set_option(c, .Receive_Timeout, 3 * time.Second)
	got: [4096]byte
	want: [4096]byte
	for off := 0; off < WINDOW; off += len(got) {
		n, err := recv_exact(c, got[:])
		if !testing.expectf(t, err == nil && n == len(got), "initial window stopped at %d: %v", off, err) do return
		pattern(want[:], u64(off))
		if !testing.expect(t, got == want, "bytes changed in the initial window") do return
	}
	_ = net.set_option(c, .Receive_Timeout, 10 * time.Second)
	started := time.tick_now()
	n, err := net.recv_tcp(c, got[:])
	if !testing.expectf(t, n == 0 && (err == .Would_Block || err == .Timeout) && time.tick_since(started) >= 10 * time.Second,
		"no data, EOF or reset should occur during the stall: %d %v", n, err) {
		return
	}
	sync.atomic_add(&relay_test_clock, i64(2 * time.Second))
	_ = net.set_option(c, .Receive_Timeout, 3 * time.Second)
	for off := WINDOW; off < SIZE; off += len(got) {
		n, err := recv_exact(c, got[:])
		if !testing.expectf(t, err == nil && n == len(got), "transfer failed after refill at %d: %v", off, err) do return
		pattern(want[:], u64(off))
		if !testing.expect(t, got == want, "bytes changed after the stall") do return
	}
	_ = net.shutdown(c, .Send)
	n, err = net.recv_tcp(c, got[:])
	testing.expectf(t, n == 0 && err == nil, "expected graceful EOF, got %d %v", n, err)
	testing.expect_value(t, endpoints_stats(&h.a).aborted + endpoints_stats(&h.b).aborted, 0)
}

@(private = "file")
credit_fixture_now: i64 // set only on the thread driving the manual ticks

@(private = "file")
Credit_Fixture :: struct {
	r: Relay,
	mu: sync.Mutex,
	changed: sync.Cond,
	grants: [3]int,
	payload: int,
	closes: int,
	wrong_generation: bool,
	stalled, resume: bool,
}

@(private = "file")
credit_fixture_init :: proc(f: ^Credit_Fixture, r: ^budget.Resource) {
	relay_init(&f.r, f, proc(_: rawptr, bridge, _, _: string, _: i64) -> (string, int, string, string) {
		return "target", 7, "other" if bridge == "B" else "busy", ""
	}, proc(ctx: rawptr, _: string, text: string) -> bool {
		f := (^Credit_Fixture)(ctx)
		c, _ := contracts.app_stream_control_decode(text)
		if c.type == contracts.APP_STREAM_CLOSE_FRAME do f.closes += 1
		return true
	}, proc(ctx: rawptr, _: string, data: []byte) -> bool {
		f := (^Credit_Fixture)(ctx)
		_, payload, ok := contracts.app_stream_data_decode(data)
		f.payload += len(payload)
		return ok
	})
	relay_enable_credit(&f.r, r, proc(ctx: rawptr, bridge: string, gen: int, text: string) -> bool {
		f := (^Credit_Fixture)(ctx)
		c, ok := contracts.app_stream_control_decode(text)
		if !ok || c.type != contracts.APP_STREAM_WINDOW_FRAME do return false
		idx := 0 if bridge == "A0" else 1 if bridge == "A1" else 2
		sync.mutex_guard(&f.mu)
		if gen != 3 do f.wrong_generation = true
		if idx == 0 && !f.resume {
			f.stalled = true
			sync.cond_broadcast(&f.changed)
			for !f.resume do sync.cond_wait(&f.changed, &f.mu)
		}
		f.grants[idx] += c.bytes
		sync.cond_broadcast(&f.changed)
		return true
	}, start_tick = false)
}

@(private = "file")
credit_fixture_batch :: proc(f: ^Credit_Fixture, bridge, sid: string, n: int) {
	ctrl :: proc(f: ^Credit_Fixture, bridge: string, gen: int, c: contracts.App_Stream_Control_Wire) {
		_ = relay_handle_text(&f.r, bridge, gen, contracts.app_stream_control_encode(c, context.temp_allocator))
	}
	ctrl(f, bridge, 3, {type = contracts.APP_STREAM_OPEN_FRAME, stream_id = "o", run_id = "run", service = "srv", generation = 1})
	ctrl(f, "target", 7, {type = contracts.APP_STREAM_OPENED_FRAME, stream_id = sid})
	data := make([]byte, n, context.temp_allocator)
	_ = relay_handle_binary(&f.r, bridge, 3, contracts.app_stream_data_encode("o", data, context.temp_allocator))
	ctrl(f, "target", 7, {type = contracts.APP_STREAM_WINDOW_FRAME, stream_id = sid, bytes = n})
}

@(private = "file")
credit_fixture_wait :: proc(f: ^Credit_Fixture, n: [3]int, stalled: bool) -> bool {
	sync.mutex_guard(&f.mu)
	for f.grants != n || (stalled && !f.stalled) {
		if !sync.cond_wait_with_timeout(&f.changed, &f.mu, time.Second) do return false
	}
	return true
}

// The tick has a known refill rate and two busy siblings. Blocking the writer
// on A0 cannot delay B's exact solo rate or prevent A1 from getting its turn.
@(test)
test_relay_owner_credit_isolation_and_sibling_turns :: proc(t: ^testing.T) {
	reg: budget.Registry
	budget.registry_init(&reg)
	defer budget.registry_destroy(&reg)
	credit_fixture_now = i64(time.Second)
	reg.now_ns = proc() -> i64 { return credit_fixture_now }
	r := budget.declare(&reg, {name = "relay.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 4000, burst = 100, on_full = .Delay, mode = .Enforce})
	f: Credit_Fixture
	credit_fixture_init(&f, r)
	defer relay_destroy(&f.r)
	defer {
		sync.mutex_guard(&f.mu)
		f.resume = true
		sync.cond_broadcast(&f.changed)
	}
	credit_fixture_batch(&f, "A0", "h1", 300)
	credit_fixture_batch(&f, "A1", "h2", 300)
	credit_fixture_batch(&f, "B", "h3", 300)
	testing.expect_value(t, f.payload, 900)
	testing.expect_value(t, f.grants, [3]int{})
	credit_fixture_now += i64(50 * time.Millisecond) // repay 100 B debt, then grant 100 B to each owner
	relay_credit_tick(&f.r)
	if !testing.expect(t, credit_fixture_wait(&f, {0, 0, 100}, true), "B should get its first 100 B while A0 is stuck") do return
	credit_fixture_now += i64(RELAY_CREDIT_TICK)
	relay_credit_tick(&f.r)
	if !testing.expect(t, credit_fixture_wait(&f, {0, 100, 200}, true), "B keeps its cadence and A1 gets a turn") do return
	credit_fixture_now += i64(RELAY_CREDIT_TICK)
	relay_credit_tick(&f.r)
	if !testing.expect(t, credit_fixture_wait(&f, {0, 100, 300}, true), "B completes without A0's writer") do return
	for _ in 0 ..< 3 {
		credit_fixture_now += i64(RELAY_CREDIT_TICK)
		relay_credit_tick(&f.r)
	}
	{
		sync.mutex_guard(&f.mu)
		f.resume = true
		sync.cond_broadcast(&f.changed)
	}
	testing.expect(t, credit_fixture_wait(&f, {300, 300, 300}, true), "credit is conserved, including coalesced credit")
	testing.expect_value(t, f.closes, 0)
	busy := budget.account_get(&reg, budget.owner("busy"))
	defer budget.account_put(busy)
	other := budget.account_get(&reg, budget.owner("other"))
	defer budget.account_put(other)
	testing.expect_value(t, busy.cells[r.id].used, u64(600))
	testing.expect_value(t, other.cells[r.id].used, u64(300))
	testing.expect(t, !f.wrong_generation)
	testing.expect_value(t, relay_count(&f.r), 3)
}

@(test)
test_relay_observe_passes_exact_credit_without_delay :: proc(t: ^testing.T) {
	reg: budget.Registry
	budget.registry_init(&reg)
	defer budget.registry_destroy(&reg)
	r := budget.declare(&reg, {name = "relay.bytes", kind = .Rate, unit = "byte", scope = .Owner, rate = 0, burst = 1, on_full = .Delay, mode = .Observe})
	f := Credit_Fixture{resume = true}
	credit_fixture_init(&f, r)
	defer relay_destroy(&f.r)
	credit_fixture_batch(&f, "A0", "h1", 300)
	testing.expect_value(t, f.payload, 300)
	testing.expect_value(t, f.grants[0], 300)
	testing.expect_value(t, len(f.r.credit.waiters), 0)
	testing.expect_value(t, len(f.r.credit.senders), 0)
	// The peer's close can overtake the last return. Those bytes still
	// crossed the relay, and it must not invent or wait for another window.
	data := make([]byte, 125, context.temp_allocator)
	_ = relay_handle_binary(&f.r, "A0", 3, contracts.app_stream_data_encode("o", data, context.temp_allocator))
	_ = relay_handle_text(&f.r, "A0", 3, contracts.app_stream_control_encode({
		type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = "o", reason = contracts.APP_STREAM_DONE,
	}, context.temp_allocator))
	testing.expect_value(t, f.payload, 425)
	testing.expect_value(t, f.grants[0], 300)
	testing.expect_value(t, relay_count(&f.r), 0)
	a := budget.account_get(&reg, budget.owner("busy"))
	defer budget.account_put(a)
	testing.expect_value(t, a.cells[r.id].used, u64(425))
}
