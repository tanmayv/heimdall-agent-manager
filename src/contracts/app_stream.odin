package contracts

import "core:encoding/json"
import "core:strings"

// App streams (docs/app-runs.md, "Streams between machines"): raw TCP between a loopback listener
// on one bridge (a need that runs on another machine) and the service's own port on another bridge,
// relayed by the Hub over both bridges' existing Hub connections. Only bridges with
// BRIDGE_FEATURE_APP_STREAMS_V1 take part.
//
//   origin bridge A                    Hub                         target bridge B
//   app_stream_open ───────────────▶  authorize (run, owner,
//                                      needs edge, generation),
//                                      caps ──── app_stream_connect ──▶ dial 127.0.0.1:<port of
//                                                                        its own session>
//   ◀── app_stream_opened (window) ◀──────── app_stream_opened ◀──────
//   data / app_stream_window / app_stream_eof / app_stream_close in both directions
//
// Data travels as WebSocket BINARY frames in the pty_wire session-frame layout with kind
// APP_STREAM_WIRE_KIND_DATA, the stream id in the session-id slot and at most
// APP_STREAM_MAX_DATA_BYTES of payload, which fits both per-message caps without the text chunker.
// Control frames are small JSON text frames.
//
// Flow control is a credit window per direction, end to end: a sender may have at most `window`
// bytes that the receiving bridge has not yet written to its local socket. The receiver returns
// credit with app_stream_window as bytes reach the socket, so a slow reader stops the sender and no
// bridge or Hub buffer grows past the window. The Hub counts the bytes it forwards and closes a
// stream that sends past its window.
//
// Stream ids are chosen by whoever opens a leg: the origin bridge for its leg ("o..."), the Hub for
// the target leg ("h..."). Each bridge sees only its own leg's id; the Hub maps one to the other.

APP_STREAM_WIRE_KIND_DATA :: u8(0x05)

APP_STREAM_OPEN_FRAME :: "app_stream_open" // origin bridge -> Hub
APP_STREAM_CONNECT_FRAME :: "app_stream_connect" // Hub -> target bridge
APP_STREAM_OPENED_FRAME :: "app_stream_opened" // target bridge -> Hub, Hub -> origin bridge
APP_STREAM_WINDOW_FRAME :: "app_stream_window" // either way: credit returned
APP_STREAM_EOF_FRAME :: "app_stream_eof" // either way: the sender's local side will send no more
APP_STREAM_CLOSE_FRAME :: "app_stream_close" // either way: the stream is over (reason)

APP_STREAM_MAX_CONTROL_BYTES :: 1024
APP_STREAM_ID_MAX_BYTES :: 64
// Keep the entire frame inside the existing binary envelope, including the longest stream id.
APP_STREAM_HUB_TO_BRIDGE_BYTES :: BRIDGE_WS_HUB_TO_BRIDGE_CHUNK_PAYLOAD_BYTES + 4096
APP_STREAM_MAX_DATA_BYTES :: APP_STREAM_HUB_TO_BRIDGE_BYTES - PTY_WIRE_SESSION_HEADER_BYTES - APP_STREAM_ID_MAX_BYTES
#assert(APP_STREAM_HUB_TO_BRIDGE_BYTES <= 12 * 1024)
// Per-direction window. Throughput of one stream is at most window / round trip.
APP_STREAM_WINDOW_BYTES :: 512 * 1024
// A run's streams may reserve at most this much in flight (2 x window each); a new stream gets a
// smaller window when the run is near it and is refused below APP_STREAM_MIN_WINDOW_BYTES.
APP_STREAM_RUN_IN_FLIGHT_BYTES :: 64 * 1024 * 1024
APP_STREAM_MIN_WINDOW_BYTES :: 16 * 1024
APP_STREAM_MAX_PER_RUN :: 256

// Close reasons. "done" is a graceful end (both sides finished); every other reason aborts, and the
// bridge resets its local connection so the program there sees an error, not a clean end.
APP_STREAM_DONE :: "done"
APP_STREAM_REASON_RUN_NOT_FOUND :: "run_not_found" // also another owner's run
APP_STREAM_REASON_NOT_IN_RUN :: "not_in_run" // the opening bridge has no process of that run
APP_STREAM_REASON_UNDECLARED_NEED :: "undeclared_need" // no process of the run there needs it
APP_STREAM_REASON_SERVICE_NOT_READY :: "service_not_ready"
APP_STREAM_REASON_STALE_GENERATION :: "stale_generation"
APP_STREAM_REASON_RUN_NOT_RUNNING :: "run_not_running"
APP_STREAM_REASON_NO_STREAMS :: "bridge_without_streams" // the service's bridge cannot take streams
APP_STREAM_REASON_RUN_STREAMS_CAP :: "run_streams_cap"
APP_STREAM_REASON_RUN_BYTES_CAP :: "run_bytes_cap"
APP_STREAM_REASON_WINDOW_EXCEEDED :: "window_exceeded"
APP_STREAM_REASON_PROTOCOL :: "protocol_error"
APP_STREAM_REASON_CONNECT_FAILED :: "connect_failed" // the service's port refused the connection
APP_STREAM_REASON_SERVICE_GONE :: "service_gone" // no running session of that service on the bridge
APP_STREAM_REASON_RESET :: "reset" // a local connection failed
APP_STREAM_REASON_BRIDGE_OFFLINE :: "bridge_offline"
APP_STREAM_REASON_HUB_DISCONNECTED :: "hub_disconnected"
APP_STREAM_REASON_OPEN_TIMEOUT :: "open_timeout"
APP_STREAM_REASON_UNAVAILABLE :: "unavailable"

