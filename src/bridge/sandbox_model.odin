#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import httpc "odin_test:lib/httpc"
import sandboxchan "odin_test:lib/sandboxchan"

// Injecting model endpoint for a sandbox box (docs/specs/sandboxed-agents.md
// §5.6). The box's base URL (127.0.0.1:8080 in the box) arrives here as a
// tunnel stream of kind "model": plain HTTP/1.1 with keep-alive. Per request:
//   - only the descriptor's paths (query allowed), POST with a Content-Length
//     body (no Transfer-Encoding: no smuggling ambiguity);
//   - every credential the box sends is stripped (descriptor strip_headers,
//     plus cookies, proxy and hop-by-hop headers); the host credential is
//     injected (API key, or the OAuth bearer when [bridge].sandbox_model_oauth);
//   - TLS to the descriptor's FIXED upstream through httpc (never a box-chosen
//     host); other headers (anthropic-version, anthropic-beta...) pass unchanged;
//   - per-instance requests/minute and a per-launch token budget;
//   - the response streams back (any status) re-framed as chunked.
// It is reachable only through its own instance's channel, so it is no open
// relay. Every allow and deny emits a sandbox event.

SANDBOX_MODEL_HEAD_MAX :: 64 * 1024
SANDBOX_MODEL_BODY_MAX :: 32 * 1024 * 1024

// Test seam: replaces the descriptor upstream (a local test server).
sandbox_model_upstream_override: string

// Request headers never forwarded upstream (besides the descriptor's
// strip_headers): framing, hop-by-hop, proxy, cookies, and what httpc sets.
SANDBOX_MODEL_DROP_HEADERS :: []string{
	"host", "content-length", "transfer-encoding", "connection", "keep-alive", "te", "trailer",
	"upgrade", "expect", "proxy-authorization", "proxy-connection", "cookie", "accept-encoding",
	"content-type", "authorization", "x-api-key",
}

// Response headers not passed back: framing and encoding are re-done here.
SANDBOX_MODEL_DROP_RESPONSE_HEADERS :: []string{
	"content-length", "transfer-encoding", "connection", "keep-alive", "content-encoding", "set-cookie", "trailer", "upgrade",
}

Sandbox_Model_Request :: struct {
	method, target, path, version: string,
	headers:      []httpc.Header,
	content_length: int,
	close:        bool,
}

