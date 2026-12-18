#+build !windows
package sandboxchan

// Sandbox agent channel framing (docs/specs/sandboxed-agents.md §5.3, S1 findings):
// one pre-connected socket per sandboxed instance, inherited by the box as an FD.
// Many logical request/response exchanges share it, each tagged with a stream id.
//
//   frame := u32 big-endian body length | body
//   body  := u32 big-endian stream id   | payload (one JSONL request or reply line,
//                                         without the trailing newline)
//
// The box side (ham-ctl sandbox forward) opens a stream per ham-ctl connection,
// sends exactly one request frame and waits for exactly one reply frame on the
// same stream id. The bridge side answers each stream independently, so a long
// poll on one stream never blocks another.

import "core:c"
import "core:sync"
import "core:sys/posix"
import local_socket "odin_test:lib/local_socket"

MAX_FRAME_BYTES :: 64 * 1024 * 1024 + 4 // matches the local endpoint's line cap

// MAX_REQUEST_BYTES bounds what an untrusted box may send in one frame (the
// bridge reads with it); replies use MAX_FRAME_BYTES.
MAX_REQUEST_BYTES :: 1024 * 1024 + 4

Writer :: struct {
	sock:   local_socket.Socket,
	mutex:  sync.Mutex,
	closed: bool, // under mutex: once set, write_frame refuses (the fd may be reused)
}

// writer_close marks the writer closed; later writes fail instead of reaching
// whatever socket reuses the fd number.
writer_close :: proc(w: ^Writer) {
	sync.mutex_lock(&w.mutex)
	w.closed = true
	sync.mutex_unlock(&w.mutex)
}

put_u32 :: proc(b: []byte, v: u32) {
	b[0] = byte(v >> 24); b[1] = byte(v >> 16); b[2] = byte(v >> 8); b[3] = byte(v)
}

get_u32 :: proc(b: []byte) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

// send_all never raises SIGPIPE: a peer that went away (a stopped box, a closed
// bridge end) is an ordinary failed send, not a process kill.
send_all :: proc(s: local_socket.Socket, bytes: []byte) -> bool {
	sent := 0
	for sent < len(bytes) {
		rest := bytes[sent:]
		n := posix.send(s, raw_data(rest), c.size_t(len(rest)), {.NOSIGNAL})
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return false
		sent += int(n)
	}
	return true
}

recv_all :: proc(s: local_socket.Socket, buf: []byte) -> bool {
	got := 0
	for got < len(buf) {
		n, err := local_socket.recv_ex(s, buf[got:])
		if err == .Interrupted do continue
		if n <= 0 do return false
		got += n
	}
	return true
}

// write_frame sends one frame; frames from concurrent writers never interleave.
write_frame :: proc(w: ^Writer, stream_id: u32, payload: string) -> bool {
	if len(payload) + 4 > MAX_FRAME_BYTES do return false
	header: [8]byte
	put_u32(header[0:4], u32(len(payload) + 4))
	put_u32(header[4:8], stream_id)
	sync.mutex_lock(&w.mutex)
	defer sync.mutex_unlock(&w.mutex)
	if w.closed do return false
	if !send_all(w.sock, header[:]) do return false
	if len(payload) > 0 && !send_all(w.sock, transmute([]byte)payload) do return false
	return true
}

// read_frame reads one frame; the payload is allocated with `allocator`.
// ok=false on EOF, a short read or an oversized/undersized frame.
read_frame :: proc(sock: local_socket.Socket, allocator := context.allocator, max_bytes: u32 = MAX_FRAME_BYTES) -> (stream_id: u32, payload: string, ok: bool) {
	header: [8]byte
	if !recv_all(sock, header[:]) do return 0, "", false
	n := get_u32(header[0:4])
	if n < 4 || n > max_bytes do return 0, "", false
	stream_id = get_u32(header[4:8])
	body := make([]byte, int(n) - 4, allocator)
	if len(body) > 0 && !recv_all(sock, body) {
		delete(body, allocator)
		return 0, "", false
	}
	return stream_id, string(body), true
}
