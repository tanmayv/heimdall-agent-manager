#+build !windows
package sandboxchan

// Authenticated stream transport for the sandbox channel (macOS runtime plan,
// REQ-SBX-MAC-2/3; docs/spikes/macos-runtime-findings.md).
//
// On Linux the channel is a socketpair end inherited by the box. On macOS the
// box runs in the Podman VM, where no host fd or unix socket can reach it, so a
// VM-side launcher dials a per-launch TCP listener of the bridge instead. The
// Mac sees every such connection as coming from 127.0.0.1 (any local process
// can dial it too), so the stream is only adopted after a mutual proof of a
// per-launch secret. Once the handshake succeeds the stream carries the usual
// channel framing unchanged.
//
//   client -> server: MAGIC(8) | u16 len | instance_id | client_nonce(32)
//   server -> client: server_nonce(32) | server_mac(32)
//   client -> server: client_mac(32)
//   server -> client: STREAM_OK (1 byte)
//
//   server_mac = HMAC-SHA256(secret, "ham-sandbox-stream/v1 server" 0 instance 0 token_hash 0 cn sn)
//   client_mac = HMAC-SHA256(secret, "ham-sandbox-stream/v1 client" 0 instance 0 token_hash 0 cn sn)
//
// Fresh nonces on both sides make every transcript unique, so a recorded client
// proof never verifies for another connection. The secret is 32 random bytes,
// minted per launch by the bridge and given to the launcher on stdin only. The
// network case for remote boxes (M3) adds TLS-PSK on top; this handshake
// assumes a loopback/VM-local path and gives authentication, not secrecy.

import "core:crypto"
import "core:crypto/hmac"
import "core:time"
import local_socket "odin_test:lib/local_socket"

STREAM_MAGIC        :: "HAMSBX01"
STREAM_SECRET_BYTES :: 32
STREAM_NONCE_BYTES  :: 32
STREAM_MAC_BYTES    :: 32
STREAM_MAX_INSTANCE :: 128
STREAM_OK           :: byte(0x01)
// How long either side waits for each handshake message.
STREAM_HANDSHAKE_TIMEOUT :: 5 * time.Second

@(private = "file")
STREAM_LABEL_SERVER :: "ham-sandbox-stream/v1 server"
@(private = "file")
STREAM_LABEL_CLIENT :: "ham-sandbox-stream/v1 client"

Stream_Secret :: [STREAM_SECRET_BYTES]byte

// stream_secret_new mints a per-launch secret.
stream_secret_new :: proc() -> (s: Stream_Secret) {
	crypto.rand_bytes(s[:])
	return
}

// stream_secret_wipe clears a secret that is no longer needed.
stream_secret_wipe :: proc(s: ^Stream_Secret) {
	crypto.zero_explicit(s, size_of(Stream_Secret))
}

@(private = "file")
stream_mac :: proc(dst: []byte, secret: []byte, label, instance_id, token_hash: string, cn, sn: []byte) {
	ctx: hmac.Context
	hmac.init(&ctx, .SHA256, secret)
	zero := [1]byte{0}
	hmac.update(&ctx, transmute([]byte)label); hmac.update(&ctx, zero[:])
	hmac.update(&ctx, transmute([]byte)instance_id); hmac.update(&ctx, zero[:])
	hmac.update(&ctx, transmute([]byte)token_hash); hmac.update(&ctx, zero[:])
	hmac.update(&ctx, cn)
	hmac.update(&ctx, sn)
	hmac.final(&ctx, dst)
}

// stream_recv_until fills buf or fails once `deadline` passes. The deadline is
// absolute for the whole handshake: a peer that drips one byte at a time gains
// nothing (each recv waits only for the time that is left).
@(private = "file")
stream_recv_until :: proc(s: local_socket.Socket, buf: []byte, deadline: time.Time) -> bool {
	ok, _ := stream_recv_until_counted(s, buf, deadline)
	return ok
}

