package browser

import "core:slice"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"

// Shared-browser frame relay on the Hub. The bridge paces frames by acks
// (one in flight), so the relay has no byte or rate budget of its own. It
// reassembles each frame from its pieces, hands it to every viewer through a
// small drop-oldest queue (a slow viewer skips frames, it never grows a
// backlog) and forwards a cumulative ack to the bridge only when the newest
// frame_seq acknowledged by any viewer advances. Frames the relay itself
// throws away are acked on the viewers' behalf so the bridge never waits for
// an ack that cannot come.
//
// Sessions are bound to the bridge connection (bridge + generation) that
// announced them. The viewer WebSocket that drains queues and reports acks is
// built on this module by the Hub session API.

MAX_VIEWERS_PER_SESSION :: 8
// Frames queued per viewer. With one frame in flight this only fills for a
// viewer slower than the fastest one; the oldest frame is dropped.
VIEWER_QUEUE_FRAMES :: 2

Frame :: struct {
	seq: i64,
	data: []byte,
}

Viewer :: struct {
	id: string,
	max_width, max_height: int, // Reported viewport, 0 for the default.
	queue: [VIEWER_QUEUE_FRAMES]Frame,
	head, count: int,
	delivered: i64, // Newest frame_seq queued for this viewer.
	acked: i64,
	dropped: u64,
}

Relay :: struct {
	session_id, owner, bridge: string,
	generation: int,
	partial: [dynamic]byte,
	seq: u64,
	next_piece, count: u16,
	viewers: [dynamic]^Viewer,
	forwarded: i64, // Newest ack sent to the bridge.
	frames, discarded: u64,
	// Session state for viewers (sessions.odin). Strings are owned.
	instance: string,
	backing: string, // contracts.BROWSER_BACKING_*; set from the open and every announce.
	tab: contracts.Browser_Tab_State,
	holder: contracts.Browser_Holder,
	cursor: contracts.Browser_Cursor,
	// Bumped on every change, so a viewer sends only what changed.
	tab_version, control_version, cursor_version: u64,
}

// Callers hold mu around every call below. Relays are never retained across
// an unlock.
Registry :: struct {
	mu: sync.Mutex,
	relays: map[string]^Relay,
	// Commands waiting for browser_command_result (sessions.odin). Signal
	// changed after every result, expiry or prune; waiters use mu.
	pending: map[string]^Pending,
	changed: sync.Cond,
	// Recently ended sessions, oldest first, so a viewer learns why.
	ended: [dynamic]Ended,
	viewer_sockets: map[string]int, // Open viewer sockets per owner.
}

@(private = "file")
viewer_free :: proc(v: ^Viewer) {
	for i in 0..<v.count do delete(v.queue[(v.head + i) % VIEWER_QUEUE_FRAMES].data)
	delete(v.id)
	free(v)
}

@(private = "file")
relay_free :: proc(r: ^Relay) {
	for v in r.viewers do viewer_free(v)
	delete(r.viewers)
	delete(r.partial)
	delete(r.session_id)
	delete(r.owner)
	delete(r.bridge)
	delete(r.instance)
	delete(r.backing)
	tab_state_free(&r.tab)
	holder_free(&r.holder)
	free(r)
}

// Registers a session announced by a bridge connection, or rebinds it after
// that bridge reconnects. Refuses a session that belongs to another owner or
// bridge, and more than BROWSER_MAX_SESSIONS_PER_BRIDGE per bridge.
announce :: proc(reg: ^Registry, session_id, owner, bridge: string, generation: int) -> bool {
	if !contracts.browser_session_id_valid(session_id) || owner == "" || bridge == "" do return false
	if r := reg.relays[session_id]; r != nil {
		if r.owner != owner || r.bridge != bridge do return false
		if r.generation != generation {
			r.generation = generation
			clear(&r.partial)
			r.count = 0
		}
		return true
	}
	count := 0
	for _, r in reg.relays do if r.bridge == bridge do count += 1
	if count >= contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE do return false
	if reg.relays == nil do reg.relays = make(map[string]^Relay)
	r := new(Relay)
	r.session_id, r.owner, r.bridge = strings.clone(session_id), strings.clone(owner), strings.clone(bridge)
	r.generation = generation
	reg.relays[r.session_id] = r
	ended_forget(reg, session_id)
	return true
}

// The relay for frames from this bridge connection, or nil.
lookup_bridge :: proc(reg: ^Registry, session_id, bridge: string, generation: int) -> ^Relay {
	r := reg.relays[session_id]
	if r == nil || r.bridge != bridge || r.generation != generation do return nil
	return r
}

// The relay for a viewer of this owner, or nil.
lookup_owner :: proc(reg: ^Registry, session_id, owner: string) -> ^Relay {
	r := reg.relays[session_id]
	if r == nil || r.owner != owner do return nil
	return r
}

remove :: proc(reg: ^Registry, session_id: string) {
	r := reg.relays[session_id]
	if r == nil do return
	delete_key(&reg.relays, session_id)
	relay_free(r)
}

// Drops the sessions of a bridge connection that went away and fails its
// outstanding commands. Their viewers end with bridge_offline. The bridge
// re-announces live sessions when it reconnects.
prune_bridge :: proc(reg: ^Registry, bridge: string, generation: int) {
	stale: [dynamic]string
	defer delete(stale)
	for id, r in reg.relays do if r.bridge == bridge && r.generation == generation do append(&stale, id)
	for id in stale do end_session(reg, id, contracts.BROWSER_VIEWER_END_BRIDGE_OFFLINE)
	pending_fail_bridge(reg, bridge, generation)
}

