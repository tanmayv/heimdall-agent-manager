package main

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

STREAM_INPUT_PENDING :: 2 * contracts.STREAM_MAX_INPUT_EVENTS
Stream_Input_Queue :: struct {
	events: [STREAM_INPUT_PENDING]contracts.Stream_Input_Event,
	count: int,
}

stream_input_is_move :: proc(event: contracts.Stream_Input_Event) -> bool {
	p, ok := event.(contracts.Stream_Input_Pointer)
	return ok && p.action == "move"
}

// Consecutive moves replace each other even across wire batches. A press,
// release, wheel or key event is an ordering barrier. Reject overload as a
// whole batch so a batch containing both press and release is never split.
stream_input_enqueue :: proc(q: ^Stream_Input_Queue, events: []contracts.Stream_Input_Event) {
	size := q.count
	prev_move := size > 0 && stream_input_is_move(q.events[size - 1])
	for e in events {
		move := stream_input_is_move(e)
		if !move || !prev_move do size += 1
		prev_move = move
	}
	if size > len(q.events) do return
	for e in events {
		if q.count > 0 && stream_input_is_move(q.events[q.count - 1]) && stream_input_is_move(e) {
			stream_input_release(q.events[q.count - 1])
			q.count -= 1
		}
		allocator := runtime.heap_allocator()
		switch v in e {
		case contracts.Stream_Input_Pointer:
			q.events[q.count] = contracts.Stream_Input_Pointer{strings.clone(v.action, allocator), v.button, v.x, v.y, v.buttons}
		case contracts.Stream_Input_Wheel:
			q.events[q.count] = v
		case contracts.Stream_Input_Key:
			q.events[q.count] = contracts.Stream_Input_Key{strings.clone(v.action, allocator), strings.clone(v.key, allocator), strings.clone(v.code, allocator), v.modifiers}
		case contracts.Stream_Input_Text:
			q.events[q.count] = contracts.Stream_Input_Text{strings.clone(v.text, allocator)}
		}
		q.count += 1
	}
}

stream_input_release :: proc(event: contracts.Stream_Input_Event) {
	allocator := runtime.heap_allocator()
	switch e in event {
	case contracts.Stream_Input_Pointer: delete(e.action, allocator)
	case contracts.Stream_Input_Wheel:
	case contracts.Stream_Input_Key:
		delete(e.action, allocator)
		delete(e.key, allocator)
		delete(e.code, allocator)
	case contracts.Stream_Input_Text: delete(e.text, allocator)
	}
}

stream_input_clear :: proc(q: ^Stream_Input_Queue) {
	for e in q.events[:q.count] do stream_input_release(e)
	q^ = {}
}

Stream_Input_Frame :: struct {
	width, height, top, scale, scroll_x, scroll_y: f64,
	valid: bool,
}

// Maps normalized coordinates on a surface (width x height device pixels,
// top offset, page scale) to the main-frame viewport CSS coordinates CDP
// expects. The document scroll origin
// is deliberately not added: Chromium applies scroll when it hit-tests.
stream_input_viewport :: proc(f: Stream_Input_Frame, x, y: f64) -> (f64, f64, bool) {
	if !f.valid do return 0, 0, false
	return x * f.width / f.scale, max(0, y * f.height - f.top) / f.scale, true
}

// Sends one input event as CDP request id on session. frame maps normalized
// coordinates to viewport CSS pixels; held tracks pressed mouse buttons.
// sent is false when the event was skipped (no usable frame); ok is false on
// transport failure. Used by browser sessions (browser_session.odin).
stream_cdp_input_command :: proc(conn: ^httpc.WebSocket, id: int, session: string, frame: Stream_Input_Frame, held: ^int,
	event: contracts.Stream_Input_Event) -> (sent, ok: bool) {
	switch e in event {
	case contracts.Stream_Input_Pointer:
		x, y, mapped := stream_input_viewport(frame, e.x, e.y)
		if !mapped do return false, true
		buttons := [?]string{"left", "middle", "right", "back", "forward"}
		masks := [?]int{1, 4, 2, 8, 16}
		button, kind, clicks := "none", "mouseMoved", 0
		if e.action == "down" {
			button, kind, clicks = buttons[e.button], "mousePressed", 1
			held^ |= masks[e.button]
		} else if e.action == "up" {
			button, kind, clicks = buttons[e.button], "mouseReleased", 1
			held^ &~= masks[e.button]
		}
		if pressed, supplied := e.buttons.?; supplied do held^ = pressed
		ok = stream_cdp_command(conn, id, session, "Input.dispatchMouseEvent",
			struct {type: string, x, y: f64, button: string, buttons, clickCount: int}{
				kind, x, y, button, held^, clicks})
		return ok, ok
	case contracts.Stream_Input_Wheel:
		x, y, mapped := stream_input_viewport(frame, e.x, e.y)
		if !mapped do return false, true
		ok = stream_cdp_command(conn, id, session, "Input.dispatchMouseEvent",
			struct {type: string, x, y, deltaX, deltaY: f64}{"mouseWheel", x, y, e.dx, e.dy})
		return ok, ok
	case contracts.Stream_Input_Key:
		kind, text := "keyUp", ""
		if e.action == "down" {
			kind = "rawKeyDown"
			// Text commits from IME use insertText. Ordinary printable
			// keydowns carry their character unless used as a shortcut.
			ch, width := utf8.decode_rune_in_string(e.key)
			if e.modifiers & 7 == 0 && width == len(e.key) && ch >= 32 && ch != 127 {
				kind, text = "keyDown", e.key
			}
			if e.key == "Enter" && e.modifiers & 7 == 0 do kind, text = "keyDown", "\r"
		}
		ok = stream_cdp_command(conn, id, session, "Input.dispatchKeyEvent",
			struct {type, key, code, text: string, modifiers, windowsVirtualKeyCode: int}{
				kind, e.key, e.code, text, e.modifiers, stream_input_virtual_key(e.key, e.code)})
		return ok, ok
	case contracts.Stream_Input_Text:
		ok = stream_cdp_command(conn, id, session, "Input.insertText", struct {text: string}{e.text})
		return ok, ok
	}
	return false, true
}

stream_input_virtual_key :: proc(key, code: string) -> int {
	if len(code) == 4 && strings.has_prefix(code, "Key") && code[3] >= 'A' && code[3] <= 'Z' do return int(code[3])
	if len(code) == 6 && strings.has_prefix(code, "Digit") && code[5] >= '0' && code[5] <= '9' do return int(code[5])
	switch key {
	case "Backspace": return 8
	case "Tab": return 9
	case "Enter": return 13
	case "Shift": return 16
	case "Control": return 17
	case "Alt": return 18
	case "Escape": return 27
	case " ": return 32
	case "PageUp": return 33
	case "PageDown": return 34
	case "End": return 35
	case "Home": return 36
	case "ArrowLeft": return 37
	case "ArrowUp": return 38
	case "ArrowRight": return 39
	case "ArrowDown": return 40
	case "Delete": return 46
	}
	return 0
}
