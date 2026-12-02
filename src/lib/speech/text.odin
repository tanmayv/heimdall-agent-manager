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
	fence: byte,
	fence_len, fence_quote_depth, list_count: int,
	omitted: bool,
}

filter_lines :: proc(state: ^Speakable_Filter, text: string, source: Speakable_Source = .Assistant) -> string {
	if source != .Assistant do return ""
	out := strings.builder_make(context.temp_allocator)
	rest := text
	for line in strings.split_iterator(&rest, "\n") {
		s := strings.trim_space(line)
		quote_depth := 0
		for len(s) > 0 && s[0] == '>' {
			quote_depth += 1
			s = strings.trim_space(s[1:])
		}
		// A fence is scoped to its quote. Nested quote markers must not
		// masquerade as the closing fence of an outer code block.
		if state.fence != 0 && quote_depth < state.fence_quote_depth do state.fence = 0
		if len(s) >= 3 && (s[0] == '`' || s[0] == '~') {
			n := marker_count(s, s[0])
			if n >= 3 {
				if state.fence == 0 {
					state.fence, state.fence_len, state.fence_quote_depth = s[0], n, quote_depth
					state.omitted = true
				} else if quote_depth == state.fence_quote_depth && state.fence == s[0] && n >= state.fence_len && strings.trim_space(s[n:]) == "" {
					state.fence = 0
				}
				continue
			}
		}
		if state.fence != 0 do continue
		if strings.has_prefix(line, "    ") || strings.has_prefix(line, "\t") {
			state.omitted = true
			continue
		}
		if s == "" do continue
		if body, list := list_item(s); list {
			state.list_count += 1
			if state.list_count > 3 {
				state.omitted = true
				continue
			}
			s = body
		} else {
			state.list_count = 0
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
list_item :: proc(line: string) -> (string, bool) {
	if len(line) > 2 && (line[0] == '-' || line[0] == '*' || line[0] == '+') && line[1] == ' ' do return strings.trim_space(line[2:]), true
	n := 0
	for n < len(line) && line[n] >= '0' && line[n] <= '9' do n += 1
	if n > 0 && n+1 < len(line) && (line[n] == '.' || line[n] == ')') && line[n+1] == ' ' do return strings.trim_space(line[n+2:]), true
	return line, false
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
