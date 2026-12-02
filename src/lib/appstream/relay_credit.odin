package appstream

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import budget "odin_test:lib/budget"

// Credit is pinned to the generation it was earned on. Stream ids can be
// reused as soon as a bridge reconnects.
Send_Credit_Proc :: proc(ctx: rawptr, bridge_id: string, connection: int, text: string) -> bool

@(private)
Credit_End :: struct {
	stream: ^Relay_Stream,
	side: int,
}

@(private)
Credit_Sender :: struct {
	relay: ^Relay,
	key, bridge: string,
	connection: int,
	ends: [dynamic]Credit_End,
	running: bool,
}

@(private)
Credit_State :: struct {
	waiters: [dynamic]Credit_End,
	waiting: map[^budget.Account]int,
	senders: map[string]^Credit_Sender,
	tick: ^thread.Thread,
	wake: sync.Cond,
	stop: bool,
}

RELAY_CREDIT_TICK :: 25 * time.Millisecond

// relay_enable_credit configures byte metering before publishing the relay to
// connection readers. Tests can drive the same tick with a controlled clock.
relay_enable_credit :: proc(r: ^Relay, resource: ^budget.Resource, send: Send_Credit_Proc, start_tick := true) {
	heap := runtime.heap_allocator()
	r.bytes_budget = resource
	r.send_credit = send
	r.credit.waiters = make([dynamic]Credit_End, heap)
	r.credit.waiting = make(map[^budget.Account]int, heap)
	r.credit.senders = make(map[string]^Credit_Sender, heap)
	if start_tick do r.credit.tick = thread.create_and_start_with_data(r, relay_credit_loop, self_cleanup = false)
}

// Stop after the bridge readers have drained, before destroying budgets or the
// connection registry. Never join while holding the mutex a sender must take.
relay_destroy :: proc(r: ^Relay) {
	{
		sync.mutex_guard(&r.mu)
		r.credit.stop = true
		sync.cond_broadcast(&r.credit.wake)
	}
	if r.credit.tick != nil {
		thread.join(r.credit.tick)
		thread.destroy(r.credit.tick)
	}
	sync.mutex_guard(&r.mu)
	for len(r.credit.senders) > 0 {
		idle: ^Credit_Sender
		for _, sender in r.credit.senders {
			if !sender.running {
				idle = sender
				break
			}
		}
		if idle != nil do relay_drop_sender(idle)
		else do sync.cond_wait(&r.credit.wake, &r.mu)
	}
	for len(r.ends) > 0 {
		for _, st in r.ends {
			relay_remove(r, st)
			relay_free(st)
			break
		}
	}
	delete(r.credit.waiters)
	delete(r.credit.waiting)
	delete(r.credit.senders)
	delete(r.ends)
	delete(r.runs)
}

