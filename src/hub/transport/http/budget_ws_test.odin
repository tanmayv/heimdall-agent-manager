package http

// Budgets Q2a (design Q0 section 4): WebSocket admission through ws_admit and the
// user socket table. A loopback pair stands in for each browser socket: what must hold
// is the admission decision, the bus state and the close frame that reaches the peer.

import "core:net"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import budgets "odin_test:hub/service/budgets"
import events "odin_test:hub/service/events"
import budget "odin_test:lib/budget"

@(private = "file")
Ws_Pair :: struct {
	listener, peer, hub: net.TCP_Socket,
}

@(private = "file")
ws_pair :: proc(t: ^testing.T) -> (p: Ws_Pair, ok: bool) {
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil, "listen") do return
	bound, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil, "bound endpoint") { net.close(listener); return }
	peer, de := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	if !testing.expect(t, de == nil, "dial") { net.close(listener); return }
	hub, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil, "accept") { net.close(peer); net.close(listener); return }
	return Ws_Pair{listener, peer, hub}, true
}

@(private = "file")
ws_pair_close :: proc(p: ^Ws_Pair) {
	net.close(p.hub)
	net.close(p.peer)
	net.close(p.listener)
}

Ws_Test_Frames :: struct {
	texts:        int,
	text:         string, // the last text frame (temp memory)
	closed:       bool,
	close_code:   int,
	close_reason: string, // temp memory
}

// ws_test_read_until_close reads unmasked server frames from the peer until a close
// frame arrives or nothing more comes within the timeout.
@(private = "file")
ws_test_read_until_close :: proc(peer: net.TCP_Socket, timeout := 2 * time.Second) -> (f: Ws_Test_Frames) {
	_ = net.set_option(peer, .Receive_Timeout, 200 * time.Millisecond)
	data := make([dynamic]u8, context.temp_allocator)
	deadline := time.tick_now()
	buf: [4096]u8
	for time.tick_since(deadline) < timeout {
		n, err := net.recv_tcp(peer, buf[:])
		if n > 0 do append(&data, ..buf[:n])
		// Walk the complete frames received so far.
		f = {}
		i := 0
		for i + 2 <= len(data) {
			opcode := data[i] & 0x0f
			length := int(data[i + 1] & 0x7f)
			head := 2
			if length == 126 {
				if i + 4 > len(data) do break
				length = int(data[i + 2]) << 8 | int(data[i + 3])
				head = 4
			} else if length == 127 {
				if i + 10 > len(data) do break
				length = 0
				for k in 0 ..< 8 do length = length << 8 | int(data[i + 2 + k])
				head = 10
			}
			if i + head + length > len(data) do break
			payload := data[i + head:i + head + length]
			switch opcode {
			case 0x1:
				f.texts += 1
				f.text = string(payload)
			case 0x8:
				f.closed = true
				if len(payload) >= 2 {
					f.close_code = int(payload[0]) << 8 | int(payload[1])
					f.close_reason = string(payload[2:])
				}
			}
			i += head + length
		}
		if f.closed do return
		if n <= 0 && err != nil && err != net.TCP_Recv_Error.Timeout && err != net.TCP_Recv_Error.Would_Block do return
	}
	return
}

@(private = "file")
ws_test_catalog :: proc(t: ^testing.T, c: ^budgets.Catalog, settings: string, lookup: budget.Limit_Lookup = {}) {
	budgets.catalog_init(c, lookup)
	ok, message := budgets.apply_settings(c, settings)
	testing.expect(t, ok, message)
}

Ws_Test_User :: struct {
	pair:   Ws_Pair,
	handle: events.User_WS_Handle,
}

// ws_test_user_connect is user_ws_upgrade_handler's admission and attach, without the
// HTTP stack: ws_admit (ws.connect, ws.user, evict-oldest) and then attach with the lease.
@(private = "file")
ws_test_user_connect :: proc(t: ^testing.T, bus: ^events.User_Event_Bus, owner: string) -> (u: Ws_Test_User, admitted: bool, attach: events.User_WS_Attach_Result) {
	ok: bool
	u.pair, ok = ws_pair(t)
	if !ok do return
	lease, in_ := ws_admit(.User, owner, u.pair.hub, user_ws_evictor(bus))
	defer budget.release(&lease)
	if !in_ do return u, false, .Ready_Failed
	u.handle, attach = events.user_ws_attach(bus, owner, u.pair.hub, &lease)
	return u, true, attach
}

