#+build !windows
package main

// F5 (iss_18f2559eb52c4682): a pty-host daemon that accepts connections but never
// answers (SIGSTOP) must not keep the bridge off the Hub. Every daemon call on the
// Hub-connect path is bounded; the daemon is reported unreachable (hosted starts get
// pty_host_unreachable) and is neither retired nor replaced; once it answers again
// the bridge uses it again.
//
// The fake daemon is a real unix socket. Stopped, it accepts nothing, exactly like a
// stopped process: the kernel completes each connect into the listen backlog and the
// client then waits for an answer that never comes. Resumed, it answers Ping with Pong
// and List with an empty roster, and closes anything else (an identity-less daemon).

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
F5_Daemon :: struct {
	path:     string,
	listener: local_socket.Socket,
	serving:  bool, // atomic: false = stopped (nothing accepted), true = answering
	stop:     bool, // atomic
	answered: int,  // atomic: requests answered while serving
	worker:   ^thread.Thread,
}

@(private = "file")
f5_daemon_start :: proc(d: ^F5_Daemon, name: string) -> bool {
	// As the bridge's main does: a connection left in the backlog while "stopped" still
	// carries its request, and answering a client that already gave up must not SIGPIPE.
	_ = posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	d.path = fmt.aprintf("/tmp/ham-f5-%s-%d-%d.sock", name, os.get_pid(), time.tick_now()._nsec % 1_000_000)
	listener, ok := local_socket.listen(d.path, 128) // room for every unanswered connect of the test
	if !ok do return false
	d.listener = listener
	d.worker = thread.create_and_start_with_data(d, proc(data: rawptr) {
		d := (^F5_Daemon)(data)
		for !sync.atomic_load(&d.stop) {
			if !sync.atomic_load(&d.serving) { time.sleep(5 * time.Millisecond); continue }
			ready, ok := local_socket.poll_readable(d.listener, 20)
			if !ok || !ready do continue
			client := posix.accept(posix.FD(d.listener), nil, nil)
			if client < 0 do continue
			fd := local_socket.Socket(client)
			// A connection left in the backlog while stopped was given up by its client:
			// reading it fails (EOF) and it is just closed.
			if payload, read := pty_host_read_frame(fd); read {
				tag := payload[0] if len(payload) > 0 else 0
				delete(payload)
				pong := [?]byte{0, 0, 0, 1, PTY_HOST_T_PONG}
				empty_list := [?]byte{0, 0, 0, 3, PTY_HOST_T_AGENTLIST, 0, 0}
				switch tag {
				case PTY_HOST_T_PING:
					_ = pty_host_send_all(fd, pong[:]); sync.atomic_add(&d.answered, 1)
				case PTY_HOST_T_LIST:
					_ = pty_host_send_all(fd, empty_list[:]); sync.atomic_add(&d.answered, 1)
				}
			}
			local_socket.close(fd)
		}
	})
	return true
}

@(private = "file")
f5_daemon_stop :: proc(d: ^F5_Daemon) {
	sync.atomic_store(&d.stop, true)
	if d.worker != nil { thread.join(d.worker); thread.destroy(d.worker) }
	local_socket.close(d.listener)
	local_socket.remove_path(d.path)
	delete(d.path)
}

// f5_breaker_expire stands in for BRIDGE_DEPENDENCY_BREAKER_COOLDOWN passing: the next
// ensure_daemon is the half-open probe.
@(private = "file")
f5_breaker_expire :: proc(socket: string) {
	key := strings.concatenate({"pty-host:", socket}, context.temp_allocator)
	sync.mutex_lock(&bridge_dependency_breaker_mutex)
	defer sync.mutex_unlock(&bridge_dependency_breaker_mutex)
	if i := bridge_dependency_breaker_index_locked(key); i >= 0 && bridge_dependency_breakers[i].open_until_ns != 0 {
		bridge_dependency_breakers[i].open_until_ns = 1
	}
}

// Daemon globals as a test leaves them; restored by f5_restore.
@(private = "file")
F5_Saved :: struct {
	swap:         Pty_Host_Test_Swap,
	process:      os.Process,
	has_process:  bool,
	ping_timeout: int,
	bin:          string,
	marker:       string,
}

