#+build !windows
package main

import "base:runtime"

import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

@(test)
test_stream_titles_are_readable_and_do_not_expose_data_urls :: proc(t: ^testing.T) {
	testing.expect_value(t, stream_cdp_title("  DaTa:text/html,<h1>private fixture</h1>"), "Data URL tab")
	testing.expect_value(t, stream_cdp_title(""), "Browser tab")
	testing.expect_value(t, stream_cdp_title("  A short title  "), "A short title")
	testing.expect_value(t, stream_cdp_title("Visible title\nHidden suffix"), "Visible title…")
	prefix := strings.repeat("🙂", 49, context.temp_allocator)
	long := strings.concatenate({prefix, "🙂 tail"}, context.temp_allocator)
	testing.expect_value(t, stream_cdp_title(long), strings.concatenate({prefix, "…"}, context.temp_allocator))
}

@(test)
test_stream_profile_identity_and_port :: proc(t: ^testing.T) {
	profile := "/fixture/bridge-one"
	other := "/fixture/bridge-two"
	port := stream_profile_port(profile, 0)
	testing.expect(t, port >= 20000 && port <= 59999)
	testing.expect_value(t, port, stream_profile_port(profile, 0))
	testing.expect(t, port != stream_profile_port(other, 0))
	testing.expect_value(t, stream_profile_port(profile, 47222), u16(47222))
	testing.expect(t, stream_cdp_identity_matches({"chromium", "--user-data-dir", profile}, profile))
	testing.expect(t, !stream_cdp_identity_matches({"chromium", "--user-data-dir=/fixture/bridge-two"}, profile))
	testing.expect(t, !stream_cdp_identity_matches({"chromium", "--user-data-dir=/fixture/bridge-one", "--user-data-dir=/fixture/bridge-two"}, profile))
	testing.expect(t, !stream_cdp_identity_matches({"chromium", "--remote-debugging-port=9222"}, profile))
}

// ---- `ham-ctl stream share` over browser sessions --------------------------

@(private = "file")
stream_test_sent: [dynamic]string

@(private = "file")
stream_test_record :: proc(_: ^ws.Connection, message: contracts.Browser_Message) -> bool {
	encoded := contracts.browser_encode(message, runtime.heap_allocator())
	if encoded == nil do return false
	append(&stream_test_sent, string(encoded))
	return true
}

@(private = "file")
stream_test_idle :: proc() {}

// Stands in for the session worker: the tab attaches at once.
@(private = "file")
stream_test_start_attached :: proc(s: ^Browser_Session) -> ^thread.Thread {
	s.opened, s.announce_pending = true, true // Called under browser_mu.
	return thread.create_and_start(stream_test_idle)
}

// Stands in for a worker that never finishes attaching.
@(private = "file")
stream_test_start_stuck :: proc(_: ^Browser_Session) -> ^thread.Thread {
	return thread.create_and_start(stream_test_idle)
}

@(private = "file")
stream_test_live :: proc(instance: string, _: int) -> bool { return instance != "inst_gone" }

@(private = "file")
stream_test_session :: proc(id: string) -> ^Browser_Session {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	return browser_find_locked(id)
}

