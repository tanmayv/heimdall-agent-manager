package speech

import "core:strings"
import "core:time"

NOTE_CHAR_LIMIT :: 1200
DETAILS_TAIL :: "the details are in Heimdall"
GROUP_CHAR_LIMIT :: 300
GROUP_WAIT :: 120 * time.Millisecond

char_count :: proc(text: string) -> int {
	n := 0
	for _ in text do n += 1
	return n
}

@(private)
char_prefix :: proc(text: string, n: int) -> string {
	count := n
	for _, i in text {
		if count == 0 do return text[:i]
		count -= 1
	}
	return text
}

// The caller supplies assistant prose only. Tool events are explicitly
// excluded, even if their text happens to look like an assistant reply.
Speakable_Source :: enum { Assistant, Tool }

// State spans assistant text batches so an opening fence in one batch cannot
// expose code in a subsequent batch. Pass complete Markdown lines; a final
// unterminated line is allowed at end of turn.
Speakable_Filter :: struct {
	// A zero-width prefix is a quote. A positive width is the number
	// of indentation columns a continuation owes to that list item.
	containers: [32]int,
	container_count: int,
	fence: byte,
	fence_len, list_count: int,
	omitted: bool,
}

filter_lines :: proc(state: ^Speakable_Filter, text: string, source: Speakable_Source = .Assistant) -> string {
	if source != .Assistant do return ""
	out := strings.builder_make(context.temp_allocator)
	rest := text
	for line in strings.split_iterator(&rest, "\n") {
		body := line
		matched := 0
		in_list := false
		for width in state.containers[:state.container_count] {
			rest: string
			ok: bool
			if width == 0 {
				rest, ok = quote_prefix(body)
			} else {
				rest, ok = remove_indent(body, width)
				// A blank line needs no list padding. An enclosing quote
				// is still checked in order, including any nested quote.
				if !ok && strings.trim_space(body) == "" do rest, ok = "", true
				in_list = in_list || ok
			}
			if !ok do break
			body = rest
			matched += 1
		}
		if matched != state.container_count {
			state.container_count = matched
			state.fence = 0 // this line left the fence's opening container
		}

		new_item := false
		if state.fence == 0 {
			for {
				rest, quoted := quote_prefix(body)
				width := 0
				if !quoted {
					rest, width = list_prefix(body)
					if width == 0 do break
				}
				if state.container_count == len(state.containers) {
					state.omitted = true
					body = ""
					break
				}
				state.containers[state.container_count] = width
				state.container_count += 1
				body = rest
				if width > 0 do in_list, new_item = true, true
			}
		}
		if new_item {
			state.list_count += 1
		} else if !in_list && strings.trim_space(body) != "" {
			state.list_count = 0
		}

		_, indent := markdown_indent(body)
		s := strings.trim_space(body)
		if indent < 4 && len(s) >= 3 && (s[0] == '`' || s[0] == '~') {
			n := marker_count(s, s[0])
			if n >= 3 {
				if state.fence != 0 {
					if state.fence == s[0] && n >= state.fence_len && strings.trim_space(s[n:]) == "" {
						state.fence = 0
					}
					continue
				}
				// CommonMark forbids backticks in a backtick fence's info
				// string. Leave candidates like ```sample``` to inline handling.
				if s[0] == '~' || strings.index_byte(s[n:], '`') < 0 {
					state.fence, state.fence_len = s[0], n
					state.omitted = true
					continue
				}
			}
		}
		if state.fence != 0 || s == "" do continue
		if indent >= 4 || in_list && state.list_count > 3 {
			state.omitted = true
			continue
		}
		s = strings.trim_space(strings.trim_left(s, "#"))
		if strings.has_prefix(s, "|") {
			state.omitted = true
			continue
		}
		if s == "" do continue
		if len(out.buf) > 0 do strings.write_byte(&out, ' ')
		for i := 0; i < len(s); {
			switch s[i] {
			case '`':
				n := marker_count(s[i:], '`')
				end := i+n
				for end < len(s) {
					if s[end] == '`' {
						ticks := marker_count(s[end:], '`')
						if ticks == n do break
						end += ticks
					} else {
						end += 1
					}
				}
				if end < len(s) || n >= 2 {
					state.omitted = true
					i = min(end+n, len(s))
					continue
				}
			case '*', '_':
				// Common Markdown emphasis.
				i += 1
				continue
			case '[':
				close := strings.index(s[i:], "](")
				if close > 0 {
					start := i+close+2
					if end := strings.index_byte(s[start:], ')'); end >= 0 {
						strings.write_string(&out, s[i+1:i+close])
						i = start+end+1
						continue
					}
				}
			}
			strings.write_byte(&out, s[i])
			i += 1
		}
	}
	return strings.trim_space(strings.to_string(out))
}

speakable :: proc(text: string, source: Speakable_Source = .Assistant, note := false) -> string {
	state: Speakable_Filter
	result := filter_lines(&state, text, source)
	if !note do return result
	if !state.omitted && char_count(result) <= NOTE_CHAR_LIMIT do return result
	if result == "" do return DETAILS_TAIL
	head := strings.trim_space(char_prefix(result, NOTE_CHAR_LIMIT - char_count(DETAILS_TAIL) - 2))
	if head == "" do return DETAILS_TAIL
	sep := ". "
	if last := head[len(head)-1]; last == '.' || last == '!' || last == '?' || strings.has_suffix(head, "।") || strings.has_suffix(head, "॥") do sep = " "
	return strings.concatenate({head, sep, DETAILS_TAIL}, context.temp_allocator)
}

