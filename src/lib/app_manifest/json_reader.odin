package app_manifest

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// A strict RFC 8259 reader for manifests.
//
// core:encoding/json is not used because it treats a raw NUL as end of input, ignores integer
// overflow, and over-runs a buffer on invalid UTF-8 (see src/lib/jsonx/parse.odin). This reader
// keeps number lexemes as text, so no number is converted before its own range check, and keeps
// member order, so the first error reported for a document is always the same one.
//
// All memory comes from the parser's arena. Errors name keys, never values.

@(private)
Json_Kind :: enum {Null, Bool, Number, String, Array, Object}

@(private)
Json_Value :: struct {
	kind:    Json_Kind,
	boolean: bool,
	text:    string, // decoded string, number lexeme, or a list's source
	items:   [dynamic]Json_Value,
	members: [dynamic]Json_Member,
}

@(private)
Json_Member :: struct {
	key:   string,
	value: Json_Value,
}

// Parser carries the arena and the first error. Every step returns false once one is set.
@(private)
Parser :: struct {
	arena:  mem.Allocator,
	err:    Error,
	failed: bool,
	text:   string,
	pos:    int,
	values: int,
}

@(private)
fail :: proc(p: ^Parser, path: string, format: string, args: ..any) -> bool {
	if p.failed do return false
	p.failed = true
	p.err.path = path if path != "" else ROOT_PATH
	p.err.message = fmt.aprintf(format, ..args, allocator = p.arena)
	return false
}

@(private)
fail_memory :: proc(p: ^Parser) -> bool {
	if !p.failed do p.err = {ROOT_PATH, "out of memory"}
	p.failed = true
	return false
}

@(private)
make_list :: proc(p: ^Parser, $T: typeid, count: int) -> (list: []T, ok: bool) {
	if count == 0 do return nil, true
	err: mem.Allocator_Error
	list, err = make([]T, count, p.arena)
	if err != nil do return nil, fail_memory(p)
	return list, true
}

// path_key appends an object key. Only a short identifier is echoed, so an error can never
// carry control characters or unbounded text from the document.
@(private)
path_key :: proc(p: ^Parser, base, key: string) -> string {
	shown := key
	if len(key) == 0 || len(key) > NAME_MAX_BYTES do shown = "<invalid name>"
	for i in 0 ..< len(key) {
		switch key[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
		case: shown = "<invalid name>"
		}
	}
	if base == "" do return shown
	return fmt.aprintf("%s.%s", base, shown, allocator = p.arena)
}

@(private)
path_index :: proc(p: ^Parser, base: string, index: int) -> string {
	return fmt.aprintf("%s[%d]", base, index, allocator = p.arena)
}

@(private)
json_document :: proc(p: ^Parser) -> (root: Json_Value, ok: bool) {
	if len(p.text) > MANIFEST_MAX_BYTES do return {}, fail(p, "", "is larger than %d bytes", MANIFEST_MAX_BYTES)
	if strings.index_byte(p.text, 0) >= 0 do return {}, fail(p, "", "contains a NUL byte")
	if !utf8.valid_string(p.text) do return {}, fail(p, "", "is not valid UTF-8")
	json_space(p)
	root = json_value(p, "", 1) or_return
	json_space(p)
	if p.pos != len(p.text) do return {}, fail(p, "", "has text after the end of the JSON value")
	return root, true
}

@(private)
json_space :: proc(p: ^Parser) {
	for p.pos < len(p.text) {
		switch p.text[p.pos] {
		case ' ', '\t', '\n', '\r': p.pos += 1
		case: return
		}
	}
}

@(private)
json_peek :: proc(p: ^Parser) -> byte {
	return p.text[p.pos] if p.pos < len(p.text) else 0
}

@(private)
json_syntax :: proc(p: ^Parser, path, wanted: string) -> bool {
	if p.pos >= len(p.text) do return fail(p, path, "is not valid JSON: ends early, expected %s", wanted)
	return fail(p, path, "is not valid JSON: expected %s at byte %d", wanted, p.pos)
}

@(private)
json_value :: proc(p: ^Parser, path: string, depth: int) -> (value: Json_Value, ok: bool) {
	if depth > JSON_MAX_DEPTH do return {}, fail(p, path, "is nested more than %d levels deep", JSON_MAX_DEPTH)
	p.values += 1
	if p.values > JSON_MAX_VALUES do return {}, fail(p, path, "has more than %d values", JSON_MAX_VALUES)
	switch json_peek(p) {
	case '{': return json_object(p, path, depth)
	case '[':
		start := p.pos
		value = json_array(p, path, depth) or_return
		value.text = p.text[start:p.pos]
		return value, true
	case '"':
		value.kind = .String
		value.text = json_string(p, path) or_return
		return value, true
	case '-', '0' ..= '9':
		value.kind = .Number
		value.text = json_number(p, path) or_return
		return value, true
	case 't':
		json_word(p, path, "true") or_return
		return {kind = .Bool, boolean = true}, true
	case 'f':
		json_word(p, path, "false") or_return
		return {kind = .Bool}, true
	case 'n':
		json_word(p, path, "null") or_return
		return {kind = .Null}, true
	}
	return {}, json_syntax(p, path, "a value")
}

@(private)
json_word :: proc(p: ^Parser, path, word: string) -> bool {
	if !strings.has_prefix(p.text[p.pos:], word) do return json_syntax(p, path, "a value")
	p.pos += len(word)
	return true
}

