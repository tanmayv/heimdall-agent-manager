#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

@(private = "file")
Stream_Events :: struct { mu: sync.Mutex, list: [dynamic]string }
@(private = "file")
stream_events: Stream_Events

@(private = "file")
stream_observe :: proc(kind, instance_id, decision, detail: string) {
	if !strings.has_prefix(instance_id, "inst_mr1_") do return
	sync.lock(&stream_events.mu)
	defer sync.unlock(&stream_events.mu)
	append(&stream_events.list, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), runtime.heap_allocator()))
}

@(private = "file")
stream_events_reset :: proc() {
	sync.lock(&stream_events.mu)
	defer sync.unlock(&stream_events.mu)
	if stream_events.list == nil do stream_events.list = make([dynamic]string, runtime.heap_allocator())
	for e in stream_events.list do delete(e, runtime.heap_allocator())
	clear(&stream_events.list)
}

// stream_events_wait polls until an event with prefix (and containing text)
// arrives, or the timeout passes.
@(private = "file")
stream_events_wait :: proc(prefix, contains: string, timeout := 3 * time.Second) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		if stream_events_count(prefix, contains) > 0 do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(private = "file")
stream_events_count :: proc(prefix, contains: string) -> int {
	sync.lock(&stream_events.mu)
	defer sync.unlock(&stream_events.mu)
	n := 0
	for e in stream_events.list do if strings.has_prefix(e, prefix) && strings.contains(e, contains) do n += 1
	return n
}

@(private = "file")
LOOPBACK :: [4]u8{127, 0, 0, 1}

@(private = "file")
stream_dial_and_prove :: proc(port: int, secret: ^sandboxchan.Stream_Secret, instance, tok: string) -> (local_socket.Socket, bool) {
	c, dialed := sandboxchan.stream_dial(LOOPBACK, port, time.Second)
	if !dialed do return local_socket.INVALID_SOCKET, false
	ok, _ := sandboxchan.stream_handshake_client(c, secret, instance, tok, sandboxchan.stream_deadline(time.Second))
	if !ok {
		local_socket.close(c)
		return local_socket.INVALID_SOCKET, false
	}
	return c, true
}

@(private = "file")
stream_wait_live :: proc(instance: string, want: bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second {
		if bridge_sandbox_channel_live(instance) == want do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

// A dialer without the secret is refused and audited; the genuine launcher
// then authenticates, the stream becomes the channel (ready event, ham-ctl
// frames served under the sandbox profile), and the listener is gone: a
// second connection is refused by the kernel.
@(test)
test_sandbox_stream_adopts_only_the_authenticated_dialer :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_ok")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_ok", chain_id = "chain_mr1", project_id = "proj_mr1", token_hash = "k1", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_channel_close("inst_mr1_ok")
	port, secret, opened := bridge_sandbox_stream_open("inst_mr1_ok", "k1", "chain_mr1", "proj_mr1")
	if !testing.expect(t, opened && port > 0, "listener open") do return

	// An impostor (any local process can reach 127.0.0.1) without the secret.
	wrong := sandboxchan.stream_secret_new()
	_, impostor := stream_dial_and_prove(port, &wrong, "inst_mr1_ok", "k1")
	testing.expect(t, !impostor, "impostor not authenticated")
	testing.expect(t, stream_events_wait("capability_refused|inst_mr1_ok|refused|", "stream_handshake"), "refusal audited")
	testing.expect(t, !bridge_sandbox_channel_live("inst_mr1_ok"), "no channel for the impostor")

	c, ok := stream_dial_and_prove(port, &secret, "inst_mr1_ok", "k1")
	if !testing.expect(t, ok, "launcher authenticated") do return
	defer local_socket.close(c)
	testing.expect(t, stream_wait_live("inst_mr1_ok", true), "stream adopted as the channel")
	testing.expect(t, stream_events_wait("ready|inst_mr1_ok|ok|", ""), "ready event")

	// Channel traffic flows over the adopted stream: a refused method comes back
	// as an ordinary error reply on the same stream id (sandbox profile applies).
	w := sandboxchan.Writer{sock = c}
	testing.expect(t, sandboxchan.write_frame(&w, 5, `{"v":1,"id":"q","method":"agent.shell.run","params":{}}`), "request")
	id, reply, read := sandboxchan.read_frame(c, context.temp_allocator, sandboxchan.MAX_FRAME_BYTES)
	testing.expectf(t, read && id == 5 && strings.contains(reply, "not available to sandboxed agents"), "profile reply: %q", reply)

	// One-shot: nothing listens any more.
	_, again := sandboxchan.stream_dial(LOOPBACK, port, 500 * time.Millisecond)
	testing.expect(t, !again, "second connection refused")
	testing.expect_value(t, stream_events_count("launch_failed|inst_mr1_ok|", ""), 0)
}

// The proof is bound to the launch: the secret with another launch key of the
// same instance fails, and a hello naming another instance fails.
@(test)
test_sandbox_stream_binds_instance_and_launch :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_bind")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_bind", token_hash = "k_new", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_channel_close("inst_mr1_bind")
	port, secret, opened := bridge_sandbox_stream_open("inst_mr1_bind", "k_new", "", "")
	if !testing.expect(t, opened, "open") do return
	defer bridge_sandbox_stream_cancel("inst_mr1_bind")
	_, old_launch := stream_dial_and_prove(port, &secret, "inst_mr1_bind", "k_old")
	testing.expect(t, !old_launch, "another launch's proof refused")
	_, other := stream_dial_and_prove(port, &secret, "inst_mr1_other", "k_new")
	testing.expect(t, !other, "another instance refused")
	testing.expect(t, stream_events_wait("capability_refused|inst_mr1_bind|refused|", "hello names another instance"), "instance mismatch audited")
	testing.expect(t, !bridge_sandbox_channel_live("inst_mr1_bind"), "nothing adopted")
	// The right proof still works afterwards (failures below the cap).
	c, ok := stream_dial_and_prove(port, &secret, "inst_mr1_bind", "k_new")
	testing.expect(t, ok, "genuine launcher")
	if ok do local_socket.close(c)
}

