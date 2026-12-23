#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// M1.5: the box's routes out (spec §5.5, §5.6, §8 "Proxy" and "Model endpoint").

// ---- unit: address classes, policy, CONNECT, SNI --------------------------------

@(test)
test_sandbox_address_classes :: proc(t: ^testing.T) {
	forbidden := []string{
		"127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", "169.254.0.1",
		"100.64.0.1", "100.127.255.255", "0.0.0.0", "224.0.0.1", "255.255.255.255", "198.18.0.1", "192.0.2.1",
		"::1", "::", "fe80::1", "fc00::1", "fd00:ec2::254", "::ffff:10.0.0.1", "::ffff:169.254.169.254",
		"64:ff9b::a00:1", "2002:a00:1::", "ff02::1", "2001:db8::1",
	}
	allowed := []string{"93.184.216.34", "1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111", "::ffff:93.184.216.34"}
	for s in forbidden {
		a := net.parse_address(s)
		testing.expectf(t, a != nil && sandbox_address_forbidden(a), "%s must be refused", s)
	}
	for s in allowed {
		a := net.parse_address(s)
		testing.expectf(t, a != nil && !sandbox_address_forbidden(a), "%s must be allowed", s)
	}
}

@(test)
test_sandbox_policy_file_rules :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	// Defaults: package registries only, no git remotes.
	testing.expect(t, bridge_sandbox_egress_host_allowed(b, "registry.npmjs.org"), "npm by default")
	testing.expect(t, !bridge_sandbox_egress_host_allowed(b, "github.com"), "no git remote by default")
	ok, _ := bridge_sandbox_policy_apply(b, `{"egress":{"allow":["example.org","*.example.net"]},"model":{"requests_per_minute":99999,"max_tokens_per_launch":5}}`)
	testing.expect(t, ok, "valid policy")
	testing.expect(t, bridge_sandbox_egress_host_allowed(b, "example.org"), "exact")
	testing.expect(t, !bridge_sandbox_egress_host_allowed(b, "sub.example.org"), "exact entry is not a wildcard")
	testing.expect(t, bridge_sandbox_egress_host_allowed(b, "a.b.example.net"), "wildcard subdomain")
	testing.expect(t, !bridge_sandbox_egress_host_allowed(b, "example.net"), "wildcard excludes the apex")
	testing.expect(t, !bridge_sandbox_egress_host_allowed(b, "badexample.net"), "suffix needs a dot boundary")
	testing.expect(t, !bridge_sandbox_egress_host_allowed(b, "registry.npmjs.org"), "an explicit list replaces the defaults")
	testing.expect_value(t, b.rpm, SANDBOX_MODEL_MAX_RPM) // clamped to the bridge maximum
	testing.expect_value(t, b.token_cap, i64(5))
	for bad in ([]string{`{"egress":{"allow":["10.0.0.1"]}}`, `{"egress":{"allow":["Example.org"]}}`, `{"egress":{"allow":["ex ample.org"]}}`,
	                     `{"egress":{"allow":["localhost"]}}`, `{"egress":{"allow":["*"]}}`, `not json`, `{"model":{"requests_per_minute":-1}}`}) {
		bad_ok, _ := bridge_sandbox_policy_apply(b, bad)
		testing.expectf(t, !bad_ok, "invalid policy refused: %s", bad)
	}
	testing.expect(t, bridge_sandbox_egress_host_allowed(b, "example.org"), "a refused file leaves the policy unchanged")
	// A project file on disk; a broken one fails the load.
	dir := fmt.tprintf("/tmp/sbx-policy-%d", os.get_pid())
	ninjy, _ := filepath.join({dir, ".ninjy"}, context.temp_allocator)
	_ = os.make_directory_all(ninjy)
	defer os.remove_all(dir)
	no_file_ok, _ := bridge_sandbox_policy_load(b, dir)
	testing.expect(t, no_file_ok, "no policy file: defaults")
	policy_path, _ := filepath.join({dir, SANDBOX_POLICY_FILE}, context.temp_allocator)
	_ = os.write_entire_file(policy_path, `{"egress":{"allow":["broken host"]}}`)
	load_ok, reason := bridge_sandbox_policy_load(b, dir)
	testing.expectf(t, !load_ok && reason != "", "invalid project file fails closed (%s)", reason)
}

@(test)
test_sandbox_connect_parse :: proc(t: ^testing.T) {
	Case :: struct { head: string, status: int }
	cases := []Case{
		{"CONNECT Example.org:443 HTTP/1.1\r\nHost: x\r\n", 0},
		{"CONNECT example.org:80 HTTP/1.1\r\n", 403},
		{"CONNECT 93.184.216.34:443 HTTP/1.1\r\n", 403},
		{"CONNECT [::1]:443 HTTP/1.1\r\n", 403},
		{"GET http://example.org/ HTTP/1.1\r\n", 405},
		{"CONNECT example.org HTTP/1.1\r\n", 400},
		{"CONNECT example.org:443\r\n", 400},
	}
	for c in cases {
		host, _, status, _ := sandbox_egress_parse_connect(c.head)
		testing.expectf(t, status == c.status, "%q -> %d, want %d", c.head, status, c.status)
		if c.status == 0 do testing.expect_value(t, host, "example.org")
	}
}

// test_client_hello builds a minimal TLS 1.2 record carrying a ClientHello with
// the given SNI ("" = no server_name extension).
test_client_hello :: proc(sni: string, allocator := context.temp_allocator) -> []byte {
	body := make([dynamic]byte, allocator)
	append(&body, 0x03, 0x03)
	for _ in 0..<32 do append(&body, 0)
	append(&body, 0)              // session id
	append(&body, 0x00, 0x02, 0x13, 0x01) // one cipher suite
	append(&body, 0x01, 0x00)     // compression: null
	ext := make([dynamic]byte, allocator)
	append(&ext, 0x00, 0x2b, 0x00, 0x03, 0x02, 0x03, 0x04) // supported_versions, before SNI
	if sni != "" {
		n := len(sni)
		append(&ext, 0x00, 0x00, u8((n + 5) >> 8), u8(n + 5), u8((n + 3) >> 8), u8(n + 3), 0x00, u8(n >> 8), u8(n))
		append(&ext, ..transmute([]byte)sni)
	}
	append(&body, u8(len(ext) >> 8), u8(len(ext)))
	append(&body, ..ext[:])
	hs := make([dynamic]byte, allocator)
	append(&hs, 0x01, 0, u8(len(body) >> 8), u8(len(body)))
	append(&hs, ..body[:])
	rec := make([dynamic]byte, allocator)
	append(&rec, 0x16, 0x03, 0x01, u8(len(hs) >> 8), u8(len(hs)))
	append(&rec, ..hs[:])
	return rec[:]
}

@(test)
test_sandbox_tls_sni_parse :: proc(t: ^testing.T) {
	sni, ok := sandbox_tls_client_hello_sni(test_client_hello("registry.npmjs.org"))
	testing.expect(t, ok && sni == "registry.npmjs.org", "SNI found")
	_, none := sandbox_tls_client_hello_sni(test_client_hello(""))
	testing.expect(t, !none, "no SNI")
	rec := test_client_hello("a.example")
	_, cut := sandbox_tls_client_hello_sni(rec[:len(rec) - 3])
	testing.expect(t, !cut, "truncated record refused")
	_, junk := sandbox_tls_client_hello_sni(transmute([]byte)string("GET / HTTP/1.1\r\n\r\n"))
	testing.expect(t, !junk, "not TLS")
}

@(test)
test_sandbox_usage_scan_across_chunks :: proc(t: ^testing.T) {
	s: Sandbox_Usage_Scan
	sandbox_usage_scan_feed(&s, transmute([]byte)string(`event: message_start\ndata: {"usage":{"input_tokens":120,"cache_creation_input_tokens":30,"cache_read_input_tokens":9999,"output_tok`))
	sandbox_usage_scan_feed(&s, transmute([]byte)string(`ens":1}}\n\nevent: message_delta\ndata: {"usage":{"output_tokens":4`))
	sandbox_usage_scan_feed(&s, transmute([]byte)string(`2}}`))
	testing.expect_value(t, s.input, i64(120))
	testing.expect_value(t, s.cache_creation, i64(30))
	testing.expect_value(t, s.output, i64(42))
	testing.expect_value(t, sandbox_usage_scan_total(&s), i64(192))
}

// ---- end to end over a real channel ----------------------------------------------

@(private = "file")
Test_Box :: struct {
	sock:   local_socket.Socket,
	writer: sandboxchan.Writer,
	mux:    sandboxchan.Mux,
	done:   sync.Sema,
}

@(private = "file")
test_box_reader :: proc(b: ^Test_Box) {
	heap := runtime.heap_allocator()
	for {
		id, payload, ok := sandboxchan.read_frame(b.sock, heap)
		if !ok do break
		if sandboxchan.is_tunnel(id) do _, _ = sandboxchan.mux_dispatch(&b.mux, id, payload, heap)
		delete(payload, heap)
	}
	sandboxchan.mux_fail_all(&b.mux)
	sync.sema_post(&b.done)
}

@(private = "file")
test_box_open :: proc(instance: string, b: ^Sandbox_Boundary) -> ^Test_Box {
	box_end, ok := bridge_sandbox_channel_open(instance, strings.concatenate({"hash_", instance}, context.temp_allocator), "chain_t", "proj_t", b)
	if !ok do return nil
	tb := new(Test_Box, runtime.heap_allocator())
	tb.sock = box_end
	tb.writer = sandboxchan.Writer{sock = box_end}
	sandboxchan.mux_init(&tb.mux, &tb.writer, accept_opens = false)
	thread.run_with_poly_data(tb, test_box_reader)
	return tb
}

@(private = "file")
test_box_close :: proc(instance: string, tb: ^Test_Box) {
	bridge_sandbox_channel_close(instance)
	sync.sema_wait(&tb.done)
	local_socket.close(tb.sock)
}

// test_read_until reads from st until `marker` appears or the stream ends.
@(private = "file")
test_read_until :: proc(st: ^sandboxchan.Tunnel_Stream, marker: string) -> (got: string, ended: bool) {
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [4096]byte
	for {
		if marker != "" && strings.contains(string(buf[:]), marker) do return string(buf[:]), false
		n, ok := sandboxchan.stream_read(st, chunk[:])
		if !ok || n == 0 do return string(buf[:]), true
		append(&buf, ..chunk[:n])
	}
}

@(private = "file")
Events :: struct { mu: sync.Mutex, list: [dynamic]string }
@(private = "file")
test_events: Events

