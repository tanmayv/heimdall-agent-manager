#+build !windows
package main

import "base:runtime"

import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

@(private = "file")
FRAMES_TEST_SESSION :: "fedcba9876543210fedcba9876543210"

// Pieces captured by the fake binary sender: frame_seq, index, count and bytes.
@(private = "file")
Frames_Test_Piece :: struct {seq: u64, index, count: u16, data: []byte}
// Thread-local: the unit tests below run in parallel.
@(private = "file", thread_local)
frames_test_pieces: [dynamic]Frames_Test_Piece
@(private = "file", thread_local)
frames_test_fail_after: int // Sends that succeed before one fails, when armed.
@(private = "file", thread_local)
frames_test_fail_armed: bool
@(private = "file", thread_local)
frames_test_session: string

@(private = "file")
frames_test_send :: proc(_: ^ws.Connection, frame: []byte) -> bool {
	if frames_test_fail_armed {
		if frames_test_fail_after == 0 do return false
		frames_test_fail_after -= 1
	}
	p, ok := contracts.browser_decode_frame_piece(frame)
	want := frames_test_session if frames_test_session != "" else FRAMES_TEST_SESSION
	if !ok || p.stream_id != want || p.mime != contracts.BROWSER_MIME_JPEG do return false
	append(&frames_test_pieces, Frames_Test_Piece{p.frame_seq, p.piece_index, p.piece_count,
		transmute([]byte)strings.clone(string(p.data), context.temp_allocator)})
	return true
}

@(private = "file")
frames_test_reset :: proc() {
	delete(frames_test_pieces)
	frames_test_pieces = nil
	frames_test_fail_after, frames_test_fail_armed = 0, false
}

@(private = "file")
frames_test_frame :: proc(size: int, fill: byte) -> []byte {
	data := make([]byte, size, runtime.heap_allocator())
	for &b in data do b = fill
	return data
}

@(private = "file")
frames_test_tick :: proc(base: time.Tick, ms: int) -> time.Tick {
	return time.tick_add(base, time.Duration(ms) * time.Millisecond)
}

@(test)
test_browser_pacer_waits_for_ack_and_spacing :: proc(t: ^testing.T) {
	defer frames_test_reset()
	p: Browser_Pacer
	defer browser_pacer_destroy(&p)
	t0 := time.tick_now()
	testing.expect(t, browser_pacer_offer(&p, frames_test_frame(10, 1), 7) == 7, "detached: offered frame is acked at once")
	browser_pacer_attach(&p, 0, 0)
	testing.expect_value(t, p.width, contracts.BROWSER_DEFAULT_WIDTH)
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 1), 1), 0)
	testing.expect(t, browser_pacer_ready(&p, t0), "first frame goes at once")
	testing.expect(t, !browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send), "one piece, nothing left")
	testing.expect_value(t, len(frames_test_pieces), 1)
	testing.expect_value(t, frames_test_pieces[0].seq, u64(1))
	testing.expect_value(t, p.sent_seq, i64(1))
	testing.expect_value(t, len(p.cdp_acks), 1) // Chromium frame 1 may be acked once taken.

	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 2), 2), 0)
	testing.expect(t, !browser_pacer_ready(&p, frames_test_tick(t0, 100)), "frame 1 is not acked yet")
	browser_pacer_ack(&p, 5) // Never sent: ignored.
	testing.expect_value(t, p.acked_seq, i64(0))
	browser_pacer_ack(&p, 1)
	testing.expect(t, !browser_pacer_ready(&p, frames_test_tick(t0, 20)), "acked, but within the minimum spacing")
	testing.expect(t, browser_pacer_ready(&p, frames_test_tick(t0, contracts.BROWSER_MIN_FRAME_INTERVAL_MS)), "acked and spaced")
	_ = browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, frames_test_tick(t0, 40), frames_test_send)
	testing.expect_value(t, len(frames_test_pieces), 2)
	testing.expect_value(t, frames_test_pieces[1].seq, u64(2))
	testing.expect_value(t, frames_test_pieces[1].data[0], byte(2))
	browser_pacer_ack(&p, 1) // Stale: ignored.
	testing.expect_value(t, p.acked_seq, i64(1))
	testing.expect(t, !browser_pacer_ready(&p, frames_test_tick(t0, 80)), "nothing pending")
	testing.expect_value(t, len(p.cdp_acks), 2)
	testing.expect(t, p.cdp_acks[0] == 1 && p.cdp_acks[1] == 2)
}