// Fail closed: after SANDBOX_STREAM_MAX_FAILURES bad handshakes the listener
// closes and the launch is reported failed; nobody can authenticate afterwards.
@(test)
test_sandbox_stream_too_many_failures_closes :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_flood")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_flood", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	port, secret, opened := bridge_sandbox_stream_open("inst_mr1_flood", "k", "", "")
	if !testing.expect(t, opened, "open") do return
	wrong := sandboxchan.stream_secret_new()
	for _ in 0 ..< SANDBOX_STREAM_MAX_FAILURES {
		_, _ = stream_dial_and_prove(port, &wrong, "inst_mr1_flood", "k")
	}
	testing.expect(t, stream_events_wait("launch_failed|inst_mr1_flood|failed|", "too many failed stream handshakes"), "launch failed")
	testing.expect_value(t, stream_events_count("capability_refused|inst_mr1_flood|", ""), SANDBOX_STREAM_MAX_FAILURES)
	_, late := stream_dial_and_prove(port, &secret, "inst_mr1_flood", "k")
	testing.expect(t, !late, "closed for good")
	testing.expect(t, !bridge_sandbox_channel_live("inst_mr1_flood"), "no channel")
}

// A launcher that never comes: the deadline ends the listener (launch_failed);
// a cancelled listener (agent stop) ends quietly.
@(test)
test_sandbox_stream_deadline_and_cancel :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_late")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_late", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	port, _, opened := bridge_sandbox_stream_open("inst_mr1_late", "k", "", "", deadline = 300 * time.Millisecond)
	if !testing.expect(t, opened, "open") do return
	testing.expect(t, stream_events_wait("launch_failed|inst_mr1_late|failed|", "never connected"), "deadline reported")
	_, dialed := sandboxchan.stream_dial(LOOPBACK, port, 300 * time.Millisecond)
	testing.expect(t, !dialed, "listener closed after the deadline")

	defer bridge_sandbox_forget_launch("inst_mr1_stop")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_stop", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	port2, _, opened2 := bridge_sandbox_stream_open("inst_mr1_stop", "k", "", "")
	if !testing.expect(t, opened2, "open 2") do return
	bridge_sandbox_stream_cancel("inst_mr1_stop")
	start := time.tick_now()
	closed := false
	for time.tick_since(start) < 2 * time.Second {
		c, d := sandboxchan.stream_dial(LOOPBACK, port2, 200 * time.Millisecond)
		if !d { closed = true; break }
		local_socket.close(c)
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, closed, "cancel closes the listener")
	testing.expect_value(t, stream_events_count("launch_failed|inst_mr1_stop|", ""), 0)
}

