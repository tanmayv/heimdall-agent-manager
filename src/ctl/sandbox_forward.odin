#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// `ham-ctl sandbox forward` runs inside a sandbox box (docs/specs/sandboxed-agents.md
// §5.3, S1 findings). It owns the instance's inherited channel FD and listens on a
// box-local unix socket; every ham-ctl call in the box connects there exactly as it
// would to bridge.sock (one JSONL request line, one reply line), and the forwarder
// carries each exchange as its own stream over the single channel.
//
// It also listens on the box's loopback for the two other routes out (§5.5,
// §5.6; M1.5): the egress proxy (HTTPS_PROXY) and the model endpoint
// (the provider's base URL). Each TCP connection becomes a tunnel stream over
// the same channel (sandboxchan tunnel.odin); the bytes are not parsed here.
// Every rule (CONNECT allowlist, address checks, credentials) is enforced by
// the host bridge.
//
//   ham-ctl sandbox forward [--fd 3] [--listen /run/heimdall/agent.sock]
//                           [--egress 127.0.0.1:3128] [--model 127.0.0.1:8080]
//                           [--browser 127.0.0.1:9222|off]
//                           [--listen-channel PATH --channel-secret-file FILE]
//
// Apple container runtime (REQ-SBX-APL-4): no fd can be inherited across the
// box's VM boundary, so with --listen-channel the forwarder listens on PATH
// (published to the bridge by `container run --publish-socket`), accepts the
// first dialer that proves the launch secret from FILE (sandboxchan
// stream_accept_authenticated), stops listening and uses that stream as the
// channel instead of --fd.
//
// M2.2 (spec §5.12): the shared browser (CDP) on --browser, and each host
// service the user declared, from HEIMDALL_SANDBOX_SERVICES="name=port,...",
// on 127.0.0.1:<port>. Opening one only ASKS: the bridge holds the stream
// until the user approves (or refuses it).

SANDBOX_FORWARD_DEFAULT_LISTEN :: "/run/heimdall/agent.sock"
SANDBOX_FORWARD_DEFAULT_EGRESS :: "127.0.0.1:3128"
SANDBOX_FORWARD_DEFAULT_MODEL  :: "127.0.0.1:8080"
SANDBOX_FORWARD_DEFAULT_BROWSER :: "127.0.0.1:9222"
SANDBOX_FORWARD_SERVICES_ENV :: "HEIMDALL_SANDBOX_SERVICES"
SANDBOX_FORWARD_MAX_LINE :: 64 * 1024 * 1024

Sandbox_Forward_Waiter :: struct {
	sema:  sync.Sema,
	reply: string, // owned once delivered
	ok:    bool,
}

Sandbox_Forwarder :: struct {
	writer:  sandboxchan.Writer,
	mux:     sandboxchan.Mux,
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
	if len(cmd) >= 2 && cmd[1] == "vm-hold" {
		os.exit(ctl_sandbox_vm_hold(args))
	}
	if len(cmd) >= 2 && cmd[1] == "vm-launch" {
		os.exit(ctl_sandbox_vm_launch(args))
	}
	if len(cmd) < 2 || cmd[1] != "forward" {
		fmt.eprintln("usage: ham-ctl sandbox forward [--fd N] [--listen PATH] [--egress ADDR] [--model ADDR] | ham-ctl sandbox launch --instance ID --container NAME -- podman ... | ham-ctl sandbox reap --instance ID --container NAME | ham-ctl sandbox vm-hold --sock-name N | ham-ctl sandbox vm-launch --channel-from-name N -- podman ...")
		os.exit(2)
	}
	fd_text := option_value(args, "--fd", "3")
	fd, parsed := strconv.parse_int(fd_text)
	if !parsed || fd < 0 {
		fmt.eprintln("sandbox forward: --fd must be a file descriptor number")
		os.exit(2)
	}
	listen_path := option_value(args, "--listen", SANDBOX_FORWARD_DEFAULT_LISTEN)
	channel := local_socket.Socket(fd)
	if channel_path := option_value(args, "--listen-channel", ""); channel_path != "" {
		conn, ok, why := sandbox_forward_accept_channel(channel_path, option_value(args, "--channel-secret-file", ""))
		if !ok {
			fmt.eprintln("sandbox forward: no channel to the bridge -", why)
			os.exit(1)
		}
		channel = conn
	}
	fwd := sandbox_forwarder_make(channel)
	for route in ([][2]string{{"--egress", SANDBOX_FORWARD_DEFAULT_EGRESS}, {"--model", SANDBOX_FORWARD_DEFAULT_MODEL}}) {
		addr := option_value(args, route[0], route[1])
		kind := sandboxchan.TUNNEL_KIND_EGRESS if route[0] == "--egress" else sandboxchan.TUNNEL_KIND_MODEL
		if _, listening := sandbox_forward_listen_tcp(fwd, addr, kind); !listening {
			fmt.eprintln("sandbox forward: cannot listen on", addr)
			os.exit(1)
		}
	}
	if browser := option_value(args, "--browser", SANDBOX_FORWARD_DEFAULT_BROWSER); browser != "off" {
		// Best effort: the agent socket and the other routes matter more.
		if _, listening := sandbox_forward_listen_tcp(fwd, browser, sandboxchan.TUNNEL_KIND_BROWSER); !listening do fmt.eprintln("sandbox forward: cannot listen on", browser, "(browser route off)")
	}
	for svc in sandbox_forward_services(os.get_env(SANDBOX_FORWARD_SERVICES_ENV, context.temp_allocator)) {
		if _, listening := sandbox_forward_listen_tcp(fwd, fmt.tprintf("127.0.0.1:%d", svc.port), strings.concatenate({sandboxchan.TUNNEL_KIND_SERVICE_PREFIX, svc.name}, context.temp_allocator)); !listening {
			fmt.eprintln("sandbox forward: cannot listen for service", svc.name, "on port", svc.port)
		}
	}
	if !sandbox_forward_serve(fwd, listen_path) {
		fmt.eprintln("sandbox forward: cannot listen on", listen_path)
		os.exit(1)
	}
}

