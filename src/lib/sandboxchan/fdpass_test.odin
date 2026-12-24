#+build !windows
package sandboxchan

import "core:sys/posix"
import "core:testing"
import "core:time"
import local_socket "odin_test:lib/local_socket"

// One fd crosses a unix socket and still works on the other side; a plain byte
// without an fd, or a peer that closes, gives no fd.
@(test)
test_fd_send_recv_one_fd :: proc(t: ^testing.T) {
	a, b, ok := local_socket.pair()
	if !testing.expect(t, ok, "pair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	x, y, ok2 := local_socket.pair()
	if !testing.expect(t, ok2, "payload pair") do return
	defer local_socket.close(y)
	testing.expect(t, fd_send(a, posix.FD(x)), "sent")
	local_socket.close(x) // the receiver holds its own copy now
	got, received := fd_recv(b, time.time_add(time.now(), time.Second))
	if !testing.expect(t, received && got >= 0, "received") do return
	defer posix.close(got)
	testing.expect(t, posix.fcntl(got, .GETFD) & i32(posix.FD_CLOEXEC) != 0, "close-on-exec until placed")
	testing.expect(t, send_all(local_socket.Socket(got), transmute([]byte)string("hi")), "write through the passed fd")
	buf: [2]byte
	testing.expect(t, recv_all(y, buf[:]) && string(buf[:]) == "hi", "bytes arrive")

	// A byte with no fd attached is refused.
	plain := [1]byte{'F'}
	_ = send_all(a, plain[:])
	_, none := fd_recv(b, time.time_add(time.now(), time.Second))
	testing.expect(t, !none, "no fd, no channel")
	// Nothing sent: the deadline ends the wait.
	started := time.tick_now()
	_, late := fd_recv(b, time.time_add(time.now(), 200 * time.Millisecond))
	testing.expect(t, !late && time.tick_since(started) < time.Second, "bounded wait")
}