@(private = "file")
test_events_observe :: proc(kind, instance_id, decision, detail: string) {
	if !strings.has_prefix(instance_id, "inst_m15_") do return
	sync.lock(&test_events.mu)
	defer sync.unlock(&test_events.mu)
	append(&test_events.list, strings.clone(fmt.tprintf("%s|%s|%s", kind, decision, detail), runtime.heap_allocator()))
}

@(private = "file")
test_events_reset :: proc() {
	sync.lock(&test_events.mu)
	defer sync.unlock(&test_events.mu)
	if test_events.list == nil do test_events.list = make([dynamic]string, runtime.heap_allocator())
	for e in test_events.list do delete(e, runtime.heap_allocator())
	clear(&test_events.list)
}

@(private = "file")
test_events_find :: proc(prefix, contains: string) -> bool {
	deadline := time.tick_now()
	for time.tick_since(deadline) < 2 * time.Second {
		sync.lock(&test_events.mu)
		for e in test_events.list {
			if strings.has_prefix(e, prefix) && strings.contains(e, contains) {
				sync.unlock(&test_events.mu)
				return true
			}
		}
		sync.unlock(&test_events.mu)
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// Fake upstream for egress: reads the ClientHello, answers "srv:<n>".
@(private = "file")
Fake_Tls :: struct { listener: net.TCP_Socket, port: int, silent: bool }

@(private = "file")
fake_tls_start :: proc(silent := false) -> ^Fake_Tls {
	l, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return nil
	ep, _ := net.bound_endpoint(l)
	f := new(Fake_Tls, runtime.heap_allocator())
	f^ = {listener = l, port = ep.port, silent = silent}
	thread.run_with_poly_data(f, proc(f: ^Fake_Tls) {
		for {
			c, _, aerr := net.accept_tcp(f.listener)
			if aerr != nil do return
			buf: [65536]byte
			n, _ := net.recv_tcp(c, buf[:])
			if f.silent {
				// Holds the connection open without a byte (idle upstream).
				_, _ = net.recv_tcp(c, buf[:])
				net.close(c)
				continue
			}
			reply := fmt.tprintf("srv:%d", n)
			_, _ = net.send_tcp(c, transmute([]byte)reply)
			net.close(c)
		}
	})
	return f
}

@(private = "file")
Stub_Dns :: struct { calls: int, answers: [][]string, dialed: [dynamic]string, port: int }
@(private = "file")
stub_dns: Stub_Dns

@(private = "file")
stub_resolve :: proc(host: string, allocator: runtime.Allocator) -> ([]net.Address, bool) {
	i := min(stub_dns.calls, len(stub_dns.answers) - 1)
	stub_dns.calls += 1
	out := make([dynamic]net.Address, allocator)
	for s in stub_dns.answers[i] do append(&out, net.parse_address(s))
	return out[:], len(out) > 0
}

@(private = "file")
stub_dial :: proc(addr: net.Address, port: int) -> (net.TCP_Socket, bool) {
	append(&stub_dns.dialed, strings.clone(fmt.tprintf("%s:%d", net.address_to_string(addr, context.temp_allocator), port), runtime.heap_allocator()))
	s, err := net.dial_tcp(net.IP4_Loopback, stub_dns.port)
	return s, err == nil
}

@(private = "file")
egress_try :: proc(tb: ^Test_Box, connect_host: string, sni: string) -> (head: string, rest: string, ended: bool) {
	st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_EGRESS)
	defer sandboxchan.stream_release(st)
	req := fmt.tprintf("CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", connect_host, connect_host)
	_ = sandboxchan.stream_write(st, transmute([]byte)req)
	got, e := test_read_until(st, "\r\n\r\n")
	if e || !strings.has_prefix(got, "HTTP/1.1 200") do return got, "", true
	_ = sandboxchan.stream_write(st, test_client_hello(sni))
	tail, ended2 := test_read_until(st, "")
	return got, tail, ended2
}

// spec §8 Proxy: allowlist, private/metadata refusal after resolution, a single
// resolution (a changed answer cannot redirect the dial), SNI must match, and
// every allow and deny is an event.
@(test)
test_sandbox_egress_end_to_end :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	fake := fake_tls_start()
	if !testing.expect(t, fake != nil, "fake upstream") do return
	defer net.close(fake.listener)
	saved_r, saved_d := sandbox_egress_resolver, sandbox_egress_dialer
	defer { sandbox_egress_resolver, sandbox_egress_dialer = saved_r, saved_d }
	sandbox_egress_resolver, sandbox_egress_dialer = stub_resolve, stub_dial
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	stub_dns = {port = fake.port, dialed = make([dynamic]string, runtime.heap_allocator())}

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	_, _ = bridge_sandbox_policy_apply(b, `{"egress":{"allow":["example.org","*.example.net"]}}`)
	tb := test_box_open("inst_m15_egress", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_egress", tb)

	// Allowed: resolved ONCE; the rebinding answer (10.0.0.1) never takes effect;
	// the dial goes to exactly the checked address; bytes pass unchanged.
	stub_dns.answers = {{"93.184.216.34"}, {"10.0.0.1"}}
	head, rest, _ := egress_try(tb, "example.org:443", "example.org")
	testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 200"), "allowed CONNECT: %q", head)
	testing.expect_value(t, rest, fmt.tprintf("srv:%d", len(test_client_hello("example.org"))))
	testing.expect_value(t, stub_dns.calls, 1)
	testing.expect(t, len(stub_dns.dialed) == 1 && stub_dns.dialed[0] == "93.184.216.34:443", "dialled the checked address")
	testing.expect(t, test_events_find("egress_allow|allow|", "CONNECT example.org:443 via 93.184.216.34"), "allow event")

	refusals := []struct { host, sni, answer, status, event: string }{
		{"github.com:443", "github.com", "140.82.112.3", "403", "not on the sandbox egress allowlist"},
		{"example.org:80", "example.org", "93.184.216.34", "403", "only port 443"},
		{"93.184.216.34:443", "x", "93.184.216.34", "403", "IP literals"},
		{"a.example.net:443", "a.example.net", "10.1.2.3", "403", "private, loopback, link-local or metadata"},
		{"b.example.net:443", "b.example.net", "169.254.169.254", "403", "169.254.169.254"},
		{"c.example.net:443", "c.example.net", "fd00:ec2::254", "403", "fd00:ec2::254"},
	}
	for r in refusals {
		stub_dns.calls = 0
		stub_dns.answers = {{r.answer}}
		before := len(stub_dns.dialed)
		h, _, _ := egress_try(tb, r.host, r.sni)
		testing.expectf(t, strings.has_prefix(h, strings.concatenate({"HTTP/1.1 ", r.status}, context.temp_allocator)), "%s refused with %s: %q", r.host, r.status, h)
		testing.expectf(t, len(stub_dns.dialed) == before, "%s never dialled", r.host)
		testing.expectf(t, test_events_find("egress_deny|deny|", r.event), "%s deny event (%s)", r.host, r.event)
	}
	// A mixed answer (one public, one metadata) is refused as a whole.
	stub_dns.calls = 0
	stub_dns.answers = {{"93.184.216.34", "169.254.169.254"}}
	h2, _, _ := egress_try(tb, "example.org:443", "example.org")
	testing.expectf(t, strings.has_prefix(h2, "HTTP/1.1 403"), "mixed answer refused: %q", h2)
	// SNI must equal the CONNECT host; nothing is dialled otherwise.
	stub_dns.answers = {{"93.184.216.34"}}
	before := len(stub_dns.dialed)
	_, tail, ended := egress_try(tb, "example.org:443", "evil.example.com")
	testing.expect(t, ended && tail == "", "SNI mismatch: stream dropped")
	testing.expect(t, len(stub_dns.dialed) == before, "SNI mismatch: never dialled")
	testing.expect(t, test_events_find("egress_deny|deny|", `TLS SNI "evil.example.com" does not match`), "SNI deny event")
	_, tail2, _ := egress_try(tb, "example.org:443", "")
	testing.expect(t, tail2 == "", "no SNI: dropped")
	for s in stub_dns.dialed do delete(s, runtime.heap_allocator())
	delete(stub_dns.dialed)
}

// Fake model upstream: records each request, answers with a canned response.
@(private = "file")
Fake_Api :: struct { listener: net.TCP_Socket, port: int, mu: sync.Mutex, requests: [dynamic]string, reply: string }

@(private = "file")
fake_api_start :: proc() -> ^Fake_Api {
	l, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return nil
	ep, _ := net.bound_endpoint(l)
	f := new(Fake_Api, runtime.heap_allocator())
	f^ = {listener = l, port = ep.port, requests = make([dynamic]string, runtime.heap_allocator())}
	thread.run_with_poly_data(f, proc(f: ^Fake_Api) {
		for {
			c, _, aerr := net.accept_tcp(f.listener)
			if aerr != nil do return
			buf := make([dynamic]byte, context.temp_allocator)
			chunk: [8192]byte
			for {
				n, rerr := net.recv_tcp(c, chunk[:])
				if rerr != nil || n == 0 do break
				append(&buf, ..chunk[:n])
				text := string(buf[:])
				he := strings.index(text, "\r\n\r\n")
				if he < 0 do continue
				cl := 0
				for line in strings.split(text[:he], "\r\n", context.temp_allocator) {
					if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "content-length:") {
						cl, _ = strconv.parse_int(strings.trim_space(line[15:]))
					}
				}
				if len(buf) >= he + 4 + cl do break
			}
			sync.lock(&f.mu)
			append(&f.requests, strings.clone(string(buf[:]), runtime.heap_allocator()))
			reply := f.reply
			sync.unlock(&f.mu)
			_, _ = net.send_tcp(c, transmute([]byte)reply)
			net.close(c)
			free_all(context.temp_allocator)
		}
	})
	return f
}

@(private = "file")
model_call :: proc(tb: ^Test_Box, st: ^sandboxchan.Tunnel_Stream, request: string) -> string {
	_ = sandboxchan.stream_write(st, transmute([]byte)request)
	got, _ := test_read_until(st, "")
	return got
}

// Reads one response: a chunked one up to its terminating chunk, or one with
// Content-Length.
@(private = "file")
model_read_response :: proc(st: ^sandboxchan.Tunnel_Stream) -> string {
	buf := make([dynamic]byte, context.temp_allocator)
	chunk: [4096]byte
	for {
		text := string(buf[:])
		if he := strings.index(text, "\r\n\r\n"); he >= 0 {
			if strings.contains(strings.to_lower(text[:he], context.temp_allocator), "transfer-encoding: chunked") {
				if strings.has_suffix(text, "0\r\n\r\n") do return text
			} else {
				for line in strings.split(text[:he], "\r\n", context.temp_allocator) {
					if strings.has_prefix(line, "content-length: ") {
						cl, _ := strconv.parse_int(line[16:])
						if len(text) >= he + 4 + cl do return text
					}
				}
			}
		}
		n, ok := sandboxchan.stream_read(st, chunk[:])
		if !ok || n == 0 do return string(buf[:])
		append(&buf, ..chunk[:n])
	}
}

