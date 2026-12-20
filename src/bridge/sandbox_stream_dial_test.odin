#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// Apple runtime reverse channel (REQ-SBX-APL-4/5): the bridge dials the box's
// published socket; the box (here a thread) accepts with the secret file the
// bridge wrote.

@(private = "file")
Dial_Events :: struct { mu: sync.Mutex, list: [dynamic]string }
@(private = "file")
dial_events: Dial_Events

@(private = "file")
dial_observe :: proc(kind, instance_id, decision, detail: string) {
	if !strings.has_prefix(instance_id, "inst_apl2_") do return
	sync.lock(&dial_events.mu)
	defer sync.unlock(&dial_events.mu)
	if dial_events.list == nil do dial_events.list = make([dynamic]string, runtime.heap_allocator())
	append(&dial_events.list, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), runtime.heap_allocator()))
}

@(private = "file")
dial_events_reset :: proc() {
	sync.lock(&dial_events.mu)
	defer sync.unlock(&dial_events.mu)
	for e in dial_events.list do delete(e, runtime.heap_allocator())
	clear(&dial_events.list)
}

@(private = "file")
dial_events_count :: proc(prefix, contains: string) -> int {
	sync.lock(&dial_events.mu)
	defer sync.unlock(&dial_events.mu)
	n := 0
	for e in dial_events.list do if strings.has_prefix(e, prefix) && strings.contains(e, contains) do n += 1
	return n
}

// dial_events_leak: any observed event (kind, decision or detail) contains s.
@(private = "file")
dial_events_leak :: proc(s: string) -> bool {
	if s == "" do return false
	sync.lock(&dial_events.mu)
	defer sync.unlock(&dial_events.mu)
	for e in dial_events.list do if strings.contains(e, s) do return true
	return false
}

@(private = "file")
dial_wait :: proc(cond: proc(arg: string) -> bool, arg: string, timeout := 5 * time.Second) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		if cond(arg) do return true
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(private = "file")
Fake_Box :: struct {
	sock_path, secret_file: string,
	silent_relay_accepts:   int,  // accept-and-close connections first (relay before the box listens)
	use_wrong_secret:       bool,
	secret_mode_ok:         bool,
	conn:                   local_socket.Socket,
	ok:                     bool,
	reason:                 string,
	secret_hex:             string, // what the box read (heap), for leak checks
}

@(private = "file")
fake_box_run :: proc(b: ^Fake_Box) {
	// The relay phase: the published path exists but nothing in the box listens.
	if b.silent_relay_accepts > 0 {
		relay, ok := sandboxchan.stream_listen_unix(b.sock_path)
		if !ok do return
		for i := 0; i < b.silent_relay_accepts; {
			c, ready, alive := sandboxchan.stream_accept(relay, 2 * time.Second)
			if !alive do break
			if !ready do continue
			local_socket.close(c)
			i += 1
		}
		local_socket.close(relay)
		local_socket.remove_path(b.sock_path)
	}
	// The box reads the secret file the bridge wrote (0600).
	for _ in 0 ..< 200 {
		if os.exists(b.secret_file) do break
		time.sleep(5 * time.Millisecond)
	}
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(b.secret_file, context.temp_allocator), &st) == .OK {
		b.secret_mode_ok = st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} == {}
	}
	raw, err := os.read_entire_file(b.secret_file, context.temp_allocator)
	if err != nil do return
	secret, inst, tok, parsed := sandboxchan.channel_secret_parse(string(raw))
	if !parsed do return
	lines := strings.split(string(raw), "\n", context.temp_allocator)
	if len(lines) >= 4 do b.secret_hex = strings.clone(lines[3], runtime.heap_allocator())
	if b.use_wrong_secret do secret = sandboxchan.stream_secret_new()
	l, listening := sandboxchan.stream_listen_unix(b.sock_path)
	if !listening do return
	b.conn, b.ok, b.reason = sandboxchan.stream_accept_authenticated(l, &secret, inst, tok, time.time_add(time.now(), 3 * time.Second), 2)
	b.reason = strings.clone(b.reason, runtime.heap_allocator())
	local_socket.close(l)
	local_socket.remove_path(b.sock_path)
}

