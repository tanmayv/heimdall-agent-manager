#+build !windows
package appstream

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

// Arbitrary bytes (every value) both ways through the relay, and a graceful end: the client's end of
// input reaches the service, whose end reaches the client, and everything is released after.
@(test)
test_app_stream_bytes_both_ways :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, serve_echo)
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	SIZE :: 3 * 1024 * 1024
	heap := runtime.heap_allocator()
	sent := make([]byte, SIZE, heap)
	defer delete(sent, heap)
	pattern(sent, 7)
	c := harness_connect(&h)
	Writer :: struct {c: net.TCP_Socket, data: []byte}
	w := Writer{c, sent}
	writer := thread.create_and_start_with_poly_data(&w, proc(w: ^Writer) {
		off := 0
		for off < len(w.data) {
			end := min(off + 50_000, len(w.data)) // uneven pieces
			if !send_all(w.c, w.data[off:end]) do return
			off = end
		}
		_ = net.shutdown(w.c, .Send)
	})
	got, err := recv_until_close(c)
	thread.join(writer)
	thread.destroy(writer)
	net.close(c)
	defer delete(got)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(got), SIZE)
	testing.expect(t, len(got) == SIZE && string(got[:]) == string(sent), "the bytes came back changed")

	testing.expect(t, wait_for(proc(h: ^Harness) -> bool {return relay_count(&h.relay) == 0 && endpoints_count(&h.a) == 0 && endpoints_count(&h.b) == 0}, &h, 5 * time.Second), "the stream was not released")
	sa, sb := endpoints_stats(&h.a), endpoints_stats(&h.b)
	testing.expect_value(t, sa.done, 1)
	testing.expect_value(t, sb.done, 1)
	testing.expect_value(t, sa.aborted + sb.aborted, 0)
}

// A program that does not read never makes the Hub or a bridge hold more than the window: the
// service's bridge stops reading its socket when its credit is spent.
@(test)
test_app_stream_slow_reader_stays_within_window :: proc(t: ^testing.T) {
	SIZE :: 48 * 1024 * 1024
	svc: Service
	service_start(&svc, proc(svc: ^Service, conn: net.TCP_Socket) {
		buf: [64 * 1024]byte
		for off := 0; off < SIZE; off += len(buf) {
			pattern(buf[:], u64(off))
			if !send_all(conn, buf[:]) do return
		}
	})
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	c := harness_connect(&h)
	defer net.close(c)
	time.sleep(1500 * time.Millisecond) // the reader is asleep; the service keeps writing
	window := contracts.APP_STREAM_WINDOW_BYTES
	sa, sb, sr := endpoints_stats(&h.a), endpoints_stats(&h.b), relay_stats(&h.relay)
	fmt.printfln("slow reader, asleep: A buffered max %d, B outbox max %d, Hub unacked max %d (window %d)", sa.max_buffered, sb.max_outbox, sr.max_unacked, window)
	testing.expect(t, sa.max_buffered <= window, "the reading bridge held more than the window")
	testing.expect(t, sr.max_unacked <= window, "the Hub let more than the window through")
	testing.expect(t, sb.max_outbox <= window + 4096, "the service's bridge queued more than the window")
	testing.expect(t, sa.max_buffered > 0, "nothing reached the reading bridge")

	// Now read everything: all of it arrives, in order, and the bounds still hold.
	buf: [64 * 1024]byte
	want: [64 * 1024]byte
	total := 0
	for total < SIZE {
		n, err := recv_exact(c, buf[:])
		if err != nil || n != len(buf) {
			testing.expectf(t, false, "read stopped at %d: %v", total, err)
			break
		}
		pattern(want[:], u64(total))
		if string(buf[:]) != string(want[:]) {
			testing.expectf(t, false, "bytes differ at %d", total)
			break
		}
		total += n
	}
	testing.expect_value(t, total, SIZE)
	sa, sb, sr = endpoints_stats(&h.a), endpoints_stats(&h.b), relay_stats(&h.relay)
	testing.expect(t, sa.max_buffered <= window && sr.max_unacked <= window && sb.max_outbox <= window + 4096, "a bound was passed while reading")
}

