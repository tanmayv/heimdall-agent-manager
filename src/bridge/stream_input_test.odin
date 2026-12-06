package main

import "core:testing"
import contracts "odin_test:contracts"

@(test)
test_stream_input_coordinates_are_viewport_relative :: proc(t: ^testing.T) {
	f := Stream_Input_Frame{width = 1600, height = 840, top = 40, scale = 2, scroll_x = 100, scroll_y = 600, valid = true}
	x, y, ok := stream_input_viewport(f, 0.5, 0.5)
	testing.expect(t, ok)
	testing.expect_value(t, x, 400.0)
	testing.expect_value(t, y, 190.0)
	_, top, _ := stream_input_viewport(f, 0.5, 0.0)
	testing.expect_value(t, top, 0.0)
	_, _, missing := stream_input_viewport({}, 0.5, 0.5)
	testing.expect(t, !missing)
}

@(test)
test_stream_input_coalesces_moves_without_swallowing_drag_boundaries :: proc(t: ^testing.T) {
	q: Stream_Input_Queue
	defer stream_input_clear(&q)
	first: []contracts.Stream_Input_Event = {
		contracts.Stream_Input_Pointer{action = "down", x = 0.1},
		contracts.Stream_Input_Pointer{action = "move", button = -1, x = 0.2},
	}
	second: []contracts.Stream_Input_Event = {
		contracts.Stream_Input_Pointer{action = "move", button = -1, x = 0.3},
		contracts.Stream_Input_Pointer{action = "up", x = 0.3},
	}
	stream_input_enqueue(&q, first)
	stream_input_enqueue(&q, second)
	if !testing.expect_value(t, q.count, 3) do return
	testing.expect_value(t, q.events[0].(contracts.Stream_Input_Pointer).action, "down")
	testing.expect_value(t, q.events[1].(contracts.Stream_Input_Pointer).x, 0.3)
	testing.expect_value(t, q.events[2].(contracts.Stream_Input_Pointer).action, "up")
}
