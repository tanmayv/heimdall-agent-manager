#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// `ham-ctl sandbox forward --listen-channel` (Apple runtime, REQ-SBX-APL-4):
// the box reads the secret file, listens, adopts the one bridge that proves
// the secret and removes its listener.

@(private = "file")
Fwd_Dialer :: struct {
	path:   string,
	secret: sandboxchan.Stream_Secret,
	conn:   local_socket.Socket,
	ok:     bool,
}

@(private = "file")
fwd_dialer_run :: proc(d: ^Fwd_Dialer) {
	for _ in 0 ..< 400 {
		c, dialed := sandboxchan.stream_dial_unix(d.path)
		if dialed {
			ok, _, spoke := sandboxchan.stream_handshake_client_ex(c, &d.secret, "inst_fwd", "tok_fwd", sandboxchan.stream_deadline(time.Second))
			if ok {
				d.conn, d.ok = c, true
				return
			}
			local_socket.close(c)
			if spoke do return
		}
		time.sleep(5 * time.Millisecond)
	}
}

@(test)
test_sandbox_forward_accept_channel :: proc(t: ^testing.T) {
	// The in-process launch tests dup2 onto fd 3 and close it later (same mutex
	// as sandbox_forward_test.odin): run apart so no socket here sits on fd 3.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	dir := fmt.tprintf("/tmp/hfc-%d", os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	secret_file := strings.concatenate({dir, "/channel"}, context.temp_allocator)
	sock := strings.concatenate({dir, "/box/ch.sock"}, context.temp_allocator) // parent made by the forwarder

	d := new(Fwd_Dialer)
	defer free(d)
	d.path = sock
	d.secret = sandboxchan.stream_secret_new()
	doc := sandboxchan.channel_secret_format(&d.secret, "inst_fwd", "tok_fwd", context.temp_allocator)
	testing.expect(t, os.write_entire_file(secret_file, doc) == nil, "secret file")
	th := thread.create_and_start_with_poly_data(d, fwd_dialer_run)
	conn, ok, why := sandbox_forward_accept_channel(sock, secret_file, 3 * time.Second)
	thread.join(th)
	thread.destroy(th)
	testing.expect(t, ok && d.ok, why)
	if ok && d.ok {
		w := sandboxchan.Writer{sock = d.conn}
		testing.expect(t, sandboxchan.write_frame(&w, 3, "ping"), "frame")
		id, payload, read := sandboxchan.read_frame(conn, context.temp_allocator)
		testing.expect(t, read && id == 3 && payload == "ping", payload)
		local_socket.close(conn)
		local_socket.close(d.conn)
	}
	testing.expect(t, !os.exists(sock), "listener removed")

	// Refusals: no secret file, malformed file, wrong-secret bridge.
	_, ok2, why2 := sandbox_forward_accept_channel(sock, "", time.Second)
	testing.expect(t, !ok2 && strings.contains(why2, "--channel-secret-file"), why2)
	_, ok3, why3 := sandbox_forward_accept_channel(sock, strings.concatenate({dir, "/missing"}, context.temp_allocator), time.Second)
	testing.expect(t, !ok3 && strings.contains(why3, "cannot read"), why3)
	_ = os.write_entire_file(secret_file, "garbage\n")
	_, ok4, why4 := sandbox_forward_accept_channel(sock, secret_file, time.Second)
	testing.expect(t, !ok4 && strings.contains(why4, "malformed"), why4)

	_ = os.write_entire_file(secret_file, doc)
	wrong := new(Fwd_Dialer)
	defer free(wrong)
	wrong.path = sock
	wrong.secret = sandboxchan.stream_secret_new()
	th2 := thread.create_and_start_with_poly_data(wrong, fwd_dialer_run)
	_, ok5, why5 := sandbox_forward_accept_channel(sock, secret_file, 700 * time.Millisecond)
	thread.join(th2)
	thread.destroy(th2)
	testing.expect(t, !ok5 && !wrong.ok, why5)

	// No reason, on any path, carries the secret.
	hex: sandboxchan.Stream_Secret_Hex
	sandboxchan.stream_secret_to_hex(&d.secret, &hex)
	for r in ([]string{why, why2, why3, why4, why5}) do testing.expectf(t, !strings.contains(r, string(hex[:])), "secret in reason %q", r)
}