// stream_recv_until_counted also reports how many bytes arrived, so a dialer
// can tell a peer that closed without a word (a relay whose far end is not
// listening yet) from one that spoke and failed.
@(private = "file")
stream_recv_until_counted :: proc(s: local_socket.Socket, buf: []byte, deadline: time.Time) -> (ok: bool, got: int) {
	for got < len(buf) {
		left := time.diff(time.now(), deadline)
		if left <= 0 do return false, got
		ready, alive := local_socket.poll_readable(s, max(int(time.duration_milliseconds(left)), 1))
		if !alive do return false, got
		if !ready do continue
		n, err := local_socket.recv_ex(s, buf[got:])
		if err == .Interrupted || err == .Would_Block do continue
		if n <= 0 do return false, got
		got += n
	}
	return true, got
}

// stream_deadline: now + timeout, or not_after when that is earlier (the
// bridge passes its listener's deadline so no handshake outlives it).
stream_deadline :: proc(timeout: time.Duration, not_after: time.Time = {}) -> time.Time {
	d := time.time_add(time.now(), timeout)
	if not_after != (time.Time{}) && time.diff(not_after, d) > 0 do d = not_after
	return d
}

// stream_handshake_server proves the secret to the dialer and checks its proof.
// ok = true only when the dialer named instance_id and proved the same secret
// for (instance_id, token_hash). The whole exchange must finish by `deadline`
// (stream_deadline); on failure the caller closes the socket.
stream_handshake_server :: proc(s: local_socket.Socket, secret: ^Stream_Secret, instance_id, token_hash: string, deadline: time.Time) -> (ok: bool, reason: string) {
	if instance_id == "" || token_hash == "" do return false, "no launch to authenticate"
	head: [len(STREAM_MAGIC) + 2]byte
	if !stream_recv_until(s, head[:], deadline) do return false, "no hello (closed or timed out)"
	if string(head[:len(STREAM_MAGIC)]) != STREAM_MAGIC do return false, "bad hello magic"
	n := int(head[len(STREAM_MAGIC)]) << 8 | int(head[len(STREAM_MAGIC) + 1])
	if n == 0 || n > STREAM_MAX_INSTANCE do return false, "bad instance length"
	named: [STREAM_MAX_INSTANCE]byte
	if !stream_recv_until(s, named[:n], deadline) do return false, "truncated hello"
	cn: [STREAM_NONCE_BYTES]byte
	if !stream_recv_until(s, cn[:], deadline) do return false, "truncated hello"
	if crypto.compare_constant_time(named[:n], transmute([]byte)instance_id) != 1 do return false, "hello names another instance"
	sn: [STREAM_NONCE_BYTES]byte
	crypto.rand_bytes(sn[:])
	reply: [STREAM_NONCE_BYTES + STREAM_MAC_BYTES]byte
	copy(reply[:STREAM_NONCE_BYTES], sn[:])
	stream_mac(reply[STREAM_NONCE_BYTES:], secret[:], STREAM_LABEL_SERVER, instance_id, token_hash, cn[:], sn[:])
	if !send_all(s, reply[:]) do return false, "peer went away"
	got: [STREAM_MAC_BYTES]byte
	if !stream_recv_until(s, got[:], deadline) do return false, "no client proof (closed or timed out)"
	want: [STREAM_MAC_BYTES]byte
	stream_mac(want[:], secret[:], STREAM_LABEL_CLIENT, instance_id, token_hash, cn[:], sn[:])
	if crypto.compare_constant_time(got[:], want[:]) != 1 do return false, "client proof does not match"
	ok_byte := [1]byte{STREAM_OK}
	if !send_all(s, ok_byte[:]) do return false, "peer went away"
	return true, ""
}

// stream_handshake_client authenticates to the bridge's listener and checks the
// bridge's proof first, so the launcher never hands a box to an impostor that
// happens to hold the port. The whole exchange must finish by `deadline`.
stream_handshake_client :: proc(s: local_socket.Socket, secret: ^Stream_Secret, instance_id, token_hash: string, deadline: time.Time) -> (ok: bool, reason: string) {
	ok, reason, _ = stream_handshake_client_ex(s, secret, instance_id, token_hash, deadline)
	return
}

