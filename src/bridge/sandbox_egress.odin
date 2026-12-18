#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:thread"
import sandboxchan "odin_test:lib/sandboxchan"

// Egress CONNECT proxy for a sandbox box (docs/specs/sandboxed-agents.md §5.5).
// The box's HTTPS_PROXY (127.0.0.1:3128 in the box) arrives here as a tunnel
// stream of kind "egress". Rules, all enforced here on the host:
//   - CONNECT only, port 443 only, a host NAME (no IP literals) on the allowlist;
//   - the name is resolved ONCE; any answer in a loopback, private, link-local,
//     CGNAT, ULA, metadata, multicast or reserved range refuses the connection;
//     the bridge dials exactly the address it checked (no second lookup, so a
//     rebinding answer can never redirect it);
//   - the first TLS record must be a ClientHello whose SNI equals the CONNECT
//     host (no SNI, or another name, is refused) before anything is dialled;
//   - no TLS decryption: after the checks the bytes are spliced unchanged.
// Every allow and deny emits a sandbox event (sealed detail).
//
// Prior art: Stripe smokescreen (ACL, DNS pinning, private-range blocking). It
// is ported, not depended on: smokescreen is a Go HTTP proxy and its rules are a
// few hundred lines here, inside the existing channel and audit path.

SANDBOX_EGRESS_HEAD_MAX        :: 8 * 1024
SANDBOX_EGRESS_CLIENT_HELLO_MAX :: 16 * 1024 + 5

// Seams (tests): resolve a name once; dial an exact checked address.
sandbox_egress_resolver: proc(host: string, allocator: runtime.Allocator) -> ([]net.Address, bool) = sandbox_egress_resolve_default
sandbox_egress_dialer: proc(addr: net.Address, port: int) -> (net.TCP_Socket, bool) = sandbox_egress_dial_default

@(private = "file")
sandbox_egress_resolve_default :: proc(host: string, allocator: runtime.Allocator) -> ([]net.Address, bool) {
	ep4, ep6, err := net.resolve(host)
	out := make([dynamic]net.Address, allocator)
	if ep4.address != nil do append(&out, ep4.address)
	if ep6.address != nil do append(&out, ep6.address)
	return out[:], err == nil && len(out) > 0
}

@(private = "file")
sandbox_egress_dial_default :: proc(addr: net.Address, port: int) -> (net.TCP_Socket, bool) {
	sock, err := net.dial_tcp(addr, port)
	return sock, err == nil
}

// sandbox_address_forbidden: true for every address a box must never reach.
sandbox_address_forbidden :: proc(addr: net.Address) -> bool {
	switch a in addr {
	case net.IP4_Address:
		return sandbox_ip4_forbidden(a)
	case net.IP6_Address:
		w: [8]u16
		for x, i in a do w[i] = u16(x)
		b: [16]u8
		for x, i in w { b[2 * i] = u8(x >> 8); b[2 * i + 1] = u8(x) }
		all_zero_prefix :: proc(b: []u8) -> bool { for x in b do if x != 0 do return false; return true }
		if all_zero_prefix(b[:15]) && (b[15] == 0 || b[15] == 1) do return true // :: and ::1
		if all_zero_prefix(b[:10]) && b[10] == 0xff && b[11] == 0xff { // ::ffff:a.b.c.d
			return sandbox_ip4_forbidden(net.IP4_Address{b[12], b[13], b[14], b[15]})
		}
		if all_zero_prefix(b[:12]) do return true // deprecated IPv4-compatible
		if w[0] == 0x64 && w[1] == 0xff9b do return true // NAT64 can reach private v4
		if w[0] == 0x2002 do return true // 6to4 can embed private v4
		if w[0] == 0x2001 && w[1] == 0x0db8 do return true // documentation
		if w[0] == 0x2001 && w[1] < 0x0200 do return true // IETF special purpose (Teredo, ORCHID...)
		if w[0] == 0x0100 && w[1] == 0 && w[2] == 0 && w[3] == 0 do return true // discard
		if b[0] & 0xfe == 0xfc do return true // ULA fc00::/7 (incl. fd00:ec2::254 metadata)
		if b[0] == 0xfe && b[1] & 0xc0 == 0x80 do return true // link-local fe80::/10
		if b[0] == 0xfe && b[1] & 0xc0 == 0xc0 do return true // site-local fec0::/10
		if b[0] == 0xff do return true // multicast
		return false
	}
	return true
}

