#+build !windows
package main

import "core:os"
import "core:sys/posix"
import "core:time"
import ws "odin_test:lib/ws"

Bridge_Hub_Wait :: struct {
	inbound: posix.FD,
	read, write: ^os.File,
}

bridge_hub_wait_init :: proc(w: ^Bridge_Hub_Wait, conn: ^ws.Connection) -> bool {
	socket, ok := ws.active_socket(conn)
	if !ok do return false
	read, write, err := os.pipe()
	if err != nil do return false
	files := [2]^os.File{read, write}
	for file in files {
		fd := posix.FD(os.fd(file))
		flags := posix.fcntl(fd, .GETFL)
		if flags < 0 || posix.fcntl(fd, .SETFL, flags | posix.O_NONBLOCK) < 0 {
			_ = os.close(read)
			_ = os.close(write)
			return false
		}
	}
	w^ = {posix.FD(socket), read, write}
	return true
}

bridge_hub_wait_close :: proc(w: ^Bridge_Hub_Wait) {
	if w.read == nil do return
	_ = os.close(w.read)
	_ = os.close(w.write)
}

bridge_hub_wait_signal :: proc(ctx: rawptr) {
	w := (^Bridge_Hub_Wait)(ctx)
	fd := posix.FD(os.fd(w.write))
	mark: byte = 1
	for posix.write(fd, &mark, 1) < 0 && posix.errno() == .EINTR {}
	// EAGAIN means the non-blocking pipe already has a pending wake.
}

bridge_hub_wait :: proc(w: ^Bridge_Hub_Wait, delay: time.Duration) -> bool {
	if w.read == nil {
		time.sleep(delay)
		return false
	}
	fds := [2]posix.pollfd{
		{fd = w.inbound, events = {.IN}},
		{fd = posix.FD(os.fd(w.read)), events = {.IN}},
	}
	result := posix.poll(&fds[0], len(fds), i32(delay / time.Millisecond))
	if result > 0 && .IN in fds[1].revents {
		buf: [64]byte
		_ = posix.read(fds[1].fd, &buf[0], uint(len(buf)))
	}
	return result > 0
}
