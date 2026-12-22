#+build linux
package main

import "core:c"
import "core:sys/linux"
import "core:strings"
import "core:sys/posix"

foreign import remote_uid_libc "system:c"

foreign remote_uid_libc {
	@(link_name = "setgroups")
	uid_helper_setgroups_raw :: proc "c" (size: c.size_t, list: [^]posix.gid_t) -> c.int ---
}

uid_helper_setgroups :: proc "contextless" (n: int, list: ^posix.gid_t) -> c.int {
	return uid_helper_setgroups_raw(c.size_t(n), ([^]posix.gid_t)(list))
}

// uid_helper_peer_uid_os: the connected peer's uid (SO_PEERCRED), read at connect.
uid_helper_peer_uid_os :: proc(fd: posix.FD) -> (u32, bool) {
	cred: struct {pid: i32, uid: u32, gid: u32}
	if _, err := linux.getsockopt_base(linux.Fd(fd), int(linux.SOL_SOCKET), linux.Socket_Option.PEERCRED, &cred); err != .NONE do return 0, false
	return cred.uid, cred.pid > 0
}

// uid_helper_open_nofollow opens path without following a final symlink: read-only
// (non-blocking), or create=true for a new file (O_WRONLY|O_CREAT|O_EXCL, mode).
// core:sys/linux, not core:sys/posix: posix's O_NOFOLLOW is the x86-64 value on every
// Linux arch (on arm64 it is O_LARGEFILE there).
uid_helper_open_nofollow :: proc(path: string, create := false, mode: u32 = 0o600) -> posix.FD {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	flags := linux.Open_Flags{.NOFOLLOW, .CLOEXEC}
	if create do flags += {.WRONLY, .CREAT, .EXCL}
	else do flags += {.NONBLOCK}
	fd, err := linux.open(cpath, flags, transmute(linux.Mode)mode)
	return posix.FD(fd) if err == .NONE else -1
}