// f5_install points ensure_daemon at d, as a bridge that just restarted (it has not
// bound to a daemon yet), shortens the ping deadline, and makes any daemon start
// observable: the "ham-pty-host" it would exec only touches a marker file.
@(private = "file")
f5_install :: proc(d: ^F5_Daemon) -> (s: F5_Saved) {
	s.swap = pty_host_test_install_socket(d.path)
	s.process, s.has_process = pty_host_daemon_process, pty_host_daemon_has_process
	s.ping_timeout = pty_host_ping_timeout_ms
	sync.mutex_lock(&pty_host_daemon_lock)
	pty_host_daemon_started, pty_host_daemon_has_process = false, false
	sync.mutex_unlock(&pty_host_daemon_lock)
	pty_host_ping_timeout_ms = 300
	s.bin = os.get_env_alloc("HEIMDALL_HAM_PTY_HOST_BIN", context.allocator)
	s.marker = fmt.aprintf("%s.started", d.path)
	script := fmt.tprintf("%s.sh", d.path)
	_ = os.write_entire_file(script, transmute([]byte)fmt.tprintf("#!/bin/sh\ntouch '%s'\nexit 1\n", s.marker))
	_ = posix.chmod(strings.clone_to_cstring(script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	_ = os.set_env("HEIMDALL_HAM_PTY_HOST_BIN", script)
	return
}

@(private = "file")
f5_restore :: proc(s: ^F5_Saved, d: ^F5_Daemon) {
	if s.bin != "" do _ = os.set_env("HEIMDALL_HAM_PTY_HOST_BIN", s.bin)
	else do _ = os.unset_env("HEIMDALL_HAM_PTY_HOST_BIN")
	delete(s.bin)
	_ = os.remove(fmt.tprintf("%s.sh", d.path))
	_ = os.remove(s.marker)
	delete(s.marker)
	pty_host_ping_timeout_ms = s.ping_timeout
	sync.mutex_lock(&pty_host_daemon_lock)
	pty_host_daemon_process, pty_host_daemon_has_process = s.process, s.has_process
	sync.mutex_unlock(&pty_host_daemon_lock)
	sync.atomic_store(&pty_host_daemon_silent, false)
	pty_host_test_restore_socket(s.swap)
}

@(test)
bridge_f5_silent_daemon_is_unreachable_not_replaced_and_hub_connect_is_bounded :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	d: F5_Daemon
	if !testing.expect(t, f5_daemon_start(&d, "connect"), "fake daemon listening") do return
	defer f5_daemon_stop(&d)
	saved := f5_install(&d)
	defer f5_restore(&saved, &d)
	acp_probe_reset()
	defer acp_probe_reset()

	// Each of the three is a daemon call the hub runtime makes before (or for) its hello.
	start := time.tick_now()
	_, ok := bridge_pty_host_ensure_daemon()
	testing.expect(t, !ok, "a daemon that never answers is unavailable")
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "ensure_daemon returned after %v (ping deadline 300ms)", time.tick_since(start))

	start = time.tick_now()
	bridge_hub_pre_dial_daemon()
	testing.expectf(t, time.tick_since(start) < 4 * time.Second, "the pre-dial step returned after %v", time.tick_since(start))

	// Between the WS upgrade and the hello the Hub waits only 3 s: the probe must not ping
	// a daemon the pre-dial step just found silent (that alone is the ping deadline).
	testing.expect(t, bridge_pty_host_daemon_known_silent(), "the silent spell is remembered")
	start = time.tick_now()
	outcome, _ := bridge_acp_runtime_probe(.Hub_Connect)
	testing.expect_value(t, outcome, ACP_Probe_Outcome.Daemon_Unavailable)
	testing.expectf(t, time.tick_since(start) < 100 * time.Millisecond, "the Hub_Connect probe returned after %v", time.tick_since(start))
	// Any other trigger still asks ensure_daemon (third failure: the breaker opens).
	start = time.tick_now()
	outcome, _ = bridge_acp_runtime_probe(.Retry)
	testing.expect_value(t, outcome, ACP_Probe_Outcome.Daemon_Unavailable)
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "the Retry probe returned after %v", time.tick_since(start))

	// Nothing was started in its place (it could not take the socket anyway), and the
	// breaker now refuses at once instead of pinging again.
	testing.expect(t, !os.exists(saved.marker), "no replacement daemon was started for a silent one")
	start = time.tick_now()
	_, ok = bridge_pty_host_ensure_daemon()
	testing.expect(t, !ok)
	testing.expectf(t, time.tick_since(start) < 100 * time.Millisecond, "an open breaker refuses at once (took %v)", time.tick_since(start))

	// SIGCONT: the next ping after the cooldown finds it, and the bridge binds to it.
	sync.atomic_store(&d.serving, true)
	f5_breaker_expire(d.path)
	socket: string
	socket, ok = bridge_pty_host_ensure_daemon()
	testing.expect(t, ok, "the resumed daemon is used again")
	testing.expect_value(t, socket, d.path)
	testing.expect(t, !bridge_pty_host_daemon_known_silent(), "an answered ping ends the silent spell")
	testing.expect(t, !os.exists(saved.marker), "still no replacement daemon")
	reply, listed := bridge_pty_host_list(d.path)
	testing.expect(t, listed, "list answers again")
	if listed do pty_host_reply_delete(reply)
}