// A refusal from the Hub's authorization reaches the program as a reset, and nothing reaches the
// service.
@(test)
test_app_stream_refusal_resets_the_connection :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, serve_echo)
	defer service_stop(&svc)
	h: Harness
	h.refusal = contracts.APP_STREAM_REASON_STALE_GENERATION
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	c := harness_connect(&h)
	defer net.close(c)
	_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
	buf: [16]byte
	n, err := net.recv_tcp(c, buf[:])
	testing.expectf(t, n == 0 && err != nil && err != .Timeout && err != .Would_Block, "a refused stream must reset, got n=%d err=%v", n, err)
	sr := relay_stats(&h.relay)
	testing.expect_value(t, sr.refused, 1)
	testing.expect_value(t, sr.opened, 0)
	testing.expect_value(t, sync.atomic_load(&svc.served), 0)
	testing.expect(t, wait_for(proc(h: ^Harness) -> bool {return endpoints_count(&h.a) == 0}, &h, 5 * time.Second), "the refused stream stayed")
}

// The service's port refusing the connection, and the service resetting it, both reach the program
// as a reset; a client going away ends the service's connection.
@(test)
test_app_stream_errors_propagate :: proc(t: ^testing.T) {
	// Nothing listens on the service port.
	{
		closed, _ := net.listen_tcp({address = net.IP4_Loopback, port = 0})
		bound, _ := net.bound_endpoint(closed)
		net.close(closed)
		h: Harness
		harness_start(&h, bound.port)
		c := harness_connect(&h)
		_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
		buf: [16]byte
		n, err := net.recv_tcp(c, buf[:])
		testing.expectf(t, n == 0 && err != nil && err != .Timeout && err != .Would_Block, "connect_failed must reset, got n=%d err=%v", n, err)
		net.close(c)
		harness_stop(&h)
	}
	// The service resets after reading a little.
	{
		svc: Service
		service_start(&svc, proc(svc: ^Service, conn: net.TCP_Socket) {
			buf: [4]byte
			_, _ = recv_exact(conn, buf[:])
			// reset_close in the wrapper would double-close; set linger and let the wrapper close.
			reset_close(conn_dup(conn))
		})
		h: Harness
		harness_start(&h, svc.port)
		c := harness_connect(&h)
		_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
		_ = send_all(c, transmute([]byte)string("ping"))
		buf: [16]byte
		n, err := net.recv_tcp(c, buf[:])
		testing.expectf(t, n == 0 && err != nil && err != .Timeout && err != .Would_Block, "a service reset must reach the client as a reset, got n=%d err=%v", n, err)
		net.close(c)
		harness_stop(&h)
		service_stop(&svc)
	}
	// The client disappears: the service's connection ends.
	{
		Seen :: struct {ended: bool}
		seen: Seen
		svc: Service
		service_start(&svc, proc(svc: ^Service, conn: net.TCP_Socket) {
			_ = net.set_option(conn, .Receive_Timeout, 10 * time.Second)
			buf: [64]byte
			for {
				n, err := net.recv_tcp(conn, buf[:])
				if err != nil || n == 0 do break
			}
			sync.atomic_store(&(^Seen)(svc.user).ended, true)
		}, &seen)
		h: Harness
		harness_start(&h, svc.port)
		c := harness_connect(&h)
		_ = send_all(c, transmute([]byte)string("hello"))
		time.sleep(100 * time.Millisecond)
		reset_close(c)
		started := time.tick_now()
		for !sync.atomic_load(&seen.ended) && time.tick_since(started) < 5 * time.Second do time.sleep(5 * time.Millisecond)
		testing.expect(t, sync.atomic_load(&seen.ended), "the service's connection outlived the client")
		harness_stop(&h)
		service_stop(&svc)
	}
}

// conn_dup returns a second descriptor for a socket, so a test server can reset it while the
// service wrapper keeps its own close.
conn_dup :: proc(s: net.TCP_Socket) -> net.TCP_Socket {
	return net.TCP_Socket(dup_fd(int(s)))
}

// Half close: the client says it is done and still gets the whole answer (HTTP/1.0 style).
@(test)
test_app_stream_half_close_keeps_the_answer :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, proc(svc: ^Service, conn: net.TCP_Socket) {
		request, err := recv_until_close(conn) // until the client's end of input
		defer delete(request)
		if err != nil do return
		answer := fmt.tprintf("got %d bytes", len(request))
		time.sleep(50 * time.Millisecond)
		big := make([]byte, 600_000, context.temp_allocator)
		pattern(big, 3)
		_ = send_all(conn, transmute([]byte)answer)
		_ = send_all(conn, big)
	})
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	c := harness_connect(&h)
	defer net.close(c)
	_ = send_all(c, transmute([]byte)string("0123456789"))
	_ = net.shutdown(c, .Send)
	got, err := recv_until_close(c)
	defer delete(got)
	testing.expect_value(t, err, nil)
	testing.expect(t, strings.has_prefix(string(got[:]), "got 10 bytes"), "the answer is missing")
	testing.expect_value(t, len(got), len("got 10 bytes") + 600_000)
}

