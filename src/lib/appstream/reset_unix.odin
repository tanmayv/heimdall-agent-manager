#+build linux, darwin, freebsd, openbsd, netbsd
package appstream

import "core:net"
import "core:sys/posix"

// reset_close closes a connection with a reset (SO_LINGER 0), so the program on it sees an error
// rather than a clean end. core:net cannot set this option: it passes a timeval for SO_LINGER.
reset_close :: proc(socket: net.TCP_Socket) {
	l := posix.linger{l_onoff = 1, l_linger = 0}
	_ = posix.setsockopt(posix.FD(socket), posix.SOL_SOCKET, .LINGER, &l, size_of(l))
	net.close(socket)
}
