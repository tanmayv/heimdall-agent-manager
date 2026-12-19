#+build !windows
package sandboxchan

// Passing one fd over a unix socket (SCM_RIGHTS). On macOS the authenticated
// stream is dialled by `ham-ctl sandbox vm-hold` (a non-PTY ssh session that
// receives the secret on stdin) and handed to `ham-ctl sandbox vm-launch` (the
// PTY ssh session that runs podman), both inside the Podman VM. The secret
// stays in vm-hold; only the authenticated fd crosses.

import "core:c"
import "core:sys/posix"
import "core:time"
import local_socket "odin_test:lib/local_socket"

// Ancillary buffer layout for exactly one int fd. The kernel aligns cmsg
// headers and data to size_t on Linux and to 4 bytes on the BSDs.
@(private = "file")
FDPASS_ALIGN :: size_of(c.size_t) when ODIN_OS == .Linux else 4
@(private = "file")
fdpass_align :: #force_inline proc "contextless" (n: int) -> int { return (n + FDPASS_ALIGN - 1) &~ (FDPASS_ALIGN - 1) }
@(private = "file")
FDPASS_HDR :: (size_of(posix.cmsghdr) + FDPASS_ALIGN - 1) &~ (FDPASS_ALIGN - 1)
@(private = "file")
FDPASS_SPACE :: FDPASS_HDR + ((size_of(c.int) + FDPASS_ALIGN - 1) &~ (FDPASS_ALIGN - 1))

// fd_send sends `fd` (and one marker byte) over the unix socket `s`.
fd_send :: proc(s: local_socket.Socket, fd: posix.FD) -> bool {
	marker := [1]byte{'F'}
	iov := posix.iovec{iov_base = raw_data(marker[:]), iov_len = 1}
	ctrl: [FDPASS_SPACE]byte
	msg: posix.msghdr
	msg.msg_iov = &iov
	msg.msg_iovlen = 1
	msg.msg_control = raw_data(ctrl[:])
	msg.msg_controllen = auto_cast len(ctrl)
	h := (^posix.cmsghdr)(raw_data(ctrl[:]))
	h.cmsg_level = posix.SOL_SOCKET
	h.cmsg_type = posix.SCM_RIGHTS
	h.cmsg_len = auto_cast (FDPASS_HDR + size_of(c.int))
	(^c.int)(&ctrl[FDPASS_HDR])^ = c.int(fd)
	for {
		n := posix.sendmsg(posix.FD(s), &msg, {})
		if n == 1 do return true
		if n < 0 && posix.errno() == .EINTR do continue
		return false
	}
}

// fd_recv waits until `deadline` for one fd sent with fd_send. The received fd
// is close-on-exec; the caller places it where it belongs.
fd_recv :: proc(s: local_socket.Socket, deadline: time.Time) -> (fd: posix.FD, ok: bool) {
	for {
		left := time.diff(time.now(), deadline)
		if left <= 0 do return -1, false
		ready, alive := local_socket.poll_readable(s, max(int(time.duration_milliseconds(left)), 1))
		if !alive do return -1, false
		if ready do break
	}
	marker: [1]byte
	iov := posix.iovec{iov_base = raw_data(marker[:]), iov_len = 1}
	ctrl: [FDPASS_SPACE * 2]byte // room for a peer that sends more than one fd
	msg: posix.msghdr
	msg.msg_iov = &iov
	msg.msg_iovlen = 1
	msg.msg_control = raw_data(ctrl[:])
	msg.msg_controllen = auto_cast len(ctrl)
	n: c.ssize_t
	for {
		n = posix.recvmsg(posix.FD(s), &msg, {})
		if n < 0 && posix.errno() == .EINTR do continue
		break
	}
	if n != 1 || marker[0] != 'F' do return -1, false
	got: [4]posix.FD
	ngot := 0
	off := 0
	for off + FDPASS_HDR <= int(msg.msg_controllen) {
		h := (^posix.cmsghdr)(&ctrl[off])
		hlen := int(h.cmsg_len)
		if hlen < FDPASS_HDR || off + hlen > int(msg.msg_controllen) do break
		if h.cmsg_level == posix.SOL_SOCKET && h.cmsg_type == posix.SCM_RIGHTS {
			for p := off + FDPASS_HDR; p + size_of(c.int) <= off + hlen; p += size_of(c.int) {
				fd_in := posix.FD((^c.int)(&ctrl[p])^)
				if ngot < len(got) {
					got[ngot] = fd_in
					ngot += 1
				} else {
					posix.close(fd_in)
				}
			}
		}
		off += fdpass_align(hlen)
	}
	// Exactly one fd, and the message was not truncated; anything else is closed.
	if ngot != 1 || .CTRUNC in msg.msg_flags {
		for x in got[:ngot] do posix.close(x)
		return -1, false
	}
	_ = posix.fcntl(got[0], .SETFD, posix.FD_CLOEXEC)
	return got[0], true
}
