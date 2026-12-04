#+build !windows
package appstream

// An in-process Hub for the tests: bridge "A" (origin, with a loopback listener standing in for a
// remote-need listener) and bridge "B" (target, dialing the test's service) exchange their real
// frames with the real relay. Each direction between a bridge and the Hub is a pump thread, as the
// bridge's runtime loop and the Hub's reader are in production; frames are encoded and decoded
// exactly as on the WebSocket.

import "base:runtime"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import budget "odin_test:lib/budget"

Harness :: struct {
	relay:         Relay,
	a, b:          Endpoints,
	qmu:           sync.Mutex,
	to_a, to_b:    [dynamic]Out_Item, // Hub -> bridge, not yet taken by that bridge
	stop:          bool, // atomic
	pumps:         [dynamic]^thread.Thread,
	service_port:  int, // what B dials
	refusal:       string, // what the authorizer answers; "" allows
	listener:      net.TCP_Socket, // A's stand-in for a remote-need listener
	listener_port: int,
	acceptor:      ^thread.Thread,
	generation:    i64,
	hop_delay:     time.Duration, // added to each bridge <-> Hub hop, to model distance
	authorized:    int, // atomic: authorize calls
}

harness_start :: proc(h: ^Harness, service_port: int, resource: ^budget.Resource = nil) {
	context.allocator = runtime.heap_allocator()
	h.service_port = service_port
	h.generation = 1
	h.to_a = make([dynamic]Out_Item)
	h.to_b = make([dynamic]Out_Item)
	h.pumps = make([dynamic]^thread.Thread)
	relay_init(&h.relay, h, harness_authorize, harness_send_text, harness_send_binary)
	if resource != nil do relay_enable_credit(&h.relay, resource, nil)
	endpoints_init(&h.a, harness_dial, h)
	endpoints_init(&h.b, harness_dial, h)
	endpoints_hub_connected(&h.a)
	endpoints_hub_connected(&h.b)
	append(&h.pumps, thread.create_and_start_with_poly_data2(h, true, pump_up))
	append(&h.pumps, thread.create_and_start_with_poly_data2(h, false, pump_up))
	append(&h.pumps, thread.create_and_start_with_poly_data2(h, true, pump_down))
	append(&h.pumps, thread.create_and_start_with_poly_data2(h, false, pump_down))
	listener, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	assert(err == nil)
	bound, _ := net.bound_endpoint(listener)
	h.listener, h.listener_port = listener, bound.port
	h.acceptor = thread.create_and_start_with_poly_data(h, harness_accept)
}

// harness_stop ends the pumps and the acceptor, aborts what is left and waits for every stream
// thread, so nothing outlives the test.
harness_stop :: proc(h: ^Harness) {
	sync.atomic_store(&h.stop, true)
	if s, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, h.listener_port}); err == nil do net.close(s)
	thread.join(h.acceptor)
	thread.destroy(h.acceptor)
	net.close(h.listener)
	for t in h.pumps {
		thread.join(t)
		thread.destroy(t)
	}
	endpoints_abort_all(&h.a, contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
	endpoints_abort_all(&h.b, contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
	_ = wait_for(proc(h: ^Harness) -> bool {return endpoints_live_threads(&h.a) == 0 && endpoints_live_threads(&h.b) == 0}, h, 10 * time.Second)
	relay_destroy(&h.relay)
	heap := runtime.heap_allocator()
	for item in h.to_a do delete(item.bytes, heap)
	for item in h.to_b do delete(item.bytes, heap)
	delete(h.to_a)
	delete(h.to_b)
	delete(h.pumps)
}

wait_for :: proc(cond: proc(h: ^Harness) -> bool, h: ^Harness, timeout: time.Duration) -> bool {
	started := time.tick_now()
	for !cond(h) {
		if time.tick_since(started) > timeout do return false
		time.sleep(2 * time.Millisecond)
	}
	return true
}

// harness_connect opens a client connection through the relay, as a program on A would.
harness_connect :: proc(h: ^Harness) -> net.TCP_Socket {
	s, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, h.listener_port})
	assert(err == nil)
	return s
}

