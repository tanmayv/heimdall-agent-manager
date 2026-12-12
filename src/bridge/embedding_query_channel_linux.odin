package main

import "core:os"
import "core:sys/linux"
import "core:time"

bridge_embedding_query_channel :: proc() -> (channel, peer: ^os.File) {
	fds: [2]linux.Fd
	// socketpair takes the kernel type/flags word directly. Only the peer's
	// dup2'd stdin and stdout survive exec, even if another thread forks here.
	cloexec: linux.Socket_FD_Flags = {.CLOEXEC}
	kind := linux.Socket_Type(int(linux.Socket_Type.STREAM) | int(transmute(i32)cloexec))
	if linux.socketpair(.UNIX, kind, linux.Protocol(0), &fds) != nil do return
	// The process launcher dup2s the peer to both standard streams. A
	// no-op dup2 would leave CLOEXEC set if the peer were already fd 0 or 1.
	if fds[1] <= 2 {
		_ = linux.close(fds[0])
		_ = linux.close(fds[1])
		return
	}
	// Linux os.new_file ignores the name; label the ends anyway for errors and debugging.
	return os.new_file(uintptr(fds[0]), "embedding-query"), os.new_file(uintptr(fds[1]), "embedding-query-peer")
}

bridge_embedding_query_exchange :: proc(channel: ^os.File, frame, reply: []byte, deadline := time.Tick{}) -> bool {
	fd := linux.Fd(os.fd(channel))
	stop := deadline if deadline._nsec != 0 else time.tick_add(time.tick_now(), BRIDGE_EMBEDDING_QUERY_REPLY_TIMEOUT)
	return bridge_embedding_query_transfer(fd, frame, true, stop) &&
		bridge_embedding_query_transfer(fd, reply, false, stop)
}

@(private="file")
bridge_embedding_query_transfer :: proc(fd: linux.Fd, bytes: []byte, writing: bool, deadline: time.Tick) -> bool {
	offset := 0
	for offset < len(bytes) {
		if recall_delivery_deadline_passed(deadline) do return false
		n: int
		err: linux.Errno
		if writing {
			n, err = linux.send(fd, bytes[offset:], {.DONTWAIT, .NOSIGNAL})
		} else {
			n, err = linux.recv(fd, bytes[offset:], {.DONTWAIT})
		}
		if err == .EINTR do continue
		if err == .EAGAIN {
			time.sleep(time.Millisecond)
			continue
		}
		if err != nil || n <= 0 do return false
		offset += n
	}
	return true
}