// spec §8 Model endpoint: box credential headers stripped, the host API key
// injected, anthropic-beta forwarded unchanged, a streamed response re-framed,
// keep-alive, path allowlist, no chunked request bodies, rate and token caps,
// OAuth swap only when configured; every request is an event.
@(test)
test_sandbox_model_endpoint_end_to_end :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	api := fake_api_start()
	if !testing.expect(t, api != nil, "fake upstream") do return
	defer net.close(api.listener)
	api.reply = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nrequest-id: req_1\r\ntransfer-encoding: chunked\r\nconnection: close\r\n\r\n" +
		"2c\r\nevent: message_start\ndata: {\"usage\":{\"input_\r\n" + "1f\r\ntokens\":100,\"output_tokens\":7}}\r\n" + "0\r\n\r\n"
	saved_up := sandbox_model_upstream_override
	defer sandbox_model_upstream_override = saved_up
	sandbox_model_upstream_override = fmt.tprintf("http://127.0.0.1:%d", api.port)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	mode := bridge_sandbox_boundary_set_credential(b, {"ANTHROPIC_API_KEY=sk-ant-api03-HOSTKEY", "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-HOSTOAUTH"}, false)
	testing.expect_value(t, mode, Sandbox_Credential_Mode.Api_Key)
	_, _ = bridge_sandbox_policy_apply(b, `{"model":{"requests_per_minute":3,"max_tokens_per_launch":150}}`)
	tb := test_box_open("inst_m15_model", b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_model", tb)

	body := `{"model":"claude-haiku","max_tokens":5,"messages":[]}`
	req := fmt.tprintf("POST /v1/messages?beta=true HTTP/1.1\r\nhost: 127.0.0.1:8080\r\nauthorization: Bearer heimdall-sandbox-placeholder-not-a-secret\r\nx-api-key: sk-box-forged\r\nanthropic-version: 2023-06-01\r\nanthropic-beta: oauth-2025-04-20,claude-code-20250219\r\ncookie: c=1\r\ncontent-type: application/json\r\ncontent-length: %d\r\n\r\n%s", len(body), body)
	st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_MODEL)
	_ = sandboxchan.stream_write(st, transmute([]byte)req)
	resp := model_read_response(st)
	testing.expectf(t, strings.has_prefix(resp, "HTTP/1.1 200 OK\r\n"), "200 relayed: %q", resp)
	testing.expect(t, strings.contains(resp, "request-id: req_1\r\n") && strings.contains(resp, "transfer-encoding: chunked"), "headers relayed, re-framed")
	testing.expect(t, strings.contains(resp, "message_start") && strings.has_suffix(resp, "0\r\n\r\n"), "body streamed")
	sync.lock(&api.mu)
	up := api.requests[0] if len(api.requests) > 0 else ""
	sync.unlock(&api.mu)
	lower := strings.to_lower(up, context.temp_allocator)
	testing.expect(t, strings.has_prefix(up, "POST /v1/messages?beta=true HTTP/1.1"), up)
	testing.expect(t, strings.contains(lower, "x-api-key: sk-ant-api03-hostkey"), "host API key injected")
	testing.expect(t, !strings.contains(lower, "sk-box-forged") && !strings.contains(lower, "authorization:") && !strings.contains(lower, "placeholder"), "box credentials stripped")
	testing.expect(t, !strings.contains(lower, "cookie:"), "cookies stripped")
	testing.expect(t, strings.contains(lower, "anthropic-beta: oauth-2025-04-20,claude-code-20250219"), "anthropic-beta forwarded unchanged")
	testing.expect(t, strings.has_suffix(up, body), "body forwarded")
	testing.expect(t, test_events_find("egress_allow|allow|", "model POST /v1/messages"), "allow event")
	testing.expect_value(t, b.tokens_used, i64(107))

	// Keep-alive: a refused path on the same connection, answered in place.
	bad := "POST /v1/files HTTP/1.1\r\ncontent-length: 0\r\n\r\n"
	_ = sandboxchan.stream_write(st, transmute([]byte)bad)
	r2 := model_read_response(st)
	testing.expectf(t, strings.has_prefix(r2, "HTTP/1.1 403"), "path refused: %q", r2)
	testing.expect(t, test_events_find("egress_deny|deny|", "model POST /v1/files refused"), "deny event")
	// Second allowed request: the token budget (150) is spent after it (214).
	_ = sandboxchan.stream_write(st, transmute([]byte)req)
	r3 := model_read_response(st)
	testing.expect(t, strings.has_prefix(r3, "HTTP/1.1 200"), "second request on the same connection")
	_ = sandboxchan.stream_write(st, transmute([]byte)req)
	r4 := model_read_response(st)
	testing.expectf(t, strings.has_prefix(r4, "HTTP/1.1 403") && strings.contains(r4, "token budget"), "budget refusal: %q", r4)
	testing.expect(t, test_events_find("limit_hit|deny|", "token budget"), "limit_hit event")
	// A chunked request body is refused and the connection closed.
	_ = sandboxchan.stream_write(st, transmute([]byte)string("POST /v1/messages HTTP/1.1\r\ntransfer-encoding: chunked\r\n\r\n0\r\n\r\n"))
	r5, _ := test_read_until(st, "")
	testing.expectf(t, strings.has_prefix(r5, "HTTP/1.1 411"), "chunked refused: %q", r5)
	sandboxchan.stream_release(st)
	bridge_sandbox_boundary_release(b)
	sync.lock(&api.mu)
	testing.expect_value(t, len(api.requests), 2)
	sync.unlock(&api.mu)

	// Rate limit: rpm 1.
	b2 := bridge_sandbox_boundary_new(d.sandbox_model)
	_ = bridge_sandbox_boundary_set_credential(b2, {"ANTHROPIC_API_KEY=sk-ant-api03-HOSTKEY"}, false)
	_, _ = bridge_sandbox_policy_apply(b2, `{"model":{"requests_per_minute":1}}`)
	tb2 := test_box_open("inst_m15_rate", b2)
	bridge_sandbox_boundary_release(b2)
	defer test_box_close("inst_m15_rate", tb2)
	st2 := sandboxchan.mux_open(&tb2.mux, sandboxchan.TUNNEL_KIND_MODEL)
	_ = sandboxchan.stream_write(st2, transmute([]byte)req)
	_ = model_read_response(st2)
	_ = sandboxchan.stream_write(st2, transmute([]byte)req)
	r6 := model_read_response(st2)
	testing.expectf(t, strings.has_prefix(r6, "HTTP/1.1 429") && strings.contains(r6, "retry-after: "), "rate limited: %q", r6)
	sandboxchan.stream_release(st2)

	// OAuth: ignored unless configured; when configured, the bearer is swapped.
	b3 := bridge_sandbox_boundary_new(d.sandbox_model)
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b3, {"CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-HOSTOAUTH"}, false), Sandbox_Credential_Mode.None)
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b3, {strings.concatenate({"CLAUDE_CODE_OAUTH_TOKEN=", d.sandbox_model.oauth_placeholder}, context.temp_allocator)}, true), Sandbox_Credential_Mode.None)
	testing.expect_value(t, bridge_sandbox_boundary_set_credential(b3, {"CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-HOSTOAUTH"}, true), Sandbox_Credential_Mode.OAuth)
	tb3 := test_box_open("inst_m15_oauth", b3)
	bridge_sandbox_boundary_release(b3)
	defer test_box_close("inst_m15_oauth", tb3)
	st3 := sandboxchan.mux_open(&tb3.mux, sandboxchan.TUNNEL_KIND_MODEL)
	_ = sandboxchan.stream_write(st3, transmute([]byte)req)
	_ = model_read_response(st3)
	sandboxchan.stream_release(st3)
	sync.lock(&api.mu)
	up3 := strings.to_lower(api.requests[len(api.requests) - 1], context.temp_allocator)
	sync.unlock(&api.mu)
	testing.expect(t, strings.contains(up3, "authorization: bearer sk-ant-oat01-hostoauth"), "OAuth bearer swapped in")
	testing.expect(t, !strings.contains(up3, "x-api-key") && !strings.contains(up3, "placeholder"), "no box credential, no API key header")

	// No credential at all: 401 from the endpoint, nothing sent upstream.
	b4 := bridge_sandbox_boundary_new(d.sandbox_model)
	tb4 := test_box_open("inst_m15_nocred", b4)
	bridge_sandbox_boundary_release(b4)
	defer test_box_close("inst_m15_nocred", tb4)
	st4 := sandboxchan.mux_open(&tb4.mux, sandboxchan.TUNNEL_KIND_MODEL)
	_ = sandboxchan.stream_write(st4, transmute([]byte)req)
	r7 := model_read_response(st4)
	testing.expectf(t, strings.has_prefix(r7, "HTTP/1.1 401"), "no credential: %q", r7)
	sandboxchan.stream_release(st4)
	sync.lock(&api.mu)
	for r in api.requests do delete(r, runtime.heap_allocator())
	delete(api.requests)
	sync.unlock(&api.mu)
}

// ---- opt-in, real network (HEIMDALL_SANDBOX_NET_TEST=1) ------------------------
//
// Real DNS, real TLS, real upstreams: curl in the role of the box's client,
// through a loopback listener piped into tunnel streams exactly like the in-box
// forwarder. Egress: an allowlisted registry answers; a non-allowlisted host is
// refused. Model: the real upstream rejects the injected (invalid) API key as an
// x-api-key, which shows the box's bearer was stripped and the key injected; with
// HEIMDALL_SANDBOX_TEST_API_KEY set, a real call must succeed (streaming). With
// HEIMDALL_SANDBOX_TEST_OAUTH_TOKEN set instead (subscription), the endpoint runs
// in OAuth-swap mode and a real call must succeed.

@(private = "file")
Net_Pipe :: struct { tb: ^Test_Box, listener: net.TCP_Socket, kind: string }

