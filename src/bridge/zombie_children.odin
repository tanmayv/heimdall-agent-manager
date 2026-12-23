package main

// Zombie-child guardrail (REQ-ZL-2, RCA art_18f3d292fcf28752 §8).
//
// Every stats tick counts the bridge process's own unreaped (zombie) children
// and reports the count as the resource.zombie_children telemetry gauge. Above
// BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD it also logs a rate-limited
// zombie_children_high warning, so a new leak (a child the bridge starts and
// never waits for, like the /bin/ps one of v0.5.163) shows up in hours, not
// when the process table is full.
//
// This only LOOKS. It never reaps: no waitpid(-1, ...) and no wait on any pid
// the bridge did not start itself, because that would steal the exit status a
// pending core:os process_wait (or another owner) expects. It forks nothing.
//
// Darwin: proc_listchildpids, then each child's sysctl KERN_PROC_PID status
// SZOMB (zombie_children_darwin.odin; PROC_PIDTBSDINFO is ESRCH for a zombie).
// Linux: /proc/self/task/*/children, then each
// /proc/<pid>/stat state Z with ppid == self (zombie_children_linux.odin).
// Elsewhere (Windows) there are no zombies to count: no sample, no row.

import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

// More zombie children than this at one sample is a leak, not a child caught
// between exit and its wait.
BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD :: 16
// At most one warning per interval, however long the leak lasts.
BRIDGE_ZOMBIE_CHILDREN_WARN_INTERVAL :: 30 * time.Minute
// Children named (pid and command) in the local warning line.
BRIDGE_ZOMBIE_CHILDREN_DETAIL_MAX :: 8
// Bounds the child list one sample reads.
BRIDGE_ZOMBIE_CHILDREN_LIST_MAX :: 1 << 16

Zombie_Child :: struct {
	pid:  i32,
	comm: [16]u8, // NUL-padded short command name
}

Zombie_Children :: struct {
	count:      int,
	sample:     [BRIDGE_ZOMBIE_CHILDREN_DETAIL_MAX]Zombie_Child,
	sample_len: int,
}

// zombie_children_note counts one zombie and keeps the first few for the warning.
zombie_children_note :: proc(z: ^Zombie_Children, pid: i32, comm: []u8) {
	z.count += 1
	if z.sample_len >= len(z.sample) do return
	c := &z.sample[z.sample_len]
	c.pid = pid
	n := 0
	for n < len(comm) && n < len(c.comm) && comm[n] != 0 {
		c.comm[n] = comm[n]
		n += 1
	}
	z.sample_len += 1
}

// bridge_zombie_children_count counts the calling process's zombie children.
// ok is false where the platform has none to count or the listing failed.
bridge_zombie_children_count :: proc(allocator := context.allocator) -> (z: Zombie_Children, ok: bool) {
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		return bridge_zombie_children_os(i32(os.get_pid()), allocator)
	} else {
		return {}, false
	}
}

Zombie_Warn_Limiter :: struct {
	mu:      sync.Mutex,
	warned:  bool,
	last_ns: i64, // monotonic tick of the last warning
}

bridge_zombie_warn_limiter: Zombie_Warn_Limiter

// zombie_children_warn_due reports whether a sample of `count` zombies should be
// warned about now, and if so records the warning.
zombie_children_warn_due :: proc(l: ^Zombie_Warn_Limiter, count: int, now_ns: i64) -> bool {
	if count <= BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD do return false
	sync.mutex_lock(&l.mu)
	defer sync.mutex_unlock(&l.mu)
	if l.warned && now_ns - l.last_ns < i64(BRIDGE_ZOMBIE_CHILDREN_WARN_INTERVAL) do return false
	l.warned = true
	l.last_ns = now_ns
	return true
}

// bridge_zombie_children_check logs zombie_children_high when the sample is over
// the threshold and the limiter allows it. The wire carries only the count; the
// pids and commands go to the local stderr line. True when it warned. A nil
// limiter is the process-wide one.
bridge_zombie_children_check :: proc(z: Zombie_Children, now_ns: i64, limiter: ^Zombie_Warn_Limiter = nil) -> bool {
	l := limiter if limiter != nil else &bridge_zombie_warn_limiter
	if !zombie_children_warn_due(l, z.count, now_ns) do return false
	detail := zombie_children_detail(z, context.temp_allocator)
	blog_emit_with_local_detail(.Warn, .zombie_children_high, {blog_int(.zombies, i64(z.count))}, detail)
	return true
}

// zombie_children_detail renders "children=123(ps),456(ps) +N more".
zombie_children_detail :: proc(z: Zombie_Children, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "children=")
	buf: [16]byte
	for i in 0 ..< z.sample_len {
		c := z.sample[i]
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, strconv.write_int(buf[:], i64(c.pid), 10))
		strings.write_byte(&b, '(')
		for ch in c.comm {
			if ch == 0 do break
			strings.write_byte(&b, '?' if ch < 0x20 || ch == 0x7f else ch)
		}
		strings.write_byte(&b, ')')
	}
	if more := z.count - z.sample_len; more > 0 {
		strings.write_string(&b, " +")
		strings.write_string(&b, strconv.write_int(buf[:], i64(more), 10))
		strings.write_string(&b, " more")
	}
	return strings.to_string(b)
}
