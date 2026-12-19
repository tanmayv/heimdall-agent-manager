package main

import "base:runtime"

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import httpc "odin_test:lib/httpc"

// Bridge CDP proxy (docs/shared-browser.md, "Agents and the CDP proxy").
//
// Agents get HEIMDALL_BROWSER_CDP_PORT, the profile's agent port. The bridge
// listens there on loopback and forwards DevTools HTTP (/json/*) and CDP
// WebSockets to the shared browser, which itself listens on a private
// loopback port (browser_private_port). The proxy starts the browser on
// demand, the way an agent used to. It is transparent to CDP clients such as
// Playwright MCP's --cdp-endpoint: HTTP is relayed with the browser's URLs
// pointing back at the proxy, and WebSocket frames are relayed byte for byte.
//
// Along the way the proxy reads each agent command, maps its CDP session to a
// Chromium target and asks browser_agent_command_check whether it may pass.
// Input (and navigation) for a tab a person controls is refused with a CDP
// error and never reaches the browser; everything else passes. Allowed mouse
// input becomes agent cursor events for the tab's viewers.
//
// Under /desktop/ the proxy serves the desktop app's relay instead
// (browser_desktop.odin): the desktop-backed sessions' webviews, as their own
// browser (connectOverCDP("http://127.0.0.1:<port>/desktop")). The relay's
// token never reaches the agent: the proxy adds it to each request and
// rewrites it out of the relay's answers. The same checks apply, and every
// relay page is a person's tab, so input to a page that is not (yet) a bound
// desktop session is refused too.

BROWSER_PROXY_MAX_CONNECTIONS :: 32
BROWSER_PROXY_MAX_HEAD :: 16 * 1024
BROWSER_PROXY_MAX_HTTP_BODY :: 4 * 1024 * 1024
// Agent messages are buffered whole before they are forwarded, so they can be
// refused; browser messages up to this size are buffered to track sessions
// before the agent sees them, larger ones stream through.
BROWSER_PROXY_MAX_MESSAGE :: 64 * 1024 * 1024
BROWSER_PROXY_MAX_TRACKED_SESSIONS :: 4096
BROWSER_PROXY_HEAD_TIMEOUT :: 10 * time.Second
BROWSER_PROXY_SEND_TIMEOUT :: 30 * time.Second

// The browser's debugging port, starting the browser when needed.
Browser_Proxy_Upstream :: proc() -> (port: u16, ok: bool)

// The agent port while the bridge's own proxy listens on it, else 0.
browser_proxy_port_bound: u16
browser_proxy_started: bool
browser_proxy_connections: int

browser_proxy_bound_port :: proc() -> u16 { return sync.atomic_load(&browser_proxy_port_bound) }

// Agent CDP WebSockets relayed to the shared browser right now (desktop relay
// links excluded). browser_ensure keeps a browser they use open
// (browser_shared_users).
browser_proxy_agent_link_count: int

browser_proxy_agent_links :: proc() -> int { return sync.atomic_load(&browser_proxy_agent_link_count) }

Browser_Proxy_Server :: struct {
	socket: net.TCP_Socket,
	port: u16,
	upstream: Browser_Proxy_Upstream,
	stop: bool, // Atomic. Set, then wake the accept with a connection.
}

// Starts the bridge's proxy on the agent port, once per process.
browser_proxy_start :: proc() {
	if sync.atomic_exchange(&browser_proxy_started, true) do return
	if thread.create_and_start(browser_proxy_service, self_cleanup = true) == nil {
		fmt.eprintln("bridge browser: could not start the CDP proxy")
	}
}

// Binds the agent port, retrying every second while something else holds it.
// A browser of the bridge profile there (one an agent launched before this
// proxy existed) is closed by browser_ensure before any shared session opens,
// so sessions never run in a browser agents reach without this proxy.
browser_proxy_service :: proc() {
	reported := false
	for {
		profile := bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
		port := stream_profile_port(profile, bridge_config.browser_cdp_port)
		delete(profile)
		if port == 0 {
			time.sleep(30 * time.Second)
			continue
		}
		// Close-on-exec: the pty-host daemon started after this must not keep the port.
		socket, err := bridge_listen_tcp({address = net.IP4_Loopback, port = int(port)})
		if err != nil {
			if !reported {
				fmt.eprintfln("bridge browser: CDP proxy cannot listen on 127.0.0.1:%d yet (%v); retrying. Opening a shared browser session closes a shared browser listening there", port, err)
				reported = true
			}
			time.sleep(1 * time.Second)
			continue
		}
		reported = false
		server := Browser_Proxy_Server{socket = socket, port = port, upstream = browser_proxy_shared_upstream}
		sync.atomic_store(&browser_proxy_port_bound, port)
		fmt.eprintfln("bridge browser: CDP proxy listening on 127.0.0.1:%d", port)
		browser_proxy_serve(&server)
		sync.atomic_store(&browser_proxy_port_bound, 0)
		net.close(socket)
	}
}

