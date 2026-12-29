#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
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
	// R3: at the wall clock the bridge is asked to checkpoint BEFORE the stop.
	@(static) order: [dynamic]string
	clear(&order)
	r3 := ctl_sandbox_run([]string{"/bin/sh", "-c", "sleep 30"}, 1, stopper = {
		pre_stop = proc() { append(&order, "pre_stop") },
		fake = proc(pid: posix.pid_t) { append(&order, "stop"); posix.kill(pid, .SIGTERM) },
	})
	testing.expect(t, r3.timed_out, "wall clock")
	testing.expect_value(t, strings.join(order[:], ",", context.temp_allocator), "pre_stop,stop")
	delete(order)
	order = nil
}

@(test)
test_sandbox_launch_parse_container_state :: proc(t: ^testing.T) {
	code, oom, started, ok := ctl_sandbox_parse_state("137 true 1797000000000\n")
	testing.expect(t, ok && code == 137 && oom && started == 1797000000000, "OOM kill recognised")
	code, oom, started, ok = ctl_sandbox_parse_state("0 false")
	testing.expect(t, ok && code == 0 && !oom && started == 0, "clean exit, no start time")
	_, _, _, ok = ctl_sandbox_parse_state("Error: no such container")
	testing.expect(t, !ok, "garbage refused")
}

// Fixture: a fake Podman that models one container (exists/stopped files) and a
// fake bridge that accepts the attach.
@(private = "file")
Fake_Box :: struct { dir, podman, calls, logs, sock_path: string, listener: local_socket.Socket, bridge: ^thread.Thread }

@(private = "file")
fake_box_make :: proc(t: ^testing.T, stop_delay := "0") -> (b: Fake_Box, ok: bool) {
	b.dir = fmt.tprintf("/tmp/ham-sbx-%d", time.tick_now()._nsec)
	if os.make_directory_all(b.dir) != nil do return b, false
	b.calls = fmt.tprintf("%s/calls", b.dir)
	b.podman = fmt.tprintf("%s/podman", b.dir)
	b.logs = fmt.tprintf("%s/logs", b.dir)
	_ = os.make_directory_all(b.logs)
	script := fmt.tprintf(`#!/bin/sh
D=%s
echo "$*" >> $D/calls
case "$1" in
run) touch $D/exists; [ -e /dev/fd/3 ] && echo fd3 >> $D/calls; i=0; while [ ! -e $D/stopped ] && [ $i -lt 300 ]; do sleep 0.05; i=$((i+1)); done; exit 137 ;;
stop) sleep %s; touch $D/stopped ;;
container) [ -e $D/exists ] ;;
inspect) [ -e $D/exists ] && echo "137 true 1797000000000" ;;
logs) echo "box said hello" ;;
rm) rm -f $D/exists ;;
esac
`, b.dir, stop_delay)
	if os.write_entire_file(b.podman, script) != nil do return b, false
	_ = os.chmod(b.podman, {.Read_User, .Write_User, .Execute_User})
	return b, true
}

@(private = "file")
fake_box_start_bridge :: proc(b: ^Fake_Box) -> bool {
	b.sock_path = fmt.tprintf("%s/bridge.sock", b.dir)
	l, ok := local_socket.listen(b.sock_path)
	if !ok do return false
	b.listener = l
	b.bridge = thread.create_and_start_with_poly_data(l, proc(l: local_socket.Socket) {
		c := posix.accept(posix.FD(l), nil, nil)
		if c < 0 do return
		buf: [512]byte
		_ = posix.recv(c, raw_data(buf[:]), len(buf), {})
		reply := `{"v":1,"id":"sandbox-attach","ok":true,"data":{"attached":true}}` + "\n"
		_ = posix.send(c, raw_data(reply), len(reply), {})
		time.sleep(300 * time.Millisecond)
		posix.close(c)
	})
	return true
}