// sandbox_model_parse_head parses a request head (without the final CRLFCRLF).
// status != 0 refuses it.
sandbox_model_parse_head :: proc(head: string) -> (req: Sandbox_Model_Request, status: int, reason: string) {
	lines := strings.split(head, "\r\n", context.temp_allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	if len(parts) != 3 || (parts[2] != "HTTP/1.1" && parts[2] != "HTTP/1.0") do return req, 400, "malformed request line"
	req.method, req.target, req.version = parts[0], parts[1], parts[2]
	req.close = req.version == "HTTP/1.0"
	q := strings.index_byte(req.target, '?')
	req.path = req.target[:q] if q >= 0 else req.target
	hs := make([dynamic]httpc.Header, context.temp_allocator)
	have_length := false
	for line in lines[1:] {
		if len(line) == 0 do continue
		if line[0] == ' ' || line[0] == '\t' do return req, 400, "folded header lines are not accepted"
		colon := strings.index_byte(line, ':')
		if colon <= 0 do return req, 400, "malformed header line"
		name := line[:colon]
		value := strings.trim(line[colon + 1:], " \t")
		lower := strings.to_lower(name, context.temp_allocator)
		switch lower {
		case "transfer-encoding":
			return req, 411, "chunked request bodies are not accepted; send Content-Length"
		case "content-length":
			n, ok := strconv.parse_int(value, 10)
			if !ok || n < 0 || have_length do return req, 400, "bad or repeated Content-Length"
			have_length = true
			req.content_length = n
		case "connection":
			if strings.contains(strings.to_lower(value, context.temp_allocator), "close") do req.close = true
		}
		append(&hs, httpc.Header{name = name, value = value})
	}
	req.headers = hs[:]
	if req.content_length > SANDBOX_MODEL_BODY_MAX do return req, 413, "request body too large"
	return req, 0, ""
}

sandbox_model_path_allowed :: proc(paths: []string, path: string) -> bool {
	for p in paths do if p == path do return true
	return false
}

// sandbox_model_upstream_headers: the box's headers minus every credential and
// framing header, plus the injected host credential.
sandbox_model_upstream_headers :: proc(b: ^Sandbox_Boundary, box: []httpc.Header) -> []httpc.Header {
	out := make([dynamic]httpc.Header, context.temp_allocator)
	outer: for h in box {
		for d in SANDBOX_MODEL_DROP_HEADERS do if strings.equal_fold(h.name, d) do continue outer
		for d in b.model.strip_headers do if strings.equal_fold(h.name, d) do continue outer
		if strings.has_prefix(strings.to_lower(h.name, context.temp_allocator), "proxy-") do continue
		append(&out, h)
	}
	if header, value := bridge_sandbox_boundary_credential(b); header != "" do append(&out, httpc.Header{name = header, value = value})
	return out[:]
}

@(private = "file")
sandbox_model_reason_phrase :: proc(status: int) -> string {
	switch status {
	case 200: return "OK"
	case 400: return "Bad Request"
	case 401: return "Unauthorized"
	case 403: return "Forbidden"
	case 404: return "Not Found"
	case 405: return "Method Not Allowed"
	case 411: return "Length Required"
	case 413: return "Payload Too Large"
	case 429: return "Too Many Requests"
	case 500: return "Internal Server Error"
	case 502: return "Bad Gateway"
	case 503: return "Service Unavailable"
	case 529: return "Overloaded"
	}
	return "Status"
}

// sandbox_model_reply_error writes a JSON error in the provider's error shape.
@(private = "file")
sandbox_model_reply_error :: proc(st: ^sandboxchan.Tunnel_Stream, status: int, err_type, message: string, close: bool, extra := "") -> bool {
	escaped, _ := strings.replace_all(message, `"`, `'`, context.temp_allocator)
	body := fmt.tprintf(`{{"type":"error","error":{{"type":"%s","message":"heimdall sandbox model endpoint: %s"}}}}`, err_type, escaped)
	conn := "close" if close else "keep-alive"
	reply := fmt.tprintf("HTTP/1.1 %d %s\r\ncontent-type: application/json\r\ncontent-length: %d\r\nconnection: %s\r\n%s\r\n%s",
		status, sandbox_model_reason_phrase(status), len(body), conn, extra, body)
	return sandboxchan.stream_write(st, transmute([]byte)reply)
}

Sandbox_Model_Relay :: struct {
	st:        ^sandboxchan.Tunnel_Stream,
	usage:     Sandbox_Usage_Scan,
	head_sent: bool,
	failed:    bool,
	status:    int,
}

@(private = "file")
sandbox_model_relay_head :: proc(data: rawptr, status: int, headers: []httpc.Header) -> bool {
	r := (^Sandbox_Model_Relay)(data)
	r.status = status
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "HTTP/1.1 %d %s\r\n", status, sandbox_model_reason_phrase(status))
	outer: for h in headers {
		for d in SANDBOX_MODEL_DROP_RESPONSE_HEADERS do if strings.equal_fold(h.name, d) do continue outer
		// curl hands over trimmed single lines; refuse anything that could split.
		if strings.contains_any(h.name, "\r\n:") || strings.contains_any(h.value, "\r\n") do continue
		fmt.sbprintf(&b, "%s: %s\r\n", h.name, h.value)
	}
	strings.write_string(&b, "transfer-encoding: chunked\r\n\r\n")
	r.head_sent = true
	if !sandboxchan.stream_write(r.st, transmute([]byte)strings.to_string(b)) {
		r.failed = true
		return false
	}
	return true
}

@(private = "file")
sandbox_model_relay_body :: proc(data: rawptr, chunk: []byte) -> bool {
	r := (^Sandbox_Model_Relay)(data)
	sandbox_usage_scan_feed(&r.usage, chunk)
	size := fmt.tprintf("%x\r\n", len(chunk))
	if !sandboxchan.stream_write(r.st, transmute([]byte)size) || !sandboxchan.stream_write(r.st, chunk) || !sandboxchan.stream_write(r.st, transmute([]byte)string("\r\n")) {
		r.failed = true
		return false
	}
	return true
}

