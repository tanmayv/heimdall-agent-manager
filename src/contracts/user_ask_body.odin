package contracts

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// The optional body of a user_ask: short Markdown with at most one Mermaid
// diagram. It is checked the way the UI renders it (markdownRender.ts) and
// stricter where Markdown is ambiguous: anything that could become a second
// diagram is refused.
USER_ASK_BODY_MAX :: 800          // characters outside the diagram
USER_ASK_BODY_DIAGRAM_MAX :: 1000 // characters of the fenced block, its fence lines included

// user_ask_body_normalize is the stored form: LF line ends and no outer blank
// lines. The renderer reads `\n` as a line break in text without a real one, so
// it is one here too, or a one-line body could hide a diagram from the checks.
user_ask_body_normalize :: proc(raw: string) -> string {
	context.allocator = context.temp_allocator
	text := raw
	for pair in ([?][2]string{{"\r\n", "\n"}, {"\r", "\n"}}) do text, _ = strings.replace_all(text, pair[0], pair[1])
	text = strings.trim_right_space(strings.trim_left(text, "\n"))
	if !strings.contains(text, "\n") {
		text, _ = strings.replace_all(text, `\n`, "\n")
		text = strings.trim_right_space(strings.trim_left(text, "\n"))
	}
	return text
}

@(private)
user_ask_body_error :: proc(body: string) -> string {
	if strings.trim_space(body) == "" || !utf8.valid_string(body) do return "user_ask body must be nonempty UTF-8 Markdown"
	// Markup can split an ID or a token that the card then shows whole.
	plain := ask_body_plain(body)
	for text in ([?]string{body, plain, ask_body_unmarked(body)}) {
		if strings.contains(text, "vault:") do return "user_ask body contains a sealed vault token"
		if token := user_ask_offending_token(text); token != "" {
			return fmt.tprintf("user_ask body contains a Hub ID or commit hash: %q", token)
		}
	}
	for r in body {
		if r == '\n' || r == '\t' do continue
		// Bidi overrides and isolates could reorder the text beside Approve.
		bidi := (r >= 0x202a && r <= 0x202e) || (r >= 0x2066 && r <= 0x2069)
		if r < 32 || (r >= 0x7f && r <= 0x9f) || r == 0x2028 || r == 0x2029 || r == 0xfeff || bidi {
			return fmt.tprintf("user_ask body contains the control character U+%04X", int(r))
		}
	}
	diagram, why := ask_body_diagram(body)
	if why != "" do return why
	size := utf8.rune_count_in_string(diagram)
	if size > USER_ASK_BODY_DIAGRAM_MAX {
		return fmt.tprintf("user_ask body diagram is %d characters; the limit is %d, its fence lines included", size, USER_ASK_BODY_DIAGRAM_MAX)
	}
	if text := utf8.rune_count_in_string(body) - size; text > USER_ASK_BODY_MAX {
		return fmt.tprintf("user_ask body text is %d characters; the limit is %d, the diagram not counted", text, USER_ASK_BODY_MAX)
	}
	return ""
}

// ask_body_diagram returns the one Mermaid block, fence lines included, or ""
// when there is none.
@(private = "file")
ask_body_diagram :: proc(body: string) -> (diagram, why: string) {
	start := -1        // offset of the open diagram
	fence: byte        // character of the open top-level fence; 0 = none
	fence_len := 0
	found := false
	offset := 0
	rest := body
	for line in strings.split_lines_iterator(&rest) {
		at := offset
		offset += len(line) + 1
		if fence != 0 && ask_fence_closes(line, fence, fence_len) {
			fence = 0
			if start >= 0 {
				diagram = body[start:at + len(line)]
				start = -1
			}
			continue
		}
		mermaid, indent, char, run := ask_mermaid_fence(line)
		if mermaid {
			if found do return "", "user_ask body has more than one mermaid diagram; use at most one"
			if fence != 0 || indent > 3 do return "", "user_ask body: the mermaid fence must start its own line, outside lists, quotes and other code"
			found, start = true, at
			fence, fence_len = char, run
			continue
		}
		if fence == 0 do fence, fence_len = ask_fence_opens(line)
	}
	if start >= 0 do return "", "user_ask body: the mermaid fence is not closed"
	return diagram, ""
}

@(private = "file")
ask_fence_run :: proc(text: string) -> (char: byte, n: int) {
	if len(text) < 3 || (text[0] != '`' && text[0] != '~') do return 0, 0
	for n < len(text) && text[n] == text[0] do n += 1
	return text[0] if n >= 3 else 0, n
}

// Whitespace as the renderer's \s matches it.
@(private = "file")
ask_body_space :: proc(r: rune) -> bool {
	switch r {
	case ' ', '\t', '\v', '\f', 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x202f, 0x205f, 0x3000: return true
	}
	return false
}