@(private)
relay_credit_loop :: proc(ctx: rawptr) {
	r := (^Relay)(ctx)
	for {
		{
			sync.mutex_guard(&r.mu)
			for !r.credit.stop && len(r.credit.waiters) == 0 && len(r.credit.senders) == 0 {
				sync.cond_wait(&r.credit.wake, &r.mu)
			}
			if r.credit.stop do return
			started := time.tick_now()
			for !r.credit.stop {
				left := RELAY_CREDIT_TICK - time.tick_since(started)
				if left <= 0 do break
				_ = sync.cond_wait_with_timeout(&r.credit.wake, &r.mu, left)
			}
			if r.credit.stop do return
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		relay_credit_tick(r)
	}
}

// The tick never takes a connection writer lock or sends a frame. Quota
// refresh can touch the DB, so it also runs outside the relay lock.
@(private)
relay_credit_tick :: proc(r: ^Relay) {
	owners := make(map[string]bool, context.temp_allocator)
	{
		sync.mutex_guard(&r.mu)
		for e in r.credit.waiters {
			if e.stream.owner not_in owners do owners[strings.clone(e.stream.owner, context.temp_allocator)] = true
		}
	}
	for owner in owners {
		budget.account_put(budget.account_get(r.bytes_budget.registry, budget.owner(owner)))
	}
	served := make([dynamic]Credit_End, context.temp_allocator)
	sync.mutex_guard(&r.mu)
	if r.credit.stop do return
	waiters := &r.credit.waiters
	keep := 0
	for e in waiters^ {
		st, i := e.stream, e.side
		granted, _ := budget.reserve_account(r.bytes_budget, st.account, st.withheld[i], meter = false)
		st.withheld[i] -= granted
		if granted > 0 do relay_queue_credit(r, e, granted)
		if st.withheld[i] == 0 {
			relay_unwait(r, st)
		} else if granted > 0 {
			// Move served streams behind unserved siblings. New returns from
			// this owner join at the back rather than jumping the waiters.
			append(&served, e)
		} else {
			waiters^[keep] = e
			keep += 1
		}
	}
	resize(waiters, keep)
	append(waiters, ..served[:])
	for _, sender in r.credit.senders {
		if !sender.running {
			sender.running = thread.create_and_start_with_data(sender, relay_credit_sender, self_cleanup = true) != nil
		}
	}
}

@(private)
relay_unwait :: proc(r: ^Relay, st: ^Relay_Stream) {
	n := r.credit.waiting[st.account]
	if n <= 1 do delete_key(&r.credit.waiting, st.account)
	else do r.credit.waiting[st.account] = n - 1
}

@(private)
relay_queue_credit :: proc(r: ^Relay, e: Credit_End, bytes: int) {
	st, i := e.stream, e.side
	key := end_key(st.bridge[i], st.conn[i], "", context.temp_allocator)
	sender := r.credit.senders[key]
	if sender == nil {
		heap := runtime.heap_allocator()
		sender = new(Credit_Sender, heap)
		sender^ = {relay = r, key = strings.clone(key, heap), bridge = strings.clone(st.bridge[i], heap), connection = st.conn[i], ends = make([dynamic]Credit_End, heap)}
		r.credit.senders[sender.key] = sender
	}
	if st.pending[i] == 0 do append(&sender.ends, e)
	st.pending[i] += bytes
}

@(private)
relay_drop_sender :: proc(sender: ^Credit_Sender) {
	r := sender.relay
	delete_key(&r.credit.senders, sender.key)
	sync.cond_broadcast(&r.credit.wake)
	heap := runtime.heap_allocator()
	delete(sender.ends)
	delete(sender.key, heap)
	delete(sender.bridge, heap)
	free(sender, heap)
}

@(private)
relay_credit_sender :: proc(ctx: rawptr) {
	sender := (^Credit_Sender)(ctx)
	r := sender.relay
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		frame: contracts.App_Stream_Control_Wire
		key: string
		stream_id: u64
		{
			sync.mutex_guard(&r.mu)
			if r.credit.stop || len(sender.ends) == 0 {
				relay_drop_sender(sender)
				return
			}
			e := sender.ends[0]
			ordered_remove(&sender.ends, 0)
			st, i := e.stream, e.side
			bytes := min(st.window, st.pending[i])
			frame = {type = contracts.APP_STREAM_WINDOW_FRAME, stream_id = strings.clone(st.sid[i], context.temp_allocator), bytes = bytes}
			st.pending[i] -= bytes
			if st.pending[i] > 0 do append(&sender.ends, e)
			key = strings.clone(st.key[i], context.temp_allocator)
			stream_id = st.id
		}
		encoded := contracts.app_stream_control_encode(frame, context.temp_allocator)
		sent := r.send_credit(r.ctx, sender.bridge, sender.connection, encoded) if r.send_credit != nil else r.send_text(r.ctx, sender.bridge, encoded)
		if !sent do relay_close_by_key(r, key, contracts.APP_STREAM_REASON_BRIDGE_OFFLINE, stream_id)
	}
}

// No queued work outlives its stream. The sender owns copies of at most one
// in-flight window's identifiers, never a pointer into a detached stream.
@(private)
relay_remove_credit :: proc(r: ^Relay, st: ^Relay_Stream) {
	keep := 0
	for e in r.credit.waiters {
		if e.stream == st {
			relay_unwait(r, st)
			continue
		}
		r.credit.waiters[keep] = e
		keep += 1
	}
	resize(&r.credit.waiters, keep)
	for side in 0 ..< 2 {
		if st.pending[side] == 0 do continue
		key := end_key(st.bridge[side], st.conn[side], "", context.temp_allocator)
		if sender := r.credit.senders[key]; sender != nil {
			for e, i in sender.ends {
				if e.stream == st && e.side == side {
					ordered_remove(&sender.ends, i)
					break
				}
			}
		}
	}
}
