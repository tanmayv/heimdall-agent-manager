package browser

import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"

// Shared-browser session state on the Hub, next to the frame relay
// (frames.odin): who owns each session, its tab and control state, the agent
// cursor, the commands waiting for a bridge result, and why recent sessions
// ended. The session API (transport/http/browser_sessions.odin) drives it.
// As in frames.odin, callers hold Registry.mu around every call.

// Sessions one user may have open across all bridges, outstanding opens
// included. BROWSER_MAX_SESSIONS_PER_BRIDGE still applies per bridge.
MAX_SESSIONS_PER_USER :: 16
// Viewer sockets one user may hold across all sessions, hidden ones included.
// MAX_VIEWERS_PER_SESSION still applies per session.
MAX_VIEWER_SOCKETS_PER_USER :: 16
// Commands one user may have waiting for a bridge result.
MAX_PENDING_PER_USER :: 32
// A command without a result after this long fails with timeout. An open may
// launch the shared browser (up to 15 s on the bridge) before navigating.
COMMAND_TIMEOUT :: 30 * time.Second
// Ended sessions remembered for late or reconnecting viewers.
MAX_ENDED :: 64

Command_Kind :: enum u8 {Open, Navigate, History, Close}

Pending :: struct {
	command_id, session_id, owner, bridge: string,
	backing: string, // Opens: the requested contracts.BROWSER_BACKING_*.
	viewer, ref: string, // Set for commands a viewer sent; results go back to it.
	generation: int,
	kind: Command_Kind,
	started: time.Tick,
	done, ok: bool,
	code: string,
}

// A finished command, removed from the registry. Strings use the allocator
// passed to command_take or viewer_results.
Command_Outcome :: struct {
	kind: Command_Kind,
	session_id, ref, code: string,
	ok: bool,
}

Ended :: struct {session_id, owner, reason: string}

Begin_Error :: enum u8 {
	None,
	Not_Found,    // no live session of this owner
	Bridge_Limit, // BROWSER_MAX_SESSIONS_PER_BRIDGE on this bridge
	User_Limit,   // MAX_SESSIONS_PER_USER
	Busy,         // MAX_PENDING_PER_USER
	Duplicate,    // session or command ID already in use
}

tab_state_free :: proc(tab: ^contracts.Browser_Tab_State) {
	delete(tab.session_id)
	delete(tab.url)
	delete(tab.title)
	tab^ = {}
}

holder_free :: proc(h: ^contracts.Browser_Holder) {
	delete(h.kind)
	delete(h.id)
	h^ = {}
}

@(private = "file")
pending_free :: proc(p: ^Pending) {
	delete(p.command_id)
	delete(p.session_id)
	delete(p.owner)
	delete(p.bridge)
	delete(p.backing)
	delete(p.viewer)
	delete(p.ref)
	delete(p.code)
	free(p)
}

pending_destroy :: proc(reg: ^Registry) {
	for _, p in reg.pending do pending_free(p)
	delete(reg.pending)
	reg.pending = nil
}

ended_destroy :: proc(reg: ^Registry) {
	for e in reg.ended {
		delete(e.session_id)
		delete(e.owner)
		delete(e.reason)
	}
	delete(reg.ended)
	reg.ended = nil
}

@(private = "file")
pending_add :: proc(reg: ^Registry, kind: Command_Kind, command_id, session_id, owner, bridge: string, generation: int, viewer, ref: string, now: time.Tick) {
	if reg.pending == nil do reg.pending = make(map[string]^Pending)
	p := new(Pending)
	p.command_id, p.session_id, p.owner, p.bridge = strings.clone(command_id), strings.clone(session_id), strings.clone(owner), strings.clone(bridge)
	p.viewer, p.ref = strings.clone(viewer), strings.clone(ref)
	p.generation, p.kind, p.started = generation, kind, now
	reg.pending[p.command_id] = p
}

@(private = "file")
pending_count :: proc(reg: ^Registry, owner: string) -> int {
	n := 0
	for _, p in reg.pending do if p.owner == owner do n += 1
	return n
}

// Sessions plus outstanding opens, for this owner and for this bridge.
session_counts :: proc(reg: ^Registry, owner, bridge: string) -> (by_owner, by_bridge: int) {
	for _, r in reg.relays {
		if r.owner == owner do by_owner += 1
		if r.bridge == bridge do by_bridge += 1
	}
	for _, p in reg.pending {
		if p.kind != .Open || p.done do continue
		if p.owner == owner do by_owner += 1
		if p.bridge == bridge do by_bridge += 1
	}
	return
}

