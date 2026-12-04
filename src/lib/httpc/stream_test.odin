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