@(test)
test_browser_pacer_ack_timeout_and_fps_ceiling :: proc(t: ^testing.T) {
	defer frames_test_reset()
	p: Browser_Pacer
	defer browser_pacer_destroy(&p)
	browser_pacer_attach(&p, 0, 0)
	t0 := time.tick_now()
	// A viewer that acks every frame at once still gets at most BROWSER_MAX_FPS.
	sent := 0
	for ms in 0..<1000 {
		now := frames_test_tick(t0, ms)
		if p.pending == nil do _ = browser_pacer_offer(&p, frames_test_frame(10, 3), 0)
		if browser_pacer_ready(&p, now) {
			_ = browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, now, frames_test_send)
			browser_pacer_ack(&p, p.sent_seq)
			sent += 1
		}
	}
	testing.expectf(t, sent >= contracts.BROWSER_MAX_FPS - 1 && sent <= contracts.BROWSER_MAX_FPS + 1, "fps=%d", sent)

	// A lost ack holds the next frame back only until the ack timeout.
	last := p.last_sent
	_ = browser_pacer_offer(&p, frames_test_frame(10, 4), 0)
	_ = browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, time.tick_add(last, 50 * time.Millisecond), frames_test_send)
	unacked := p.sent_seq
	_ = browser_pacer_offer(&p, frames_test_frame(10, 5), 0)
	sent_at := p.last_sent
	testing.expect(t, !browser_pacer_ready(&p, time.tick_add(sent_at, BROWSER_ACK_TIMEOUT - time.Millisecond)))
	testing.expect(t, browser_pacer_ready(&p, time.tick_add(sent_at, BROWSER_ACK_TIMEOUT)))
	testing.expect_value(t, p.acked_seq, unacked)
	testing.expect_value(t, p.stats.ack_timeouts, u64(1))
}

@(test)
test_browser_pacer_keeps_newest_and_resets :: proc(t: ^testing.T) {
	defer frames_test_reset()
	p: Browser_Pacer
	defer browser_pacer_destroy(&p)
	browser_pacer_attach(&p, 3840, 10)
	testing.expect(t, p.width == contracts.BROWSER_MAX_WIDTH && p.height == contracts.BROWSER_MIN_FRAME_DIMENSION, "viewport clamped")
	generation := p.generation
	t0 := time.tick_now()
	// Frames that arrive faster than the viewer acks replace each other.
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 1), 11), 0)
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 2), 12), 11)
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 3), 0), 12) // A still has no Chromium frame.
	testing.expect_value(t, p.stats.replaced, u64(2))
	_ = browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send)
	testing.expect(t, len(frames_test_pieces) == 1 && frames_test_pieces[0].data[0] == 3, "only the newest frame is sent")
	testing.expect_value(t, len(p.cdp_acks), 0)

	// Oversize frames are dropped and their Chromium frame acked.
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(contracts.BROWSER_MAX_FRAME_BYTES + 1, 0), 13), 13)
	testing.expect_value(t, p.stats.oversize, u64(1))

	// Attach (a viewer reconnects) resets the window: frame 1 is outstanding.
	_ = browser_pacer_offer(&p, frames_test_frame(10, 4), 14)
	testing.expect(t, !browser_pacer_ready(&p, frames_test_tick(t0, 100)))
	browser_pacer_attach(&p, 800, 600)
	testing.expect(t, p.generation == generation + 1 && p.width == 800 && p.height == 600)
	testing.expect(t, browser_pacer_ready(&p, frames_test_tick(t0, 100)), "attach resets the in-flight window")

	// Detach stops frames, drops the waiting one and releases its Chromium frame.
	browser_pacer_detach(&p)
	testing.expect(t, !p.attached && p.pending == nil && p.generation == generation + 2)
	testing.expect(t, len(p.cdp_acks) == 1 && p.cdp_acks[0] == 14)
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_frame(10, 5), 15), 15)
	testing.expect(t, !browser_pacer_ready(&p, frames_test_tick(t0, 500)))
	browser_pacer_detach(&p) // Idempotent.
	testing.expect_value(t, p.generation, generation + 2)
}