// The bridge's shared browser on its private port.
browser_proxy_shared_upstream :: proc() -> (u16, bool) {
	profile := bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
	defer delete(profile)
	agent_port := stream_profile_port(profile, bridge_config.browser_cdp_port)
	if agent_port == 0 do return 0, false
	sync.mutex_lock(&browser_launch_mu)
	conn, ensured, problem, port := browser_ensure(profile, browser_private_port(profile, agent_port), bridge_browser_binary_get(context.temp_allocator), agent_port, !bridge_config.browser_headed)
	sync.mutex_unlock(&browser_launch_mu)
	if ensured != .Ready {
		fmt.eprintfln("bridge browser: CDP proxy: shared browser unavailable: %s", problem)
		return 0, false
	}
	httpc.websocket_close(&conn)
	return port, true
}

// Opens a proxy on an ephemeral loopback port (tests).
browser_proxy_listen :: proc(server: ^Browser_Proxy_Server, upstream: Browser_Proxy_Upstream) -> bool {
	socket, err := bridge_listen_tcp({address = net.IP4_Loopback, port = 0})
	if err != nil do return false
	bound, bound_err := net.bound_endpoint(socket)
	if bound_err != nil {
		net.close(socket)
		return false
	}
	server^ = {socket = socket, port = u16(bound.port), upstream = upstream}
	return true
}

browser_proxy_stop :: proc(server: ^Browser_Proxy_Server) {
	sync.atomic_store(&server.stop, true)
	if wake, err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, int(server.port)}); err == nil do net.close(wake)
}

@(private = "file")
Browser_Proxy_Client :: struct {
	socket: net.TCP_Socket,
	port: u16,
	upstream: Browser_Proxy_Upstream,
}

// Accepts until stopped. Each connection runs on its own thread.
browser_proxy_serve :: proc(server: ^Browser_Proxy_Server) {
	for {
		client, _, err := bridge_accept_tcp(server.socket)
		if sync.atomic_load(&server.stop) {
			if err == nil do net.close(client)
			return
		}
		if err != nil {
			time.sleep(50 * time.Millisecond) // A failing accept must not spin.
			continue
		}
		if sync.atomic_add(&browser_proxy_connections, 1) >= BROWSER_PROXY_MAX_CONNECTIONS {
			sync.atomic_sub(&browser_proxy_connections, 1)
			net.close(client)
			continue
		}
		c := new(Browser_Proxy_Client, runtime.heap_allocator())
		c^ = {client, server.port, server.upstream}
		if thread.create_and_start_with_poly_data(c, browser_proxy_client_thread, self_cleanup = true) == nil {
			free(c, runtime.heap_allocator())
			net.close(client)
			sync.atomic_sub(&browser_proxy_connections, 1)
		}
	}
}

@(private = "file")
browser_proxy_client_thread :: proc(c: ^Browser_Proxy_Client) {
	client := c^
	free(c, runtime.heap_allocator())
	defer sync.atomic_sub(&browser_proxy_connections, 1)
	defer net.close(client.socket)
	defer free_all(context.temp_allocator)
	browser_proxy_handle(client.socket, client.port, client.upstream)
}

// ---- HTTP ------------------------------------------------------------------

// Reads bytes until the end of an HTTP head. Bytes after it stay in buf.
@(private = "file")
browser_proxy_read_head :: proc(socket: net.TCP_Socket, buf: ^[dynamic]byte) -> (head_len: int, ok: bool) {
	chunk: [4096]byte
	for {
		if end := strings.index(string(buf[:]), "\r\n\r\n"); end >= 0 do return end + 4, true
		if len(buf) > BROWSER_PROXY_MAX_HEAD do return 0, false
		n, err := net.recv_tcp(socket, chunk[:])
		if err != nil || n == 0 do return 0, false
		append(buf, ..chunk[:n])
	}
}

Browser_Proxy_Request :: struct {
	head: string, // Rewritten head for the browser.
	upgrade: bool,
	page_target: string, // Target ID of a /devtools/page/<id> socket.
	close_target: string, // Target ID of a /json/close/<id> request.
	status: int, // Non-zero: answer with this status instead of forwarding.
	desktop: bool, // A /desktop/... request, for the desktop relay.
}

BROWSER_PROXY_DESKTOP_PREFIX :: "/desktop"

// Hosts the DevTools endpoint answers for. Anything else is refused, as the
// browser itself does, so a web page cannot reach the proxy through DNS
// rebinding.
browser_proxy_host_allowed :: proc(host: string) -> bool {
	name := host
	if strings.has_prefix(name, "[") {
		end := strings.index_byte(name, ']')
		if end < 0 do return false
		rest := name[end + 1:]
		if rest != "" && (rest[0] != ':' || !browser_proxy_digits(rest[1:])) do return false
		name = name[:end + 1]
		return name == "[::1]"
	}
	if colon := strings.index_byte(name, ':'); colon >= 0 {
		if !browser_proxy_digits(name[colon + 1:]) do return false
		name = name[:colon]
	}
	return name == "127.0.0.1" || strings.equal_fold(name, "localhost")
}

// CDP clients (Playwright, Puppeteer, the desktop relay) send no Origin. A browser
// always does, so a web page that reaches the loopback port (its fetch, form post
// or WebSocket) is refused unless it is the proxy's own origin, as Chromium refuses
// foreign origins without --remote-allow-origins.
browser_proxy_origin_allowed :: proc(origin: string, count: int, host: string) -> bool {
	if count == 0 do return true
	if count != 1 do return false
	return strings.equal_fold(origin, strings.concatenate({"http://", host}, context.temp_allocator))
}

