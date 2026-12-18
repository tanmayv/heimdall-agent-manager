#+build !windows
package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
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