// sandbox_forward_accept_channel: the Apple runtime's reverse channel. Reads
// the launch secret file (identity + secret), listens on path (0600), accepts
// one authenticated bridge connection, then closes and removes the listener so
// nothing else can connect. The secret is wiped from memory afterwards.
sandbox_forward_accept_channel :: proc(path, secret_file: string, deadline_after := sandboxchan.CHANNEL_LISTEN_DEADLINE) -> (conn: local_socket.Socket, ok: bool, reason: string) {
	if secret_file == "" do return local_socket.INVALID_SOCKET, false, "--listen-channel needs --channel-secret-file"
	raw, read_err := os.read_entire_file(secret_file, context.allocator)
	if read_err != nil do return local_socket.INVALID_SOCKET, false, "cannot read the channel secret file"
	defer {
		for &b in raw do b = 0
		delete(raw)
	}
	secret, instance_id, token_hash, parsed := sandboxchan.channel_secret_parse(string(raw))
	defer sandboxchan.stream_secret_wipe(&secret)
	if !parsed do return local_socket.INVALID_SOCKET, false, "the channel secret file is malformed"
	if dir := path[:max(strings.last_index_byte(path, '/'), 0)]; dir != "" do _ = os.make_directory_all(dir)
	listener, listening := sandboxchan.stream_listen_unix(path)
	if !listening do return local_socket.INVALID_SOCKET, false, "cannot listen on the channel socket"
	defer {
		local_socket.close(listener)
		local_socket.remove_path(path)
	}
	return sandboxchan.stream_accept_authenticated(listener, &secret, instance_id, token_hash, time.time_add(time.now(), deadline_after))
}

sandbox_forwarder_make :: proc(channel: local_socket.Socket) -> ^Sandbox_Forwarder {
	// Shared across threads: heap-owned, never a caller's (possibly tracking) allocator.
	heap := runtime.heap_allocator()
	fwd := new(Sandbox_Forwarder, heap)
	fwd.writer = sandboxchan.Writer{sock = channel}
	sandboxchan.mux_init(&fwd.mux, &fwd.writer, accept_opens = false)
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
		if sandboxchan.is_tunnel(id) {
			// The box never accepts an open, so nothing is returned here.
			_, _ = sandboxchan.mux_dispatch(&fwd.mux, id, payload)
			delete(payload, runtime.heap_allocator())
			continue
		}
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
	// Channel gone: fail every waiting call and tunnel; later calls fail at once.
	sandboxchan.mux_fail_all(&fwd.mux)
	sync.mutex_lock(&fwd.mutex)
	fwd.dead = true
	for _, waiter in fwd.pending do sync.sema_post(&waiter.sema)
	clear(&fwd.pending)
	sync.mutex_unlock(&fwd.mutex)
}

// ---- tunnel routes (egress proxy, model endpoint) ------------------------------

Sandbox_Forward_Route :: struct {
	fwd:      ^Sandbox_Forwarder,
	listener: net.TCP_Socket,
	kind:     string,
}

