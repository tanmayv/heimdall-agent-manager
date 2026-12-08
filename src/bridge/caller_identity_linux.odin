#+build linux
package main

import "core:fmt"
import "core:os"

// caller_process_os_read reads one process from /proc/<pid>/stat (see
// caller_process_parse_stat). The start stamp is clock ticks since boot; the
// registry is in memory only, so it never has to survive a reboot.
caller_process_os_read :: proc(pid: i32) -> (Caller_Process, bool) {
	if pid <= 0 do return {}, false
	raw, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.temp_allocator)
	if err != nil do return {}, false
	return caller_process_parse_stat(pid, string(raw))
}
