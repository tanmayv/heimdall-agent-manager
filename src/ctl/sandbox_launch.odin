#+build !windows
package main

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// `ham-ctl sandbox launch` is the host-side launch root of a sandboxed agent
// (docs/specs/sandboxed-agents.md §5.2, §5.7; bridge sandbox_launcher.odin).
// ham-pty-host spawns it on the agent's PTY:
//
//   ham-ctl sandbox launch --instance ID --container NAME --log-dir DIR --wall-clock SECS -- podman run ...
//
// It attaches its own bridge connection as the instance's channel, makes that
// connection fd 3, runs podman (the box inherits fd 3 via --preserve-fds 1) on the
// same terminal and waits. The wall clock and a stop signal (SIGTERM/SIGHUP/SIGINT
// from pty-host) stop the CONTAINER with `podman stop`, not just the podman
// client. Once the client exits it finishes the box (ctl_sandbox_finish).
//
// Apple container runtime (REQ-SBX-APL-6..8): with `--runtime apple` the command
// is `container run ...` (Apple's CLI). There is no fd to hand over: the box's
// forwarder listens on a published socket and the bridge dials it (sandboxchan
// stream_unix.odin), so the wrapper neither attaches nor touches fd 3. Stop,
// finish and reap use the container CLI's verbs (ctl_sandbox_cli_*). Apple's
// inspect has no exit code or OOM flag: the client's exit code, which
// `container run` propagates from the box, is recorded as the box's exit.
//
// `ham-ctl sandbox reap` is the bridge's half: on agent stop (before the PTY
// close, which kills the wrapper 750 ms after SIGTERM) and for orphans at bridge
// start it stops the container and finishes it. Finishing runs under a
// per-container lock and only while the container exists, so whichever of the
// wrapper and the reaper gets there first records the exit, OOM flag and output
// and removes the box, exactly once.

CTL_SANDBOX_STOP_GRACE_S :: 10 // podman stop --time: SIGTERM, then SIGKILL in the box
CTL_SANDBOX_CLIENT_GRACE :: 20 * time.Second // after the stop, before the podman client is killed

ctl_sandbox_stop_requested: bool // atomic; set by the signal handlers

CTL_SANDBOX_LOCK_EX :: 2 // LOCK_EX (Linux and macOS)

foreign import ctl_sandbox_libc "system:c"
@(default_calling_convention = "c")
foreign ctl_sandbox_libc {
	@(link_name = "flock") ctl_sandbox_flock :: proc(fd: c.int, operation: c.int) -> c.int ---
}

