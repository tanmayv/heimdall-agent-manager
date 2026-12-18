#+build !windows
package main

import "base:runtime"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

@(private = "file")
Fake_Bridge_End :: struct { sock: local_socket.Socket }

// The fake bridge reads two requests and answers them in REVERSE order, so a
// forwarder that matched replies by arrival order would mix them up.
@(private = "file")
fake_bridge_reverse :: proc(f: ^Fake_Bridge_End) {
	heap := runtime.heap_allocator()
	w := sandboxchan.Writer{sock = f.sock}
	id1, p1, ok1 := sandboxchan.read_frame(f.sock, heap)
	id2, p2, ok2 := sandboxchan.read_frame(f.sock, heap)
	if !ok1 || !ok2 do return
	_ = sandboxchan.write_frame(&w, id2, strings.concatenate({"reply:", p2}, heap))
	_ = sandboxchan.write_frame(&w, id1, strings.concatenate({"reply:", p1}, heap))
}

@(private = "file")
Call :: struct { fwd: ^Sandbox_Forwarder, line, reply: string, ok: bool, done: sync.Sema }

@(private = "file")
call_worker :: proc(c: ^Call) {
	c.reply, c.ok = sandbox_forward_exchange(c.fwd, c.line)
	sync.sema_post(&c.done)
}

@(test)
test_sandbox_forward_multiplexes_concurrent_calls :: proc(t: ^testing.T) {
	// The in-process launch tests (sandbox_launch_test.odin, under the same
	// mutex) dup2 their channel onto fd 3 and close fd 3 later: run apart so they
	// never clobber a socket this test holds on fd 3.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	box, bridge, ok := local_socket.pair()
	if !testing.expect(t, ok, "socketpair") do return
	fb := Fake_Bridge_End{sock = bridge}
	thread.run_with_poly_data(&fb, fake_bridge_reverse)
	fwd := sandbox_forwarder_make(box)
	a := Call{fwd = fwd, line = `{"v":1,"id":"ham-ctl-agent","method":"agent.lease.next","params":{}}` + "\n"}
	b := Call{fwd = fwd, line = `{"v":1,"id":"ham-ctl-agent","method":"agent.chat.read","params":{}}`}
	thread.run_with_poly_data(&a, call_worker)
	thread.run_with_poly_data(&b, call_worker)
	sync.sema_wait(&a.done)
	sync.sema_wait(&b.done)
	testing.expectf(t, a.ok && a.reply == `reply:{"v":1,"id":"ham-ctl-agent","method":"agent.lease.next","params":{}}`, "call a got its own reply: %s", a.reply)
	testing.expectf(t, b.ok && b.reply == `reply:{"v":1,"id":"ham-ctl-agent","method":"agent.chat.read","params":{}}`, "call b got its own reply: %s", b.reply)
	// Channel closed by the bridge: later calls fail instead of hanging.
	local_socket.close(bridge)
	_, still := sandbox_forward_exchange(fwd, `{"v":1}`)
	testing.expect(t, !still, "a closed channel fails calls")
}

// M1.5: a TCP connection to an in-box route becomes a tunnel stream of its kind;
// bytes pass both ways unchanged and the client sees the bridge's EOF.
@(private = "file")
Fake_Bridge_Tunnel :: struct { sock: local_socket.Socket, writer: sandboxchan.Writer, mux: sandboxchan.Mux, kind: string, got: [dynamic]byte, done: sync.Sema, reader_done: sync.Sema }

@(test)
test_sandbox_forward_pipes_tcp_routes_through_tunnels :: proc(t: ^testing.T) {
	// The in-process launch tests (sandbox_launch_test.odin, under the same
	// mutex) dup2 their channel onto fd 3 and close fd 3 later: run apart so they
	// never clobber a socket this test holds on fd 3.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	box, bridge, ok := local_socket.pair()
	if !testing.expect(t, ok, "socketpair") do return
	fb := new(Fake_Bridge_Tunnel, runtime.heap_allocator())
	fb.sock = bridge
	fb.writer = sandboxchan.Writer{sock = bridge}
	sandboxchan.mux_init(&fb.mux, &fb.writer, accept_opens = true)
	// The fake bridge: accept one stream, read until EOF, answer, end.
	thread.run_with_poly_data(fb, proc(fb: ^Fake_Bridge_Tunnel) {
		heap := runtime.heap_allocator()
		served: ^sandboxchan.Tunnel_Stream
		for {
			id, payload, rok := sandboxchan.read_frame(fb.sock, heap)
			if !rok do break
			st, kind := sandboxchan.mux_dispatch(&fb.mux, id, payload, heap)
			delete(payload, heap)
			if st != nil {
				served, fb.kind = st, kind
				thread.run_with_poly_data(fb, proc(fb: ^Fake_Bridge_Tunnel) {
					st: ^sandboxchan.Tunnel_Stream
					for st == nil {
						sync.mutex_lock(&fb.mux.mutex)
						for _, s in fb.mux.streams do st = s
						sync.mutex_unlock(&fb.mux.mutex)
					}
					fb.got = make([dynamic]byte, runtime.heap_allocator())
					buf: [1024]byte
					for {
						n, sok := sandboxchan.stream_read(st, buf[:])
						if !sok || n == 0 do break
						append(&fb.got, ..buf[:n])
					}
					_ = sandboxchan.stream_write(st, transmute([]byte)string("HTTP/1.1 200 Connection established\r\n\r\n"))
					sandboxchan.stream_close_write(st)
					sync.sema_post(&fb.done)
				})
			}
		}
		_ = served
		sync.sema_post(&fb.reader_done)
	})
	fwd := sandbox_forwarder_make(box)
	port, listening := sandbox_forward_listen_tcp(fwd, "127.0.0.1:0", sandboxchan.TUNNEL_KIND_EGRESS)
	if !testing.expect(t, listening && port > 0, "listening") do return
	conn, derr := net.dial_tcp(net.IP4_Loopback, port)
	if !testing.expect(t, derr == nil, "dial the in-box route") do return
	defer net.close(conn)
	_, _ = net.send_tcp(conn, transmute([]byte)string("CONNECT example.org:443 HTTP/1.1\r\n\r\n"))
	net.shutdown(conn, .Send)
	testing.expect(t, sync.sema_wait_with_timeout(&fb.done, 3 * time.Second), "bridge side served the stream")
	testing.expect_value(t, fb.kind, "egress")
	testing.expect_value(t, string(fb.got[:]), "CONNECT example.org:443 HTTP/1.1\r\n\r\n")
	reply := make([dynamic]byte, context.temp_allocator)
	buf: [256]byte
	for {
		n, rerr := net.recv_tcp(conn, buf[:])
		if rerr != nil || n == 0 do break
		append(&reply, ..buf[:n])
	}
	testing.expect_value(t, string(reply[:]), "HTTP/1.1 200 Connection established\r\n\r\n")
	// Shut down first and wait for the reader: closing an fd a thread still reads
	// lets a concurrent test's new socket reuse the number (frames stolen).
	local_socket.shutdown(bridge, .Both)
	sync.sema_wait(&fb.reader_done)
	local_socket.close(bridge)
}
