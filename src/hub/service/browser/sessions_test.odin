package browser

import "core:fmt"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

@(private = "file")
session_id_n :: proc(n: int) -> string {
	return fmt.tprintf("%032x", n + 1)
}

@(private = "file")
tick :: proc(seconds: int) -> time.Tick {
	return time.Tick{_nsec = i64(seconds) * i64(time.Second) + i64(time.Second)}
}

@(private = "file")
result :: proc(session_id, command_id: string, ok: bool, code := "") -> contracts.Browser_Command_Result {
	return {session_id, command_id, ok, code}
}

@(test)
test_browser_sessions_open_registers_only_on_matching_ok :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	sid := session_id_n(0)
	testing.expect_value(t, open_begin(&reg, sid, "cmd_a", "alice", "brg_a", 3, tick(0)), Begin_Error.None)
	testing.expect_value(t, open_begin(&reg, sid, "cmd_b", "alice", "brg_a", 3, tick(0)), Begin_Error.Duplicate)
	testing.expect_value(t, open_begin(&reg, session_id_n(1), "cmd_a", "alice", "brg_a", 3, tick(0)), Begin_Error.Duplicate)

	// Results from another connection, generation or session are ignored.
	testing.expect(t, !command_result(&reg, result(sid, "cmd_a", true), "brg_b", 3))
	testing.expect(t, !command_result(&reg, result(sid, "cmd_a", true), "brg_a", 4))
	testing.expect(t, !command_result(&reg, result(session_id_n(1), "cmd_a", true), "brg_a", 3))
	_, finished, _ := command_take(&reg, "cmd_a", tick(1))
	testing.expect(t, !finished, "still waiting")

	testing.expect(t, command_result(&reg, result(sid, "cmd_a", true), "brg_a", 3))
	testing.expect(t, !command_result(&reg, result(sid, "cmd_a", false, "limit"), "brg_a", 3), "one result per command")
	out, done, gone := command_take(&reg, "cmd_a", tick(1), allocator = context.temp_allocator)
	testing.expect(t, done && !gone && out.ok && out.kind == .Open)
	testing.expect(t, lookup_owner(&reg, sid, "alice") != nil)
	testing.expect(t, lookup_owner(&reg, sid, "bob") == nil, "owner isolated")
	_, _, gone = command_take(&reg, "cmd_a", tick(1))
	testing.expect(t, gone, "taken once")

	// A failed open registers nothing.
	failed := session_id_n(2)
	testing.expect_value(t, open_begin(&reg, failed, "cmd_f", "alice", "brg_a", 3, tick(0)), Begin_Error.None)
	testing.expect(t, command_result(&reg, result(failed, "cmd_f", false, "browser_unavailable"), "brg_a", 3))
	out, done, _ = command_take(&reg, "cmd_f", tick(1), allocator = context.temp_allocator)
	testing.expect(t, done && !out.ok && out.code == "browser_unavailable")
	testing.expect(t, reg.relays[failed] == nil)
}

@(test)
test_browser_sessions_limits_count_outstanding_opens :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	n := 0
	// Per bridge: live sessions and outstanding opens both count.
	for i in 0..<contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE {
		sid, cid := session_id_n(n), fmt.tprintf("cmd_%d", n)
		n += 1
		testing.expect_value(t, open_begin(&reg, sid, cid, "alice", "brg_a", 1, tick(0)), Begin_Error.None)
		if i % 2 == 0 do testing.expect(t, command_result(&reg, result(sid, cid, true), "brg_a", 1))
	}
	testing.expect_value(t, open_begin(&reg, session_id_n(n), "cmd_over", "alice", "brg_a", 1, tick(0)), Begin_Error.Bridge_Limit)
	testing.expect_value(t, open_begin(&reg, session_id_n(n), "cmd_bob", "bob", "brg_a", 1, tick(0)), Begin_Error.Bridge_Limit)
	// Per user, across bridges.
	for _ in contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE..<MAX_SESSIONS_PER_USER {
		testing.expect_value(t, open_begin(&reg, session_id_n(n), fmt.tprintf("cmd_%d", n), "alice", "brg_b", 1, tick(0)), Begin_Error.None)
		n += 1
	}
	testing.expect_value(t, open_begin(&reg, session_id_n(n), "cmd_user", "alice", "brg_c", 1, tick(0)), Begin_Error.User_Limit)
	testing.expect_value(t, open_begin(&reg, session_id_n(n), "cmd_other", "bob", "brg_c", 1, tick(0)), Begin_Error.None) // Other users keep their own limit.

	// Abandoned opens time out and free their slots.
	pending_expire(&reg, tick(31))
	out, done, _ := command_take(&reg, "cmd_1", tick(31), allocator = context.temp_allocator)
	testing.expect(t, done && !out.ok && out.code == contracts.BROWSER_VIEWER_CODE_TIMEOUT)
	testing.expect_value(t, open_begin(&reg, session_id_n(n + 1), "cmd_after", "alice", "brg_a", 1, tick(31)), Begin_Error.None)
}

