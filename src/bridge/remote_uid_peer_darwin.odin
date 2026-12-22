#+build darwin
package main

import "core:c"
import "core:strings"
import "core:sys/posix"

foreign import remote_uid_libc "system:System.framework"

foreign remote_uid_libc {
	@(link_name = "setgroups")
	uid_helper_setgroups_raw :: proc "c" (size: c.int, list: [^]posix.gid_t) -> c.int ---
	@(link_name = "getpeereid")
	uid_helper_getpeereid :: proc "c" (fd: posix.FD, uid: ^posix.uid_t, gid: ^posix.gid_t) -> c.int ---
}

uid_helper_setgroups :: proc "contextless" (n: int, list: ^posix.gid_t) -> c.int {
	return uid_helper_setgroups_raw(c.int(n), ([^]posix.gid_t)(list))
}

// uid_helper_peer_uid_os: the connected peer's effective uid (getpeereid).
uid_helper_peer_uid_os :: proc(fd: posix.FD) -> (u32, bool) {
	uid: posix.uid_t
	gid: posix.gid_t
	if uid_helper_getpeereid(fd, &uid, &gid) != 0 do return 0, false
	return u32(uid), true
}

// uid_helper_open_nofollow opens path without following a final symlink: read-only
// (non-blocking), or create=true for a new file (O_WRONLY|O_CREAT|O_EXCL, mode).
uid_helper_open_nofollow :: proc(path: string, create := false, mode: u32 = 0o600) -> posix.FD {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if create do return posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)posix._mode_t(mode))
	return posix.open(cpath, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
}