@(private = "file")
harness_accept :: proc(h: ^Harness) {
	for {
		client, _, err := net.accept_tcp(h.listener)
		if sync.atomic_load(&h.stop) {
			if err == nil do net.close(client)
			return
		}
		if err != nil do continue
		_ = endpoints_open_origin(&h.a, client, "run_one", "api", sync.atomic_load(&h.generation))
	}
}

@(private = "file")
harness_authorize :: proc(ctx: rawptr, origin_bridge, run_id, service: string, generation: i64) -> (string, int, string, string) {
	h := (^Harness)(ctx)
	sync.atomic_add(&h.authorized, 1)
	if h.refusal != "" do return "", 0, "test_owner", h.refusal
	if origin_bridge != "A" || run_id != "run_one" || service != "api" do return "", 0, "test_owner", contracts.APP_STREAM_REASON_UNDECLARED_NEED
	return "B", 1, "test_owner", ""
}

@(private = "file")
harness_dial :: proc(ctx: rawptr, run_id, service: string, generation: i64) -> (net.TCP_Socket, string) {
	h := (^Harness)(ctx)
	s, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, h.service_port})
	if err != nil do return 0, contracts.APP_STREAM_REASON_CONNECT_FAILED
	return s, ""
}

@(private = "file")
harness_send_text :: proc(ctx: rawptr, bridge_id, text: string) -> bool {
	h := (^Harness)(ctx)
	bytes := make([]byte, len(text), runtime.heap_allocator())
	copy(bytes, text)
	return harness_deliver(h, bridge_id, {false, bytes})
}

@(private = "file")
harness_send_binary :: proc(ctx: rawptr, bridge_id: string, frame: []byte) -> bool {
	h := (^Harness)(ctx)
	if len(frame) > contracts.BRIDGE_WS_HUB_TO_BRIDGE_CHUNK_PAYLOAD_BYTES + 4096 do return false // the Hub's real cap
	bytes := make([]byte, len(frame), runtime.heap_allocator())
	copy(bytes, frame)
	return harness_deliver(h, bridge_id, {true, bytes})
}

@(private = "file")
harness_deliver :: proc(h: ^Harness, bridge_id: string, item: Out_Item) -> bool {
	sync.mutex_guard(&h.qmu)
	switch bridge_id {
	case "A": append(&h.to_a, item)
	case "B": append(&h.to_b, item)
	case:
		delete(item.bytes, runtime.heap_allocator())
		return false
	}
	return true
}

// pump_up: a bridge's outbox to the Hub (the bridge's runtime loop drain + the Hub's reader).
@(private = "file")
pump_up :: proc(h: ^Harness, is_a: bool) {
	e := &h.a if is_a else &h.b
	Up :: struct {h: ^Harness, bridge: string}
	up := Up{h, "A" if is_a else "B"}
	for !sync.atomic_load(&h.stop) {
		more := endpoints_drain(e, 64 * 1024, proc(ctx: rawptr, binary: bool, bytes: []byte) -> bool {
			up := (^Up)(ctx)
			if up.h.hop_delay > 0 do time.sleep(up.h.hop_delay)
			if binary {
				if len(bytes) > 12 * 1024 do return false // the bridge -> Hub edge cap
				_ = relay_handle_binary(&up.h.relay, up.bridge, 1, bytes)
			} else {
				_ = relay_handle_text(&up.h.relay, up.bridge, 1, string(bytes))
			}
			free_all(context.temp_allocator)
			return true
		}, &up)
		if !more do time.sleep(200 * time.Microsecond)
	}
}

// pump_down: the Hub's sends to a bridge, handed to that bridge's frame handlers.
@(private = "file")
pump_down :: proc(h: ^Harness, is_a: bool) {
	e := &h.a if is_a else &h.b
	heap := runtime.heap_allocator()
	for !sync.atomic_load(&h.stop) {
		items: [dynamic]Out_Item
		items.allocator = heap
		{
			sync.mutex_guard(&h.qmu)
			q := &h.to_a if is_a else &h.to_b
			append(&items, ..q[:])
			clear(q)
		}
		for item in items {
			if h.hop_delay > 0 do time.sleep(h.hop_delay)
			if item.binary do _ = endpoints_handle_binary(e, item.bytes)
			else do _ = endpoints_handle_text(e, string(item.bytes))
			delete(item.bytes, heap)
			free_all(context.temp_allocator)
		}
		empty := len(items) == 0
		delete(items)
		if empty do time.sleep(200 * time.Microsecond)
	}
}

