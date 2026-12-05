#+build !windows
package main

import "core:strings"
import "core:sys/posix"
import "core:time"

// Resolve the trusted checkout alias once, then traverse actual directory
// descriptors. No descendant symlink is ever followed, including one swapped
// between a check and open. A nonblocking open avoids hanging on a FIFO.
topic_read_bound_file :: proc(root, relative: string, bytes: []byte) -> (int,time.Time,Topic_File_Status) {
	resolved := posix.realpath(strings.clone_to_cstring(root,context.temp_allocator),nil)
	if resolved == nil do return 0,{},.Unknown
	defer posix.free(resolved)
	canonical := string(resolved)
	if !strings.has_prefix(canonical,"/") || canonical == "/" do return 0,{},.Unknown
	dirs := posix.O_Flags{.DIRECTORY,.NOFOLLOW,.CLOEXEC}
	root_fd := posix.open("/",dirs)
	if root_fd < 0 do return 0,{},.Unknown
	defer posix.close(root_fd)
	for part in strings.split(canonical[1:],"/",context.temp_allocator) {
		next := posix.openat(root_fd,strings.clone_to_cstring(part,context.temp_allocator),dirs)
		if next < 0 do return 0,{},.Unknown
		_ = posix.close(root_fd)
		root_fd = next
	}
	parts := strings.split(relative,"/",context.temp_allocator)
	fd := root_fd
	for part,i in parts {
		name := strings.clone_to_cstring(part,context.temp_allocator)
		last := i == len(parts)-1
		flags := posix.O_Flags{.NOFOLLOW,.CLOEXEC,.NONBLOCK} if last else dirs
		next := posix.openat(fd,name,flags)
		if next < 0 {
			missing := posix.errno() == .ENOENT
			if fd != root_fd do _ = posix.close(fd)
			return 0,{},.Missing if missing else .Unknown
		}
		if fd != root_fd do _ = posix.close(fd)
		fd = next
	}
	defer posix.close(fd)
	info: posix.stat_t
	if posix.fstat(fd,&info) != .OK || !posix.S_ISREG(info.st_mode) do return 0,{},.Unknown
	modified := time.unix(i64(info.st_mtim.tv_sec),i64(info.st_mtim.tv_nsec))
	n := 0
	for n < len(bytes) {
		got := posix.read(fd,raw_data(bytes[n:]),len(bytes[n:]))
		if got < 0 && posix.errno() == .EINTR do continue
		if got < 0 do return 0,modified,.Unknown
		if got == 0 do break
		n += int(got)
	}
	return n,modified,.Present
}
