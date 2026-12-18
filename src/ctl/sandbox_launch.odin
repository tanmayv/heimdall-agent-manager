#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// `ham-ctl sandbox launch` is the host-side launch root of a sandboxed agent
// (docs/specs/sandboxed-agents.md §5.2; bridge sandbox_launcher.odin). ham-pty-host
// spawns it on the agent's PTY:
//
//   ham-ctl sandbox launch --instance ID --log-dir DIR --wall-clock SECS -- podman run ...
//
// It attaches its own bridge connection as the instance's channel, makes that
// connection fd 3, runs podman (the box inherits fd 3 via --preserve-fds 1) on the
// same terminal, enforces the wall clock and records the exit.

ctl_sandbox_launch :: proc(args: []string) -> int {
	instance := option_value(args, "--instance", "")
	log_dir := option_value(args, "--log-dir", "")
	wall, _ := strconv.parse_int(option_value(args, "--wall-clock", "0"))
	sep := -1
	for a, i in args do if a == "--" { sep = i; break }
	if instance == "" || sep < 0 || sep + 1 >= len(args) {
		fmt.eprintln("usage: ham-ctl sandbox launch --instance ID [--log-dir DIR] [--wall-clock SECS] -- podman run ...")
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
	started := time.now()
	code, timed_out := ctl_sandbox_run(command, wall, close_after_fork = 3)
	ctl_sandbox_record(log_dir, instance, started, code, timed_out)
	return code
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

// ctl_sandbox_run forks/execs the command on this terminal and waits; past the
// wall clock it is terminated (podman proxies the signal to the box).
ctl_sandbox_run :: proc(command: []string, wall_clock_s: int, close_after_fork: i32 = -1) -> (exit_code: int, timed_out: bool) {
	cargs := make([]cstring, len(command) + 1, context.temp_allocator)
	for a, i in command do cargs[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 do return 127, false
	if pid == 0 {
		posix.execvp(cargs[0], raw_data(cargs))
		posix._exit(127)
	}
	// The parent drops its copy of the channel; only the box holds it now.
	if close_after_fork >= 0 do posix.close(posix.FD(close_after_fork))
	deadline := time.time_add(time.now(), time.Duration(wall_clock_s) * time.Second)
	status: i32
	for {
		r := posix.waitpid(pid, &status, {.NOHANG})
		if r == pid do break
		if r < 0 && posix.errno() != .EINTR do return 127, timed_out
		if wall_clock_s > 0 && !timed_out && time.diff(deadline, time.now()) > 0 {
			timed_out = true
			posix.kill(pid, .SIGTERM)
			deadline = time.time_add(time.now(), 30 * time.Second)
		} else if timed_out && time.diff(deadline, time.now()) > 0 {
			posix.kill(pid, .SIGKILL)
		}
		time.sleep(200 * time.Millisecond)
	}
	if posix.WIFEXITED(status) do return int(posix.WEXITSTATUS(status)), timed_out
	if posix.WIFSIGNALED(status) do return 128 + int(posix.WTERMSIG(status)), timed_out
	return 1, timed_out
}

ctl_sandbox_record :: proc(log_dir, instance: string, started: time.Time, exit_code: int, timed_out: bool) {
	if log_dir == "" do return
	path := fmt.tprintf("%s/%s.jsonl", strings.trim_right(log_dir, "/"), instance)
	line := fmt.tprintf(`{"instance":"%s","started_ms":%d,"duration_ms":%d,"exit_code":%d,"timed_out":%v}` + "\n",
		instance, time.to_unix_nanoseconds(started) / 1_000_000, time.duration_milliseconds(time.since(started)), exit_code, timed_out)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .APPEND}, {.IRUSR, .IWUSR})
	if fd < 0 do return
	defer posix.close(fd)
	_ = posix.write(fd, raw_data(line), len(line))
}