@(private = "file")
net_pipe_start :: proc(tb: ^Test_Box, kind: string) -> (port: int) {
	l, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return 0
	ep, _ := net.bound_endpoint(l)
	p := new(Net_Pipe, runtime.heap_allocator())
	p^ = {tb = tb, listener = l, kind = kind}
	thread.run_with_poly_data(p, proc(p: ^Net_Pipe) {
		for {
			c, _, aerr := net.accept_tcp(p.listener)
			if aerr != nil do return
			st := sandboxchan.mux_open(&p.tb.mux, p.kind)
			if st == nil { net.close(c); continue }
			Pump :: struct { c: net.TCP_Socket, st: ^sandboxchan.Tunnel_Stream }
			pump := new(Pump, runtime.heap_allocator())
			pump^ = {c, st}
			thread.run_with_poly_data(pump, proc(u: ^Pump) {
				buf: [16384]byte
				for {
					n, rerr := net.recv_tcp(u.c, buf[:])
					if rerr != nil || n == 0 { sandboxchan.stream_close_write(u.st); return }
					if !sandboxchan.stream_write(u.st, buf[:n]) do return
				}
			})
			buf: [16384]byte
			for {
				n, ok := sandboxchan.stream_read(st, buf[:])
				if !ok || n == 0 do break
				if _, serr := net.send_tcp(c, buf[:n]); serr != nil do break
			}
			net.shutdown(c, .Both)
			time.sleep(50 * time.Millisecond)
			net.close(c)
		}
	})
	return ep.port
}

@(private = "file")
run_curl :: proc(args: []string) -> string {
	out, _ := vcs_run(args)
	return out
}

@(test)
test_sandbox_routes_real_network :: proc(t: ^testing.T) {
	if os.get_env("HEIMDALL_SANDBOX_NET_TEST", context.temp_allocator) != "1" do return
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	real_key := os.get_env("HEIMDALL_SANDBOX_TEST_API_KEY", context.temp_allocator)
	oauth := os.get_env("HEIMDALL_SANDBOX_TEST_OAUTH_TOKEN", context.temp_allocator)
	key := real_key if real_key != "" else "sk-ant-api03-heimdall-invalid-test-key"
	if oauth != "" && real_key == "" {
		mode := bridge_sandbox_boundary_set_credential(b, {strings.concatenate({"CLAUDE_CODE_OAUTH_TOKEN=", oauth}, context.temp_allocator)}, true)
		testing.expect_value(t, mode, Sandbox_Credential_Mode.OAuth)
	} else {
		_ = bridge_sandbox_boundary_set_credential(b, {strings.concatenate({"ANTHROPIC_API_KEY=", key}, context.temp_allocator)}, false)
	}
	tb := test_box_open("inst_m15_net", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_net", tb)
	egress := net_pipe_start(tb, sandboxchan.TUNNEL_KIND_EGRESS)
	model := net_pipe_start(tb, sandboxchan.TUNNEL_KIND_MODEL)
	proxy := fmt.tprintf("http://127.0.0.1:%d", egress)

	ok_out := run_curl({"curl", "-sS", "-m", "30", "--proxy", proxy, "-o", "/dev/null", "-w", "%{http_code}", "https://registry.npmjs.org/-/ping"})
	testing.expectf(t, strings.trim_space(ok_out) == "200", "allowlisted registry through the proxy: %q", ok_out)
	testing.expect(t, test_events_find("egress_allow|allow|", "CONNECT registry.npmjs.org:443 via"), "allow event")
	deny_out := run_curl({"curl", "-sS", "-m", "30", "--proxy", proxy, "-o", "/dev/null", "-w", "%{http_code}", "https://github.com/"})
	testing.expectf(t, !strings.contains(deny_out, "200"), "github.com refused: %q", deny_out)
	testing.expect(t, test_events_find("egress_deny|deny|", "CONNECT github.com:443 refused"), "deny event")

	url := fmt.tprintf("http://127.0.0.1:%d/v1/messages", model)
	body := `{"model":"claude-haiku-4-5","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"Reply with exactly: SANDBOX_KEY_OK"}]}`
	box_auth := "authorization: Bearer heimdall-sandbox-placeholder-not-a-secret"
	beta := "anthropic-beta: claude-code-20250219"
	if oauth != "" && real_key == "" {
		// What the CLI sends in OAuth mode: its placeholder bearer and the oauth beta.
		box_auth = strings.concatenate({"authorization: Bearer ", d.sandbox_model.oauth_placeholder}, context.temp_allocator)
		beta = "anthropic-beta: oauth-2025-04-20,claude-code-20250219"
	}
	resp := run_curl({"curl", "-sS", "-m", "60", "-H", box_auth, "-H", "anthropic-version: 2023-06-01", "-H", beta,
		"-H", "content-type: application/json", "--data", body, "-w", "\nHTTP %{http_code}", url})
	if real_key != "" || oauth != "" {
		testing.expectf(t, strings.contains(resp, "HTTP 200") && strings.contains(resp, "message_stop") && strings.contains(resp, "SANDBOX_KEY_OK"), "real API key call streamed: %s", resp)
		fmt.println("sandbox net test: real call through the endpoint (", "API key" if real_key != "" else "subscription OAuth", "):", strings.contains(resp, "SANDBOX_KEY_OK") ? "OK" : "FAILED")
	} else {
		// Anthropic names the header it rejected: x-api-key = ours was injected and
		// the box's bearer placeholder was stripped.
		testing.expectf(t, strings.contains(resp, "HTTP 401") && strings.contains(resp, "x-api-key"), "real upstream saw the injected x-api-key: %s", resp)
	}
	fmt.println("sandbox net test model response:", resp)
}

// ---- review round 1: time bounds, budgets, event flood, launch policy event -----

@(test)
test_sandbox_egress_time_bounds :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	fake := fake_tls_start(silent = true)
	if !testing.expect(t, fake != nil, "fake upstream") do return
	defer net.close(fake.listener)
	saved_r, saved_d := sandbox_egress_resolver, sandbox_egress_dialer
	saved_h, saved_i := sandbox_egress_handshake_timeout, sandbox_egress_idle_timeout
	defer { sandbox_egress_resolver, sandbox_egress_dialer = saved_r, saved_d; sandbox_egress_handshake_timeout, sandbox_egress_idle_timeout = saved_h, saved_i }
	sandbox_egress_resolver, sandbox_egress_dialer = stub_resolve, stub_dial
	sandbox_egress_handshake_timeout, sandbox_egress_idle_timeout = 200 * time.Millisecond, 300 * time.Millisecond
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	stub_dns = {port = fake.port, dialed = make([dynamic]string, runtime.heap_allocator()), answers = {{"93.184.216.34"}}}
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	_, _ = bridge_sandbox_policy_apply(b, `{"egress":{"allow":["example.org"]}}`)
	tb := test_box_open("inst_m15_time", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_time", tb)
	// A box that opens a stream and sends nothing is dropped at the handshake bound.
	st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_EGRESS)
	start := time.tick_now()
	_, ended := test_read_until(st, "never")
	testing.expect(t, ended && time.tick_since(start) < 3 * time.Second, "silent stream dropped at the handshake timeout")
	testing.expect(t, test_events_find("egress_deny|timeout|", "no complete request head"), "handshake timeout event")
	sandboxchan.stream_release(st)
	// An established tunnel with no byte either way is closed at the idle bound.
	start = time.tick_now()
	h, _, ended2 := egress_try(tb, "example.org:443", "example.org")
	testing.expectf(t, strings.has_prefix(h, "HTTP/1.1 200") && ended2, "tunnel opened then ended: %q", h)
	testing.expect(t, time.tick_since(start) < 4 * time.Second, "closed for idleness promptly")
	testing.expect(t, test_events_find("egress_deny|timeout|", "CONNECT example.org:443 closed: idle"), "idle timeout event")
	// A dial to an unroutable address gives up at the connect bound.
	dstart := time.tick_now()
	_, dialled := sandbox_dial_timeout(net.parse_address("10.255.255.1"), 443, 300 * time.Millisecond)
	testing.expect(t, !dialled && time.tick_since(dstart) < 3 * time.Second, "connect timeout")
	for s in stub_dns.dialed do delete(s, runtime.heap_allocator())
	delete(stub_dns.dialed)
}

@(test)
test_sandbox_deny_event_gate_and_budgets :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	emitted, dropped := 0, 0
	for _ in 0..<(SANDBOX_DENY_EVENTS_PER_MIN + 25) {
		emit, _ := bridge_sandbox_deny_event_gate(b, 1_000)
		if emit do emitted += 1
		else do dropped += 1
	}
	testing.expect_value(t, emitted, SANDBOX_DENY_EVENTS_PER_MIN)
	_, suppressed := bridge_sandbox_deny_event_gate(b, 61_001)
	testing.expect_value(t, suppressed, 25)
	// Model body budget: two maximum bodies fit, a third does not until released.
	testing.expect(t, bridge_sandbox_model_body_reserve(b, SANDBOX_MODEL_BODY_MAX), "first")
	testing.expect(t, bridge_sandbox_model_body_reserve(b, SANDBOX_MODEL_BODY_MAX), "second")
	testing.expect(t, !bridge_sandbox_model_body_reserve(b, 1), "over budget")
	bridge_sandbox_model_body_release(b, SANDBOX_MODEL_BODY_MAX)
	testing.expect(t, bridge_sandbox_model_body_reserve(b, 1), "after release")
	// Egress CONNECT rate.
	allowed := 0
	for _ in 0..<(SANDBOX_EGRESS_CONNECTS_PER_MIN + 5) do if bridge_sandbox_egress_admit(b, 5_000) do allowed += 1
	testing.expect_value(t, allowed, SANDBOX_EGRESS_CONNECTS_PER_MIN)
}

