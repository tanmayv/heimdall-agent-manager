#+build !windows
package sandboxchan

import "core:crypto"
import "core:crypto/hmac"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

@(private = "file")
Server_Run :: struct {
	sock:          local_socket.Socket,
	secret:        Stream_Secret,
	instance, tok: string,
	timeout:       time.Duration,
	ok:            bool,
	reason:        string,
	took:          time.Duration,
	done:          bool, // atomic
}

@(private = "file")
server_start :: proc(r: ^Server_Run) -> ^thread.Thread {
	return thread.create_and_start_with_poly_data(r, proc(r: ^Server_Run) {
		started := time.tick_now()
		r.ok, r.reason = stream_handshake_server(r.sock, &r.secret, r.instance, r.tok, stream_deadline(r.timeout if r.timeout > 0 else STREAM_HANDSHAKE_TIMEOUT))
		r.took = time.tick_since(started)
		sync.atomic_store(&r.done, true)
	})
}

@(private = "file")
server_join :: proc(t: ^thread.Thread) {
	thread.join(t)
	thread.destroy(t)
}

@(private = "file")
client_deadline :: proc() -> time.Time { return stream_deadline(STREAM_HANDSHAKE_TIMEOUT) }

@(test)
test_stream_handshake_ok_then_frames_flow :: proc(t: ^testing.T) {
	a, b, paired := local_socket.pair()
	if !testing.expect(t, paired, "pair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	secret := stream_secret_new()
	srv := Server_Run{sock = a, secret = secret, instance = "inst_a", tok = "hash_a"}
	th := server_start(&srv)
	ok, why := stream_handshake_client(b, &secret, "inst_a", "hash_a", client_deadline())
	server_join(th)
	testing.expectf(t, ok, "client: %s", why)
	testing.expectf(t, srv.ok, "server: %s", srv.reason)
	// The stream then carries ordinary channel frames.
	w := Writer{sock = b}
	testing.expect(t, write_frame(&w, 7, `{"id":"x"}`), "frame written")
	id, payload, read := read_frame(a, context.temp_allocator, MAX_REQUEST_BYTES)
	testing.expect(t, read && id == 7 && payload == `{"id":"x"}`, "frame read")
}

@(test)
test_stream_handshake_wrong_secret :: proc(t: ^testing.T) {
	a, b, _ := local_socket.pair()
	defer local_socket.close(a)
	defer local_socket.close(b)
	srv := Server_Run{sock = a, secret = stream_secret_new(), instance = "inst_a", tok = "hash_a"}
	th := server_start(&srv)
	other := stream_secret_new()
	ok, why := stream_handshake_client(b, &other, "inst_a", "hash_a", client_deadline())
	local_socket.shutdown(b, .Both) // the launcher gives up; the server sees EOF
	server_join(th)
	testing.expect(t, !ok && why == "bridge proof does not match", why)
	testing.expect(t, !srv.ok, "server refuses a dialer without the secret")
}

@(test)
test_stream_handshake_wrong_instance_or_launch :: proc(t: ^testing.T) {
	secret := stream_secret_new()
	{
		a, b, _ := local_socket.pair()
		srv := Server_Run{sock = a, secret = secret, instance = "inst_a", tok = "hash_a"}
		th := server_start(&srv)
		ok, _ := stream_handshake_client(b, &secret, "inst_b", "hash_a", client_deadline())
		local_socket.shutdown(b, .Both)
		server_join(th)
		testing.expect(t, !ok, "client fails")
		testing.expect(t, !srv.ok && srv.reason == "hello names another instance", srv.reason)
		local_socket.close(a); local_socket.close(b)
	}
	{
		// Same secret, another launch of the same instance (token hash): the
		// proofs are bound to the launch, so neither side accepts.
		a, b, _ := local_socket.pair()
		srv := Server_Run{sock = a, secret = secret, instance = "inst_a", tok = "hash_new"}
		th := server_start(&srv)
		ok, why := stream_handshake_client(b, &secret, "inst_a", "hash_old", client_deadline())
		local_socket.shutdown(b, .Both)
		server_join(th)
		testing.expect(t, !ok && why == "bridge proof does not match", why)
		testing.expect(t, !srv.ok, "server refuses")
		local_socket.close(a); local_socket.close(b)
	}
}

// A recorded client proof never verifies on another connection: the server's
// nonce is fresh, even when the attacker replays the same hello.
@(test)
test_stream_handshake_replayed_proof :: proc(t: ^testing.T) {
	secret := stream_secret_new()
	cn: [STREAM_NONCE_BYTES]byte
	crypto.rand_bytes(cn[:])
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, ..transmute([]byte)string(STREAM_MAGIC))
	append(&hello, 0, 6)
	append(&hello, ..transmute([]byte)string("inst_r"))
	append(&hello, ..cn[:])

	recorded: [STREAM_MAC_BYTES]byte
	{
		// Session 1: the genuine launcher's proof, as an observer would see it.
		a, b, _ := local_socket.pair()
		srv := Server_Run{sock = a, secret = secret, instance = "inst_r", tok = "h"}
		th := server_start(&srv)
		testing.expect(t, send_all(b, hello[:]), "hello")
		reply: [STREAM_NONCE_BYTES + STREAM_MAC_BYTES]byte
		testing.expect(t, recv_all(b, reply[:]), "server reply")
		msg := make([dynamic]byte, context.temp_allocator)
		append(&msg, ..transmute([]byte)string("ham-sandbox-stream/v1 client")); append(&msg, 0)
		append(&msg, ..transmute([]byte)string("inst_r")); append(&msg, 0)
		append(&msg, ..transmute([]byte)string("h")); append(&msg, 0)
		append(&msg, ..cn[:]); append(&msg, ..reply[:STREAM_NONCE_BYTES])
		hmac.sum(.SHA256, recorded[:], msg[:], secret[:])
		testing.expect(t, send_all(b, recorded[:]), "proof")
		ack: [1]byte
		testing.expect(t, recv_all(b, ack[:]) && ack[0] == STREAM_OK, "session 1 accepted")
		server_join(th)
		testing.expect(t, srv.ok, srv.reason)
		local_socket.close(a); local_socket.close(b)
	}
	{
		// Session 2: same hello, replayed proof, no secret.
		a, b, _ := local_socket.pair()
		srv := Server_Run{sock = a, secret = secret, instance = "inst_r", tok = "h"}
		th := server_start(&srv)
		_ = send_all(b, hello[:])
		reply: [STREAM_NONCE_BYTES + STREAM_MAC_BYTES]byte
		_ = recv_all(b, reply[:])
		_ = send_all(b, recorded[:])
		server_join(th)
		testing.expect(t, !srv.ok && srv.reason == "client proof does not match", srv.reason)
		local_socket.close(a); local_socket.close(b)
	}
}

