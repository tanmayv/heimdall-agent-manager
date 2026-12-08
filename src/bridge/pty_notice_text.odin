package main

import "core:strings"
import "core:unicode/utf8"

// Hub-supplied text (sender names, task titles, nudge messages) is typed into
// an agent's terminal as one notice line. It must stay one line of plain text:
// no control characters (C0, DEL, C1: ESC/CSI sequences, Ctrl-C, ...), no line
// breaks of any kind, no bidi overrides that make the line read differently
// from what is typed, and a bounded length.

PTY_NOTICE_NAME_MAX :: 64
PTY_NOTICE_TITLE_MAX :: 120
PTY_NOTICE_LINE_MAX :: 400

// bridge_pty_notice_unsafe_rune reports runes that never reach a PTY notice.
bridge_pty_notice_unsafe_rune :: proc(r: rune) -> bool {
	switch r {
	case 0x00..=0x1f, 0x7f, 0x80..=0x9f: return true       // C0, DEL, C1
	case 0x2028, 0x2029: return true                        // line/paragraph separators (NEL is C1)
	case 0x200e, 0x200f, 0x061c: return true                // directional marks
	case 0x202a..=0x202e, 0x2066..=0x2069: return true      // bidi embeddings, overrides, isolates
	case 0xfeff, utf8.RUNE_ERROR: return true               // BOM / invalid UTF-8
	}
	return false
}

// bridge_pty_notice_text folds s to a single line: unsafe runes become a space,
// whitespace runs collapse to one space, ends are trimmed, and at most max_runes
// runes are kept (a cut ends with an ellipsis). Caller owns the result.
bridge_pty_notice_text :: proc(s: string, max_runes: int, allocator := context.allocator) -> string {
	b := strings.builder_make(0, min(len(s), max_runes * 4) + 4, allocator)
	n := 0
	pending_space := false
	cut := false
	for r in s {
		if bridge_pty_notice_unsafe_rune(r) || strings.is_space(r) {
			pending_space = n > 0
			continue
		}
		need := 2 if pending_space else 1
		if n + need > max_runes {
			cut = true
			break
		}
		if pending_space {
			strings.write_byte(&b, ' ')
			n += 1
			pending_space = false
		}
		strings.write_rune(&b, r)
		n += 1
	}
	if cut && max_runes > 0 {
		// Make room for the ellipsis within the cap; never end on a space.
		if n >= max_runes do strings.pop_rune(&b)
		for strings.builder_len(b) > 0 && strings.to_string(b)[strings.builder_len(b) - 1] == ' ' do strings.pop_byte(&b)
		strings.write_rune(&b, '…')
	}
	return strings.to_string(b)
}
