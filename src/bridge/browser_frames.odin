package main

import "base:runtime"

import "core:encoding/base64"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// Shared-browser frames: an ack-paced screencast per browser session.
//
// The session worker runs Page.startScreencast while the Hub reports viewers
// (browser_attach) and hands each JPEG to the session's pacer, which keeps
// only the newest one. The hub loop sends a frame when the previous one has
// been acknowledged (browser_frame_ack) and at least
// BROWSER_MIN_FRAME_INTERVAL_MS have passed, so a fast viewer sees up to
// BROWSER_MAX_FPS and a slow one simply gets fewer frames. While the page
// moves, frames use a reduced size and quality; once no new frame has arrived
// for BROWSER_SETTLE the worker restarts the screencast at full quality for
// one still frame.

// A lost ack must not stall the session for good: after this long the
// outstanding frame counts as dropped.
BROWSER_ACK_TIMEOUT :: 1 * time.Second
// No new screencast frame for this long means the page has settled.
BROWSER_SETTLE :: 300 * time.Millisecond
BROWSER_MOTION_QUALITY :: 55
BROWSER_MOTION_SCALE_PERCENT :: 75
BROWSER_STILL_QUALITY :: 85
// Pieces sent per hub-loop turn, so a large frame does not hold up other traffic.
BROWSER_PIECES_PER_DRAIN :: 16

// Per-session frame state, guarded by browser_mu. Buffers are heap-owned.
Browser_Pacer :: struct {
	attached: bool,
	width, height: int, // Frame size limit from the viewers' viewport.
	generation: int, // Changes on attach/detach; the worker restarts the screencast.
	sent_seq, acked_seq: i64,
	last_sent: time.Tick,
	pending: []byte, // Newest frame not yet sent.
	pending_base64: bool, // pending is still base64 (decoded only when sent).
	pending_cdp: int, // Chromium frame to ack once pending is sent or dropped; 0 for a still.
	sending: []byte, // Frame being split into pieces.
	sending_seq: i64,
	piece: int,
	cdp_acks: [dynamic]int, // Chromium frames the worker still has to ack.
	stats: Browser_Frame_Stats,
}

Browser_Frame_Stats :: struct {
	offered, replaced, sent, ack_timeouts, oversize: u64,
}

@(private = "file")
browser_pacer_queue_cdp_ack :: proc(p: ^Browser_Pacer, cdp: int) {
	if cdp <= 0 do return
	if p.cdp_acks.allocator.procedure == nil do p.cdp_acks = make([dynamic]int, runtime.heap_allocator())
	append(&p.cdp_acks, cdp)
}

@(private = "file")
browser_pacer_drop_frames :: proc(p: ^Browser_Pacer) {
	browser_pacer_queue_cdp_ack(p, p.pending_cdp)
	delete(p.pending, runtime.heap_allocator())
	delete(p.sending, runtime.heap_allocator())
	p.pending, p.pending_cdp, p.pending_base64, p.sending, p.piece = nil, 0, false, nil, 0
}

browser_pacer_destroy :: proc(p: ^Browser_Pacer) {
	browser_pacer_drop_frames(p)
	delete(p.cdp_acks)
	p^ = {}
}

// A viewer attached or the set of viewers changed. Resets the in-flight
// window, so a reconnecting viewer always restarts the flow.
browser_pacer_attach :: proc(p: ^Browser_Pacer, max_width, max_height: int) {
	p.width, p.height = contracts.browser_frame_size(max_width, max_height)
	p.attached = true
	p.acked_seq = p.sent_seq
	p.generation += 1
}

// The last viewer left (or every viewer is hidden): frames stop.
browser_pacer_detach :: proc(p: ^Browser_Pacer) {
	if !p.attached do return
	p.attached = false
	p.acked_seq = p.sent_seq
	p.generation += 1
	browser_pacer_drop_frames(p)
}

// Cumulative: acknowledges every frame up to seq. Acks for frames never sent
// or already acknowledged are ignored.
browser_pacer_ack :: proc(p: ^Browser_Pacer, seq: i64) {
	if seq > p.acked_seq && seq <= p.sent_seq do p.acked_seq = seq
}

// Takes ownership of data (heap). Returns a Chromium frame the caller acks
// now: the offered one when it is not kept, or the one it replaced. A base64
// frame is decoded only when it is sent, so frames replaced by a newer one
// before then (a viewer slower than Chromium) cost no decoding.
browser_pacer_offer :: proc(p: ^Browser_Pacer, data: []byte, cdp: int, is_base64 := false) -> (ack_now: int) {
	size := len(data) / 4 * 3 if is_base64 else len(data)
	if !p.attached || len(data) == 0 || size > contracts.BROWSER_MAX_FRAME_BYTES {
		if size > contracts.BROWSER_MAX_FRAME_BYTES do p.stats.oversize += 1
		delete(data, runtime.heap_allocator())
		return cdp
	}
	if p.pending != nil {
		p.stats.replaced += 1
		ack_now = p.pending_cdp
		delete(p.pending, runtime.heap_allocator())
	}
	p.pending, p.pending_cdp, p.pending_base64 = data, cdp, is_base64
	p.stats.offered += 1
	return
}

// Whether the next frame may start now: attached, a frame waiting, nothing
// in flight (or its ack timed out) and the minimum spacing elapsed.
browser_pacer_ready :: proc(p: ^Browser_Pacer, now: time.Tick) -> bool {
	if !p.attached || p.pending == nil || p.sending != nil do return false
	if p.sent_seq >= contracts.BROWSER_MAX_FRAME_SEQ do return false
	since := time.tick_diff(p.last_sent, now)
	if p.sent_seq - p.acked_seq >= contracts.BROWSER_MAX_FRAMES_IN_FLIGHT {
		if since < BROWSER_ACK_TIMEOUT do return false
		p.acked_seq = p.sent_seq
		p.stats.ack_timeouts += 1
	}
	return p.last_sent._nsec == 0 || since >= time.Duration(contracts.BROWSER_MIN_FRAME_INTERVAL_MS) * time.Millisecond
}