@(private = "file")
browser_proxy_digits :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 5 do return false
	for c in transmute([]byte)s do if c < '0' || c > '9' do return false
	return true
}

// Checks and rewrites a client request head (through the blank line). The
// Host header is kept so the browser builds its URLs for the proxy address.
// WebSocket extensions are dropped so frames stay uncompressed and readable;
// plain HTTP requests are sent with Connection: close.
browser_proxy_rewrite_request :: proc(head: string, allocator := context.temp_allocator) -> (req: Browser_Proxy_Request) {
	lines := strings.split(strings.trim_suffix(head, "\r\n\r\n"), "\r\n", context.temp_allocator)
	if len(lines) == 0 { req.status = 400; return }
	parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(parts) != 3 || !strings.has_prefix(parts[2], "HTTP/1.") || !strings.has_prefix(parts[1], "/") {
		req.status = 400
		return
	}
	host_seen, host_ok := false, false
	host_value, origin_value := "", ""
	origin_count := 0
	upgrade_ws := false
	kept := make([dynamic]string, context.temp_allocator)
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon <= 0 { req.status = 400; return }
		name := strings.trim_space(line[:colon])
		value := strings.trim_space(line[colon + 1:])
		switch {
		case strings.equal_fold(name, "Host"):
			if host_seen { req.status = 400; return }
			host_seen, host_ok = true, browser_proxy_host_allowed(value)
			host_value = value
		case strings.equal_fold(name, "Origin"):
			origin_value = value
			origin_count += 1
		case strings.equal_fold(name, "Upgrade"):
			upgrade_ws = strings.equal_fold(value, "websocket")
		case strings.equal_fold(name, "Sec-WebSocket-Extensions"):
			continue
		}
		append(&kept, line)
	}
	if !host_ok { req.status = 403; return }
	if !browser_proxy_origin_allowed(origin_value, origin_count, host_value) { req.status = 403; return }
	req.upgrade = upgrade_ws
	if !upgrade_ws {
		// Close after one exchange; drop the client's connection preferences.
		filtered := make([dynamic]string, context.temp_allocator)
		for line in kept {
			name := strings.trim_space(line[:strings.index_byte(line, ':')])
			if strings.equal_fold(name, "Connection") || strings.equal_fold(name, "Keep-Alive") || strings.equal_fold(name, "Proxy-Connection") do continue
			append(&filtered, line)
		}
		append(&filtered, "Connection: close")
		kept = filtered
	}
	path := parts[1]
	if query := strings.index_byte(path, '?'); query >= 0 do path = path[:query]
	if path == BROWSER_PROXY_DESKTOP_PREFIX || strings.has_prefix(path, BROWSER_PROXY_DESKTOP_PREFIX + "/") {
		req.desktop = true
		path = path[len(BROWSER_PROXY_DESKTOP_PREFIX):]
	}
	if strings.has_prefix(path, "/devtools/page/") {
		// A page socket's commands are checked against its target, so an ID
		// the proxy cannot read is refused rather than relayed unchecked.
		id := path[len("/devtools/page/"):]
		if !stream_cdp_target_valid(id) { req.status = 404; return }
		req.page_target = strings.clone(id, allocator)
	}
	if strings.has_prefix(path, "/json/close/") {
		id := path[len("/json/close/"):]
		if !stream_cdp_target_valid(id) { req.status = 404; return }
		req.close_target = strings.clone(id, allocator)
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, lines[0])
	strings.write_string(&b, "\r\n")
	for line in kept {
		strings.write_string(&b, line)
		strings.write_string(&b, "\r\n")
	}
	strings.write_string(&b, "\r\n")
	req.head = strings.to_string(b)
	return
}

// Points the browser's own addresses in a DevTools HTTP body back at the proxy.
// For the desktop relay (desktop_token set) its token path becomes /desktop,
// and the token is never passed on.
browser_proxy_rewrite_body :: proc(body: string, browser_port, proxy_port: u16, allocator := context.temp_allocator, desktop_token := "") -> string {
	out := body
	for host in ([?]string{"127.0.0.1", "localhost", "[::1]"}) {
		if desktop_token != "" {
			from := fmt.tprintf("%s:%d/%s", host, browser_port, desktop_token)
			to := fmt.tprintf("%s:%d%s", host, proxy_port, BROWSER_PROXY_DESKTOP_PREFIX)
			out, _ = strings.replace_all(out, from, to, allocator)
			continue
		}
		from := fmt.tprintf("%s:%d", host, browser_port)
		to := fmt.tprintf("%s:%d", host, proxy_port)
		out, _ = strings.replace_all(out, from, to, allocator)
	}
	if desktop_token != "" do out, _ = strings.replace_all(out, desktop_token, "-", allocator)
	return out
}

// A checked /desktop/... request head for the relay: the path gets the token
// instead of /desktop and Host names the relay, which accepts nothing else.
browser_proxy_desktop_head :: proc(head: string, relay_port: u16, token: string, allocator := context.temp_allocator) -> string {
	lines := strings.split(strings.trim_suffix(head, "\r\n\r\n"), "\r\n", context.temp_allocator)
	b := strings.builder_make(allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	fmt.sbprintf(&b, "%s /%s%s %s\r\n", parts[0], token, parts[1][len(BROWSER_PROXY_DESKTOP_PREFIX):], parts[2])
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon > 0 && strings.equal_fold(strings.trim_space(line[:colon]), "Host") {
			fmt.sbprintf(&b, "Host: 127.0.0.1:%d\r\n", relay_port)
			continue
		}
		strings.write_string(&b, line)
		strings.write_string(&b, "\r\n")
	}
	strings.write_string(&b, "\r\n")
	return strings.to_string(b)
}

