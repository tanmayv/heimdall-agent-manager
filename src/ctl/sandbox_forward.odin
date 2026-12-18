#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// `ham-ctl sandbox forward` runs inside a sandbox box (docs/specs/sandboxed-agents.md
// §5.3, S1 findings). It owns the instance's inherited channel FD and listens on a
// box-local unix socket; every ham-ctl call in the box connects there exactly as it
// would to bridge.sock (one JSONL request line, one reply line), and the forwarder
// carries each exchange as its own stream over the single channel.
//
//   ham-ctl sandbox forward [--fd 3] [--listen /run/heimdall/agent.sock]

SANDBOX_FORWARD_DEFAULT_LISTEN :: "/run/heimdall/agent.sock"
SANDBOX_FORWARD_MAX_LINE :: 64 * 1024 * 1024

Sandbox_Forward_Waiter :: struct {
	sema:  sync.Sema,
	reply: string, // owned once delivered
	ok:    bool,
}

Sandbox_Forwarder :: struct {
	writer:  sandboxchan.Writer,
	mutex:   sync.Mutex,
	pending: map[u32]^Sandbox_Forward_Waiter,
	next_id: u32,
	dead:    bool,
}

ctl_sandbox_command :: proc(cmd: []string, args: []string) {
	if len(cmd) >= 2 && cmd[1] == "launch" {
		os.exit(ctl_sandbox_launch(args))
	}
	if len(cmd) >= 2 && cmd[1] == "reap" {
		os.exit(ctl_sandbox_reap(args))
	}
	if len(cmd) < 2 || cmd[1] != "forward" {
		fmt.eprintln("usage: ham-ctl sandbox forward [--fd N] [--listen PATH] | ham-ctl sandbox launch --instance ID --container NAME -- podman ... | ham-ctl sandbox reap --instance ID --container NAME")
		os.exit(2)
	}
	fd_text := option_value(args, "--fd", "3")
	fd, parsed := strconv.parse_int(fd_text)
	if !parsed || fd < 0 {
		fmt.eprintln("sandbox forward: --fd must be a file descriptor number")
		os.exit(2)
	}
	listen_path := option_value(args, "--listen", SANDBOX_FORWARD_DEFAULT_LISTEN)
	fwd := sandbox_forwarder_make(local_socket.Socket(fd))
	if !sandbox_forward_serve(fwd, listen_path) {
		fmt.eprintln("sandbox forward: cannot listen on", listen_path)
		os.exit(1)
	}
}

sandbox_forwarder_make :: proc(channel: local_socket.Socket) -> ^Sandbox_Forwarder {
	// Shared across threads: heap-owned, never a caller's (possibly tracking) allocator.
	heap := runtime.heap_allocator()
	fwd := new(Sandbox_Forwarder, heap)
	fwd.writer = sandboxchan.Writer{sock = channel}
	fwd.pending = make(map[u32]^Sandbox_Forward_Waiter, heap)
	thread.run_with_poly_data(fwd, sandbox_forward_reader)
	return fwd
}

// sandbox_forward_serve listens on path (0600) and serves clients until the
// listener fails. Each client is one request/reply exchange.
sandbox_forward_serve :: proc(fwd: ^Sandbox_Forwarder, path: string) -> bool {
	local_socket.remove_path(path)
	// Create the socket 0600 from the start (no chmod window).
	old_mask := posix.umask({.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	listener, ok := local_socket.listen(path, 64)
	posix.umask(old_mask)
	if !ok do return false
	failures := 0
	for {
		client, accepted := local_socket.accept(listener)
		if !accepted {
			// A dead listener must not spin: give up after repeated failures.
			failures += 1
			if failures >= 100 do return false
			continue
		}
		failures = 0
		data := new(Sandbox_Forward_Client)
		data^ = {fwd = fwd, sock = client}
		thread.run_with_poly_data(data, sandbox_forward_client)
	}
}

Sandbox_Forward_Client :: struct {
	fwd:  ^Sandbox_Forwarder,
	sock: local_socket.Socket,
}

// sandbox_forward_exchange sends one request line over the channel and waits for
// its reply line (without the newline). Exposed for tests.
sandbox_forward_exchange :: proc(fwd: ^Sandbox_Forwarder, line: string) -> (string, bool) {
	heap := runtime.heap_allocator()
	waiter := new(Sandbox_Forward_Waiter, heap)
	sync.mutex_lock(&fwd.mutex)
	if fwd.dead {
		sync.mutex_unlock(&fwd.mutex)
		free(waiter, heap)
		return "", false
	}
	fwd.next_id += 1
	id := fwd.next_id
	fwd.pending[id] = waiter
	sync.mutex_unlock(&fwd.mutex)
	if !sandboxchan.write_frame(&fwd.writer, id, strings.trim_right(line, "\r\n")) {
		sync.mutex_lock(&fwd.mutex)
		delete_key(&fwd.pending, id)
		sync.mutex_unlock(&fwd.mutex)
		free(waiter, heap)
		return "", false
	}
	sync.sema_wait(&waiter.sema)
	reply, ok := waiter.reply, waiter.ok
	free(waiter, heap)
	// The reply is heap-owned; hand the caller a copy in its own allocator.
	out := strings.clone(reply)
	if ok do delete(reply, heap)
	return out, ok
}

@(private = "file")
sandbox_forward_client :: proc(c: ^Sandbox_Forward_Client) {
	defer { local_socket.close(c.sock); free(c) }
	line := make([dynamic]byte)
	defer delete(line)
	buf: [65536]byte
	for {
		n := local_socket.recv(c.sock, buf[:])
		if n <= 0 do break
		append(&line, ..buf[:n])
		if len(line) > SANDBOX_FORWARD_MAX_LINE do return
		if idx := strings.index_byte(string(line[:]), '\n'); idx >= 0 {
			resize(&line, idx)
			break
		}
	}
	if len(line) == 0 do return
	reply, ok := sandbox_forward_exchange(c.fwd, string(line[:]))
	if !ok do reply = strings.clone(`{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"sandbox_channel_closed","message":"the sandbox channel to the bridge is closed"}}`)
	defer delete(reply)
	out := strings.concatenate({reply, "\n"})
	defer delete(out)
	_ = sandboxchan.send_all(c.sock, transmute([]byte)out) // no SIGPIPE if the client left
}

@(private = "file")
sandbox_forward_reader :: proc(fwd: ^Sandbox_Forwarder) {
	for {
		id, payload, ok := sandboxchan.read_frame(fwd.writer.sock, runtime.heap_allocator())
		if !ok do break
		sync.mutex_lock(&fwd.mutex)
		waiter, exists := fwd.pending[id]
		if exists do delete_key(&fwd.pending, id)
		sync.mutex_unlock(&fwd.mutex)
		if !exists {
			delete(payload, runtime.heap_allocator())
			continue
		}
		waiter.reply, waiter.ok = payload, true
		sync.sema_post(&waiter.sema)
	}
	// Channel gone: fail every waiting call; later calls fail at once.
	sync.mutex_lock(&fwd.mutex)
	fwd.dead = true
	for _, waiter in fwd.pending do sync.sema_post(&waiter.sema)
	clear(&fwd.pending)
	sync.mutex_unlock(&fwd.mutex)
}
