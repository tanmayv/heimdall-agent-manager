#+build !windows
package main

import "core:os"
import "core:sys/posix"

// bridge_app_process_exited reports that the child has exited without reaping it: its pid, and
// with it the process group id, stays reserved until the group has been killed.
bridge_app_process_exited :: proc(process: os.Process) -> bool {
	info: posix.siginfo_t
	if posix.waitid(.P_PID, posix.id_t(process.pid), &info, {.EXITED, .NOHANG, .NOWAIT}) != 0 do return posix.errno() != .EINTR
	return info.si_pid == posix.pid_t(process.pid)
}

// The starter sends stderr to /dev/null, so a build's shell joins it to stdout itself. The
// command is a positional argument, never part of the script text.
bridge_app_shell_argv :: proc(command: string) -> []string {
	argv := make([]string, 5, context.temp_allocator)
	argv[0], argv[1], argv[2], argv[3], argv[4] = "/bin/sh", "-c", `exec 2>&1; eval "$1"`, "sh", command
	return argv
}