@(test)
test_browser_sessions_commands_route_to_their_viewer :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	sid := session_id_n(0)
	testing.expect(t, announce(&reg, sid, "alice", "brg_a", 2))
	_, _, err := command_begin(&reg, .Navigate, sid, "cmd_n", "bob", "view_b", "r1", tick(0))
	testing.expect_value(t, err, Begin_Error.Not_Found)
	bridge, generation, begin := command_begin(&reg, .Navigate, sid, "cmd_n", "alice", "view_a", "r1", tick(0))
	testing.expect(t, begin == .None && bridge == "brg_a" && generation == 2)
	_, _, begin = command_begin(&reg, .History, sid, "cmd_h", "alice", "view_a", "r2", tick(0))
	_, _, other := command_begin(&reg, .History, sid, "cmd_o", "alice", "view_other", "r3", tick(0))
	testing.expect(t, begin == .None && other == .None)

	testing.expect(t, command_result(&reg, result(sid, "cmd_n", false, "navigation_failed"), "brg_a", 2))
	got := viewer_results(&reg, "alice", sid, "view_a", tick(1), allocator = context.temp_allocator)
	testing.expect_value(t, len(got), 1)
	if len(got) == 1 do testing.expect(t, got[0].ref == "r1" && !got[0].ok && got[0].code == "navigation_failed" && got[0].kind == .Navigate)
	// The unanswered history command times out for its viewer only.
	got = viewer_results(&reg, "alice", sid, "view_a", tick(31), allocator = context.temp_allocator)
	testing.expect(t, len(got) == 1 && got[0].ref == "r2" && got[0].code == contracts.BROWSER_VIEWER_CODE_TIMEOUT)
	viewer_forget_commands(&reg, "view_other")
	testing.expect_value(t, len(reg.pending), 0)

	// Too many outstanding commands.
	for i in 0..<MAX_PENDING_PER_USER {
		_, _, e := command_begin(&reg, .History, sid, fmt.tprintf("cmd_%d", i), "alice", "", "", tick(0))
		testing.expect_value(t, e, Begin_Error.None)
	}
	_, _, busy := command_begin(&reg, .History, sid, "cmd_busy", "alice", "", "", tick(0))
	testing.expect_value(t, busy, Begin_Error.Busy)
	testing.expect_value(t, open_begin(&reg, session_id_n(5), "cmd_open", "alice", "brg_a", 2, tick(0)), Begin_Error.Busy)
}

@(test)
test_browser_sessions_close_and_bridge_loss_end_sessions :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	closing, other, elsewhere := session_id_n(0), session_id_n(1), session_id_n(2)
	testing.expect(t, announce(&reg, closing, "alice", "brg_a", 1))
	testing.expect(t, announce(&reg, other, "alice", "brg_a", 1))
	testing.expect(t, announce(&reg, elsewhere, "alice", "brg_b", 1))
	_, _, err := command_begin(&reg, .Close, closing, "cmd_c", "alice", "", "", tick(0))
	testing.expect_value(t, err, Begin_Error.None)
	testing.expect(t, command_result(&reg, result(closing, "cmd_c", true), "brg_a", 1))
	out, done, _ := command_take(&reg, "cmd_c", tick(0), allocator = context.temp_allocator)
	testing.expect(t, done && out.ok)
	testing.expect(t, reg.relays[closing] == nil)
	reason, found := ended_reason(&reg, closing, "alice")
	testing.expect(t, found && reason == "closed")
	_, found = ended_reason(&reg, closing, "bob")
	testing.expect(t, !found, "end reasons are owner isolated")

	// The bridge connection goes away: its sessions end with bridge_offline
	// and outstanding commands fail; other bridges are untouched.
	_, _, err = command_begin(&reg, .Navigate, other, "cmd_n", "alice", "view_a", "", tick(0))
	testing.expect_value(t, open_begin(&reg, session_id_n(3), "cmd_o", "alice", "brg_a", 1, tick(0)), Begin_Error.None)
	prune_bridge(&reg, "brg_a", 1)
	testing.expect(t, reg.relays[other] == nil && reg.relays[elsewhere] != nil)
	reason, found = ended_reason(&reg, other, "alice")
	testing.expect(t, found && reason == contracts.BROWSER_VIEWER_END_BRIDGE_OFFLINE)
	out, done, _ = command_take(&reg, "cmd_o", tick(0), allocator = context.temp_allocator)
	testing.expect(t, done && !out.ok && out.code == contracts.BROWSER_VIEWER_CODE_BRIDGE_OFFLINE)
	got := viewer_results(&reg, "alice", other, "view_a", tick(0), allocator = context.temp_allocator)
	testing.expect(t, len(got) == 1 && !got[0].ok)

	// A session the bridge re-announces is live again, its old end forgotten.
	testing.expect(t, announce(&reg, other, "alice", "brg_a", 2))
	_, found = ended_reason(&reg, other, "alice")
	testing.expect(t, !found)

	// The ended list is bounded.
	for i in 0..<MAX_ENDED + 5 {
		sid := session_id_n(100 + i)
		testing.expect(t, announce(&reg, sid, "carol", fmt.tprintf("brg_%d", i), 1))
		end_session(&reg, sid, "tab_closed")
	}
	testing.expect_value(t, len(reg.ended), MAX_ENDED)
}