@(test)
test_stream_handshake_truncated_bad_magic_and_stall :: proc(t: ^testing.T) {
	secret := stream_secret_new()
	cases := []struct{send: string, close_after: bool, want: string}{
		{"NOTMAGIC\x00\x01x", true, "bad hello magic"},
		{"HAMSBX01\x00\x00", true, "bad instance length"},
		{"HAMSBX01\x00\x06inst_", true, "truncated hello"},
		{"HAMS", false, "no hello (closed or timed out)"}, // stalls: the timeout ends it
	}
	for c in cases {
		a, b, _ := local_socket.pair()
		srv := Server_Run{sock = a, secret = secret, instance = "inst_a", tok = "h", timeout = 300 * time.Millisecond}
		started := time.tick_now()
		th := server_start(&srv)
		_ = send_all(b, transmute([]byte)c.send)
		if c.close_after do local_socket.shutdown(b, .Write)
		server_join(th)
		testing.expectf(t, !srv.ok && srv.reason == c.want, "%q: got %q", c.send, srv.reason)
		testing.expectf(t, time.tick_since(started) < 3 * time.Second, "%q: bounded by the timeout", c.send)
		local_socket.close(a); local_socket.close(b)
	}
}

@(test)
test_stream_tcp_listen_dial_accept :: proc(t: ^testing.T) {
	l, port, ok := stream_listen_loopback()
	if !testing.expect(t, ok && port > 0, "listening") do return
	defer local_socket.close(l)
	_, ready, alive := stream_accept(l, 50 * time.Millisecond)
	testing.expect(t, alive && !ready, "nothing to accept: timeout, listener alive")
	ip, pok := stream_parse_ip4("127.0.0.1")
	testing.expect(t, pok, "ip")
	c, dialed := stream_dial(ip, port, time.Second)
	if !testing.expect(t, dialed, "dialed") do return
	defer local_socket.close(c)
	s, got, _ := stream_accept(l, time.Second)
	testing.expect(t, got, "accepted")
	defer local_socket.close(s)
	testing.expect(t, send_all(c, transmute([]byte)string("hi")), "send")
	buf: [2]byte
	testing.expect(t, recv_all(s, buf[:]) && string(buf[:]) == "hi", "bytes")
	BAD :: [?]string{"", "1.2.3", "256.0.0.1", "a.b.c.d", "1.2.3.4.5", "host.containers.internal"}
	for bad in BAD {
		_, bok := stream_parse_ip4(bad)
		testing.expectf(t, !bok, "%q is not an IPv4 literal", bad)
	}
}