// A slow client after a graceful end: the service answers and closes while most of the answer is
// still on its way, so the service's bridge ends the stream (done) before the client's bridge has
// written it all. That bridge keeps crediting what it writes; the Hub, which has forgotten the
// stream, must not answer those credits, or the rest of the answer would be cut off with a reset.
@(test)
test_app_stream_slow_client_gets_the_whole_answer :: proc(t: ^testing.T) {
	ANSWER :: 600_000
	svc: Service
	service_start(&svc, proc(svc: ^Service, conn: net.TCP_Socket) {
		request, err := recv_until_close(conn)
		delete(request)
		if err != nil do return
		big := make([]byte, ANSWER, context.temp_allocator)
		pattern(big, 5)
		_ = send_all(conn, big)
	})
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	c := harness_connect(&h)
	defer net.close(c)
	_ = net.set_option(c, .Receive_Timeout, 20 * time.Second)
	_ = send_all(c, transmute([]byte)string("GET"))
	_ = net.shutdown(c, .Send)
	time.sleep(300 * time.Millisecond) // the service has answered and closed; done has passed the Hub
	got := make([dynamic]byte, context.temp_allocator)
	buf: [16 * 1024]byte
	err: net.Network_Error
	for {
		n, recv_err := net.recv_tcp(c, buf[:])
		if recv_err != nil || n == 0 {
			err = recv_err
			break
		}
		append(&got, ..buf[:n])
		time.sleep(time.Millisecond)
	}
	want := make([]byte, ANSWER, context.temp_allocator)
	pattern(want, 5)
	testing.expectf(t, err == nil, "the answer ended with %v after %d bytes", err, len(got))
	testing.expect_value(t, len(got), ANSWER)
	testing.expect(t, string(got[:]) == string(want), "the answer differs")
}

// Caps: a run's stream count, and its bytes in flight, where a new stream gets a smaller window and
// is refused when not even the minimum fits.
@(test)
test_app_stream_run_caps :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, serve_echo)
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)
	window := contracts.APP_STREAM_WINDOW_BYTES
	sync.lock(&h.relay.mu)
	h.relay.run_in_flight = 2 * window + 2 * 64 * 1024 // room for one full stream and one of 64 KiB
	h.relay.run_streams = h.relay.run_in_flight / (2 * contracts.APP_STREAM_MIN_WINDOW_BYTES) + 1
	sync.unlock(&h.relay.mu)

	Client :: struct {c: net.TCP_Socket, ok: bool}
	clients: [3]Client
	for &cl in clients {
		cl.c = harness_connect(&h)
		_ = net.set_option(cl.c, .Receive_Timeout, 5 * time.Second)
		_ = send_all(cl.c, transmute([]byte)string("ping"))
		buf: [4]byte
		n, err := recv_exact(cl.c, buf[:])
		cl.ok = n == 4 && err == nil
	}
	testing.expect(t, clients[0].ok && clients[1].ok, "the streams within the caps must work")
	testing.expect(t, !clients[2].ok, "a stream past the bytes cap must be refused")
	usage := relay_run_usage(&h.relay, "run_one")
	testing.expect_value(t, usage.streams, 2)
	testing.expect_value(t, usage.reserved, 2 * window + 2 * 64 * 1024)
	for cl in clients do net.close(cl.c)
	testing.expect(t, wait_for(proc(h: ^Harness) -> bool {return relay_count(&h.relay) == 0}, &h, 5 * time.Second), "the streams were not released")
	testing.expect_value(t, relay_run_usage(&h.relay, "run_one").reserved, 0)

	// The count cap.
	sync.lock(&h.relay.mu)
	h.relay.run_streams = 2
	h.relay.run_in_flight = contracts.APP_STREAM_RUN_IN_FLIGHT_BYTES
	sync.unlock(&h.relay.mu)
	refused_before := relay_stats(&h.relay).refused
	for &cl in clients {
		cl.c = harness_connect(&h)
		_ = net.set_option(cl.c, .Receive_Timeout, 5 * time.Second)
		_ = send_all(cl.c, transmute([]byte)string("ping"))
		buf: [4]byte
		n, err := recv_exact(cl.c, buf[:])
		cl.ok = n == 4 && err == nil
	}
	testing.expect(t, clients[0].ok && clients[1].ok && !clients[2].ok, "the third stream must be refused by the count cap")
	testing.expect_value(t, relay_stats(&h.relay).refused, refused_before + 1)
	for cl in clients do net.close(cl.c)
}

