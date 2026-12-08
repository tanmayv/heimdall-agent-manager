package main

// The local endpoint's HTTP surfaces (/proxy/ and the telemetry scrapes) need a
// loopback Host and a local agent token: a web page reaching the port through DNS
// rebinding, or a local process without a token, is refused before anything is
// relayed or read.

import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import agent_runtime "odin_test:lib/agent_runtime"

@(private = "file")
http_auth_test_token_ok :: proc(token: string) -> bool { return token == "hat_good" }

@(test)
bridge_local_http_auth_refusal_requires_loopback_host_and_token :: proc(t: ^testing.T) {
	check :: proc(head: string, extra := "") -> int {
		// Token mode (platforms without process identity).
		return bridge_local_http_auth_refusal(bridge_local_http_auth_read(head), http_auth_test_token_ok, extra, by_process = false).status
	}
	ok := "GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1:49324\r\nX-Heimdall-Agent-Token: hat_good\r\n\r\n"
	testing.expect_value(t, check(ok), 0)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nhost: localhost\r\nx-heimdall-agent-token: hat_good\r\n\r\n"), 0)
	// DNS rebinding: the page's own name arrives as Host, token or not.
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: rebind.evil.example:49324\r\nX-Heimdall-Agent-Token: hat_good\r\n\r\n"), 403)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nX-Heimdall-Agent-Token: hat_good\r\n\r\n"), 403)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: localhost\r\nHost: evil.example\r\nX-Heimdall-Agent-Token: hat_good\r\n\r\n"), 403)
	// Missing, empty, duplicated or unknown token.
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1:49324\r\n\r\n"), 401)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1:49324\r\nX-Heimdall-Agent-Token: \r\n\r\n"), 401)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Heimdall-Agent-Token: hat_good\r\nX-Heimdall-Agent-Token: x\r\n\r\n"), 401)
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Heimdall-Agent-Token: hat_bad\r\n\r\n"), 401)
	// Authorization is the relayed app's, never a bridge credential.
	testing.expect_value(t, check("GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer hat_good\r\n\r\n"), 401)
	// A surface's extra secret (the telemetry scraper's) is accepted as well.
	testing.expect_value(t, check("GET /api/v1/telemetry/processes HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Heimdall-Agent-Token: scrape\r\n\r\n", "scrape"), 0)
	testing.expect_value(t, check("GET /api/v1/telemetry/processes HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Heimdall-Agent-Token: scrapeX\r\n\r\n", "scrape"), 401)
}

@(test)
bridge_proxy_parse_strips_the_agent_token_header :: proc(t: ^testing.T) {
	req := bridge_proxy_parse_request("GET /proxy/sh_1/x HTTP/1.1\r\nHost: 127.0.0.1\r\nx-heimdall-agent-token: hat_secret\r\nAccept: */*\r\nX-Heimdall-Agent-Token : again\r\n\r\n")
	defer {
		delete(req.method); delete(req.session_id); delete(req.path); delete(req.query); delete(req.header_block)
	}
	testing.expect(t, req.ok)
	testing.expect_value(t, req.header_block, "Host: 127.0.0.1\r\nAccept: */*\r\n")
	testing.expect(t, !strings.contains(req.header_block, "hat_secret"))
}

@(private = "file")
Http_Auth_Pair :: struct {
	listener, server, peer: net.TCP_Socket,
}

@(private = "file")
http_auth_pair_open :: proc(t: ^testing.T) -> (pair: Http_Auth_Pair) {
	le, pe, ae: net.Network_Error
	pair.listener, le = net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if le != nil do testing.fail_now(t, "listen")
	bound, _ := net.bound_endpoint(pair.listener)
	pair.peer, pe = net.dial_tcp(bound)
	if pe != nil do testing.fail_now(t, "dial")
	pair.server, _, ae = net.accept_tcp(pair.listener)
	if ae != nil do testing.fail_now(t, "accept")
	_ = net.set_option(pair.peer, .Receive_Timeout, 10 * time.Second)
	return
}

