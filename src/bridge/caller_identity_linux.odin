#+build linux
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// caller_process_os_read reads one process from /proc/<pid>/stat (see
// caller_process_parse_stat). The start stamp is clock ticks since boot; the
// registry is in memory only, so it never has to survive a reboot.
caller_process_os_read :: proc(pid: i32) -> (Caller_Process, bool) {
	if pid <= 0 do return {}, false
	raw, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.temp_allocator)
	if err != nil do return {}, false
	return caller_process_parse_stat(pid, string(raw))
}

// caller_process_parse_stat reads ppid (field 4) and starttime (field 22) from a
// /proc/<pid>/stat line. comm (field 2) may contain spaces and parentheses, so the
// fields are taken after the LAST ')'. Zombies and dead tasks are not alive.
caller_process_parse_stat :: proc(pid: i32, text: string) -> (Caller_Process, bool) {
	close := strings.last_index_byte(text, ')')
	if close < 0 do return {}, false
	rest := text[close + 1:]
	out := Caller_Process{pid = pid}
	i := 0
	for field in strings.fields_iterator(&rest) {
		switch i {
		case 0:
			if len(field) != 1 || field[0] == 'Z' || field[0] == 'X' || field[0] == 'x' do return {}, false
		case 1:
			ppid, ok := strconv.parse_i64(field)
			if !ok || ppid < 0 || ppid > i64(max(i32)) do return {}, false
			out.ppid = i32(ppid)
		case 19:
			start, ok := strconv.parse_i64(field)
			if !ok || start < 0 do return {}, false
			out.start = start
			return out, true
		}
		i += 1
	}
	return {}, false
}
