#+build !windows
// The POSIX half of the remote first boot (C3.5b): re-exec the bridge image with the
// boot values on a fresh descriptor. Remote mode runs only in the Linux container;
// remote_mode_windows.odin stubs bridge_remote_reexec for Windows builds.
package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// bridge_remote_reexec replaces this process image with the bridge again (same pid,
// so PID 1 keeps supervising it), the boot values handed over on a fresh fd 3 without
// the pairing values. The new image restores the state saved by the first boot and
// unlocks through vault-wrap like every later boot. Returns only on failure.
bridge_remote_reexec :: proc(args: []string) -> int {
	remote_state_saver_stop(&bridge_remote_saver)
	// The enroll-only runtime may have started ham-pty-host (as this uid, on its own
	// socket) for its transport probe. The new image never uses it (with uid separation
	// ham-pty-host runs as box), so it must not outlive this image as an orphan of the
	// bridge's uid (found in the C3.5 container run). First, before the boot pipe:
	// the process handle's descriptor may be fd 3, which the pipe is about to take.
	remote_reexec_stop_pty_host()
	boot := bridge_remote
	boot.pair_code, boot.pair_salt = "", ""
	payload, ok := remote_boot_encode(boot, context.temp_allocator)
	if !ok do return 9
	defer mem.zero_explicit(raw_data(payload), len(payload))
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil do return 9
	env, _ := os.environ(context.temp_allocator)
	child_env := remote_entry_child_env(env, context.temp_allocator)
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, exe)
	for a in args[1:] do append(&argv, a)
	boot_fd, piped, note := remote_reexec_boot_pipe(payload)
	if note != "" do fmt.eprintln("bridge remote first boot:", note)
	if !piped do return 9
	// The new image reads the values from boot_fd (remote_entry_child_env set fd 3).
	for &e in child_env do if strings.has_prefix(e, REMOTE_BOOT_FD_ENV + "=") {
		e = fmt.tprintf("%s=%d", REMOTE_BOOT_FD_ENV, int(boot_fd))
	}
	p := remote_entry_prepare(exe, argv[:], child_env, payload, context.temp_allocator)
	// The enroll-only runtime is still running: its sockets, the keystore and curl
	// handles must not reach the new image. Mark every other descriptor above stderr
	// close-on-exec (not close: the runtime's threads still hold them until execve).
	remote_reexec_cloexec_except(boot_fd)
	posix.execve(p.exe, raw_data(p.argv), raw_data(p.env))
	fmt.eprintln("bridge remote first boot: could not start the bridge again")
	return 9
}

// remote_reexec_stop_pty_host: SIGTERM the ham-pty-host this process started (if any),
// SIGKILL after 2 s. It hosts nothing yet: a first boot launches no agent.
remote_reexec_stop_pty_host :: proc() {
	if !bridge_pty_host_daemon_process_running(&pty_host_daemon_process, &pty_host_daemon_has_process) do return
	_ = os.process_terminate(pty_host_daemon_process)
	if _, err := os.process_wait(pty_host_daemon_process, 2 * time.Second); err == nil {
		pty_host_daemon_has_process = false
		return
	}
	_ = os.process_kill(pty_host_daemon_process)
	_, _ = os.process_wait(pty_host_daemon_process, 1 * time.Second)
	pty_host_daemon_has_process = false
}

REMOTE_REEXEC_FD_LIMIT :: 4096

// remote_reexec_boot_pipe: a pipe holding payload (write end closed), its read end
// moved to a descriptor >= REMOTE_BOOT_FD_REEXEC_MIN that is not close-on-exec.
//
// Not fd 3 (C3.5b, a flaky "boot values missing or malformed" after the first boot):
// the enroll-only runtime's threads keep running until execve, and fd 3 in this
// process belongs to one of them (the hub socket, a process handle...). dup2 onto fd 3
// closed that descriptor under its owner, which then closed (or read) "its" fd 3, and
// the new image found the boot pipe empty or gone. A fresh high descriptor is owned by
// nobody else: descriptors are allocated lowest-first.
//
// F_DUPFD with a minimum of 1000 fails (EINVAL) when the soft RLIMIT_NOFILE is 1000 or
// less: the soft limit is then raised toward the hard limit (at most 4096) and the
// call retried; if the hard limit is too low as well, a fresh descriptor >= 64 is used.
// note names what happened (a fixed string, "" for the usual case); the caller logs it.
// Only system calls: safe in a forked child (the tests run it there).
remote_reexec_boot_pipe :: proc(payload: []byte) -> (fd: posix.FD, ok: bool, note: string) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return -1, false, "pipe failed"
	written := 0
	for written < len(payload) {
		n := posix.write(fds[1], raw_data(payload[written:]), uint(len(payload)) - uint(written))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		written += int(n)
	}
	posix.close(fds[1])
	if written != len(payload) {posix.close(fds[0]); return -1, false, "pipe write failed"}
	high := posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_MIN)))
	if high < 0 {
		rl: posix.rlimit
		if posix.getrlimit(.NOFILE, &rl) == .OK && rl.rlim_max > posix.rlim_t(REMOTE_BOOT_FD_REEXEC_MIN) {
			rl.rlim_cur = min(rl.rlim_max, posix.rlim_t(REMOTE_BOOT_FD_REEXEC_LIMIT))
			if posix.setrlimit(.NOFILE, &rl) == .OK {
				high = posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_MIN)))
				note = "RLIMIT_NOFILE soft limit was at most 1000: raised toward the hard limit for the boot descriptor"
			}
		}
		if high < 0 {
			high = posix.FD(posix.fcntl(fds[0], .DUPFD, c.int(REMOTE_BOOT_FD_REEXEC_FLOOR)))
			note = "RLIMIT_NOFILE hard limit is at most 1000: the boot values use a fresh descriptor from 64"
		}
	}
	posix.close(fds[0])
	if high < 0 || !remote_boot_fd_valid(int(high)) {
		if high >= 0 do posix.close(high)
		return -1, false, "no fresh descriptor between 64 and 4095 (RLIMIT_NOFILE too low)"
	}
	return high, true, note
}

// remote_reexec_cloexec_except marks every descriptor above stderr but keep
// close-on-exec. Returns how many it changed.
remote_reexec_cloexec_except :: proc(keep: posix.FD) -> int {
	n := 0
	for fd in 3 ..< REMOTE_REEXEC_FD_LIMIT {
		if posix.FD(fd) == keep do continue
		flags := posix.fcntl(posix.FD(fd), .GETFD)
		if flags < 0 do continue
		if flags & i32(posix.FD_CLOEXEC) == 0 {
			posix.fcntl(posix.FD(fd), .SETFD, flags | i32(posix.FD_CLOEXEC))
			n += 1
		}
	}
	return n
}