// Reserves a session slot for an open the caller is about to send. The slot
// counts against both limits until the bridge answers or the command times out.
// backing is the session's contracts.BROWSER_BACKING_* ("" for stream).
open_begin :: proc(reg: ^Registry, session_id, command_id, owner, bridge: string, generation: int, now: time.Tick, backing := "") -> Begin_Error {
	if session_id in reg.relays || command_id in reg.pending do return .Duplicate
	for _, p in reg.pending do if p.session_id == session_id do return .Duplicate
	if pending_count(reg, owner) >= MAX_PENDING_PER_USER do return .Busy
	by_owner, by_bridge := session_counts(reg, owner, bridge)
	if by_bridge >= contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE do return .Bridge_Limit
	if by_owner >= MAX_SESSIONS_PER_USER do return .User_Limit
	pending_add(reg, .Open, command_id, session_id, owner, bridge, generation, "", "", now)
	reg.pending[command_id].backing = strings.clone(contracts.browser_backing_name(backing))
	return .None
}

// Registers a navigate, history or close command for a live session of owner.
// Returns the bridge connection to send it on (bridge is cloned with allocator).
command_begin :: proc(reg: ^Registry, kind: Command_Kind, session_id, command_id, owner, viewer, ref: string, now: time.Tick, allocator := context.temp_allocator) -> (bridge: string, generation: int, err: Begin_Error) {
	r := lookup_owner(reg, session_id, owner)
	if r == nil || kind == .Open do return "", 0, .Not_Found
	if command_id in reg.pending do return "", 0, .Duplicate
	if pending_count(reg, owner) >= MAX_PENDING_PER_USER do return "", 0, .Busy
	pending_add(reg, kind, command_id, session_id, owner, r.bridge, r.generation, viewer, ref, now)
	return strings.clone(r.bridge, allocator), r.generation, .None
}

// A command could not be sent: forget it so its slot is free again.
command_cancel :: proc(reg: ^Registry, command_id: string) {
	p := reg.pending[command_id]
	if p == nil do return
	delete_key(&reg.pending, command_id)
	pending_free(p)
}

@(private = "file")
pending_finish :: proc(p: ^Pending, ok: bool, code: string) {
	if p.done do return
	p.done, p.ok = true, ok
	delete(p.code)
	p.code = strings.clone(code)
}

// Applies a browser_command_result from a bridge connection. Results for
// another connection, session or an unknown command are ignored. A successful
// open registers the session; a successful close ends it.
command_result :: proc(reg: ^Registry, m: contracts.Browser_Command_Result, bridge: string, generation: int) -> bool {
	p := reg.pending[m.command_id]
	if p == nil || p.done || p.bridge != bridge || p.generation != generation || p.session_id != m.session_id do return false
	ok, code := m.ok, m.code
	switch p.kind {
	case .Open:
		if ok && !announce(reg, p.session_id, p.owner, bridge, generation) do ok, code = false, "limit"
		if ok do set_backing(reg.relays[p.session_id], p.backing)
	case .Close:
		if ok do end_session(reg, p.session_id, "closed")
	case .Navigate, .History:
	}
	pending_finish(p, ok, code)
	sync.cond_broadcast(&reg.changed)
	return true
}

@(private = "file")
outcome_take :: proc(reg: ^Registry, p: ^Pending, allocator := context.allocator) -> Command_Outcome {
	out := Command_Outcome{
		kind = p.kind, ok = p.ok,
		session_id = strings.clone(p.session_id, allocator), ref = strings.clone(p.ref, allocator), code = strings.clone(p.code, allocator),
	}
	delete_key(&reg.pending, p.command_id)
	pending_free(p)
	return out
}

@(private = "file")
pending_expired :: proc(p: ^Pending, now: time.Tick, timeout: time.Duration) -> bool {
	return !p.done && time.tick_diff(p.started, now) >= timeout
}

// The outcome of command_id once it has a result or has timed out, removing
// it. finished is false while it is still waiting (or unknown: gone is true).
command_take :: proc(reg: ^Registry, command_id: string, now: time.Tick, timeout := COMMAND_TIMEOUT, allocator := context.allocator) -> (out: Command_Outcome, finished, gone: bool) {
	p := reg.pending[command_id]
	if p == nil do return {}, false, true
	if pending_expired(p, now, timeout) do pending_finish(p, false, contracts.BROWSER_VIEWER_CODE_TIMEOUT)
	if !p.done do return {}, false, false
	return outcome_take(reg, p, allocator), true, false
}