@(private = "file")
browser_proxy_send_all :: proc(socket: net.TCP_Socket, data: []byte) -> bool {
	if len(data) == 0 do return true
	n, err := net.send_tcp(socket, data)
	return err == nil && n == len(data)
}

@(private = "file")
browser_proxy_respond :: proc(socket: net.TCP_Socket, status: int, reason, body: string) {
	response := fmt.tprintf("HTTP/1.1 %d %s\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, reason, len(body), body)
	_ = browser_proxy_send_all(socket, transmute([]byte)response)
}

browser_proxy_handle :: proc(client: net.TCP_Socket, proxy_port: u16, upstream: Browser_Proxy_Upstream) {
	_ = net.set_option(client, .Receive_Timeout, BROWSER_PROXY_HEAD_TIMEOUT)
	_ = net.set_option(client, .Send_Timeout, BROWSER_PROXY_SEND_TIMEOUT)
	buf := make([dynamic]byte, context.temp_allocator)
	head_len, head_ok := browser_proxy_read_head(client, &buf)
	if !head_ok {
		browser_proxy_respond(client, 400, "Bad Request", "malformed request\n")
		return
	}
	req := browser_proxy_rewrite_request(string(buf[:head_len]))
	switch req.status {
	case 0:
	case 403:
		browser_proxy_respond(client, 403, "Forbidden", "Host header is not a loopback address\n")
		return
	case 404:
		browser_proxy_respond(client, 404, "Not Found", "unknown target\n")
		return
	case:
		browser_proxy_respond(client, 400, "Bad Request", "malformed request\n")
		return
	}
	// Closing a tab a person controls is refused like any other action on it.
	if req.close_target != "" {
		switch browser_agent_command_check(req.close_target, "Target.closeTarget", desktop = req.desktop) {
		case .Pass:
		case .Refuse:
			browser_proxy_respond(client, 409, "Conflict", strings.concatenate({BROWSER_HUMAN_CONTROL_ERROR, "\n"}, context.temp_allocator))
			return
		case .Unshared:
			browser_proxy_respond(client, 409, "Conflict", strings.concatenate({BROWSER_DESKTOP_UNSHARED_ERROR, "\n"}, context.temp_allocator))
			return
		}
	}
	browser_port: u16
	desktop_token: string
	if req.desktop {
		relay_port, token, registered := browser_desktop_relay_current()
		if !registered {
			browser_proxy_respond(client, 502, "Bad Gateway", "no Heimdall desktop app has registered desktop browser tabs with this bridge\n")
			return
		}
		browser_port, desktop_token = relay_port, token
		req.head = browser_proxy_desktop_head(req.head, relay_port, token)
	} else {
		up_ok: bool
		browser_port, up_ok = upstream()
		if !up_ok {
			browser_proxy_respond(client, 502, "Bad Gateway", "the Heimdall shared browser is not available; see the bridge log\n")
			return
		}
	}
	up, dial_err := net.dial_tcp(net.Endpoint{net.IP4_Loopback, int(browser_port)})
	if dial_err != nil {
		browser_proxy_respond(client, 502, "Bad Gateway", "the Heimdall shared browser is not reachable\n")
		return
	}
	defer net.close(up)
	_ = net.set_option(up, .Receive_Timeout, BROWSER_PROXY_HEAD_TIMEOUT)
	_ = net.set_option(up, .Send_Timeout, BROWSER_PROXY_SEND_TIMEOUT)
	if !browser_proxy_send_all(up, transmute([]byte)req.head) || !browser_proxy_send_all(up, buf[head_len:]) do return
	if req.upgrade {
		browser_proxy_websocket(client, up, req.page_target, req.desktop)
	} else {
		browser_proxy_http(client, up, browser_port, proxy_port, desktop_token)
	}
}

// Relays one DevTools HTTP response with its URLs rewritten for the proxy.
@(private = "file")
browser_proxy_http :: proc(client, up: net.TCP_Socket, browser_port, proxy_port: u16, desktop_token: string) {
	buf := make([dynamic]byte, context.temp_allocator)
	head_len, ok := browser_proxy_read_head(up, &buf)
	if !ok {
		browser_proxy_respond(client, 502, "Bad Gateway", "the Heimdall shared browser sent no response\n")
		return
	}
	lines := strings.split(string(buf[:head_len - 4]), "\r\n", context.temp_allocator)
	length := -1
	chunked := false
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon <= 0 do continue
		name := strings.trim_space(line[:colon])
		if strings.equal_fold(name, "Content-Length") {
			length, _ = strconv.parse_int(strings.trim_space(line[colon + 1:]), 10)
		} else if strings.equal_fold(name, "Transfer-Encoding") {
			value := strings.to_lower(line[colon + 1:], context.temp_allocator)
			chunked = strings.contains(value, "chunked")
		}
	}
	// A chunked reply (the desktop relay is a Node http server) is decoded: the
	// client gets the rewritten body with a Content-Length and no chunk framing.
	if chunked do length = -1
	chunk: [16 * 1024]byte
	decoded: []byte
	for length < 0 || len(buf) - head_len < length {
		if chunked {
			body, done, valid := browser_proxy_dechunk(buf[head_len:])
			if !valid {
				browser_proxy_respond(client, 502, "Bad Gateway", "the Heimdall shared browser sent a malformed response\n")
				return
			}
			if done {
				decoded = body
				break
			}
		}
		if len(buf) - head_len > BROWSER_PROXY_MAX_HTTP_BODY do return
		n, err := net.recv_tcp(up, chunk[:])
		if err != nil || n == 0 do break
		append(&buf, ..chunk[:n])
	}
	if chunked && decoded == nil {
		browser_proxy_respond(client, 502, "Bad Gateway", "the Heimdall shared browser sent an incomplete response\n")
		return
	}
	body_end := len(buf) if length < 0 else min(len(buf), head_len + length)
	raw := string(decoded) if chunked else string(buf[head_len:body_end])
	body := browser_proxy_rewrite_body(raw, browser_port, proxy_port, desktop_token = desktop_token)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, lines[0])
	strings.write_string(&b, "\r\n")
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		name := strings.trim_space(line[:colon]) if colon > 0 else ""
		if strings.equal_fold(name, "Content-Length") || strings.equal_fold(name, "Connection") || strings.equal_fold(name, "Transfer-Encoding") do continue
		strings.write_string(&b, line)
		strings.write_string(&b, "\r\n")
	}
	fmt.sbprintf(&b, "Content-Length: %d\r\nConnection: close\r\n\r\n", len(body))
	strings.write_string(&b, body)
	_ = browser_proxy_send_all(client, transmute([]byte)strings.to_string(b))
}

