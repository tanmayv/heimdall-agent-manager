package main

import "core:encoding/json"
import "core:crypto/hash"
import "core:time"
import "core:unicode/utf8"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

Stream_Tab :: struct {
	id, title, type: string,
}

// Only trust the port number from the profile file, never a returned host or
// WebSocket URL. The debug server is always addressed over loopback.
stream_cdp_parse_port :: proc(raw: string) -> u16 {
	if len(raw) == 0 || len(raw) > 5 do return 0
	for ch in raw {
		if ch < '0' || ch > '9' do return 0
	}
	value, ok := strconv.parse_int(raw)
	if !ok || value < 1 || value > 65535 do return 0
	return u16(value)
}

stream_cdp_profile_port :: proc(profile: string) -> u16 {
	if profile == "" do return 0
	path, path_err := filepath.join({profile, "DevToolsActivePort"}, context.temp_allocator)
	if path_err != nil do return 0
	file, err := os.open(path)
	if err != nil do return 0
	defer os.close(file)
	buf: [512]byte
	n, _ := os.read(file, buf[:])
	end := strings.index_byte(string(buf[:n]), '\n')
	if end < 0 do return 0
	line := string(buf[:end])
	return stream_cdp_parse_port(strings.trim_right(line, "\r"))
}

stream_profile_port :: proc(profile: string, override: u16) -> u16 {
	if profile == "" do return 0
	if override != 0 do return override
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, profile, digest[:])
	first := u32(digest[0]) << 24 | u32(digest[1]) << 16 | u32(digest[2]) << 8 | u32(digest[3])
	return u16(20000 + first % 40000)
}

stream_cdp_tabs :: proc(conn: ^httpc.WebSocket) -> ([]Stream_Tab, bool) {
	if !stream_cdp_send(conn, `{"id":9,"method":"Target.getTargets"}`) do return nil, false
	reply, ok := stream_cdp_wait(conn, 9)
	if !ok do return nil, false
	out := make([dynamic]Stream_Tab, context.temp_allocator)
	for tab in reply.result.targetInfos {
		if tab.type == "page" && stream_cdp_target_valid(tab.targetId) {
			append(&out, Stream_Tab{tab.targetId, stream_cdp_title(tab.title), tab.type})
		}
	}
	return out[:], true
}

stream_cdp_list :: proc(profile: string) -> (tabs: []Stream_Tab, port: u16, occupied, ok: bool) {
	// The browser itself listens on its private port; the agent port is the
	// bridge CDP proxy, which this bridge-internal lookup does not go through.
	port = browser_private_port(profile, stream_profile_port(profile, bridge_config.browser_cdp_port))
	if port == 0 do return
	candidates := [2]u16{port, stream_cdp_profile_port(profile)}
	for candidate in candidates {
		if candidate == 0 || candidate == browser_proxy_bound_port() do continue
		conn, state := stream_cdp_verified(candidate, profile)
		if state == .Foreign do return nil, 0, true, false
		if state == .Absent do continue
		if state == .Unknown do return nil, candidate, false, false // slow, not gone: no list this time
		defer httpc.websocket_close(&conn)
		tabs, ok = stream_cdp_tabs(&conn)
		return tabs, candidate, false, ok
	}
	return
}

stream_cdp_target_valid :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > 128 do return false
	for ch in id {
		if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') do return false
	}
	return true
}

// Unknown: the browser's /json/version did not answer in time. A slow browser
// is not an absent one: nothing may be launched over it (browser_ensure).
Stream_Identity :: enum {Absent, Foreign, Verified, Unknown}
Stream_CDP_Message :: struct {
	id: int,
	method, sessionId: string,
	result: struct { arguments: []string, commandLine, sessionId, userAgent: string, targetInfos: []struct {targetId, title, type: string} },
	params: json.Object,
	error: struct {code: int},
}

stream_cdp_identity_matches :: proc(args: []string, profile: string) -> bool {
	found := false
	for arg, i in args {
		value := ""
		if strings.has_prefix(arg, "--user-data-dir=") {
			value = strings.trim_prefix(arg, "--user-data-dir=")
		} else if arg == "--user-data-dir" && i + 1 < len(args) {
			value = args[i + 1]
		} else {
			continue
		}
		if found || value != profile || value == "" do return false
		found = true
	}
	return found
}

