#+build !windows
package sandboxchan

// Tunnel streams over the sandbox channel (docs/specs/sandboxed-agents.md §5.5,
// §5.6; M1.5). The box reaches the outside only through the host bridge: its
// egress proxy and model endpoint traffic are byte streams multiplexed over the
// SAME inherited channel as the agent's ham-ctl requests (S1: one pre-connected
// FD; no socket files under SELinux).
//
// A tunnel stream is a frame whose stream id has TUNNEL_BIT set. The box opens
// streams (ids it allocates); the bridge never does. Each payload starts with one
// op byte:
//
//   'O' kind   open a stream of `kind` ("egress" or "model"); box -> bridge only
//   'D' bytes  data (at most TUNNEL_DATA_MAX bytes)
//   'E'        end of data from the sender (half close)
//   'X'        reset: the stream is gone in both directions
//   'W' u32    window credit: the receiver consumed this many bytes
//
// Flow control is credit based: a sender may have at most TUNNEL_WINDOW bytes
// of one stream unconsumed by the receiver, so a slow reader on one stream
// never stalls the channel (agent requests, other streams) and the receiver's
// buffer per stream is bounded. Data beyond the credit is a protocol violation:
// the receiver resets that stream.
//
// All policy lives on the bridge; the box side is a dumb byte pipe.

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"

TUNNEL_BIT        :: u32(0x8000_0000)
TUNNEL_WINDOW     :: 128 * 1024
TUNNEL_DATA_MAX   :: 32 * 1024
TUNNEL_MAX_STREAMS :: 32

TUNNEL_OP_OPEN   :: 'O'
TUNNEL_OP_DATA   :: 'D'
TUNNEL_OP_EOF    :: 'E'
TUNNEL_OP_RESET  :: 'X'
TUNNEL_OP_WINDOW :: 'W'

TUNNEL_KIND_EGRESS :: "egress"
TUNNEL_KIND_MODEL  :: "model"
// M2.2 boundary_access (spec §5.12): the shared browser (bridge CDP proxy) and
// a user-declared host service ("service:<name>"); both need user approval.
TUNNEL_KIND_BROWSER :: "browser"
TUNNEL_KIND_SERVICE_PREFIX :: "service:"

is_tunnel :: proc(stream_id: u32) -> bool { return stream_id & TUNNEL_BIT != 0 }

Tunnel_Stream :: struct {
	mux:         ^Mux,
	id:          u32,
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	inbound:     [dynamic]byte, // heap; unread bytes are inbound[in_off:]
	in_off:      int,
	in_eof:      bool,
	out_eof:     bool, // we sent 'E'
	reset:       bool,
	send_credit: int,
	refs:        int, // owner(s); the registry map holds no reference
}

Mux :: struct {
	writer:       ^Writer,
	accept_opens: bool, // the bridge side accepts 'O'; the box side never does
	max_streams:  int,
	mutex:        sync.Mutex,
	streams:      map[u32]^Tunnel_Stream,
	// live: streams not yet freed by their owner (stream_release). The cap is
	// checked against this, not len(streams): a reset removes the registry entry
	// at once, but the thread serving the stream lives until it releases it.
	live:         int,
	next_id:      u32,
	dead:         bool,
}

mux_init :: proc(m: ^Mux, writer: ^Writer, accept_opens: bool, max_streams := TUNNEL_MAX_STREAMS) {
	m.writer = writer
	m.accept_opens = accept_opens
	m.max_streams = max_streams
	m.streams = make(map[u32]^Tunnel_Stream, runtime.heap_allocator())
}

// mux_destroy frees the registry (after mux_fail_all and once every owner
// released its streams).
mux_destroy :: proc(m: ^Mux) {
	sync.mutex_lock(&m.mutex)
	delete(m.streams)
	m.streams = nil
	sync.mutex_unlock(&m.mutex)
}