// Q0 12.1: 300 sockets from one owner leave a second owner connected. ws.user (8 per
// owner) evicts the same owner's OLDEST socket with 4409 each time, never another owner's.
@(test)
test_budget_ws_user_300_sockets_evict_oldest_of_same_owner_only :: proc(t: ^testing.T) {
	c: budgets.Catalog
	// ws.connect is tested on its own below; here it would refuse after its burst of 60.
	ws_test_catalog(t, &c, `{"ws.connect":{"mode":"off"}}`)
	defer budgets.catalog_destroy(&c)
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	budget.scope_begin(&c, "127.0.0.1", long_lived = true)
	defer _ = budget.scope_end()

	bob, bob_in, bob_attach := ws_test_user_connect(t, &bus, "bob")
	defer ws_pair_close(&bob.pair)
	if !testing.expect(t, bob_in && bob_attach == .Attached, "bob is admitted") do return

	open := make([dynamic]Ws_Test_User, context.temp_allocator)
	defer for &u in open {
		events.user_ws_detach(&bus, u.handle)
		ws_pair_close(&u.pair)
	}
	limit := c.ws_user.max
	evicted_ok := 0
	for k in 0 ..< 300 {
		u, in_, attach := ws_test_user_connect(t, &bus, "alice")
		if !testing.expectf(t, in_ && attach == .Attached, "alice socket %d is admitted (in=%v attach=%v)", k, in_, attach) {
			ws_pair_close(&u.pair)
			return
		}
		append(&open, u)
		if len(open) > limit {
			oldest := open[0]
			ordered_remove(&open, 0)
			f := ws_test_read_until_close(oldest.pair.peer)
			if f.closed && f.close_code == events.USER_WS_CLOSE_REPLACED && f.close_reason == "replaced" do evicted_ok += 1
			// The evicted reader exits late with its now stale handle: a no-op.
			events.user_ws_detach(&bus, oldest.handle)
			ws_pair_close(&oldest.pair)
		}
		testing.expect(t, events.user_ws_owner_count(&bus, "alice") <= limit, "alice never holds more than her cap")
	}
	testing.expect_value(t, evicted_ok, 300 - limit)
	testing.expect_value(t, bus.evictions, 300 - limit)
	testing.expect_value(t, events.user_ws_owner_count(&bus, "alice"), limit)
	testing.expect_value(t, budget.usage(c.ws_user, budget.owner("alice")), limit)
	testing.expect_value(t, events.user_ws_owner_count(&bus, "bob"), 1)
	testing.expect_value(t, budget.usage(c.ws_user, budget.owner("bob")), 1)

	// Bob is not only listed but live: his ready, then an event published to him.
	events.publish_raw_to_user(&bus, "bob", `{"type":"probe"}`)
	_ = net.set_option(bob.pair.peer, .Receive_Timeout, 2 * time.Second)
	f := ws_test_read_until_close(bob.pair.peer, 500 * time.Millisecond)
	testing.expect(t, !f.closed, "bob's socket was never closed")
	testing.expect_value(t, f.texts, 2)
	testing.expect(t, strings.contains(f.text, `"probe"`), "bob received the event")
}

// The global table full refuses the newcomer with 1013 and evicts nobody, also when the
// newcomer's owner has sockets of their own (only the per-owner cap evicts).
@(test)
test_budget_ws_user_global_full_refuses_1013 :: proc(t: ^testing.T) {
	c: budgets.Catalog
	ws_test_catalog(t, &c, `{"ws.connect":{"mode":"off"},"ws.user":{"global":4}}`)
	defer budgets.catalog_destroy(&c)
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	testing.expect(t, events.user_ws_bus_configure(&bus, c.ws_user.global), "the table is sized before the first attach")
	budget.scope_begin(&c, "127.0.0.1", long_lived = true)
	defer _ = budget.scope_end()

	owners := [4]string{"u0", "u1", "u2", "u2"}
	users: [4]Ws_Test_User
	defer for &u in users {
		events.user_ws_detach(&bus, u.handle)
		ws_pair_close(&u.pair)
	}
	for owner, k in owners {
		in_: bool
		attach: events.User_WS_Attach_Result
		users[k], in_, attach = ws_test_user_connect(t, &bus, owner)
		testing.expect(t, in_ && attach == .Attached, "a seat in the table")
	}
	for owner in ([]string{"u3", "u2"}) {
		u, in_, _ := ws_test_user_connect(t, &bus, owner)
		testing.expectf(t, !in_, "%s is refused: the table is full", owner)
		f := ws_test_read_until_close(u.pair.peer)
		testing.expect_value(t, f.close_code, WS_CLOSE_TRY_AGAIN_LATER)
		testing.expectf(t, strings.has_prefix(f.close_reason, "budget ws.user global retry_ms="), "reason %q", f.close_reason)
		testing.expect_value(t, f.texts, 0)
		ws_pair_close(&u.pair)
	}
	testing.expect_value(t, bus.evictions, 0)
	testing.expect_value(t, events.user_ws_owner_count(&bus, "u2"), 2)
	testing.expect_value(t, budget.usage(c.ws_user, budget.owner("u3")), 0)
	testing.expect_value(t, events.user_ws_bus_slots(&bus), 4)
}

