#+build darwin
package main

// In-process process table for macOS (REQ-ZL-1). bridge_os_ps used to exec
// /bin/ps, which is setuid root: core:os cannot open a handle to it (Darwin's
// _process_open gets EPERM from proc_pid_rusage), so process_exec returned an
// error before waiting and leaked one zombie per call, and telemetry stayed
// empty. This reads the same fields from sysctl and libproc without forking.
//
// Rows match `ps -A -o pid=,ppid=,rss=,<cpu>=,args=`, so the parsers in
// heartbeat_stats.odin and process_tree.odin stay shared:
// - the table (pid, ppid, status, comm, start time) is sysctl KERN_PROC_ALL,
//   which any user may read and which lists every process ps -A does;
// - rss is the resident size in KiB (PROC_PIDTASKINFO);
// - cputime is h:mm:ss.cc of user+system time;
// - %cpu is the lifetime average (cpu time over wall time since start), as Linux
//   ps reports it and as os_platform_windows.odin does;
// - args is argv joined by spaces (KERN_PROCARGS2), or "(comm)" as ps prints
//   when the arguments cannot be read (a zombie, another user's process).
// Without root, the task info of another user's process is unreadable, so its
// rss and cpu are 0; the bridge only attributes its own user's processes.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"

foreign import ps_libsystem "system:System.framework"

Darwin_Mach_Timebase_Info :: struct {
	numer, denom: u32,
}

@(default_calling_convention = "c")
foreign ps_libsystem {
	mach_timebase_info :: proc(info: ^Darwin_Mach_Timebase_Info) -> i32 ---
	@(link_name = "sysctl")
	darwin_sysctl :: proc(name: [^]i32, namelen: u32, oldp: rawptr, oldlenp: ^uint, newp: rawptr, newlen: uint) -> i32 ---
}

DARWIN_PROC_PIDTASKINFO :: 4
DARWIN_CTL_KERN :: 1
DARWIN_KERN_ARGMAX :: 8
DARWIN_KERN_PROC :: 14
DARWIN_KERN_PROC_ALL :: 0
DARWIN_KERN_PROCARGS2 :: 49
// Bounds on what one listing allocates: the process table and the argument buffer.
DARWIN_PS_MAX_PROCS :: 1 << 17
DARWIN_PS_ARGS_MIN :: 4096
DARWIN_PS_ARGS_MAX :: 4 << 20

// The fields read from struct kinfo_proc (<sys/sysctl.h>, 648 bytes on 64-bit):
// kp_proc.p_starttime, p_stat, p_pid, p_comm and kp_eproc.e_ppid. Offsets were
// checked with offsetof against the macOS SDK.
Darwin_Kinfo_Proc :: struct {
	start_sec:  i64,
	start_usec: i32,
	_pad0:      [24]u8,
	stat:       i8,
	_pad1:      [3]u8,
	pid:        i32,
	_pad2:      [199]u8,
	comm:       [17]u8,
	_pad3:      [300]u8,
	ppid:       i32,
	_pad4:      [84]u8,
}
#assert(size_of(Darwin_Kinfo_Proc) == 648)
#assert(offset_of(Darwin_Kinfo_Proc, stat) == 36)
#assert(offset_of(Darwin_Kinfo_Proc, pid) == 40)
#assert(offset_of(Darwin_Kinfo_Proc, comm) == 243)
#assert(offset_of(Darwin_Kinfo_Proc, ppid) == 560)

// struct proc_taskinfo from <sys/proc_info.h> (PROC_PIDTASKINFO_SIZE == 96).
// total_user/total_system are in mach absolute time units.
Darwin_Proc_Task_Info :: struct {
	virtual_size, resident_size:      u64,
	total_user, total_system:         u64,
	threads_user, threads_system:     u64,
	policy, faults, pageins:          i32,
	cow_faults, messages_sent:        i32,
	messages_received, syscalls_mach: i32,
	syscalls_unix, csw, threadnum:    i32,
	numrunning, priority:             i32,
}
#assert(size_of(Darwin_Proc_Task_Info) == 96)

