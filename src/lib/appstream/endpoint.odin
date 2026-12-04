package appstream

// The bridge side of app streams (contracts/app_stream.odin, docs/app-runs.md): one local TCP
// connection per stream, joined to the Hub through frames this package queues and the bridge's
// runtime loop sends.
//
// THREADS AND OWNERSHIP (docs/socket-lifetime.md). Each stream has two threads:
//   - the READER (local -> Hub) owns the socket and the Stream struct. It is their only closer and
//     freer, on every path, and it joins the writer before either.
//   - the WRITER (Hub -> local) writes what the Hub sent, in order, and returns credit.
// Every other thread (the runtime loop handing in frames, an abort) only sets flags under the
// stream's mutex, signals its condition and shutdown()s the socket to wake a parked recv or send.
// A stream reachable through the table is alive: the reader removes it under the table's mutex
// before it closes or frees anything, and frame handlers hold that mutex while they touch it.
//
// MEMORY BOUND. A stream holds at most `window` bytes that came from the Hub and are not yet
// credited back (buffered, or written but not yet acknowledged); more is a protocol error that
// aborts the stream. The reader sends only within its credit, so the outbox holds at most `window`
// bytes of a stream's data. Nothing here grows with what the program on either side does.

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

// Dial_Proc connects a target stream to the service's own port on this machine. It resolves the
// port from the bridge's own sessions, never from the Hub, and dials loopback only. A refusal is a
// close reason (contracts APP_STREAM_REASON_*).
Dial_Proc :: proc(ctx: rawptr, run_id, service: string, generation: i64) -> (socket: net.TCP_Socket, refusal: string)

// How long an origin stream waits for the Hub's answer before it resets the program's connection.
// An answer needs two round trips through the Hub and a loopback dial on the service's bridge:
// milliseconds on a LAN (7.8 ms p50 measured in R2), well under a second on a slow WAN even with
// the 25 ms idle loop turns of both bridges and one SYN retry (1 s) against a service whose accept
// backlog is full. 3 s stays clear of that and below the common client timeouts (5 s in R2), so
// a Hub that holds the connection but does not answer is seen as a reset, not as the program's
// own timeout.
OPEN_TIMEOUT :: 3 * time.Second
// Periodic wakes of the socket threads. An abort shuts down only the receiving side, which wakes a
// parked recv at once; shutting down the sending side would send the program a clean end before the
// reset. A send parked on a program that reads slowly wakes by its timeout and sees the abort, so
// SEND_WAKE bounds how long an abort waits for the writer.
RECV_WAKE :: 5 * time.Second
SEND_WAKE :: 250 * time.Millisecond

Out_Item :: struct {
	binary: bool,
	bytes:  []byte, // heap
}

Endpoint_Stats :: struct {
	opened:       int, // streams that reached the open state
	aborted:      int,
	done:         int, // ended gracefully
	max_buffered: int, // largest count of a stream's bytes from the Hub not yet credited back
	max_outbox:   int, // largest outbox, bytes
}

Endpoints :: struct {
	mu:           sync.Mutex,
	streams:      map[string]^Stream, // keys are the streams' own ids
	next_id:      u64,
	out_mu:       sync.Mutex,
	out:          [dynamic]Out_Item,
	out_bytes:    int,
	out_ready:    proc(rawptr), // non-blocking, called under out_mu on empty -> nonempty
	out_ready_ctx: rawptr,
	stats:        Endpoint_Stats, // under out_mu
	dial:         Dial_Proc,
	dial_ctx:     rawptr,
	open_timeout: time.Duration,
	live_threads: int, // readers still running; atomic
	hub_up:       bool, // under mu: a Hub connection carries streams (endpoints_hub_connected)
}