@(private)
marker_count :: proc(s: string, marker: byte) -> int {
	n := 0
	for n < len(s) && s[n] == marker do n += 1
	return n
}

@(private)
markdown_indent :: proc(line: string, start_column := 0) -> (bytes, columns: int) {
	for bytes < len(line) {
		switch line[bytes] {
		case ' ': columns += 1
		case '\t': columns += 4 - (start_column + columns)%4
		case: return
		}
		bytes += 1
	}
	return
}

@(private)
remove_indent :: proc(line: string, width: int, start_column := 0) -> (string, bool) {
	i, columns := 0, 0
	for columns < width && i < len(line) {
		switch line[i] {
		case ' ': columns += 1
		case '\t': columns += 4 - (start_column + columns)%4
		case: return line, false
		}
		i += 1
	}
	if columns < width do return line, false
	if columns == width do return line[i:], true
	padding := strings.repeat(" ", columns-width, context.temp_allocator)
	return strings.concatenate({padding, line[i:]}, context.temp_allocator), true
}

@(private)
quote_prefix :: proc(line: string) -> (string, bool) {
	i, indent := markdown_indent(line)
	if indent >= 4 || i == len(line) || line[i] != '>' do return line, false
	body := line[i+1:]
	// The quote owns only one optional padding column, not every space
	// before the text. Four remaining columns still make a code block.
	if rest, ok := remove_indent(body, 1, indent+1); ok do return rest, true
	return body, true
}

@(private)
list_prefix :: proc(line: string) -> (string, int) {
	i, indent := markdown_indent(line)
	if indent >= 4 || i == len(line) do return line, 0
	start := i
	switch line[i] {
	case '-', '*', '+': i += 1
	case:
		for i < len(line) && line[i] >= '0' && line[i] <= '9' do i += 1
		if i == start || i-start > 9 || i == len(line) || (line[i] != '.' && line[i] != ')') do return line, 0
		i += 1
	}
	marker_end := indent + i-start
	if i == len(line) do return "", marker_end+1
	_, padding := markdown_indent(line[i:], marker_end)
	if padding == 0 do return line, 0
	if padding > 4 do padding = 1
	body, _ := remove_indent(line[i:], padding, marker_end)
	return body, marker_end+padding
}

// Extract complete sentences, leaving a trailing incomplete sentence unless
// final. The inputs are already speakable and contain no Markdown syntax.
next_sentence :: proc(text: string, final := false) -> (sentence, remaining: string) {
	for r, i in text {
		switch r {
		case '.', '!', '?', '।', '॥':
			n := 3 if r == '।' || r == '॥' else 1
			j := i+n
			// A trailing dot after a digit might be the start of a decimal
			// when the next model delta arrives. Ordinary prose can play now.
			if r == '.' && j == len(text) && !final && i > 0 && text[i-1] >= '0' && text[i-1] <= '9' do continue
			if r == '.' && j < len(text) && text[j] != ' ' && text[j] != '\n' &&
				text[j] != '\t' && text[j] != '"' && text[j] != '\'' {
				continue
			}
			for j < len(text) && (text[j] == '"' || text[j] == '\'' || text[j] == '!' || text[j] == '?') do j += 1
			return strings.trim_space(text[:j]), strings.trim_space(text[j:])
		}
	}
	if final do return strings.trim_space(text), ""
	return "", text
}

// Short, word-bounded clips for read-aloud. Input is already filtered. Keep
// punctuation within sentences and don't split UTF-8 even for very long words.
playback_clip :: proc(text: string) -> (clip: string, consumed: int) {
	limit :: 120
	sentence, _ := next_sentence(text, true)
	if char_count(sentence) <= limit do return sentence, len(sentence)
	prefix := char_prefix(sentence, limit)
	cut := len(prefix)
	for i := cut-1; i >= 0; i -= 1 {
		if prefix[i] == ' ' || prefix[i] == '\t' {
			cut = i
			break
		}
	}
	return strings.trim_space(prefix[:cut]), cut
}

// A turn-local grouping state. Feed completed sentences in order, then call
// group_flush_due at group_deadline (or at the end of the turn). All strings
// are borrowed or allocated with the current temp allocator.
Grouper :: struct {
	first_sent: bool,
	pending: string,
	pending_since: time.Duration,
}

group_deadline :: proc(g: Grouper) -> (time.Duration, bool) {
	return g.pending_since + GROUP_WAIT, g.pending != ""
}

group_flush_due :: proc(g: ^Grouper, now: time.Duration, final := false) -> string {
	if g.pending == "" || (!final && now-g.pending_since < GROUP_WAIT) do return ""
	out := g.pending
	g.pending = ""
	return out
}

group_push :: proc(g: ^Grouper, sentence: string, now: time.Duration) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if due := group_flush_due(g, now); due != "" do append(&out, due)
	remaining := strings.trim_space(sentence)
	if remaining == "" do return out[:]
	if !g.first_sent {
		g.first_sent = true
		append(&out, remaining)
		return out[:]
	}
	for remaining != "" {
		part := char_prefix(remaining, GROUP_CHAR_LIMIT)
		remaining = strings.trim_space(remaining[len(part):])
		if g.pending != "" && char_count(g.pending) + 1 + char_count(part) > GROUP_CHAR_LIMIT {
			append(&out, group_flush_due(g, now, true))
		}
		if g.pending == "" {
			g.pending, g.pending_since = part, now
		} else {
			g.pending = strings.concatenate({g.pending, " ", part}, context.temp_allocator)
		}
		if char_count(g.pending) == GROUP_CHAR_LIMIT do append(&out, group_flush_due(g, now, true))
	}
	return out[:]
}
