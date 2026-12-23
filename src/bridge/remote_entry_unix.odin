#+build !windows
// The POSIX half of remote mode (C3.1): PID 1 (`ham-bridge remote-entry`), the boot
// values read from fd 3, and the SIGTERM drain. Remote mode runs only in the Linux
// container; remote_mode_windows.odin stubs these entry points for Windows builds.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import procs "odin_test:supervisor/procs"
import httpc "odin_test:lib/httpc"

// remote_entry_wipe_environ overwrites the value bytes of every bootstrap variable in
// a C environment block in place (PID 1's own block; root-only readable anyway), so a
// later read of the block finds no value.
remote_entry_wipe_environ :: proc(envp: [^]cstring) {
	if envp == nil do return
	for i := 0; envp[i] != nil; i += 1 {
		entry := string(envp[i])
		eq := strings.index_byte(entry, '=')
		if eq <= 0 || !remote_boot_is_bootstrap_name(entry[:eq]) do continue
		raw := ([^]u8)(envp[i])
		for j in eq + 1 ..< len(entry) do raw[j] = 0
	}
}

remote_entry_child_pid: posix.pid_t

remote_entry_pending_signal: i32

remote_entry_forward :: proc "c" (sig: posix.Signal) {
	pid := sync.atomic_load(&remote_entry_child_pid)
	if pid > 0 {
		posix.kill(pid, sig)
	} else {
		// Before the fork: remember it and forward once the bridge exists.
		sync.atomic_store(&remote_entry_pending_signal, i32(sig))
	}
}

// remote_entry_install_forwarder: PID 1's SIGTERM/SIGINT handler, installed BEFORE the
// fork, so a stop in that window is not lost (PID 1 drops unhandled signals).
remote_entry_install_forwarder :: proc() {
	sync.atomic_store(&remote_entry_child_pid, 0)
	sync.atomic_store(&remote_entry_pending_signal, 0)
	act: posix.sigaction_t
	act.sa_handler = remote_entry_forward
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(.SIGTERM, &act, nil)
	posix.sigaction(.SIGINT, &act, nil)
	// A parent that started us with these blocked would make PID 1 deaf to a stop.
	stops: posix.sigset_t
	posix.sigemptyset(&stops)
	posix.sigaddset(&stops, .SIGTERM)
	posix.sigaddset(&stops, .SIGINT)
	posix.sigprocmask(.UNBLOCK, &stops, nil)
}

// bridge_remote_entry_command: `ham-bridge remote-entry [bridge args...]` (PID 1).
// Returns the exit code.
bridge_remote_entry_command :: proc(args: []string) -> int {
	env, _ := os.environ(context.temp_allocator)
	boot := remote_boot_from_env(env, context.temp_allocator)
	if !remote_boot_valid(boot) {
		fmt.eprintln("remote-entry: HEIMDALL_REMOTE_OWNER, HEIMDALL_HUB_URL, HEIMDALL_STATE_URL and HEIMDALL_STATE_TOKEN are required")
		return 2
	}
	payload, ok := remote_boot_encode(boot, context.temp_allocator)
	if !ok do return 2
	child_env := remote_entry_child_env(env, context.temp_allocator)
	remote_entry_wipe_environ(posix.environ)
	for name in REMOTE_BOOT_VARS do posix.unsetenv(strings.clone_to_cstring(name, context.temp_allocator))
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil do return 2
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, exe)
	for a in args[2:] do append(&argv, a)
	// Agent uid separation (C3.4): as root, start the uid helper (it stays root) and run
	// the bridge as heimdall. Not root (a local harness): the bridge runs as this user
	// and says that separation is off.
	drop: Remote_Entry_Drop
	if posix.geteuid() == 0 {
		l := remote_uid_layout_default()
		if ok, why := remote_entry_start_uid_helper(exe, l); !ok {
			fmt.eprintln("remote-entry: agent uid separation:", why)
			return 2
		}
		child_env = remote_entry_uid_child_env(child_env, l, context.temp_allocator)
		drop = {on = true, uid = l.bridge_uid, gid = l.bridge_gid}
	}
	remote_entry_install_forwarder()
	pid, spawn_err := remote_entry_spawn(exe, argv[:], child_env, payload, drop)
	for &b in payload do b = 0
	if spawn_err != "" {
		fmt.eprintln("remote-entry:", spawn_err)
		return 2
	}
	return remote_entry_supervise(pid)
}