Sandbox_Forward_Pipe :: struct {
	conn:      net.TCP_Socket,
	st:        ^sandboxchan.Tunnel_Stream,
	remaining: int, // pumps still running
}

// sandbox_forward_listen_tcp listens on a loopback address and starts accepting;
// every connection is piped through a new tunnel stream of `kind`. Returns the
// bound port (port 0 picks one; tests).
sandbox_forward_listen_tcp :: proc(fwd: ^Sandbox_Forwarder, addr, kind: string) -> (port: int, ok: bool) {
	ep, parsed := net.parse_endpoint(addr)
	if !parsed do return 0, false
	listener, err := net.listen_tcp(ep, 64)
	if err != nil do return 0, false
	bound, _ := net.bound_endpoint(listener)
	route := new(Sandbox_Forward_Route, runtime.heap_allocator())
	route^ = {fwd = fwd, listener = listener, kind = kind}
	thread.run_with_poly_data(route, sandbox_forward_route_accept)
	return bound.port, true
}

@(private = "file")
sandbox_forward_route_accept :: proc(r: ^Sandbox_Forward_Route) {
	failures := 0
	for {
		conn, _, err := net.accept_tcp(r.listener)
		if err != nil {
			failures += 1
			if failures >= 100 do return
			continue
		}
		failures = 0
		st := sandboxchan.mux_open(&r.fwd.mux, r.kind)
		if st == nil {
			net.close(conn) // channel gone or too many streams
			continue
		}
		sandboxchan.stream_retain(st) // one owner per pump
		p := new(Sandbox_Forward_Pipe, runtime.heap_allocator())
		p^ = {conn = conn, st = st, remaining = 2}
		thread.run_with_poly_data(p, sandbox_forward_pipe_up)
		thread.run_with_poly_data(p, sandbox_forward_pipe_down)
	}
}

// Up: box client -> bridge. Ends the stream's data at the client's EOF.
@(private = "file")
sandbox_forward_pipe_up :: proc(p: ^Sandbox_Forward_Pipe) {
	buf: [sandboxchan.TUNNEL_DATA_MAX]byte
	for {
		n, err := net.recv_tcp(p.conn, buf[:])
		if err != nil {
			sandboxchan.stream_reset(p.st)
			break
		}
		if n == 0 {
			sandboxchan.stream_close_write(p.st)
			break
		}
		if !sandboxchan.stream_write(p.st, buf[:n]) do break
	}
	sandbox_forward_pipe_done(p)
}

// Down: bridge -> box client. A reset closes the client connection.
@(private = "file")
sandbox_forward_pipe_down :: proc(p: ^Sandbox_Forward_Pipe) {
	buf: [sandboxchan.TUNNEL_DATA_MAX]byte
	for {
		n, ok := sandboxchan.stream_read(p.st, buf[:])
		if !ok {
			// Reset: unblock the up pump's recv as well.
			net.shutdown(p.conn, .Both)
			break
		}
		if n == 0 {
			net.shutdown(p.conn, .Send)
			break
		}
		if _, err := net.send_tcp(p.conn, buf[:n]); err != nil {
			sandboxchan.stream_reset(p.st)
			net.shutdown(p.conn, .Both)
			break
		}
	}
	sandbox_forward_pipe_done(p)
}

@(private = "file")
sandbox_forward_pipe_done :: proc(p: ^Sandbox_Forward_Pipe) {
	// Two pumps share the pipe; the last one closes the socket and frees it.
	st := p.st
	if sync.atomic_sub(&p.remaining, 1) == 1 {
		net.close(p.conn)
		free(p, runtime.heap_allocator())
	}
	sandboxchan.stream_release(st)
}

Sandbox_Forward_Service :: struct { name: string, port: int }

// sandbox_forward_services parses "name=port,..." (names [a-z0-9-]{1,32},
// ports 1..65535); malformed entries are skipped. The bridge, not this list,
// decides what a name reaches.
sandbox_forward_services :: proc(spec: string) -> []Sandbox_Forward_Service {
	out := make([dynamic]Sandbox_Forward_Service, context.temp_allocator)
	for entry in strings.split(spec, ",", context.temp_allocator) {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 do continue
		name := strings.trim_space(entry[:eq])
		port, ok := strconv.parse_int(strings.trim_space(entry[eq + 1:]))
		if !ok || port < 1 || port > 65535 || !sandbox_service_name_valid(name) do continue
		append(&out, Sandbox_Forward_Service{name, port})
	}
	return out[:]
}

sandbox_service_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 32 do return false
	for c in name do if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') do return false
	return true
}