Browser_Send_Binary :: proc(conn: ^ws.Connection, frame: []byte) -> bool

// Sends up to BROWSER_PIECES_PER_DRAIN pieces of the current or next frame.
// Returns whether more pieces are waiting. A failed send drops the frame; the
// ack timeout restarts the flow.
browser_pacer_send :: proc(p: ^Browser_Pacer, session_id: string, conn: ^ws.Connection, now: time.Tick,
	send: Browser_Send_Binary) -> (more: bool) {
	if p.sending == nil {
		if !browser_pacer_ready(p, now) do return false
		frame := p.pending
		if p.pending_base64 {
			decoded, err := base64.decode(string(p.pending), allocator = runtime.heap_allocator())
			delete(p.pending, runtime.heap_allocator())
			frame = decoded
			if err != nil || len(decoded) == 0 || len(decoded) > contracts.BROWSER_MAX_FRAME_BYTES {
				delete(decoded, runtime.heap_allocator())
				frame = nil
			}
		}
		browser_pacer_queue_cdp_ack(p, p.pending_cdp)
		p.pending, p.pending_cdp, p.pending_base64 = nil, 0, false
		if frame == nil do return false // Undecodable: dropped, nothing sent.
		p.sent_seq += 1
		p.sending, p.sending_seq, p.piece = frame, p.sent_seq, 0
		p.last_sent = now
		p.stats.sent += 1
	}
	size :: contracts.STREAM_MAX_PIECE_BYTES
	count := (len(p.sending) + size - 1) / size
	for _ in 0..<BROWSER_PIECES_PER_DRAIN {
		start := p.piece * size
		stop := min(start + size, len(p.sending))
		encoded := contracts.browser_encode_frame_piece({session_id, u64(p.sending_seq), u16(p.piece), u16(count),
			contracts.BROWSER_MIME_JPEG, p.sending[start:stop]})
		ok := len(encoded) != 0 && send(conn, encoded)
		delete(encoded)
		p.piece += 1
		if !ok || p.piece == count {
			delete(p.sending, runtime.heap_allocator())
			p.sending, p.piece = nil, 0
			return false
		}
	}
	return true
}

// ---- Adaptive quality ----------------------------------------------------

// Screencast settings while the page moves: reduced quality and size.
browser_motion_params :: proc(width, height: int) -> (quality, max_width, max_height: int) {
	return BROWSER_MOTION_QUALITY,
		max(contracts.BROWSER_MIN_FRAME_DIMENSION, width * BROWSER_MOTION_SCALE_PERCENT / 100),
		max(contracts.BROWSER_MIN_FRAME_DIMENSION, height * BROWSER_MOTION_SCALE_PERCENT / 100)
}

// Screencast modes. Motion runs at reduced size and quality. Once the page
// settles the worker restarts the screencast at full size and quality: Chromium
// sends the current page as the first frame of a screencast, and that frame is
// the still. The still comes from the screencast's own scaling, so taking it
// does not touch the page (a downscaled screenshot emulates a different
// viewport and repaints the page, which looked like new motion). Any later
// frame is a real change: it is sent at once and the worker returns to motion.
//
// Record (browser_record.odin) runs one screencast at still quality and full
// size for as long as a recording captures, with no motion/still switching:
// every frame goes to the recording and, if viewers are attached, to the pacer.
Browser_Screencast_Mode :: enum {Off, Motion, Still, Record}

Browser_Motion :: struct {
	mode: Browser_Screencast_Mode,
	// The screencast for mode was requested and has not replied yet: frames
	// until then belong to the previous screencast and are dropped.
	starting: bool,
	still_shown: bool, // The still screencast delivered its first frame.
	last_frame: time.Tick, // Last frame that showed motion; zero before the first.
}

Browser_Frame_Action :: enum {
	Drop, // From the previous screencast: ack it to Chromium and drop it.
	Send,
	Send_Then_Motion, // A change while showing the still: send it, restart in motion mode.
}

// The worker requested a screencast in mode.
browser_motion_started :: proc(m: ^Browser_Motion, mode: Browser_Screencast_Mode) {
	m.mode, m.starting, m.still_shown = mode, mode != .Off, false
}

// Chromium replied to that request.
browser_motion_start_replied :: proc(m: ^Browser_Motion) {
	m.starting = false
}

// A screencast frame arrived.
browser_motion_frame :: proc(m: ^Browser_Motion, now: time.Tick) -> Browser_Frame_Action {
	if m.mode == .Off || m.starting do return .Drop
	if m.mode == .Still && !m.still_shown {
		m.still_shown = true
		return .Send
	}
	m.last_frame = now
	return .Send_Then_Motion if m.mode == .Still else .Send
}

// The still is due once a motion screencast has produced no frame for
// BROWSER_SETTLE.
browser_still_due :: proc(m: Browser_Motion, now: time.Tick) -> bool {
	return m.mode == .Motion && !m.starting && m.last_frame._nsec != 0 && time.tick_diff(m.last_frame, now) >= BROWSER_SETTLE
}

// Page.startScreencast settings for a mode, for frames up to width x height.
browser_screencast_params :: proc(mode: Browser_Screencast_Mode, width, height: int) -> (quality, max_width, max_height: int) {
	if mode == .Still || mode == .Record do return BROWSER_STILL_QUALITY, width, height
	return browser_motion_params(width, height)
}
