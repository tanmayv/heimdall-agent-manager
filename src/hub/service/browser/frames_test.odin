package browser

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"

@(private = "file")
TEST_SESSION :: "0123456789abcdef0123456789abcdef"

@(private = "file")
piece :: proc(seq: u64, index, count: u16, data: string) -> contracts.Stream_Piece {
	return {TEST_SESSION, seq, index, count, contracts.BROWSER_MIME_JPEG, transmute([]byte)data}
}

@(private = "file")
next_data :: proc(r: ^Relay, viewer: string) -> (seq: i64, data: string, ok: bool) {
	frame: Frame
	frame, ok = viewer_next(r, viewer)
	if !ok do return
	defer delete(frame.data)
	return frame.seq, strings.clone(string(frame.data), context.temp_allocator), true
}

@(test)
test_browser_relay_binds_sessions_to_bridge_connection :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	testing.expect(t, announce(&reg, TEST_SESSION, "alice", "brg_a", 1))
	testing.expect(t, announce(&reg, TEST_SESSION, "alice", "brg_a", 1), "re-announce is idempotent")
	testing.expect(t, !announce(&reg, TEST_SESSION, "bob", "brg_a", 1), "another owner")
	testing.expect(t, !announce(&reg, TEST_SESSION, "alice", "brg_b", 1), "another bridge")
	testing.expect(t, !announce(&reg, "not-a-session", "alice", "brg_a", 1))
	testing.expect(t, lookup_bridge(&reg, TEST_SESSION, "brg_a", 1) != nil)
	testing.expect(t, lookup_bridge(&reg, TEST_SESSION, "brg_a", 2) == nil, "stale generation")
	testing.expect(t, lookup_owner(&reg, TEST_SESSION, "alice") != nil)
	testing.expect(t, lookup_owner(&reg, TEST_SESSION, "bob") == nil)

	// Reconnect rebinds and drops a half-assembled frame.
	r := lookup_bridge(&reg, TEST_SESSION, "brg_a", 1)
	testing.expect(t, viewer_join(r, "v1", 0, 0))
	_ = accept_piece(r, piece(1, 0, 2, "half"))
	testing.expect(t, announce(&reg, TEST_SESSION, "alice", "brg_a", 2))
	testing.expect(t, len(r.partial) == 0 && len(r.viewers) == 1, "viewers survive a rebind")
	testing.expect(t, lookup_bridge(&reg, TEST_SESSION, "brg_a", 2) == r)

	// Per-bridge session limit.
	ids := [?]string{
		"10000000000000000000000000000000", "20000000000000000000000000000000", "30000000000000000000000000000000",
		"40000000000000000000000000000000", "50000000000000000000000000000000", "60000000000000000000000000000000",
		"70000000000000000000000000000000", "80000000000000000000000000000000",
	}
	for id, i in ids {
		testing.expectf(t, announce(&reg, id, "alice", "brg_a", 2) == (i < contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE - 1), "session %d", i)
	}
	testing.expect(t, announce(&reg, ids[7], "alice", "brg_b", 1), "the limit is per bridge")

	prune_bridge(&reg, "brg_a", 1) // Old generation: nothing bound to it any more.
	testing.expect(t, lookup_owner(&reg, TEST_SESSION, "alice") != nil)
	prune_bridge(&reg, "brg_a", 2)
	testing.expect(t, lookup_owner(&reg, TEST_SESSION, "alice") == nil)
	testing.expect_value(t, len(reg.relays), 1)
	remove(&reg, ids[7])
	testing.expect_value(t, len(reg.relays), 0)
}