// ── the relay alone ─────────────────────────────────────────────────────────

@(private = "file")
Recorder :: struct {
	frames: [dynamic]string, // "<bridge> <text>" or "<bridge> data <id> <len>"
	target: string,
	refusal: string,
}

@(private = "file")
recorder_relay :: proc(r: ^Relay, rec: ^Recorder) {
	relay_init(r, rec,
		proc(ctx: rawptr, origin, run_id, service: string, generation: i64) -> (string, int, string, string) {
			rec := (^Recorder)(ctx)
			return rec.target, 1, "test_owner", rec.refusal
		},
		proc(ctx: rawptr, bridge, text: string) -> bool {
			rec := (^Recorder)(ctx)
			append(&rec.frames, strings.concatenate({bridge, " ", text}, runtime.heap_allocator()))
			return true
		},
		proc(ctx: rawptr, bridge: string, frame: []byte) -> bool {
			rec := (^Recorder)(ctx)
			id, payload, _ := contracts.app_stream_data_decode(frame)
			append(&rec.frames, fmt.aprintf("%s data %s %d", bridge, id, len(payload), allocator = runtime.heap_allocator()))
			return true
		})
}

@(private = "file")
data_frame :: proc(id: string, n: int) -> []byte {
	payload := make([]byte, n, context.temp_allocator)
	return contracts.app_stream_data_encode(id, payload, context.temp_allocator)
}

@(test)
test_app_stream_max_window_leaves_credit_for_all_slots :: proc(t: ^testing.T) {
	rec := Recorder{target = "B"}
	rec.frames = make([dynamic]string, runtime.heap_allocator())
	defer {
		for line in rec.frames do delete(line, runtime.heap_allocator())
		delete(rec.frames)
	}
	r: Relay
	recorder_relay(&r, &rec)
	defer {
		relay_bridge_gone(&r, "B", 1)
		delete(r.ends)
		delete(r.runs)
	}
	first := 0
	bench_min_window := contracts.APP_STREAM_WINDOW_BYTES
	previous_reserved := 0
	for i in 1 ..= contracts.APP_STREAM_MAX_PER_RUN {
		open := contracts.app_stream_control_encode({
			type = contracts.APP_STREAM_OPEN_FRAME,
			stream_id = fmt.tprintf("o%d", i),
			run_id = "run_one",
			service = "api",
			generation = 1,
		}, context.temp_allocator)
		testing.expect(t, relay_handle_text(&r, "A", 1, open))
		usage := relay_run_usage(&r, "run_one")
		if i == 1 do first = usage.reserved
		// The real 100-connection workload must not favor early opens. Check the
		// actual incremental reservation, not merely whether the opens succeed.
		if i <= 100 do bench_min_window = min(bench_min_window, (usage.reserved - previous_reserved) / 2)
		previous_reserved = usage.reserved
		testing.expect_value(t, usage.streams, i)
		testing.expect(t, usage.reserved <= contracts.APP_STREAM_RUN_IN_FLIGHT_BYTES)
	}
	testing.expect_value(t, first, 2 * contracts.APP_STREAM_WINDOW_BYTES)
	testing.expect_value(t, bench_min_window, 256 * 1024)
	testing.expect_value(t, relay_stats(&r).refused, 0)
}

@(test)
test_app_stream_outbox_wakes_again_after_drain :: proc(t: ^testing.T) {
	e: Endpoints
	endpoints_init(&e, nil, nil)
	defer delete(e.streams)
	defer delete(e.out)
	defer endpoints_abort_all(&e, "test")
	wakes := 0
	endpoints_set_out_ready(&e, proc(ctx: rawptr) { (^int)(ctx)^ += 1 }, &wakes)
	defer endpoints_set_out_ready(&e, nil)
	close := contracts.App_Stream_Control_Wire{type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = "o1", reason = contracts.APP_STREAM_DONE}
	push_control(&e, close)
	push_control(&e, close)
	testing.expect_value(t, wakes, 1)
	testing.expect(t, !endpoints_drain(&e, 4096, proc(_: rawptr, _: bool, _: []byte) -> bool { return true }, nil))
	push_control(&e, close)
	testing.expect_value(t, wakes, 2)
}

