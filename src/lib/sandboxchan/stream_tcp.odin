#+build !windows
package sandboxchan

// TCP endpoints of the authenticated stream transport (handshake.odin). The
// bridge listens on IPv4 loopback only; the VM-side launcher dials the address
// the bridge names (on macOS, gvproxy's 192.168.127.254 forwards to the Mac's
// 127.0.0.1). Both return plain fds so the channel code (local_socket) can use
// them like the socketpair end it replaces.

import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import local_socket "odin_test:lib/local_socket"

@(private = "file")
stream_sockaddr :: proc(ip: [4]u8, port: int) -> posix.sockaddr_in {
	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD do sa.sin_len = size_of(sa)
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(u16be(port))
	sa.sin_addr.s_addr = transmute(posix.in_addr_t)ip
	return sa
}

// stream_parse_ip4 parses a dotted IPv4 literal (no names: nothing is resolved).
stream_parse_ip4 :: proc(s: string) -> (ip: [4]u8, ok: bool) {
	parts := strings.split(s, ".", context.temp_allocator)
	if len(parts) != 4 do return
	for p, i in parts {
		if len(p) == 0 || len(p) > 3 do return
		v, vok := strconv.parse_uint(p, 10)
		if !vok || v > 255 do return
		ip[i] = u8(v)
	}
	return ip, true
}

// stream_listen_loopback binds 127.0.0.1:<ephemeral> with a backlog of one and
// returns the listener and its port. The listener is close-on-exec and
// non-blocking: a queued connection reset between poll and accept must not
// leave accept() blocked past the deadline (BSD/macOS drop it from the queue).
stream_listen_loopback :: proc() -> (listener: local_socket.Socket, port: int, ok: bool) {
	fd := posix.socket(.INET, .STREAM, .TCP)
	if fd < 0 do return local_socket.INVALID_SOCKET, 0, false
	defer if !ok do posix.close(fd)
	_ = posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | i32(posix.O_NONBLOCK)) < 0 do return
	sa := stream_sockaddr({127, 0, 0, 1}, 0)
	if posix.bind(fd, (^posix.sockaddr)(&sa), posix.socklen_t(size_of(sa))) != .OK do return
	if posix.listen(fd, 1) != .OK do return
	bound: posix.sockaddr_in
	l := posix.socklen_t(size_of(bound))
	if posix.getsockname(fd, (^posix.sockaddr)(&bound), &l) != .OK do return
	port = int(u16be(bound.sin_port))
	ok = port > 0
	return fd, port, ok
}

// stream_accept waits up to timeout for one connection. ready = false on a
// timeout; ok = false when the listener failed (closed).
stream_accept :: proc(listener: local_socket.Socket, timeout: time.Duration) -> (conn: local_socket.Socket, ready: bool, ok: bool) {
	pfd := posix.pollfd{fd = listener, events = {.IN}}
	n := posix.poll(&pfd, 1, i32(max(time.duration_milliseconds(timeout), 0)))
	if n < 0 do return local_socket.INVALID_SOCKET, false, posix.errno() == .EINTR
	if n == 0 do return local_socket.INVALID_SOCKET, false, true
	if .NVAL in pfd.revents || .ERR in pfd.revents do return local_socket.INVALID_SOCKET, false, false
	fd := posix.accept(listener, nil, nil)
	if fd < 0 {
		#partial switch posix.errno() {
		case .EAGAIN, .EINTR, .ECONNABORTED:
			return local_socket.INVALID_SOCKET, false, true // the queued peer went away: not ready
		}
		return local_socket.INVALID_SOCKET, false, false
	}
	_ = posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	// macOS accepted sockets inherit O_NONBLOCK from the listener; the channel
	// code expects a blocking fd.
	if flags := posix.fcntl(fd, .GETFL); flags < 0 || posix.fcntl(fd, .SETFL, flags & ~i32(posix.O_NONBLOCK)) < 0 {
		posix.close(fd)
		return local_socket.INVALID_SOCKET, false, true
	}
	return fd, true, true
}

// stream_dial connects to ip:port with a bounded connect and returns a blocking fd.
stream_dial :: proc(ip: [4]u8, port: int, timeout: time.Duration) -> (local_socket.Socket, bool) {
	if port <= 0 || port > 65535 do return local_socket.INVALID_SOCKET, false
	fd := posix.socket(.INET, .STREAM, .TCP)
	if fd < 0 do return local_socket.INVALID_SOCKET, false
	ok := false
	defer if !ok do posix.close(fd)
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | i32(posix.O_NONBLOCK)) < 0 do return local_socket.INVALID_SOCKET, false
	sa := stream_sockaddr(ip, port)
	if posix.connect(fd, (^posix.sockaddr)(&sa), posix.socklen_t(size_of(sa))) != .OK {
		if posix.errno() != .EINPROGRESS do return local_socket.INVALID_SOCKET, false
		pfd := posix.pollfd{fd = fd, events = {.OUT}}
		if posix.poll(&pfd, 1, i32(time.duration_milliseconds(timeout))) != 1 do return local_socket.INVALID_SOCKET, false
		soerr: i32
		l := posix.socklen_t(size_of(soerr))
		if posix.getsockopt(fd, posix.SOL_SOCKET, .ERROR, &soerr, &l) != .OK || soerr != 0 do return local_socket.INVALID_SOCKET, false
	}
	if posix.fcntl(fd, .SETFL, flags) < 0 do return local_socket.INVALID_SOCKET, false
	ok = true
	return fd, true
}
