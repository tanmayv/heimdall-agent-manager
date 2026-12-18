#+build !windows
package sandboxchan

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

@(private = "file")
Side :: struct {
	sock:     local_socket.Socket,
	writer:   Writer,
	mux:      Mux,
	accepted: ^Tunnel_Stream,
	kind:     string,
	n_accepted: int,
	got_open: sync.Sema,
	done:     sync.Sema,
}

@(private = "file")
side_reader :: proc(s: ^Side) {
	heap := runtime.heap_allocator()
	for {
		id, payload, ok := read_frame(s.sock, heap)
		if !ok do break
		if is_tunnel(id) {
			st, kind := mux_dispatch(&s.mux, id, payload, heap)
			if st != nil {
				s.accepted, s.kind = st, kind
				s.n_accepted += 1
				sync.sema_post(&s.got_open)
			}
		}
		delete(payload, heap)
	}
	mux_fail_all(&s.mux)
	sync.sema_post(&s.done)
}

@(private = "file")
make_pair :: proc() -> (box, bridge: ^Side) {
	a, b, _ := local_socket.pair()
	box = new(Side, runtime.heap_allocator())
	bridge = new(Side, runtime.heap_allocator())
	box.sock, bridge.sock = a, b
	box.writer = Writer{sock = a}
	bridge.writer = Writer{sock = b}
	mux_init(&box.mux, &box.writer, false)
	mux_init(&bridge.mux, &bridge.writer, true)
	thread.run_with_poly_data(box, side_reader)
	thread.run_with_poly_data(bridge, side_reader)
	return
}

@(private = "file")
Bulk :: struct { st: ^Tunnel_Stream, data: []byte, ok: bool, done: sync.Sema }

@(private = "file")
bulk_writer :: proc(b: ^Bulk) {
	b.ok = stream_write(b.st, b.data)
	stream_close_write(b.st)
	sync.sema_post(&b.done)
}

// More than a window each way with a slow reader: everything arrives in order,
// the sender is held back by credit (never more than a window buffered).
@(test)
test_tunnel_moves_bulk_data_under_flow_control :: proc(t: ^testing.T) {
	box, bridge := make_pair()
	st := mux_open(&box.mux, TUNNEL_KIND_EGRESS)
	if !testing.expect(t, st != nil, "open") do return
	if !testing.expect(t, sync.sema_wait_with_timeout(&bridge.got_open, 2 * time.Second), "bridge saw the open") do return
	testing.expect_value(t, bridge.kind, "egress")
	data := make([]byte, 4 * TUNNEL_WINDOW + 123, runtime.heap_allocator())
	for i in 0..<len(data) do data[i] = byte(i * 7)
	bw := new(Bulk, runtime.heap_allocator())
	bw^ = {st = st, data = data}
	thread.run_with_poly_data(bw, bulk_writer)
	got := make([dynamic]byte, runtime.heap_allocator())
	buf: [5000]byte
	max_buffered := 0
	for {
		time.sleep(50 * time.Microsecond)
		sync.mutex_lock(&bridge.accepted.mutex)
		max_buffered = max(max_buffered, len(bridge.accepted.inbound) - bridge.accepted.in_off)
		sync.mutex_unlock(&bridge.accepted.mutex)
		n, ok := stream_read(bridge.accepted, buf[:])
		if !testing.expect(t, ok, "no reset") do return
		if n == 0 do break
		append(&got, ..buf[:n])
	}
	sync.sema_wait(&bw.done)
	testing.expect(t, bw.ok, "writer finished")
	testing.expect_value(t, len(got), len(data))
	same := len(got) == len(data)
	if same do for i in 0..<len(data) do if got[i] != data[i] { same = false; break }
	testing.expect(t, same, "bytes arrive intact and in order")
	testing.expect(t, max_buffered <= TUNNEL_WINDOW, "never more than one window buffered")
	// Reply direction, then both close: both owners release cleanly.
	testing.expect(t, stream_write(bridge.accepted, transmute([]byte)string("pong")), "reply")
	stream_close_write(bridge.accepted)
	n, ok := stream_read(st, buf[:])
	testing.expect(t, ok && string(buf[:n]) == "pong", "reply arrives")
	n, ok = stream_read(st, buf[:])
	testing.expect(t, ok && n == 0, "then EOF")
	stream_release(bridge.accepted)
	stream_release(st)
	local_socket.close(box.sock)
	sync.sema_wait(&box.done)
	sync.sema_wait(&bridge.done)
	local_socket.close(bridge.sock)
}