// The relay forwards without holding anything back, counts what each end has not had credited and
// ends a stream that goes past its window; a data frame before the target opened is refused too.
@(test)
test_app_stream_relay_enforces_the_window :: proc(t: ^testing.T) {
	rec := Recorder{target = "B"}
	rec.frames = make([dynamic]string, runtime.heap_allocator())
	r: Relay
	recorder_relay(&r, &rec)
	r.window = contracts.APP_STREAM_MIN_WINDOW_BYTES

	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o1","run_id":"run_one","service":"api","generation":3}`)
	testing.expect_value(t, len(rec.frames), 1)
	testing.expect(t, strings.has_prefix(rec.frames[0], `B {"type":"app_stream_connect","stream_id":"h1","run_id":"run_one","service":"api","generation":3,"window":16384}`), rec.frames[0])
	// Data from the origin before the target answered: a protocol error, both ends told.
	_ = relay_handle_binary(&r, "A", 1, data_frame("o1", 10))
	testing.expect_value(t, relay_count(&r), 0)
	testing.expect(t, contains(rec.frames[1], "protocol_error") && contains(rec.frames[2], "protocol_error"), "both ends hear of the protocol error")

	clear(&rec.frames)
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o2","run_id":"run_one","service":"api","generation":3}`)
	_ = relay_handle_text(&r, "B", 1, `{"type":"app_stream_opened","stream_id":"h2"}`)
	testing.expect(t, strings.has_prefix(rec.frames[1], `A {"type":"app_stream_opened","stream_id":"o2","window":16384}`), rec.frames[1])
	// Exactly the window passes; credit returned lets more through; one byte past it ends the stream.
	_ = relay_handle_binary(&r, "B", 1, data_frame("h2", 8192))
	_ = relay_handle_binary(&r, "B", 1, data_frame("h2", 8192))
	testing.expect_value(t, relay_count(&r), 1)
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_window","stream_id":"o2","bytes":4096}`)
	testing.expect(t, strings.has_prefix(rec.frames[len(rec.frames) - 1], `B {"type":"app_stream_window","stream_id":"h2","bytes":4096}`), "credit is forwarded")
	_ = relay_handle_binary(&r, "B", 1, data_frame("h2", 4096))
	testing.expect_value(t, relay_count(&r), 1)
	_ = relay_handle_binary(&r, "B", 1, data_frame("h2", 1))
	testing.expect_value(t, relay_count(&r), 0)
	testing.expect_value(t, relay_stats(&r).window_exceeded, 1)
	n := len(rec.frames)
	testing.expect(t, contains(rec.frames[n - 2], "window_exceeded") && contains(rec.frames[n - 1], "window_exceeded"), "both ends hear of it")
	testing.expect(t, contains(rec.frames[n - 2], `"stream_id":"o2"`) || contains(rec.frames[n - 1], `"stream_id":"o2"`), "the origin hears under its own id")

	// More credit than was ever sent is a protocol error.
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o3","run_id":"run_one","service":"api","generation":3}`)
	_ = relay_handle_text(&r, "B", 1, `{"type":"app_stream_opened","stream_id":"h3"}`)
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_window","stream_id":"o3","bytes":1}`)
	testing.expect_value(t, relay_count(&r), 0)

	// A close from one end reaches only the other, under its id, and frees the run's reservation.
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o4","run_id":"run_one","service":"api","generation":3}`)
	_ = relay_handle_text(&r, "B", 1, `{"type":"app_stream_close","stream_id":"h4","reason":"connect_failed"}`)
	testing.expect(t, strings.has_prefix(rec.frames[len(rec.frames) - 1], `A {"type":"app_stream_close","stream_id":"o4","reason":"connect_failed"}`), rec.frames[len(rec.frames) - 1])
	testing.expect_value(t, relay_run_usage(&r, "run_one").streams, 0)

	// A bridge going away ends its streams and tells the other side.
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o5","run_id":"run_one","service":"api","generation":3}`)
	relay_bridge_gone(&r, "B", 1)
	testing.expect(t, strings.has_prefix(rec.frames[len(rec.frames) - 1], `A {"type":"app_stream_close","stream_id":"o5","reason":"bridge_offline"}`), rec.frames[len(rec.frames) - 1])
	testing.expect_value(t, relay_count(&r), 0)

	// The authorizer's refusal is the answer, and nothing reaches the target.
	rec.refusal = contracts.APP_STREAM_REASON_UNDECLARED_NEED
	before := len(rec.frames)
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o6","run_id":"run_one","service":"db","generation":3}`)
	testing.expect_value(t, len(rec.frames), before + 1)
	testing.expect(t, strings.has_prefix(rec.frames[before], `A {"type":"app_stream_close","stream_id":"o6","reason":"undeclared_need"}`), rec.frames[before])
	// Frames that are not ours are left to the caller; invalid ones of ours are dropped.
	testing.expect(t, !relay_handle_text(&r, "A", 1, `{"type":"heartbeat"}`), "not an app stream frame")
	testing.expect(t, relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"bad id"}`), "ours, invalid")
	testing.expect(t, !relay_handle_binary(&r, "A", 1, []byte{contracts.PTY_WIRE_KIND_OUTPUT, 0, 0, 1, 'x'}), "pty output is not ours")
	for f in rec.frames do delete(f, runtime.heap_allocator())
	delete(rec.frames)
}

// A reconnected bridge starts its stream ids again: its new streams are apart from what the old
// connection left, and the old connection's late teardown ends only the old ones.
@(test)
test_app_stream_relay_keeps_connections_apart :: proc(t: ^testing.T) {
	rec := Recorder{target = "B"}
	rec.frames = make([dynamic]string, runtime.heap_allocator())
	r: Relay
	recorder_relay(&r, &rec)
	_ = relay_handle_text(&r, "A", 1, `{"type":"app_stream_open","stream_id":"o1","run_id":"run_one","service":"api","generation":3}`)
	_ = relay_handle_text(&r, "A", 2, `{"type":"app_stream_open","stream_id":"o1","run_id":"run_one","service":"api","generation":3}`)
	testing.expect_value(t, relay_count(&r), 2)
	// A frame on the new connection never reaches the old stream.
	_ = relay_handle_text(&r, "A", 2, `{"type":"app_stream_close","stream_id":"o1","reason":"reset"}`)
	testing.expect_value(t, relay_count(&r), 1)
	testing.expect(t, contains(rec.frames[len(rec.frames) - 1], `"stream_id":"h2"`), "the close went to the new stream's target")
	_ = relay_handle_text(&r, "A", 2, `{"type":"app_stream_open","stream_id":"o1","run_id":"run_one","service":"api","generation":3}`)
	relay_bridge_gone(&r, "A", 1)
	testing.expect_value(t, relay_count(&r), 1)
	relay_bridge_gone(&r, "A", 2)
	testing.expect_value(t, relay_count(&r), 0)
	testing.expect_value(t, relay_run_usage(&r, "run_one").streams, 0)
	for f in rec.frames do delete(f, runtime.heap_allocator())
	delete(rec.frames)
}

// A bridge holding more than the window from the Hub ends the stream rather than buffer it.
@(test)
test_app_stream_endpoint_refuses_past_the_window :: proc(t: ^testing.T) {
	Gate :: struct {open: bool, port: int}
	gate: Gate
	svc: Service
	service_start(&svc, serve_echo)
	defer service_stop(&svc)
	gate.port = svc.port
	e: Endpoints
	endpoints_init(&e, proc(ctx: rawptr, run_id, service: string, generation: i64) -> (net.TCP_Socket, string) {
		g := (^Gate)(ctx)
		for !sync.atomic_load(&g.open) do time.sleep(time.Millisecond) // a slow dial: data arrives meanwhile
		s, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, g.port})
		return s, "" if err == nil else contracts.APP_STREAM_REASON_CONNECT_FAILED
	}, &gate)
	_ = endpoints_handle_text(&e, `{"type":"app_stream_connect","stream_id":"h9","run_id":"run_one","service":"api","generation":1,"window":16384}`)
	_ = endpoints_handle_binary(&e, data_frame("h9", 8192))
	_ = endpoints_handle_binary(&e, data_frame("h9", 8192))
	testing.expect_value(t, endpoints_stats(&e).aborted, 0)
	_ = endpoints_handle_binary(&e, data_frame("h9", 1))
	testing.expect_value(t, endpoints_stats(&e).aborted, 1)
	testing.expect(t, endpoints_stats(&e).max_buffered <= 16384, "it held more than the window")
	sync.atomic_store(&gate.open, true)
	started := time.tick_now()
	for endpoints_live_threads(&e) > 0 && time.tick_since(started) < 5 * time.Second do time.sleep(2 * time.Millisecond)
	testing.expect_value(t, endpoints_live_threads(&e), 0)
	texts := make([dynamic]string, context.temp_allocator)
	for item in e.out do if !item.binary do append(&texts, string(item.bytes))
	testing.expect(t, len(texts) >= 1 && contains(texts[0], `"reason":"window_exceeded"`), "the Hub is told why")
	endpoints_abort_all(&e, contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
}

@(test)
test_app_stream_wire :: proc(t: ^testing.T) {
	frame := contracts.app_stream_data_encode("o12", transmute([]byte)string("payload"), context.temp_allocator)
	id, payload, ok := contracts.app_stream_data_decode(frame)
	testing.expect(t, ok && id == "o12" && string(payload) == "payload", "data round trip")
	long_id := strings.repeat("o", contracts.APP_STREAM_ID_MAX_BYTES, context.temp_allocator)
	largest := data_frame(long_id, contracts.APP_STREAM_MAX_DATA_BYTES)
	testing.expect_value(t, len(largest), contracts.APP_STREAM_HUB_TO_BRIDGE_BYTES)
	testing.expect(t, contracts.app_stream_data_encode("o1", make([]byte, contracts.APP_STREAM_MAX_DATA_BYTES + 1, context.temp_allocator)) == nil, "oversized payload refused")
	testing.expect(t, contracts.app_stream_data_encode("o 1", transmute([]byte)string("x")) == nil, "invalid id refused")
	text := contracts.app_stream_control_encode({type = contracts.APP_STREAM_OPEN_FRAME, stream_id = "o1", run_id = "run_1", service = "api", generation = 4}, context.temp_allocator)
	back, decoded := contracts.app_stream_control_decode(text)
	testing.expect(t, decoded && back.run_id == "run_1" && back.service == "api" && back.generation == 4, text)
	testing.expect_value(t, text, `{"type":"app_stream_open","stream_id":"o1","run_id":"run_1","service":"api","generation":4}`)
	// Marshalled, not pasted: whatever a caller passes stays one well-formed frame.
	odd := contracts.app_stream_control_encode({type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = "o1", reason = `a"b\c`}, context.temp_allocator)
	testing.expect_value(t, odd, `{"type":"app_stream_close","stream_id":"o1","reason":"a\"b\\c"}`)
	bad := []string{
		`{"type":"app_stream_open","stream_id":"o1","run_id":"r","service":"api","generation":0}`,
		`{"type":"app_stream_window","stream_id":"o1","bytes":0}`,
		`{"type":"app_stream_window","stream_id":"o1","bytes":999999999}`,
		`{"type":"app_stream_connect","stream_id":"h1","run_id":"r","service":"api","generation":1,"window":1}`,
		`{"type":"app_stream_connect","stream_id":"h1","run_id":"r","service":"api","window":16384}`,
		`{"type":"app_stream_close","stream_id":"h1","reason":"Not A Code"}`,
		"{\"type\":\"app_stream_eof\",\"stream_id\":\"h1\"\x00}",
		`{"type":"app_stream_eof","stream_id":"h1/2"}`,
	}
	for b in bad {
		_, valid := contracts.app_stream_control_decode(b)
		testing.expectf(t, !valid, "accepted: %s", b)
	}
}

