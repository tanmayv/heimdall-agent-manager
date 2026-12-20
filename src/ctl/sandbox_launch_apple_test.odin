#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// `ham-ctl sandbox launch --runtime apple` and `sandbox reap --runtime apple`
// against a fake Apple `container` CLI (one container modelled by files).

@(private = "file")
Fake_Apple :: struct { dir, cli, calls, logs: string }

@(private = "file")
fake_apple_make :: proc(run_exit := "7", stop_delay := "0") -> (b: Fake_Apple, ok: bool) {
	b.dir = fmt.tprintf("/tmp/ham-apl-%d", time.tick_now()._nsec)
	if os.make_directory_all(b.dir) != nil do return b, false
	b.calls = fmt.tprintf("%s/calls", b.dir)
	b.cli = fmt.tprintf("%s/container", b.dir)
	b.logs = fmt.tprintf("%s/logs", b.dir)
	_ = os.make_directory_all(b.logs)
	// run: exits run_exit at once, or (run_exit = "wait") when stopped, with 137.
	script := strings.concatenate({`#!/bin/sh
D=`, b.dir, `
echo "$*" >> $D/calls
case "$1" in
run) touch $D/exists; if [ "`, run_exit, `" = wait ]; then i=0; while [ ! -e $D/stopped ] && [ $i -lt 300 ]; do sleep 0.05; i=$((i+1)); done; exit 137; fi; exit `, run_exit, ` ;;
stop) sleep `, stop_delay, `; touch $D/stopped ;;
inspect) [ -e $D/exists ] || { echo "Error: container not found: $2" >&2; exit 1; }; echo '[{"configuration":{"id":"'"$2"'"},"status":{"state":"stopped","startedDate":"2026-12-20T14:03:05Z"}}]' ;;
logs) echo "box said hello" ;;
delete) rm -f $D/exists ;;
esac
`}, context.temp_allocator)
	if os.write_entire_file(b.cli, script) != nil do return b, false
	_ = os.chmod(b.cli, {.Read_User, .Write_User, .Execute_User})
	return b, true
}

@(private = "file")
fake_apple_verbs :: proc(b: Fake_Apple) -> string {
	got, _ := os.read_entire_file(b.calls, context.temp_allocator)
	verbs := make([dynamic]string, context.temp_allocator)
	for l in strings.split_lines(strings.trim_space(string(got)), context.temp_allocator) {
		f := strings.fields(l, context.temp_allocator)
		if len(f) > 0 do append(&verbs, f[0])
	}
	return strings.join(verbs[:], ",", context.temp_allocator)
}

@(private = "file")
fake_apple_record :: proc(b: Fake_Apple, instance: string) -> []string {
	rec, _ := os.read_entire_file(fmt.tprintf("%s/%s.jsonl", b.logs, instance), context.temp_allocator)
	return strings.split_lines(strings.trim_space(string(rec)), context.temp_allocator)
}

@(test)
test_sandbox_parse_apple_inspect :: proc(t: ^testing.T) {
	state, started, found := ctl_sandbox_parse_apple_inspect(`[{"configuration":{"id":"heimdall-x"},"status":{"state":"stopped","startedDate":"2026-12-20T14:03:05Z"}}]`, "heimdall-x")
	testing.expect(t, found && state == "stopped" && started == 1797775385000, fmt.tprint(state, started, found))
	_, _, other := ctl_sandbox_parse_apple_inspect(`[{"configuration":{"id":"heimdall-y"},"status":{}}]`, "heimdall-x")
	testing.expect(t, !other, "another container")
	_, _, garbage := ctl_sandbox_parse_apple_inspect("Error: container not found", "heimdall-x")
	testing.expect(t, !garbage, "error text")
}

// The box exits by itself: no attach (no bridge endpoint is even set); the client's exit (propagated
// from the box) is recorded as the box's exit; logs saved; container deleted.
@(test)
test_sandbox_launch_apple_records_client_exit :: proc(t: ^testing.T) {
	sync.mutex_lock(&vault_test_mutex) // fd 3 and the process environment are shared
	defer sync.mutex_unlock(&vault_test_mutex)
	b, ok := fake_apple_make(run_exit = "7")
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	code := ctl_sandbox_launch({"--runtime", "apple", "--instance", "inst_apl", "--container", "heimdall-inst_apl", "--log-dir", b.logs, "--wall-clock", "0", "--", b.cli, "run", "--name", "heimdall-inst_apl"})
	testing.expect_value(t, code, 7)
	testing.expect_value(t, fake_apple_verbs(b), "run,inspect,inspect,logs,delete")
	records := fake_apple_record(b, "inst_apl")
	testing.expect_value(t, len(records), 1)
	if len(records) == 1 {
		for want in ([]string{`"exit_code":7`, `"client_exit_code":7`, `"stopped":false`, `"reaped":false`, `"started_ms":1797775385000`}) {
			testing.expectf(t, strings.contains(records[0], want), "record has %s: %s", want, records[0])
		}
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/exists", b.dir)), "deleted")
}

// Wall clock: the wrapper stops the CONTAINER with `container stop` (no "--").
@(test)
test_sandbox_launch_apple_wall_clock_stops_container :: proc(t: ^testing.T) {
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	b, ok := fake_apple_make(run_exit = "wait")
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	code := ctl_sandbox_launch({"--runtime", "apple", "--instance", "inst_aplw", "--container", "heimdall-inst_aplw", "--log-dir", b.logs, "--wall-clock", "1", "--", b.cli, "run"})
	testing.expect_value(t, code, 137)
	got, _ := os.read_entire_file(b.calls, context.temp_allocator)
	testing.expect(t, strings.contains(string(got), "stop --time 10 heimdall-inst_aplw"), string(got))
	records := fake_apple_record(b, "inst_aplw")
	testing.expect(t, len(records) == 1 && strings.contains(records[0], `"timed_out":true`), fmt.tprint(records))
}

// Reap with the wrapper gone: stop, finish once (no exit code: Apple's inspect
// has none), a second reap is a no-op.
@(test)
test_sandbox_reap_apple :: proc(t: ^testing.T) {
	b, ok := fake_apple_make(stop_delay = "0")
	if !testing.expect(t, ok, "fixture") do return
	defer os.remove_all(b.dir)
	_ = os.write_entire_file(fmt.tprintf("%s/exists", b.dir), "")
	args := []string{"--instance", "inst_aplr", "--container", "heimdall-inst_aplr", "--log-dir", b.logs, "--runtime", "apple", "--container-cli", b.cli}
	testing.expect_value(t, ctl_sandbox_reap(args), 0)
	testing.expect_value(t, fake_apple_verbs(b), "inspect,stop,inspect,inspect,logs,delete")
	records := fake_apple_record(b, "inst_aplr")
	testing.expect_value(t, len(records), 1)
	if len(records) == 1 {
		for want in ([]string{`"exit_code":null`, `"stopped":true`, `"reaped":true`, `"client_exit_code":null`}) {
			testing.expectf(t, strings.contains(records[0], want), "record has %s: %s", want, records[0])
		}
	}
	testing.expect_value(t, ctl_sandbox_reap(args), 0)
	testing.expect_value(t, len(fake_apple_record(b, "inst_aplr")), 1)
}