// The model endpoint refuses a body that would exceed the box's budget, before
// reading it; an unknown tunnel kind is refused with an event; the launch
// records its effective policy.
@(test)
test_sandbox_model_body_budget_unknown_kind_and_policy_event :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	_ = bridge_sandbox_boundary_set_credential(b, {"ANTHROPIC_API_KEY=sk-ant-api03-HOSTKEY"}, false)
	tb := test_box_open("inst_m15_budget", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_budget", tb)
	head := fmt.tprintf("POST /v1/messages HTTP/1.1\r\ncontent-length: %d\r\n\r\n", SANDBOX_MODEL_BODY_MAX)
	held: [2]^sandboxchan.Tunnel_Stream
	for i in 0..<2 {
		held[i] = sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_MODEL)
		_ = sandboxchan.stream_write(held[i], transmute([]byte)head) // body never sent: budget held
	}
	time.sleep(100 * time.Millisecond)
	st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_MODEL)
	_ = sandboxchan.stream_write(st, transmute([]byte)head)
	r, _ := test_read_until(st, "")
	testing.expectf(t, strings.has_prefix(r, "HTTP/1.1 429") && strings.contains(r, "connection: close"), "over-budget body refused: %q", r)
	testing.expect(t, test_events_find("limit_hit|deny|", "body memory budget"), "limit_hit event")
	sandboxchan.stream_release(st)
	for h in held do sandboxchan.stream_release(h) // resets: the held requests end and release
	odd := sandboxchan.mux_open(&tb.mux, "bogus")
	_, _ = test_read_until(odd, "")
	testing.expect(t, test_events_find("egress_deny|deny|", "unknown kind"), "unknown kind event")
	sandboxchan.stream_release(odd)
	// Launch policy event.
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	bridge_sandbox_register_launch({instance_id = "inst_m15_spawn", chain_id = "c", project_id = "p", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"}, bridge_sandbox_boundary_new(d.sandbox_model))
	defer bridge_sandbox_forget_launch("inst_m15_spawn")
	pok, _ := bridge_sandbox_load_project_policy("inst_m15_spawn", "")
	testing.expect(t, pok, "no project path: defaults")
	testing.expect(t, test_events_find("spawn|ok|", "sandbox policy: egress allow [registry.npmjs.org"), "launch records the effective policy")
}

// ---- M2.2 boundary_access (spec §5.12) -------------------------------------------

@(private = "file")
ACCESS_KEY :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
@(private = "file")
access_state: struct {
	remembered: string, scope: string, chain: string, mac: string, locked: bool, lookups: int,
	remembers: [dynamic]string, // "scope|decision|mac" per remember call
}

// The fake vault MAC: deterministic over the grant fields (the real one is
// keyed from the account vault, which the hub never holds).
@(private = "file")
access_mac :: proc(project_id, chain_id, resource, target_key, decision, scope: string) -> (string, bool) {
	if access_state.locked do return "", false
	h := 0
	for part in ([]string{project_id, chain_id, resource, target_key, decision, scope}) do for c in part do h = (h * 31 + int(c)) % 1_000_000_007
	return fmt.tprintf("%064x", h), true
}

@(private = "file")
Access_Saved :: struct {
	tag: type_of(sandbox_access_tagger), lookup: type_of(sandbox_access_lookup),
	mint: type_of(sandbox_access_minter), remember: type_of(sandbox_access_rememberer),
}

@(private = "file")
access_seams :: proc() -> (saved: Access_Saved) {
	saved = {sandbox_access_tagger, sandbox_access_lookup, sandbox_access_minter, sandbox_access_rememberer}
	access_state = {remembers = make([dynamic]string, context.temp_allocator)}
	// Revocations a previous test applied must not leak into this one.
	for r in ([]string{"host", "service", "browser", ""}) do sandbox_access_key_unrevoke(r, ACCESS_KEY)
	sandbox_access_tagger = proc(resource, target, project_id: string) -> (string, string, bool) {
		if access_state.locked do return "", "", false
		return ACCESS_KEY, "vault:v2:sealed-target", true
	}
	sandbox_access_minter = access_mac
	sandbox_access_lookup = proc(instance_id, resource, target_key: string) -> (Sandbox_Access_Remembered, bool) {
		access_state.lookups += 1
		if access_state.remembered == "" do return {}, true
		scope := access_state.scope if access_state.scope != "" else "chain"
		chain := access_state.chain if access_state.chain != "" else ("chain_t" if scope == "chain" else "")
		mac := access_state.mac
		if mac == "" do mac, _ = access_mac("proj_t", chain, resource, target_key, access_state.remembered, scope)
		if mac == "none" do mac = ""
		return Sandbox_Access_Remembered{decision = access_state.remembered, scope = scope, decision_id = "sad_t", chain_id = chain, project_id = "proj_t", grant_mac = mac}, true
	}
	sandbox_access_rememberer = proc(instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string) -> bool {
		// The rememberer runs on the asking thread; its temp allocator dies with that
		// thread, so the entry lives in the list's own (the test's) allocator.
		append(&access_state.remembers, strings.clone(fmt.tprintf("%s|%s|%s|%s", resource, scope, decision, grant_mac), access_state.remembers.allocator))
		return true
	}
	return
}

@(private = "file")
access_restore :: proc(saved: Access_Saved) {
	sandbox_access_tagger, sandbox_access_lookup, sandbox_access_minter, sandbox_access_rememberer = saved.tag, saved.lookup, saved.mint, saved.remember
}

// access_pending_id: the boundary_access blocker raised for instance ("" = none yet).
@(private = "file")
access_pending :: proc(instance: string) -> (request_id, input, summary: string) {
	sync.mutex_lock(&bridge_permission_mutex)
	defer sync.mutex_unlock(&bridge_permission_mutex)
	for p in bridge_permission_pending {
		if p.agent_instance_id == instance && p.kind == SANDBOX_ACCESS_BLOCKER_KIND && !p.decided {
			return strings.clone(p.request_id, context.temp_allocator), strings.clone(p.input, context.temp_allocator), strings.clone(p.summary, context.temp_allocator)
		}
	}
	return "", "", ""
}

@(private = "file")
access_wait_pending :: proc(instance: string) -> (request_id, input, summary: string) {
	deadline := time.tick_now()
	for time.tick_since(deadline) < 3 * time.Second {
		request_id, input, summary = access_pending(instance)
		if request_id != "" do return
		time.sleep(5 * time.Millisecond)
	}
	return
}

@(private = "file")
Egress_Job :: struct { tb: ^Test_Box, host: string, head, rest: string, ended: bool, done: sync.Sema }

@(private = "file")
egress_job_start :: proc(tb: ^Test_Box, host: string) -> ^Egress_Job {
	j := new(Egress_Job, runtime.heap_allocator())
	j.tb, j.host = tb, host
	thread.run_with_poly_data(j, proc(j: ^Egress_Job) {
		head, rest, ended := egress_try(j.tb, fmt.tprintf("%s:443", j.host), j.host)
		j.head = strings.clone(head, runtime.heap_allocator())
		j.rest = strings.clone(rest, runtime.heap_allocator())
		j.ended = ended
		sync.sema_post(&j.done)
	})
	return j
}

@(test)
test_sandbox_boundary_access_egress_host :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	fake := fake_tls_start()
	if !testing.expect(t, fake != nil, "fake upstream") do return
	defer net.close(fake.listener)
	saved_r, saved_d := sandbox_egress_resolver, sandbox_egress_dialer
	defer { sandbox_egress_resolver, sandbox_egress_dialer = saved_r, saved_d }
	sandbox_egress_resolver, sandbox_egress_dialer = stub_resolve, stub_dial
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	stub_dns = {port = fake.port, answers = [][]string{{"93.184.216.34"}}, dialed = make([dynamic]string, runtime.heap_allocator())}
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	_, _ = bridge_sandbox_policy_apply(b, `{"egress":{"allow":["example.org"]}}`)
	tb := test_box_open("inst_m15_access", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_access", tb)

	// Remembered decisions answer at once, with no card.
	access_state.remembered = "allow"
	head, rest, _ := egress_try(tb, "new.example.com:443", "new.example.com")
	testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 200") && strings.has_prefix(rest, "srv:"), "remembered allow connects: %q %q", head, rest)
	access_state.remembered = "deny"
	head, _, _ = egress_try(tb, "new.example.com:443", "new.example.com")
	testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 403"), "remembered deny refuses: %q", head)
	rid, _, _ := access_pending("inst_m15_access")
	testing.expect(t, rid == "", "no card for remembered decisions")

	// Asked: the user allows; the stream waited and then connects.
	access_state.remembered = ""
	j := egress_job_start(tb, "asked.example.com")
	rid2, input, summary := access_wait_pending("inst_m15_access")
	if !testing.expect(t, rid2 != "", "a boundary_access card was raised") do return
	testing.expectf(t, !strings.contains(input, "asked.example.com") && !strings.contains(summary, "asked.example.com"), "the hub never sees the target in plaintext: %s / %s", input, summary)
	testing.expect(t, strings.contains(input, ACCESS_KEY) && strings.contains(input, `"target_sealed":"vault:v2:sealed-target"`) && strings.contains(input, `"resource":"host"`), input)
	found := false
	for id in bridge_blockers_lease_free_ids() do if id == "inst_m15_access" do found = true
	testing.expect(t, found, "the question goes out with no viewer (lease_free)")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_access", rid2, "allow", "", Bridge_Permission_Seal{sealed = true, target = "asked.example.com", resource = "host"}), "user allows")
	sync.sema_wait(&j.done)
	testing.expectf(t, strings.has_prefix(j.head, "HTTP/1.1 200") && strings.has_prefix(j.rest, "srv:"), "approved CONNECT proceeds: %q %q", j.head, j.rest)

	// Asked: the user refuses.
	j2 := egress_job_start(tb, "refused.example.com")
	rid3, _, _ := access_wait_pending("inst_m15_access")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_access", rid3, "deny", ""), "user denies")
	sync.sema_wait(&j2.done)
	testing.expectf(t, strings.has_prefix(j2.head, "HTTP/1.1 403"), "refused: %q", j2.head)

	// No answer: refused on the timeout.
	sandbox_access_ask_timeout_ms = 200
	head, _, _ = egress_try(tb, "slow.example.com:443", "slow.example.com")
	testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 403"), "timeout refuses: %q", head)

	// Vault locked: no card can be raised; refused.
	access_state.locked = true
	head, _, _ = egress_try(tb, "locked.example.com:443", "locked.example.com")
	testing.expectf(t, strings.has_prefix(head, "HTTP/1.1 403"), "locked vault refuses: %q", head)

	for decision in ([]string{"allow", "deny", "asked", "timeout"}) {
		testing.expectf(t, test_events_find(fmt.tprintf("boundary_access|%s", decision), "\"resource\":\"host\""), "a %s event", decision)
	}
	testing.expect(t, test_events_find("boundary_access|deny", "vault is locked"), "the locked refusal is audited")
}

// An echo server standing in for a host service and for the CDP proxy.
@(private = "file")
echo_start :: proc() -> net.TCP_Socket {
	l, err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if err != nil do return {}
	thread.run_with_poly_data(l, proc(l: net.TCP_Socket) {
		for {
			c, _, aerr := net.accept_tcp(l)
			if aerr != nil do return
			thread.run_with_poly_data(c, proc(c: net.TCP_Socket) {
				buf: [4096]byte
				for {
					n, rerr := net.recv_tcp(c, buf[:])
					if rerr != nil || n <= 0 do break
					if _, serr := net.send_tcp(c, buf[:n]); serr != nil do break
				}
				net.close(c)
			})
		}
	})
	return l
}

@(private = "file")
echo_port: int

@(test)
test_sandbox_boundary_access_service_browser_and_revoke :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	l := echo_start()
	defer net.close(l)
	ep, _ := net.bound_endpoint(l)
	echo_port = ep.port
	saved_dial := sandbox_access_local_dialer
	defer sandbox_access_local_dialer = saved_dial
	sandbox_access_local_dialer = proc(host: string, port: int) -> (net.TCP_Socket, bool) {
		s, err := net.dial_tcp(net.IP4_Loopback, echo_port)
		return s, err == nil
	}

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	ok, why := bridge_sandbox_policy_apply(b, `{"services":{"db":"127.0.0.1:5432","cache":"localhost:6379"}}`)
	testing.expectf(t, ok, "services: %s", why)
	env := bridge_sandbox_services_env(b)
	testing.expectf(t, strings.contains(env, "db=5432") && strings.contains(env, "cache=6379"), "box forwarder list: %s", env)
	tb := test_box_open("inst_m15_svc", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_svc", tb)

	// Undeclared service: refused before any question.
	nope := sandboxchan.mux_open(&tb.mux, "service:nope")
	_, nope_ended := test_read_until(nope, "x")
	testing.expect(t, nope_ended, "an undeclared service is reset")
	sandboxchan.stream_release(nope)
	testing.expect(t, test_events_find("capability_refused|refused", "nope"), "and audited")

	// Declared + approved: spliced to the local address.
	access_state.remembered = "allow"
	st := sandboxchan.mux_open(&tb.mux, "service:db")
	_ = sandboxchan.stream_write(st, transmute([]byte)string("ping"))
	got, _ := test_read_until(st, "ping")
	testing.expectf(t, strings.contains(got, "ping"), "service splice echoes: %q", got)
	// The user revokes the decision: the open stream is reset.
	frame := fmt.tprintf(`{{"type":"sandbox_access_revoked","decision_id":"sad_1","resource":"service","target_key":"%s","chain_id":"chain_t","project_id":"proj_t"}}`, ACCESS_KEY)
	testing.expect(t, bridge_sandbox_access_handle_revoked(frame), "revoke frame applied")
	_, ended := test_read_until(st, "never")
	testing.expect(t, ended, "the revoked stream is reset")
	sandboxchan.stream_release(st)
	testing.expect(t, test_events_find("boundary_access|revoked", "service"), "revocation audited")
	testing.expect(t, !bridge_sandbox_access_handle_revoked(`{"type":"sandbox_access_revoked","target_key":"short"}`), "a malformed key is ignored")

	// Browser with no CDP proxy on this bridge: reset, audited, nothing asked.
	saved_port := sync.atomic_load(&browser_proxy_port_bound)
	defer sync.atomic_store(&browser_proxy_port_bound, saved_port)
	sync.atomic_store(&browser_proxy_port_bound, 0)
	br0 := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
	_, br0_ended := test_read_until(br0, "x")
	testing.expect(t, br0_ended && test_events_find("boundary_access|deny", "not available on this bridge"), "no browser here: refused and audited")
	sandboxchan.stream_release(br0)
	// Browser approved: spliced to the bridge's CDP proxy (echo stand-in).
	sync.atomic_store(&browser_proxy_port_bound, u16(echo_port))
	br := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
	_ = sandboxchan.stream_write(br, transmute([]byte)string("GET /json/version"))
	got_b, _ := test_read_until(br, "GET /json/version")
	testing.expectf(t, strings.contains(got_b, "GET /json/version"), "browser stream reaches the CDP proxy: %q", got_b)
	sandboxchan.stream_release(br)
	testing.expect(t, test_events_find("boundary_access|allow", `"resource":"browser"`), "browser approval audited")

	// Denied: nothing is dialled; the stream is reset.
	access_state.remembered = "deny"
	st2 := sandboxchan.mux_open(&tb.mux, "service:cache")
	_, denied := test_read_until(st2, "x")
	testing.expect(t, denied, "a denied service is reset")
	sandboxchan.stream_release(st2)

	// Only loopback service addresses are accepted.
	b2 := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b2)
	for bad in ([]string{`{"services":{"db":"10.0.0.5:5432"}}`, `{"services":{"Db":"127.0.0.1:5432"}}`, `{"services":{"db":"127.0.0.1:99999"}}`, `{"services":{"db":"example.com:443"}}`, `{"services":{"db":"127.0.0.1"}}`}) {
		bad_ok, _ := bridge_sandbox_policy_apply(b2, bad)
		testing.expectf(t, !bad_ok, "refused: %s", bad)
	}
}

