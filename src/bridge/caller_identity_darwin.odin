#+build darwin
package main

// libproc's proc_pidinfo(PROC_PIDTBSDINFO) gives the parent pid and the start time
// (seconds + microseconds since the epoch) of one process in one call.
foreign import libproc "system:System.framework"

@(default_calling_convention = "c")
foreign libproc {
	proc_pidinfo :: proc(pid: i32, flavor: i32, arg: u64, buffer: rawptr, buffersize: i32) -> i32 ---
}

DARWIN_PROC_PIDTBSDINFO :: 3
DARWIN_SZOMB :: 5

// struct proc_bsdinfo from <sys/proc_info.h> (PROC_PIDTBSDINFO_SIZE == 136).
Darwin_Proc_Bsd_Info :: struct {
	flags, status, xstatus, pid, ppid:      u32,
	uid, gid, ruid, rgid, svuid, svgid:     u32,
	rfu_1:                                  u32,
	comm:                                   [16]u8,
	name:                                   [32]u8,
	nfiles, pgid, pjobc, e_tdev, e_tpgid:   u32,
	nice:                                   i32,
	start_tvsec, start_tvusec:              u64,
}
#assert(size_of(Darwin_Proc_Bsd_Info) == 136)

caller_process_os_read :: proc(pid: i32) -> (Caller_Process, bool) {
	if pid <= 0 do return {}, false
	info: Darwin_Proc_Bsd_Info
	if proc_pidinfo(pid, DARWIN_PROC_PIDTBSDINFO, 0, &info, size_of(info)) != size_of(info) do return {}, false
	if info.status == DARWIN_SZOMB || i32(info.pid) != pid do return {}, false
	return Caller_Process{pid = pid, ppid = i32(info.ppid), start = i64(info.start_tvsec) * 1_000_000 + i64(info.start_tvusec)}, true
}
