#+build !windows
package main

import "core:testing"

@(test)
pty_host_encode_set_deadline_shape :: proc(t: ^testing.T) {
	// SetDeadline "a" pid 258 120s: tag(0x3C) + len(1)+"a" + i32 258 + u64 120
	msg := pty_host_encode_set_deadline("a", 258, 120)
	defer delete(msg)
	pl := pty_host_test_reframe(t, msg)
	want := []byte{PTY_HOST_T_SET_DEADLINE, 0, 0, 0, 1, 'a', 0, 0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 120}
	testing.expect_value(t, len(pl), len(want))
	for i in 0..<min(len(pl), len(want)) do testing.expect_value(t, pl[i], want[i])
}

@(test)
pty_host_decode_deadline_set :: proc(t: ^testing.T) {
	p := make([dynamic]byte); defer delete(p)
	append(&p, PTY_HOST_T_DEADLINE_SET)
	pty_host_put_str(&p, "inst_old")
	pty_host_put_i32(&p, 4242)
	pty_host_put_u64(&p, 1_800_000_000_123)
	r, ok := pty_host_decode_reply(p[:])
	defer pty_host_reply_delete(r)
	testing.expect(t, ok, "decode DeadlineSet")
	testing.expect_value(t, r.kind, Pty_Host_Reply_Kind.Deadline_Set)
	testing.expect_value(t, r.instance, "inst_old")
	testing.expect_value(t, r.pid, i32(4242))
	testing.expect_value(t, r.deadline_unix_ms, u64(1_800_000_000_123))
	testing.expect(t, !pty_host_reply_is_async(r.kind), "DeadlineSet is a control reply")
	// A frame cut before the deadline is refused.
	_, short_ok := pty_host_decode_reply(p[:len(p)-3])
	testing.expect(t, !short_ok, "truncated DeadlineSet must not decode")
}

@(test)
bridge_pty_host_set_deadline_without_daemon :: proc(t: ^testing.T) {
	// No live child to fence against: refused without any request.
	_, refused := bridge_pty_host_set_deadline("unix:/nonexistent/ham-pty-host.sock", "inst_x", 0, 120)
	testing.expect_value(t, refused, Pty_Host_Deadline_Result.Refused)
	// No reply (unreachable or an older daemon): the caller keeps its own timer.
	_, unsupported := bridge_pty_host_set_deadline("unix:/nonexistent/ham-pty-host.sock", "inst_x", 4242, 120)
	testing.expect_value(t, unsupported, Pty_Host_Deadline_Result.Unsupported)
}
