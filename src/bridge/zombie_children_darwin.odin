#+build darwin
package main

// Darwin zombie-child count (zombie_children.odin). proc_listchildpids lists the
// children of a pid, zombies included, and returns how many it wrote. Each
// child's status, parent and command come from sysctl KERN_PROC_PID (the
// kinfo_proc layout os_ps_darwin.odin reads for the whole table).
// proc_pidinfo(PROC_PIDTBSDINFO), which caller_identity_darwin.odin uses, cannot
// do this: it fails with ESRCH for a zombie (checked on macOS 27). A child is
// always readable by its parent, so no privilege is needed. Nothing is forked.

import "base:runtime"

foreign import zombie_libproc "system:System.framework"

@(default_calling_convention = "c")
foreign zombie_libproc {
	proc_listchildpids :: proc(ppid: i32, buffer: rawptr, buffersize: i32) -> i32 ---
}

DARWIN_KERN_PROC_PID :: 1

bridge_zombie_children_os :: proc(self_pid: i32, allocator: runtime.Allocator) -> (z: Zombie_Children, ok: bool) {
	// A full buffer may have been cut short, so it is retried larger, up to the bound.
	capacity := 256
	for {
		pids := make([]i32, capacity, allocator)
		defer delete(pids, allocator)
		n := int(proc_listchildpids(self_pid, raw_data(pids), i32(len(pids) * size_of(i32))))
		if n < 0 do return {}, false
		if n >= capacity && capacity < BRIDGE_ZOMBIE_CHILDREN_LIST_MAX {
			capacity = min(capacity * 4, BRIDGE_ZOMBIE_CHILDREN_LIST_MAX)
			continue
		}
		for pid in pids[:min(n, capacity)] {
			if pid <= 0 do continue
			kp, kp_ok := darwin_zombie_kinfo(pid)
			// The pid may have been reaped (and reused) since the listing.
			if !kp_ok || kp.pid != pid || kp.ppid != self_pid || kp.stat != DARWIN_SZOMB do continue
			zombie_children_note(&z, pid, kp.comm[:])
		}
		return z, true
	}
}

// darwin_zombie_kinfo reads one process's kinfo_proc; ok is false once it is gone.
@(private = "file")
darwin_zombie_kinfo :: proc(pid: i32) -> (kp: Darwin_Kinfo_Proc, ok: bool) {
	mib := [4]i32{DARWIN_CTL_KERN, DARWIN_KERN_PROC, DARWIN_KERN_PROC_PID, pid}
	size := uint(size_of(kp))
	if darwin_sysctl(&mib[0], 4, &kp, &size, nil, 0) != 0 || size != size_of(kp) do return {}, false
	return kp, true
}