@(test)
test_browser_sessions_state_versions_and_listing :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	sid, bobs := session_id_n(0), session_id_n(1)
	testing.expect(t, announce(&reg, sid, "alice", "brg_a", 1))
	testing.expect(t, announce(&reg, bobs, "bob", "brg_b", 1))
	r := reg.relays[sid]
	set_instance(r, "inst_a")
	tab := contracts.Browser_Tab_State{sid, "https://example.test/", "Example", false, true, false}
	set_tab_state(r, tab)
	set_tab_state(r, tab)
	testing.expect_value(t, r.tab_version, u64(1))
	tab.loading = true
	set_tab_state(r, tab)
	testing.expect_value(t, r.tab_version, u64(2))
	set_control_state(r, {contracts.BROWSER_HOLDER_AGENT, "inst_a"})
	set_control_state(r, {contracts.BROWSER_HOLDER_AGENT, "inst_a"})
	testing.expect_value(t, r.control_version, u64(1))
	set_cursor(r, {sid, 0.25, 0.5, contracts.BROWSER_CURSOR_CLICK})
	state := state_of(r)
	testing.expect(t, state.tab.url == "https://example.test/" && state.tab.loading && state.holder.kind == contracts.BROWSER_HOLDER_AGENT)
	testing.expect(t, state.cursor_version == 1 && state.cursor.x == 0.25 && state.cursor.kind == contracts.BROWSER_CURSOR_CLICK)

	list := list_owner(&reg, "alice")
	testing.expect_value(t, len(list), 1)
	if len(list) == 1 {
		testing.expect(t, list[0].session_id == sid && list[0].instance == "inst_a" && list[0].title == "Example" && list[0].control == contracts.BROWSER_HOLDER_AGENT)
	}
	testing.expect_value(t, len(list_owner(&reg, "carol")), 0)

	for _ in 0..<MAX_VIEWER_SOCKETS_PER_USER do testing.expect(t, viewer_socket_open(&reg, "alice"))
	testing.expect(t, !viewer_socket_open(&reg, "alice"))
	testing.expect(t, viewer_socket_open(&reg, "bob"))
	viewer_socket_close(&reg, "alice")
	testing.expect(t, viewer_socket_open(&reg, "alice"))
	viewer_socket_close(&reg, "bob")
	testing.expect(t, "bob" not_in reg.viewer_sockets)

	testing.expect(t, viewer_join(r, "view_a", 390, 844))
	testing.expect(t, viewer_resize(r, "view_a", 1024, 768))
	testing.expect(t, !viewer_resize(r, "view_missing", 1, 1))
	attach := attach_message(r)
	testing.expect(t, attach.max_width == 1024 && attach.max_height == 768)
}

// The backing an open asked for is the session's, also before the bridge's
// announce; a desktop session's frame pieces are dropped and acked.
@(test)
test_browser_sessions_backing :: proc(t: ^testing.T) {
	reg: Registry
	defer destroy(&reg)
	desk, stream := session_id_n(0), session_id_n(1)
	testing.expect_value(t, open_begin(&reg, desk, "cmd_d", "alice", "brg_a", 1, tick(0), contracts.BROWSER_BACKING_DESKTOP), Begin_Error.None)
	testing.expect_value(t, open_begin(&reg, stream, "cmd_s", "alice", "brg_a", 1, tick(0)), Begin_Error.None)
	testing.expect(t, command_result(&reg, result(desk, "cmd_d", true), "brg_a", 1))
	testing.expect(t, command_result(&reg, result(stream, "cmd_s", true), "brg_a", 1))
	views := list_owner(&reg, "alice")
	testing.expect(t, len(views) == 2)
	for v in views {
		testing.expect_value(t, v.backing, contracts.BROWSER_BACKING_DESKTOP if v.session_id == desk else contracts.BROWSER_BACKING_STREAM)
	}

	r := lookup_bridge(&reg, desk, "brg_a", 1)
	if !testing.expect(t, r != nil) do return
	testing.expect(t, viewer_join(r, "view_1", 0, 0))
	piece := contracts.Stream_Piece{desk, 7, 0, 1, contracts.BROWSER_MIME_JPEG, transmute([]byte)string("jpeg")}
	testing.expect_value(t, accept_piece(r, piece), i64(7))
	_, has_frame := viewer_next(r, "view_1")
	testing.expect(t, !has_frame, "no frame reaches a desktop session's viewers")
	// An announce without the member (an older bridge) reads as stream.
	set_backing(r, "")
	testing.expect_value(t, session_view(r).backing, contracts.BROWSER_BACKING_STREAM)
}