@(private = "file")
dial_paths :: proc(name: string) -> (dir, sock, secret: string) {
	dir = fmt.tprintf("/tmp/hsd-%d-%s", os.get_pid(), name)
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
	return dir, fmt.tprintf("%s/ch.sock", dir), fmt.tprintf("%s/channel", dir)
}

// The relay drops a few connections before the box listens (not counted, not
// audited); then the box proves the secret, the stream is adopted (ready event,
// sandbox profile applies) and the secret file is gone.
@(test)
test_sandbox_stream_dial_adopts_box_after_silent_relay :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	dial_events_reset()

	dir, sock, secret_file := dial_paths("ok")
	defer os.remove_all(dir)
	defer bridge_sandbox_forget_launch("inst_apl2_ok")
	bridge_sandbox_register_launch({instance_id = "inst_apl2_ok", chain_id = "chain_apl2", project_id = "proj_apl2", token_hash = "k2", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_channel_close("inst_apl2_ok")

	box := new(Fake_Box)
	defer free(box)
	box^ = {sock_path = sock, secret_file = secret_file, silent_relay_accepts = 3}
	th := thread.create_and_start_with_poly_data(box, fake_box_run)
	time.sleep(20 * time.Millisecond) // let the relay phase bind first
	if !testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_ok", "k2", "chain_apl2", "proj_apl2", sock, secret_file), "dialer open") {
		thread.join(th); thread.destroy(th)
		return
	}
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, box.ok, box.reason)
	testing.expect(t, box.secret_mode_ok, "secret file 0600")
	if !box.ok do return
	defer local_socket.close(box.conn)
	testing.expect(t, dial_wait(proc(i: string) -> bool { return bridge_sandbox_channel_live(i) }, "inst_apl2_ok"), "stream adopted")
	testing.expect(t, dial_wait(proc(p: string) -> bool { return !os.exists(p) }, secret_file), "secret file removed")
	testing.expect_value(t, dial_events_count("capability_refused|inst_apl2_ok|", ""), 0)
	testing.expect_value(t, dial_events_count("launch_failed|inst_apl2_ok|", ""), 0)
	testing.expect(t, dial_wait(proc(_: string) -> bool { return dial_events_count("ready|inst_apl2_ok|ok|", "") > 0 }, ""), "ready event")
	// The secret never reaches an event (ready included) or a reason.
	testing.expect(t, len(box.secret_hex) == 64, "box read the secret")
	testing.expect(t, !dial_events_leak(box.secret_hex), "secret in no event")
	testing.expect(t, !strings.contains(box.reason, box.secret_hex), "secret in no reason")
	delete(box.secret_hex, runtime.heap_allocator()); delete(box.reason, runtime.heap_allocator())

	// The sandbox profile applies on the adopted stream.
	w := sandboxchan.Writer{sock = box.conn}
	testing.expect(t, sandboxchan.write_frame(&w, 5, `{"v":1,"id":"q","method":"agent.shell.run","params":{}}`), "request")
	id, reply, read := sandboxchan.read_frame(box.conn, context.temp_allocator, sandboxchan.MAX_FRAME_BYTES)
	testing.expectf(t, read && id == 5 && strings.contains(reply, "not available to sandboxed agents"), "profile reply: %q", reply)
}

// A box (or anything at the path) that cannot prove the secret: each failed
// proof is audited, nothing is adopted; cancelling (agent stop) ends the
// dialer quietly and removes the secret file.
@(test)
test_sandbox_stream_dial_refuses_wrong_proof_and_cancel_cleans_up :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	dial_events_reset()

	dir, sock, secret_file := dial_paths("bad")
	defer os.remove_all(dir)
	defer bridge_sandbox_forget_launch("inst_apl2_bad")
	bridge_sandbox_register_launch({instance_id = "inst_apl2_bad", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	box := new(Fake_Box)
	defer free(box)
	box^ = {sock_path = sock, secret_file = secret_file, use_wrong_secret = true}
	th := thread.create_and_start_with_poly_data(box, fake_box_run)
	if !testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_bad", "k", "", "", sock, secret_file), "dialer open") {
		thread.join(th); thread.destroy(th)
		return
	}
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, !box.ok, "box with the wrong secret got no channel")
	testing.expect(t, dial_wait(proc(_: string) -> bool { return dial_events_count("capability_refused|inst_apl2_bad|refused|", "bridge proof does not match") > 0 }, ""), "refusal audited")
	testing.expect(t, !bridge_sandbox_channel_live("inst_apl2_bad"), "nothing adopted")
	bridge_sandbox_stream_cancel("inst_apl2_bad")
	testing.expect(t, dial_wait(proc(p: string) -> bool { return !os.exists(p) }, secret_file), "secret file removed on cancel")
	testing.expect_value(t, dial_events_count("launch_failed|inst_apl2_bad|", ""), 0)
	testing.expect(t, len(box.secret_hex) == 64 && !dial_events_leak(box.secret_hex), "secret in no refusal event")
	testing.expect(t, !strings.contains(box.reason, box.secret_hex), "secret in no box reason")
	delete(box.secret_hex, runtime.heap_allocator()); delete(box.reason, runtime.heap_allocator())
}