// A bridge that answers an open or sends data on a stream the relay does not know (the open raced a
// reconnect of that bridge) is told to close it, so it does not keep its service connection.
// Credits are not answered (they follow a graceful end, test_app_stream_slow_client_gets_the_whole_answer),
// nor are eof and close, which would only bounce.
@(test)
test_app_stream_relay_closes_unknown_streams :: proc(t: ^testing.T) {
	rec := Recorder{target = "B"}
	rec.frames = make([dynamic]string, runtime.heap_allocator())
	r: Relay
	recorder_relay(&r, &rec)
	_ = relay_handle_text(&r, "B", 2, `{"type":"app_stream_opened","stream_id":"h7"}`)
	_ = relay_handle_text(&r, "B", 2, `{"type":"app_stream_window","stream_id":"h7","bytes":10}`)
	_ = relay_handle_binary(&r, "B", 2, data_frame("h7", 10))
	_ = relay_handle_text(&r, "B", 2, `{"type":"app_stream_eof","stream_id":"h7"}`)
	_ = relay_handle_text(&r, "B", 2, `{"type":"app_stream_close","stream_id":"h7","reason":"done"}`)
	testing.expect_value(t, len(rec.frames), 2)
	for f in rec.frames do testing.expect_value(t, f, `B {"type":"app_stream_close","stream_id":"h7","reason":"unavailable"}`)
}