Stream :: struct {
	owner:           ^Endpoints,
	id:              string, // heap; the table's key is the same string
	run_id, service: string, // heap
	generation:      i64,
	origin:          bool,
	mu:              sync.Mutex,
	cond:            sync.Cond,
	socket:          net.TCP_Socket, // 0 while a target stream is dialing
	window:          int,
	credit:          int, // bytes this side may still send toward the Hub
	opened:          bool,
	inbound:         [dynamic][]byte, // from the Hub, not yet written; heap
	inbound_bytes:   int,
	written_unacked: int, // written to the socket, credit not yet returned
	peer_eof:        bool,
	local_eof:       bool,
	aborted:         bool,
	reason:          [64]byte,
	reason_len:      int,
}

endpoints_init :: proc(e: ^Endpoints, dial: Dial_Proc, dial_ctx: rawptr) {
	heap := runtime.heap_allocator()
	e.streams = make(map[string]^Stream, heap)
	e.out = make([dynamic]Out_Item, heap)
	e.dial, e.dial_ctx = dial, dial_ctx
	e.open_timeout = OPEN_TIMEOUT
}

// Clear the hook before releasing its context. Holding out_mu fences callbacks still in flight.
endpoints_set_out_ready :: proc(e: ^Endpoints, ready: proc(rawptr), ctx: rawptr = nil) {
	sync.mutex_guard(&e.out_mu)
	e.out_ready, e.out_ready_ctx = ready, ctx
}

// endpoints_hub_connected marks that a Hub connection now carries streams. Until it is called, and
// from endpoints_abort_all until it is called again, a connection to a remote-need listener is
// reset at once rather than left waiting for an answer no one will send.
endpoints_hub_connected :: proc(e: ^Endpoints) {
	sync.mutex_guard(&e.mu)
	e.hub_up = true
}

// endpoints_open_origin takes a connection accepted on a remote-need listener and opens a stream
// for it. It owns `socket` from here, also when it fails.
endpoints_open_origin :: proc(e: ^Endpoints, socket: net.TCP_Socket, run_id, service: string, generation: i64) -> bool {
	if !contracts.app_stream_name_valid(run_id) || !contracts.app_stream_name_valid(service) || generation < 1 {
		reset_close(socket)
		return false
	}
	heap := runtime.heap_allocator()
	context.allocator = heap
	s := new(Stream, heap)
	s.owner, s.origin, s.socket, s.generation = e, true, socket, generation
	s.inbound = make([dynamic][]byte, heap)
	s.run_id, s.service = strings.clone(run_id, heap), strings.clone(service, heap)
	hub_up: bool
	{
		// Checked and registered under the table's mutex, the one endpoints_abort_all holds when it
		// marks the Hub gone: a stream is either refused here or ended there, never left waiting.
		sync.mutex_guard(&e.mu)
		hub_up = e.hub_up
		if hub_up {
			e.next_id += 1
			buf: [24]byte
			s.id = strings.concatenate({"o", strconv.write_uint(buf[:], e.next_id, 10)}, heap)
			e.streams[s.id] = s
		}
	}
	if !hub_up {
		fmt.eprintfln("bridge app stream: connection to %s of run %s reset: no Hub connection", service, run_id)
		reset_close(socket)
		stream_free(s)
		return false
	}
	sync.atomic_add(&e.live_threads, 1)
	if thread.create_and_start_with_poly_data(s, stream_reader, self_cleanup = true) == nil {
		sync.atomic_sub(&e.live_threads, 1)
		unregister(e, s)
		reset_close(socket)
		stream_free(s)
		return false
	}
	return true
}