// The daemon this very bridge process started is the one that went silent. Silent is
// not dead: it keeps running (killing a stopped daemon would take down every run it
// hosts) and no second daemon is started beside it (REQ-BR-4).
@(test)
bridge_f5_silent_own_daemon_is_not_retired :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	d: F5_Daemon
	if !testing.expect(t, f5_daemon_start(&d, "own"), "fake daemon listening") do return
	defer f5_daemon_stop(&d)
	saved := f5_install(&d)
	defer f5_restore(&saved, &d)

	own, err := os.process_start(os.Process_Desc{command = []string{"sleep", "600"}})
	if !testing.expect(t, err == nil, "stand-in for the daemon this bridge started") do return
	defer { _ = os.process_kill(own); _, _ = os.process_wait(own) }
	sync.mutex_lock(&pty_host_daemon_lock)
	pty_host_daemon_process, pty_host_daemon_has_process = own, true
	sync.mutex_unlock(&pty_host_daemon_lock)

	_, ok := bridge_pty_host_ensure_daemon()
	testing.expect(t, !ok)
	_, waited := os.process_wait(own, 0)
	testing.expect(t, waited == os.General_Error.Timeout, "the silent daemon was not terminated")
	sync.mutex_lock(&pty_host_daemon_lock)
	still_held := pty_host_daemon_has_process && pty_host_daemon_process.pid == own.pid
	sync.mutex_unlock(&pty_host_daemon_lock)
	testing.expect(t, still_held, "the bridge still holds its daemon's handle")
	testing.expect(t, !os.exists(saved.marker), "no second daemon was started")
}

// Acceptance: with the daemon stopped, a hosted start is refused with
// pty_host_unreachable (after the gate's wait) instead of the reconcile pass hanging;
// once the daemon answers again the pass completes and starts are let through.
@(test)
bridge_f5_silent_daemon_refuses_hosted_starts_until_it_resumes :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	d: F5_Daemon
	if !testing.expect(t, f5_daemon_start(&d, "gate"), "fake daemon listening") do return
	defer f5_daemon_stop(&d)
	saved := f5_install(&d)
	defer f5_restore(&saved, &d)
	exit_sweep_queue_init()
	bridge_shell_test_reset()
	defer bridge_shell_test_reset()
	hosted_gate_reset()
	defer hosted_gate_reset()
	data_dir := fmt.aprintf("/tmp/ham-f5-data-%d-%d", os.get_pid(), time.tick_now()._nsec % 1_000_000)
	defer delete(data_dir)
	_ = os.make_directory(data_dir)
	defer _ = os.remove_all(data_dir)

	start := time.tick_now()
	testing.expect(t, !bridge_hosted_reconcile_apps(&bridge_shell_session_map, data_dir), "no pass without an answering daemon")
	testing.expectf(t, time.tick_since(start) < 2 * time.Second, "the pass gave up after %v", time.tick_since(start))
	testing.expect_value(t, hosted_gate(kick = nil, timeout = time.Hour), "bridge_reconciling") // within HOSTED_GATE_TIMEOUT
	testing.expect_value(t, hosted_gate(kick = nil, timeout = 0), "pty_host_unreachable")       // after it
	testing.expect(t, !os.exists(saved.marker), "no replacement daemon was started")

	sync.atomic_store(&d.serving, true)
	f5_breaker_expire(d.path)
	testing.expect(t, bridge_hosted_reconcile_apps(&bridge_shell_session_map, data_dir), "the pass completes once the daemon answers")
	testing.expect_value(t, hosted_gate(kick = nil, timeout = 0), "")
	testing.expect(t, sync.atomic_load(&d.answered) > 0, "the resumed daemon was asked")
}