// Decodes an HTTP/1.1 chunked body. done is false until the last (zero-size)
// chunk has arrived; trailers after it are ignored. ok is false for framing
// that is not chunked encoding.
browser_proxy_dechunk :: proc(data: []byte, allocator := context.temp_allocator) -> (body: []byte, done, ok: bool) {
	out := make([dynamic]byte, allocator)
	pos := 0
	for {
		line_end := strings.index(string(data[pos:]), "\r\n")
		if line_end < 0 do return nil, false, len(data) - pos <= 64
		size_text := strings.trim_space(string(data[pos:pos + line_end]))
		if semi := strings.index_byte(size_text, ';'); semi >= 0 do size_text = strings.trim_space(size_text[:semi])
		size, parsed := strconv.parse_int(size_text, 16)
		if !parsed || size < 0 || size > BROWSER_PROXY_MAX_HTTP_BODY do return nil, false, false
		pos += line_end + 2
		if size == 0 do return out[:], true, true
		if len(data) - pos < size + 2 do return nil, false, true
		if string(data[pos + size:pos + size + 2]) != "\r\n" do return nil, false, false
		append(&out, ..data[pos:pos + size])
		pos += size + 2
	}
}

// ---- WebSocket framing -----------------------------------------------------

Browser_WS_Frame :: struct {
	fin, masked: bool,
	opcode: u8,
	mask: [4]u8,
	header: int, // Header bytes, including the mask.
	length: u64, // Payload bytes.
}

// Parses a frame header. complete is false until data holds the whole header.
browser_ws_parse_frame :: proc(data: []byte) -> (f: Browser_WS_Frame, complete, ok: bool) {
	if len(data) < 2 do return {}, false, true
	if data[0] & 0x70 != 0 do return {}, false, false // No extensions were negotiated.
	f.fin = data[0] & 0x80 != 0
	f.opcode = data[0] & 0x0f
	f.masked = data[1] & 0x80 != 0
	switch f.opcode {
	case 0, 1, 2, 8, 9, 10:
	case: return {}, false, false
	}
	n := u64(data[1] & 0x7f)
	h := 2
	if n == 126 {
		if len(data) < 4 do return {}, false, true
		n = u64(data[2]) << 8 | u64(data[3])
		h = 4
	} else if n == 127 {
		if len(data) < 10 do return {}, false, true
		n = 0
		for i in 2..<10 do n = n << 8 | u64(data[i])
		if n >> 63 != 0 do return {}, false, false
		h = 10
	}
	if f.opcode >= 8 && (n > 125 || !f.fin) do return {}, false, false
	if f.masked {
		if len(data) < h + 4 do return {}, false, true
		copy(f.mask[:], data[h:h + 4])
		h += 4
	}
	f.header, f.length = h, n
	return f, true, true
}

// An unmasked (server to client) text frame.
browser_ws_text_frame :: proc(payload: []byte, allocator := context.temp_allocator) -> []byte {
	out := make([dynamic]byte, 0, len(payload) + 10, allocator)
	append(&out, 0x81)
	switch n := len(payload); {
	case n < 126:
		append(&out, byte(n))
	case n <= 0xffff:
		append(&out, 126, byte(n >> 8), byte(n))
	case:
		append(&out, 127)
		for shift := 56; shift >= 0; shift -= 8 do append(&out, byte(u64(n) >> uint(shift)))
	}
	append(&out, ..payload)
	return out[:]
}