// Review round 1 (blocker): a remembered ALLOW is trusted only with a grant MAC
// the bridge recomputes (the hub cannot mint one) and only for this channel's
// project/chain; browser is never project-wide. Remembering uses the SEALED
// scope noted with the decision.
@(test)
test_sandbox_boundary_access_remembered_grants_verified :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout
	sandbox_access_ask_timeout_ms = 300

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	tb := test_box_open("inst_m15_grant", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_grant", tb)
	ch := sandbox_channel_test_lookup("inst_m15_grant")
	if !testing.expect(t, ch != nil, "channel record") do return

	access_state.remembered = "allow"
	ok1, _ := bridge_sandbox_access_check(ch, "host", "x.example.com")
	testing.expect(t, ok1, "a valid remembered allow admits")
	for c in ([]struct{name, scope, chain, mac, resource: string}{
		{"hub-forged (no MAC)", "project", "", "none", "host"},
		{"wrong MAC", "chain", "", "0000000000000000000000000000000000000000000000000000000000000001", "host"},
		{"another chain", "chain", "chain_other", "", "host"},
		{"browser project-wide", "project", "", "", "browser"},
	}) {
		access_state.scope, access_state.chain, access_state.mac = c.scope, c.chain, c.mac
		before := access_state.lookups
		ok, _ := bridge_sandbox_access_check(ch, c.resource, "x.example.com")
		testing.expectf(t, !ok && access_state.lookups == before + 1, "%s: not trusted (asked, then timed out)", c.name)
	}
	testing.expect(t, test_events_find("boundary_access|asked", "failed verification"), "an unverifiable grant is audited")

	// Asked; the device-sealed scope is project: the bridge mints and remembers it.
	access_state = {remembers = make([dynamic]string, context.temp_allocator)}
	sandbox_access_ask_timeout_ms = 3000
	Ask :: struct { ch: ^Sandbox_Channel, resource: string, ok: bool, done: sync.Sema }
	ask := new(Ask, context.temp_allocator)
	ask^ = {ch = ch, resource = "host"}
	thread.run_with_poly_data(ask, proc(a: ^Ask) { a.ok, _ = bridge_sandbox_access_check(a.ch, a.resource, "y.example.com"); sync.sema_post(&a.done) })
	rid, _, _ := access_wait_pending("inst_m15_grant")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_grant", rid, "allow", "", Bridge_Permission_Seal{sealed = true, scope = "project", target = "y.example.com", resource = "host"}), "allow")
	sync.sema_wait(&ask.done)
	want_mac, _ := access_mac("proj_t", "", "host", ACCESS_KEY, "allow", "project")
	testing.expectf(t, ask.ok && len(access_state.remembers) == 1 && access_state.remembers[0] == fmt.tprintf("host|project|allow|%s", want_mac), "remembered with the sealed scope and a bridge MAC: %v", access_state.remembers[:])
	// Browser: a project-wide approval is kept for the chain only.
	ask2 := new(Ask, context.temp_allocator)
	ask2^ = {ch = ch, resource = "browser"}
	thread.run_with_poly_data(ask2, proc(a: ^Ask) { a.ok, _ = bridge_sandbox_access_check(a.ch, a.resource, "shared-browser"); sync.sema_post(&a.done) })
	rid2, _, _ := access_wait_pending("inst_m15_grant")
	_ = bridge_ext_permission_decide("inst_m15_grant", rid2, "allow", "", Bridge_Permission_Seal{sealed = true, scope = "project", target = "shared-browser", resource = "browser"})
	sync.sema_wait(&ask2.done)
	testing.expectf(t, len(access_state.remembers) == 2 && strings.has_prefix(access_state.remembers[1], "browser|chain|allow|"), "browser kept per chain: %v", access_state.remembers[:])
	// Once (no sealed scope): nothing is remembered.
	ask3 := new(Ask, context.temp_allocator)
	ask3^ = {ch = ch, resource = "host"}
	thread.run_with_poly_data(ask3, proc(a: ^Ask) { a.ok, _ = bridge_sandbox_access_check(a.ch, a.resource, "z.example.com"); sync.sema_post(&a.done) })
	rid3, _, _ := access_wait_pending("inst_m15_grant")
	_ = bridge_ext_permission_decide("inst_m15_grant", rid3, "allow", "", Bridge_Permission_Seal{sealed = true, target = "z.example.com", resource = "host"})
	sync.sema_wait(&ask3.done)
	testing.expect_value(t, len(access_state.remembers), 2)
}

// Review round 1: revocation never writes to a channel (a box that stops reading
// cannot stall the hub reader), catches a stream still being set up, and an
// allow-once for one instance does not admit another.
@(test)
test_sandbox_boundary_access_revoke_nonblocking_and_once_scope :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	l := echo_start()
	defer net.close(l)
	ep, _ := net.bound_endpoint(l)
	echo_port = ep.port
	saved_dial := sandbox_access_local_dialer
	defer sandbox_access_local_dialer = saved_dial
	sandbox_access_local_dialer = proc(host: string, port: int) -> (net.TCP_Socket, bool) {
		if host == "slow" do sync.sema_wait(&slow_dial)
		s, err := net.dial_tcp(net.IP4_Loopback, echo_port)
		return s, err == nil
	}
	saved_port := sync.atomic_load(&browser_proxy_port_bound)
	defer sync.atomic_store(&browser_proxy_port_bound, saved_port)
	sync.atomic_store(&browser_proxy_port_bound, u16(echo_port))

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	_, _ = bridge_sandbox_policy_apply(b, `{"services":{"slowsvc":"127.0.0.1:1"}}`)
	tb := test_box_open("inst_m15_rv", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_rv", tb)

	// Browser approved, then revoked: the revoke returns at once (it only marks
	// streams) and the stream ends; the event names the target.
	access_state.remembered = "allow"
	br := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
	_ = sandboxchan.stream_write(br, transmute([]byte)string("GET /json"))
	got, _ := test_read_until(br, "GET /json")
	testing.expect(t, strings.contains(got, "GET /json"), "browser connected")
	start := time.tick_now()
	n := bridge_sandbox_access_revoke("browser", ACCESS_KEY)
	testing.expectf(t, n == 1 && time.tick_since(start) < 200 * time.Millisecond, "revoke returns promptly (%d, %v)", n, time.tick_since(start))
	_, ended := test_read_until(br, "never")
	testing.expect(t, ended, "the revoked browser stream is reset")
	sandboxchan.stream_release(br)
	testing.expect(t, test_events_find("boundary_access|revoked", "shared-browser"), "the revoked event names the target")

	// Revoked while the dial is still in progress: registered before the dial,
	// so the splice never starts.
	slow_dial = {}
	sandbox_access_local_dialer = proc(host: string, port: int) -> (net.TCP_Socket, bool) {
		sync.sema_wait(&slow_dial)
		s, err := net.dial_tcp(net.IP4_Loopback, echo_port)
		return s, err == nil
	}
	sv := sandboxchan.mux_open(&tb.mux, "service:slowsvc")
	// Wait until it is approved and blocked in the dial (its grant registered).
	revoked_n := 0
	for spin := time.tick_now(); revoked_n == 0 && time.tick_since(spin) < 5 * time.Second; {
		revoked_n = bridge_sandbox_access_revoke("service", ACCESS_KEY)
		if revoked_n == 0 do time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, revoked_n, 1)
	sync.sema_post(&slow_dial)
	_ = sandboxchan.stream_write(sv, transmute([]byte)string("ping"))
	got_sv, ended_sv := test_read_until(sv, "ping")
	testing.expectf(t, ended_sv && !strings.contains(got_sv, "ping"), "revoked during setup: never spliced (%q)", got_sv)
	sandboxchan.stream_release(sv)

	// Allow once for one instance does not admit a second instance: no remembered
	// decision, so the second asks again (and here times out).
	access_state.remembered = ""
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout
	sandbox_access_ask_timeout_ms = 300
	b2 := bridge_sandbox_boundary_new(d.sandbox_model)
	tb2 := test_box_open("inst_m15_rv2", b2)
	bridge_sandbox_boundary_release(b2)
	if !testing.expect(t, tb2 != nil, "second channel") do return
	defer test_box_close("inst_m15_rv2", tb2)
	ch2 := sandbox_channel_test_lookup("inst_m15_rv2")
	ok2, _ := bridge_sandbox_access_check(ch2, "browser", "shared-browser")
	testing.expect(t, !ok2 && test_events_find("boundary_access|asked", "browser"), "the second instance is asked, not admitted")

	// Nil boundary: fail closed, never asks.
	nb := Sandbox_Channel{instance_id = "inst_m15_nb", project_id = "proj_t"}
	ok3, _ := bridge_sandbox_access_check(&nb, "host", "a.example.com")
	testing.expect(t, !ok3 && test_events_find("boundary_access|deny", "no sandbox boundary"), "nil boundary refuses")
}