// Relaunch of the same instance while the first dialer is pending: the first
// (cancelled) dialer must not delete the second launch's secret file, and the
// second launch authenticates.
@(test)
test_sandbox_stream_dial_relaunch_keeps_new_secret :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	dial_events_reset()

	dir, sock, secret_file := dial_paths("relaunch")
	defer os.remove_all(dir)
	defer bridge_sandbox_forget_launch("inst_apl2_re")
	bridge_sandbox_register_launch({instance_id = "inst_apl2_re", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_channel_close("inst_apl2_re")
	testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_re", "k", "", "", sock, secret_file), "first open")
	first, _ := os.read_entire_file(secret_file, context.temp_allocator)
	testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_re", "k", "", "", sock, secret_file), "second open")
	second, _ := os.read_entire_file(secret_file, context.temp_allocator)
	testing.expect(t, len(second) > 0 && string(first) != string(second), "a fresh secret for the relaunch")
	time.sleep(400 * time.Millisecond) // the first dialer sees its cancellation and ends
	testing.expect(t, os.exists(secret_file), "the second launch's secret survives the first dialer's end")
	box := new(Fake_Box)
	defer free(box)
	box^ = {sock_path = sock, secret_file = secret_file}
	th := thread.create_and_start_with_poly_data(box, fake_box_run)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, box.ok, box.reason)
	defer if box.ok do local_socket.close(box.conn)
	testing.expect(t, dial_wait(proc(i: string) -> bool { return bridge_sandbox_channel_live(i) }, "inst_apl2_re"), "second launch adopted")
	testing.expect(t, dial_wait(proc(p: string) -> bool { return !os.exists(p) }, secret_file), "secret removed after the channel exists")
	delete(box.secret_hex, runtime.heap_allocator()); delete(box.reason, runtime.heap_allocator())
}

@(private = "file")
Wrong_Peer :: struct {
	sock_path: string,
	answered:  int, // atomic: handshakes answered with a wrong proof
	stop:      bool, // atomic
}

// wrong_peer_run answers every dial with a proof under a wrong secret, until stop.
@(private = "file")
wrong_peer_run :: proc(p: ^Wrong_Peer) {
	l, ok := sandboxchan.stream_listen_unix(p.sock_path)
	if !ok do return
	defer { local_socket.close(l); local_socket.remove_path(p.sock_path) }
	wrong := sandboxchan.stream_secret_new()
	for !sync.atomic_load(&p.stop) {
		c, ready, alive := sandboxchan.stream_accept(l, 50 * time.Millisecond)
		if !alive do return
		if !ready do continue
		_, _ = sandboxchan.stream_handshake_server(c, &wrong, "inst_apl2_cap", "k", sandboxchan.stream_deadline(time.Second))
		local_socket.close(c)
		sync.atomic_add(&p.answered, 1)
	}
}