@(private = "file")
Browser_Proxy_Reader :: struct {
	socket: net.TCP_Socket,
	buf: [dynamic]byte,
}

// Ensures at least n bytes are buffered.
@(private = "file")
browser_proxy_fill :: proc(r: ^Browser_Proxy_Reader, n: int) -> bool {
	chunk: [32 * 1024]byte
	for len(r.buf) < n {
		got, err := net.recv_tcp(r.socket, chunk[:])
		if err != nil || got == 0 do return false
		append(&r.buf, ..chunk[:got])
	}
	return true
}

@(private = "file")
browser_proxy_consume :: proc(r: ^Browser_Proxy_Reader, n: int) {
	remaining := len(r.buf) - n
	copy(r.buf[:remaining], r.buf[n:])
	resize(&r.buf, remaining)
}

@(private = "file")
browser_proxy_next_frame :: proc(r: ^Browser_Proxy_Reader) -> (Browser_WS_Frame, bool) {
	for {
		f, complete, ok := browser_ws_parse_frame(r.buf[:])
		if !ok do return {}, false
		if complete do return f, true
		if !browser_proxy_fill(r, len(r.buf) + 1) do return {}, false
	}
}

// ---- WebSocket relay -------------------------------------------------------

// Per-connection view of CDP sessions: which target each session drives.
Browser_Proxy_Sessions :: struct {
	mu: sync.Mutex,
	targets: map[string]string, // CDP session ID -> target ID, heap-owned.
	page_target: string, // The target of a /devtools/page/<id> socket.
	desktop: bool, // A connection to the desktop relay (/desktop/...).
}

browser_proxy_sessions_destroy :: proc(m: ^Browser_Proxy_Sessions) {
	for k, v in m.targets {
		delete(k, runtime.heap_allocator())
		delete(v, runtime.heap_allocator())
	}
	delete(m.targets)
}

// The target a command with this CDP session ID acts on. known is false for
// a session ID the proxy never saw attached; such commands fail closed.
browser_proxy_target :: proc(m: ^Browser_Proxy_Sessions, session_id: string) -> (target: string, known: bool) {
	if session_id == "" do return m.page_target, true
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	found: string
	found, known = m.targets[session_id]
	return strings.clone(found, context.temp_allocator), known
}

// Tracks sessions from a browser message before the agent sees it, so a
// command for a new session is never checked against a stale map. Returns
// false when the connection holds too many sessions to track; the proxy then
// closes it rather than relay sessions it cannot check.
browser_proxy_observe :: proc(m: ^Browser_Proxy_Sessions, payload: []byte) -> bool {
	raw := string(payload)
	attached := strings.contains(raw, `"Target.attachedToTarget"`)
	if !attached && !strings.contains(raw, `"Target.detachedFromTarget"`) do return true
	event: struct {
		method: string,
		params: struct {sessionId: string, targetInfo: struct {targetId: string}},
	}
	// Unreadable: any session it announced stays unknown and fails closed.
	if json.unmarshal(payload, &event, allocator = context.temp_allocator) != nil do return true
	session := event.params.sessionId
	if session == "" do return true
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	switch event.method {
	case "Target.attachedToTarget":
		target := event.params.targetInfo.targetId
		if target == "" || session in m.targets do return true
		if len(m.targets) >= BROWSER_PROXY_MAX_TRACKED_SESSIONS do return false
		m.targets[strings.clone(session, runtime.heap_allocator())] = strings.clone(target, runtime.heap_allocator())
	case "Target.detachedFromTarget":
		if session in m.targets {
			key, value := delete_key(&m.targets, session)
			delete(key, runtime.heap_allocator())
			delete(value, runtime.heap_allocator())
		}
	}
	return true
}

Browser_Proxy_Decision :: enum {Pass, Refuse, Close}

// Object keys that repeat would let the proxy and the browser read different
// methods or sessions from one message. Checks the top two object levels.
browser_proxy_duplicate_keys :: proc(raw: string) -> (duplicate, ok: bool) {
	Level :: struct {object: bool, keys: [dynamic]string}
	t := json.make_tokenizer(raw, .JSON, false)
	stack := make([dynamic]Level, context.temp_allocator)
	previous: json.Token
	for {
		tok, err := json.get_token(&t)
		if err == .EOF do return false, len(stack) == 0
		if err != nil do return false, false
		#partial switch tok.kind {
		case .Open_Brace:
			append(&stack, Level{true, make([dynamic]string, context.temp_allocator)})
		case .Open_Bracket:
			append(&stack, Level{false, nil})
		case .Close_Brace, .Close_Bracket:
			if len(stack) == 0 do return false, false
			pop(&stack)
		case .Colon:
			if len(stack) == 0 || !stack[len(stack) - 1].object || previous.kind != .String do return false, false
			if len(stack) <= 2 {
				key, unquote_err := json.unquote_string(previous, .JSON, context.temp_allocator)
				if unquote_err != nil do return false, false
				level := &stack[len(stack) - 1]
				for seen in level.keys do if seen == key do return true, true
				append(&level.keys, key)
			}
		}
		previous = tok
	}
}

Browser_Proxy_Command :: struct {
	id: i64,
	method, sessionId: string,
}