// A peer that sends past the granted window gets the stream reset, not an
// unbounded buffer; a reset reaches the other side's reader; the box side never
// accepts an open; a dead channel fails reads and further opens.
@(test)
test_tunnel_resets_on_violation_and_channel_loss :: proc(t: ^testing.T) {
	box, bridge := make_pair()
	st := mux_open(&box.mux, TUNNEL_KIND_MODEL)
	if !testing.expect(t, sync.sema_wait_with_timeout(&bridge.got_open, 2 * time.Second), "open") do return
	// Forge frames beyond the credit straight onto the wire.
	chunk := make([]byte, 1 + TUNNEL_DATA_MAX, runtime.heap_allocator())
	chunk[0] = TUNNEL_OP_DATA
	for _ in 0..<(TUNNEL_WINDOW / TUNNEL_DATA_MAX + 1) do _ = write_frame(&box.writer, st.id, string(chunk))
	buf: [16]byte
	// The bridge reset its end; the reset reaches the box's stream.
	deadline := time.tick_now()
	for !stream_is_reset(st) && time.tick_since(deadline) < 2 * time.Second do time.sleep(time.Millisecond)
	testing.expect(t, stream_is_reset(st), "the box stream was reset by the bridge")
	_, rok := stream_read(bridge.accepted, buf[:])
	testing.expect(t, !rok, "the bridge stream reads as reset")
	stream_release(bridge.accepted)
	stream_release(st)
	// The box never accepts an open from the bridge.
	forged := [2]byte{TUNNEL_OP_OPEN, 'x'}
	_ = write_frame(&bridge.writer, TUNNEL_BIT | 77, string(forged[:]))
	time.sleep(50 * time.Millisecond)
	testing.expect(t, box.accepted == nil, "box side refuses opens")
	// Channel loss fails everything.
	st2 := mux_open(&box.mux, TUNNEL_KIND_EGRESS)
	testing.expect(t, sync.sema_wait_with_timeout(&bridge.got_open, 2 * time.Second), "second open")
	local_socket.shutdown(bridge.sock, .Both)
	_, ok2 := stream_read(st2, buf[:])
	testing.expect(t, !ok2, "a dead channel fails reads")
	testing.expect(t, !stream_write(st2, transmute([]byte)string("x")), "and writes")
	sync.sema_wait(&box.done)
	testing.expect(t, mux_open(&box.mux, TUNNEL_KIND_EGRESS) == nil, "no opens after the channel died")
	stream_release(st2)
	stream_release(bridge.accepted)
	sync.sema_wait(&bridge.done)
	local_socket.close(box.sock)
	local_socket.close(bridge.sock)
}