@(private = "file")
fake_box_verbs :: proc(b: Fake_Box) -> string {
	got, _ := os.read_entire_file(b.calls, context.temp_allocator)
	verbs := make([dynamic]string, context.temp_allocator)
	for l in strings.split_lines(strings.trim_space(string(got)), context.temp_allocator) {
		f := strings.fields(l, context.temp_allocator)
		if len(f) > 0 && (f[0] == "run" || f[0] == "stop" || f[0] == "inspect" || f[0] == "logs" || f[0] == "rm" || f[0] == "fd3") do append(&verbs, f[0])
	}
	return strings.join(verbs[:], ",", context.temp_allocator)
}

@(private = "file")
fake_box_records :: proc(b: Fake_Box, instance: string) -> []string {
	rec, _ := os.read_entire_file(fmt.tprintf("%s/%s.jsonl", b.logs, instance), context.temp_allocator)
	return strings.split_lines(strings.trim_space(string(rec)), context.temp_allocator)
}

// The record is one JSON object per line: the bridge parses it
// (sandbox_box_record_last) to report the box's end.
@(private = "file")
expect_record_json :: proc(t: ^testing.T, record, instance: string) {
	Rec :: struct { instance, container, log_file: string, started_ms, duration_ms: i64, exit_code: Maybe(int), stopped: bool }
	r: Rec
	err := json.unmarshal_string(record, &r, allocator = context.temp_allocator)
	testing.expectf(t, err == nil && r.instance == instance && r.log_file != "" && r.started_ms > 0 && r.duration_ms >= 0, "record parses as JSON: %v %s", err, record)
}

@(private = "file")
expect_log_file :: proc(t: ^testing.T, record: string) {
	i := strings.index(record, `"log_file":"`)
	if !testing.expect(t, i >= 0, "log file recorded") do return
	rest := record[i + len(`"log_file":"`):]
	path := rest[:strings.index_byte(rest, '"')]
	out, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, strings.trim_space(string(out)), "box said hello")
	testing.expect(t, strings.contains(path, "-1797000000000.log"), "named by the container's start time")
}

@(private = "file")
Launch_Run :: struct { args: []string, code: int }

// Wall clock: attach, run on fd 3, the wrapper stops the CONTAINER (podman
// stop), then inspect, logs, rm; the record has the box exit, OOM flag and output.
@(test)
test_sandbox_launch_wall_clock_records_and_removes :: proc(t: ^testing.T) {
	sync.mutex_lock(&vault_test_mutex) // the process environment is shared
	defer sync.mutex_unlock(&vault_test_mutex)
	b, ok := fake_box_make(t)
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	if !testing.expect(t, fake_box_start_bridge(&b), "bridge") do return
	defer local_socket.close(b.listener)
	old := os.get_env_alloc("HEIMDALL_BRIDGE_ENDPOINT", context.allocator)
	defer { os.set_env("HEIMDALL_BRIDGE_ENDPOINT", old); delete(old) }
	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", fmt.tprintf("unix:%s", b.sock_path))
	code := ctl_sandbox_launch({"--instance", "inst_e2e", "--container", "heimdall-inst_e2e", "--log-dir", b.logs, "--wall-clock", "1", "--", b.podman, "run", "--name", "heimdall-inst_e2e"})
	thread.join(b.bridge); thread.destroy(b.bridge)
	testing.expect_value(t, code, 137)
	testing.expect_value(t, fake_box_verbs(b), "run,fd3,stop,inspect,logs,rm")
	got, _ := os.read_entire_file(b.calls, context.temp_allocator)
	testing.expect(t, strings.contains(string(got), "stop --time 10 -- heimdall-inst_e2e"), "stops the container by name")
	records := fake_box_records(b, "inst_e2e")
	testing.expect_value(t, len(records), 1)
	for want in ([]string{`"exit_code":137`, `"oom_killed":true`, `"timed_out":true`, `"stopped":false`, `"reaped":false`, `"started_ms":1797000000000`}) {
		testing.expectf(t, strings.contains(records[0], want), "record has %s: %s", want, records[0])
	}
	expect_log_file(t, records[0])
	expect_record_json(t, records[0], "inst_e2e")
}