ctl_sandbox_launch :: proc(args: []string) -> int {
	sep := -1
	for a, i in args do if a == "--" { sep = i; break }
	// Options come before "--"; everything after it is the podman command.
	opts := args[:sep] if sep >= 0 else args
	instance := option_value(opts, "--instance", "")
	container := option_value(opts, "--container", "")
	log_dir := option_value(opts, "--log-dir", "")
	wall, _ := strconv.parse_int(option_value(opts, "--wall-clock", "0"))
	if instance == "" || container == "" || sep < 0 || sep + 1 >= len(args) {
		fmt.eprintln("usage: ham-ctl sandbox launch --instance ID --container NAME [--log-dir DIR] [--wall-clock SECS] -- podman run ...")
		return 2
	}
	command := args[sep + 1:]
	if option_value(args[:sep], "--runtime", "podman") == "apple" {
		return ctl_sandbox_launch_apple(instance, container, log_dir, int(wall), command)
	}
	// macOS: the box runs in the Podman VM (sandbox_vm.odin).
	if has_flag(args[:sep], "--vm-helper") {
		vm, vm_ok := ctl_sandbox_vm_from_args(args[:sep])
		if !vm_ok {
			fmt.eprintln("usage: ham-ctl sandbox launch ... --vm-helper PATH --vm-ssh-port N --vm-ssh-user U --vm-ssh-identity FILE --vm-known-hosts FILE [--podman BIN] -- podman run ...")
			return 2
		}
		return ctl_sandbox_launch_vm(vm, instance, container, log_dir, int(wall), command)
	}
	endpoint := os.get_env("HEIMDALL_BRIDGE_ENDPOINT", context.temp_allocator)
	if !strings.has_prefix(endpoint, "unix:") {
		fmt.eprintln("sandbox launch: HEIMDALL_BRIDGE_ENDPOINT must be a unix: endpoint")
		return 1
	}
	sock, dialed := local_socket.dial(endpoint[len("unix:"):])
	if !dialed {
		fmt.eprintln("sandbox launch: cannot reach the bridge")
		return 1
	}
	if !ctl_sandbox_attach(sock) {
		fmt.eprintln("sandbox launch: the bridge refused the sandbox channel (no pending sandbox launch for this instance)")
		return 1
	}
	// The channel becomes fd 3 for the box (podman --preserve-fds 1).
	if int(sock) != 3 {
		if posix.dup2(sock, 3) < 0 {
			fmt.eprintln("sandbox launch: cannot place the channel on fd 3")
			return 1
		}
		posix.close(sock)
	}
	posix.fcntl(3, .SETFD, 0) // inheritable across exec
	ctl_sandbox_install_stop_handlers()
	podman := command[0]
	stopper := Ctl_Sandbox_Stopper{podman = podman, container = container, pre_stop = ctl_sandbox_pre_stop_request}
	run := ctl_sandbox_run(command, wall, close_after_fork = 3, stopper = stopper)
	rec, finished := ctl_sandbox_finish(podman, instance, container, log_dir, Ctl_Sandbox_Record{client_exit = run.exit_code, timed_out = run.timed_out, stopped = run.stopped})
	return rec.box_exit if finished && rec.inspected else run.exit_code
}