@(test)
test_stream_connect_and_secret_hex :: proc(t: ^testing.T) {
	secret := stream_secret_new()
	hex: Stream_Secret_Hex
	stream_secret_to_hex(&secret, &hex)
	back, ok := stream_secret_from_hex(string(hex[:]))
	testing.expect(t, ok && back == secret, "hex round trip")
	stream_secret_hex_wipe(&hex)
	testing.expect(t, hex == Stream_Secret_Hex{}, "hex copy wiped")
	BAD_HEX :: [?]string{"", "00", "zz00000000000000000000000000000000000000000000000000000000000000", "ABCDEF0000000000000000000000000000000000000000000000000000000000"}
	for bad in BAD_HEX {
		_, bok := stream_secret_from_hex(bad)
		testing.expectf(t, !bok, "%q refused", bad)
	}

	l, port, listening := stream_listen_loopback()
	if !testing.expect(t, listening, "listening") do return
	defer local_socket.close(l)
	srv := Server_Run{secret = secret, instance = "inst_c", tok = "h"}
	th := thread.create_and_start_with_poly_data2(&srv, l, proc(r: ^Server_Run, l: local_socket.Socket) {
		conn, ready, _ := stream_accept(l, 2 * time.Second)
		if !ready do return
		r.sock = conn
		r.ok, r.reason = stream_handshake_server(conn, &r.secret, r.instance, r.tok, stream_deadline(STREAM_HANDSHAKE_TIMEOUT))
	})
	c, cok, why := stream_connect({127, 0, 0, 1}, port, &back, "inst_c", "h")
	server_join(th)
	testing.expectf(t, cok && srv.ok, "connect: %s / %s", why, srv.reason)
	if cok do local_socket.close(c)
	if srv.sock != 0 do local_socket.close(srv.sock)
	_, nok, nwhy := stream_connect({127, 0, 0, 1}, port, &back, "inst_c", "h", 300 * time.Millisecond)
	testing.expectf(t, !nok, "nobody accepts: %s", nwhy)
}

// The handshake limit is one absolute deadline, not a per-recv timeout: a peer
// without the secret that drips the hello one byte at a time is cut off when
// the deadline passes, not after (bytes x timeout). Over TCP loopback, as the
// bridge listener sees it.
@(test)
test_stream_handshake_dripped_hello_is_bounded :: proc(t: ^testing.T) {
	l, port, listening := stream_listen_loopback()
	if !testing.expect(t, listening, "listening") do return
	defer local_socket.close(l)
	c, dialed := stream_dial({127, 0, 0, 1}, port, time.Second)
	if !testing.expect(t, dialed, "dialed") do return
	defer local_socket.close(c)
	conn, ready, _ := stream_accept(l, time.Second)
	if !testing.expect(t, ready, "accepted") do return
	defer local_socket.close(conn)
	srv := Server_Run{sock = conn, secret = stream_secret_new(), instance = "inst_a", tok = "h", timeout = 300 * time.Millisecond}
	th := server_start(&srv)
	// 10 + 6 + 32 hello bytes at 50 ms each would take 2.4 s.
	hello := "HAMSBX01\x00\x06inst_a"
	sent := 0
	for !sync.atomic_load(&srv.done) && sent < 48 {
		b := [1]byte{hello[sent] if sent < len(hello) else 0}
		if !send_all(c, b[:]) do break
		sent += 1
		time.sleep(50 * time.Millisecond)
	}
	server_join(th)
	testing.expect(t, !srv.ok, "dripper refused")
	testing.expectf(t, srv.took < 900 * time.Millisecond, "ended by the 300 ms deadline, took %v (%d bytes dripped)", srv.took, sent)
	testing.expectf(t, sent < 20, "cut off mid-hello, %d bytes sent", sent)
}

// stream_deadline never extends past not_after (the bridge listener's own
// deadline), and the client side is bounded the same way: a bridge that never
// answers ends the client's handshake at its deadline.
@(test)
test_stream_deadline_caps_and_client_bound :: proc(t: ^testing.T) {
	limit := time.time_add(time.now(), 200 * time.Millisecond)
	d := stream_deadline(STREAM_HANDSHAKE_TIMEOUT, limit)
	testing.expect(t, d == limit, "capped by not_after")
	far := time.time_add(time.now(), time.Hour)
	d2 := stream_deadline(100 * time.Millisecond, far)
	testing.expect(t, time.diff(d2, far) > 0, "timeout wins when earlier")

	a, b, _ := local_socket.pair()
	defer local_socket.close(a)
	defer local_socket.close(b)
	secret := stream_secret_new()
	started := time.tick_now()
	ok, why := stream_handshake_client(b, &secret, "inst_a", "h", stream_deadline(STREAM_HANDSHAKE_TIMEOUT, limit))
	testing.expect(t, !ok && why == "no bridge proof (closed or timed out)", why)
	testing.expectf(t, time.tick_since(started) < 900 * time.Millisecond, "client bounded, took %v", time.tick_since(started))
}