// Finished or timed-out commands this viewer sent, removed from the registry.
viewer_results :: proc(reg: ^Registry, owner, session_id, viewer: string, now: time.Tick, timeout := COMMAND_TIMEOUT, allocator := context.allocator) -> [dynamic]Command_Outcome {
	ids := make([dynamic]string, context.temp_allocator)
	for id, p in reg.pending {
		if p.viewer == "" || p.viewer != viewer || p.owner != owner || p.session_id != session_id do continue
		if pending_expired(p, now, timeout) do pending_finish(p, false, contracts.BROWSER_VIEWER_CODE_TIMEOUT)
		if p.done do append(&ids, id)
	}
	slice.sort(ids[:]) // Map order is random; keep results in a stable order.
	out := make([dynamic]Command_Outcome, allocator)
	for id in ids do append(&out, outcome_take(reg, reg.pending[id], allocator))
	return out
}

// Drops the commands of a viewer that went away (results nobody will read).
viewer_forget_commands :: proc(reg: ^Registry, viewer: string) {
	if viewer == "" do return
	ids := make([dynamic]string, context.temp_allocator)
	for id, p in reg.pending do if p.viewer == viewer do append(&ids, id)
	for id in ids do command_cancel(reg, id)
}

// Times out commands without a result, so abandoned opens release their slot.
// Expired commands that nobody waits for (no viewer) are removed.
pending_expire :: proc(reg: ^Registry, now: time.Tick, timeout := COMMAND_TIMEOUT) {
	changed := false
	stale := make([dynamic]string, context.temp_allocator)
	for id, p in reg.pending {
		if pending_expired(p, now, timeout) {
			pending_finish(p, false, contracts.BROWSER_VIEWER_CODE_TIMEOUT)
			changed = true
		}
		// Finished long ago and never collected: the waiter is gone.
		if p.done && time.tick_diff(p.started, now) >= 2 * timeout do append(&stale, id)
	}
	for id in stale do command_cancel(reg, id)
	if changed do sync.cond_broadcast(&reg.changed)
}

// Fails every outstanding command of a bridge connection that went away.
pending_fail_bridge :: proc(reg: ^Registry, bridge: string, generation: int) {
	for _, p in reg.pending {
		if p.bridge == bridge && p.generation == generation do pending_finish(p, false, contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE)
	}
	sync.cond_broadcast(&reg.changed)
}

@(private = "file")
ended_record :: proc(reg: ^Registry, session_id, owner, reason: string) {
	ended_forget(reg, session_id)
	if len(reg.ended) >= MAX_ENDED {
		e := reg.ended[0]
		delete(e.session_id)
		delete(e.owner)
		delete(e.reason)
		ordered_remove(&reg.ended, 0)
	}
	if reg.ended == nil do reg.ended = make([dynamic]Ended)
	append(&reg.ended, Ended{strings.clone(session_id), strings.clone(owner), strings.clone(reason)})
}

ended_forget :: proc(reg: ^Registry, session_id: string) {
	for e, i in reg.ended {
		if e.session_id != session_id do continue
		delete(e.session_id)
		delete(e.owner)
		delete(e.reason)
		ordered_remove(&reg.ended, i)
		return
	}
}

// Why owner's session ended, if it ended recently.
ended_reason :: proc(reg: ^Registry, session_id, owner: string) -> (string, bool) {
	for e in reg.ended do if e.session_id == session_id && e.owner == owner do return e.reason, true
	return "", false
}

// Ends a session: remembers why for its viewers, fails its outstanding
// commands (a close counts as done) and drops the relay.
end_session :: proc(reg: ^Registry, session_id, reason: string) {
	r := reg.relays[session_id]
	if r == nil do return
	ended_record(reg, session_id, r.owner, reason)
	for _, p in reg.pending {
		if p.session_id != session_id || p.kind == .Open do continue
		if p.kind == .Close {
			pending_finish(p, true, "")
		} else {
			pending_finish(p, false, "not_found")
		}
	}
	remove(reg, session_id)
	sync.cond_broadcast(&reg.changed)
}

set_instance :: proc(r: ^Relay, instance: string) {
	if r.instance == instance do return
	delete(r.instance)
	r.instance = strings.clone(instance)
}

set_backing :: proc(r: ^Relay, backing: string) {
	name := contracts.browser_backing_name(backing)
	if r.backing == name do return
	delete(r.backing)
	r.backing = strings.clone(name)
}