bridge_os_ps_darwin :: proc(cpu: Bridge_Ps_Cpu_Column, allocator := context.allocator) -> (output: string, ok: bool) {
	// Scratch lives on the heap, not the caller's (maybe arena) allocator, so a
	// periodic caller does not grow an arena by the argument buffer each call.
	scratch := runtime.heap_allocator()
	procs, procs_ok := darwin_ps_list(scratch)
	if !procs_ok do return "", false
	defer delete(procs, scratch)

	args_buf := make([]byte, darwin_ps_args_buffer_size(), scratch)
	defer delete(args_buf, scratch)
	args_b := strings.builder_make(scratch)
	defer strings.builder_destroy(&args_b)

	timebase: Darwin_Mach_Timebase_Info
	if mach_timebase_info(&timebase) != 0 || timebase.denom == 0 do timebase = {1, 1}
	now_us := time.to_unix_nanoseconds(time.now()) / 1000

	b := strings.builder_make(allocator)
	for &kp in procs {
		pid := kp.pid
		if pid <= 0 do continue // kernel_task: no caller attributes it
		zombie := kp.stat == DARWIN_SZOMB

		rss_kib: u64
		cpu_ns: f64
		task: Darwin_Proc_Task_Info
		if !zombie && proc_pidinfo(pid, DARWIN_PROC_PIDTASKINFO, 0, &task, size_of(task)) == size_of(task) {
			rss_kib = task.resident_size / 1024
			cpu_ns = f64(task.total_user + task.total_system) * f64(timebase.numer) / f64(timebase.denom)
		}

		cpu_text: string
		switch cpu {
		case .Cputime:
			cs := u64(cpu_ns / 10_000_000) // centiseconds
			cpu_text = fmt.tprintf("%d:%02d:%02d.%02d", cs / 360_000, (cs / 6000) % 60, (cs / 100) % 60, cs % 100)
		case .Percent:
			start_us := kp.start_sec * 1_000_000 + i64(kp.start_usec)
			wall_us := now_us - start_us
			pct := cpu_ns / 1000 / f64(wall_us) * 100 if kp.start_sec > 0 && wall_us > 0 else 0
			cpu_text = fmt.tprintf("%.1f", pct)
		}

		strings.builder_reset(&args_b)
		if zombie || !darwin_ps_read_args(pid, args_buf, &args_b) {
			strings.builder_reset(&args_b)
			darwin_ps_write_comm(&args_b, kp.comm[:])
		}
		fmt.sbprintf(&b, "%d %d %d %s %s\n", pid, kp.ppid, rss_kib, cpu_text, strings.to_string(args_b))
	}
	return strings.to_string(b), true
}

// darwin_ps_list reads the whole process table. It can grow between the sizing
// call and the read (ENOMEM), so that is retried with more room.
darwin_ps_list :: proc(allocator: runtime.Allocator) -> (procs: []Darwin_Kinfo_Proc, ok: bool) {
	mib := [3]i32{DARWIN_CTL_KERN, DARWIN_KERN_PROC, DARWIN_KERN_PROC_ALL}
	for _ in 0 ..< 4 {
		size: uint
		if darwin_sysctl(&mib[0], 3, nil, &size, nil, 0) != 0 || size == 0 do return nil, false
		capacity := min(int(size) / size_of(Darwin_Kinfo_Proc) + 64, DARWIN_PS_MAX_PROCS)
		buf := make([]Darwin_Kinfo_Proc, capacity, allocator)
		size = uint(capacity * size_of(Darwin_Kinfo_Proc))
		if darwin_sysctl(&mib[0], 3, raw_data(buf), &size, nil, 0) == 0 {
			return buf[:int(size) / size_of(Darwin_Kinfo_Proc)], true
		}
		delete(buf, allocator)
	}
	return nil, false
}

// darwin_ps_args_buffer_size is kern.argmax (the most KERN_PROCARGS2 returns),
// clamped.
@(private = "file")
darwin_ps_args_buffer_size :: proc() -> int {
	mib := [2]i32{DARWIN_CTL_KERN, DARWIN_KERN_ARGMAX}
	argmax: i32
	size := uint(size_of(argmax))
	if darwin_sysctl(&mib[0], 2, &argmax, &size, nil, 0) != 0 || argmax <= 0 do return 1 << 20
	return clamp(int(argmax), DARWIN_PS_ARGS_MIN, DARWIN_PS_ARGS_MAX)
}

// darwin_ps_read_args writes pid's argv, space-joined, to b. KERN_PROCARGS2 is
// argc (i32), the exec path, NUL padding, then argc NUL-terminated strings (and
// the environment, which is not read). False when unreadable or blank.
@(private = "file")
darwin_ps_read_args :: proc(pid: i32, buf: []byte, b: ^strings.Builder) -> bool {
	mib := [3]i32{DARWIN_CTL_KERN, DARWIN_KERN_PROCARGS2, pid}
	size := uint(len(buf))
	if darwin_sysctl(&mib[0], 3, raw_data(buf), &size, nil, 0) != 0 do return false
	data := buf[:min(int(size), len(buf))]
	if len(data) < 4 do return false
	argc := int(i32(u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16 | u32(data[3]) << 24))
	i := 4
	for i < len(data) && data[i] != 0 do i += 1 // exec path
	for i < len(data) && data[i] == 0 do i += 1 // padding
	visible := false
	for n := 0; n < argc && i < len(data); n += 1 {
		if n > 0 do strings.write_byte(b, ' ')
		for i < len(data) && data[i] != 0 {
			visible = visible || data[i] != ' '
			strings.write_byte(b, darwin_ps_printable(data[i]))
			i += 1
		}
		i += 1
	}
	return visible
}

// darwin_ps_write_comm writes "(comm)", as ps does without arguments.
@(private = "file")
darwin_ps_write_comm :: proc(b: ^strings.Builder, comm: []u8) {
	strings.write_byte(b, '(')
	n := 0
	for n < len(comm) && comm[n] != 0 {
		strings.write_byte(b, darwin_ps_printable(comm[n]))
		n += 1
	}
	if n == 0 do strings.write_byte(b, '?')
	strings.write_byte(b, ')')
}

// Control bytes would split or corrupt a row; ps shows them as '?' too.
@(private = "file")
darwin_ps_printable :: #force_inline proc(c: byte) -> byte {
	return '?' if c < 0x20 || c == 0x7f else c
}