// http_auth_exchange sends one raw request to the real local-endpoint TCP client
// thread and returns everything it answers before closing.
@(private = "file")
http_auth_exchange :: proc(t: ^testing.T, request: string) -> string {
	pair := http_auth_pair_open(t)
	defer net.close(pair.listener)
	worker := thread.create_and_start_with_poly_data(pair.server, bridge_local_endpoint_client_thread)
	testing.expect(t, bridge_tcp_send_all(pair.peer, transmute([]u8)request))
	_ = net.shutdown(pair.peer, .Send)
	b := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n, err := net.recv_tcp(pair.peer, buf[:])
		if err != nil || n <= 0 do break
		strings.write_bytes(&b, buf[:n])
	}
	net.close(pair.peer)
	thread.join(worker)
	thread.destroy(worker)
	return strings.to_string(b)
}

@(test)
bridge_local_endpoint_refuses_unauthenticated_http :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved := bridge_config.local_proxy_enabled
	bridge_config.local_proxy_enabled = true
	defer bridge_config.local_proxy_enabled = saved

	// Proxy: a rebound Host is refused even with a token; no token is refused too.
	// Both are answered by the bridge itself, before any proxy_open reaches the Hub.
	rebound := http_auth_exchange(t, "GET /proxy/sh_1/ HTTP/1.1\r\nHost: rebind.evil.example:49324\r\nX-Heimdall-Agent-Token: hat_any\r\n\r\n")
	testing.expectf(t, strings.has_prefix(rebound, "HTTP/1.1 403") && strings.contains(rebound, "forbidden_host"), "rebound host: %q", rebound)
	tokenless := http_auth_exchange(t, "GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1:49324\r\n\r\n")
	// Under process identity (Linux/macOS) TCP has no caller process: refused as unidentified.
	testing.expectf(t, strings.has_prefix(tokenless, "HTTP/1.1 401") && strings.contains(tokenless, "unidentified_caller" if agent_runtime.CALLER_IDENTIFIED_BY_PROCESS else "missing_agent_token"), "no token: %q", tokenless)
	when agent_runtime.CALLER_IDENTIFIED_BY_PROCESS {
		// A live token over TCP is no identity there either.
		hash := caller_test_record("inst_http_auth_tcp", "hlat_http_auth_tcp")
		defer caller_test_forget("inst_http_auth_tcp", hash)
		with_token := http_auth_exchange(t, "GET /proxy/sh_1/ HTTP/1.1\r\nHost: 127.0.0.1:49324\r\nX-Heimdall-Agent-Token: hlat_http_auth_tcp\r\n\r\n")
		testing.expectf(t, strings.has_prefix(with_token, "HTTP/1.1 401"), "token over TCP: %q", with_token)
	}

	// Telemetry: no token, no metrics; the scraper's own token is accepted.
	for path in ([]string{"/api/v1/telemetry/processes", "/api/v1/telemetry/agents-count"}) {
		open := http_auth_exchange(t, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"}, context.temp_allocator))
		testing.expectf(t, strings.has_prefix(open, "HTTP/1.1 401"), "%s without token: %q", path, open)
		rebound_host := http_auth_exchange(t, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: evil.example\r\nX-Heimdall-Agent-Token: ", bridge_telemetry_scrape_token_get(), "\r\n\r\n"}, context.temp_allocator))
		testing.expectf(t, strings.has_prefix(rebound_host, "HTTP/1.1 403"), "%s foreign host: %q", path, rebound_host)
		scraped := http_auth_exchange(t, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: 127.0.0.1:49324\r\nX-Heimdall-Agent-Token: ", bridge_telemetry_scrape_token_get(), "\r\n\r\n"}, context.temp_allocator))
		testing.expectf(t, strings.has_prefix(scraped, "HTTP/1.1 200"), "%s with scrape token: %q", path, scraped)
	}
}