@(test)
test_browser_pacer_splits_frames_into_pieces :: proc(t: ^testing.T) {
	defer frames_test_reset()
	p: Browser_Pacer
	defer browser_pacer_destroy(&p)
	browser_pacer_attach(&p, 0, 0)
	size :: contracts.STREAM_MAX_PIECE_BYTES
	frame := frames_test_frame(20 * size + 5, 0)
	for &b, i in frame do b = byte(i % 251)
	want := strings.clone(string(frame), context.temp_allocator)
	_ = browser_pacer_offer(&p, frame, 0)
	t0 := time.tick_now()
	testing.expect(t, browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send), "more pieces after one turn")
	testing.expect_value(t, len(frames_test_pieces), BROWSER_PIECES_PER_DRAIN)
	testing.expect(t, !browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send), "rest in the next turn")
	if !testing.expect_value(t, len(frames_test_pieces), 21) do return
	assembled := make([dynamic]byte, context.temp_allocator)
	for piece, i in frames_test_pieces {
		testing.expect(t, piece.seq == 1 && int(piece.index) == i && piece.count == 21)
		append(&assembled, ..piece.data)
	}
	testing.expect(t, string(assembled[:]) == want, "pieces reassemble the frame")

	// A failed send drops the rest of the frame; the ack timeout restarts the flow.
	frames_test_reset()
	frames_test_fail_after, frames_test_fail_armed = 2, true
	_ = browser_pacer_offer(&p, frames_test_frame(5 * size, 9), 0)
	now := time.tick_add(t0, BROWSER_ACK_TIMEOUT)
	testing.expect(t, !browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, now, frames_test_send))
	testing.expect(t, p.sending == nil && len(frames_test_pieces) == 2 && p.sent_seq == 2)
}

@(test)
test_browser_adaptive_quality :: proc(t: ^testing.T) {
	quality, w, h := browser_motion_params(1280, 800)
	testing.expect(t, quality == BROWSER_MOTION_QUALITY && quality < BROWSER_STILL_QUALITY)
	testing.expect(t, w == 960 && h == 600, "motion frames are scaled down")
	_, w, h = browser_motion_params(contracts.BROWSER_MIN_FRAME_DIMENSION, contracts.BROWSER_MIN_FRAME_DIMENSION)
	testing.expect(t, w == contracts.BROWSER_MIN_FRAME_DIMENSION && h == contracts.BROWSER_MIN_FRAME_DIMENSION)
	quality, w, h = browser_screencast_params(.Still, 1280, 800)
	testing.expect(t, quality == BROWSER_STILL_QUALITY && w == 1280 && h == 800, "the still is full size and quality")

	m: Browser_Motion
	t0 := time.tick_now()
	testing.expect_value(t, browser_motion_frame(&m, t0), Browser_Frame_Action.Drop) // No screencast.
	browser_motion_started(&m, .Motion)
	testing.expect_value(t, browser_motion_frame(&m, t0), Browser_Frame_Action.Drop) // Previous screencast's frame.
	testing.expect(t, !browser_still_due(m, time.tick_add(t0, 5 * time.Second)), "no frame yet")
	browser_motion_start_replied(&m)
	testing.expect_value(t, browser_motion_frame(&m, t0), Browser_Frame_Action.Send)
	testing.expect(t, !browser_still_due(m, time.tick_add(t0, BROWSER_SETTLE - time.Millisecond)), "still moving")
	testing.expect(t, browser_still_due(m, time.tick_add(t0, BROWSER_SETTLE)), "settled")

	// The still is the first frame of the full-quality screencast; the page
	// is then quiet, and no further still is due however long it stays so.
	t1 := time.tick_add(t0, BROWSER_SETTLE)
	browser_motion_started(&m, .Still)
	testing.expect_value(t, browser_motion_frame(&m, t1), Browser_Frame_Action.Drop) // A late motion frame.
	browser_motion_start_replied(&m)
	testing.expect_value(t, browser_motion_frame(&m, time.tick_add(t1, 20 * time.Millisecond)), Browser_Frame_Action.Send)
	testing.expect(t, !browser_still_due(m, time.tick_add(t1, 10 * time.Second)), "a settled page stays settled")

	// Any later frame is a real change, even one that keeps the scroll
	// position (a checkbox clicked right after the still): it is sent at once
	// and motion resumes, so a new still follows once the page settles.
	t2 := time.tick_add(t1, 100 * time.Millisecond)
	testing.expect_value(t, browser_motion_frame(&m, t2), Browser_Frame_Action.Send_Then_Motion)
	browser_motion_started(&m, .Motion)
	browser_motion_start_replied(&m)
	testing.expect_value(t, browser_motion_frame(&m, time.tick_add(t2, 10 * time.Millisecond)), Browser_Frame_Action.Send)
	testing.expect(t, browser_still_due(m, time.tick_add(t2, 10 * time.Millisecond + BROWSER_SETTLE)), "a new still after the change")

	browser_motion_started(&m, .Off)
	testing.expect_value(t, browser_motion_frame(&m, t2), Browser_Frame_Action.Drop)
	testing.expect(t, !browser_still_due(m, time.tick_add(t2, 10 * time.Second)), "no still while detached")
}