// endpoints_handle_text takes a control frame from the Hub. It returns false for a frame that is
// not an app stream frame. It never blocks: it only queues, sets flags and wakes threads.
endpoints_handle_text :: proc(e: ^Endpoints, text: string) -> bool {
	if !strings.has_prefix(text, `{"type":"app_stream_`) do return false
	frame, ok := contracts.app_stream_control_decode(text)
	if !ok {
		fmt.eprintln("bridge app stream: invalid control frame ignored")
		return true
	}
	switch frame.type {
	case contracts.APP_STREAM_CONNECT_FRAME:
		connect_target(e, frame)
		return true
	case contracts.APP_STREAM_OPEN_FRAME:
		return true // only a bridge sends it
	}
	sync.mutex_guard(&e.mu)
	s := e.streams[frame.stream_id]
	if s == nil do return true // already over here; the Hub learns it from our close
	switch frame.type {
	case contracts.APP_STREAM_OPENED_FRAME:
		sync.lock(&s.mu)
		if !s.origin || s.opened || frame.window < contracts.APP_STREAM_MIN_WINDOW_BYTES {
			sync.unlock(&s.mu)
			abort(s, contracts.APP_STREAM_REASON_PROTOCOL, notify = true)
			return true
		}
		s.window, s.credit, s.opened = frame.window, frame.window, true
		sync.cond_broadcast(&s.cond)
		sync.unlock(&s.mu)
		stats_opened(e)
	case contracts.APP_STREAM_WINDOW_FRAME:
		sync.lock(&s.mu)
		s.credit += frame.bytes
		bad := !s.opened || s.credit > s.window
		sync.cond_broadcast(&s.cond)
		sync.unlock(&s.mu)
		if bad do abort(s, contracts.APP_STREAM_REASON_PROTOCOL, notify = true)
	case contracts.APP_STREAM_EOF_FRAME:
		sync.lock(&s.mu)
		s.peer_eof = true
		sync.cond_broadcast(&s.cond)
		sync.unlock(&s.mu)
	case contracts.APP_STREAM_CLOSE_FRAME:
		if frame.reason == contracts.APP_STREAM_DONE {
			// The peer finished both ways, so it had our end of input and sent us all of its data:
			// the writer flushes what is buffered and both threads end by themselves.
			sync.lock(&s.mu)
			s.peer_eof = true
			finished := s.local_eof
			sync.cond_broadcast(&s.cond)
			sync.unlock(&s.mu)
			if !finished do abort(s, contracts.APP_STREAM_REASON_PROTOCOL, notify = false)
		} else {
			abort(s, frame.reason, notify = false)
		}
	}
	return true
}

// endpoints_handle_binary takes a data frame from the Hub. It returns false for a binary frame of
// another kind. It never blocks.
endpoints_handle_binary :: proc(e: ^Endpoints, frame: []byte) -> bool {
	if len(frame) < 1 || frame[0] != contracts.APP_STREAM_WIRE_KIND_DATA do return false
	id, payload, ok := contracts.app_stream_data_decode(frame)
	if !ok do return true
	sync.mutex_guard(&e.mu)
	s := e.streams[id]
	if s == nil do return true
	sync.lock(&s.mu)
	held := s.inbound_bytes + s.written_unacked + len(payload)
	if !s.opened || s.peer_eof || s.aborted || held > s.window {
		reason := contracts.APP_STREAM_REASON_WINDOW_EXCEEDED if held > s.window else contracts.APP_STREAM_REASON_PROTOCOL
		was_aborted := s.aborted
		sync.unlock(&s.mu)
		if !was_aborted do abort(s, reason, notify = true)
		return true
	}
	append(&s.inbound, clone_bytes(payload))
	s.inbound_bytes += len(payload)
	sync.cond_broadcast(&s.cond)
	sync.unlock(&s.mu)
	stats_buffered(e, held)
	return true
}

// endpoints_abort_all ends every stream: the Hub connection is gone and it forgot them. Queued
// frames are dropped; they belong to that connection. New connections to a listener are reset
// until endpoints_hub_connected.
endpoints_abort_all :: proc(e: ^Endpoints, reason: string) {
	{
		sync.mutex_guard(&e.mu)
		e.hub_up = false
		for _, s in e.streams do abort(s, reason, notify = false)
	}
	sync.mutex_guard(&e.out_mu)
	for item in e.out do delete(item.bytes, runtime.heap_allocator())
	clear(&e.out)
	e.out_bytes = 0
}