@(private = "file")
browser_proxy_parse_command :: proc(payload: []byte) -> (cmd: Browser_Proxy_Command, ok: bool) {
	duplicate, scanned := browser_proxy_duplicate_keys(string(payload))
	if !scanned || duplicate do return {}, false
	// Unmarshal before returning: a return list copies cmd before calling it.
	ok = json.unmarshal(payload, &cmd, allocator = context.temp_allocator) == nil
	return
}

// Decides one agent message. Refuse carries the CDP error reply for the
// agent; Close means the message could not be read reliably, so it is not
// forwarded at all.
browser_proxy_decide :: proc(m: ^Browser_Proxy_Sessions, payload: []byte) -> (decision: Browser_Proxy_Decision, reply: []byte) {
	cmd, ok := browser_proxy_parse_command(payload)
	if !ok do return .Close, nil
	target, known := browser_proxy_target(m, cmd.sessionId)
	method := cmd.method
	params_source := payload
	if method == "Target.sendMessageToTarget" {
		// The older, non-flattened session protocol wraps the real command.
		outer: struct {params: struct {message, sessionId, targetId: string}}
		if json.unmarshal(payload, &outer, allocator = context.temp_allocator) != nil do return .Close, nil
		inner_payload := transmute([]byte)outer.params.message
		inner, inner_ok := browser_proxy_parse_command(inner_payload)
		if !inner_ok || inner.method == "Target.sendMessageToTarget" do return .Close, nil
		target = outer.params.targetId
		if target == "" && outer.params.sessionId != "" do target, known = browser_proxy_target(m, outer.params.sessionId)
		method, params_source = inner.method, inner_payload
	}
	if method == "Target.closeTarget" {
		// Browser-level: the tab is named in the parameters.
		closing: struct {params: struct {targetId: string}}
		if json.unmarshal(params_source, &closing, allocator = context.temp_allocator) != nil do return .Close, nil
		target, known = closing.params.targetId, true
	}
	// A session the proxy never saw attached cannot be mapped to its tab, so
	// it is never allowed to act (reads still pass).
	if !known && browser_agent_method_gated(method) {
		return .Refuse, browser_proxy_refusal(cmd, BROWSER_UNKNOWN_SESSION_ERROR)
	}
	mouse: Maybe(Browser_Agent_Mouse)
	if method == "Input.dispatchMouseEvent" {
		event: struct {params: struct {type: string, x, y: f64}}
		if json.unmarshal(params_source, &event, allocator = context.temp_allocator) == nil {
			mouse = Browser_Agent_Mouse{event.params.type, event.params.x, event.params.y}
		}
	}
	switch browser_agent_command_check(target, method, mouse, m.desktop) {
	case .Pass: return .Pass, nil
	case .Refuse: return .Refuse, browser_proxy_refusal(cmd, BROWSER_HUMAN_CONTROL_ERROR)
	case .Unshared: return .Refuse, browser_proxy_refusal(cmd, BROWSER_DESKTOP_UNSHARED_ERROR)
	}
	return .Close, nil
}

BROWSER_UNKNOWN_SESSION_ERROR :: "Heimdall shared browser: this CDP session was not seen attaching through the proxy, so input and navigation on it are refused; attach to the target again."
BROWSER_DESKTOP_UNSHARED_ERROR :: "Heimdall shared browser: this desktop browser tab is not a shared browser session yet, so input and navigation on it are refused; retry once it is open in Heimdall."

// The CDP error reply for a refused command.
browser_proxy_refusal :: proc(cmd: Browser_Proxy_Command, message: string) -> []byte {
	Error :: struct {code: int, message: string}
	raw: []byte
	if cmd.sessionId != "" {
		raw, _ = json.marshal(struct {id: i64, sessionId: string, error: Error}{cmd.id, cmd.sessionId,
			{BROWSER_HUMAN_CONTROL_ERROR_CODE, message}}, allocator = context.temp_allocator)
	} else {
		raw, _ = json.marshal(struct {id: i64, error: Error}{cmd.id, {BROWSER_HUMAN_CONTROL_ERROR_CODE, message}},
			allocator = context.temp_allocator)
	}
	return raw
}

@(private = "file")
Browser_Proxy_Link :: struct {
	client, up: net.TCP_Socket,
	client_mu: sync.Mutex, // Serializes frames written to the agent.
	sessions: Browser_Proxy_Sessions,
	up_reader: Browser_Proxy_Reader,
}