@(private)
json_object :: proc(p: ^Parser, path: string, depth: int) -> (value: Json_Value, ok: bool) {
	value.kind = .Object
	value.members = make([dynamic]Json_Member, p.arena)
	p.pos += 1
	json_space(p)
	if json_peek(p) == '}' {
		p.pos += 1
		return value, true
	}
	for {
		json_space(p)
		if json_peek(p) != '"' do return {}, json_syntax(p, path, "a quoted field name")
		key := json_string(p, path) or_return
		child := path_key(p, path, key)
		if json_member(&value, key) != nil do return {}, fail(p, child, "is declared twice")
		json_space(p)
		if json_peek(p) != ':' do return {}, json_syntax(p, child, "':'")
		p.pos += 1
		json_space(p)
		element := json_value(p, child, depth + 1) or_return
		if _, err := append(&value.members, Json_Member{key, element}); err != nil do return {}, fail_memory(p)
		json_space(p)
		switch json_peek(p) {
		case ',': p.pos += 1
		case '}':
			p.pos += 1
			return value, true
		case: return {}, json_syntax(p, path, "',' or '}'")
		}
	}
}

@(private)
json_array :: proc(p: ^Parser, path: string, depth: int) -> (value: Json_Value, ok: bool) {
	value.kind = .Array
	value.items = make([dynamic]Json_Value, p.arena)
	p.pos += 1
	json_space(p)
	if json_peek(p) == ']' {
		p.pos += 1
		return value, true
	}
	for {
		json_space(p)
		element := json_value(p, path_index(p, path, len(value.items)), depth + 1) or_return
		if _, err := append(&value.items, element); err != nil do return {}, fail_memory(p)
		json_space(p)
		switch json_peek(p) {
		case ',': p.pos += 1
		case ']':
			p.pos += 1
			return value, true
		case: return {}, json_syntax(p, path, "',' or ']'")
		}
	}
}

@(private)
json_member :: proc(object: ^Json_Value, key: string) -> ^Json_Value {
	for &member in object.members do if member.key == key do return &member.value
	return nil
}

@(private)
json_number :: proc(p: ^Parser, path: string) -> (lexeme: string, ok: bool) {
	start := p.pos
	scan: for p.pos < len(p.text) {
		switch p.text[p.pos] {
		case '0' ..= '9', '+', '-', '.', 'e', 'E': p.pos += 1
		case: break scan
		}
	}
	lexeme = p.text[start:p.pos]
	if len(lexeme) > NUMBER_MAX_BYTES do return "", fail(p, path, "is a number of more than %d characters", NUMBER_MAX_BYTES)
	if !number_lexeme_valid(lexeme) do return "", fail(p, path, "is not a valid JSON number")
	return lexeme, true
}

@(private)
json_string :: proc(p: ^Parser, path: string) -> (text: string, ok: bool) {
	p.pos += 1 // opening quote
	start := p.pos
	end := start
	escaped := false
	for {
		if end >= len(p.text) do return "", fail(p, path, "is not valid JSON: a string is not closed")
		ch := p.text[end]
		if ch == '"' do break
		if ch < 0x20 do return "", fail(p, path, "contains a raw control character")
		if ch == '\\' {
			escaped = true
			end += 1
		}
		end += 1
	}
	raw := p.text[start:end]
	p.pos = end + 1
	// Decoding never grows text: the shortest escape for N output bytes is longer than N.
	buffer, err := make([]byte, len(raw), p.arena)
	if err != nil do return "", fail_memory(p)
	if !escaped {
		copy(buffer, raw)
		return string(buffer), true
	}
	n := 0
	for i := 0; i < len(raw); {
		if raw[i] != '\\' {
			buffer[n] = raw[i]
			n += 1
			i += 1
			continue
		}
		i += 1
		kind: byte = raw[i] if i < len(raw) else 0
		i += 1
		switch kind {
		case '"', '\\', '/': buffer[n] = kind; n += 1
		case 'b': buffer[n] = '\b'; n += 1
		case 'f': buffer[n] = '\f'; n += 1
		case 'n': buffer[n] = '\n'; n += 1
		case 'r': buffer[n] = '\r'; n += 1
		case 't': buffer[n] = '\t'; n += 1
		case 'u':
			unit, valid := json_hex4(raw, i)
			i += 4
			if valid && unit >= 0xD800 && unit < 0xDC00 {
				low, low_ok := json_hex4(raw, i + 2)
				valid = low_ok && raw[i] == '\\' && raw[i + 1] == 'u' && low >= 0xDC00 && low < 0xE000
				if valid do unit = 0x10000 + (unit - 0xD800) << 10 + (low - 0xDC00)
				i += 6
			} else if unit >= 0xDC00 && unit < 0xE000 {
				valid = false
			}
			if !valid do return "", fail(p, path, "has an invalid \\u escape")
			if unit == 0 do return "", fail(p, path, "contains a NUL character")
			encoded, width := utf8.encode_rune(rune(unit))
			copy(buffer[n:], encoded[:width])
			n += width
		case: return "", fail(p, path, "has an invalid escape")
		}
	}
	return string(buffer[:n]), true
}

@(private)
json_hex4 :: proc(text: string, at: int) -> (value: int, ok: bool) {
	if at + 4 > len(text) do return 0, false
	for i in at ..< at + 4 {
		digit: int
		switch ch := text[i]; ch {
		case '0' ..= '9': digit = int(ch - '0')
		case 'a' ..= 'f': digit = int(ch - 'a') + 10
		case 'A' ..= 'F': digit = int(ch - 'A') + 10
		case: return 0, false
		}
		value = value * 16 + digit
	}
	return value, true
}