// Re-opening for the same instance (relaunch) cancels the earlier listener.
@(test)
test_sandbox_stream_reopen_supersedes :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_re")
	defer bridge_sandbox_channel_close("inst_mr1_re")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_re", token_hash = "k1", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	p1, s1, o1 := bridge_sandbox_stream_open("inst_mr1_re", "k1", "", "")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_re", token_hash = "k2", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	p2, s2, o2 := bridge_sandbox_stream_open("inst_mr1_re", "k2", "", "")
	if !testing.expect(t, o1 && o2 && p1 != p2, "two listeners") do return
	start := time.tick_now()
	gone := false
	for time.tick_since(start) < 2 * time.Second {
		c, d := sandboxchan.stream_dial(LOOPBACK, p1, 200 * time.Millisecond)
		if !d { gone = true; break }
		local_socket.close(c)
		time.sleep(20 * time.Millisecond)
	}
	testing.expect(t, gone, "superseded listener closed")
	_ = s1
	c, ok := stream_dial_and_prove(p2, &s2, "inst_mr1_re", "k2")
	if !testing.expect(t, ok, "current launch authenticates") do return
	// Keep the launcher's end open: closing it ends the channel (EOF).
	defer local_socket.close(c)
	testing.expect(t, stream_wait_live("inst_mr1_re", true), "adopted")
}

// Late connection: a dialer accepted just before the listener's deadline gets
// only the time that is left, so it can never be adopted after the deadline.
// Here a connection made right away stalls (no hello); the listener still ends
// at its 400 ms deadline (not the 5 s handshake limit), the launch fails, and a
// genuine launcher arriving afterwards finds nothing to dial.
@(test)
test_sandbox_stream_late_connection_ends_at_the_deadline :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	defer bridge_sandbox_forget_launch("inst_mr1_drip")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_drip", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_channel_close("inst_mr1_drip")
	started := time.tick_now()
	port, secret, opened := bridge_sandbox_stream_open("inst_mr1_drip", "k", "", "", deadline = 400 * time.Millisecond)
	if !testing.expect(t, opened, "open") do return
	staller, dialed := sandboxchan.stream_dial(LOOPBACK, port, time.Second)
	if !testing.expect(t, dialed, "staller connected") do return
	defer local_socket.close(staller)
	// Keep dripping bytes of a valid-looking hello: each byte must not buy time.
	hello := "HAMSBX01\x00\x0dinst_mr1_drip"
	for i in 0 ..< len(hello) {
		if stream_events_count("launch_failed|inst_mr1_drip|", "") > 0 do break
		b := [1]byte{hello[i]}
		if !sandboxchan.send_all(staller, b[:]) do break
		time.sleep(50 * time.Millisecond)
	}
	testing.expect(t, stream_events_wait("launch_failed|inst_mr1_drip|failed|", "", 2 * time.Second), "launch failed")
	testing.expectf(t, time.tick_since(started) < 1500 * time.Millisecond, "listener ended by its deadline, took %v", time.tick_since(started))
	testing.expect(t, stream_events_wait("capability_refused|inst_mr1_drip|refused|", "stream_handshake"), "stalled handshake audited")
	_, late := stream_dial_and_prove(port, &secret, "inst_mr1_drip", "k")
	testing.expect(t, !late, "nothing to dial after the deadline")
	testing.expect(t, !bridge_sandbox_channel_live("inst_mr1_drip"), "no channel")
}

// The transport is part of the launch: a stream listener opens only for a
// pending launch with this key, a socketpair attach cannot claim a launch that
// selected the stream, and a stream attach cannot claim a socketpair launch.
@(test)
test_sandbox_stream_transport_is_selected_per_launch :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = stream_observe
	stream_events_reset()

	_, _, none := bridge_sandbox_stream_open("inst_mr1_none", "k", "", "")
	testing.expect(t, !none, "no listener without a registered launch")

	defer bridge_sandbox_forget_launch("inst_mr1_tp")
	bridge_sandbox_register_launch({instance_id = "inst_mr1_tp", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	_, _, wrong_key := bridge_sandbox_stream_open("inst_mr1_tp", "other", "", "")
	testing.expect(t, !wrong_key, "no listener for another launch key")
	_, stream_on_pair := bridge_sandbox_claim_attach("inst_mr1_tp", "k", transport = .Stream_Authenticated)
	testing.expect(t, !stream_on_pair, "a socketpair launch refuses a stream attach")

	_, _, opened := bridge_sandbox_stream_open("inst_mr1_tp", "k", "", "")
	if !testing.expect(t, opened, "open") do return
	defer bridge_sandbox_stream_cancel("inst_mr1_tp")
	_, pair_on_stream := bridge_sandbox_claim_attach("inst_mr1_tp", "k")
	testing.expect(t, !pair_on_stream, "a stream launch refuses a socketpair attach")

	// Stop: the launch goes before the listener, so a handshake finishing in
	// between has nothing to claim.
	bridge_sandbox_forget_launch("inst_mr1_tp")
	_, after_stop := bridge_sandbox_claim_attach("inst_mr1_tp", "k", transport = .Stream_Authenticated)
	testing.expect(t, !after_stop, "nothing to claim after stop")
}