// Review finding (blocker): a sender that keeps the window full against a slow
// reader must not grow the receiver's buffer. 8 MiB through, read 1 KiB at a
// time: the buffer never holds more than one window.
@(test)
test_tunnel_buffer_bounded_with_slow_reader :: proc(t: ^testing.T) {
	box, bridge := make_pair()
	st := mux_open(&box.mux, TUNNEL_KIND_EGRESS)
	if !testing.expect(t, sync.sema_wait_with_timeout(&bridge.got_open, 2 * time.Second), "open") do return
	data := make([]byte, 8 * 1024 * 1024, runtime.heap_allocator())
	defer delete(data, runtime.heap_allocator())
	bw := new(Bulk, runtime.heap_allocator())
	bw^ = {st = st, data = data}
	thread.run_with_poly_data(bw, bulk_writer)
	buf: [1024]byte
	got, peak_len, peak_cap := 0, 0, 0
	for {
		sync.mutex_lock(&bridge.accepted.mutex)
		peak_len = max(peak_len, len(bridge.accepted.inbound))
		peak_cap = max(peak_cap, cap(bridge.accepted.inbound))
		sync.mutex_unlock(&bridge.accepted.mutex)
		n, ok := stream_read(bridge.accepted, buf[:])
		if !ok || n == 0 do break
		got += n
	}
	sync.sema_wait(&bw.done)
	testing.expect_value(t, got, len(data))
	testing.expectf(t, peak_len <= TUNNEL_WINDOW, "buffer length bounded by the window (peak %d)", peak_len)
	testing.expectf(t, peak_cap <= 2 * TUNNEL_WINDOW, "buffer capacity bounded (peak %d)", peak_cap)
	stream_release(bridge.accepted)
	stream_release(st)
	local_socket.close(box.sock)
	sync.sema_wait(&box.done)
	sync.sema_wait(&bridge.done)
	local_socket.close(bridge.sock)
}

// Review finding (major): open/reset churn cannot exceed the stream cap while
// the accepting side still owns (serves) the streams it accepted.
@(test)
test_tunnel_cap_counts_unreleased_streams :: proc(t: ^testing.T) {
	box, bridge := make_pair()
	for i in 0..<200 {
		id := TUNNEL_BIT | u32(1000 + i)
		open_frame := [7]byte{TUNNEL_OP_OPEN, 'e', 'g', 'r', 'e', 's', 's'}
		_ = write_frame(&box.writer, id, string(open_frame[:]))
		reset_frame := [1]byte{TUNNEL_OP_RESET}
		_ = write_frame(&box.writer, id, string(reset_frame[:]))
	}
	deadline := time.tick_now()
	for bridge.n_accepted < TUNNEL_MAX_STREAMS && time.tick_since(deadline) < 2 * time.Second do time.sleep(time.Millisecond)
	time.sleep(100 * time.Millisecond)
	testing.expectf(t, bridge.n_accepted == TUNNEL_MAX_STREAMS, "accepted %d of 200 churned opens (cap %d)", bridge.n_accepted, TUNNEL_MAX_STREAMS)
	testing.expect_value(t, mux_live_count(&bridge.mux), TUNNEL_MAX_STREAMS)
	local_socket.close(box.sock)
	sync.sema_wait(&box.done)
	sync.sema_wait(&bridge.done)
	local_socket.close(bridge.sock)
}

// Data, then EOF, then a reset from the peer's release, all processed before the
// reader looks: the data and a clean EOF are still delivered (review flake).
@(test)
test_tunnel_reset_after_eof_keeps_data :: proc(t: ^testing.T) {
	box, bridge := make_pair()
	st := mux_open(&box.mux, TUNNEL_KIND_MODEL)
	if !testing.expect(t, sync.sema_wait_with_timeout(&bridge.got_open, 2 * time.Second), "open") do return
	testing.expect(t, stream_write(bridge.accepted, transmute([]byte)string("HTTP/1.1 411 Length Required\r\n\r\n")), "reply")
	stream_close_write(bridge.accepted)
	stream_release(bridge.accepted) // the box never ended its side: release sends a reset
	deadline := time.tick_now()
	for !stream_is_reset(st) && time.tick_since(deadline) < 2 * time.Second do time.sleep(time.Millisecond)
	testing.expect(t, stream_is_reset(st), "the reset arrived before the read")
	buf: [128]byte
	n, ok := stream_read(st, buf[:])
	testing.expect(t, ok && strings.has_prefix(string(buf[:n]), "HTTP/1.1 411"), "data sent before the EOF is delivered")
	n2, ok2 := stream_read(st, buf[:])
	testing.expect(t, ok2 && n2 == 0, "then a clean EOF")
	stream_release(st)
	local_socket.close(box.sock)
	sync.sema_wait(&box.done)
	sync.sema_wait(&bridge.done)
	local_socket.close(bridge.sock)
}