// The identity of a browser from its SystemInfo.getInfo commandLine: one
// string that Chromium serializes from its parsed switches, so a switch appears
// once, as --user-data-dir=<value>. Exactly one such token must name exactly
// the profile.
//
// Windows (windows = true) quotes a value with spaces (--user-data-dir="C:\a b",
// or the whole argument), so the line is split with CommandLineToArgvW rules
// and the argv check applies. POSIX does not quote: a value runs from the
// switch to the next space or the end, so the profile must be followed by a
// space or the end of the line (<profile>-other fails), and only a switch at a
// token start counts. The boundary cannot tell <profile> from a longer
// "<profile> <more>" value; telling them apart needs a process on this
// loopback port that runs as this user, and such a process can already use
// the profile itself.
stream_cdp_identity_matches_line :: proc(line, profile: string, windows := ODIN_OS == .Windows) -> bool {
	if profile == "" do return false
	if windows do return stream_cdp_identity_matches(stream_cdp_windows_argv(line), profile)
	SWITCH :: "--user-data-dir"
	found := false
	for i := 0; i < len(line); i += 1 {
		if (i > 0 && line[i - 1] != ' ') || !strings.has_prefix(line[i:], SWITCH) do continue
		rest := line[i + len(SWITCH):]
		// "--user-data-dir-x=..." is another switch; "--user-data-dir <v>" never
		// appears in Chromium's serialization and is refused.
		if len(rest) > 0 && rest[0] != '=' && rest[0] != ' ' do continue
		if found || !strings.has_prefix(rest, "=") do return false
		value := rest[1:]
		if !strings.has_prefix(value, profile) || (len(value) > len(profile) && value[len(profile)] != ' ') do return false
		found = true
	}
	return found
}