// One struct for every control frame; members a frame does not use stay empty.
App_Stream_Control_Wire :: struct {
	type, stream_id:  string,
	run_id, service:  string, // open, connect
	reason:           string, // close
	generation:       i64, // open: the generation the origin's registry holds
	window:           int, // connect, opened (Hub -> origin)
	bytes:            int, // window
}

app_stream_id_valid :: proc(id: string) -> bool {
	if len(id) < 1 || len(id) > APP_STREAM_ID_MAX_BYTES do return false
	for c in transmute([]byte)id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') do return false
	}
	return true
}

// app_stream_reason_valid: a short code of [a-z_].
app_stream_reason_valid :: proc(reason: string) -> bool {
	if len(reason) < 1 || len(reason) > 64 do return false
	for c in transmute([]byte)reason do if !(c >= 'a' && c <= 'z' || c == '_') do return false
	return true
}

// app_stream_control_type reports whether a frame type names an app stream control frame.
app_stream_control_type :: proc(type: string) -> bool {
	switch type {
	case APP_STREAM_OPEN_FRAME, APP_STREAM_CONNECT_FRAME, APP_STREAM_OPENED_FRAME, APP_STREAM_WINDOW_FRAME, APP_STREAM_EOF_FRAME, APP_STREAM_CLOSE_FRAME:
		return true
	}
	return false
}

// app_stream_control_decode parses and validates a control frame. Strings are in `allocator`.
// A raw NUL is refused before parsing: the pinned JSON tokenizer treats it as the end of input.
app_stream_control_decode :: proc(text: string, allocator := context.temp_allocator) -> (frame: App_Stream_Control_Wire, ok: bool) {
	if len(text) > APP_STREAM_MAX_CONTROL_BYTES || strings.index_byte(text, 0) >= 0 do return {}, false
	if json.unmarshal_string(text, &frame, .JSON, allocator) != nil do return {}, false
	if !app_stream_control_type(frame.type) || !app_stream_id_valid(frame.stream_id) do return {}, false
	switch frame.type {
	case APP_STREAM_OPEN_FRAME:
		if !app_stream_name_valid(frame.run_id) || !app_stream_name_valid(frame.service) || frame.generation < 1 do return {}, false
	case APP_STREAM_CONNECT_FRAME:
		if !app_stream_name_valid(frame.run_id) || !app_stream_name_valid(frame.service) || frame.generation < 1 || frame.window < APP_STREAM_MIN_WINDOW_BYTES || frame.window > APP_STREAM_WINDOW_BYTES do return {}, false
	case APP_STREAM_OPENED_FRAME:
		if frame.window != 0 && (frame.window < APP_STREAM_MIN_WINDOW_BYTES || frame.window > APP_STREAM_WINDOW_BYTES) do return {}, false
	case APP_STREAM_WINDOW_FRAME:
		if frame.bytes < 1 || frame.bytes > APP_STREAM_WINDOW_BYTES do return {}, false
	case APP_STREAM_CLOSE_FRAME:
		if !app_stream_reason_valid(frame.reason) do return {}, false
	}
	return frame, true
}

// app_stream_name_valid: run ids and service (process) names, [A-Za-z0-9_-], at most 128 bytes.
app_stream_name_valid :: proc(name: string) -> bool {
	if len(name) < 1 || len(name) > 128 do return false
	for c in transmute([]byte)name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') do return false
	}
	return true
}

// app_stream_control_encode writes a control frame with json.marshal; unused members are left out
// (zero numbers too: omitempty on a plain int still writes 0, so they go out as Maybe).
app_stream_control_encode :: proc(frame: App_Stream_Control_Wire, allocator := context.allocator) -> string {
	Out :: struct {
		type:       string    `json:"type"`,
		stream_id:  string    `json:"stream_id"`,
		run_id:     string    `json:"run_id,omitempty"`,
		service:    string    `json:"service,omitempty"`,
		reason:     string    `json:"reason,omitempty"`,
		generation: Maybe(i64) `json:"generation,omitempty"`,
		window:     Maybe(int) `json:"window,omitempty"`,
		bytes:      Maybe(int) `json:"bytes,omitempty"`,
	}
	out := Out{type = frame.type, stream_id = frame.stream_id, run_id = frame.run_id, service = frame.service, reason = frame.reason}
	if frame.generation != 0 do out.generation = frame.generation
	if frame.window != 0 do out.window = frame.window
	if frame.bytes != 0 do out.bytes = frame.bytes
	data, err := json.marshal(out, {spec = .JSON}, allocator)
	if err != nil do return ""
	return string(data)
}

// app_stream_data_encode builds a data frame. Nil for an invalid id or an empty or oversized payload.
app_stream_data_encode :: proc(stream_id: string, payload: []byte, allocator := context.allocator) -> []byte {
	if !app_stream_id_valid(stream_id) || len(payload) < 1 || len(payload) > APP_STREAM_MAX_DATA_BYTES do return nil
	return pty_wire_encode_session_frame(APP_STREAM_WIRE_KIND_DATA, 0, stream_id, payload, allocator)
}

// app_stream_data_decode parses a data frame; id and payload BORROW from `frame`.
app_stream_data_decode :: proc(frame: []byte) -> (stream_id: string, payload: []byte, ok: bool) {
	kind, flags, id, body, valid := pty_wire_decode_session_frame(frame)
	if !valid || kind != APP_STREAM_WIRE_KIND_DATA || flags != 0 || !app_stream_id_valid(id) || len(body) < 1 || len(body) > APP_STREAM_MAX_DATA_BYTES do return "", nil, false
	return id, body, true
}