@(test)
test_stream_share_adopts_tab_as_browser_session :: proc(t: ^testing.T) {
	sync.mutex_lock(&browser_test_registry_mu) // Browser session globals.
	defer sync.mutex_unlock(&browser_test_registry_mu)
	defer {
		browser_connection(false)
		sync.mutex_lock(&browser_mu)
		for &slot in browser_sessions {
			if slot == nil do continue
			if slot.worker != nil { thread.join(slot.worker); thread.destroy(slot.worker) }
			browser_session_free(slot)
			slot = nil
		}
		sync.mutex_unlock(&browser_mu)
		for m in stream_test_sent do delete(m, runtime.heap_allocator())
		delete(stream_test_sent)
		stream_test_sent = nil
	}

	testing.expect_value(t, stream_share_link("https://ui.test/", "0123456789abcdef0123456789abcdef"),
		"https://ui.test/#/streams/0123456789abcdef0123456789abcdef")

	// Without a Hub connection nothing is shared.
	browser_connection(false)
	_, code := stream_share_session("owner_1", "inst_a", 1, "tab-a", stream_test_start_attached)
	testing.expect_value(t, code, "unavailable")

	browser_connection(true)
	id_a, code_a := stream_share_session("owner_1", "inst_a", 1, "tab-a", stream_test_start_attached)
	if !testing.expect_value(t, code_a, "") do return
	testing.expect(t, contracts.stream_id_valid(id_a), id_a)
	s := stream_test_session(id_a)
	if !testing.expect(t, s != nil && s.adopted && s.target == "tab-a" && s.instance == "inst_a" && s.run_count == 1) do return

	// Sharing the same tab again, from any agent of the owner, joins the share.
	id_join, code_join := stream_share_session("owner_1", "inst_b", 4, "tab-a", stream_test_start_attached)
	testing.expect_value(t, code_join, "")
	testing.expect_value(t, id_join, id_a)
	id_b, code_b := stream_share_session("owner_1", "inst_gone", 2, "tab-b", stream_test_start_attached)
	testing.expect_value(t, code_b, "")
	testing.expect(t, id_b != id_a)

	// The Hub learns about adopted sessions from the announce, with the agent instance.
	browser_hub_drain(nil, stream_test_record)
	announced := 0
	for m in stream_test_sent {
		if strings.contains(m, `"type":"browser_session_announce"`) && strings.contains(m, id_a) && strings.contains(m, `"instance":"inst_a"`) do announced += 1
		testing.expect(t, !strings.contains(m, `"type":"browser_command_result"`), m) // No Hub command, no result.
	}
	testing.expect_value(t, announced, 1)

	// Only the sharing instance, in its sharing run, can stop the share.
	testing.expect(t, !stream_share_stop(id_a, "inst_b", 4))
	testing.expect(t, !stream_share_stop(id_a, "inst_a", 2))
	testing.expect(t, !stream_share_stop("ffffffffffffffffffffffffffffffff", "inst_a", 1))
	testing.expect(t, stream_share_stop(id_a, "inst_a", 1))
	testing.expect(t, !stream_share_stop(id_a, "inst_a", 1), "a stopped share cannot be stopped again")
	sync.mutex_lock(&browser_mu)
	testing.expect_value(t, s.end_reason, "closed")
	stop_queued := len(s.commands) == 1 && s.commands[0].action == "close" && s.commands[0].command_id == ""
	joined_after_stop := browser_share_find_locked("owner_1", "tab-a")
	sync.mutex_unlock(&browser_mu)
	testing.expect(t, stop_queued, "stop asks the worker to detach (close of an adopted tab)")
	testing.expect(t, joined_after_stop == s, "the session stays findable until the worker ends it")

	// A share whose agent instance stopped ends.
	stream_share_sweep(stream_test_live)
	sb := stream_test_session(id_b)
	if testing.expect(t, sb != nil) {
		sync.mutex_lock(&browser_mu)
		testing.expect_value(t, sb.end_reason, "instance_ended")
		sync.mutex_unlock(&browser_mu)
	}

	// A tab that never attaches is given up after the timeout.
	_, code_stuck := stream_share_session("owner_1", "inst_a", 1, "tab-c", stream_test_start_stuck, 50 * time.Millisecond)
	testing.expect_value(t, code_stuck, "source_error")
	sync.mutex_lock(&browser_mu)
	stuck: ^Browser_Session
	for c in browser_sessions do if c != nil && c.target == "tab-c" do stuck = c
	testing.expect(t, stuck != nil && stuck.end_reason == "source_error")
	sync.mutex_unlock(&browser_mu)
}