// endpoints_drain sends queued frames, whole and in order, until `budget` bytes went out (at least
// one frame). It returns whether more remain. A failed send stops the drain; the frame is lost with
// the connection, which ends every stream anyway.
endpoints_drain :: proc(e: ^Endpoints, budget: int, send: proc(ctx: rawptr, binary: bool, bytes: []byte) -> bool, ctx: rawptr) -> (more: bool) {
	heap := runtime.heap_allocator()
	items: [dynamic]Out_Item
	items.allocator = heap
	{
		sync.mutex_guard(&e.out_mu)
		n, total := 0, 0
		for n < len(e.out) && (n == 0 || total < budget) {
			total += len(e.out[n].bytes)
			n += 1
		}
		if n == 0 do return false
		append(&items, ..e.out[:n])
		remove_range(&e.out, 0, n)
		e.out_bytes -= total
		more = len(e.out) > 0
	}
	sent_all := true
	for item in items {
		if sent_all do sent_all = send(ctx, item.binary, item.bytes)
		delete(item.bytes, heap)
	}
	delete(items)
	return more
}

endpoints_stats :: proc(e: ^Endpoints) -> Endpoint_Stats {
	sync.mutex_guard(&e.out_mu)
	return e.stats
}

endpoints_count :: proc(e: ^Endpoints) -> int {
	sync.mutex_guard(&e.mu)
	return len(e.streams)
}

endpoints_live_threads :: proc(e: ^Endpoints) -> int {
	return sync.atomic_load(&e.live_threads)
}

// ── internals ───────────────────────────────────────────────────────────────

@(private)
connect_target :: proc(e: ^Endpoints, frame: contracts.App_Stream_Control_Wire) {
	heap := runtime.heap_allocator()
	context.allocator = heap
	{
		sync.mutex_guard(&e.mu)
		if frame.stream_id in e.streams do return // a repeated connect
	}
	s := new(Stream, heap)
	s.owner = e
	s.inbound = make([dynamic][]byte, heap)
	s.id = strings.clone(frame.stream_id, heap)
	s.run_id, s.service = strings.clone(frame.run_id, heap), strings.clone(frame.service, heap)
	s.window, s.credit, s.opened = frame.window, frame.window, true
	s.generation = frame.generation
	{
		sync.mutex_guard(&e.mu)
		e.streams[s.id] = s
	}
	sync.atomic_add(&e.live_threads, 1)
	if thread.create_and_start_with_poly_data(s, stream_reader, self_cleanup = true) == nil {
		sync.atomic_sub(&e.live_threads, 1)
		unregister(e, s)
		push_control(e, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = frame.stream_id, reason = contracts.APP_STREAM_REASON_UNAVAILABLE})
		stream_free(s)
	}
}