// Receive/drain share package globals, so test_browser_hub_receive_routes_and_drains
// runs this after its own checks instead of a separate (parallel) test.
browser_frames_test_hub_pacing :: proc(t: ^testing.T) {
	defer frames_test_reset()
	s := new(Browser_Session, runtime.heap_allocator())
	s.id = strings.clone(FRAMES_TEST_SESSION, runtime.heap_allocator())
	s.owner = strings.clone("owner_1", runtime.heap_allocator())
	s.state.session_id = s.id
	s.opened = true
	sync.mutex_lock(&browser_mu)
	slot := -1
	for existing, i in browser_sessions {
		if existing == nil { slot = i; break }
	}
	if slot >= 0 do browser_sessions[slot] = s
	sync.mutex_unlock(&browser_mu)
	if !testing.expect(t, slot >= 0, "free session slot") { browser_session_free(s); return }
	defer {
		sync.mutex_lock(&browser_mu)
		browser_sessions[slot] = nil
		sync.mutex_unlock(&browser_mu)
		browser_session_free(s)
	}
	attach := `{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"fedcba9876543210fedcba9876543210","max_width":640,"max_height":480}}`
	ack := `{"type":"browser_frame_ack","protocol_version":1,"payload":{"session_id":"fedcba9876543210fedcba9876543210","frame_seq":1}}`
	detach := `{"type":"browser_detach","protocol_version":1,"payload":{"session_id":"fedcba9876543210fedcba9876543210"}}`
	testing.expect(t, browser_hub_receive(attach))
	testing.expect(t, s.pacer.attached && s.pacer.width == 640 && s.pacer.height == 480)

	t0 := time.tick_now()
	sync.mutex_lock(&browser_mu)
	_ = browser_pacer_offer(&s.pacer, frames_test_frame(100, 1), 1)
	sync.mutex_unlock(&browser_mu)
	browser_hub_drain(nil, browser_frames_test_ignore, frames_test_send, t0)
	testing.expect_value(t, len(frames_test_pieces), 1)
	sync.mutex_lock(&browser_mu)
	_ = browser_pacer_offer(&s.pacer, frames_test_frame(100, 2), 2)
	sync.mutex_unlock(&browser_mu)
	browser_hub_drain(nil, browser_frames_test_ignore, frames_test_send, frames_test_tick(t0, 50))
	testing.expect_value(t, len(frames_test_pieces), 1) // Waits for the viewer's ack.
	testing.expect(t, browser_hub_receive(ack))
	browser_hub_drain(nil, browser_frames_test_ignore, frames_test_send, frames_test_tick(t0, 60))
	testing.expect_value(t, len(frames_test_pieces), 2)

	testing.expect(t, browser_hub_receive(detach))
	testing.expect(t, !s.pacer.attached)
	browser_connection(true)
	testing.expect(t, browser_hub_receive(attach))
	browser_connection(false) // The Hub went away: no viewers.
	testing.expect(t, !s.pacer.attached)
	s.announce_pending, s.state_dirty = false, false
}

@(private = "file")
browser_frames_test_ignore :: proc(_: ^ws.Connection, _: contracts.Browser_Message) -> bool { return true }

// ---- Real Chromium (opt-in, run from test_browser_session_real_chromium) --