@(private = "file")
sandbox_ip4_forbidden :: proc(a: net.IP4_Address) -> bool {
	switch {
	case a[0] == 0: return true                                   // this network
	case a[0] == 10: return true                                  // RFC1918
	case a[0] == 100 && a[1] & 0xc0 == 64: return true            // CGNAT 100.64/10
	case a[0] == 127: return true                                 // loopback
	case a[0] == 169 && a[1] == 254: return true                  // link-local, cloud metadata
	case a[0] == 172 && a[1] & 0xf0 == 16: return true            // RFC1918
	case a[0] == 192 && a[1] == 0 && a[2] == 0: return true       // IETF protocol assignments
	case a[0] == 192 && a[1] == 0 && a[2] == 2: return true       // documentation
	case a[0] == 192 && a[1] == 88 && a[2] == 99: return true     // 6to4 relay
	case a[0] == 192 && a[1] == 168: return true                  // RFC1918
	case a[0] == 198 && a[1] & 0xfe == 18: return true            // benchmarking
	case a[0] == 198 && a[1] == 51 && a[2] == 100: return true    // documentation
	case a[0] == 203 && a[1] == 0 && a[2] == 113: return true     // documentation
	case a[0] >= 224: return true                                 // multicast, reserved, broadcast
	}
	return false
}

// sandbox_egress_parse_connect parses a CONNECT head ("CONNECT host:port HTTP/1.x").
// Returns the lowercased host and the port; reason is set when it is refused.
sandbox_egress_parse_connect :: proc(head: string) -> (host: string, port: int, status: int, reason: string) {
	line_end := strings.index(head, "\r\n")
	if line_end < 0 do return "", 0, 400, "malformed request"
	parts := strings.split(head[:line_end], " ", context.temp_allocator)
	if len(parts) != 3 || (parts[2] != "HTTP/1.1" && parts[2] != "HTTP/1.0") do return "", 0, 400, "malformed request line"
	if parts[0] != "CONNECT" do return "", 0, 405, "only CONNECT is proxied (plain HTTP is not allowed)"
	authority := parts[1]
	colon := strings.last_index_byte(authority, ':')
	if colon <= 0 do return "", 0, 400, "CONNECT target must be host:port"
	p, ok := strconv.parse_int(authority[colon + 1:], 10)
	if !ok || p <= 0 || p > 65535 do return "", 0, 400, "bad port"
	host = strings.to_lower(authority[:colon], context.temp_allocator)
	if p != 443 do return host, p, 403, "only port 443 is allowed"
	if strings.has_prefix(host, "[") || !sandbox_egress_host_pattern_valid(host) || strings.has_prefix(host, "*.") {
		return host, p, 403, "the target must be a host name (IP literals are not allowed)"
	}
	return host, p, 0, ""
}