@(private = "file")
stream_new :: proc(m: ^Mux, id: u32) -> ^Tunnel_Stream {
	heap := runtime.heap_allocator()
	s := new(Tunnel_Stream, heap)
	s.mux = m
	s.id = id
	s.inbound = make([dynamic]byte, heap)
	s.send_credit = TUNNEL_WINDOW
	s.refs = 1
	m.live += 1 // under m.mutex (both callers hold it)
	return s
}

@(private = "file")
send_op :: proc(m: ^Mux, id: u32, op: u8, body: []byte = nil) -> bool {
	heap := runtime.heap_allocator()
	buf := make([]byte, 1 + len(body), heap)
	defer delete(buf, heap)
	buf[0] = op
	copy(buf[1:], body)
	return write_frame(m.writer, id, string(buf))
}

// mux_open opens a stream of `kind` (box side). nil when the channel is dead or
// the stream limit is reached.
mux_open :: proc(m: ^Mux, kind: string) -> ^Tunnel_Stream {
	sync.mutex_lock(&m.mutex)
	if m.dead || m.live >= m.max_streams {
		sync.mutex_unlock(&m.mutex)
		return nil
	}
	m.next_id = (m.next_id + 1) & ~TUNNEL_BIT
	if m.next_id == 0 do m.next_id = 1
	id := m.next_id | TUNNEL_BIT
	s := stream_new(m, id)
	m.streams[id] = s
	sync.mutex_unlock(&m.mutex)
	if !send_op(m, id, TUNNEL_OP_OPEN, transmute([]byte)kind) {
		stream_mark_reset(s)
	}
	return s
}

// mux_dispatch handles one received tunnel frame (payload is borrowed). An
// accepted 'O' returns the new stream and its kind (a clone in `allocator`); the
// caller owns the stream and must stream_release it.
mux_dispatch :: proc(m: ^Mux, id: u32, payload: string, allocator := context.allocator) -> (opened: ^Tunnel_Stream, kind: string) {
	if len(payload) == 0 do return nil, ""
	op := payload[0]
	body := payload[1:]
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	s, exists := m.streams[id]
	switch op {
	case TUNNEL_OP_OPEN:
		if !m.accept_opens || exists || m.dead || m.live >= m.max_streams || !is_tunnel(id) {
			if !exists do _ = send_op(m, id, TUNNEL_OP_RESET)
			return nil, ""
		}
		ns := stream_new(m, id)
		m.streams[id] = ns
		return ns, strings.clone(body, allocator)
	case TUNNEL_OP_DATA:
		if !exists do return nil, ""
		sync.mutex_lock(&s.mutex)
		if s.reset {
			sync.mutex_unlock(&s.mutex)
			return nil, ""
		}
		if s.in_eof || len(s.inbound) - s.in_off + len(body) > TUNNEL_WINDOW || len(body) > TUNNEL_DATA_MAX {
			// Beyond the credit we granted (or after the peer's own EOF): the peer
			// broke the protocol; drop the stream rather than buffer without bound.
			s.reset = true
			sync.cond_broadcast(&s.cond)
			sync.mutex_unlock(&s.mutex)
			delete_key(&m.streams, id)
			_ = send_op(m, id, TUNNEL_OP_RESET)
			return nil, ""
		}
		// Compact before appending: the buffer holds only unread bytes, so its
		// length never exceeds the window (consumed bytes are never kept).
		if s.in_off > 0 {
			unread := len(s.inbound) - s.in_off
			copy(s.inbound[:unread], s.inbound[s.in_off:])
			resize(&s.inbound, unread)
			s.in_off = 0
		}
		if cap(s.inbound) < TUNNEL_WINDOW do reserve(&s.inbound, TUNNEL_WINDOW)
		append(&s.inbound, ..transmute([]byte)body)
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	case TUNNEL_OP_EOF:
		if !exists do return nil, ""
		sync.mutex_lock(&s.mutex)
		s.in_eof = true
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	case TUNNEL_OP_RESET:
		if !exists do return nil, ""
		delete_key(&m.streams, id)
		sync.mutex_lock(&s.mutex)
		s.reset = true
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	case TUNNEL_OP_WINDOW:
		if !exists || len(body) != 4 do return nil, ""
		n := int(get_u32(transmute([]byte)body))
		sync.mutex_lock(&s.mutex)
		// Never more than one window outstanding, whatever the peer claims.
		s.send_credit = min(s.send_credit + n, TUNNEL_WINDOW)
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	case:
		if exists {
			delete_key(&m.streams, id)
			sync.mutex_lock(&s.mutex)
			s.reset = true
			sync.cond_broadcast(&s.cond)
			sync.mutex_unlock(&s.mutex)
			_ = send_op(m, id, TUNNEL_OP_RESET)
		}
	}
	return nil, ""
}