@(test)
test_browser_relay_fans_out_with_bounded_drop_oldest_queues :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	testing.expect(t, announce(&reg, TEST_SESSION, "alice", "brg_a", 1))
	r := reg.relays[TEST_SESSION]
	// No viewers: the frame is dropped and acked on their behalf.
	testing.expect_value(t, accept_piece(r, piece(1, 0, 1, "one")), i64(1))
	testing.expect(t, viewer_join(r, "fast", 390, 844))
	testing.expect(t, viewer_join(r, "slow", 0, 0))
	testing.expect(t, !viewer_join(r, "fast", 0, 0), "duplicate viewer")
	attach := attach_message(r)
	testing.expect(t, attach.max_width == contracts.BROWSER_DEFAULT_WIDTH && attach.max_height == 844, "largest need per axis")

	testing.expect_value(t, accept_piece(r, piece(2, 0, 2, "tw")), i64(0))
	testing.expect_value(t, accept_piece(r, piece(2, 1, 2, "o")), i64(0))
	seq, data, ok := next_data(r, "fast")
	testing.expect(t, ok && seq == 2 && data == "two")
	testing.expect_value(t, viewer_ack(r, "fast", 2), i64(2))

	// The slow viewer never drains: its queue stays at VIEWER_QUEUE_FRAMES,
	// holding the newest frames.
	for s in 3..=6 {
		_ = accept_piece(r, piece(u64(s), 0, 1, "f"))
		_, _, _ = next_data(r, "fast")
		testing.expect_value(t, viewer_ack(r, "fast", i64(s)), i64(s))
	}
	_, slow := viewer_find_for_test(r, "slow")
	testing.expect(t, slow.count == VIEWER_QUEUE_FRAMES && slow.dropped == 3, "bounded, oldest dropped")
	seq, _, _ = next_data(r, "slow")
	testing.expect_value(t, seq, i64(5))
	// A late ack from the slow viewer does not move the bridge backwards.
	testing.expect_value(t, viewer_ack(r, "slow", 5), i64(0))
	testing.expect_value(t, viewer_ack(r, "slow", 7), i64(0)) // Never given to it.
	testing.expect_value(t, viewer_ack(r, "ghost", 6), i64(0))
	seq, _, _ = next_data(r, "slow")
	testing.expect_value(t, seq, i64(6))
	_, _, ok = next_data(r, "slow")
	testing.expect(t, !ok, "drained")

	found, last := viewer_leave(r, "fast")
	testing.expect(t, found && !last)
	found, last = viewer_leave(r, "slow")
	testing.expect(t, found && last)
	found, _ = viewer_leave(r, "slow")
	testing.expect(t, !found)
	for i in 0..<MAX_VIEWERS_PER_SESSION do testing.expect(t, viewer_join(r, strings.concatenate({"v", strings.repeat("x", i + 1, context.temp_allocator)}, context.temp_allocator), 0, 0))
	testing.expect(t, !viewer_join(r, "one-too-many", 0, 0))
}

@(test)
test_browser_relay_acks_frames_it_discards :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	testing.expect(t, announce(&reg, TEST_SESSION, "alice", "brg_a", 1))
	r := reg.relays[TEST_SESSION]
	testing.expect(t, viewer_join(r, "v", 0, 0))
	// A missing piece: the frame is dropped, and acked so the bridge moves on.
	testing.expect_value(t, accept_piece(r, piece(1, 0, 3, "a")), i64(0))
	testing.expect_value(t, accept_piece(r, piece(1, 2, 3, "c")), i64(1))
	testing.expect_value(t, accept_piece(r, piece(1, 1, 3, "b")), i64(0)) // Already acked.
	// A piece without its start, then a wrong MIME type.
	testing.expect_value(t, accept_piece(r, piece(2, 1, 2, "x")), i64(2))
	odd := piece(3, 0, 1, "x")
	odd.mime = "image/png"
	testing.expect_value(t, accept_piece(r, odd), i64(3))
	// Oversize: no per-second cap, but one frame is bounded.
	big := strings.repeat("z", contracts.STREAM_MAX_PIECE_BYTES, context.temp_allocator)
	count := contracts.BROWSER_MAX_FRAME_BYTES / contracts.STREAM_MAX_PIECE_BYTES + 2
	discarded := i64(0)
	for i in 0..<count {
		if ack := accept_piece(r, piece(4, u16(i), u16(count), big)); ack != 0 do discarded = ack
	}
	testing.expect_value(t, discarded, i64(4))
	_, _, ok := next_data(r, "v")
	testing.expect(t, !ok, "nothing delivered")
	// A whole large frame (under the cap) arrives; far above the old 1 MB/s.
	count = contracts.BROWSER_MAX_FRAME_BYTES / contracts.STREAM_MAX_PIECE_BYTES
	for i in 0..<count do testing.expect_value(t, accept_piece(r, piece(5, u16(i), u16(count), big)), i64(0))
	for i in 0..<count do _ = accept_piece(r, piece(6, u16(i), u16(count), big))
	seq, data, delivered := next_data(r, "v")
	testing.expect(t, delivered && seq == 5 && len(data) == count * contracts.STREAM_MAX_PIECE_BYTES)
	testing.expect_value(t, viewer_ack(r, "v", 6), i64(6))
	testing.expect_value(t, r.frames, u64(2))
}

@(private = "file")
viewer_find_for_test :: proc(r: ^Relay, id: string) -> (int, ^Viewer) {
	for v, i in r.viewers do if v.id == id do return i, v
	return -1, nil
}