// While the bridge has no Hub connection a program's connection to the listener is reset at once,
// and nothing is queued for the Hub; once a connection carries streams again, the same listener
// works (docs/app-runs.md, "When the Hub is away").
@(test)
test_app_stream_fails_fast_without_hub :: proc(t: ^testing.T) {
	svc: Service
	service_start(&svc, serve_echo)
	defer service_stop(&svc)
	h: Harness
	harness_start(&h, svc.port)
	defer harness_stop(&h)

	// A's Hub connection ends: the bridge's runtime loop and the Hub each forget its streams.
	endpoints_abort_all(&h.a, contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
	relay_bridge_gone(&h.relay, "A", 1)
	started := time.tick_now()
	c := harness_connect(&h)
	_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
	buf: [16]byte
	n, err := net.recv_tcp(c, buf[:])
	elapsed := time.tick_since(started)
	net.close(c)
	testing.expectf(t, n == 0 && err != nil && err != .Timeout && err != .Would_Block, "expected a reset, got n=%d err=%v", n, err)
	testing.expectf(t, elapsed < time.Second, "the reset took %v", elapsed)
	testing.expect_value(t, sync.atomic_load(&h.authorized), 0)
	testing.expect_value(t, endpoints_count(&h.a), 0)
	{
		sync.mutex_guard(&h.a.out_mu)
		testing.expect_value(t, len(h.a.out), 0)
	}

	// The connection is back: a new connection through the same listener reaches the service.
	endpoints_hub_connected(&h.a)
	c = harness_connect(&h)
	defer net.close(c)
	_ = net.set_option(c, .Receive_Timeout, 5 * time.Second)
	testing.expect(t, send_all(c, transmute([]byte)string("ping")))
	got, recv_err := recv_exact(c, buf[:4])
	testing.expectf(t, got == 4 && recv_err == nil && string(buf[:4]) == "ping", "no echo after the Hub returned: %d %v", got, recv_err)
	_ = net.shutdown(c, .Send)
	rest, end_err := recv_until_close(c)
	delete(rest)
	testing.expect_value(t, end_err, nil)
	testing.expect(t, wait_for(proc(h: ^Harness) -> bool {return relay_count(&h.relay) == 0 && endpoints_count(&h.a) == 0 && endpoints_count(&h.b) == 0}, &h, 5 * time.Second), "the stream was not released")
	testing.expect_value(t, endpoints_stats(&h.a).done, 1)
}

// A Hub that holds the connection but never answers an open: the program's connection is reset
// after OPEN_TIMEOUT, and the Hub is told why.
@(test)
test_app_stream_open_without_answer_resets :: proc(t: ^testing.T) {
	e: Endpoints
	endpoints_init(&e, nil, nil)
	endpoints_hub_connected(&e)
	l, _ := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	bound, _ := net.bound_endpoint(l)
	c, _ := net.dial_tcp(net.Endpoint{net.IP4_Loopback, bound.port})
	accepted, _, _ := net.accept_tcp(l)
	net.close(l)
	defer net.close(c)

	started := time.tick_now()
	testing.expect(t, endpoints_open_origin(&e, accepted, "run_one", "api", 1))
	_ = net.set_option(c, .Receive_Timeout, OPEN_TIMEOUT + 5 * time.Second)
	buf: [16]byte
	n, err := net.recv_tcp(c, buf[:])
	elapsed := time.tick_since(started)
	testing.expectf(t, n == 0 && err != nil && err != .Timeout && err != .Would_Block, "expected a reset, got n=%d err=%v", n, err)
	testing.expectf(t, elapsed >= OPEN_TIMEOUT - 50 * time.Millisecond && elapsed < OPEN_TIMEOUT + time.Second, "reset after %v, bound %v", elapsed, OPEN_TIMEOUT)
	started = time.tick_now()
	for endpoints_live_threads(&e) > 0 && time.tick_since(started) < 5 * time.Second do time.sleep(2 * time.Millisecond)
	texts := make([dynamic]string, context.temp_allocator)
	{
		sync.mutex_guard(&e.out_mu)
		for item in e.out do if !item.binary do append(&texts, strings.clone(string(item.bytes), context.temp_allocator))
	}
	testing.expect_value(t, len(texts), 2)
	if len(texts) == 2 {
		testing.expect(t, contains(texts[0], `"type":"app_stream_open"`), texts[0])
		testing.expect(t, contains(texts[1], `"reason":"open_timeout"`), texts[1])
	}
	endpoints_abort_all(&e, contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
	delete(e.streams)
	delete(e.out)
}