@(private = "file")
ws_test_free_plan :: proc(ctx: rawptr, owner: string) -> (rows: []budget.Quota_Row, plan_label: string, ttl_ns: i64, ok: bool) {
	return nil, "Free", 0, true
}

// Kinds other than ws.user refuse the newest socket; a released lease admits again.
// Without plan limits the refusal is close 1013 with the resource; with plan limits it
// is the plan error frame and close 4402 (Q0 9).
@(test)
test_budget_ws_tool_cap_refuses_newest :: proc(t: ^testing.T) {
	for with_plan in ([]bool{false, true}) {
		c: budgets.Catalog
		lookup := budget.Limit_Lookup{lookup = ws_test_free_plan} if with_plan else budget.Limit_Lookup{}
		ws_test_catalog(t, &c, "", lookup)
		budget.scope_begin(&c, "127.0.0.1", long_lived = true)

		leases: [dynamic]budget.Lease
		leases.allocator = context.temp_allocator
		for _ in 0 ..< c.ws_tool.max {
			p, _ := ws_pair(t)
			lease, ok := ws_admit(.Tool, "alice", p.hub)
			testing.expect(t, ok, "under the cap")
			append(&leases, lease)
			ws_pair_close(&p)
		}
		p, _ := ws_pair(t)
		_, refused_ok := ws_admit(.Tool, "alice", p.hub)
		testing.expect(t, !refused_ok, "the fifth tool stream is refused")
		f := ws_test_read_until_close(p.peer)
		if with_plan {
			testing.expect_value(t, f.close_code, 4402)
			testing.expect(t, strings.contains(f.text, `"plan_limit_reached"`) && strings.contains(f.text, `"ws.tool"`), "the plan error frame names the limit")
		} else {
			testing.expect_value(t, f.close_code, WS_CLOSE_TRY_AGAIN_LATER)
			testing.expect_value(t, f.close_reason, "budget ws.tool retry_ms=1000")
		}
		ws_pair_close(&p)
		// Another owner is unaffected.
		q, _ := ws_pair(t)
		other, other_ok := ws_admit(.Tool, "bob", q.hub)
		testing.expect(t, other_ok, "bob has his own cap")
		budget.release(&other)
		ws_pair_close(&q)
		// Closing one of alice's sockets admits a new one.
		budget.release(&leases[0])
		r, _ := ws_pair(t)
		again, again_ok := ws_admit(.Tool, "alice", r.hub)
		testing.expect(t, again_ok, "a released lease admits again")
		budget.release(&again)
		ws_pair_close(&r)
		for &l in leases do budget.release(&l)
		testing.expect_value(t, budget.usage(c.ws_tool, budget.owner("alice")), 0)
		_ = budget.scope_end()
		budgets.catalog_destroy(&c)
	}
}

// ws.connect (60 per minute per owner, enforced) bounds reconnect loops for every kind.
@(test)
test_budget_ws_connect_rate_refuses_with_1013 :: proc(t: ^testing.T) {
	c: budgets.Catalog
	ws_test_catalog(t, &c, "")
	defer budgets.catalog_destroy(&c)
	testing.expect_value(t, c.ws_connect.mode, budget.Mode.Enforce)
	budget.scope_begin(&c, "127.0.0.1", long_lived = true)
	defer _ = budget.scope_end()
	for k in 0 ..< 60 {
		p, _ := ws_pair(t)
		lease, ok := ws_admit(.Pane, "alice", p.hub)
		testing.expectf(t, ok, "connect %d is within the burst", k)
		budget.release(&lease)
		ws_pair_close(&p)
	}
	p, _ := ws_pair(t)
	defer ws_pair_close(&p)
	_, ok := ws_admit(.Pane, "alice", p.hub)
	testing.expect(t, !ok, "the 61st connect in a minute is refused")
	f := ws_test_read_until_close(p.peer)
	testing.expect_value(t, f.close_code, WS_CLOSE_TRY_AGAIN_LATER)
	testing.expectf(t, strings.has_prefix(f.close_reason, "budget ws.connect retry_ms="), "reason %q", f.close_reason)
	// The scope is paid by the owner: not charged to the IP, not counted as unmetered.
	testing.expect(t, budget.scope().owner_charged, "the owner paid for the upgrade")
}

