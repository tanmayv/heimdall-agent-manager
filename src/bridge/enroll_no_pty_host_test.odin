#+build !windows
package main

// F1 (iss_18f2559e88918ab5): `ham-bridge enroll --headless` brings up a Hub session
// only to receive the vault key. That session runs the hub loop, whose Hub_Connect ACP
// probe (and hello roster, heartbeat stats, ...) asked ensure_daemon for a daemon: the
// enroll process exec'd a ham-pty-host resolved from PATH and left it running.
//
// The "ham-pty-host" these tests point at only touches a marker file, so any daemon
// start is observable; the socket is a fresh /tmp path nothing listens on.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
F1_Fixture :: struct {
	socket:      string,
	script:      string,
	marker:      string,
	bin:         string, // HEIMDALL_HAM_PTY_HOST_BIN before the test ("" = unset)
	swap:        Pty_Host_Test_Swap,
	process:     os.Process,
	has_process: bool,
	enroll_only: bool,
}

@(private = "file")
f1_install :: proc(f: ^F1_Fixture, name: string) {
	f.socket = fmt.aprintf("/tmp/ham-f1-%s-%d-%d.sock", name, os.get_pid(), time.tick_now()._nsec % 1_000_000)
	f.script = fmt.aprintf("%s.sh", f.socket)
	f.marker = fmt.aprintf("%s.started", f.socket)
	_ = os.write_entire_file(f.script, transmute([]byte)fmt.tprintf("#!/bin/sh\ntouch '%s'\nexit 1\n", f.marker))
	_ = posix.chmod(strings.clone_to_cstring(f.script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	f.bin = os.get_env_alloc("HEIMDALL_HAM_PTY_HOST_BIN", context.allocator)
	_ = os.set_env("HEIMDALL_HAM_PTY_HOST_BIN", f.script)
	// As a freshly started process: no daemon bound or started yet.
	f.swap = pty_host_test_install_socket(f.socket)
	sync.mutex_lock(&pty_host_daemon_lock)
	f.process, f.has_process = pty_host_daemon_process, pty_host_daemon_has_process
	pty_host_daemon_started, pty_host_daemon_has_process = false, false
	sync.mutex_unlock(&pty_host_daemon_lock)
	f.enroll_only = bridge_hub_is_enroll_only_runtime()
}

@(private = "file")
f1_restore :: proc(f: ^F1_Fixture) {
	bridge_hub_set_enroll_only_runtime(f.enroll_only)
	if f.bin != "" do _ = os.set_env("HEIMDALL_HAM_PTY_HOST_BIN", f.bin)
	else do _ = os.unset_env("HEIMDALL_HAM_PTY_HOST_BIN")
	sync.mutex_lock(&pty_host_daemon_lock)
	pty_host_daemon_process, pty_host_daemon_has_process = f.process, f.has_process
	sync.mutex_unlock(&pty_host_daemon_lock)
	pty_host_test_restore_socket(f.swap)
	_ = os.remove(f.script)
	_ = os.remove(f.marker)
	_ = os.remove(f.socket)
	delete(f.bin)
	delete(f.script)
	delete(f.marker)
	delete(f.socket)
}

// Every route the enroll process's hub loop takes to the daemon finds "no host",
// and nothing is exec'd, listened on or bound.
@(test)
bridge_f1_enroll_only_runtime_never_starts_a_pty_host_daemon :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f: F1_Fixture
	f1_install(&f, "enroll")
	defer f1_restore(&f)
	acp_probe_reset()
	defer acp_probe_reset()

	bridge_hub_set_enroll_only_runtime(true)
	start := time.tick_now()
	socket, ok := bridge_pty_host_ensure_daemon()
	testing.expect(t, !ok, "the enroll process gets no pty-host daemon")
	testing.expect_value(t, socket, "")
	testing.expectf(t, time.tick_since(start) < 100 * time.Millisecond, "refused at once, took %v", time.tick_since(start))

	// The Hub_Connect probe (the call that started the stray daemon) and its retry tick.
	bridge_acp_runtime_probe_on_connect()
	bridge_acp_runtime_probe_tick(time.to_unix_nanoseconds(time.now()) + i64(ACP_PROBE_RETRY_MAX))
	// The hello roster and heartbeat stats call ensure_daemon directly (covered above).
	time.sleep(100 * time.Millisecond) // a tick probe would run on its own thread

	testing.expect(t, !sync.atomic_load(&acp_probe_running), "no probe thread was started")
	testing.expect(t, !os.exists(f.marker), "no ham-pty-host was exec'd")
	testing.expect(t, !os.exists(f.socket), "nothing listens on the bridge's daemon socket")
	sync.mutex_lock(&pty_host_daemon_lock)
	started, has_process := pty_host_daemon_started, pty_host_daemon_has_process
	sync.mutex_unlock(&pty_host_daemon_lock)
	testing.expect(t, !started, "no daemon was adopted")
	testing.expect(t, !has_process, "no daemon handle is held")
}

// Control: the same fixture outside enrollment does exec the configured binary (it
// never comes up, so ensure_daemon gives up after its 5 s ready wait). Proves the
// marker above would have seen a start.
@(test)
bridge_f1_service_runtime_still_starts_the_configured_pty_host :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f: F1_Fixture
	f1_install(&f, "service")
	defer f1_restore(&f)

	bridge_hub_set_enroll_only_runtime(false)
	_, ok := bridge_pty_host_ensure_daemon()
	testing.expect(t, !ok, "the fake daemon never answers")
	testing.expect(t, os.exists(f.marker), "outside enrollment the configured HEIMDALL_HAM_PTY_HOST_BIN is exec'd")
	// Reap the exited fake so no zombie or handle outlives the test.
	sync.mutex_lock(&pty_host_daemon_lock)
	if pty_host_daemon_has_process do _ = bridge_pty_host_retire_daemon_process(&pty_host_daemon_process, &pty_host_daemon_has_process)
	sync.mutex_unlock(&pty_host_daemon_lock)
}
