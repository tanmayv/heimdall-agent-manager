#+build windows
package main

import "core:os"
import "core:time"

// The process handle keeps the pid reserved on Windows, so waiting does not release it.
bridge_app_process_exited :: proc(process: os.Process) -> bool {
	_, err := os.process_wait(process, time.Duration(0))
	return err == nil
}

bridge_app_shell_argv :: proc(command: string) -> []string {
	return bridge_os_shell_argv(command)
}
