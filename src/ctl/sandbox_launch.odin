#+build !windows
package main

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
// client. Once the client exits it records the container's exit code and OOM
// flag, saves the box's output, and removes the container.

CTL_SANDBOX_STOP_GRACE_S :: 10 // podman stop --time: SIGTERM, then SIGKILL in the box
CTL_SANDBOX_CLIENT_GRACE :: 20 * time.Second // after the stop, before the podman client is killed

ctl_sandbox_stop_requested: bool // atomic; set by the signal handlers

ctl_sandbox_launch :: proc(args: []string) -> int {
	instance := option_value(args, "--instance", "")
	container := option_value(args, "--container", "")
	log_dir := option_value(args, "--log-dir", "")
	wall, _ := strconv.parse_int(option_value(args, "--wall-clock", "0"))
	sep := -1
	for a, i in args do if a == "--" { sep = i; break }
	if instance == "" || container == "" || sep < 0 || sep + 1 >= len(args) {
		fmt.eprintln("usage: ham-ctl sandbox launch --instance ID --container NAME [--log-dir DIR] [--wall-clock SECS] -- podman run ...")
		return 2
	}
	command := args[sep + 1:]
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
	_ = posix.signal(.SIGTERM, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
	_ = posix.signal(.SIGHUP, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
	_ = posix.signal(.SIGINT, proc "c"(_: posix.Signal) { sync.atomic_store(&ctl_sandbox_stop_requested, true) })
	podman := command[0]
	started := time.now()
	stopper := Ctl_Sandbox_Stopper{podman = podman, container = container}
	run := ctl_sandbox_run(command, wall, close_after_fork = 3, stopper = stopper)
	rec := Ctl_Sandbox_Record{instance = instance, container = container, started = started, client_exit = run.exit_code, timed_out = run.timed_out, stopped = run.stopped}
	rec.box_exit, rec.oom_killed, rec.inspected = ctl_sandbox_inspect(podman, container)
	if log_dir != "" {
		rec.log_file = fmt.tprintf("%s/%s-%d.log", strings.trim_right(log_dir, "/"), instance, time.to_unix_nanoseconds(started) / 1_000_000)
		if !ctl_sandbox_save_logs(podman, container, rec.log_file) do rec.log_file = ""
	}
	_, _ = ctl_sandbox_exec({podman, "rm", "--force", "--ignore", "--", container})
	ctl_sandbox_record(log_dir, rec)
	return rec.box_exit if rec.inspected else run.exit_code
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
	fake:              proc(pid: posix.pid_t),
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
	_, _ = ctl_sandbox_exec({s.podman, "stop", "--time", fmt.tprintf("%d", CTL_SANDBOX_STOP_GRACE_S), "--", s.container})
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

// ctl_sandbox_inspect reads the stopped container's exit code and OOM flag
// (lost once the container is removed). pids-limit hits are not reported by
// Podman; they show only as failed forks in the saved output.
ctl_sandbox_inspect :: proc(podman, container: string) -> (exit_code: int, oom_killed: bool, ok: bool) {
	out, ran := ctl_sandbox_exec({podman, "inspect", "--type", "container", "--format", "{{.State.ExitCode}} {{.State.OOMKilled}}", "--", container})
	if !ran do return 0, false, false
	return ctl_sandbox_parse_state(out)
}

ctl_sandbox_parse_state :: proc(out: string) -> (exit_code: int, oom_killed: bool, ok: bool) {
	fields := strings.fields(strings.trim_space(out), context.temp_allocator)
	if len(fields) != 2 do return 0, false, false
	code, code_ok := strconv.parse_int(fields[0])
	if !code_ok || (fields[1] != "true" && fields[1] != "false") do return 0, false, false
	return code, fields[1] == "true", true
}

// ctl_sandbox_save_logs copies the box's output (podman logs: stdout and stderr
// of the TTY session) to path before the container is removed.
ctl_sandbox_save_logs :: proc(podman, container, path: string) -> bool {
	f, err := os.open(path, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil do return false
	defer os.close(f)
	p, perr := os.process_start({command = {podman, "logs", "--", container}, stdout = f, stderr = f})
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
	stopped:             bool, // a stop signal (agent stop) ended it
	log_file:            string,
}

// ctl_sandbox_record appends one JSONL line per launch to <log-dir>/<instance>.jsonl.
ctl_sandbox_record :: proc(log_dir: string, r: Ctl_Sandbox_Record) {
	if log_dir == "" do return
	path := fmt.tprintf("%s/%s.jsonl", strings.trim_right(log_dir, "/"), r.instance)
	box_exit := fmt.tprintf("%d", r.box_exit) if r.inspected else "null"
	line := fmt.tprintf(`{"instance":"%s","container":"%s","started_ms":%d,"duration_ms":%d,"exit_code":%s,"client_exit_code":%d,"oom_killed":%v,"timed_out":%v,"stopped":%v,"log_file":"%s"}` + "\n",
		r.instance, r.container, time.to_unix_nanoseconds(r.started) / 1_000_000, time.duration_milliseconds(time.since(r.started)),
		box_exit, r.client_exit, r.oom_killed, r.timed_out, r.stopped, r.log_file)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .APPEND}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	defer posix.close(fd)
	_ = posix.write(fd, raw_data(line), len(line))
}