// sandbox_tls_client_hello_sni returns the server_name of a ClientHello carried
// in one TLS record (rec = the full record including its 5-byte header).
sandbox_tls_client_hello_sni :: proc(rec: []byte) -> (sni: string, ok: bool) {
	if len(rec) < 5 + 4 || rec[0] != 0x16 || rec[1] != 0x03 do return "", false
	rec_len := int(rec[3]) << 8 | int(rec[4])
	if len(rec) != 5 + rec_len do return "", false
	h := rec[5:]
	if h[0] != 0x01 do return "", false
	hs_len := int(h[1]) << 16 | int(h[2]) << 8 | int(h[3])
	if hs_len + 4 > len(h) do return "", false // fragmented ClientHello: refused
	b := h[4:4 + hs_len]
	i := 2 + 32 // client_version, random
	if i + 1 > len(b) do return "", false
	i += 1 + int(b[i]) // session id
	if i + 2 > len(b) do return "", false
	i += 2 + (int(b[i]) << 8 | int(b[i + 1])) // cipher suites
	if i + 1 > len(b) do return "", false
	i += 1 + int(b[i]) // compression methods
	if i + 2 > len(b) do return "", false
	ext_end := i + 2 + (int(b[i]) << 8 | int(b[i + 1]))
	i += 2
	if ext_end > len(b) do return "", false
	for i + 4 <= ext_end {
		typ := int(b[i]) << 8 | int(b[i + 1])
		n := int(b[i + 2]) << 8 | int(b[i + 3])
		i += 4
		if i + n > ext_end do return "", false
		if typ == 0 { // server_name
			e := b[i:i + n]
			if len(e) < 2 do return "", false
			list_end := 2 + (int(e[0]) << 8 | int(e[1]))
			j := 2
			if list_end > len(e) do return "", false
			for j + 3 <= list_end {
				name_type := e[j]
				name_len := int(e[j + 1]) << 8 | int(e[j + 2])
				j += 3
				if j + name_len > list_end do return "", false
				if name_type == 0 do return string(e[j:j + name_len]), true
				j += name_len
			}
			return "", false
		}
		i += n
	}
	return "", false
}

@(private = "file")
sandbox_egress_refuse :: proc(ch: ^Sandbox_Channel, st: ^sandboxchan.Tunnel_Stream, status: int, target, reason: string) {
	text := strings.concatenate({reason, "\n"}, context.temp_allocator)
	phrase := "Forbidden"
	switch status {
	case 400: phrase = "Bad Request"
	case 405: phrase = "Method Not Allowed"
	case 502: phrase = "Bad Gateway"
	}
	reply := fmt.tprintf("HTTP/1.1 %d %s\r\ncontent-type: text/plain\r\ncontent-length: %d\r\nconnection: close\r\n\r\n%s", status, phrase, len(text), text)
	_ = sandboxchan.stream_write(st, transmute([]byte)reply)
	sandboxchan.stream_close_write(st)
	bridge_sandbox_channel_event(ch, "egress_deny", "deny", fmt.tprintf("CONNECT %s refused: %s", target, reason))
}