// The bridge dialer's own cap: after SANDBOX_STREAM_MAX_FAILURES wrong proofs it
// reports launch_failed once, adopts nothing, removes the secret and stops dialling.
@(test)
test_sandbox_stream_dial_failure_cap :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	dial_events_reset()

	dir, sock, secret_file := dial_paths("cap")
	defer os.remove_all(dir)
	defer bridge_sandbox_forget_launch("inst_apl2_cap")
	bridge_sandbox_register_launch({instance_id = "inst_apl2_cap", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	peer := new(Wrong_Peer)
	defer free(peer)
	peer.sock_path = sock
	th := thread.create_and_start_with_poly_data(peer, wrong_peer_run)
	time.sleep(20 * time.Millisecond)
	raw_secret: []byte
	if testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_cap", "k", "", "", sock, secret_file), "open") {
		raw_secret, _ = os.read_entire_file(secret_file, context.temp_allocator)
	}
	testing.expect(t, dial_wait(proc(_: string) -> bool { return dial_events_count("launch_failed|inst_apl2_cap|failed|", "too many failed stream handshakes") > 0 }, ""), "launch failed at the cap")
	answered := sync.atomic_load(&peer.answered)
	time.sleep(300 * time.Millisecond)
	testing.expect_value(t, sync.atomic_load(&peer.answered), answered) // stopped dialling
	sync.atomic_store(&peer.stop, true)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, answered, SANDBOX_STREAM_MAX_FAILURES)
	testing.expect_value(t, dial_events_count("capability_refused|inst_apl2_cap|refused|", ""), SANDBOX_STREAM_MAX_FAILURES)
	testing.expect_value(t, dial_events_count("launch_failed|inst_apl2_cap|", ""), 1)
	testing.expect(t, !bridge_sandbox_channel_live("inst_apl2_cap"), "nothing adopted")
	testing.expect(t, !os.exists(secret_file), "secret removed")
	lines := strings.split(string(raw_secret), "\n", context.temp_allocator)
	testing.expect(t, len(lines) >= 4 && len(lines[3]) == 64 && !dial_events_leak(lines[3]), "secret in no event")
}