// Width and height from a JPEG's start-of-frame marker.
@(private = "file")
frames_test_jpeg_size :: proc(data: []byte) -> (width, height: int) {
	i := 2
	for i + 9 < len(data) {
		if data[i] != 0xff { i += 1; continue }
		marker := data[i + 1]
		if marker == 0xc0 || marker == 0xc1 || marker == 0xc2 {
			return int(data[i + 7]) << 8 | int(data[i + 8]), int(data[i + 5]) << 8 | int(data[i + 6])
		}
		if marker == 0xd8 || marker == 0x01 || marker >= 0xd0 && marker <= 0xd7 || marker == 0xff { i += 1; continue }
		i += 2 + (int(data[i + 2]) << 8 | int(data[i + 3]))
	}
	return 0, 0
}

Frames_Test_Frame :: struct {seq: u64, width, height: int, at: time.Tick}

// Drives the pacer as the hub loop and a viewer would (send, then ack each
// whole frame) for duration; returns the frames received.
@(private = "file")
frames_test_view :: proc(s: ^Browser_Session, duration: time.Duration) -> []Frames_Test_Frame {
	frames := make([dynamic]Frames_Test_Frame, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < duration {
		sync.mutex_lock(&browser_mu)
		_ = browser_pacer_send(&s.pacer, s.id, nil, time.tick_now(), frames_test_send)
		sync.mutex_unlock(&browser_mu)
		if n := len(frames_test_pieces); n > 0 && frames_test_pieces[n - 1].index + 1 == frames_test_pieces[n - 1].count {
			jpeg := make([dynamic]byte, context.temp_allocator)
			for piece in frames_test_pieces do append(&jpeg, ..piece.data)
			w, h := frames_test_jpeg_size(jpeg[:])
			seq := frames_test_pieces[n - 1].seq
			append(&frames, Frames_Test_Frame{seq, w, h, time.tick_now()})
			clear(&frames_test_pieces)
			sync.mutex_lock(&browser_mu)
			browser_pacer_ack(&s.pacer, i64(seq))
			sync.mutex_unlock(&browser_mu)
		}
		time.sleep(2 * time.Millisecond)
	}
	return frames[:]
}

// With the session showing a static page: motion frames come reduced, a
// full-size still follows once the page settles, an animated page streams at
// well over the old fixed 8 fps, and detach stops frames.
browser_frames_test_real_chromium :: proc(t: ^testing.T, s: ^Browser_Session, animated_url, repaint_url: string) {
	defer frames_test_reset()
	frames_test_session = s.id
	defer frames_test_session = ""
	sync.mutex_lock(&browser_mu)
	browser_pacer_attach(&s.pacer, 640, 480)
	sync.mutex_unlock(&browser_mu)
	frames := frames_test_view(s, 3 * time.Second)
	_, motion_w, motion_h := browser_motion_params(640, 480)
	saw_motion, saw_still := false, false
	for f in frames {
		testing.expectf(t, f.width > 0 && f.width <= 640 && f.height <= 480, "frame %d is %dx%d", f.seq, f.width, f.height)
		if f.width > 0 && f.width <= motion_w && f.height <= motion_h do saw_motion = true
		if f.width > motion_w do saw_still = true
	}
	testing.expectf(t, saw_motion, "reduced motion frame among %v", frames)
	testing.expectf(t, saw_still, "full-size still after settling among %v", frames)
	// The page settles: one motion frame, the still, at most one stray frame;
	// never a loop of stills.
	testing.expectf(t, len(frames) <= 3, "static page settles, got %d frames: %v", len(frames), frames)
	if len(frames) > 0 do testing.expectf(t, frames[len(frames) - 1].width > motion_w, "the still stays the last frame: %v", frames)
	for f in frames do log.infof("static page frame %d: %dx%d", f.seq, f.width, f.height)

	// A repaint that keeps the view, soon after the page settled, is motion:
	// the viewer gets it and then a new still, never staying on the old still.
	sync.mutex_lock(&browser_mu)
	append(&s.commands, Browser_Command{strings.clone("repaint", runtime.heap_allocator()), "navigate", strings.clone(repaint_url, runtime.heap_allocator())})
	sync.mutex_unlock(&browser_mu)
	frames = frames_test_view(s, 3 * time.Second)
	stills, motion_after_still := 0, false
	for f in frames {
		if f.width > motion_w {
			stills += 1
		} else if stills > 0 {
			motion_after_still = true
		}
		log.infof("repainting page frame %d: %dx%d", f.seq, f.width, f.height)
	}
	testing.expectf(t, stills >= 2 && motion_after_still, "a motion frame and a new still after the repaint: %v", frames)
	if len(frames) > 0 do testing.expectf(t, frames[len(frames) - 1].width > motion_w, "the page settles on a still: %v", frames)
	testing.expectf(t, len(frames) <= 8, "the repainting page settles, got %d frames: %v", len(frames), frames)

	sync.mutex_lock(&browser_mu)
	append(&s.commands, Browser_Command{strings.clone("anim", runtime.heap_allocator()), "navigate", strings.clone(animated_url, runtime.heap_allocator())})
	sync.mutex_unlock(&browser_mu)
	_ = frames_test_view(s, 1 * time.Second) // Load and start animating.
	frames = frames_test_view(s, 2 * time.Second)
	fps := f64(len(frames)) / 2
	log.infof("animated page: %d frames in 2 s (%.1f fps)", len(frames), fps)
	testing.expectf(t, fps > f64(contracts.STREAM_MAX_FPS) && fps <= f64(contracts.BROWSER_MAX_FPS) + 1, "animated page streams at %.1f fps", fps)
	for i in 1..<len(frames) {
		gap := time.tick_diff(frames[i - 1].at, frames[i].at)
		// Allow for timer granularity in this polling loop.
		testing.expectf(t, gap >= time.Duration(contracts.BROWSER_MIN_FRAME_INTERVAL_MS - 3) * time.Millisecond, "frames %d apart", gap)
	}

	sync.mutex_lock(&browser_mu)
	browser_pacer_detach(&s.pacer)
	sync.mutex_unlock(&browser_mu)
	time.sleep(100 * time.Millisecond)
	frames = frames_test_view(s, 500 * time.Millisecond)
	testing.expectf(t, len(frames) == 0, "no frames after detach, got %d", len(frames))
}

@(private = "file")
frames_test_base64 :: proc(s: string) -> []byte {
	data := make([]byte, len(s), runtime.heap_allocator())
	copy(data, s)
	return data
}

// Chromium frames stay base64 until sent: a replaced frame is never decoded,
// the sent one arrives decoded, and an undecodable one is dropped (its
// Chromium frame acked) without using a frame_seq.
@(test)
test_browser_pacer_decodes_base64_frames_when_sent :: proc(t: ^testing.T) {
	defer frames_test_reset()
	p: Browser_Pacer
	defer browser_pacer_destroy(&p)
	browser_pacer_attach(&p, 0, 0)
	t0 := time.tick_now()
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_base64("not base64 !!"), 21, is_base64 = true), 0)
	testing.expect(t, p.pending_base64)
	testing.expect(t, !browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send))
	testing.expect(t, p.sent_seq == 0 && p.pending == nil && len(frames_test_pieces) == 0, "undecodable frame dropped")
	testing.expect(t, len(p.cdp_acks) == 1 && p.cdp_acks[0] == 21)

	testing.expect_value(t, browser_pacer_offer(&p, frames_test_base64("b2xk"), 22, is_base64 = true), 0) // "old"
	testing.expect_value(t, browser_pacer_offer(&p, frames_test_base64("anBlZw=="), 23, is_base64 = true), 22) // "jpeg"
	_ = browser_pacer_send(&p, FRAMES_TEST_SESSION, nil, t0, frames_test_send)
	testing.expect(t, len(frames_test_pieces) == 1 && string(frames_test_pieces[0].data) == "jpeg" && p.sent_seq == 1, "newest frame sent decoded")

	// The size cap applies to the decoded size.
	big := make([]byte, (contracts.BROWSER_MAX_FRAME_BYTES / 3 + 1) * 4, runtime.heap_allocator())
	for &b in big do b = 'A'
	testing.expect_value(t, browser_pacer_offer(&p, big, 24, is_base64 = true), 24)
	testing.expect_value(t, p.stats.oversize, u64(1))
}

// For other real-Chromium tests (browser_agent_test.odin): watches session s
// as a viewer for duration and returns the frames received.
browser_frames_test_watch :: proc(s: ^Browser_Session, duration: time.Duration) -> []Frames_Test_Frame {
	frames_test_session = s.id
	defer frames_test_session = ""
	defer frames_test_reset()
	return frames_test_view(s, duration)
}
