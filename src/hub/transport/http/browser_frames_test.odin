package http

import "base:runtime"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import browser "odin_test:hub/service/browser"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"

@(private = "file")
BROWSER_TEST_SESSION :: "abcdef0123456789abcdef0123456789"
@(private = "file")
BROWSER_TEST_BRIDGE :: "brg_browser_a"

@(private = "file")
browser_test_piece :: proc(seq: u64, index, count: u16, data: string) -> []byte {
	return contracts.browser_encode_frame_piece({BROWSER_TEST_SESSION, seq, index, count, contracts.BROWSER_MIME_JPEG, transmute([]byte)data}, context.temp_allocator)
}

@(test)
test_browser_frames_relay_between_bridge_and_viewers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	registry: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&registry)
	h := Bridge_Handlers{bridge_runtime_registry = &registry}
	defer browser_frames_destroy(&h)
	bridge, bridge_ok := stream_test_pair(t)
	if !bridge_ok do return
	defer stream_test_pair_close(bridge)
	hello, connected, _ := bridge_runtime.runtime_accept_hello(&registry, BROWSER_TEST_BRIDGE, bridge_runtime.PROTOCOL_VERSION, "", owner_user_id = "alice")
	if !testing.expect(t, connected) do return
	project.bridge_runtime_registry_set_command_socket(&registry, BROWSER_TEST_BRIDGE, bridge.hub, hello.generation)
	gen := hello.generation

	// Another owner's announce is ignored; frames for unknown sessions too.
	other_owner := contracts.browser_encode(contracts.Browser_Session_Announce{BROWSER_TEST_SESSION, "bob", "", ""}, context.temp_allocator)
	browser_bridge_text(&h, BROWSER_TEST_BRIDGE, gen, string(other_owner))
	testing.expect(t, !browser_viewer_join(&h, "bob", BROWSER_TEST_SESSION, "v1", 0, 0))
	announce := contracts.browser_encode(contracts.Browser_Session_Announce{BROWSER_TEST_SESSION, "alice", "", ""}, context.temp_allocator)
	browser_bridge_text(&h, BROWSER_TEST_BRIDGE, gen, string(announce))
	testing.expect(t, !browser_viewer_join(&h, "bob", BROWSER_TEST_SESSION, "v1", 0, 0), "only the owner may view")

	testing.expect(t, browser_viewer_join(&h, "alice", BROWSER_TEST_SESSION, "v1", 390, 844))
	attach := secure_form_test_read_text(bridge.peer)
	testing.expectf(t, strings.contains(attach, `"type":"browser_attach"`) && strings.contains(attach, `"max_width":390`) && strings.contains(attach, `"max_height":844`), "attach: %s", attach)

	browser_bridge_frame_piece(&h, BROWSER_TEST_BRIDGE, gen + 1, browser_test_piece(1, 0, 1, "stale")) // Old connection: ignored.
	browser_bridge_frame_piece(&h, BROWSER_TEST_BRIDGE, gen, browser_test_piece(1, 0, 2, "fra"))
	browser_bridge_frame_piece(&h, BROWSER_TEST_BRIDGE, gen, browser_test_piece(1, 1, 2, "me"))
	frame, ok := browser_viewer_next_frame(&h, "alice", BROWSER_TEST_SESSION, "v1")
	testing.expect(t, ok && frame.seq == 1 && string(frame.data) == "frame")
	delete(frame.data)
	_, ok = browser_viewer_next_frame(&h, "bob", BROWSER_TEST_SESSION, "v1")
	testing.expect(t, !ok)

	browser_viewer_ack(&h, "alice", BROWSER_TEST_SESSION, "v1", 1)
	ack := secure_form_test_read_text(bridge.peer)
	testing.expectf(t, strings.contains(ack, `"type":"browser_frame_ack"`) && strings.contains(ack, `"frame_seq":1`), "ack: %s", ack)

	// A re-announce while viewers are joined re-sends attach: the bridge
	// forgets its viewers with the Hub connection.
	browser_bridge_text(&h, BROWSER_TEST_BRIDGE, gen, string(announce))
	reattach := secure_form_test_read_text(bridge.peer)
	testing.expectf(t, strings.contains(reattach, `"type":"browser_attach"`) && strings.contains(reattach, `"max_width":390`), "reattach: %s", reattach)

	// A broken frame is acked to the bridge by the Hub itself.
	browser_bridge_frame_piece(&h, BROWSER_TEST_BRIDGE, gen, browser_test_piece(2, 1, 2, "tail"))
	ack = secure_form_test_read_text(bridge.peer)
	testing.expectf(t, strings.contains(ack, `"frame_seq":2`), "self ack: %s", ack)

	browser_viewer_leave(&h, "alice", BROWSER_TEST_SESSION, "v1")
	detach := secure_form_test_read_text(bridge.peer)
	testing.expectf(t, strings.contains(detach, `"type":"browser_detach"`), "detach: %s", detach)

	ended := contracts.browser_encode(contracts.Browser_Session_Ended{BROWSER_TEST_SESSION, "closed"}, context.temp_allocator)
	browser_bridge_text(&h, BROWSER_TEST_BRIDGE, gen, string(ended))
	testing.expect(t, !browser_viewer_join(&h, "alice", BROWSER_TEST_SESSION, "v2", 0, 0), "ended session")

	browser_bridge_text(&h, BROWSER_TEST_BRIDGE, gen, string(announce))
	browser_bridge_disconnected(&h, BROWSER_TEST_BRIDGE, gen)
	testing.expect(t, !browser_viewer_join(&h, "alice", BROWSER_TEST_SESSION, "v3", 0, 0), "pruned with its bridge connection")

	// A session whose bridge connection is gone: the attach cannot be sent,
	// so the join is rolled back and a retry is not refused as a duplicate.
	{
		context.allocator = runtime.heap_allocator() // Relays are heap-owned, as in browser_bridge_text.
		_ = browser.announce(&h.browser_frames, BROWSER_TEST_SESSION, "alice", BROWSER_TEST_BRIDGE, gen + 7)
	}
	testing.expect(t, !browser_viewer_join(&h, "alice", BROWSER_TEST_SESSION, "v4", 0, 0), "attach not sent")
	testing.expect_value(t, len(h.browser_frames.relays[BROWSER_TEST_SESSION].viewers), 0)
}