// bridge_sandbox_egress_serve handles one egress stream (its own thread; the
// caller owns st and the channel reference).
bridge_sandbox_egress_serve :: proc(ch: ^Sandbox_Channel, st: ^sandboxchan.Tunnel_Stream) {
	// 1. The CONNECT head.
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [4096]byte
	head_end := -1
	for head_end < 0 {
		n, ok := sandboxchan.stream_read(st, chunk[:])
		if !ok || n == 0 do return
		append(&buf, ..chunk[:n])
		head_end = strings.index(string(buf[:]), "\r\n\r\n")
		if head_end < 0 && len(buf) > SANDBOX_EGRESS_HEAD_MAX {
			sandbox_egress_refuse(ch, st, 400, "?", "request head too large")
			return
		}
	}
	host, port, status, reason := sandbox_egress_parse_connect(string(buf[:head_end + 2]))
	target := fmt.tprintf("%s:%d", host, port) if host != "" else "?"
	if status != 0 {
		sandbox_egress_refuse(ch, st, status, target, reason)
		return
	}
	if ch.boundary == nil || !bridge_sandbox_egress_host_allowed(ch.boundary, host) {
		sandbox_egress_refuse(ch, st, 403, target, "host is not on the sandbox egress allowlist")
		return
	}
	// 2. Resolve ONCE; every answer must be public; keep the checked address.
	addrs, resolved := sandbox_egress_resolver(host, context.temp_allocator)
	if !resolved || len(addrs) == 0 {
		sandbox_egress_refuse(ch, st, 502, target, "host does not resolve")
		return
	}
	for a in addrs {
		if sandbox_address_forbidden(a) {
			sandbox_egress_refuse(ch, st, 403, target, fmt.tprintf("host resolves to a private, loopback, link-local or metadata address (%s)", net.address_to_string(a, context.temp_allocator)))
			return
		}
	}
	dial_addr := addrs[0]
	for a in addrs do if _, v4 := a.(net.IP4_Address); v4 { dial_addr = a; break }
	ok_reply := "HTTP/1.1 200 Connection established\r\n\r\n"
	if !sandboxchan.stream_write(st, transmute([]byte)ok_reply) do return
	// 3. The first TLS record must be a ClientHello for this very host.
	rest := buf[head_end + 4:]
	hello := make([dynamic]byte, context.temp_allocator)
	append(&hello, ..rest)
	for {
		if len(hello) >= 5 {
			need := 5 + (int(hello[3]) << 8 | int(hello[4]))
			if need > SANDBOX_EGRESS_CLIENT_HELLO_MAX do break
			if len(hello) >= need do break
		}
		n, ok := sandboxchan.stream_read(st, chunk[:])
		if !ok || n == 0 do return
		append(&hello, ..chunk[:n])
		if len(hello) > SANDBOX_EGRESS_CLIENT_HELLO_MAX + len(chunk) do break
	}
	rec_len := 5 + (int(hello[3]) << 8 | int(hello[4])) if len(hello) >= 5 else 0
	sni, has_sni := "", false
	if rec_len > 0 && rec_len <= len(hello) do sni, has_sni = sandbox_tls_client_hello_sni(hello[:rec_len])
	if !has_sni || strings.to_lower(sni, context.temp_allocator) != host {
		sandboxchan.stream_reset(st)
		got := sni if has_sni else "none"
		bridge_sandbox_channel_event(ch, "egress_deny", "deny", fmt.tprintf("CONNECT %s refused: TLS SNI %q does not match the CONNECT host", target, got))
		return
	}
	// 4. Dial the checked address and splice.
	upstream, dialled := sandbox_egress_dialer(dial_addr, port)
	if !dialled {
		sandboxchan.stream_reset(st)
		bridge_sandbox_channel_event(ch, "egress_deny", "deny", fmt.tprintf("CONNECT %s failed: cannot connect to %s", target, net.address_to_string(dial_addr, context.temp_allocator)))
		return
	}
	bridge_sandbox_channel_event(ch, "egress_allow", "allow", fmt.tprintf("CONNECT %s via %s", target, net.address_to_string(dial_addr, context.temp_allocator)))
	if _, err := net.send_tcp(upstream, hello[:]); err != nil {
		sandboxchan.stream_reset(st)
		net.close(upstream)
		return
	}
	sandbox_splice(st, upstream)
}

Sandbox_Splice_Up :: struct {
	st:       ^sandboxchan.Tunnel_Stream,
	upstream: net.TCP_Socket,
}

// sandbox_splice copies bytes both ways until both directions ended, then
// closes upstream. The stream stays owned by the caller.
sandbox_splice :: proc(st: ^sandboxchan.Tunnel_Stream, upstream: net.TCP_Socket) {
	up := new(Sandbox_Splice_Up, runtime.heap_allocator())
	up^ = {st = st, upstream = upstream}
	t := thread.create_and_start_with_poly_data(up, proc(u: ^Sandbox_Splice_Up) {
		buf: [sandboxchan.TUNNEL_DATA_MAX]byte
		for {
			n, ok := sandboxchan.stream_read(u.st, buf[:])
			if !ok {
				net.shutdown(u.upstream, .Both) // reset: unblock the down copy too
				break
			}
			if n == 0 {
				net.shutdown(u.upstream, .Send)
				break
			}
			if _, err := net.send_tcp(u.upstream, buf[:n]); err != nil {
				sandboxchan.stream_reset(u.st)
				net.shutdown(u.upstream, .Both)
				break
			}
		}
	})
	buf: [sandboxchan.TUNNEL_DATA_MAX]byte
	for {
		n, err := net.recv_tcp(upstream, buf[:])
		if err != nil {
			sandboxchan.stream_reset(st)
			break
		}
		if n == 0 {
			sandboxchan.stream_close_write(st)
			break
		}
		if !sandboxchan.stream_write(st, buf[:n]) {
			net.shutdown(upstream, .Both)
			break
		}
	}
	thread.join(t)
	thread.destroy(t)
	free(up, runtime.heap_allocator())
	net.close(upstream)
}