@(private = "file")
slow_dial: sync.Sema

// Review round 2 (blocker + major): the scope is fixed by the call that decides
// the request, and an allow must name the very resource and target the bridge
// asked about; system refusals and stream opens are bounded per box.
@(test)
test_sandbox_boundary_access_seal_bound_to_decision_and_target :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout
	sandbox_access_ask_timeout_ms = 3000

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	tb := test_box_open("inst_m15_seal", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_seal", tb)
	ch := sandbox_channel_test_lookup("inst_m15_seal")

	Ask :: struct { ch: ^Sandbox_Channel, target: string, ok: bool, done: sync.Sema }
	start_ask :: proc(ch: ^Sandbox_Channel, target: string) -> ^Ask {
		a := new(Ask, context.temp_allocator)
		a^ = {ch = ch, target = target}
		thread.run_with_poly_data(a, proc(a: ^Ask) { a.ok, _ = bridge_sandbox_access_check(a.ch, "host", a.target); sync.sema_post(&a.done) })
		return a
	}

	// (1) Sealed allow-once, then an unsealed deny claiming scope=project: the
	// second frame changes nothing, so nothing is remembered.
	a1 := start_ask(ch, "one.example.com")
	r1, _, _ := access_wait_pending("inst_m15_seal")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_seal", r1, "allow", "", Bridge_Permission_Seal{sealed = true, target = "one.example.com", resource = "host"}), "sealed allow-once")
	_ = bridge_ext_permission_decide("inst_m15_seal", r1, "deny", "", Bridge_Permission_Seal{scope = "project"})
	sync.sema_wait(&a1.done)
	testing.expectf(t, a1.ok && len(access_state.remembers) == 0, "allowed once, nothing remembered: %v", access_state.remembers[:])

	// (2) An unsealed frame for another instance first (decides nothing), then a
	// sealed allow without a scope: once, nothing remembered.
	a2 := start_ask(ch, "two.example.com")
	r2, _, _ := access_wait_pending("inst_m15_seal")
	testing.expect(t, !bridge_ext_permission_decide("inst_m15_other", r2, "deny", "", Bridge_Permission_Seal{scope = "project"}), "a frame for another instance decides nothing")
	_ = bridge_ext_permission_decide("inst_m15_seal", r2, "allow", "", Bridge_Permission_Seal{sealed = true, target = "two.example.com", resource = "host"})
	sync.sema_wait(&a2.done)
	testing.expectf(t, a2.ok && len(access_state.remembers) == 0, "still nothing remembered: %v", access_state.remembers[:])

	// (3) A sealed allow naming another target (the card showed something else):
	// refused at once and audited; never remembered.
	a3 := start_ask(ch, "three.example.com")
	r3, _, _ := access_wait_pending("inst_m15_seal")
	_ = bridge_ext_permission_decide("inst_m15_seal", r3, "allow", "", Bridge_Permission_Seal{sealed = true, scope = "project", target = "github.com", resource = "host"})
	sync.sema_wait(&a3.done)
	testing.expect(t, !a3.ok && len(access_state.remembers) == 0, "a mismatched target is refused")
	testing.expect(t, test_events_find("boundary_access|deny", "does not name this request"), "and audited")
	// An unsealed allow is refused the same way.
	a4 := start_ask(ch, "four.example.com")
	r4, _, _ := access_wait_pending("inst_m15_seal")
	_ = bridge_ext_permission_decide("inst_m15_seal", r4, "allow", "", Bridge_Permission_Seal{target = "four.example.com", resource = "host"})
	sync.sema_wait(&a4.done)
	testing.expect(t, !a4.ok, "an unsealed allow is refused")

	// (4) A revoked key is not trusted even if the hub keeps serving the row.
	access_state.remembered = "allow"
	ok5, _ := bridge_sandbox_access_check(ch, "host", "five.example.com")
	testing.expect(t, ok5, "remembered allow")
	frame := fmt.tprintf(`{{"type":"sandbox_access_revoked","resource":"host","target_key":"%s"}}`, ACCESS_KEY)
	_ = bridge_sandbox_access_handle_revoked(frame)
	sandbox_access_ask_timeout_ms = 200
	ok6, _ := bridge_sandbox_access_check(ch, "host", "five.example.com")
	testing.expect(t, !ok6, "a revoked key's stale row is ignored (asked again, timed out)")
	sandbox_access_key_unrevoke("host", ACCESS_KEY)
}

@(test)
test_sandbox_boundary_access_flood_bounded :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_port := sync.atomic_load(&browser_proxy_port_bound)
	defer sync.atomic_store(&browser_proxy_port_bound, saved_port)
	sync.atomic_store(&browser_proxy_port_bound, 0)

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	tb := test_box_open("inst_m15_flood", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_flood", tb)
	ch := sandbox_channel_test_lookup("inst_m15_flood")
	// 500 browser opens with no proxy, served directly (the stream thread's path).
	for _ in 0..<500 {
		st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
		if st == nil do break
		sandboxchan.stream_release(st)
	}
	time.sleep(500 * time.Millisecond)
	sync.lock(&test_events.mu)
	n := 0
	for e in test_events.list do if strings.has_prefix(e, "boundary_access|") do n += 1
	sync.unlock(&test_events.mu)
	testing.expectf(t, n <= SANDBOX_DENY_EVENTS_PER_MIN + 1, "refusal events bounded (%d)", n)
	testing.expect_value(t, access_state.lookups, 0)
	// With a proxy bound, opens past the per-box bound make no hub lookup.
	access_state.remembered = "deny"
	for i in 0..<400 {
		_ = i
		st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
		if st == nil { time.sleep(time.Millisecond); continue }
		sandboxchan.stream_release(st)
	}
	_ = ch
	sync.atomic_store(&browser_proxy_port_bound, 1)
	for i in 0..<400 {
		_ = i
		st := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
		if st == nil { time.sleep(time.Millisecond); continue }
		sandboxchan.stream_release(st)
	}
	time.sleep(500 * time.Millisecond)
	testing.expectf(t, access_state.lookups <= SANDBOX_EGRESS_CONNECTS_PER_MIN, "hub lookups bounded per box (%d)", access_state.lookups)
}

// ---- A5: ham-ctl browser (agent.browser.*) behind the browser boundary card ------

@(private = "file")
Verb_Ask :: struct { conn: Caller_Conn, method: string, refused: bool, message: string, done: sync.Sema }

@(private = "file")
verb_ask_start :: proc(instance, method: string) -> ^Verb_Ask {
	a := new(Verb_Ask, runtime.heap_allocator())
	a.conn = Caller_Conn{transport = .Channel, channel_instance = instance, channel_token_hash = strings.concatenate({"hash_", instance}, runtime.heap_allocator())}
	a.method = method
	thread.run_with_poly_data(a, proc(a: ^Verb_Ask) {
		_, refused, message := bridge_sandbox_channel_admit(&a.conn, a.method, `{}`)
		a.refused, a.message = refused, message
		sync.sema_post(&a.done)
	})
	return a
}

@(private = "file")
verb_admit :: proc(instance, method: string) -> (refused: bool, message: string) {
	conn := Caller_Conn{transport = .Channel, channel_instance = instance, channel_token_hash = strings.concatenate({"hash_", instance}, context.temp_allocator)}
	_, refused, message = bridge_sandbox_channel_admit(&conn, method, `{}`)
	return
}