// Remote_Entry_Spawn: everything the fork needs, prepared (allocated) BEFORE the fork so
// the child and the fork path allocate nothing.
Remote_Entry_Spawn :: struct {
	exe:     cstring,
	argv:    []cstring, // nil-terminated
	env:     []cstring, // nil-terminated
	payload: []byte,
	drop:    Remote_Entry_Drop,
}

// Remote_Entry_Drop: the uid and gid the bridge runs as (C3.4), when PID 1 is root.
Remote_Entry_Drop :: struct {
	on:       bool,
	uid, gid: u32,
}

remote_entry_prepare :: proc(exe: string, argv, env: []string, payload: []byte, allocator := context.allocator, drop := Remote_Entry_Drop{}) -> Remote_Entry_Spawn {
	p := Remote_Entry_Spawn{exe = strings.clone_to_cstring(exe, allocator), payload = payload, drop = drop}
	p.argv = make([]cstring, len(argv) + 1, allocator)
	for a, i in argv do p.argv[i] = strings.clone_to_cstring(a, allocator)
	p.env = make([]cstring, len(env) + 1, allocator)
	for e, i in env do p.env[i] = strings.clone_to_cstring(e, allocator)
	return p
}

// remote_entry_spawn_prepared forks the prepared command, the payload readable on fd 3.
// No allocation: safe to call from a freshly forked process.
remote_entry_spawn_prepared :: proc(p: Remote_Entry_Spawn) -> (pid: posix.pid_t, ok: bool) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return 0, false
	// Block SIGTERM/SIGINT across the fork: a stop that arrives now stays pending until
	// the bridge's pid is recorded, then the forwarder sends it on. Without this it
	// could hit the child before it resets the handler, and be swallowed there.
	block, old: posix.sigset_t
	posix.sigemptyset(&block)
	posix.sigaddset(&block, .SIGTERM)
	posix.sigaddset(&block, .SIGINT)
	posix.sigprocmask(.BLOCK, &block, &old)
	pid = posix.fork()
	switch pid {
	case -1:
		posix.sigprocmask(.SETMASK, &old, nil)
		posix.close(fds[0]); posix.close(fds[1])
		return 0, false
	case 0:
		// Child: async-signal-safe calls only. Default handlers, then the old mask.
		dfl: posix.sigaction_t
		dfl.sa_handler = auto_cast posix.SIG_DFL
		posix.sigemptyset(&dfl.sa_mask)
		posix.sigaction(.SIGTERM, &dfl, nil)
		posix.sigaction(.SIGINT, &dfl, nil)
		posix.sigprocmask(.SETMASK, &old, nil)
		posix.sigprocmask(.UNBLOCK, &block, nil) // the bridge always receives its stop
		posix.close(fds[1])
		if fds[0] != REMOTE_BOOT_FD {
			if posix.dup2(fds[0], REMOTE_BOOT_FD) == -1 do posix._exit(127)
			posix.close(fds[0])
		}
		if p.drop.on {
			// Become heimdall for good before exec: groups, gid, then uid, checked.
			groups := [1]posix.gid_t{posix.gid_t(p.drop.gid)}
			if uid_helper_setgroups(1, &groups[0]) != 0 do posix._exit(126)
			if posix.setgid(posix.gid_t(p.drop.gid)) != .OK || posix.setuid(posix.uid_t(p.drop.uid)) != .OK do posix._exit(126)
			if posix.getuid() != posix.uid_t(p.drop.uid) || posix.geteuid() != posix.uid_t(p.drop.uid) || posix.getegid() != posix.gid_t(p.drop.gid) do posix._exit(126)
			if posix.setuid(0) == .OK do posix._exit(126)
		}
		posix.execve(p.exe, raw_data(p.argv), raw_data(p.env))
		posix._exit(127)
	}
	sync.atomic_store(&remote_entry_child_pid, pid)
	if sig := sync.atomic_exchange(&remote_entry_pending_signal, 0); sig != 0 do posix.kill(pid, posix.Signal(sig))
	posix.sigprocmask(.SETMASK, &old, nil) // a signal held during the fork is forwarded now
	posix.close(fds[0])
	written := 0
	for written < len(p.payload) {
		n := posix.write(fds[1], raw_data(p.payload[written:]), uint(len(p.payload)) - uint(written))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		written += int(n)
	}
	posix.close(fds[1])
	return pid, true
}