// stream_handshake_client_ex is stream_handshake_client that also reports
// (reasons name the listening side "bridge", as in MR1; on the Apple runtime the
// listening side is the box)
// whether the peer sent anything at all (spoke = false: it closed or stayed
// silent before its first byte, i.e. nothing that could have been a proof).
stream_handshake_client_ex :: proc(s: local_socket.Socket, secret: ^Stream_Secret, instance_id, token_hash: string, deadline: time.Time) -> (ok: bool, reason: string, spoke: bool) {
	if instance_id == "" || len(instance_id) > STREAM_MAX_INSTANCE || token_hash == "" do return false, "bad launch identity", false
	cn: [STREAM_NONCE_BYTES]byte
	crypto.rand_bytes(cn[:])
	hello := make([]byte, len(STREAM_MAGIC) + 2 + len(instance_id) + STREAM_NONCE_BYTES, context.temp_allocator)
	copy(hello, STREAM_MAGIC)
	hello[len(STREAM_MAGIC)] = byte(len(instance_id) >> 8)
	hello[len(STREAM_MAGIC) + 1] = byte(len(instance_id))
	copy(hello[len(STREAM_MAGIC) + 2:], instance_id)
	copy(hello[len(STREAM_MAGIC) + 2 + len(instance_id):], cn[:])
	if !send_all(s, hello) do return false, "bridge went away", false
	reply: [STREAM_NONCE_BYTES + STREAM_MAC_BYTES]byte
	if got_reply, n := stream_recv_until_counted(s, reply[:], deadline); !got_reply do return false, "no bridge proof (closed or timed out)", n > 0
	sn := reply[:STREAM_NONCE_BYTES]
	want: [STREAM_MAC_BYTES]byte
	stream_mac(want[:], secret[:], STREAM_LABEL_SERVER, instance_id, token_hash, cn[:], sn)
	if crypto.compare_constant_time(reply[STREAM_NONCE_BYTES:], want[:]) != 1 do return false, "bridge proof does not match", true
	proof: [STREAM_MAC_BYTES]byte
	stream_mac(proof[:], secret[:], STREAM_LABEL_CLIENT, instance_id, token_hash, cn[:], sn)
	if !send_all(s, proof[:]) do return false, "bridge went away", true
	ack: [1]byte
	if !stream_recv_until(s, ack[:], deadline) || ack[0] != STREAM_OK do return false, "bridge refused the proof", true
	return true, "", true
}

// stream_connect is the VM-side launcher's half in one call: dial the bridge's
// listener and authenticate. On success the fd is ready to become the box's
// fd 3; on failure nothing is left open.
stream_connect :: proc(ip: [4]u8, port: int, secret: ^Stream_Secret, instance_id, token_hash: string, timeout := STREAM_HANDSHAKE_TIMEOUT) -> (s: local_socket.Socket, ok: bool, reason: string) {
	deadline := stream_deadline(timeout)
	conn, dialed := stream_dial(ip, port, timeout)
	if !dialed do return local_socket.INVALID_SOCKET, false, "cannot reach the bridge's stream listener"
	authed, why := stream_handshake_client(conn, secret, instance_id, token_hash, deadline)
	if !authed {
		local_socket.close(conn)
		return local_socket.INVALID_SOCKET, false, why
	}
	return conn, true, ""
}

// The secret travels to the VM-side launcher as 64 lowercase hex characters on
// its stdin (never argv, env or disk). The caller owns `dst` and wipes it with
// stream_secret_hex_wipe once the bytes are written.
Stream_Secret_Hex :: [STREAM_SECRET_BYTES * 2]byte

stream_secret_to_hex :: proc(s: ^Stream_Secret, dst: ^Stream_Secret_Hex) {
	hex := "0123456789abcdef"
	for b, i in s {
		dst[2 * i] = hex[b >> 4]
		dst[2 * i + 1] = hex[b & 0xf]
	}
}

stream_secret_hex_wipe :: proc(h: ^Stream_Secret_Hex) {
	crypto.zero_explicit(h, size_of(Stream_Secret_Hex))
}

stream_secret_from_hex :: proc(text: string) -> (s: Stream_Secret, ok: bool) {
	if len(text) != STREAM_SECRET_BYTES * 2 do return
	nibble :: proc(c: byte) -> (byte, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		}
		return 0, false
	}
	for i in 0 ..< STREAM_SECRET_BYTES {
		hi, hok := nibble(text[2 * i])
		lo, lok := nibble(text[2 * i + 1])
		if !hok || !lok {
			crypto.zero_explicit(&s, size_of(s))
			return {}, false
		}
		s[i] = hi << 4 | lo
	}
	return s, true
}