// ── sockets ────────────────────────────────────────────────────────────────

send_all :: proc(s: net.TCP_Socket, bytes: []byte) -> bool {
	_, err := net.send_tcp(s, bytes)
	return err == nil
}

// recv_exact reads n bytes, or fewer when the connection ends.
recv_exact :: proc(s: net.TCP_Socket, out: []byte) -> (got: int, err: net.TCP_Recv_Error) {
	for got < len(out) {
		n, e := net.recv_tcp(s, out[got:])
		if e != nil do return got, e
		if n == 0 do return got, nil
		got += n
	}
	return got, nil
}

// recv_until_close reads everything until the peer closes (or fails), into a heap buffer.
recv_until_close :: proc(s: net.TCP_Socket) -> (data: [dynamic]byte, err: net.TCP_Recv_Error) {
	data = make([dynamic]byte, runtime.heap_allocator())
	buf: [16 * 1024]byte
	for {
		n, e := net.recv_tcp(s, buf[:])
		if e != nil do return data, e
		if n == 0 do return data, nil
		append(&data, ..buf[:n])
	}
}

// Service is a test server: it accepts on loopback and runs `serve` per connection on a thread.
Service :: struct {
	socket:  net.TCP_Socket,
	port:    int,
	serve:   proc(svc: ^Service, conn: net.TCP_Socket),
	stop:    bool, // atomic
	thread:  ^thread.Thread,
	user:    rawptr,
	served:  int, // atomic: connections handed to serve
	running: int, // atomic: serve calls in progress
}

service_start :: proc(svc: ^Service, serve: proc(svc: ^Service, conn: net.TCP_Socket), user: rawptr = nil) {
	context.allocator = runtime.heap_allocator()
	socket, err := net.listen_tcp({address = net.IP4_Loopback, port = 0}, backlog = 512)
	assert(err == nil)
	bound, _ := net.bound_endpoint(socket)
	svc.socket, svc.port, svc.serve, svc.user = socket, bound.port, serve, user
	svc.thread = thread.create_and_start_with_poly_data(svc, proc(svc: ^Service) {
		for {
			conn, _, err := net.accept_tcp(svc.socket)
			if sync.atomic_load(&svc.stop) {
				if err == nil do net.close(conn)
				return
			}
			if err != nil do continue
			sync.atomic_add(&svc.served, 1)
			sync.atomic_add(&svc.running, 1)
			context.allocator = runtime.heap_allocator()
			_ = thread.create_and_start_with_poly_data2(svc, conn, proc(svc: ^Service, conn: net.TCP_Socket) {
				svc.serve(svc, conn)
				net.close(conn)
				sync.atomic_sub(&svc.running, 1)
			}, self_cleanup = true)
		}
	})
}

service_stop :: proc(svc: ^Service) {
	sync.atomic_store(&svc.stop, true)
	if s, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, svc.port}); err == nil do net.close(s)
	thread.join(svc.thread)
	thread.destroy(svc.thread)
	net.close(svc.socket)
	started := time.tick_now()
	for sync.atomic_load(&svc.running) > 0 && time.tick_since(started) < 10 * time.Second do time.sleep(2 * time.Millisecond)
}

serve_echo :: proc(svc: ^Service, conn: net.TCP_Socket) {
	buf: [32 * 1024]byte
	for {
		n, err := net.recv_tcp(conn, buf[:])
		if err != nil || n == 0 do return
		if !send_all(conn, buf[:n]) do return
	}
}

// pattern fills b with bytes of every value, from a seed, so a test can check them.
pattern :: proc(b: []byte, seed: u64) {
	x := seed * 0x9E3779B97F4A7C15 + 1
	for i in 0 ..< len(b) {
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		b[i] = byte(x)
	}
}

contains :: proc(haystack, needle: string) -> bool {
	return strings.contains(haystack, needle)
}

dup_fd :: proc(fd: int) -> int {
	return int(posix.dup(posix.FD(fd)))
}
