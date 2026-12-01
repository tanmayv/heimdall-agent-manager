package app_manifest

import "core:mem"

// Input patterns.
//
// A pattern is a sequence of items, each with an optional quantifier. It must match the whole
// value. Items: a literal, an escape (\d \D \w \W, or a backslash before punctuation), '.', or a
// class such as [a-z0-9_-] or [^/]. Quantifiers: ? * + {n} {n,} {n,m}.
//
// This is a subset of JavaScript's syntax with the same meaning, so the browser form and this
// checker agree. Groups, alternation, anchors and lazy quantifiers are refused when the manifest
// is parsed. core:text/regex is not used: its tokenizer does not terminate on some malformed
// patterns and its syntax differs from the browser's. Matching takes items * length steps.

@(private)
Pattern_Item :: struct {
	ascii: [2]u64, // one bit per ASCII unit
	other: bool,   // also matches units past ASCII
	dot:   bool,   // '.' excludes U+2028 and U+2029
	min:   int,
	max:   int,    // -1 is unbounded
}

@(private)
Pattern :: struct {
	items: [PATTERN_MAX_ITEMS]Pattern_Item,
	count: int,
}

@(private)
pattern_add :: proc(item: ^Pattern_Item, low, high: byte) {
	for c in int(low) ..= int(high) do item.ascii[c / 64] |= 1 << uint(c % 64)
}

@(private)
pattern_invert :: proc(item: ^Pattern_Item) {
	item.ascii = {~item.ascii[0], ~item.ascii[1]}
	item.other = !item.other
}

// pattern_escape reads the character after a backslash. `single` is set when it is one literal.
@(private)
pattern_escape :: proc(item: ^Pattern_Item, ch: byte) -> (single: bool, ok: bool) {
	shorthand: Pattern_Item
	switch ch {
	case 'd', 'D':
		pattern_add(&shorthand, '0', '9')
	case 'w', 'W':
		pattern_add(&shorthand, '0', '9')
		pattern_add(&shorthand, 'A', 'Z')
		pattern_add(&shorthand, 'a', 'z')
		pattern_add(&shorthand, '_', '_')
	case '!' ..= '/', ':' ..= '@', '[' ..= '`', '{' ..= '~':
		pattern_add(item, ch, ch)
		return true, true
	case: return false, false
	}
	if ch == 'D' || ch == 'W' do pattern_invert(&shorthand)
	item.ascii[0] |= shorthand.ascii[0]
	item.ascii[1] |= shorthand.ascii[1]
	item.other = item.other || shorthand.other
	return false, true
}

@(private)
pattern_class :: proc(item: ^Pattern_Item, text: string, at: int) -> (next: int, ok: bool) {
	i := at
	negate := i < len(text) && text[i] == '^'
	if negate do i += 1
	first := true
	for ; i < len(text); first = false {
		if text[i] == ']' {
			if first do return 0, false
			if negate do pattern_invert(item)
			return i + 1, true
		}
		if text[i] == '[' do return 0, false
		low := text[i]
		single := true
		i += 1
		if low == '\\' {
			if i >= len(text) do return 0, false
			low = text[i]
			single = pattern_escape(item, low) or_return
			i += 1
		} else {
			pattern_add(item, low, low)
		}
		if i + 1 >= len(text) || text[i] != '-' || text[i + 1] == ']' do continue
		// A range: both ends must be single characters in order.
		high := text[i + 1]
		i += 2
		if high == '[' do return 0, false
		if high == '\\' {
			if i >= len(text) do return 0, false
			high = text[i]
			high_single := pattern_escape(item, high) or_return
			if !high_single do return 0, false
			i += 1
		}
		if !single || high < low do return 0, false
		pattern_add(item, low, high)
	}
	return 0, false
}

