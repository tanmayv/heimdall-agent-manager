#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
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

// The run loop: exit codes pass through; the wall clock calls the stopper once
// (podman stop on the container in production) instead of signalling the client.
@(test)
test_sandbox_launch_run_exit_and_wall_clock_stop :: proc(t: ^testing.T) {
	r := ctl_sandbox_run([]string{"/bin/sh", "-c", "exit 7"}, 0)
	testing.expect_value(t, r.exit_code, 7)
	testing.expect(t, !r.timed_out && !r.stopped, "no timeout")
	@(static) stops: int
	stops = 0
	start := time.now()
	r2 := ctl_sandbox_run([]string{"/bin/sh", "-c", "sleep 30"}, 1, stopper = {fake = proc(pid: posix.pid_t) { stops += 1; posix.kill(pid, .SIGTERM) }})
	testing.expect(t, r2.timed_out, "wall clock enforced")
	testing.expect_value(t, stops, 1)
	testing.expect(t, r2.exit_code == 128 + 15 || r2.exit_code == 143, fmt.tprintf("ended by the stop, got %d", r2.exit_code))
	testing.expect(t, time.duration_seconds(time.since(start)) < 10, "promptly")
}

@(test)
test_sandbox_launch_parse_container_state :: proc(t: ^testing.T) {
	code, oom, ok := ctl_sandbox_parse_state("137 true\n")
	testing.expect(t, ok && code == 137 && oom, "OOM kill recognised")
	code, oom, ok = ctl_sandbox_parse_state("0 false")
	testing.expect(t, ok && code == 0 && !oom, "clean exit")
	_, _, ok = ctl_sandbox_parse_state("Error: no such container")
	testing.expect(t, !ok, "garbage refused")
}

// End to end with a fake Podman and a fake bridge: attach, run on fd 3, the
// wall clock stops the CONTAINER (podman stop), then inspect, logs and rm, and
// the record carries the box exit, the OOM flag and the saved output.
@(test)
test_sandbox_launch_end_to_end_with_fake_podman :: proc(t: ^testing.T) {
	sync.mutex_lock(&vault_test_mutex) // the process environment is shared
	defer sync.mutex_unlock(&vault_test_mutex)
	dir := fmt.tprintf("/tmp/ham-sbx-launch-%d", time.tick_now()._nsec)
	testing.expect(t, os.make_directory_all(dir) == nil, "dir")
	defer os.remove_all(dir)
	calls := fmt.tprintf("%s/calls", dir)
	fake := fmt.tprintf("%s/podman", dir)
	script := fmt.tprintf(`#!/bin/sh
echo "$*" >> %s
case "$1" in
run) [ -e /dev/fd/3 ] && echo fd3 >> %s; i=0; while [ ! -e %s/stopped ] && [ $i -lt 300 ]; do sleep 0.05; i=$((i+1)); done; exit 137 ;;
stop) touch %s/stopped ;;
inspect) echo "137 true" ;;
logs) echo "box said hello" ;;
rm) ;;
esac
`, calls, calls, dir, dir)
	testing.expect(t, os.write_entire_file(fake, script) == nil, "fake podman")
	_ = os.chmod(fake, {.Read_User, .Write_User, .Execute_User})
	sock_path := fmt.tprintf("%s/bridge.sock", dir)
	listener, lok := local_socket.listen(sock_path)
	if !testing.expect(t, lok, "listener") do return
	defer local_socket.close(listener)
	th := thread.create_and_start_with_poly_data(listener, proc(l: local_socket.Socket) {
		c := posix.accept(posix.FD(l), nil, nil)
		if c < 0 do return
		buf: [512]byte
		_ = posix.recv(c, raw_data(buf[:]), len(buf), {})
		reply := `{"v":1,"id":"sandbox-attach","ok":true,"data":{"attached":true}}` + "\n"
		_ = posix.send(c, raw_data(reply), len(reply), {})
		time.sleep(500 * time.Millisecond)
		posix.close(c)
	})
	old := os.get_env_alloc("HEIMDALL_BRIDGE_ENDPOINT", context.allocator)
	defer { os.set_env("HEIMDALL_BRIDGE_ENDPOINT", old); delete(old) }
	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", fmt.tprintf("unix:%s", sock_path))
	logs := fmt.tprintf("%s/logs", dir)
	_ = os.make_directory_all(logs)
	code := ctl_sandbox_launch({"--instance", "inst_e2e", "--container", "heimdall-inst_e2e", "--log-dir", logs, "--wall-clock", "1", "--", fake, "run", "--name", "heimdall-inst_e2e"})
	thread.join(th); thread.destroy(th)
	testing.expect_value(t, code, 137)
	got, _ := os.read_entire_file(calls, context.temp_allocator)
	lines := strings.split_lines(strings.trim_space(string(got)), context.temp_allocator)
	verbs := make([dynamic]string, context.temp_allocator)
	for l in lines do append(&verbs, strings.fields(l, context.temp_allocator)[0])
	testing.expect_value(t, strings.join(verbs[:], ",", context.temp_allocator), "run,fd3,stop,inspect,logs,rm")
	testing.expect(t, strings.contains(string(got), "stop --time 10 -- heimdall-inst_e2e"), "stops the container by name")
	testing.expect(t, strings.contains(string(got), "rm --force --ignore -- heimdall-inst_e2e"), "removes it after recording")
	rec, _ := os.read_entire_file(fmt.tprintf("%s/inst_e2e.jsonl", logs), context.temp_allocator)
	for want in ([]string{`"exit_code":137`, `"oom_killed":true`, `"timed_out":true`, `"stopped":false`, `"container":"heimdall-inst_e2e"`}) {
		testing.expectf(t, strings.contains(string(rec), want), "record has %s: %s", want, string(rec))
	}
	if i := strings.index(string(rec), `"log_file":"`); testing.expect(t, i >= 0, "log file recorded") {
		rest := string(rec)[i + len(`"log_file":"`):]
		path := rest[:strings.index_byte(rest, '"')]
		out, _ := os.read_entire_file(path, context.temp_allocator)
		testing.expect_value(t, strings.trim_space(string(out)), "box said hello")
	}
}