// mux_fail_all ends every stream (the channel is gone); later opens fail.
mux_fail_all :: proc(m: ^Mux) {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	m.dead = true
	for _, s in m.streams {
		sync.mutex_lock(&s.mutex)
		s.reset = true
		sync.cond_broadcast(&s.cond)
		sync.mutex_unlock(&s.mutex)
	}
	clear(&m.streams)
}

mux_stream_count :: proc(m: ^Mux) -> int {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	return len(m.streams)
}

// mux_live_count: streams not yet released by their owners (what the cap counts).
mux_live_count :: proc(m: ^Mux) -> int {
	sync.mutex_lock(&m.mutex)
	defer sync.mutex_unlock(&m.mutex)
	return m.live
}

@(private = "file")
stream_mark_reset :: proc(s: ^Tunnel_Stream) {
	m := s.mux
	sync.mutex_lock(&m.mutex)
	if cur, ok := m.streams[s.id]; ok && cur == s do delete_key(&m.streams, s.id)
	sync.mutex_lock(&s.mutex)
	s.reset = true
	sync.cond_broadcast(&s.cond)
	sync.mutex_unlock(&s.mutex)
	sync.mutex_unlock(&m.mutex)
}

// stream_read blocks for inbound bytes. n > 0: data; (0, true): the peer ended
// its data; (0, false): the stream was reset or the channel died.
stream_read :: proc(s: ^Tunnel_Stream, out: []byte) -> (n: int, ok: bool) {
	if len(out) == 0 do return 0, true
	sync.mutex_lock(&s.mutex)
	for len(s.inbound) - s.in_off == 0 && !s.in_eof && !s.reset {
		sync.cond_wait(&s.cond, &s.mutex)
	}
	avail := len(s.inbound) - s.in_off
	// A reset that arrives after the peer's EOF (an owner releasing a finished
	// stream) must not discard the data it sent before the EOF: deliver it, then
	// report a clean EOF. A reset without EOF aborts at once.
	if s.reset && !(s.in_eof && avail > 0) {
		eof := s.in_eof
		sync.mutex_unlock(&s.mutex)
		return 0, eof
	}
	if avail == 0 {
		sync.mutex_unlock(&s.mutex)
		return 0, true // EOF
	}
	n = min(avail, len(out))
	copy(out[:n], s.inbound[s.in_off:s.in_off + n])
	s.in_off += n
	if s.in_off == len(s.inbound) {
		clear(&s.inbound)
		s.in_off = 0
	}
	sync.mutex_unlock(&s.mutex)
	credit: [4]byte
	put_u32(credit[:], u32(n))
	_ = send_op(s.mux, s.id, TUNNEL_OP_WINDOW, credit[:])
	return n, true
}

