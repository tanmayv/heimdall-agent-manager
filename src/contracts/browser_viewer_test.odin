package contracts

import "core:strings"
import "core:testing"

@(private = "file")
viewer_message :: proc(kind, payload: string) -> string {
	return strings.concatenate({`{"type":"`, kind, `","protocol_version":1,"payload":`, payload, `}`}, context.temp_allocator)
}

@(test)
test_browser_viewer_decode_accepts_each_request :: proc(t: ^testing.T) {
	m, ok := browser_viewer_decode(viewer_message("browser_viewer_ack", `{"frame_seq":7}`))
	ack, is_ack := m.(Browser_Viewer_Ack)
	testing.expect(t, ok && is_ack && ack.frame_seq == 7)
	m, ok = browser_viewer_decode(viewer_message("browser_viewer_input", `{"events":[{"kind":"pointer","action":"move","button":-1,"x":0.1,"y":0.9},{"kind":"text","text":"hi"}]}`))
	input, is_input := m.(Browser_Viewer_Input)
	testing.expect(t, ok && is_input && len(input.events) == 2)
	m, ok = browser_viewer_decode(viewer_message("browser_viewer_control", `{"action":"release"}`))
	_, is_control := m.(Browser_Viewer_Control)
	testing.expect(t, ok && is_control)
	m, ok = browser_viewer_decode(viewer_message("browser_viewer_navigate", `{"ref":"r-1","url":"https://example.test/a?b=c"}`))
	nav, is_nav := m.(Browser_Viewer_Navigate)
	testing.expect(t, ok && is_nav && nav.ref == "r-1" && nav.url == "https://example.test/a?b=c")
	m, ok = browser_viewer_decode(viewer_message("browser_viewer_history", `{"ref":"","action":"back"}`))
	_, is_history := m.(Browser_Viewer_History)
	testing.expect(t, ok && is_history)
	m, ok = browser_viewer_decode(viewer_message("browser_viewer_viewport", `{"max_width":390,"max_height":844,"visible":false}`))
	vp, is_vp := m.(Browser_Viewer_Viewport)
	testing.expect(t, ok && is_vp && vp.max_width == 390 && !vp.visible)
}

@(test)
test_browser_viewer_decode_rejects_malformed_requests :: proc(t: ^testing.T) {
	for raw in ([]string{
		viewer_message("browser_viewer_ack", `{"frame_seq":0}`),
		viewer_message("browser_viewer_ack", `{"frame_seq":9007199254740992}`),
		viewer_message("browser_viewer_ack", `{"frame_seq":1,"frame_seq":2}`),
		viewer_message("browser_viewer_ack", `{"frame_seq":1,"extra":1}`),
		viewer_message("browser_viewer_input", `{"events":[]}`),
		viewer_message("browser_viewer_input", `{"events":[{"kind":"pointer","action":"down","button":0,"x":2,"y":0}]}`),
		viewer_message("browser_viewer_control", `{"action":"steal"}`),
		viewer_message("browser_viewer_navigate", `{"ref":"","url":"file:///etc/passwd"}`),
		viewer_message("browser_viewer_navigate", `{"ref":"","url":"javascript:alert(1)"}`),
		viewer_message("browser_viewer_navigate", `{"ref":"has space","url":"https://example.test/"}`),
		viewer_message("browser_viewer_history", `{"ref":"","action":"home"}`),
		viewer_message("browser_viewer_viewport", `{"max_width":-1,"max_height":0,"visible":true}`),
		viewer_message("browser_viewer_viewport", `{"max_width":1,"max_height":1}`),
		viewer_message("browser_open", `{"session_id":"x"}`),
		`{"type":"browser_viewer_ack","protocol_version":2,"payload":{"frame_seq":1}}`,
		`{"type":"browser_viewer_ack","payload":{"frame_seq":1}}`,
		"not json",
	}) {
		_, ok := browser_viewer_decode(raw)
		testing.expectf(t, !ok, "accepted %s", raw)
	}
}

@(test)
test_browser_viewer_encoders_use_the_envelope :: proc(t: ^testing.T) {
	hello := string(browser_viewer_encode_hello({"abcdef0123456789abcdef0123456789", "view_1", "brg_a", "", BROWSER_BACKING_DESKTOP}, context.temp_allocator))
	testing.expect(t, strings.contains(hello, `"backing":"desktop"`))
	testing.expect(t, strings.has_prefix(hello, `{"type":"browser_viewer_hello","protocol_version":1,"payload":{`))
	state := string(browser_viewer_encode_control_state({BROWSER_CONTROL_VIEW_YOU}, context.temp_allocator))
	testing.expect(t, strings.contains(state, `"control":"you"`))
	result := string(browser_viewer_encode_result({"r1", BROWSER_VIEWER_COMMAND_NAVIGATE, false, "navigation_failed"}, context.temp_allocator))
	testing.expect(t, strings.contains(result, `"ref":"r1"`) && strings.contains(result, `"ok":false`))
	ended := string(browser_viewer_encode_ended({BROWSER_VIEWER_END_BRIDGE_OFFLINE}, context.temp_allocator))
	testing.expect(t, strings.contains(ended, `"reason":"bridge_offline"`))
}
