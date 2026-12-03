package speech

import "core:crypto/legacy/sha1"
import "core:encoding/base64"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

Realtime_Fake :: struct {
	listener: net.TCP_Socket,
	model, encoded_model: string,
	upgrade, credentials, configured, appended, committed: bool,
}

realtime_fake_exact :: proc(socket: net.TCP_Socket, bytes: []byte) -> bool {
	left := bytes
	for len(left) > 0 {
		n, err := net.recv_tcp(socket, left)
		if err != nil || n <= 0 do return false
		left = left[n:]
	}
	return true
}

realtime_fake_frame :: proc(socket: net.TCP_Socket, body: []byte, opcode: byte = 0x81) -> string {
	hdr: [2]byte
	if !realtime_fake_exact(socket, hdr[:]) || hdr[0] != opcode || hdr[1]&0x80 == 0 do return ""
	n := int(hdr[1]&0x7f)
	if n == 126 {
		ext: [2]byte
		if !realtime_fake_exact(socket, ext[:]) do return ""
		n = int(ext[0])<<8 | int(ext[1])
	}
	if n > len(body) do return ""
	mask: [4]byte
	if !realtime_fake_exact(socket, mask[:]) || !realtime_fake_exact(socket, body[:n]) do return ""
	for i in 0..<n do body[i] ~= mask[i%4]
	return string(body[:n])
}

speech_fake_upgrade :: proc(socket: net.TCP_Socket) -> (string, bool) {
	request: [8192]byte
	n := 0
	for n < len(request) {
		if !realtime_fake_exact(socket, request[n:n+1]) do return "", false
		n += 1
		if n >= 4 && string(request[n-4:n]) == "\r\n\r\n" do break
	}
	head := string(request[:n])
	key := ""
	for line in strings.split_lines(head, context.temp_allocator) {
		if colon := strings.index_byte(line, ':'); colon >= 0 && strings.equal_fold(line[:colon], "Sec-WebSocket-Key") {
			key = strings.trim_space(line[colon+1:])
		}
	}
	if key == "" do return "", false
	state: sha1.Context
	sha1.init(&state)
	accept := strings.concatenate({key, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"}, context.temp_allocator)
	sha1.update(&state, transmute([]byte)accept)
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&state, digest[:])
	reply := fmt.tprintf("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		base64.encode(digest[:], allocator = context.temp_allocator))
	if _, err := net.send_tcp(socket, transmute([]byte)reply); err != nil do return "", false
	return strings.clone(head, context.temp_allocator), true
}

realtime_fake_server :: proc(data: rawptr) {
	fake := (^Realtime_Fake)(data)
	_ = net.set_option(fake.listener, .Receive_Timeout, 3*time.Second)
	socket, _, accept_err := net.accept_tcp(fake.listener)
	if accept_err != nil do return
	defer net.close(socket)
	_ = net.set_option(socket, .Receive_Timeout, 3*time.Second)
	head, upgraded := speech_fake_upgrade(socket)
	if !upgraded do return
	request_line := strings.split_lines(head, context.temp_allocator)[0]
	target := strings.trim_suffix(strings.trim_prefix(request_line, "GET /v1/realtime?"), " HTTP/1.1")
	model_count := 0
	model_matches := false
	for param in strings.split(target, "&", context.temp_allocator) {
		if !strings.has_prefix(param, "model=") do continue
		model_count += 1
		model_matches = param[6:] == fake.encoded_model
	}
	fake.upgrade = strings.has_prefix(request_line, "GET /v1/realtime?") &&
		strings.contains(target, "intent=transcription") &&
		(model_count == 0 if fake.model == "" else model_count == 1 && model_matches)
	fake.credentials = (strings.contains(head, "key=a%20b") || strings.contains(head, "key=a+b")) &&
		strings.contains(head, "X-Test-Key: sealed-fixture")
	frame: [4096]byte
	config := realtime_fake_frame(socket, frame[:])
	fake.configured = strings.contains(config, `"type":"session.update"`) && strings.contains(config, fmt.tprintf(`"model":"%s"`, fake.model)) &&
		strings.contains(config, `"rate":24000`) && strings.contains(config, `"turn_detection":null`) &&
		strings.contains(config, `"language":"hi"`)
	audio := realtime_fake_frame(socket, frame[:])
	fake.appended = strings.contains(audio, `"type":"input_audio_buffer.append"`) && strings.contains(audio, `"audio":"AQIDBA=="`)
	commit := realtime_fake_frame(socket, frame[:])
	fake.committed = strings.contains(commit, `"type":"input_audio_buffer.commit"`)
	_ = ws.write_server_text(socket, `{"type":"conversation.item.input_audio_transcription.completed","transcript":"नमस्ते"}`, false)
}

@(test)
speech_realtime_round_trips_pcm_and_uses_sealed_custom_auth :: proc(t: ^testing.T) {
	realtime_round_trip(t, "fixture@stt&v#1%", "fixture%40stt%26v%231%25")
}

@(test)
speech_realtime_omits_empty_model_from_upgrade :: proc(t: ^testing.T) {
	realtime_round_trip(t, "", "")
}

realtime_round_trip :: proc(t: ^testing.T, model, encoded_model: string) {
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	endpoint, be := net.bound_endpoint(listener)
	if !testing.expect(t, be == nil) do return
	fake := Realtime_Fake{listener = listener, model = model, encoded_model = encoded_model}
	worker := thread.create_and_start_with_data(&fake, realtime_fake_server)
	if !testing.expect(t, worker != nil) do return
	defer {
		_ = net.shutdown(net.Any_Socket(listener), .Both)
		thread.join(worker)
		thread.destroy(worker)
	}
	url, ue := httpc.url_from_parts("http", "127.0.0.1", endpoint.port)
	if !testing.expect_value(t, ue, httpc.Error.None) do return
	provider := Provider{url = url, config = {
		protocol = "openai-realtime-transcription", base_path = "/v1", model = model,
		connect_timeout_ms = 1500, auth_style = "query", auth_name = "key",
		headers = []c.Voice_Header{{name = "X-Test-Key", secret = true}},
	}, secrets = {api_key = "a b", secret_headers = []c.Voice_Secret_Header{{name = "X-Test-Key", value = "sealed-fixture"}}}}
	stt: Realtime_STT
	err := realtime_open(&stt, provider, {language = "hi"})
	if !testing.expect_value(t, err, Speech_Error("")) do return
	defer realtime_close(&stt)
	testing.expect(t, realtime_write(&stt, {1, 2, 3, 4}))
	testing.expect(t, realtime_commit(&stt))
	start := time.tick_now()
	event: Realtime_Event
	for time.tick_since(start) < 2*time.Second {
		event, _ = realtime_poll(&stt)
		if event.final || event.error != "" do break
		thread.yield()
	}
	testing.expect_value(t, event.text, "नमस्ते")
	testing.expect(t, event.final, string(event.error))
	thread.join(worker)
	testing.expect(t, fake.upgrade && fake.credentials && fake.configured && fake.appended && fake.committed,
		fmt.tprintf("upgrade=%v credentials=%v configured=%v appended=%v committed=%v", fake.upgrade, fake.credentials, fake.configured, fake.appended, fake.committed))
}
