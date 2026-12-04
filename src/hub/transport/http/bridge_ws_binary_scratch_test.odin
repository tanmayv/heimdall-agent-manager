package http

import "base:runtime"
import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import "odin_test:lib/appstream"

// Drive the same text and binary dispatchers as bridge_ws_runtime_loop. Fake only
// authorization and the destination transport, so the re-encode and credit paths
// are real and the result does not depend on socket timing or RSS sampling.
@(test)
test_bridge_binary_dispatch_releases_relay_scratch :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	scope := runtime.default_temp_allocator_temp_begin()
	defer runtime.default_temp_allocator_temp_end(scope)

	Recorder :: struct {
		payload: []byte,
		expected_sid: string,
		sends, bad_sends: int,
		peak: uint,
		arena: ^runtime.Arena,
	}
	payload: [contracts.APP_STREAM_MAX_DATA_BYTES]byte
	for &b, i in payload do b = byte(i % 251)
	rec := Recorder{payload = payload[:], arena = scope.arena}
	relay: appstream.Relay
	appstream.relay_init(&relay, &rec,
		proc(_: rawptr, _, _, _: string, _: i64) -> (string, int, string, string) { return "target", 0, "test_owner", "" },
		proc(_: rawptr, _, _: string) -> bool { return true },
		proc(ctx: rawptr, bridge: string, frame: []byte) -> bool {
			r := (^Recorder)(ctx)
			sid, data, ok := contracts.app_stream_data_decode(frame)
			r.sends += 1
			if !ok || bridge != "target" || sid != r.expected_sid || string(data) != string(r.payload) {
				r.bad_sends += 1
			}
			r.peak = max(r.peak, bridge_binary_scratch_bytes(r.arena))
			return true
		},
	)
	defer delete(relay.ends)
	defer delete(relay.runs)
	defer appstream.relay_bridge_gone(&relay, "origin", 0)
	h := Bridge_Handlers{app_streams = &relay}
	chunks: [dynamic]Bridge_Chunk_Reassembly
	defer bridge_chunk_reassemblies_free(&chunks)
	dispatch_control :: proc(h: ^Bridge_Handlers, chunks: ^[dynamic]Bridge_Chunk_Reassembly, bridge: string, control: contracts.App_Stream_Control_Wire) -> bool {
		wire := contracts.app_stream_control_encode(control, context.allocator)
		return bridge_ws_process_frame(h, bridge, 0, 0, chunks, wire)
	}

	STREAMS :: 100
	ROUNDS :: 8
	for i in 1 ..= STREAMS {
		origin_buf, target_buf: [16]byte
		origin := fmt.bprintf(origin_buf[:], "o%d", i)
		target := fmt.bprintf(target_buf[:], "h%d", i)
		if !testing.expect(t, dispatch_control(&h, &chunks, "origin", {type = contracts.APP_STREAM_OPEN_FRAME, stream_id = origin, run_id = "run_one", service = "api", generation = 1})) do return
		if !testing.expect(t, dispatch_control(&h, &chunks, "target", {type = contracts.APP_STREAM_OPENED_FRAME, stream_id = target})) do return
	}
	testing.expect_value(t, appstream.relay_count(&relay), STREAMS)

	// Hold caller-owned scratch across dispatch. Resetting the entire arena
	// would incorrectly pass a leak-only check while destroying the caller's data.
	sentinel := make([]byte, 17, context.temp_allocator)
	sentinel[0] = 0x5a
	baseline := bridge_binary_scratch_bytes(scope.arena)
	after_frame_max := baseline
	for _ in 0 ..< ROUNDS {
		for i in 1 ..= STREAMS {
			origin_buf, target_buf: [16]byte
			origin := fmt.bprintf(origin_buf[:], "o%d", i)
			target := fmt.bprintf(target_buf[:], "h%d", i)
			rec.expected_sid = target
			wire := contracts.app_stream_data_encode(origin, payload[:], context.allocator)
			if !testing.expect(t, bridge_ws_process_binary_frame(&h, "origin", 0, string(wire))) do return
			after_frame_max = max(after_frame_max, bridge_binary_scratch_bytes(scope.arena))
			if !testing.expect(t, dispatch_control(&h, &chunks, "target", {type = contracts.APP_STREAM_WINDOW_FRAME, stream_id = target, bytes = len(payload)})) do return
		}
	}
	for i in 1 ..= STREAMS {
		buf: [16]byte
		sid := fmt.bprintf(buf[:], "o%d", i)
		if !testing.expect(t, dispatch_control(&h, &chunks, "origin", {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = sid, reason = "test_complete"})) do return
	}

	idle := bridge_binary_scratch_bytes(scope.arena)
	fmt.printfln("relay scratch bytes: baseline=%d peak_during_send=%d max_after_dispatch=%d idle_after_close=%d", baseline, rec.peak, after_frame_max, idle)
	testing.expect_value(t, rec.sends, STREAMS * ROUNDS)
	testing.expect_value(t, rec.bad_sends, 0)
	testing.expect_value(t, appstream.relay_count(&relay), 0)
	testing.expect_value(t, appstream.relay_run_usage(&relay, "run_one").reserved, 0)
	testing.expect_value(t, after_frame_max, baseline)
	testing.expect_value(t, idle, baseline)
	testing.expect_value(t, sentinel[0], byte(0x5a))
}

@(private = "file")
bridge_binary_scratch_bytes :: proc(arena: ^runtime.Arena) -> uint {
	used: uint
	for block := arena.curr_block; block != nil; block = block.prev do used += block.used
	return used
}