destroy :: proc(reg: ^Registry) {
	for _, r in reg.relays do relay_free(r)
	delete(reg.relays)
	reg.relays = nil
	pending_destroy(reg)
	ended_destroy(reg)
	viewer_sockets_destroy(reg)
}

@(private = "file")
relay_discard :: proc(r: ^Relay, seq: u64) -> (ack: i64) {
	r.discarded += 1
	clear(&r.partial)
	r.count = 0
	if seq == 0 || seq > u64(contracts.BROWSER_MAX_FRAME_SEQ) || i64(seq) <= r.forwarded do return 0
	r.forwarded = i64(seq)
	return r.forwarded
}

@(private = "file")
viewer_push :: proc(v: ^Viewer, frame: Frame) {
	if v.count == VIEWER_QUEUE_FRAMES {
		delete(v.queue[v.head].data)
		v.head = (v.head + 1) % VIEWER_QUEUE_FRAMES
		v.count -= 1
		v.dropped += 1
	}
	v.queue[(v.head + v.count) % VIEWER_QUEUE_FRAMES] = frame
	v.count += 1
	v.delivered = frame.seq
}

// Adds one piece. Returns a frame_seq to ack to the bridge on the viewers'
// behalf (0 for none) when the relay throws a frame away: out-of-order or
// mismatched pieces, a frame over BROWSER_MAX_FRAME_BYTES, or no viewers.
accept_piece :: proc(r: ^Relay, p: contracts.Stream_Piece) -> (ack: i64) {
	// A desktop session's page is shown by the desktop app: it has no frames.
	if p.mime != contracts.BROWSER_MIME_JPEG || contracts.browser_backing_is_desktop(r.backing) do return relay_discard(r, p.frame_seq)
	if p.piece_index == 0 {
		clear(&r.partial)
		r.seq, r.next_piece, r.count = p.frame_seq, 0, p.piece_count
	}
	if r.count == 0 || p.frame_seq != r.seq || p.piece_index != r.next_piece || p.piece_count != r.count ||
	   len(r.partial) + len(p.data) > contracts.BROWSER_MAX_FRAME_BYTES {
		return relay_discard(r, p.frame_seq)
	}
	append(&r.partial, ..p.data)
	r.next_piece += 1
	if r.next_piece != r.count do return 0
	r.count = 0
	if len(r.viewers) == 0 do return relay_discard(r, p.frame_seq)
	r.frames += 1
	for v in r.viewers do viewer_push(v, {i64(p.frame_seq), slice.clone(r.partial[:])})
	clear(&r.partial)
	return 0
}

@(private = "file")
viewer_find :: proc(r: ^Relay, id: string) -> (int, ^Viewer) {
	for v, i in r.viewers do if v.id == id do return i, v
	return -1, nil
}

// The attach message for the current viewers: the largest frame size any of
// them needs (a viewer without a viewport needs the default size).
attach_message :: proc(r: ^Relay) -> contracts.Browser_Attach {
	m := contracts.Browser_Attach{session_id = r.session_id}
	for v in r.viewers {
		w, h := contracts.browser_frame_size(v.max_width, v.max_height)
		m.max_width, m.max_height = max(m.max_width, w), max(m.max_height, h)
	}
	return m
}

// Adds a viewer. The caller then sends attach_message(r) to the bridge, which
// starts frames (first viewer) or adopts the new viewport.
viewer_join :: proc(r: ^Relay, id: string, max_width, max_height: int) -> bool {
	if id == "" || len(r.viewers) >= MAX_VIEWERS_PER_SESSION do return false
	if _, existing := viewer_find(r, id); existing != nil do return false
	v := new(Viewer)
	v.id = strings.clone(id)
	v.max_width, v.max_height = max_width, max_height
	if r.viewers == nil do r.viewers = make([dynamic]^Viewer)
	append(&r.viewers, v)
	return true
}

// Removes a viewer (disconnected or hidden). Returns whether it was the last
// one: the caller then sends browser_detach, otherwise attach_message(r).
viewer_leave :: proc(r: ^Relay, id: string) -> (found, last: bool) {
	i, v := viewer_find(r, id)
	if v == nil do return false, false
	ordered_remove(&r.viewers, i)
	viewer_free(v)
	return true, len(r.viewers) == 0
}

// The oldest queued frame for a viewer; the caller owns its data.
viewer_next :: proc(r: ^Relay, id: string) -> (Frame, bool) {
	_, v := viewer_find(r, id)
	if v == nil || v.count == 0 do return {}, false
	frame := v.queue[v.head]
	v.queue[v.head] = {}
	v.head = (v.head + 1) % VIEWER_QUEUE_FRAMES
	v.count -= 1
	return frame, true
}

// A viewer drew frame seq (cumulative). Returns the frame_seq to forward to
// the bridge, or 0 when the newest ack across viewers did not advance or the
// ack names a frame this viewer was never given.
viewer_ack :: proc(r: ^Relay, id: string, seq: i64) -> (forward: i64) {
	_, v := viewer_find(r, id)
	if v == nil || seq < 1 || seq > v.delivered do return 0
	v.acked = max(v.acked, seq)
	if seq <= r.forwarded do return 0
	r.forwarded = seq
	return seq
}

// A viewer reported a new viewport. Returns whether it is joined; the caller
// then sends attach_message(r) so the bridge adopts the new frame size.
viewer_resize :: proc(r: ^Relay, id: string, max_width, max_height: int) -> bool {
	_, v := viewer_find(r, id)
	if v == nil do return false
	v.max_width, v.max_height = max_width, max_height
	return true
}