// The reviewer's case: the wrapper is gone (pty-host killed it 750 ms after
// SIGTERM, before its podman stop finished). The bridge's `sandbox reap` stops
// the box (a 1 s stop here), records it and removes it.
@(test)
test_sandbox_reap_finishes_a_box_whose_wrapper_died :: proc(t: ^testing.T) {
	b, ok := fake_box_make(t, stop_delay = "1")
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	_ = os.write_entire_file(fmt.tprintf("%s/exists", b.dir), "") // a running box, no wrapper
	testing.expect_value(t, ctl_sandbox_reap({"--instance", "inst_orphan", "--container", "heimdall-inst_orphan", "--log-dir", b.logs, "--podman", b.podman}), 0)
	testing.expect_value(t, fake_box_verbs(b), "stop,inspect,logs,rm")
	testing.expect(t, !os.exists(fmt.tprintf("%s/exists", b.dir)), "container removed")
	records := fake_box_records(b, "inst_orphan")
	testing.expect_value(t, len(records), 1)
	for want in ([]string{`"exit_code":137`, `"stopped":true`, `"reaped":true`, `"client_exit_code":null`}) {
		testing.expectf(t, strings.contains(records[0], want), "record has %s: %s", want, records[0])
	}
	expect_log_file(t, records[0])
	expect_record_json(t, records[0], "inst_orphan")
	// Nothing left: a second reap is a no-op.
	testing.expect_value(t, ctl_sandbox_reap({"--instance", "inst_orphan", "--container", "heimdall-inst_orphan", "--log-dir", b.logs, "--podman", b.podman}), 0)
	testing.expect_value(t, len(fake_box_records(b, "inst_orphan")), 1)
}

// Agent stop with the wrapper alive: the bridge reaps (stop) while the wrapper
// is waiting on podman; both try to finish, the lock lets exactly one record it,
// and the record says the box was stopped.
@(test)
test_sandbox_reap_races_the_live_wrapper_exactly_one_record :: proc(t: ^testing.T) {
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	b, ok := fake_box_make(t)
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	if !testing.expect(t, fake_box_start_bridge(&b), "bridge") do return
	defer local_socket.close(b.listener)
	old := os.get_env_alloc("HEIMDALL_BRIDGE_ENDPOINT", context.allocator)
	defer { os.set_env("HEIMDALL_BRIDGE_ENDPOINT", old); delete(old) }
	os.set_env("HEIMDALL_BRIDGE_ENDPOINT", fmt.tprintf("unix:%s", b.sock_path))
	run := Launch_Run{args = {"--instance", "inst_race", "--container", "heimdall-inst_race", "--log-dir", b.logs, "--wall-clock", "0", "--", b.podman, "run"}}
	wrapper := thread.create_and_start_with_poly_data(&run, proc(r: ^Launch_Run) { r.code = ctl_sandbox_launch(r.args) })
	for i := 0; i < 100 && !os.exists(fmt.tprintf("%s/exists", b.dir)); i += 1 do time.sleep(20 * time.Millisecond)
	testing.expect_value(t, ctl_sandbox_reap({"--instance", "inst_race", "--container", "heimdall-inst_race", "--log-dir", b.logs, "--podman", b.podman}), 0)
	thread.join(wrapper); thread.destroy(wrapper)
	thread.join(b.bridge); thread.destroy(b.bridge)
	records := fake_box_records(b, "inst_race")
	testing.expect_value(t, len(records), 1)
	if len(records) == 1 do testing.expect(t, strings.contains(records[0], `"stopped":true`), records[0])
	got, _ := os.read_entire_file(b.calls, context.temp_allocator)
	testing.expect_value(t, strings.count(string(got), "\nrm "), 1)
}