set_tab_state :: proc(r: ^Relay, m: contracts.Browser_Tab_State) {
	if r.tab_version > 0 && r.tab.url == m.url && r.tab.title == m.title && r.tab.loading == m.loading &&
	   r.tab.can_go_back == m.can_go_back && r.tab.can_go_forward == m.can_go_forward {
		return
	}
	tab_state_free(&r.tab)
	r.tab = {strings.clone(r.session_id), strings.clone(m.url), strings.clone(m.title), m.loading, m.can_go_back, m.can_go_forward}
	r.tab_version += 1
}

set_control_state :: proc(r: ^Relay, holder: contracts.Browser_Holder) {
	if r.control_version > 0 && r.holder == holder do return
	holder_free(&r.holder)
	r.holder = {strings.clone(holder.kind), strings.clone(holder.id)}
	r.control_version += 1
}

set_cursor :: proc(r: ^Relay, m: contracts.Browser_Cursor) {
	kind := contracts.BROWSER_CURSOR_CLICK if m.kind == contracts.BROWSER_CURSOR_CLICK else contracts.BROWSER_CURSOR_MOVE
	r.cursor = {r.session_id, m.x, m.y, kind} // Both strings outlive the relay's use of them.
	r.cursor_version += 1
}

// Current state for one viewer, with strings cloned to allocator. A version of
// 0 means the bridge has not reported that part yet.
State :: struct {
	tab_version, control_version, cursor_version: u64,
	tab: contracts.Browser_Tab_State,
	holder: contracts.Browser_Holder,
	cursor: contracts.Browser_Cursor,
}

state_of :: proc(r: ^Relay, allocator := context.temp_allocator) -> State {
	return {
		r.tab_version, r.control_version, r.cursor_version,
		{strings.clone(r.session_id, allocator), strings.clone(r.tab.url, allocator), strings.clone(r.tab.title, allocator),
		 r.tab.loading, r.tab.can_go_back, r.tab.can_go_forward},
		{strings.clone(r.holder.kind, allocator), strings.clone(r.holder.id, allocator)},
		{strings.clone(r.session_id, allocator), r.cursor.x, r.cursor.y, r.cursor.kind},
	}
}

// One session as the session API lists it.
Session_View :: struct {
	session_id, bridge_id, instance, url, title: string,
	backing: string, // stream or desktop
	loading, can_go_back, can_go_forward: bool,
	control: string, // Holder kind: none, viewer or agent.
	viewers: int,
}

session_view :: proc(r: ^Relay, allocator := context.temp_allocator) -> Session_View {
	control := r.holder.kind if r.holder.kind != "" else contracts.BROWSER_HOLDER_NONE
	return {
		strings.clone(r.session_id, allocator), strings.clone(r.bridge, allocator), strings.clone(r.instance, allocator),
		strings.clone(r.tab.url, allocator), strings.clone(r.tab.title, allocator),
		strings.clone(contracts.browser_backing_name(r.backing), allocator),
		r.tab.loading, r.tab.can_go_back, r.tab.can_go_forward,
		strings.clone(control, allocator), len(r.viewers),
	}
}

// owner's sessions, ordered by session ID.
list_owner :: proc(reg: ^Registry, owner: string, allocator := context.temp_allocator) -> [dynamic]Session_View {
	out := make([dynamic]Session_View, allocator)
	for _, r in reg.relays do if r.owner == owner do append(&out, session_view(r, allocator))
	slice.sort_by(out[:], proc(a, b: Session_View) -> bool { return a.session_id < b.session_id })
	return out
}

// Counts one viewer socket of owner against MAX_VIEWER_SOCKETS_PER_USER.
viewer_socket_open :: proc(reg: ^Registry, owner: string) -> bool {
	if reg.viewer_sockets == nil do reg.viewer_sockets = make(map[string]int)
	n := reg.viewer_sockets[owner]
	if n >= MAX_VIEWER_SOCKETS_PER_USER do return false
	if n == 0 {
		reg.viewer_sockets[strings.clone(owner)] = 1
	} else {
		reg.viewer_sockets[owner] = n + 1
	}
	return true
}

viewer_socket_close :: proc(reg: ^Registry, owner: string) {
	key, n, found := map_entry_of(reg.viewer_sockets, owner)
	if !found do return
	if n > 1 {
		reg.viewer_sockets[owner] = n - 1
		return
	}
	delete_key(&reg.viewer_sockets, owner)
	delete(key)
}

@(private = "file")
map_entry_of :: proc(m: map[string]int, key: string) -> (string, int, bool) {
	for k, v in m do if k == key do return k, v, true
	return "", 0, false
}

viewer_sockets_destroy :: proc(reg: ^Registry) {
	for k in reg.viewer_sockets do delete(k)
	delete(reg.viewer_sockets)
	reg.viewer_sockets = nil
}