// bridge_sandbox_model_serve handles one model stream (its own thread; the
// caller owns st and the channel reference).
bridge_sandbox_model_serve :: proc(ch: ^Sandbox_Channel, st: ^sandboxchan.Tunnel_Stream) {
	b := ch.boundary
	chunk: [sandboxchan.TUNNEL_DATA_MAX]byte
	// Bytes read past the previous request (pipelined or early), kept across
	// iterations (the temp allocator is reset per request).
	carry := make([dynamic]byte, runtime.heap_allocator())
	defer delete(carry)
	for {
		free_all(context.temp_allocator)
		pending := make([dynamic]byte, context.temp_allocator)
		if len(carry) > 0 {
			append(&pending, ..carry[:])
			clear(&carry)
		}
		head_end := strings.index(string(pending[:]), "\r\n\r\n")
		for head_end < 0 {
			n, ok := sandboxchan.stream_read(st, chunk[:])
			if !ok do return
			if n == 0 {
				sandboxchan.stream_close_write(st)
				return
			}
			append(&pending, ..chunk[:n])
			head_end = strings.index(string(pending[:]), "\r\n\r\n")
			if head_end < 0 && len(pending) > SANDBOX_MODEL_HEAD_MAX {
				_ = sandbox_model_reply_error(st, 431, "invalid_request_error", "request head too large", true)
				sandbox_model_deny(ch, "?", "request head too large")
				sandboxchan.stream_close_write(st)
				return
			}
		}
		req, status, reason := sandbox_model_parse_head(string(pending[:head_end]))
		label := fmt.tprintf("%s %s", req.method, req.path) if req.method != "" else "?"
		if status != 0 {
			_ = sandbox_model_reply_error(st, status, "invalid_request_error", reason, true)
			sandbox_model_deny(ch, label, reason)
			sandboxchan.stream_close_write(st)
			return
		}
		// The body (Content-Length bytes), within the box's body memory budget.
		if b != nil && !bridge_sandbox_model_body_reserve(b, req.content_length) {
			_ = sandbox_model_reply_error(st, 429, "rate_limit_error", "too many large requests in flight for this sandbox", true, "retry-after: 1\r\n")
			bridge_sandbox_channel_event(ch, "limit_hit", "deny", fmt.tprintf("model %s refused: body memory budget for this sandbox is in use", label))
			sandboxchan.stream_close_write(st)
			return
		}
		defer_release := req.content_length if b != nil else 0
		body := make([dynamic]byte, context.temp_allocator)
		append(&body, ..pending[head_end + 4:])
		for len(body) < req.content_length {
			n, ok := sandboxchan.stream_read(st, chunk[:])
			if !ok || n == 0 { // reset, or the client gave up mid-body
				bridge_sandbox_model_body_release(b, defer_release)
				return
			}
			append(&body, ..chunk[:n])
		}
		if len(body) > req.content_length {
			append(&carry, ..body[req.content_length:])
			resize(&body, req.content_length)
		}
		// From here the body is fully read: release its budget when this request ends.
		release_body := proc(b: ^Sandbox_Boundary, n: int) { if b != nil do bridge_sandbox_model_body_release(b, n) }
		// Policy.
		refuse_status, refuse_type, refuse_reason := 0, "", ""
		if b == nil || b.model.upstream == "" {
			refuse_status, refuse_type, refuse_reason = 503, "api_error", "this sandbox has no model endpoint"
		} else if req.method != "POST" {
			refuse_status, refuse_type, refuse_reason = 405, "invalid_request_error", "only POST is forwarded"
		} else if !sandbox_model_path_allowed(b.model.paths, req.path) {
			refuse_status, refuse_type, refuse_reason = 403, "permission_error", "path is not on the model endpoint allowlist"
		} else if !httpc.relay_target_valid(req.target) {
			refuse_status, refuse_type, refuse_reason = 400, "invalid_request_error", "invalid request target"
		} else if b.mode == .None {
			refuse_status, refuse_type, refuse_reason = 401, "authentication_error", "the bridge has no model credential for this sandbox"
		}
		if refuse_status != 0 {
			release_body(b, defer_release)
			if !sandbox_model_reply_error(st, refuse_status, refuse_type, refuse_reason, req.close) do return
			sandbox_model_deny(ch, label, refuse_reason)
			if req.close { sandboxchan.stream_close_write(st); return }
			continue
		}
		verdict, retry := bridge_sandbox_model_admit(b, bridge_sandbox_now_ms())
		if verdict != .Ok {
			release_body(b, defer_release)
			msg := "request rate limit for this sandbox reached" if verdict == .Rate else "token budget for this sandbox launch is spent"
			extra := fmt.tprintf("retry-after: %d\r\n", retry) if verdict == .Rate else ""
			code, typ := 429, "rate_limit_error"
			if verdict == .Budget do code, typ = 403, "permission_error"
			if !sandbox_model_reply_error(st, code, typ, msg, req.close, extra) do return
			bridge_sandbox_channel_event(ch, "limit_hit", "deny", fmt.tprintf("model %s refused: %s", label, msg))
			if req.close { sandboxchan.stream_close_write(st); return }
			continue
		}
		upstream_text := sandbox_model_upstream_override if sandbox_model_upstream_override != "" else b.model.upstream
		url, uerr := httpc.parse_url(upstream_text)
		ctype := "application/json"
		for h in req.headers do if strings.equal_fold(h.name, "content-type") && h.value != "" do ctype = h.value
		bridge_sandbox_boundary_refresh_credential(b, bridge_sandbox_now_ms())
		up_headers := sandbox_model_upstream_headers(b, req.headers)
		defer for h in up_headers do if strings.equal_fold(h.name, b.cred_header) do sandbox_wipe_string(h.value)
		if uerr != .None {
			release_body(b, defer_release)
			_ = sandbox_model_reply_error(st, 502, "api_error", "upstream URL is invalid", true)
			sandbox_model_deny(ch, label, "upstream URL is invalid")
			sandboxchan.stream_close_write(st)
			return
		}
		bridge_sandbox_channel_event(ch, "egress_allow", "allow", fmt.tprintf("model %s", label))
		relay := Sandbox_Model_Relay{st = st}
		hreq := httpc.Request{
			method = .POST, url = url, relay_target = req.target, headers = up_headers,
			body = httpc.Raw_Body{content_type = ctype, bytes = body[:]},
			timeout_ms = httpc.LONG_TRANSFER_TIMEOUT_MS, connect_timeout_ms = 30_000, stall_timeout_ms = 5 * 60_000,
		}
		_, err := httpc.send_relay(hreq, sandbox_model_relay_head, sandbox_model_relay_body, &relay)
		release_body(b, defer_release)
		bridge_sandbox_model_spend(b, sandbox_usage_scan_total(&relay.usage))
		if err != .None {
			if relay.failed {
				bridge_sandbox_channel_event(ch, "egress_deny", "failed", fmt.tprintf("model %s: the box stopped reading the response", label))
				return
			}
			if relay.head_sent {
				// Mid-response failure: the box must see a broken response, not a short one.
				sandboxchan.stream_reset(st)
				bridge_sandbox_channel_event(ch, "egress_deny", "failed", fmt.tprintf("model %s: upstream failed mid-response (%s)", label, httpc.error_string(err)))
				return
			}
			msg := fmt.tprintf("upstream request failed (%s)", httpc.error_string(err))
			if !sandbox_model_reply_error(st, 502, "api_error", msg, req.close) do return
			bridge_sandbox_channel_event(ch, "egress_deny", "failed", fmt.tprintf("model %s: %s", label, msg))
			if req.close { sandboxchan.stream_close_write(st); return }
			continue
		}
		if !sandboxchan.stream_write(st, transmute([]byte)string("0\r\n\r\n")) do return
		if req.close {
			sandboxchan.stream_close_write(st)
			return
		}
	}
}

@(private = "file")
sandbox_model_deny :: proc(ch: ^Sandbox_Channel, label, reason: string) {
	bridge_sandbox_channel_event(ch, "egress_deny", "deny", fmt.tprintf("model %s refused: %s", label, reason))
}
