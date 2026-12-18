#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

@(private = "file")
Fake_Attach :: struct { sock: local_socket.Socket, request: string, reply: string }

@(private = "file")
fake_attach_bridge :: proc(f: ^Fake_Attach) {
	buf: [256]byte
	n := local_socket.recv(f.sock, buf[:])
	if n > 0 do f.request = strings.clone(string(buf[:n]), runtime.heap_allocator())
	_ = local_socket.send(f.sock, transmute([]byte)f.reply)
}

@(test)
test_sandbox_launch_attach_handshake :: proc(t: ^testing.T) {
	a, b, ok := local_socket.pair()
	if !testing.expect(t, ok, "pair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	f := Fake_Attach{sock = b, reply = `{"v":1,"id":"sandbox-attach","ok":true,"data":{"attached":true}}` + "\n"}
	th := thread.create_and_start_with_poly_data(&f, fake_attach_bridge)
	testing.expect(t, ctl_sandbox_attach(a), "attached")
	thread.join(th); thread.destroy(th)
	testing.expect(t, strings.contains(f.request, `"method":"agent.sandbox.attach"`), "sent the attach method")
	delete(f.request, runtime.heap_allocator())

	c, d, ok2 := local_socket.pair()
	if !testing.expect(t, ok2, "pair 2") do return
	defer local_socket.close(c)
	defer local_socket.close(d)
	g := Fake_Attach{sock = d, reply = `{"v":1,"id":"sandbox-attach","ok":false,"error":{"code":"unauthenticated"}}` + "\n"}
	th2 := thread.create_and_start_with_poly_data(&g, fake_attach_bridge)
	testing.expect(t, !ctl_sandbox_attach(c), "a refused attach is not a channel")
	thread.join(th2); thread.destroy(th2)
	delete(g.request, runtime.heap_allocator())
}

@(test)
test_sandbox_launch_run_exit_wall_clock_and_record :: proc(t: ^testing.T) {
	code, timed_out := ctl_sandbox_run([]string{"/bin/sh", "-c", "exit 7"}, 0)
	testing.expect_value(t, code, 7)
	testing.expect(t, !timed_out, "no timeout")
	start := time.now()
	code2, timed_out2 := ctl_sandbox_run([]string{"/bin/sh", "-c", "sleep 30"}, 1)
	testing.expect(t, timed_out2, "wall clock enforced")
	testing.expect(t, code2 == 128 + 15 || code2 == 143, fmt.tprintf("terminated by SIGTERM, got %d", code2))
	testing.expect(t, time.duration_seconds(time.since(start)) < 10, "promptly")
	dir := fmt.tprintf("%s/.cache/heimdall-tests/sandbox-launch-%d", os.get_env("HOME", context.temp_allocator), time.tick_now()._nsec)
	testing.expect(t, os.make_directory_all(dir) == nil, "log dir")
	defer os.remove_all(dir)
	ctl_sandbox_record(dir, "inst_rec", start, 7, true)
	data, rerr := os.read_entire_file(fmt.tprintf("%s/inst_rec.jsonl", dir), context.temp_allocator)
	testing.expect(t, rerr == nil && strings.contains(string(data), `"exit_code":7`) && strings.contains(string(data), `"timed_out":true`), string(data))
}
