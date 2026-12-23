#+build linux
package main

// Linux zombie-child count (zombie_children.odin). Each thread's children are in
// /proc/self/task/<tid>/children (zombies stay listed until reaped); each child's
// /proc/<pid>/stat gives its state and parent. A kernel without
// CONFIG_PROC_CHILDREN has no children files, so the count falls back to
// scanning /proc for state Z with ppid == self. Nothing is forked.

import "base:runtime"
import "core:os"
import "core:strconv"
import "core:strings"

bridge_zombie_children_os :: proc(self_pid: i32, allocator: runtime.Allocator) -> (z: Zombie_Children, ok: bool) {
	tasks, err := os.read_all_directory_by_path("/proc/self/task", allocator)
	if err != nil do return {}, false
	defer os.file_info_slice_delete(tasks, allocator)
	listed := false
	seen := 0
	for task in tasks {
		path := strings.concatenate({"/proc/self/task/", task.name, "/children"}, allocator)
		data, read_err := os.read_entire_file(path, allocator)
		delete(path, allocator)
		if read_err != nil do continue // the thread exited, or no CONFIG_PROC_CHILDREN
		listed = true
		text := string(data)
		for field in strings.fields_iterator(&text) {
			if seen >= BRIDGE_ZOMBIE_CHILDREN_LIST_MAX do break
			seen += 1
			pid, pid_ok := strconv.parse_int(field)
			if !pid_ok || pid <= 0 do continue
			zombie_children_linux_check(&z, i32(pid), self_pid, allocator)
		}
		delete(data, allocator)
	}
	if listed do return z, true

	entries, dir_err := os.read_all_directory_by_path("/proc", allocator)
	if dir_err != nil do return {}, false
	defer os.file_info_slice_delete(entries, allocator)
	for entry in entries {
		pid, pid_ok := strconv.parse_int(entry.name)
		if !pid_ok || pid <= 0 do continue
		zombie_children_linux_check(&z, i32(pid), self_pid, allocator)
	}
	return z, true
}

// zombie_children_linux_check notes pid when /proc/<pid>/stat says it is a
// zombie whose parent is self_pid (a listed pid may since have been reused).
@(private = "file")
zombie_children_linux_check :: proc(z: ^Zombie_Children, pid, self_pid: i32, allocator: runtime.Allocator) {
	buf: [16]byte
	path := strings.concatenate({"/proc/", strconv.write_int(buf[:], i64(pid), 10), "/stat"}, allocator)
	data, err := os.read_entire_file(path, allocator)
	delete(path, allocator)
	if err != nil do return
	defer delete(data, allocator)
	state, ppid, comm, ok := zombie_children_parse_proc_stat(string(data))
	if !ok || state != 'Z' || ppid != self_pid do return
	zombie_children_note(z, pid, transmute([]u8)comm)
}

// zombie_children_parse_proc_stat reads "pid (comm) S ppid ..."; comm may hold
// spaces and parentheses, so it runs to the LAST ')'.
zombie_children_parse_proc_stat :: proc(text: string) -> (state: u8, ppid: i32, comm: string, ok: bool) {
	open := strings.index_byte(text, '(')
	close := strings.last_index_byte(text, ')')
	if open < 0 || close < open do return
	comm = text[open + 1:close]
	rest := text[close + 1:]
	fields: [2]string
	n := 0
	for field in strings.fields_iterator(&rest) {
		fields[n] = field
		n += 1
		if n == len(fields) do break
	}
	if n < 2 || len(fields[0]) != 1 do return
	parent, parent_ok := strconv.parse_int(fields[1])
	if !parent_ok do return
	return fields[0][0], i32(parent), comm, true
}
