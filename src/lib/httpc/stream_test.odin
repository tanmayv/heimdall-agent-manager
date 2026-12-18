package httpc

import "core:testing"

@(test)
test_stream_redirects_errors_caps_and_callback_abort :: proc(t: ^testing.T) {
	srv := test_server_start({
		{chunks = {test_reply(302, "Found", "Location: /audio\r\n", "not-audio")}},
		{chunks = {"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nAB\r\n2\r\nCD\r\n0\r\n\r\n"}},
		{chunks = {test_reply(401, "Denied", "", "do-not-consume")}},
		{chunks = {test_reply(200, "OK", "", "too-large")}},
		{chunks = {test_reply(200, "OK", "", "some-audio")}},
	})
	if !testing.expect(t, srv != nil) do return
	defer test_server_stop(srv)
	total := make([dynamic]byte, context.temp_allocator)
	store :: proc(data: rawptr, chunk: []byte) -> bool {
		append((^[dynamic]byte)(data), ..chunk)
		return true
	}
	req := Request{method = .GET, url = test_server_url(srv)}
	req.max_redirects = 1
	meta, err := send_stream(req, store, &total)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, meta.status, 200)
	testing.expect_value(t, string(total[:]), "ABCD")
	clear(&total)
	meta, err = send_stream(req, store, &total)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, meta.status, 401)
	testing.expect_value(t, len(total), 0)
	req.max_response_bytes = 3
	_, err = send_stream(req, store, &total)
	testing.expect_value(t, err, Error.Too_Large)
	testing.expect_value(t, len(total), 0)
	req.max_response_bytes = 100
	_, err = send_stream(req, proc(_: rawptr, _: []byte) -> bool { return false })
	testing.expect_value(t, err, Error.Aborted)
}

// send_relay hands every final response (2xx or not) to the peer: head first,
// then the decoded body; an empty body still produces the head.
@(test)
test_relay_forwards_head_and_body_for_any_status :: proc(t: ^testing.T) {
	srv := test_server_start({
		{chunks = {"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3\r\nev1\r\n3\r\nev2\r\n0\r\n\r\n"}},
		{chunks = {test_reply(429, "Too Many", "Retry-After: 7\r\n", `{"type":"error"}`)}},
		{chunks = {test_reply(204, "No Content", "", "")}},
	})
	if !testing.expect(t, srv != nil) do return
	defer test_server_stop(srv)
	Got :: struct { status: int, heads: int, retry: string, ctype: string, body: [dynamic]byte }
	got: Got
	got.body = make([dynamic]byte, context.temp_allocator)
	head :: proc(data: rawptr, status: int, headers: []Header) -> bool {
		g := (^Got)(data)
		g.status = status
		g.heads += 1
		for h in headers {
			if h.name == "Retry-After" do g.retry = h.value
			if h.name == "Content-Type" do g.ctype = h.value
		}
		return true
	}
	body :: proc(data: rawptr, chunk: []byte) -> bool {
		append(&(^Got)(data).body, ..chunk)
		return true
	}
	req := Request{method = .POST, url = test_server_url(srv), relay_target = "/v1/messages?beta=true", body = Raw_Body{content_type = "application/json", bytes = transmute([]byte)string(`{}`)}}
	meta, err := send_relay(req, head, body, &got)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, meta.status, 200)
	testing.expect_value(t, got.heads, 1)
	testing.expect_value(t, got.ctype, "text/event-stream")
	testing.expect_value(t, string(got.body[:]), "ev1ev2")
	testing.expect_value(t, test_request_line(test_server_request(srv, 0)), "POST /v1/messages?beta=true HTTP/1.1")
	got.heads = 0; clear(&got.body)
	meta, err = send_relay(req, head, body, &got)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got.status, 429)
	testing.expect_value(t, got.retry, "7")
	testing.expect_value(t, string(got.body[:]), `{"type":"error"}`)
	got.heads = 0; clear(&got.body)
	meta, err = send_relay(req, head, body, &got)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, got.status, 204)
	testing.expect_value(t, got.heads, 1)
	testing.expect_value(t, len(got.body), 0)
}