@(private)
pattern_quantifier :: proc(item: ^Pattern_Item, text: string, at: int) -> (next: int, ok: bool) {
	item.min, item.max = 1, 1
	if at >= len(text) do return at, true
	switch text[at] {
	case '?': item.min = 0
	case '*': item.min, item.max = 0, -1
	case '+': item.max = -1
	case '{':
		end := at + 1
		comma := -1
		for end < len(text) && text[end] != '}' {
			if text[end] == ',' && comma < 0 do comma = end
			end += 1
		}
		if end >= len(text) do return 0, false
		if comma < 0 {
			item.min = count_parse(text[at + 1:end], PATTERN_MAX_REPEAT) or_return
			item.max = item.min
		} else {
			item.min = count_parse(text[at + 1:comma], PATTERN_MAX_REPEAT) or_return
			item.max = -1
			if comma + 1 < end do item.max = count_parse(text[comma + 1:end], PATTERN_MAX_REPEAT) or_return
			if item.max >= 0 && item.max < item.min do return 0, false
		}
		return end + 1, true
	case: return at, true
	}
	return at + 1, true
}

@(private)
pattern_parse :: proc(text: string, out: ^Pattern) -> bool {
	out.count = 0
	if len(text) == 0 || len(text) > PATTERN_MAX_BYTES do return false
	// Printable ASCII only, checked up front: pattern_add indexes a 128-bit set.
	for i in 0 ..< len(text) do if text[i] < 0x20 || text[i] > 0x7e do return false
	for i := 0; i < len(text); {
		if out.count == PATTERN_MAX_ITEMS do return false
		item: Pattern_Item
		ch := text[i]
		i += 1
		switch ch {
		case '(', ')', '|', '^', '$', '?', '*', '+', '{', '}', ']': return false
		case '.':
			pattern_add(&item, '\n', '\n')
			pattern_add(&item, '\r', '\r')
			pattern_invert(&item)
			item.dot = true
		case '[': i = pattern_class(&item, text, i) or_return
		case '\\':
			if i >= len(text) do return false
			pattern_escape(&item, text[i]) or_return
			i += 1
		case: pattern_add(&item, ch, ch)
		}
		i = pattern_quantifier(&item, text, i) or_return
		out.items[out.count] = item
		out.count += 1
	}
	return true
}

@(private)
pattern_unit_matches :: proc(item: ^Pattern_Item, unit: u16) -> bool {
	if unit < 128 do return item.ascii[unit / 64] & (1 << uint(unit % 64)) != 0
	if item.dot && (unit == 0x2028 || unit == 0x2029) do return false
	return item.other
}

// pattern_matches reports whether the whole text matches. `ok` is false when working memory is
// not available; callers must treat that as a failure. The working copy is wiped.
@(private)
pattern_matches :: proc(pattern: ^Pattern, text: string, allocator: mem.Allocator) -> (matched: bool, ok: bool) {
	n := utf16_length(text)
	units, units_err := make([]u16, n, allocator)
	if units_err != nil do return false, false
	defer delete(units, allocator)
	defer mem.zero_slice(units)
	at := 0
	for r in text {
		if r > 0xffff {
			units[at] = u16(0xd800 + (r - 0x10000) >> 10)
			units[at + 1] = u16(0xdc00 + (r - 0x10000) & 0x3ff)
			at += 2
		} else {
			units[at] = u16(r)
			at += 1
		}
	}
	// reach[i]: the items so far can consume exactly the first i units. delta marks interval ends.
	reach, reach_err := make([]bool, n + 1, allocator)
	if reach_err != nil do return false, false
	defer delete(reach, allocator)
	delta, delta_err := make([]int, n + 2, allocator)
	if delta_err != nil do return false, false
	defer delete(delta, allocator)
	run, run_err := make([]int, n + 1, allocator)
	if run_err != nil do return false, false
	defer delete(run, allocator)

	reach[0] = true
	for &item in pattern.items[:pattern.count] {
		run[n] = 0
		for i := n - 1; i >= 0; i -= 1 do run[i] = run[i + 1] + 1 if pattern_unit_matches(&item, units[i]) else 0
		mem.zero_slice(delta)
		for i in 0 ..= n {
			if !reach[i] do continue
			most := run[i] if item.max < 0 else min(run[i], item.max)
			if most < item.min do continue
			delta[i + item.min] += 1
			delta[i + most + 1] -= 1
		}
		live := 0
		for i in 0 ..= n {
			live += delta[i]
			reach[i] = live > 0
		}
	}
	return reach[n], true
}
