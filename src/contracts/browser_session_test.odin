package contracts

import "core:strings"
import "core:testing"

@(private = "file")
TEST_BROWSER_ID :: "0123456789abcdef0123456789abcdef"
@(private = "file")
TEST_BROWSER_STATE :: `{"type":"browser_tab_state","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","url":"https://example.com/","title":"Example","loading":false,"can_go_back":true,"can_go_forward":false}}`

// Messages hold slices (input events), so compare canonical encodings.
@(private = "file")
browser_round_trip :: proc(t: ^testing.T, want: Browser_Message, loc := #caller_location) {
	raw := browser_encode(want, context.temp_allocator)
	if !testing.expect(t, raw != nil, browser_message_type(want), loc = loc) do return
	testing.expect(t, strings.contains(string(raw), browser_message_type(want)), "type tag", loc = loc)
	got, ok := browser_decode(string(raw))
	if !testing.expect(t, ok, string(raw), loc = loc) do return
	testing.expect(t, browser_message_type(got) == browser_message_type(want), loc = loc)
	again := browser_encode(got, context.temp_allocator)
	testing.expect(t, string(again) == string(raw), string(raw), loc = loc)
}

@(test)
test_browser_messages_round_trip :: proc(t: ^testing.T) {
	events := [?]Stream_Input_Event{
		Stream_Input_Pointer{"down", 0, 0.25, 0.75, 1},
		Stream_Input_Wheel{0, -120, 0.5, 0.5},
		Stream_Input_Key{"down", "Enter", "Enter", 2},
		Stream_Input_Text{"héllo"},
	}
	messages := [?]Browser_Message{
		Browser_Open{TEST_BROWSER_ID, "cmd_1", "owner_1", "", "https://example.com/a?b=c#d", ""},
		Browser_Open{TEST_BROWSER_ID, "cmd_1", "owner_1", "inst_1", "about:blank", ""},
		Browser_Navigate{TEST_BROWSER_ID, "cmd_2", "http://localhost:5173/"},
		Browser_History{TEST_BROWSER_ID, "cmd_3", BROWSER_HISTORY_BACK},
		Browser_History{TEST_BROWSER_ID, "cmd_3", BROWSER_HISTORY_FORWARD},
		Browser_History{TEST_BROWSER_ID, "cmd_3", BROWSER_HISTORY_RELOAD},
		Browser_Close{TEST_BROWSER_ID, "cmd_4"},
		Browser_Attach{TEST_BROWSER_ID, 0, 0},
		Browser_Attach{TEST_BROWSER_ID, 390, 844},
		Browser_Attach{TEST_BROWSER_ID, BROWSER_MAX_ATTACH_DIMENSION, BROWSER_MAX_ATTACH_DIMENSION},
		Browser_Detach{TEST_BROWSER_ID},
		Browser_Frame_Ack{TEST_BROWSER_ID, 1},
		Browser_Frame_Ack{TEST_BROWSER_ID, BROWSER_MAX_FRAME_SEQ},
		Browser_Control{TEST_BROWSER_ID, {BROWSER_HOLDER_VIEWER, "view_1"}, BROWSER_CONTROL_TAKE},
		Browser_Control{TEST_BROWSER_ID, {BROWSER_HOLDER_AGENT, "inst_1"}, BROWSER_CONTROL_RELEASE},
		Browser_Input{TEST_BROWSER_ID, "view_1", events[:]},
		Browser_Command_Result{TEST_BROWSER_ID, "cmd_1", true, ""},
		Browser_Command_Result{TEST_BROWSER_ID, "cmd_1", false, "browser_unavailable"},
		Browser_Session_Announce{TEST_BROWSER_ID, "owner_1", "inst_1", ""},
		Browser_Session_Announce{TEST_BROWSER_ID, "owner_1", "", BROWSER_BACKING_DESKTOP},
		Browser_Open{TEST_BROWSER_ID, "cmd_1", "owner_1", "", "https://example.com/", BROWSER_BACKING_DESKTOP},
		Browser_Tab_State{TEST_BROWSER_ID, "https://example.com/", "Example \"title\" 漢", true, true, false},
		Browser_Tab_State{TEST_BROWSER_ID, "", "", false, false, false},
		Browser_Control_State{TEST_BROWSER_ID, {BROWSER_HOLDER_NONE, ""}},
		Browser_Control_State{TEST_BROWSER_ID, {BROWSER_HOLDER_AGENT, "inst_1"}},
		Browser_Cursor{TEST_BROWSER_ID, 0.5, 1, BROWSER_CURSOR_CLICK},
		Browser_Cursor{TEST_BROWSER_ID, 0, 0.125, BROWSER_CURSOR_MOVE},
		Browser_Session_Ended{TEST_BROWSER_ID, "tab_closed"},
	}
	for m in messages do browser_round_trip(t, m)
	wire, ok := browser_decode(TEST_BROWSER_STATE)
	state, is_state := wire.(Browser_Tab_State)
	testing.expect(t, ok && is_state && state.url == "https://example.com/" && state.can_go_back && !state.can_go_forward)
}