// remote_entry_spawn forks exe with argv and env, the payload readable on fd 3.
remote_entry_spawn :: proc(exe: string, argv, env: []string, payload: []byte, drop := Remote_Entry_Drop{}) -> (pid: posix.pid_t, err: string) {
	p := remote_entry_prepare(exe, argv, env, payload, context.temp_allocator, drop)
	pid_, ok := remote_entry_spawn_prepared(p)
	if !ok do return 0, "fork failed"
	return pid_, ""
}

// remote_entry_supervise forwards SIGTERM/SIGINT to the bridge, reaps every child
// (PID 1 inherits orphans), and returns the bridge's exit status.
remote_entry_supervise :: proc(bridge: posix.pid_t) -> int {
	sync.atomic_store(&remote_entry_child_pid, bridge)
	if sig := sync.atomic_exchange(&remote_entry_pending_signal, 0); sig != 0 do posix.kill(bridge, posix.Signal(sig))
	for {
		status: c.int
		pid := posix.waitpid(-1, &status, {})
		if pid == -1 {
			if posix.errno() == .EINTR do continue
			return 1
		}
		if pid != bridge do continue // an orphan: reaped
		if posix.WIFEXITED(status) do return int(posix.WEXITSTATUS(status))
		if posix.WIFSIGNALED(status) do return 128 + int(posix.WTERMSIG(status))
		return 1
	}
}

// bridge_remote_boot_load: in the bridge, read the boot values from fd 3 once (remote
// mode), close it and drop the marker.
bridge_remote_boot_load :: proc() -> Remote_Boot_Load {
	fd_text := os.get_env(REMOTE_BOOT_FD_ENV, context.temp_allocator)
	if fd_text == "" do return .Not_Remote
	posix.unsetenv(REMOTE_BOOT_FD_ENV)
	fd_num, ok := strconv.parse_int(fd_text)
	if !ok || !remote_boot_fd_valid(fd_num) {
		fmt.eprintln("bridge remote mode: HEIMDALL_REMOTE_BOOT_FD must be 3 (or a re-exec's high descriptor)")
		return .Invalid // the caller exits; fd 3 is never read as a local bridge
	}
	buf := make([dynamic]u8, 0, 1024, context.temp_allocator)
	chunk: [1024]u8
	for len(buf) <= REMOTE_BOOT_MAX_BYTES {
		n := posix.read(posix.FD(fd_num), raw_data(chunk[:]), len(chunk))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		if n == 0 do break
		append(&buf, ..chunk[:n])
	}
	posix.close(posix.FD(fd_num))
	boot, valid := remote_boot_decode(buf[:], runtime.heap_allocator())
	for &b in buf do b = 0
	if !valid {
		fmt.eprintln("bridge remote mode: boot values missing or malformed")
		return .Invalid
	}
	bridge_remote = boot
	sync.atomic_store(&bridge_remote_active, true)
	return .Remote
}

@(private = "file")
remote_drain_signal: sync.Sema
@(private = "file")
remote_drain_requested: i32

@(private = "file")
remote_on_sigterm :: proc "c" (sig: posix.Signal) {
	if sync.atomic_exchange(&remote_drain_requested, 1) == 0 do sync.sema_post(&remote_drain_signal)
}

// bridge_remote_drain_install: remote mode only, installed right after the boot values
// are read (before the restore), so a stop at any point after that drains instead of
// killing the bridge. SIGTERM/SIGINT start the drain on its own thread, which exits with
// 0 once state is saved or there was none to save, 1 if the save failed.
bridge_remote_drain_install :: proc() {
	if !bridge_remote_mode_active() do return
	act: posix.sigaction_t
	act.sa_handler = remote_on_sigterm
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(.SIGTERM, &act, nil)
	posix.sigaction(.SIGINT, &act, nil)
	thread.run(proc() {
		sync.sema_wait(&remote_drain_signal)
		started := time.tick_now()
		r := remote_drain(Remote_Drain_Deps{stop_work = remote_drain_stop_work, stop_renewals = remote_drain_stop_renewals, stop_agents = remote_drain_stop_agents, save = remote_drain_save})
		if !r.renewals_quiet && r.saved {
			fmt.eprintln("bridge remote mode: drain saved while a credential rotation was still in flight; its request journal is in the saved state and the next start finishes it")
		}
		fmt.printfln("bridge remote mode: drained in %.1f s (agents stopped %d, survivors %d, renewals quiet %v, state saved %v, save skipped %v)", time.duration_seconds(time.tick_since(started)), r.stopped, r.survivors, r.renewals_quiet, r.saved, r.skipped_save)
		bridge_remote_exit(remote_drain_exit_code(r))
	})
}