// A box's agent.browser.* calls ask with the browser card. Allow admits them for
// the launch; deny, no answer and a launch without a boundary refuse with a
// message the agent can act on, and each is audited as boundary_access (never
// as capability_refused).
@(test)
test_sandbox_browser_verbs_allow_deny_timeout_no_boundary :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout
	sandbox_access_ask_timeout_ms = 5000

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	tb := test_box_open("inst_m15_bv", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_bv", tb)

	// Deny: refused with the user's answer; nothing is kept, so the next command asks again.
	a := verb_ask_start("inst_m15_bv", "agent.browser.open")
	rid, input, summary := access_wait_pending("inst_m15_bv")
	if !testing.expect(t, rid != "", "the browser card was raised") do return
	testing.expectf(t, strings.contains(input, `"resource":"browser"`) && strings.contains(input, ACCESS_KEY) && strings.contains(summary, "shared browser"), "the same browser card as the stream: %s / %s", input, summary)
	testing.expect(t, bridge_ext_permission_decide("inst_m15_bv", rid, "deny", ""), "user denies")
	sync.sema_wait(&a.done)
	testing.expectf(t, a.refused && strings.contains(a.message, "the user denied"), "deny refuses with a clear message: %q", a.message)
	testing.expect(t, test_events_find("boundary_access|deny", "user refused (once)"), "the user's deny is recorded")
	testing.expect_value(t, len(access_state.remembers), 0)

	// The refusal reaches the box as capability_refused with that message.
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_m15_bv", channel_token_hash = "hash_inst_m15_bv"}
	Reply :: struct { conn: ^Caller_Conn, refused_clearly: bool, done: sync.Sema }
	rp := new(Reply, context.temp_allocator)
	rp.conn = &conn
	thread.run_with_poly_data(rp, proc(r: ^Reply) {
		text := bridge_local_endpoint_handle_jsonl_line(`{"v":1,"id":"q","method":"agent.browser.tabs","params":{}}`, r.conn)
		r.refused_clearly = strings.contains(text, `"capability_refused"`) && strings.contains(text, "the user denied")
		delete(text)
		sync.sema_post(&r.done)
	})
	rid_q, _, _ := access_wait_pending("inst_m15_bv")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_bv", rid_q, "deny", ""), "user denies again")
	sync.sema_wait(&rp.done)
	testing.expect(t, rp.refused_clearly, "the box sees capability_refused with the user's answer")

	// No answer: refused on the timeout.
	sandbox_access_ask_timeout_ms = 200
	refused, message := verb_admit("inst_m15_bv", "agent.browser.snapshot")
	testing.expectf(t, refused && strings.contains(message, "did not answer"), "timeout refuses: %q", message)
	testing.expect(t, test_events_find("boundary_access|timeout", `"resource":"browser"`), "the timeout is recorded")

	// Allow once: this command and the following ones of this launch, with no new card.
	sandbox_access_ask_timeout_ms = 5000
	a2 := verb_ask_start("inst_m15_bv", "agent.browser.open")
	rid2, _, _ := access_wait_pending("inst_m15_bv")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_bv", rid2, "allow", "", Bridge_Permission_Seal{sealed = true, target = SANDBOX_BROWSER_TARGET, resource = SANDBOX_BROWSER_RESOURCE}), "user allows once")
	sync.sema_wait(&a2.done)
	testing.expectf(t, !a2.refused, "allow admits the command: %q", a2.message)
	testing.expect(t, test_events_find("boundary_access|allow", "user approved (once)"), "the allow is recorded")
	lookups := access_state.lookups
	for m in ([]string{"agent.browser.tabs", "agent.browser.snapshot", "agent.browser.click", "agent.browser.record_stop"}) {
		r, why := verb_admit("inst_m15_bv", m)
		testing.expectf(t, !r, "%s is admitted for the launch: %q", m, why)
	}
	rid_none, _, _ := access_pending("inst_m15_bv")
	testing.expect(t, rid_none == "" && access_state.lookups == lookups, "no further card and no further hub lookup")
	testing.expect_value(t, len(access_state.remembers), 0) // once: nothing remembered
	// Past the gate the call is routed like any agent verb (here: no token record).
	routed := bridge_local_endpoint_handle_jsonl_line(`{"v":1,"id":"r","method":"agent.browser.tabs","params":{}}`, &conn)
	defer delete(routed)
	testing.expectf(t, !strings.contains(routed, "capability_refused") && strings.contains(routed, "unauthenticated"), "an approved call reaches the bridge's browser route: %s", routed)
	// Only the browser verbs: the rest of the refused families stay refused.
	r_sf, _ := verb_admit("inst_m15_bv", "agent.secure_form.run")
	r_st, _ := verb_admit("inst_m15_bv", "agent.stream.share")
	testing.expect(t, r_sf && r_st, "secure forms and tab sharing stay refused")
	// An allow-once for one box admits no other.
	b3 := bridge_sandbox_boundary_new(d.sandbox_model)
	tb3 := test_box_open("inst_m15_bv3", b3)
	bridge_sandbox_boundary_release(b3)
	if !testing.expect(t, tb3 != nil, "second channel") do return
	defer test_box_close("inst_m15_bv3", tb3)
	sandbox_access_ask_timeout_ms = 200
	r_other, _ := verb_admit("inst_m15_bv3", "agent.browser.tabs")
	testing.expect(t, r_other, "another box is asked, not admitted")

	// No boundary: refused, never asked.
	box, ok := bridge_sandbox_channel_open("inst_m15_bvn", "hash_inst_m15_bvn", "chain_t", "proj_t")
	if !testing.expect(t, ok, "channel without a boundary") do return
	defer { bridge_sandbox_channel_close("inst_m15_bvn"); local_socket.close(box) }
	r_nb, why_nb := verb_admit("inst_m15_bvn", "agent.browser.open")
	rid_nb, _, _ := access_pending("inst_m15_bvn")
	testing.expectf(t, r_nb && strings.contains(why_nb, "no boundary") && rid_nb == "", "no boundary refuses without a card: %q", why_nb)
	testing.expect(t, test_events_find("boundary_access|deny", "no sandbox boundary"), "and is audited")
	// A caller with no live channel gets nothing.
	r_stale, _ := verb_admit("inst_m15_gone", "agent.browser.open")
	testing.expect(t, r_stale, "no live launch: refused")
	// Vault locked: the user cannot be asked.
	access_state.locked = true
	r_lock, why_lock := verb_admit("inst_m15_bv3", "agent.browser.open")
	testing.expectf(t, r_lock && strings.contains(why_lock, "vault is locked"), "locked vault refuses: %q", why_lock)
}

// One remembered chain decision answers both ways to the browser: the
// agent.browser.* verbs and the CDP stream ask under the same resource and
// target. It is never project-wide, a remembered deny refuses both, and a
// revocation ends the verbs' launch grant at once.
@(test)
test_sandbox_browser_verbs_share_the_chain_grant_with_the_stream :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = test_events_observe
	test_events_reset()
	saved_seams := access_seams()
	defer access_restore(saved_seams)
	saved_timeout := sandbox_access_ask_timeout_ms
	defer sandbox_access_ask_timeout_ms = saved_timeout
	sandbox_access_ask_timeout_ms = 5000
	l := echo_start()
	defer net.close(l)
	ep, _ := net.bound_endpoint(l)
	echo_port = ep.port
	saved_dial := sandbox_access_local_dialer
	defer sandbox_access_local_dialer = saved_dial
	sandbox_access_local_dialer = proc(host: string, port: int) -> (net.TCP_Socket, bool) {
		s, err := net.dial_tcp(net.IP4_Loopback, echo_port)
		return s, err == nil
	}
	saved_port := sync.atomic_load(&browser_proxy_port_bound)
	defer sync.atomic_store(&browser_proxy_port_bound, saved_port)
	sync.atomic_store(&browser_proxy_port_bound, u16(echo_port))

	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	tb := test_box_open("inst_m15_bg", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, tb != nil, "channel") do return
	defer test_box_close("inst_m15_bg", tb)

	// `ham-ctl browser` asks; the user allows for the project: kept for the chain only.
	a := verb_ask_start("inst_m15_bg", "agent.browser.open")
	rid, _, _ := access_wait_pending("inst_m15_bg")
	testing.expect(t, bridge_ext_permission_decide("inst_m15_bg", rid, "allow", "", Bridge_Permission_Seal{sealed = true, scope = "project", target = SANDBOX_BROWSER_TARGET, resource = SANDBOX_BROWSER_RESOURCE}), "allow")
	sync.sema_wait(&a.done)
	want_mac, _ := access_mac("proj_t", "chain_t", "browser", ACCESS_KEY, "allow", "chain")
	testing.expectf(t, !a.refused && len(access_state.remembers) == 1 && access_state.remembers[0] == fmt.tprintf("browser|chain|allow|%s", want_mac), "remembered for the chain, never the project: %v", access_state.remembers[:])

	// The hub now serves that chain grant: the CDP stream of the same chain needs no card.
	access_state.remembered = "allow"
	br := sandboxchan.mux_open(&tb.mux, sandboxchan.TUNNEL_KIND_BROWSER)
	_ = sandboxchan.stream_write(br, transmute([]byte)string("GET /json/version"))
	got, _ := test_read_until(br, "GET /json/version")
	testing.expectf(t, strings.contains(got, "GET /json/version"), "the stream is covered by the same grant: %q", got)
	rid_s, _, _ := access_pending("inst_m15_bg")
	testing.expect(t, rid_s == "", "no card for the stream")
	// And the other way round: a new launch of the chain uses the verbs with no card.
	b2 := bridge_sandbox_boundary_new(d.sandbox_model)
	tb2 := test_box_open("inst_m15_bg2", b2)
	bridge_sandbox_boundary_release(b2)
	if !testing.expect(t, tb2 != nil, "second channel") do return
	defer test_box_close("inst_m15_bg2", tb2)
	r2, why2 := verb_admit("inst_m15_bg2", "agent.browser.tabs")
	rid2, _, _ := access_pending("inst_m15_bg2")
	testing.expectf(t, !r2 && rid2 == "", "the remembered chain grant admits the verbs: %q", why2)
	testing.expect(t, test_events_find("boundary_access|allow", "remembered decision (chain)"), "audited as a remembered decision")

	// The user revokes: the open stream is reset and the verbs' grants end.
	frame := fmt.tprintf(`{{"type":"sandbox_access_revoked","decision_id":"sad_t","resource":"browser","target_key":"%s","chain_id":"chain_t","project_id":"proj_t"}}`, ACCESS_KEY)
	testing.expect(t, bridge_sandbox_access_handle_revoked(frame), "revoke frame applied")
	_, ended := test_read_until(br, "never")
	testing.expect(t, ended, "the revoked stream is reset")
	sandboxchan.stream_release(br)
	testing.expect(t, test_events_find("boundary_access|revoked", "ham-ctl browser access ended"), "the verbs' revocation is audited")
	// A hub that still serves the row is not trusted for a revoked key; the box is asked again.
	sandbox_access_ask_timeout_ms = 200
	for inst in ([]string{"inst_m15_bg", "inst_m15_bg2"}) {
		r, why := verb_admit(inst, "agent.browser.snapshot")
		testing.expectf(t, r && strings.contains(why, "did not answer"), "%s: after the revocation the verbs ask again: %q", inst, why)
	}

	// A project-wide browser row (which no bridge writes) is not trusted either.
	sandbox_access_key_unrevoke("browser", ACCESS_KEY)
	access_state.scope = "project"
	r_p, _ := verb_admit("inst_m15_bg", "agent.browser.tabs")
	testing.expect(t, r_p, "a project-wide browser grant is never honoured")
	// A remembered deny refuses the verbs with no card.
	access_state.scope, access_state.remembered = "chain", "deny"
	r_d, why_d := verb_admit("inst_m15_bg", "agent.browser.open")
	rid_d, _, _ := access_pending("inst_m15_bg")
	testing.expectf(t, r_d && strings.contains(why_d, "remembered decision") && rid_d == "", "remembered deny: %q", why_d)
}