// stream_reader: local -> Hub. Owns the socket and the struct (see the top of this file).
@(private)
stream_reader :: proc(s: ^Stream) {
	e := s.owner
	heap := runtime.heap_allocator()
	context.allocator = heap
	defer sync.atomic_sub(&e.live_threads, 1)

	if !s.origin {
		// A target stream dials here, not on the runtime loop: a loopback connect can still wait.
		socket, refusal := e.dial(e.dial_ctx, s.run_id, s.service, s.generation)
		if refusal != "" {
			push_control(e, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = s.id, reason = refusal})
			unregister(e, s)
			stream_free(s)
			return
		}
		sync.lock(&s.mu)
		s.socket = socket
		aborted := s.aborted // the origin went away while we dialed
		sync.unlock(&s.mu)
		if aborted {
			unregister(e, s)
			reset_close(socket)
			stream_free(s)
			return
		}
		push_control(e, {type = contracts.APP_STREAM_OPENED_FRAME, stream_id = s.id})
		stats_opened(e)
	} else {
		push_control(e, {type = contracts.APP_STREAM_OPEN_FRAME, stream_id = s.id, run_id = s.run_id, service = s.service, generation = s.generation})
	}
	_ = net.set_option(s.socket, .Receive_Timeout, RECV_WAKE)
	_ = net.set_option(s.socket, .Send_Timeout, SEND_WAKE)
	_ = net.set_option(s.socket, .TCP_Nodelay, true)

	writer := thread.create_and_start_with_poly_data(s, stream_writer)
	if writer == nil do abort(s, contracts.APP_STREAM_REASON_UNAVAILABLE, notify = true)

	if s.origin && writer != nil do wait_opened(s, e.open_timeout)

	buf: [contracts.APP_STREAM_MAX_DATA_BYTES]byte
	for {
		sync.lock(&s.mu)
		for s.credit == 0 && !s.aborted do sync.cond_wait(&s.cond, &s.mu)
		if s.aborted {
			sync.unlock(&s.mu)
			break
		}
		allowed := min(s.credit, len(buf))
		sync.unlock(&s.mu)
		n, err := net.recv_tcp(s.socket, buf[:allowed])
		if err == .Timeout || err == .Would_Block {
			if stream_aborted(s) do break
			continue // a periodic wake, not the end of the stream
		}
		if err != nil {
			abort(s, contracts.APP_STREAM_REASON_RESET, notify = true)
			break
		}
		if n == 0 {
			// The program closed its sending side, or an abort shut the socket down to wake us.
			sync.lock(&s.mu)
			aborted := s.aborted
			s.local_eof = !aborted
			sync.unlock(&s.mu)
			if !aborted do push_control(e, {type = contracts.APP_STREAM_EOF_FRAME, stream_id = s.id})
			break
		}
		sync.lock(&s.mu)
		s.credit -= n
		aborted := s.aborted
		sync.unlock(&s.mu)
		if aborted do break
		push_data(e, s.id, buf[:n])
	}

	if writer != nil {
		thread.join(writer)
		thread.destroy(writer)
	}
	sync.lock(&s.mu)
	graceful := !s.aborted && s.local_eof && s.peer_eof
	sync.unlock(&s.mu)
	if graceful {
		push_control(e, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = s.id, reason = contracts.APP_STREAM_DONE})
		stats_done(e)
	}
	unregister(e, s)
	if graceful do net.close(s.socket)
	else do reset_close(s.socket)
	stream_free(s)
}

@(private)
wait_opened :: proc(s: ^Stream, timeout: time.Duration) {
	started := time.tick_now()
	sync.lock(&s.mu)
	for !s.opened && !s.aborted {
		left := timeout - time.tick_since(started)
		if left <= 0 {
			sync.unlock(&s.mu)
			abort(s, contracts.APP_STREAM_REASON_OPEN_TIMEOUT, notify = true)
			return
		}
		_ = sync.cond_wait_with_timeout(&s.cond, &s.mu, left)
	}
	sync.unlock(&s.mu)
}

// stream_writer: Hub -> local, in order. Returns credit as bytes reach the socket.
@(private)
stream_writer :: proc(s: ^Stream) {
	e := s.owner
	heap := runtime.heap_allocator()
	context.allocator = heap
	for {
		sync.lock(&s.mu)
		for len(s.inbound) == 0 && !s.peer_eof && !s.aborted do sync.cond_wait(&s.cond, &s.mu)
		if s.aborted {
			sync.unlock(&s.mu)
			return
		}
		if len(s.inbound) == 0 {
			// The peer sent everything: pass its end of input on.
			sync.unlock(&s.mu)
			_ = net.shutdown(s.socket, .Send)
			return
		}
		chunk := s.inbound[0]
		ordered_remove(&s.inbound, 0)
		sync.unlock(&s.mu)

		off := 0
		for off < len(chunk) {
			n, err := net.send_tcp(s.socket, chunk[off:])
			off += max(n, 0)
			if err == nil do continue
			if (err == .Timeout || err == .Would_Block) && !stream_aborted(s) do continue // the program reads slowly
			delete(chunk, heap)
			abort(s, contracts.APP_STREAM_REASON_RESET, notify = true)
			return
		}

		grant := 0
		sync.lock(&s.mu)
		s.inbound_bytes -= len(chunk)
		s.written_unacked += len(chunk)
		if s.written_unacked >= s.window / 4 || s.inbound_bytes == 0 {
			grant = s.written_unacked
			s.written_unacked = 0
		}
		aborted := s.aborted
		sync.unlock(&s.mu)
		delete(chunk, heap)
		if grant > 0 && !aborted do push_control(e, {type = contracts.APP_STREAM_WINDOW_FRAME, stream_id = s.id, bytes = grant})
	}
}