@(test)
test_browser_encode_rejects_invalid :: proc(t: ^testing.T) {
	bad := [?]Browser_Message{
		Browser_Open{"0123", "cmd", "owner", "", "https://example.com", ""},
		Browser_Open{TEST_BROWSER_ID, "", "owner", "", "https://example.com", ""},
		Browser_Open{TEST_BROWSER_ID, "cmd", "owner", "bad id", "https://example.com", ""},
		Browser_Open{TEST_BROWSER_ID, "cmd", "owner", "", "file:///etc/passwd", ""},
		Browser_Open{TEST_BROWSER_ID, "cmd", "owner", "", "https://example.com", "webview"},
		Browser_Session_Announce{TEST_BROWSER_ID, "owner", "", "native"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "javascript:alert(1)"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "chrome://settings"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "data:text/html,hi"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "https://"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "https:///path"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "https://exa mple.com"},
		Browser_Navigate{TEST_BROWSER_ID, "cmd", "https://example.com/é"},
		Browser_History{TEST_BROWSER_ID, "cmd", "home"},
		Browser_Frame_Ack{TEST_BROWSER_ID, 0},
		Browser_Attach{TEST_BROWSER_ID, -1, 0},
		Browser_Attach{TEST_BROWSER_ID, 0, BROWSER_MAX_ATTACH_DIMENSION + 1},
		Browser_Frame_Ack{TEST_BROWSER_ID, BROWSER_MAX_FRAME_SEQ + 1},
		Browser_Control{TEST_BROWSER_ID, {BROWSER_HOLDER_NONE, ""}, BROWSER_CONTROL_TAKE},
		Browser_Control{TEST_BROWSER_ID, {BROWSER_HOLDER_VIEWER, ""}, BROWSER_CONTROL_TAKE},
		Browser_Control{TEST_BROWSER_ID, {BROWSER_HOLDER_VIEWER, "view_1"}, "steal"},
		Browser_Input{TEST_BROWSER_ID, "view_1", nil},
		Browser_Command_Result{TEST_BROWSER_ID, "cmd", true, "invalid"},
		Browser_Command_Result{TEST_BROWSER_ID, "cmd", false, ""},
		Browser_Command_Result{TEST_BROWSER_ID, "cmd", false, "teapot"},
		Browser_Tab_State{TEST_BROWSER_ID, "https://example.com/\n", "", false, false, false},
		Browser_Tab_State{TEST_BROWSER_ID, "", "bad\x01title", false, false, false},
		Browser_Tab_State{TEST_BROWSER_ID, "", strings.repeat("a", BROWSER_MAX_TITLE_BYTES + 1, context.temp_allocator), false, false, false},
		Browser_Tab_State{TEST_BROWSER_ID, strings.repeat("a", BROWSER_MAX_URL_BYTES + 1, context.temp_allocator), "", false, false, false},
		Browser_Control_State{TEST_BROWSER_ID, {BROWSER_HOLDER_NONE, "x"}},
		Browser_Cursor{TEST_BROWSER_ID, 1.5, 0, BROWSER_CURSOR_MOVE},
		Browser_Cursor{TEST_BROWSER_ID, 0, 0, "drag"},
		Browser_Session_Ended{TEST_BROWSER_ID, "bored"},
	}
	for m, i in bad {
		testing.expectf(t, browser_encode(m, context.temp_allocator) == nil, "case %d should not encode", i)
	}
}

