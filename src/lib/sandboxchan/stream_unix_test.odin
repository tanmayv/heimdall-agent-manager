#+build !windows
package sandboxchan

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

@(private = "file")
unix_test_path :: proc(name: string) -> string {
	// Short: sun_path is 104 bytes on macOS.
	return fmt.tprintf("/tmp/hsu-%d-%s.sock", os.get_pid(), name)
}

@(test)
test_channel_secret_file_roundtrip_and_malformed :: proc(t: ^testing.T) {
	s := stream_secret_new()
	doc := channel_secret_format(&s, "inst_a", "hash_a", context.temp_allocator)
	got, inst, tok, ok := channel_secret_parse(string(doc))
	testing.expect(t, ok && inst == "inst_a" && tok == "hash_a" && got == s, string(doc))
	testing.expect(t, strings.has_prefix(string(doc), "ham-sandbox-channel/v1\ninst_a\nhash_a\n"), string(doc))
	good := string(doc)
	bad := []string{
		"",
		good[:len(good) - 1], // no final newline
		strings.concatenate({good, "extra"}, context.temp_allocator),
		strings.concatenate({"ham-sandbox-channel/v2", good[len("ham-sandbox-channel/v1"):]}, context.temp_allocator),
		strings.concatenate({"ham-sandbox-channel/v1\n\nhash_a\n", good[len(good) - 65:]}, context.temp_allocator),
		strings.concatenate({"ham-sandbox-channel/v1\ninst_a\nhash_a\n", strings.repeat("g", 64, context.temp_allocator), "\n"}, context.temp_allocator),
	}
	for b in bad {
		_, _, _, bok := channel_secret_parse(b)
		testing.expectf(t, !bok, "%q refused", b)
	}
}

@(private = "file")
Unix_Box :: struct {
	path:      string,
	secret:    Stream_Secret,
	max_fail:  int,
	deadline:  time.Duration,
	conn:      local_socket.Socket,
	ok:        bool,
	reason:    string,
	mode_ok:   bool,
	listening: bool, // atomic
}

@(private = "file")
unix_box_run :: proc(b: ^Unix_Box) {
	l, ok := stream_listen_unix(b.path)
	if !ok do return
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(b.path, context.temp_allocator), &st) == .OK {
		b.mode_ok = st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} == {}
	}
	sync.atomic_store(&b.listening, true)
	b.conn, b.ok, b.reason = stream_accept_authenticated(l, &b.secret, "inst_u", "tok_u", time.time_add(time.now(), b.deadline), b.max_fail)
	local_socket.close(l)
	local_socket.remove_path(b.path)
}

@(private = "file")
unix_wait_listening :: proc(b: ^Unix_Box) {
	for _ in 0 ..< 200 {
		if sync.atomic_load(&b.listening) do return
		time.sleep(5 * time.Millisecond)
	}
}

// The box listens 0600; a dialer that proves the secret gets the stream and
// traffic flows; the listener is gone afterwards.
@(test)
test_stream_unix_reverse_handshake_success :: proc(t: ^testing.T) {
	b := new(Unix_Box)
	defer free(b)
	b.path = strings.clone(unix_test_path("ok"))
	defer delete(b.path)
	b.secret = stream_secret_new()
	b.max_fail = CHANNEL_LISTEN_MAX_FAILURES
	b.deadline = 3 * time.Second
	th := thread.create_and_start_with_poly_data(b, unix_box_run)
	unix_wait_listening(b)
	c, dialed := stream_dial_unix(b.path)
	if !testing.expect(t, dialed, "dial") {
		thread.join(th); thread.destroy(th)
		return
	}
	defer local_socket.close(c)
	authed, why, spoke := stream_handshake_client_ex(c, &b.secret, "inst_u", "tok_u", stream_deadline(time.Second))
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, authed && spoke, why)
	testing.expect(t, b.ok, b.reason)
	testing.expect(t, b.mode_ok, "socket 0600")
	defer local_socket.close(b.conn)
	w := Writer{sock = c}
	testing.expect(t, write_frame(&w, 7, "hello"), "frame out")
	id, payload, read := read_frame(b.conn, context.temp_allocator)
	testing.expect(t, read && id == 7 && payload == "hello", payload)
	_, again := stream_dial_unix(b.path)
	testing.expect(t, !again, "listener removed after the channel exists")
}

// A dialer with the wrong secret fails (it spoke, so it counts) and the box
// gives up after max_failures.
@(test)
test_stream_unix_wrong_secret_counts :: proc(t: ^testing.T) {
	b := new(Unix_Box)
	defer free(b)
	b.path = strings.clone(unix_test_path("bad"))
	defer delete(b.path)
	b.secret = stream_secret_new()
	b.max_fail = 2
	b.deadline = 3 * time.Second
	th := thread.create_and_start_with_poly_data(b, unix_box_run)
	unix_wait_listening(b)
	wrong := stream_secret_new()
	for _ in 0 ..< 2 {
		c, dialed := stream_dial_unix(b.path)
		if !dialed do break
		authed, why, spoke := stream_handshake_client_ex(c, &wrong, "inst_u", "tok_u", stream_deadline(time.Second))
		testing.expect(t, !authed && spoke && why == "bridge proof does not match", why)
		local_socket.close(c)
	}
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, !b.ok && b.reason == "too many failed channel handshakes", b.reason)
}

// A relay whose far end is not listening accepts and closes without a byte:
// the dialer sees spoke = false (retry, do not count).
@(test)
test_stream_unix_silent_close_is_not_spoken :: proc(t: ^testing.T) {
	path := unix_test_path("relay")
	l, ok := stream_listen_unix(path)
	if !testing.expect(t, ok, "listen") do return
	defer { local_socket.close(l); local_socket.remove_path(path) }
	Closer :: struct { l: local_socket.Socket }
	cl := Closer{l}
	th := thread.create_and_start_with_poly_data(&cl, proc(c: ^Closer) {
		conn, ready, _ := stream_accept(c.l, 2 * time.Second)
		if ready do local_socket.close(conn)
	})
	c, dialed := stream_dial_unix(path)
	if !testing.expect(t, dialed, "dial") {
		thread.join(th); thread.destroy(th)
		return
	}
	s := stream_secret_new()
	authed, _, spoke := stream_handshake_client_ex(c, &s, "inst_u", "tok_u", stream_deadline(time.Second))
	local_socket.close(c)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, !authed && !spoke, "closed without a word")
}

// Nobody dials: the box gives up at its deadline.
@(test)
test_stream_unix_deadline :: proc(t: ^testing.T) {
	path := unix_test_path("late")
	l, ok := stream_listen_unix(path)
	if !testing.expect(t, ok, "listen") do return
	defer { local_socket.close(l); local_socket.remove_path(path) }
	s := stream_secret_new()
	start := time.tick_now()
	_, aok, why := stream_accept_authenticated(l, &s, "inst_u", "tok_u", time.time_add(time.now(), 300 * time.Millisecond))
	testing.expect(t, !aok && why == "no bridge connected", why)
	testing.expect(t, time.tick_since(start) < 2 * time.Second, "bounded")
	_, fits := stream_listen_unix(strings.repeat("x", 200, context.temp_allocator))
	testing.expect(t, !fits, "an over-long path is refused")
}