// abort ends a stream at once. With `notify` the Hub is told why. Callers hold the table's mutex or
// are the stream's own threads, so the stream and its socket are alive.
@(private)
abort :: proc(s: ^Stream, reason: string, notify: bool) {
	sync.lock(&s.mu)
	if s.aborted {
		sync.unlock(&s.mu)
		return
	}
	s.aborted = true
	s.reason_len = copy(s.reason[:], reason)
	socket := s.socket
	sync.cond_broadcast(&s.cond)
	sync.unlock(&s.mu)
	if notify do push_control(s.owner, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = s.id, reason = reason})
	if socket != 0 do _ = net.shutdown(socket, .Receive) // wakes the reader, which resets and closes
	stats_aborted(s.owner)
}

@(private)
stream_aborted :: proc(s: ^Stream) -> bool {
	sync.mutex_guard(&s.mu)
	return s.aborted
}

@(private)
unregister :: proc(e: ^Endpoints, s: ^Stream) {
	sync.mutex_guard(&e.mu)
	if e.streams[s.id] == s do delete_key(&e.streams, s.id)
}

@(private)
stream_free :: proc(s: ^Stream) {
	heap := runtime.heap_allocator()
	for chunk in s.inbound do delete(chunk, heap)
	delete(s.inbound)
	delete(s.id, heap)
	delete(s.run_id, heap)
	delete(s.service, heap)
	free(s, heap)
}

@(private)
clone_bytes :: proc(b: []byte) -> []byte {
	out := make([]byte, len(b), runtime.heap_allocator())
	copy(out, b)
	return out
}

@(private)
push_control :: proc(e: ^Endpoints, frame: contracts.App_Stream_Control_Wire) {
	text := contracts.app_stream_control_encode(frame, runtime.heap_allocator())
	push(e, false, transmute([]byte)text)
}

@(private)
push_data :: proc(e: ^Endpoints, id: string, payload: []byte) {
	frame := contracts.app_stream_data_encode(id, payload, runtime.heap_allocator())
	if frame != nil do push(e, true, frame)
}

@(private)
push :: proc(e: ^Endpoints, binary: bool, bytes: []byte) {
	sync.mutex_guard(&e.out_mu)
	was_empty := len(e.out) == 0
	append(&e.out, Out_Item{binary, bytes})
	e.out_bytes += len(bytes)
	e.stats.max_outbox = max(e.stats.max_outbox, e.out_bytes)
	if was_empty && e.out_ready != nil do e.out_ready(e.out_ready_ctx)
}

@(private)
stats_buffered :: proc(e: ^Endpoints, held: int) {
	sync.mutex_guard(&e.out_mu)
	e.stats.max_buffered = max(e.stats.max_buffered, held)
}

@(private)
stats_opened :: proc(e: ^Endpoints) {
	sync.mutex_guard(&e.out_mu)
	e.stats.opened += 1
}

@(private)
stats_done :: proc(e: ^Endpoints) {
	sync.mutex_guard(&e.out_mu)
	e.stats.done += 1
}

@(private)
stats_aborted :: proc(e: ^Endpoints) {
	sync.mutex_guard(&e.out_mu)
	e.stats.aborted += 1
}