ctl_sandbox_install_stop_handlers :: proc() {
	_ = posix.signal(.SIGTERM, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
	_ = posix.signal(.SIGHUP, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
	_ = posix.signal(.SIGINT, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
}

// ctl_sandbox_launch_apple runs `container run ...` on this terminal, enforces
// the wall clock and stop signals with `container stop`, then finishes the box.
ctl_sandbox_launch_apple :: proc(instance, container, log_dir: string, wall: int, command: []string) -> int {
	cli := Ctl_Sandbox_CLI{bin = command[0], apple = true}
	ctl_sandbox_install_stop_handlers()
	run := ctl_sandbox_run(command, wall, stopper = Ctl_Sandbox_Stopper{podman = cli.bin, container = container, apple = true})
	rec, finished := ctl_sandbox_finish_cli(cli, instance, container, log_dir, Ctl_Sandbox_Record{client_exit = run.exit_code, timed_out = run.timed_out, stopped = run.stopped})
	return rec.box_exit if finished && rec.inspected else run.exit_code
}

// `ham-ctl sandbox reap --instance ID --container NAME --log-dir DIR [--podman BIN]`:
// stop the box and finish it (record, output, removal) unless the wrapper
// already did. Idempotent; exit 0 when there is nothing left to reap.
ctl_sandbox_reap :: proc(args: []string) -> int {
	instance := option_value(args, "--instance", "")
	container := option_value(args, "--container", "")
	log_dir := option_value(args, "--log-dir", "")
	podman := option_value(args, "--podman", "podman")
	if instance == "" || container == "" {
		fmt.eprintln("usage: ham-ctl sandbox reap --instance ID --container NAME [--log-dir DIR] [--podman BIN | --runtime apple --container-cli BIN]")
		return 2
	}
	cli := Ctl_Sandbox_CLI{bin = podman}
	if option_value(args, "--runtime", "podman") == "apple" do cli = Ctl_Sandbox_CLI{bin = option_value(args, "--container-cli", "container"), apple = true}
	if !ctl_sandbox_cli_exists(cli, container) do return 0
	// Tell whichever side finishes that this box was stopped on purpose.
	if log_dir != "" {
		f, err := os.open(ctl_sandbox_stop_marker(log_dir, container), {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
		if err == nil do os.close(f)
	}
	ctl_sandbox_cli_stop(cli, container)
	_, _ = ctl_sandbox_finish_cli(cli, instance, container, log_dir, Ctl_Sandbox_Record{client_exit = -1, stopped = true, reaped = true})
	return 0
}

// The container runtime CLI the wrapper and reaper drive: Podman (Linux, the
// macOS Podman VM through the remote client) or Apple's `container`.
Ctl_Sandbox_CLI :: struct {
	bin:   string,
	apple: bool,
}

ctl_sandbox_cli_exists :: proc(cli: Ctl_Sandbox_CLI, container: string) -> bool {
	if !cli.apple do return ctl_sandbox_container_exists(cli.bin, container)
	out, ok := ctl_sandbox_exec({cli.bin, "inspect", container})
	if !ok do return false
	_, _, found := ctl_sandbox_parse_apple_inspect(out, container)
	return found
}

ctl_sandbox_cli_stop :: proc(cli: Ctl_Sandbox_CLI, container: string) {
	grace := fmt.tprintf("%d", CTL_SANDBOX_STOP_GRACE_S)
	if cli.apple {
		_, _ = ctl_sandbox_exec({cli.bin, "stop", "--time", grace, container})
	} else {
		_, _ = ctl_sandbox_exec({cli.bin, "stop", "--time", grace, "--", container})
	}
}

// ctl_sandbox_parse_apple_inspect reads `container inspect NAME` (a JSON array):
// found when an entry has configuration.id == name; started_ms from
// status.startedDate (RFC 3339) when present.
ctl_sandbox_parse_apple_inspect :: proc(out, name: string) -> (state: string, started_ms: i64, found: bool) {
	Entry :: struct {
		configuration: struct { id: string },
		status:        struct { state, startedDate: string },
	}
	entries: []Entry
	if json.unmarshal_string(out, &entries, allocator = context.temp_allocator) != nil do return
	for e in entries {
		if e.configuration.id != name do continue
		if e.status.startedDate != "" {
			if t, consumed := time.rfc3339_to_time_utc(e.status.startedDate); consumed > 0 do started_ms = time.to_unix_nanoseconds(t) / 1_000_000
		}
		return e.status.state, started_ms, true
	}
	return
}

ctl_sandbox_container_exists :: proc(podman, container: string) -> bool {
	_, ok := ctl_sandbox_exec({podman, "container", "exists", "--", container})
	return ok
}

ctl_sandbox_stop_marker :: proc(log_dir, container: string) -> string {
	return fmt.tprintf("%s/%s.stopping", strings.trim_right(log_dir, "/"), container)
}

// ctl_sandbox_finish records the stopped box (exit code, OOM flag, start time),
// saves its output, removes it and appends the JSONL record, under an exclusive
// lock on <log-dir>/<container>.lock. finished = false when the container was
// already gone (the other side finished it).
ctl_sandbox_finish :: proc(podman, instance, container, log_dir: string, base: Ctl_Sandbox_Record) -> (rec: Ctl_Sandbox_Record, finished: bool) {
	return ctl_sandbox_finish_cli(Ctl_Sandbox_CLI{bin = podman}, instance, container, log_dir, base)
}

ctl_sandbox_finish_cli :: proc(cli: Ctl_Sandbox_CLI, instance, container, log_dir: string, base: Ctl_Sandbox_Record) -> (rec: Ctl_Sandbox_Record, finished: bool) {
	podman := cli.bin
	rec = base
	rec.instance, rec.container = instance, container
	lock_fd: posix.FD = -1
	if log_dir != "" {
		lock_path := fmt.tprintf("%s/%s.lock", strings.trim_right(log_dir, "/"), container)
		lock_fd = posix.open(strings.clone_to_cstring(lock_path, context.temp_allocator), {.RDWR, .CREAT}, {.IRUSR, .IWUSR})
		// flock(2): per open file description, so it serializes the wrapper and
		// the reaper whether they are two processes or two threads.
		if lock_fd >= 0 do for ctl_sandbox_flock(c.int(lock_fd), CTL_SANDBOX_LOCK_EX) < 0 && posix.errno() == .EINTR {}
	}
	defer if lock_fd >= 0 do posix.close(lock_fd) // releases the lock
	if !ctl_sandbox_cli_exists(cli, container) do return rec, false
	if log_dir != "" {
		marker := ctl_sandbox_stop_marker(log_dir, container)
		if os.exists(marker) {
			rec.stopped = true
			_ = os.remove(marker)
		}
	}
	started_ms: i64
	if cli.apple {
		// No exit code in Apple's inspect: the client's own exit is the box's
		// (`container run` propagates it) unless the client never finished it.
		if out, ok := ctl_sandbox_exec({podman, "inspect", container}); ok do _, started_ms, _ = ctl_sandbox_parse_apple_inspect(out, container)
		// (A client the wrapper had to SIGKILL reports 137 here as well.)
		if !rec.reaped && rec.client_exit >= 0 do rec.box_exit, rec.inspected = rec.client_exit, true
	} else {
		rec.box_exit, rec.oom_killed, started_ms, rec.inspected = ctl_sandbox_inspect(podman, container)
	}
	rec.started = time.unix(0, started_ms * 1_000_000) if started_ms > 0 else time.now()
	if log_dir != "" {
		rec.log_file = fmt.tprintf("%s/%s-%d.log", strings.trim_right(log_dir, "/"), instance, time.to_unix_nanoseconds(rec.started) / 1_000_000)
		if !ctl_sandbox_save_logs(podman, container, rec.log_file, cli.apple) do rec.log_file = ""
	}
	if cli.apple {
		_, _ = ctl_sandbox_exec({podman, "delete", "--force", container})
	} else {
		_, _ = ctl_sandbox_exec({podman, "rm", "--force", "--ignore", "--", container})
	}
	ctl_sandbox_record(log_dir, rec)
	return rec, true
}

// CTL_SANDBOX_PRE_STOP_TIMEOUT bounds the wait for the bridge's checkpoint at
// the wall clock: the box is stopped afterwards either way.
CTL_SANDBOX_PRE_STOP_TIMEOUT :: 90 * time.Second

// ctl_sandbox_pre_stop_request asks the bridge (HEIMDALL_BRIDGE_ENDPOINT) to
// checkpoint this launch's box before the wall-clock stop, and waits for the
// reply (bounded). Failure only means the stop goes ahead unsaved.
ctl_sandbox_pre_stop_request :: proc() {
	endpoint := os.get_env("HEIMDALL_BRIDGE_ENDPOINT", context.temp_allocator)
	if !strings.has_prefix(endpoint, "unix:") do return
	sock, dialed := local_socket.dial(endpoint[len("unix:"):])
	if !dialed do return
	defer local_socket.close(sock)
	_ = local_socket.set_recv_timeout(sock, CTL_SANDBOX_PRE_STOP_TIMEOUT)
	req := `{"v":1,"id":"sandbox-pre-stop","method":"` + contracts.SANDBOX_PRE_STOP_METHOD + `","params":{}}` + "\n"
	if !sandboxchan.send_all(sock, transmute([]byte)req) do return
	b: [1]byte
	for _ in 0..<4096 {
		n := local_socket.recv(sock, b[:])
		if n <= 0 || b[0] == '\n' do break
	}
}

ctl_sandbox_attach :: proc(sock: local_socket.Socket) -> bool {
	req := `{"v":1,"id":"sandbox-attach","method":"` + contracts.SANDBOX_ATTACH_METHOD + `","params":{}}` + "\n"
	if !sandboxchan.send_all(sock, transmute([]byte)req) do return false
	// Read exactly the reply line; anything after it is channel traffic.
	line := make([dynamic]byte, context.temp_allocator)
	b: [1]byte
	for len(line) < 4096 {
		n := local_socket.recv(sock, b[:])
		if n <= 0 do return false
		if b[0] == '\n' do break
		append(&line, b[0])
	}
	return strings.contains(string(line[:]), `"ok":true`)
}

// How the box is stopped: `podman stop` on the container (the fake runs in tests).
Ctl_Sandbox_Stopper :: struct {
	podman, container: string,
	apple:             bool, // podman is Apple's container CLI
	fake:              proc(pid: posix.pid_t),
	// pre_stop runs at the wall-clock deadline, BEFORE the box is stopped: the
	// bridge checkpoints the box's work (ctl_sandbox_pre_stop_request).
	pre_stop:          proc(),
}

ctl_sandbox_stop_box :: proc(s: Ctl_Sandbox_Stopper, pid: posix.pid_t) {
	if s.fake != nil {
		s.fake(pid)
		return
	}
	if s.podman == "" || s.container == "" {
		posix.kill(pid, .SIGTERM)
		return
	}
	ctl_sandbox_cli_stop(Ctl_Sandbox_CLI{bin = s.podman, apple = s.apple}, s.container)
}

Ctl_Sandbox_Run :: struct {
	exit_code: int,
	timed_out: bool, // the wall clock ended the box
	stopped:   bool, // a stop signal ended the box
}

// ctl_sandbox_run forks/execs the command on this terminal and waits. At the
// wall clock or on a stop signal the box is stopped once (stopper); a client
// still running CTL_SANDBOX_CLIENT_GRACE later is killed.
ctl_sandbox_run :: proc(command: []string, wall_clock_s: int, close_after_fork: i32 = -1, stopper := Ctl_Sandbox_Stopper{}) -> (r: Ctl_Sandbox_Run) {
	cargs := make([]cstring, len(command) + 1, context.temp_allocator)
	for a, i in command do cargs[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		r.exit_code = 127
		return
	}
	if pid == 0 {
		posix.execvp(cargs[0], raw_data(cargs))
		posix._exit(127)
	}
	// The parent drops its copy of the channel; only the box holds it now.
	if close_after_fork >= 0 do posix.close(posix.FD(close_after_fork))
	deadline := time.time_add(time.now(), time.Duration(wall_clock_s) * time.Second)
	kill_at: time.Time
	stopping := false
	status: i32
	for {
		res := posix.waitpid(pid, &status, {.NOHANG})
		if res == pid do break
		if res < 0 && posix.errno() != .EINTR {
			r.exit_code = 127
			return
		}
		now := time.now()
		if !stopping {
			if sync.atomic_load(&ctl_sandbox_stop_requested) {
				r.stopped = true
			} else if wall_clock_s > 0 && time.diff(deadline, now) > 0 {
				r.timed_out = true
			}
			if r.stopped || r.timed_out {
				stopping = true
				if r.timed_out && stopper.pre_stop != nil do stopper.pre_stop()
				ctl_sandbox_stop_box(stopper, pid)
				kill_at = time.time_add(time.now(), CTL_SANDBOX_CLIENT_GRACE)
			}
		} else if time.diff(kill_at, now) > 0 {
			posix.kill(pid, .SIGKILL)
			kill_at = time.time_add(now, time.Hour)
		}
		time.sleep(100 * time.Millisecond)
	}
	switch {
	case posix.WIFEXITED(status):   r.exit_code = int(posix.WEXITSTATUS(status))
	case posix.WIFSIGNALED(status): r.exit_code = 128 + int(posix.WTERMSIG(status))
	case:                           r.exit_code = 1
	}
	return
}

// ctl_sandbox_exec runs argv to completion, capturing stdout (temp-allocated).
ctl_sandbox_exec :: proc(argv: []string) -> (stdout: string, ok: bool) {
	state, out, errb, err := os.process_exec({command = argv}, context.temp_allocator)
	_ = errb
	if err != nil do return "", false
	return string(out), state.exited && state.exit_code == 0
}

// ctl_sandbox_inspect reads the stopped container's exit code, OOM flag and
// start time (lost once the container is removed). pids-limit hits are not
// reported by Podman; they show only as failed forks in the saved output.
ctl_sandbox_inspect :: proc(podman, container: string) -> (exit_code: int, oom_killed: bool, started_ms: i64, ok: bool) {
	out, ran := ctl_sandbox_exec({podman, "inspect", "--type", "container", "--format", "{{.State.ExitCode}} {{.State.OOMKilled}} {{.State.StartedAt.UnixMilli}}", "--", container})
	if !ran do return 0, false, 0, false
	return ctl_sandbox_parse_state(out)
}

ctl_sandbox_parse_state :: proc(out: string) -> (exit_code: int, oom_killed: bool, started_ms: i64, ok: bool) {
	fields := strings.fields(strings.trim_space(out), context.temp_allocator)
	if len(fields) < 2 || len(fields) > 3 do return 0, false, 0, false
	code, code_ok := strconv.parse_int(fields[0])
	if !code_ok || (fields[1] != "true" && fields[1] != "false") do return 0, false, 0, false
	if len(fields) == 3 {
		ms, ms_ok := strconv.parse_i64(fields[2])
		if ms_ok && ms > 0 do started_ms = ms
	}
	return code, fields[1] == "true", started_ms, true
}

// ctl_sandbox_save_logs copies the box's output (podman logs: stdout and stderr
// of the TTY session) to path before the container is removed.
ctl_sandbox_save_logs :: proc(podman, container, path: string, apple := false) -> bool {
	f, err := os.open(path, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil do return false
	defer os.close(f)
	cmd := []string{podman, "logs", container} if apple else []string{podman, "logs", "--", container}
	p, perr := os.process_start({command = cmd, stdout = f, stderr = f})
	if perr != nil do return false
	state, werr := os.process_wait(p)
	return werr == nil && state.exited && state.exit_code == 0
}

Ctl_Sandbox_Record :: struct {
	instance, container: string,
	started:             time.Time,
	client_exit:         int,  // the podman client's exit
	box_exit:            int,  // the container's own exit code (when inspected)
	inspected:           bool,
	oom_killed:          bool, // the memory limit killed the box
	timed_out:           bool, // the wall clock ended it
	stopped:             bool, // a stop signal or agent stop ended it
	reaped:              bool, // finished by `sandbox reap` (the wrapper was gone or lost the race)
	log_file:            string,
}

// ctl_sandbox_record appends one JSONL line per launch to <log-dir>/<instance>.jsonl.
ctl_sandbox_record :: proc(log_dir: string, r: Ctl_Sandbox_Record) {
	if log_dir == "" do return
	path := fmt.tprintf("%s/%s.jsonl", strings.trim_right(log_dir, "/"), r.instance)
	// json.marshal, not fmt: fmt reads "{" as format syntax (the record came out
	// as "%!(MISSING CLOSE BRACE)..." and the bridge could not parse it).
	Line :: struct {
		instance, container:          string,
		started_ms, duration_ms:      i64,
		exit_code, client_exit_code:  Maybe(int),
		oom_killed, timed_out, stopped, reaped: bool,
		log_file:                     string,
	}
	l := Line{
		instance = r.instance, container = r.container,
		started_ms = time.to_unix_nanoseconds(r.started) / 1_000_000, duration_ms = i64(time.duration_milliseconds(time.since(r.started))),
		oom_killed = r.oom_killed, timed_out = r.timed_out, stopped = r.stopped, reaped = r.reaped, log_file = r.log_file,
	}
	if r.inspected do l.exit_code = r.box_exit
	if !r.reaped do l.client_exit_code = r.client_exit
	data, merr := json.marshal(l, allocator = context.temp_allocator)
	if merr != nil do return
	line := strings.concatenate({string(data), "\n"}, context.temp_allocator)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .APPEND}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	defer posix.close(fd)
	_ = posix.write(fd, raw_data(line), len(line))
}