// stream_read_timeout is stream_read with a bound on the wait: timed_out (and
// n = 0, ok = true) when nothing arrived within `timeout`.
stream_read_timeout :: proc(s: ^Tunnel_Stream, out: []byte, timeout: time.Duration) -> (n: int, ok: bool, timed_out: bool) {
	if len(out) == 0 do return 0, true, false
	deadline := time.tick_add(time.tick_now(), timeout)
	sync.mutex_lock(&s.mutex)
	for len(s.inbound) - s.in_off == 0 && !s.in_eof && !s.reset {
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 {
			sync.mutex_unlock(&s.mutex)
			return 0, true, true
		}
		_ = sync.cond_wait_with_timeout(&s.cond, &s.mutex, left)
	}
	sync.mutex_unlock(&s.mutex)
	n, ok = stream_read(s, out) // data, EOF or reset is ready: does not block
	return n, ok, false
}

// stream_write sends all of data, waiting for credit. false once the stream was
// reset or the channel died.
stream_write :: proc(s: ^Tunnel_Stream, data: []byte) -> bool {
	rest := data
	for len(rest) > 0 {
		sync.mutex_lock(&s.mutex)
		for s.send_credit == 0 && !s.reset do sync.cond_wait(&s.cond, &s.mutex)
		if s.reset {
			sync.mutex_unlock(&s.mutex)
			return false
		}
		k := min(len(rest), s.send_credit, TUNNEL_DATA_MAX)
		s.send_credit -= k
		sync.mutex_unlock(&s.mutex)
		if !send_op(s.mux, s.id, TUNNEL_OP_DATA, rest[:k]) {
			stream_mark_reset(s)
			return false
		}
		rest = rest[k:]
	}
	return true
}

// stream_close_write tells the peer no more data follows.
stream_close_write :: proc(s: ^Tunnel_Stream) {
	sync.mutex_lock(&s.mutex)
	skip := s.reset || s.out_eof
	s.out_eof = true
	sync.mutex_unlock(&s.mutex)
	if !skip do _ = send_op(s.mux, s.id, TUNNEL_OP_EOF)
}

// stream_reset drops the stream in both directions and tells the peer.
stream_reset :: proc(s: ^Tunnel_Stream) {
	sync.mutex_lock(&s.mutex)
	was := s.reset
	sync.mutex_unlock(&s.mutex)
	stream_mark_reset(s)
	if !was do _ = send_op(s.mux, s.id, TUNNEL_OP_RESET)
}

// stream_abort ends the stream locally WITHOUT writing to the channel: readers
// and writers wake and fail. Safe to call from any thread while holding other
// locks (no blocking send); the owner tells the peer with stream_send_reset.
stream_abort :: proc(s: ^Tunnel_Stream) {
	stream_mark_reset(s)
}

// stream_send_reset sends RESET to the peer even if the stream was aborted
// locally (stream_reset skips the send for an already-reset stream). Call it on
// the stream owner's own thread: it may block on a slow channel.
stream_send_reset :: proc(s: ^Tunnel_Stream) {
	_ = send_op(s.mux, s.id, TUNNEL_OP_RESET)
}

stream_is_reset :: proc(s: ^Tunnel_Stream) -> bool {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	return s.reset
}

// stream_retain adds an owner (e.g. a second pump thread).
stream_retain :: proc(s: ^Tunnel_Stream) { sync.atomic_add(&s.refs, 1) }

// stream_release drops an owner. The last one removes the stream from the
// registry (resetting it if the peer may still send) and frees it.
stream_release :: proc(s: ^Tunnel_Stream) {
	if sync.atomic_sub(&s.refs, 1) != 1 do return
	m := s.mux
	sync.mutex_lock(&m.mutex)
	cur, registered := m.streams[s.id]
	registered = registered && cur == s
	if registered do delete_key(&m.streams, s.id)
	m.live -= 1
	sync.mutex_unlock(&m.mutex)
	sync.mutex_lock(&s.mutex)
	done := s.reset || (s.in_eof && s.out_eof)
	sync.mutex_unlock(&s.mutex)
	// The peer may still be sending, or waiting for our data: tell it the
	// stream is gone.
	if registered && !done do _ = send_op(m, s.id, TUNNEL_OP_RESET)
	heap := runtime.heap_allocator()
	delete(s.inbound)
	free(s, heap)
}