// Splits a Windows command line as CommandLineToArgvW does: whitespace
// separates arguments outside quotes; 2n backslashes before a quote are n
// backslashes and the quote toggles quoting; 2n+1 are n backslashes and a
// literal quote; other backslashes are literal. Temp-allocated.
stream_cdp_windows_argv :: proc(line: string) -> []string {
	args := make([dynamic]string, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	in_arg, quoted := false, false
	for i := 0; i < len(line); {
		ch := line[i]
		switch {
		case (ch == ' ' || ch == '\t') && !quoted:
			if in_arg {append(&args, strings.clone(strings.to_string(b), context.temp_allocator)); strings.builder_reset(&b); in_arg = false}
			i += 1
		case ch == '\\':
			n := 0
			for i < len(line) && line[i] == '\\' {n += 1; i += 1}
			in_arg = true
			if i < len(line) && line[i] == '"' {
				for _ in 0 ..< n / 2 do strings.write_byte(&b, '\\')
				if n % 2 == 1 {strings.write_byte(&b, '"'); i += 1}
			} else {
				for _ in 0 ..< n do strings.write_byte(&b, '\\')
			}
		case ch == '"':
			quoted = !quoted; in_arg = true; i += 1
		case:
			strings.write_byte(&b, ch); in_arg = true; i += 1
		}
	}
	if in_arg do append(&args, strings.clone(strings.to_string(b), context.temp_allocator))
	return args[:]
}

Stream_Argv_Identity :: enum {Mismatch, Match, Refused}

// The verdict from the Browser.getBrowserCommandLine reply. Chromium answers
// it only with --enable-automation; a CDP error reply (Refused) sends the
// caller to the SystemInfo.getInfo fallback. A returned argv decides: a
// mismatch is never retried another way. No reply at all is a mismatch.
stream_cdp_argv_identity :: proc(reply: Stream_CDP_Message, ok: bool, id: int, profile: string) -> Stream_Argv_Identity {
	if ok do return .Match if stream_cdp_identity_matches(reply.result.arguments, profile) else .Mismatch
	if reply.id == id && reply.error.code != 0 do return .Refused
	return .Mismatch
}

stream_cdp_send :: proc(conn: ^httpc.WebSocket, raw: string) -> bool {
	return httpc.websocket_send(conn, transmute([]byte)raw, timeout = 250 * time.Millisecond)
}

// Keep only a bounded in-memory message. A transport read can contain only part
// of a WebSocket frame. Continue until both frame and message are complete.
stream_cdp_read :: proc(conn: ^httpc.WebSocket, buf: ^[dynamic]byte) -> (complete, ok: bool) {
	chunk: [16 * 1024]byte
	n, info, success := httpc.websocket_receive(conn, chunk[:])
	if !success || info.kind == .Close do return false, false
	if info.kind == .Again || info.kind == .Ping || info.kind == .Pong do return false, true
	if info.kind != .Text || len(buf^) + n > contracts.STREAM_MAX_CDP_MESSAGE_BYTES do return false, false
	append(buf, ..chunk[:n])
	return info.bytes_left == 0 && !info.continuation, true
}

Stream_CDP_Event_Handler :: proc(conn: ^httpc.WebSocket, state: rawptr, event: Stream_CDP_Message) -> bool

stream_cdp_wait :: proc(conn: ^httpc.WebSocket, id: int, on_event: Stream_CDP_Event_Handler = nil,
	state: rawptr = nil, read := stream_cdp_read) -> (Stream_CDP_Message, bool) {
	buf := make([dynamic]byte, context.temp_allocator)
	start := time.tick_now()
	for time.tick_since(start) < 750 * time.Millisecond {
		complete, ok := read(conn, &buf)
		if !ok do break
		if !complete { time.sleep(2 * time.Millisecond); continue }
		reply: Stream_CDP_Message
		err := json.unmarshal(buf[:], &reply, allocator = context.temp_allocator)
		if err == nil && reply.id == id do return reply, reply.error.code == 0
		if err == nil && reply.method != "" && on_event != nil && !on_event(conn, state, reply) do return {}, false
		clear(&buf)
	}
	return {}, false
}

// Absent means nothing answers on the port (refused); a request that times out
// is Unknown, never Absent (REQ-HP-5).
stream_cdp_verified :: proc(port: u16, profile: string, timeout_ms := 500) -> (httpc.WebSocket, Stream_Identity) {
	url, url_err := httpc.url_from_parts("http", "127.0.0.1", int(port))
	if url_err != .None do return {}, .Absent
	resp, err := httpc.send({method = .GET, url = url, path = {"json", "version"}, timeout_ms = timeout_ms, max_response_bytes = 16 * 1024})
	defer httpc.response_destroy(&resp)
	if err == .Timeout do return {}, .Unknown
	if err != .None do return {}, .Absent
	if resp.status != 200 do return {}, .Foreign
	info: struct { webSocketDebuggerUrl: string }
	if json.unmarshal(resp.body, &info, allocator = context.temp_allocator) != nil do return {}, .Foreign
	// Ignore the returned authority, even when the debug server is local.
	_, found, path := strings.partition(info.webSocketDebuggerUrl, "/devtools/browser/")
	if found == "" || !stream_cdp_target_valid(path) do return {}, .Foreign
	conn, ws_err, _ := httpc.websocket_connect(fmt.tprintf("ws://127.0.0.1:%d/devtools/browser/%s", port, path), "", 750)
	if ws_err != .None do return {}, .Foreign
	verified := false
	defer if !verified do httpc.websocket_close(&conn)
	if !stream_cdp_send(&conn, `{"id":1,"method":"Browser.getBrowserCommandLine"}`) do return {}, .Foreign
	reply, ok := stream_cdp_wait(&conn, 1)
	switch stream_cdp_argv_identity(reply, ok, 1, profile) {
	case .Match:
	case .Mismatch: return {}, .Foreign
	case .Refused:
		// The shared browser runs without --enable-automation
		// (browser_launch_args), so Chromium withholds the argv.
		if !stream_cdp_send(&conn, `{"id":2,"method":"SystemInfo.getInfo"}`) do return {}, .Foreign
		info, info_ok := stream_cdp_wait(&conn, 2)
		if !info_ok || !stream_cdp_identity_matches_line(info.result.commandLine, profile) do return {}, .Foreign
	}
	verified = true
	return conn, .Verified
}

stream_cdp_title :: proc(raw_title: string) -> string {
	if !utf8.valid_string(raw_title) do return "Browser tab"
	title := strings.trim_space(raw_title)
	if len(title) >= len("data:") && strings.equal_fold(title[:len("data:")], "data:") do return "Data URL tab"
	if title == "" do return "Browser tab"
	for ch, offset in title {
		if ch < 0x20 || ch >= 0x7f && ch <= 0x9f || (len(title) > 200 && offset >= 194) {
			if offset == 0 do return "Browser tab"
			return strings.concatenate({strings.trim_space(title[:offset]), "…"}, context.temp_allocator)
		}
	}
	return title
}

stream_cdp_command :: proc(conn: ^httpc.WebSocket, id: int, session, method: string, params: $T) -> bool {
	raw: []byte
	err: json.Marshal_Error
	if session == "" {
		raw, err = json.marshal(struct {id: int, method: string, params: T}{id, method, params})
	} else {
		raw, err = json.marshal(struct {id: int, sessionId, method: string, params: T}{id, session, method, params})
	}
	defer delete(raw)
	return err == nil && httpc.websocket_send(conn, raw, timeout = 250 * time.Millisecond)
}