// Nothing ever listens: the deadline ends the dialer with launch_failed and
// the secret file is removed. A socket path that cannot fit is refused up front.
@(test)
test_sandbox_stream_dial_deadline_and_bad_paths :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	dial_events_reset()

	dir, sock, secret_file := dial_paths("late")
	defer os.remove_all(dir)
	defer bridge_sandbox_forget_launch("inst_apl2_late")
	bridge_sandbox_register_launch({instance_id = "inst_apl2_late", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_late", "k", "", "", sock, secret_file, deadline = 300 * time.Millisecond), "open")
	testing.expect(t, dial_wait(proc(_: string) -> bool { return dial_events_count("launch_failed|inst_apl2_late|failed|", "never accepted") > 0 }, ""), "deadline reported")
	testing.expect(t, dial_wait(proc(p: string) -> bool { return !os.exists(p) }, secret_file), "secret file removed")

	testing.expect(t, !bridge_sandbox_stream_dial_open("inst_apl2_late", "k", "", "", strings.repeat("x", 200, context.temp_allocator), secret_file), "over-long socket path refused")
	testing.expect(t, !bridge_sandbox_stream_dial_open("inst_apl2_none", "k", "", "", sock, secret_file), "no pending launch refused")
	testing.expect(t, !os.exists(secret_file), "no secret written for a refused open")
}

// Channel paths: short socket root, bridge-owned 0700 directories, refusals
// for odd instance ids and for a planted symlink.
@(test)
test_sandbox_apple_channel_paths :: proc(t: ^testing.T) {
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	old_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = old_root
	old_tmp := os.get_env("TMPDIR", context.temp_allocator)
	defer { _ = os.set_env("TMPDIR", old_tmp) }
	base := fmt.tprintf("/tmp/hsp-%d", os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	_ = os.make_directory_all(base)
	bridge_config.local_endpoint_run_dir = strings.concatenate({base, "/state/a/very/deep/bridge/run/directory/that/is/long"}, context.temp_allocator)
	_ = os.set_env("TMPDIR", strings.concatenate({base, "/t/"}, context.temp_allocator))
	sock, secret_dir, secret_file, ok := bridge_sandbox_apple_channel_paths("inst_apl2_paths")
	testing.expect(t, ok, "paths")
	testing.expect_value(t, sock, strings.concatenate({base, "/t/ham-sbx/inst_apl2_paths/ch.sock"}, context.temp_allocator))
	testing.expect(t, strings.has_prefix(secret_dir, bridge_config.local_endpoint_run_dir) && strings.has_suffix(secret_file, "/inst_apl2_paths/channel"), secret_file)
	for d in ([]string{secret_dir, strings.concatenate({base, "/t/ham-sbx/inst_apl2_paths"}, context.temp_allocator)}) {
		st: posix.stat_t
		testing.expect(t, posix.stat(strings.clone_to_cstring(d, context.temp_allocator), &st) == .OK && st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} == {}, d)
	}
	for bad in ([]string{"", "../x", "a/b", "a b", "inst.x"}) {
		_, _, _, bok := bridge_sandbox_apple_channel_paths(bad)
		testing.expectf(t, !bok, "%q refused", bad)
	}
	// A planted symlink in place of an instance's socket directory is refused.
	target := strings.concatenate({base, "/elsewhere"}, context.temp_allocator)
	_ = os.make_directory_all(target)
	link := strings.concatenate({base, "/t/ham-sbx/inst_apl2_link"}, context.temp_allocator)
	_ = posix.symlink(strings.clone_to_cstring(target, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator))
	_, _, _, lok := bridge_sandbox_apple_channel_paths("inst_apl2_link")
	testing.expect(t, !lok, "symlinked directory refused")
	bridge_sandbox_apple_channel_cleanup("inst_apl2_paths")
	testing.expect(t, !os.exists(secret_dir), "cleanup removes the secret dir")
	testing.expect(t, !os.exists(strings.concatenate({base, "/t/ham-sbx/inst_apl2_paths"}, context.temp_allocator)), "cleanup removes the socket dir")
}

@(private = "file")
dial_verify_result: bool
@(private = "file")
dial_stopped: [dynamic]string

// Apple launches: the pin is enforced when the channel is adopted. A box whose
// container runs another image is never adopted, is stopped at once, and the
// launch fails with the image reason; the right image is adopted.
@(test)
test_sandbox_stream_dial_enforces_pinned_image :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = dial_observe
	saved_verifier, saved_stopper := sandbox_stream_verifier, sandbox_stream_box_stopper
	defer { sandbox_stream_verifier, sandbox_stream_box_stopper = saved_verifier, saved_stopper }
	sandbox_stream_verifier = proc(container, digest: string) -> bool {
		return dial_verify_result && container == "heimdall-inst_apl2_img" && digest == "sha256:pinned"
	}
	sandbox_stream_box_stopper = proc(container: string) { append(&dial_stopped, strings.clone(container, runtime.heap_allocator())) }
	defer { for s in dial_stopped do delete(s, runtime.heap_allocator()); delete(dial_stopped); dial_stopped = nil }

	for want_ok in ([]bool{false, true}) {
		dial_events_reset()
		dial_verify_result = want_ok
		dir, sock, secret_file := dial_paths("img")
		defer os.remove_all(dir)
		bridge_sandbox_register_launch({instance_id = "inst_apl2_img", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
		box := new(Fake_Box)
		box^ = {sock_path = sock, secret_file = secret_file}
		th := thread.create_and_start_with_poly_data(box, fake_box_run)
		testing.expect(t, bridge_sandbox_stream_dial_open("inst_apl2_img", "k", "", "", sock, secret_file, verify_container = "heimdall-inst_apl2_img", verify_digest = "sha256:pinned"), "open")
		thread.join(th)
		thread.destroy(th)
		testing.expect(t, box.ok, box.reason) // the box proved the secret either way
		if want_ok {
			testing.expect(t, dial_wait(proc(i: string) -> bool { return bridge_sandbox_channel_live(i) }, "inst_apl2_img"), "the pinned image is adopted")
			testing.expect_value(t, len(dial_stopped), 1) // only the earlier mismatch was stopped
		} else {
			testing.expect(t, dial_wait(proc(_: string) -> bool { return dial_events_count("launch_failed|inst_apl2_img|failed|", "does not run the pinned sandbox image") == 1 }, ""), "launch failed with the image reason")
			testing.expect(t, !bridge_sandbox_channel_live("inst_apl2_img"), "nothing adopted")
			testing.expect(t, len(dial_stopped) == 1 && dial_stopped[0] == "heimdall-inst_apl2_img", fmt.tprint(dial_stopped))
			testing.expect_value(t, dial_events_count("ready|inst_apl2_img|", ""), 0)
		}
		testing.expect(t, dial_wait(proc(p: string) -> bool { return !os.exists(p) }, secret_file), "secret removed")
		if box.ok do local_socket.close(box.conn)
		bridge_sandbox_channel_close("inst_apl2_img")
		bridge_sandbox_forget_launch("inst_apl2_img")
		delete(box.secret_hex, runtime.heap_allocator()); delete(box.reason, runtime.heap_allocator())
		free(box)
	}
}