@(private = "file")
ask_body_trim_left :: proc(text: string) -> string { return strings.trim_left_proc(text, ask_body_space) }

@(private = "file")
ask_body_indent_ok :: proc(line, trimmed: string) -> bool {
	return utf8.rune_count_in_string(line[:len(line) - len(trimmed)]) <= 3
}

@(private = "file")
ask_fence_opens :: proc(line: string) -> (byte, int) {
	text := ask_body_trim_left(line)
	char, n := ask_fence_run(text)
	if char == 0 || !ask_body_indent_ok(line, text) || strings.contains(text[n:], "`") do return 0, 0
	return char, n
}

@(private = "file")
ask_fence_closes :: proc(line: string, char: byte, n: int) -> bool {
	text := ask_body_trim_left(line)
	c, run := ask_fence_run(text)
	return c == char && run >= n && ask_body_indent_ok(line, text) && ask_body_trim_left(text[run:]) == ""
}

// ask_mermaid_fence: the line could open a Mermaid block somewhere. indent is
// the number of characters before the fence; more than three, or any text, means
// it is nested.
@(private = "file")
ask_mermaid_fence :: proc(line: string) -> (found: bool, indent: int, char: byte, run: int) {
	for i := 0; i < len(line); {
		c, n := ask_fence_run(line[i:])
		if c == 0 { i += max(n, 1); continue }
		info := ask_body_trim_left(line[i + n:])
		word := info
		if end := strings.index_proc(info, ask_body_space); end >= 0 do word = info[:end]
		lower := strings.to_lower(word, context.temp_allocator)
		named := false
		// The renderer also accepts this misspelling.
		for name in ([?]string{"mermaid", "mermedai"}) do if strings.contains(lower, name) do named = true
		if named && !(c == '`' && strings.contains(info, "`")) {
			lead := line[:i]
			if strings.trim(lead, " ") != "" do return true, 99, c, n
			return true, len(lead), c, n
		}
		i += n
	}
	return
}

// ask_body_plain drops the markup that can split a word the reader sees whole:
// escapes, emphasis, code marks, invisible characters and an encoded underscore.
@(private = "file")
ask_body_plain :: proc(body: string) -> string {
	context.allocator = context.temp_allocator
	text := body
	for entity in ([?]string{"&#95;", "&#x5f;", "&#x5F;", "&lowbar;", "&UnderBar;", "#95;"}) do text, _ = strings.replace_all(text, entity, "_")
	b := strings.builder_make()
	for r in text {
		switch r {
		case '\\', '*', '~', '`':
		case 0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x180b ..= 0x180f, 0x200b ..= 0x200f, 0x2060 ..= 0x2069, 0xfe00 ..= 0xfe0f, 0xe0000 ..= 0xe0fff:
		case: strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// ask_body_unmarked also drops link syntax, keeping the label, and underscores
// that are not inside a word: they can be emphasis marks between two halves of
// one word. Plain text keeps them, because an ID can end in one half.
@(private = "file")
ask_body_unmarked :: proc(body: string) -> string {
	context.allocator = context.temp_allocator
	word :: proc(c: byte) -> bool { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }
	// Underscores first: the bracket still marks where a label begins.
	words := strings.builder_make()
	for i := 0; i < len(body); {
		end := i
		for end < len(body) && body[end] == '_' do end += 1
		if end == i {
			strings.write_byte(&words, body[i])
			i += 1
			continue
		}
		if i > 0 && end < len(body) && word(body[i - 1]) && word(body[end]) do strings.write_string(&words, body[i:end])
		i = end
	}
	text := strings.to_string(words)
	b := strings.builder_make()
	for i := 0; i < len(text); {
		// [label](target): only a real link, so diagram labels stay apart.
		if label, size := ask_body_link(text[i:]); size > 0 {
			strings.write_string(&b, label)
			i += size
			continue
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return ask_body_plain(strings.to_string(b))
}

// The link at the start of text, as the renderer matches it; size 0 when none.
@(private = "file")
ask_body_link :: proc(text: string) -> (label: string, size: int) {
	if !strings.has_prefix(text, "[") do return "", 0
	close := strings.index_any(text, "]\n")
	if close < 2 || text[close] != ']' do return "", 0
	rest := text[close + 1:]
	if !strings.has_prefix(rest, "(") do return "", 0
	depth := 0
	for i := 0; i < len(rest); i += 1 {
		switch rest[i] {
		case ' ', '\t', '\n': return "", 0
		case '(': depth += 1
		case ')':
			depth -= 1
			if depth == 0 do return text[1:close], close + 1 + i + 1
		}
	}
	return "", 0
}