// Leases are released on every exit path of the user socket: a full table (the lease
// stays with the handler), a detach, a slot released by the bus (publisher or removal),
// and an eviction (the lease moves to the newcomer, so the count stays exact).
@(test)
test_budget_ws_user_lease_released_on_every_exit :: proc(t: ^testing.T) {
	c: budgets.Catalog
	ws_test_catalog(t, &c, `{"ws.connect":{"mode":"off"}}`)
	defer budgets.catalog_destroy(&c)
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	events.user_ws_bus_configure(&bus, 1)
	budget.scope_begin(&c, "127.0.0.1", long_lived = true)
	defer _ = budget.scope_end()
	alice, bob := budget.owner("alice"), budget.owner("bob")

	b, b_in, b_attach := ws_test_user_connect(t, &bus, "bob")
	defer ws_pair_close(&b.pair)
	testing.expect(t, b_in && b_attach == .Attached, "bob takes the only slot")
	testing.expect_value(t, budget.usage(c.ws_user, bob), 1)

	// Table full in the bus (the budget's own ceiling is larger): the handler keeps the
	// lease and its deferred release returns it.
	a, a_in, a_attach := ws_test_user_connect(t, &bus, "alice")
	testing.expect(t, a_in && a_attach == .Slots_Full, "admitted by the budget, refused by the table")
	testing.expect_value(t, budget.usage(c.ws_user, alice), 0)
	ws_pair_close(&a.pair)

	// Detach (the reader's exit) releases bob's lease with the slot.
	events.user_ws_detach(&bus, b.handle)
	testing.expect_value(t, budget.usage(c.ws_user, bob), 0)

	// A slot the bus releases itself (user_ws_remove, as a publisher dropping a dead peer)
	// releases the lease too; the late detach is then a no-op.
	a2, in2, at2 := ws_test_user_connect(t, &bus, "alice")
	defer ws_pair_close(&a2.pair)
	testing.expect(t, in2 && at2 == .Attached, "alice attaches")
	testing.expect_value(t, budget.usage(c.ws_user, alice), 1)
	events.user_ws_remove(&bus, a2.handle.idx)
	testing.expect_value(t, budget.usage(c.ws_user, alice), 0)
	events.user_ws_detach(&bus, a2.handle)
	testing.expect_value(t, budget.usage(c.ws_user, alice), 0)
	testing.expect_value(t, c.ws_user.global_used, 0)
}

// Tunnels: every relayed request takes http.tunnel from the owner; a WebSocket also holds
// one ws.tunnel unit until it ends.
@(test)
test_budget_tunnel_admit_charges_owner :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator // refusal bodies
	c: budgets.Catalog
	ws_test_catalog(t, &c, `{"ws.tunnel":{"mode":"enforce","max":1}}`)
	defer budgets.catalog_destroy(&c)
	budget.scope_begin(&c, "127.0.0.1", long_lived = true)
	defer _ = budget.scope_end()
	owner := contracts.Auth_Context{user_id = "alice"}

	plain, ok, _ := budget_tunnel_admit(owner, false, "req")
	testing.expect(t, ok && !plain.held, "a plain request holds no stream")
	testing.expect(t, budget.scope().owner_charged, "the owner paid, not the IP")

	stream, ws_ok, _ := budget_tunnel_admit(owner, true, "req")
	testing.expect(t, ws_ok && stream.held, "a WebSocket holds one ws.tunnel unit")
	testing.expect_value(t, budget.usage(c.ws_tunnel, budget.owner("alice")), 1)
	_, second_ok, refusal := budget_tunnel_admit(owner, true, "req")
	testing.expect(t, !second_ok, "over the stream cap")
	testing.expect_value(t, refusal.status, 429)
	budget.release(&stream)
	testing.expect_value(t, budget.usage(c.ws_tunnel, budget.owner("alice")), 0)
}