@(test)
test_browser_decode_rejects_invalid_shapes :: proc(t: ^testing.T) {
	cases := [?][2]string{
		{`"protocol_version":1`, `"protocol_version":2`},
		{`"protocol_version":1`, `"protocol_version":1.0`},
		{`"protocol_version":1`, `"protocol_version":1,"extra":true`},
		{`"protocol_version":1`, `"protocol_version":1,"type":"browser_tab_state"`},
		{"browser_tab_state", "stream_tab_state"},
		{"0123456789abcdef", "0123456789ABCDEF"},
		{`"loading":false`, `"loading":0`},
		{`"loading":false`, `"loading":false,"loading":true`},
		{`"title":"Example"`, `"title":"\u0085"`},
		{`"title":"Example"`, `"title":"\ud800"`},
		{`"title":"Example"`, `"titel":"Example"`},
		{`"url":"https://example.com/"`, `"url":null`},
		{`"can_go_forward":false`, `"can_go_forward":false,"extra":1`},
	}
	for parts in cases {
		raw, replaced := strings.replace_all(TEST_BROWSER_STATE, parts[0], parts[1], context.temp_allocator)
		_, ok := browser_decode(raw)
		testing.expect(t, replaced && !ok, parts[1])
	}
	bad := [?]string{
		"{}", "", "[]", TEST_BROWSER_STATE + "{}", TEST_BROWSER_STATE + "\x00",
		strings.concatenate({TEST_BROWSER_STATE, strings.repeat(" ", BROWSER_MAX_MESSAGE_BYTES, context.temp_allocator)}, context.temp_allocator),
		`{"type":"browser_frame_ack","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","frame_seq":0}}`,
		`{"type":"browser_frame_ack","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","frame_seq":9007199254740992}}`,
		`{"type":"browser_frame_ack","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","frame_seq":18446744073709551617}}`,
		`{"type":"browser_frame_ack","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","frame_seq":1.5}}`,
		`{"type":"browser_open","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","command_id":"c","owner":"o","instance":"","url":"file:///etc/passwd"}}`,
		`{"type":"browser_open","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","command_id":"c","owner":"o","url":"https://example.com"}}`,
		`{"type":"browser_control","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","holder":{"kind":"viewer","id":"v","x":1},"action":"take"}}`,
		`{"type":"browser_control","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","holder":"viewer","action":"take"}}`,
		`{"type":"browser_cursor","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","x":1e999,"y":0,"kind":"move"}}`,
		`{"type":"browser_cursor","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","x":-0.1,"y":0,"kind":"move"}}`,
		`{"type":"browser_input","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","viewer":"v","events":[]}}`,
		`{"type":"browser_input","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","viewer":"v","events":[{"kind":"text","text":"a","text":"b"}]}}`,
		`{"type":"browser_input","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","viewer":"v","events":[{"kind":"pointer","action":"tap","button":0,"x":0,"y":0}]}}`,
		`{"type":"browser_session_ended","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","reason":"stopped"}}`,
		`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef"}}`,
		`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","max_width":800}}`,
		`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","max_width":800.5,"max_height":600}}`,
		`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","max_width":"800","max_height":600}}`,
		`{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","max_width":800,"max_height":600,"max_height":700}}`,
	}
	for raw in bad {
		_, ok := browser_decode(raw)
		testing.expect(t, !ok, raw)
	}
	good_input := `{"type":"browser_input","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","viewer":"v","events":[{"kind":"pointer","action":"move","button":-1,"x":0.5,"y":1}]}}`
	msg, ok := browser_decode(good_input)
	input, is_input := msg.(Browser_Input)
	testing.expect(t, ok && is_input && len(input.events) == 1)
}

