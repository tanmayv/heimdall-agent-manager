#+build darwin
package main

import "core:c"
import "core:os"
import "core:sys/posix"
import "core:time"

// macOS has no SOCK_CLOEXEC or MSG_DONTWAIT. Mark both ends close-on-exec
// right after creation, make only the bridge end non-blocking (the ends are
// separate open file descriptions) and turn off SIGPIPE on the bridge end.
@(private="file")
DARWIN_SO_NOSIGPIPE :: 0x1022

bridge_embedding_query_channel :: proc() -> (channel, peer: ^os.File) {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) != .OK do return
	ok := fds[1] > 2 // the launcher dup2s the peer; a no-op dup2 would keep CLOEXEC
	for fd in fds do ok = ok && posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC)) != -1
	flags := posix.fcntl(fds[0], .GETFL)
	ok = ok && flags != -1 && posix.fcntl(fds[0], .SETFL, flags | c.int(posix.O_NONBLOCK)) != -1
	one: c.int = 1
	ok = ok && posix.setsockopt(fds[0], posix.SOL_SOCKET, posix.Sock_Option(DARWIN_SO_NOSIGPIPE), &one, size_of(one)) == .OK
	if !ok {
		_ = posix.close(fds[0])
		_ = posix.close(fds[1])
		return
	}
	return os.new_file(uintptr(fds[0]), ""), os.new_file(uintptr(fds[1]), "")
}

bridge_embedding_query_exchange :: proc(channel: ^os.File, frame, reply: []byte, deadline := time.Tick{}) -> bool {
	fd := posix.FD(os.fd(channel))
	stop := deadline if deadline._nsec != 0 else time.tick_add(time.tick_now(), BRIDGE_EMBEDDING_QUERY_REPLY_TIMEOUT)
	return bridge_embedding_query_transfer(fd, frame, true, stop) &&
		bridge_embedding_query_transfer(fd, reply, false, stop)
}

@(private="file")
bridge_embedding_query_transfer :: proc(fd: posix.FD, bytes: []byte, writing: bool, deadline: time.Tick) -> bool {
	offset := 0
	for offset < len(bytes) {
		if recall_delivery_deadline_passed(deadline) do return false
		rest := bytes[offset:]
		n := posix.send(fd, raw_data(rest), c.size_t(len(rest)), {.NOSIGNAL}) if writing else
			posix.recv(fd, raw_data(rest), c.size_t(len(rest)), {})
		if n < 0 {
			#partial switch posix.errno() {
			case .EINTR: continue
			case .EAGAIN:
				time.sleep(time.Millisecond)
				continue
			}
			return false
		}
		if n == 0 do return false
		offset += int(n)
	}
	return true
}
