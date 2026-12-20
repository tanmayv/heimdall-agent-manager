#+build !windows
package sandboxchan

// Reverse stream transport for the Apple container runtime (approved plan
// task_18f2f1845df8f7ed, REQ-SBX-APL-4/5).
//
// Apple's `container` runs each box in its own micro-VM: no host fd can be
// inherited, and the box has no network. `container run --publish-socket
// HOST:BOX` relays a unix socket the BOX listens on to HOST. So the roles of
// MR1 are reversed: the box's forwarder listens (stream_listen_unix +
// stream_accept_authenticated, handshake server side) and the bridge dials the
// published host path (handshake client side). The handshake itself is
// unchanged (handshake.odin): both sides prove the per-launch secret over fresh
// nonces before the stream is adopted, so a process that reaches either end
// first gets nothing.
//
// The relay accepts host connections even before the box listens and then
// closes them without a byte (measured on container 1.8.0), so the dialer
// retries a peer that never spoke without counting it as a failed handshake.
//
// The secret reaches the box as a small file (channel_secret_format) in a
// read-only mount; the bridge deletes it once the channel exists or the launch
// gives up. It never goes into argv, env (container inspect shows env), the PTY
// or logs.

import "core:strings"
import "core:sys/posix"
import "core:time"
import local_socket "odin_test:lib/local_socket"

// How long the box waits for an authenticated bridge, and how many failed
// handshakes it tolerates first (same bounds as the bridge's MR1 listener).
CHANNEL_LISTEN_DEADLINE     :: 30 * time.Second
CHANNEL_LISTEN_MAX_FAILURES :: 8

CHANNEL_SECRET_MAGIC :: "ham-sandbox-channel/v1"

// stream_listen_unix binds path 0600 from the start (umask, no chmod window),
// close-on-exec and non-blocking (stream_accept polls it), backlog 4.
stream_listen_unix :: proc(path: string) -> (listener: local_socket.Socket, ok: bool) {
	if !local_socket.path_fits(path) do return local_socket.INVALID_SOCKET, false
	old_mask := posix.umask({.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	fd, listening := local_socket.listen(path, 4)
	posix.umask(old_mask)
	if !listening do return local_socket.INVALID_SOCKET, false
	_ = posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | i32(posix.O_NONBLOCK)) < 0 {
		local_socket.close(fd)
		return local_socket.INVALID_SOCKET, false
	}
	return fd, true
}

// stream_accept_authenticated serves the listener until one dialer proves the
// secret (handshake server side), then returns that connection. Each handshake
// has one absolute deadline (never past `deadline`); it gives up after
// max_failures failed handshakes or at `deadline`. The caller closes the
// listener afterwards (one-shot) and owns conn.
stream_accept_authenticated :: proc(listener: local_socket.Socket, secret: ^Stream_Secret, instance_id, token_hash: string, deadline: time.Time, max_failures := CHANNEL_LISTEN_MAX_FAILURES) -> (conn: local_socket.Socket, ok: bool, reason: string) {
	failures := 0
	reason = "no bridge connected"
	for {
		remaining := time.diff(time.now(), deadline)
		if remaining <= 0 do return local_socket.INVALID_SOCKET, false, reason
		c, ready, alive := stream_accept(listener, min(remaining, 250 * time.Millisecond))
		if !alive do return local_socket.INVALID_SOCKET, false, "the channel listener failed"
		if !ready do continue
		authed, why := stream_handshake_server(c, secret, instance_id, token_hash, stream_deadline(STREAM_HANDSHAKE_TIMEOUT, deadline))
		if authed do return c, true, ""
		local_socket.close(c)
		failures += 1
		reason = why
		if failures >= max_failures do return local_socket.INVALID_SOCKET, false, "too many failed channel handshakes"
	}
}

// stream_dial_unix connects to a unix socket path (blocking fd). A relay
// that is not ready may accept and then close: callers retry.
stream_dial_unix :: proc(path: string) -> (local_socket.Socket, bool) {
	fd, ok := local_socket.dial(path)
	if !ok do return local_socket.INVALID_SOCKET, false
	_ = posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	return fd, true
}

// channel_secret_format renders the box's channel secret file:
//   ham-sandbox-channel/v1\n<instance_id>\n<token_hash>\n<64 hex>\n
// The caller writes it 0600 and wipes the returned bytes.
channel_secret_format :: proc(secret: ^Stream_Secret, instance_id, token_hash: string, allocator := context.allocator) -> []byte {
	hex: Stream_Secret_Hex
	stream_secret_to_hex(secret, &hex)
	defer stream_secret_hex_wipe(&hex)
	n := len(CHANNEL_SECRET_MAGIC) + 1 + len(instance_id) + 1 + len(token_hash) + 1 + len(hex) + 1
	out := make([]byte, n, allocator)
	i := copy(out, CHANNEL_SECRET_MAGIC)
	out[i] = '\n'; i += 1
	i += copy(out[i:], instance_id)
	out[i] = '\n'; i += 1
	i += copy(out[i:], token_hash)
	out[i] = '\n'; i += 1
	i += copy(out[i:], hex[:])
	out[i] = '\n'
	return out
}

// channel_secret_parse reads channel_secret_format output. The identity strings
// point into text.
channel_secret_parse :: proc(text: string) -> (secret: Stream_Secret, instance_id, token_hash: string, ok: bool) {
	rest := text
	fields: [4]string
	for i in 0 ..< 4 {
		nl := strings.index_byte(rest, '\n')
		if nl < 0 do return
		fields[i] = rest[:nl]
		rest = rest[nl + 1:]
	}
	if rest != "" || fields[0] != CHANNEL_SECRET_MAGIC do return
	if fields[1] == "" || len(fields[1]) > STREAM_MAX_INSTANCE || fields[2] == "" do return
	s, hex_ok := stream_secret_from_hex(fields[3])
	if !hex_ok do return
	return s, fields[1], fields[2], true
}