@(test)
test_browser_control_arbitration :: proc(t: ^testing.T) {
	none := Browser_Holder{BROWSER_HOLDER_NONE, ""}
	alice := Browser_Holder{BROWSER_HOLDER_VIEWER, "view_a"}
	bob := Browser_Holder{BROWSER_HOLDER_VIEWER, "view_b"}
	agent := Browser_Holder{BROWSER_HOLDER_AGENT, "inst_1"}
	other_agent := Browser_Holder{BROWSER_HOLDER_AGENT, "inst_2"}
	take :: proc(h: Browser_Holder) -> Browser_Control { return {TEST_BROWSER_ID, h, BROWSER_CONTROL_TAKE} }
	release :: proc(h: Browser_Holder) -> Browser_Control { return {TEST_BROWSER_ID, h, BROWSER_CONTROL_RELEASE} }

	s, ok := browser_control_apply(none, take(agent))
	testing.expect(t, ok && s == agent, "agent takes unclaimed control")
	s, ok = browser_control_apply(agent, take(other_agent))
	testing.expect(t, !ok && s == agent, "agents do not preempt each other")
	s, ok = browser_control_apply(agent, take(alice))
	testing.expect(t, ok && s == alice, "a person preempts the agent")
	s, ok = browser_control_apply(alice, take(agent))
	testing.expect(t, !ok && s == alice, "the agent never preempts a person")
	s, ok = browser_control_apply(alice, take(bob))
	testing.expect(t, ok && s == bob, "the latest person to take holds control")
	s, ok = browser_control_apply(bob, release(alice))
	testing.expect(t, !ok && s == bob, "only the holder releases")
	s, ok = browser_control_apply(bob, release(bob))
	testing.expect(t, ok && s == none)
	s, ok = browser_control_apply({}, take(agent))
	testing.expect(t, ok && s == agent, "zero value is unclaimed")

	testing.expect(t, browser_control_view(alice, "view_a") == "you")
	testing.expect(t, browser_control_view(alice, "view_b") == "another-viewer")
	testing.expect(t, browser_control_view(alice, "") == "another-viewer")
	testing.expect(t, browser_control_view(agent, "view_a") == "agent")
	testing.expect(t, browser_control_view(none, "view_a") == "unclaimed")
	testing.expect(t, browser_input_allowed(alice, "view_a"))
	testing.expect(t, !browser_input_allowed(alice, "view_b"))
	testing.expect(t, !browser_input_allowed(agent, "inst_1"))
	testing.expect(t, !browser_input_allowed(none, ""))
}

@(test)
test_browser_frame_piece_round_trip :: proc(t: ^testing.T) {
	data := [?]byte{0xff, 0xd8, 0xff, 0xd9}
	piece := Stream_Piece{TEST_BROWSER_ID, 7, 0, 1, BROWSER_MIME_JPEG, data[:]}
	raw := browser_encode_frame_piece(piece, context.temp_allocator)
	if !testing.expect(t, raw != nil) do return
	testing.expect(t, raw[0] == BROWSER_WIRE_KIND_FRAME)
	got, ok := browser_decode_frame_piece(raw)
	testing.expect(t, ok && got.stream_id == TEST_BROWSER_ID && got.frame_seq == 7 && string(got.data) == string(data[:]))
	_, stream_ok := stream_decode_piece(raw)
	testing.expect(t, !stream_ok, "browser frames are not stream pieces")
	_, browser_ok := browser_decode_frame_piece(stream_encode_piece(piece, context.temp_allocator))
	testing.expect(t, !browser_ok, "stream pieces are not browser frames")
	piece.frame_seq = 0
	testing.expect(t, browser_encode_frame_piece(piece, context.temp_allocator) == nil)
	piece.frame_seq = u64(BROWSER_MAX_FRAME_SEQ) + 1
	testing.expect(t, browser_encode_frame_piece(piece, context.temp_allocator) == nil)
}