@(private = "file")
browser_proxy_websocket :: proc(client, up: net.TCP_Socket, page_target: string, desktop: bool) {
	link := new(Browser_Proxy_Link, runtime.heap_allocator())
	defer free(link, runtime.heap_allocator())
	link.client, link.up = client, up
	link.sessions.targets = make(map[string]string, runtime.heap_allocator())
	link.sessions.page_target = page_target
	link.sessions.desktop = desktop
	defer browser_proxy_sessions_destroy(&link.sessions)
	link.up_reader = {up, make([dynamic]byte, runtime.heap_allocator())}
	defer delete(link.up_reader.buf)

	// The handshake answer: relay it, then frames when it switched protocols.
	head_len, ok := browser_proxy_read_head(up, &link.up_reader.buf)
	if !ok do return
	head := string(link.up_reader.buf[:head_len])
	switched := strings.has_prefix(head, "HTTP/1.1 101")
	if !browser_proxy_send_all(client, link.up_reader.buf[:head_len]) do return
	browser_proxy_consume(&link.up_reader, head_len)
	if !switched {
		_ = browser_proxy_send_all(client, link.up_reader.buf[:])
		return
	}
	counted := !desktop
	if counted do sync.atomic_add(&browser_proxy_agent_link_count, 1)
	defer if counted do sync.atomic_sub(&browser_proxy_agent_link_count, 1)
	// Frames may pause for any time now; only sends keep their deadline.
	_ = net.set_option(client, .Receive_Timeout, time.Duration(0))
	_ = net.set_option(up, .Receive_Timeout, time.Duration(0))
	downstream := thread.create_and_start_with_poly_data(link, browser_proxy_pump_down)
	if downstream == nil do return
	browser_proxy_pump_up(link)
	// Either side ending ends both.
	_ = net.shutdown(client, .Both)
	_ = net.shutdown(up, .Both)
	thread.join(downstream)
	thread.destroy(downstream)
}

// Agent -> browser: whole messages, each decided before it is forwarded.
@(private = "file")
browser_proxy_pump_up :: proc(link: ^Browser_Proxy_Link) {
	defer _ = net.shutdown(link.up, .Both)
	r := Browser_Proxy_Reader{link.client, make([dynamic]byte, runtime.heap_allocator())}
	defer delete(r.buf)
	message_raw := make([dynamic]byte, runtime.heap_allocator())
	defer delete(message_raw)
	message := make([dynamic]byte, runtime.heap_allocator())
	defer delete(message)
	in_message := false
	for {
		f, ok := browser_proxy_next_frame(&r)
		if !ok || !f.masked do return // Client frames are always masked.
		if f.length > BROWSER_PROXY_MAX_MESSAGE || u64(len(message)) + f.length > BROWSER_PROXY_MAX_MESSAGE do return
		total := f.header + int(f.length)
		if !browser_proxy_fill(&r, total) do return
		frame := r.buf[:total]
		if f.opcode >= 8 {
			// Ping, pong and close pass through between message fragments.
			if !browser_proxy_send_all(link.up, frame) do return
			browser_proxy_consume(&r, total)
			continue
		}
		if (f.opcode == 0) != in_message do return
		in_message = true
		append(&message_raw, ..frame)
		start := len(message)
		append(&message, ..frame[f.header:])
		for i in 0..<int(f.length) do message[start + i] ~= f.mask[i % 4]
		browser_proxy_consume(&r, total)
		if !f.fin do continue
		decision, reply := browser_proxy_decide(&link.sessions, message[:])
		switch decision {
		case .Pass:
			if !browser_proxy_send_all(link.up, message_raw[:]) do return
		case .Refuse:
			sync.mutex_lock(&link.client_mu)
			sent := browser_proxy_send_all(link.client, browser_ws_text_frame(reply))
			sync.mutex_unlock(&link.client_mu)
			if !sent do return
		case .Close:
			fmt.eprintln("bridge browser: CDP proxy closed an agent connection that sent an unreadable message")
			return
		}
		clear(&message_raw)
		clear(&message)
		in_message = false
		free_all(context.temp_allocator)
	}
}

// Browser -> agent: frames relayed unchanged. Messages up to the size limit
// are read whole and observed for session changes before the agent gets them.
@(private = "file")
browser_proxy_pump_down :: proc(link: ^Browser_Proxy_Link) {
	defer _ = net.shutdown(link.client, .Both)
	defer free_all(context.temp_allocator)
	r := &link.up_reader
	for {
		f, ok := browser_proxy_next_frame(r)
		if !ok || f.masked do return // Server frames are never masked.
		if f.length <= BROWSER_PROXY_MAX_MESSAGE {
			total := f.header + int(f.length)
			if !browser_proxy_fill(r, total) do return
			if f.opcode == 1 && f.fin && !browser_proxy_observe(&link.sessions, r.buf[f.header:total]) {
				fmt.eprintln("bridge browser: CDP proxy closed an agent connection with too many CDP sessions to track")
				return
			}
			sync.mutex_lock(&link.client_mu)
			sent := browser_proxy_send_all(link.client, r.buf[:total])
			sync.mutex_unlock(&link.client_mu)
			if !sent do return
			browser_proxy_consume(r, total)
			free_all(context.temp_allocator)
			continue
		}
		// Too large to hold: stream it through in pieces.
		sync.mutex_lock(&link.client_mu)
		streamed := browser_proxy_stream_frame(link, r, f)
		sync.mutex_unlock(&link.client_mu)
		if !streamed do return
	}
}

@(private = "file")
browser_proxy_stream_frame :: proc(link: ^Browser_Proxy_Link, r: ^Browser_Proxy_Reader, f: Browser_WS_Frame) -> bool {
	if !browser_proxy_send_all(link.client, r.buf[:f.header]) do return false
	browser_proxy_consume(r, f.header)
	remaining := f.length
	for remaining > 0 {
		if len(r.buf) == 0 && !browser_proxy_fill(r, 1) do return false
		n := int(min(u64(len(r.buf)), remaining))
		if !browser_proxy_send_all(link.client, r.buf[:n]) do return false
		browser_proxy_consume(r, n)
		remaining -= u64(n)
	}
	return true
}