@(test)
test_browser_frame_size_clamps :: proc(t: ^testing.T) {
	cases := [?][4]int{
		{0, 0, BROWSER_DEFAULT_WIDTH, BROWSER_DEFAULT_HEIGHT},
		{390, 844, 390, 844},
		{1, 10, BROWSER_MIN_FRAME_DIMENSION, BROWSER_MIN_FRAME_DIMENSION},
		{3840, 2160, BROWSER_MAX_WIDTH, BROWSER_MAX_HEIGHT},
		{0, 600, BROWSER_DEFAULT_WIDTH, 600},
		{BROWSER_MAX_ATTACH_DIMENSION, 0, BROWSER_MAX_WIDTH, BROWSER_DEFAULT_HEIGHT},
	}
	for c in cases {
		w, h := browser_frame_size(c[0], c[1])
		testing.expectf(t, w == c[2] && h == c[3], "%v -> %dx%d", c, w, h)
	}
	raw := `{"type":"browser_attach","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","max_width":1024,"max_height":768}}`
	message, ok := browser_decode(raw)
	attach, is_attach := message.(Browser_Attach)
	testing.expect(t, ok && is_attach && attach.max_width == 1024 && attach.max_height == 768)
}

// Stream sessions keep their wire format (no backing member); desktop
// sessions carry backing "desktop", and nothing else is accepted there.
@(test)
test_browser_backing_on_the_wire :: proc(t: ^testing.T) {
	stream := string(browser_encode(Browser_Open{TEST_BROWSER_ID, "cmd_1", "owner_1", "", "about:blank", BROWSER_BACKING_STREAM}, context.temp_allocator))
	testing.expect_value(t, stream, `{"type":"browser_open","protocol_version":1,"payload":{"session_id":"0123456789abcdef0123456789abcdef","command_id":"cmd_1","owner":"owner_1","instance":"","url":"about:blank"}}`)
	legacy := string(browser_encode(Browser_Session_Announce{TEST_BROWSER_ID, "owner_1", "", ""}, context.temp_allocator))
	testing.expect(t, !strings.contains(legacy, "backing"), legacy)
	desktop := string(browser_encode(Browser_Session_Announce{TEST_BROWSER_ID, "owner_1", "", BROWSER_BACKING_DESKTOP}, context.temp_allocator))
	testing.expect(t, strings.contains(desktop, `"backing":"desktop"`), desktop)

	// A message without the member is a stream session.
	got, ok := browser_decode(stream)
	open, is_open := got.(Browser_Open)
	testing.expect(t, ok && is_open && open.backing == BROWSER_BACKING_STREAM)
	got, ok = browser_decode(desktop)
	announce, is_announce := got.(Browser_Session_Announce)
	testing.expect(t, ok && is_announce && announce.backing == BROWSER_BACKING_DESKTOP)

	for raw in ([?]string{
		strings.concatenate({stream[:len(stream) - 2], `,"backing":"stream"}}`}, context.temp_allocator),
		strings.concatenate({stream[:len(stream) - 2], `,"backing":"webview"}}`}, context.temp_allocator),
		strings.concatenate({stream[:len(stream) - 2], `,"backing":null}}`}, context.temp_allocator),
		strings.concatenate({stream[:len(stream) - 2], `,"backing":"desktop","backing":"desktop"}}`}, context.temp_allocator),
		strings.concatenate({desktop[:len(desktop) - 2], `,"extra":1}}`}, context.temp_allocator),
	}) {
		_, accepted := browser_decode(raw)
		testing.expectf(t, !accepted, "accepted %s", raw)
	}
	testing.expect_value(t, browser_backing_name(""), BROWSER_BACKING_STREAM)
	testing.expect_value(t, browser_backing_name(BROWSER_BACKING_DESKTOP), BROWSER_BACKING_DESKTOP)
}
