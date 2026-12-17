package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// ── Span-preserving JSON (REQ-ART-P1/P3) ────────────────────────────────────
// `artifact patch` edits a JSON artifact with RFC 6902 operations WITHOUT
// re-serializing the document: every value keeps its byte span in the source, an
// operation splices only the bytes of the value it touches, and everything else
// (key order, indentation, number spelling) stays exactly as written. A
// round-trip through core:encoding/json would reorder keys (Object is a map) and
// reformat the whole file, turning a one-value edit into a full-file diff.
// The same parser reads ops files, so an op's "value" is inserted as the exact
// text the caller wrote.

JSPAN_MAX_DEPTH :: 512

Jspan_Kind :: enum { Null, Bool, Number, String, Array, Object }

Jspan_Member :: struct {
	key:       string, // decoded
	key_start: int,    // the opening quote
	key_end:   int,    // after the closing quote
	value:     ^Jspan,
}

Jspan :: struct {
	kind:    Jspan_Kind,
	start:   int, // first byte of the value
	end:     int, // one past its last byte
	members: [dynamic]Jspan_Member, // Object
	items:   [dynamic]^Jspan,       // Array
}

@(private = "file")
Jspan_Parser :: struct {
	src:   string,
	i:     int,
	depth: int,
	err:   string,
}

// jspan_parse parses a complete JSON text (one value, surrounding whitespace
// allowed). All nodes live on the temp allocator.
jspan_parse :: proc(src: string) -> (root: ^Jspan, err: string) {
	p := Jspan_Parser{src = src}
	jspan_ws(&p)
	root = jspan_value(&p)
	if p.err != "" do return nil, p.err
	jspan_ws(&p)
	if p.i != len(src) do return nil, jspan_err_at(&p, "unexpected trailing content")
	return root, ""
}

@(private = "file")
jspan_err_at :: proc(p: ^Jspan_Parser, what: string) -> string {
	line := 1 + strings.count(p.src[:min(p.i, len(p.src))], "\n")
	return fmt.tprintf("invalid JSON at line %d (byte %d): %s", line, p.i, what)
}

@(private = "file")
jspan_ws :: proc(p: ^Jspan_Parser) {
	for p.i < len(p.src) {
		switch p.src[p.i] {
		case ' ', '\t', '\n', '\r': p.i += 1
		case: return
		}
	}
}

@(private = "file")
jspan_value :: proc(p: ^Jspan_Parser) -> ^Jspan {
	if p.err != "" do return nil
	if p.i >= len(p.src) { p.err = jspan_err_at(p, "expected a value"); return nil }
	node := new(Jspan, context.temp_allocator)
	node.start = p.i
	switch c := p.src[p.i]; c {
	case '{':
		node.kind = .Object
		p.depth += 1
		if p.depth > JSPAN_MAX_DEPTH { p.err = jspan_err_at(p, "nesting is too deep"); return nil }
		node.members = make([dynamic]Jspan_Member, context.temp_allocator)
		p.i += 1
		jspan_ws(p)
		if p.i < len(p.src) && p.src[p.i] == '}' {
			p.i += 1
		} else {
			for {
				jspan_ws(p)
				if p.i >= len(p.src) || p.src[p.i] != '"' { p.err = jspan_err_at(p, "expected an object key"); return nil }
				key_start := p.i
				key, ok := jspan_string(p)
				if !ok do return nil
				key_end := p.i
				jspan_ws(p)
				if p.i >= len(p.src) || p.src[p.i] != ':' { p.err = jspan_err_at(p, "expected ':'"); return nil }
				p.i += 1
				jspan_ws(p)
				v := jspan_value(p)
				if v == nil do return nil
				append(&node.members, Jspan_Member{key = key, key_start = key_start, key_end = key_end, value = v})
				jspan_ws(p)
				if p.i < len(p.src) && p.src[p.i] == ',' { p.i += 1; continue }
				if p.i < len(p.src) && p.src[p.i] == '}' { p.i += 1; break }
				p.err = jspan_err_at(p, "expected ',' or '}'")
				return nil
			}
		}
		p.depth -= 1
	case '[':
		node.kind = .Array
		p.depth += 1
		if p.depth > JSPAN_MAX_DEPTH { p.err = jspan_err_at(p, "nesting is too deep"); return nil }
		node.items = make([dynamic]^Jspan, context.temp_allocator)
		p.i += 1
		jspan_ws(p)
		if p.i < len(p.src) && p.src[p.i] == ']' {
			p.i += 1
		} else {
			for {
				jspan_ws(p)
				v := jspan_value(p)
				if v == nil do return nil
				append(&node.items, v)
				jspan_ws(p)
				if p.i < len(p.src) && p.src[p.i] == ',' { p.i += 1; continue }
				if p.i < len(p.src) && p.src[p.i] == ']' { p.i += 1; break }
				p.err = jspan_err_at(p, "expected ',' or ']'")
				return nil
			}
		}
		p.depth -= 1
	case '"':
		node.kind = .String
		if _, ok := jspan_string(p); !ok do return nil
	case 't', 'f', 'n':
		for lit in ([]string{"true", "false", "null"}) {
			if strings.has_prefix(p.src[p.i:], lit) {
				node.kind = .Null if lit == "null" else .Bool
				p.i += len(lit)
				node.end = p.i
				return node
			}
		}
		p.err = jspan_err_at(p, "invalid literal")
		return nil
	case:
		node.kind = .Number
		if !jspan_number(p) { p.err = jspan_err_at(p, "invalid number"); return nil }
	}
	node.end = p.i
	return node
}

@(private = "file")
jspan_digits :: proc(p: ^Jspan_Parser) -> int {
	n := 0
	for p.i < len(p.src) && p.src[p.i] >= '0' && p.src[p.i] <= '9' { p.i += 1; n += 1 }
	return n
}

@(private = "file")
jspan_number :: proc(p: ^Jspan_Parser) -> bool {
	if p.i < len(p.src) && p.src[p.i] == '-' do p.i += 1
	if p.i >= len(p.src) do return false
	if p.src[p.i] == '0' {
		p.i += 1
	} else if jspan_digits(p) == 0 {
		return false
	}
	if p.i < len(p.src) && p.src[p.i] == '.' {
		p.i += 1
		if jspan_digits(p) == 0 do return false
	}
	if p.i < len(p.src) && (p.src[p.i] == 'e' || p.src[p.i] == 'E') {
		p.i += 1
		if p.i < len(p.src) && (p.src[p.i] == '+' || p.src[p.i] == '-') do p.i += 1
		if jspan_digits(p) == 0 do return false
	}
	return true
}

@(private = "file")
jspan_hex4 :: proc(s: string) -> (rune, bool) {
	if len(s) < 4 do return 0, false
	v, ok := strconv.parse_uint(s[:4], 16)
	return rune(v), ok
}

// jspan_string reads the string token at p.i (an opening quote) and returns its
// decoded text (temp-allocated).
@(private = "file")
jspan_string :: proc(p: ^Jspan_Parser) -> (string, bool) {
	p.i += 1
	b := strings.builder_make(context.temp_allocator)
	for {
		if p.i >= len(p.src) { p.err = jspan_err_at(p, "unterminated string"); return "", false }
		c := p.src[p.i]
		switch {
		case c == '"':
			p.i += 1
			return strings.to_string(b), true
		case c < 0x20:
			p.err = jspan_err_at(p, "control character in string")
			return "", false
		case c == '\\':
			if p.i + 1 >= len(p.src) { p.err = jspan_err_at(p, "unterminated escape"); return "", false }
			e := p.src[p.i + 1]
			p.i += 2
			switch e {
			case '"': strings.write_byte(&b, '"')
			case '\\': strings.write_byte(&b, '\\')
			case '/': strings.write_byte(&b, '/')
			case 'b': strings.write_byte(&b, '\b')
			case 'f': strings.write_byte(&b, '\f')
			case 'n': strings.write_byte(&b, '\n')
			case 'r': strings.write_byte(&b, '\r')
			case 't': strings.write_byte(&b, '\t')
			case 'u':
				r, ok := jspan_hex4(p.src[p.i:])
				if !ok { p.err = jspan_err_at(p, "invalid \\u escape"); return "", false }
				p.i += 4
				if r >= 0xD800 && r <= 0xDBFF && p.i + 6 <= len(p.src) && p.src[p.i] == '\\' && p.src[p.i + 1] == 'u' {
					if lo, lo_ok := jspan_hex4(p.src[p.i + 2:]); lo_ok && lo >= 0xDC00 && lo <= 0xDFFF {
						r = 0x10000 + ((r - 0xD800) << 10) + (lo - 0xDC00)
						p.i += 6
					}
				}
				if r >= 0xD800 && r <= 0xDFFF do r = utf8.RUNE_ERROR
				strings.write_rune(&b, r)
			case:
				p.err = jspan_err_at(p, "invalid escape")
				return "", false
			}
		case:
			strings.write_byte(&b, c)
			p.i += 1
		}
	}
}

// ── Accessors (ops files) ───────────────────────────────────────────────────

jspan_get :: proc(node: ^Jspan, key: string) -> ^Jspan {
	if node == nil || node.kind != .Object do return nil
	for m in node.members do if m.key == key do return m.value
	return nil
}

// jspan_text decodes a String node.
jspan_text :: proc(src: string, node: ^Jspan) -> (string, bool) {
	if node == nil || node.kind != .String do return "", false
	p := Jspan_Parser{src = src, i = node.start}
	return jspan_string(&p)
}

jspan_int :: proc(src: string, node: ^Jspan) -> (int, bool) {
	if node == nil || node.kind != .Number do return 0, false
	return strconv.parse_int(src[node.start:node.end], 10)
}

jspan_bool :: proc(src: string, node: ^Jspan) -> (bool, bool) {
	if node == nil || node.kind != .Bool do return false, false
	return src[node.start] == 't', true
}

// jspan_equal is RFC 6902 `test` equality: numbers by value, strings decoded,
// objects regardless of member order.
jspan_equal :: proc(a_src: string, a: ^Jspan, b_src: string, b: ^Jspan) -> bool {
	if a.kind != b.kind do return false
	switch a.kind {
	case .Null: return true
	case .Bool: return a_src[a.start] == b_src[b.start]
	case .Number:
		x, x_ok := strconv.parse_f64(a_src[a.start:a.end])
		y, y_ok := strconv.parse_f64(b_src[b.start:b.end])
		return x_ok && y_ok && x == y
	case .String:
		x, _ := jspan_text(a_src, a)
		y, _ := jspan_text(b_src, b)
		return x == y
	case .Array:
		if len(a.items) != len(b.items) do return false
		for i in 0 ..< len(a.items) do if !jspan_equal(a_src, a.items[i], b_src, b.items[i]) do return false
		return true
	case .Object:
		if len(a.members) != len(b.members) do return false
		for m in a.members {
			other := jspan_get(b, m.key)
			if other == nil || !jspan_equal(a_src, m.value, b_src, other) do return false
		}
		return true
	}
	return false
}

// ── JSON Pointer (RFC 6901) ─────────────────────────────────────────────────

json_pointer_tokens :: proc(pointer: string) -> (tokens: []string, err: string) {
	if pointer == "" do return nil, ""
	if pointer[0] != '/' do return nil, fmt.tprintf("JSON pointer %q must be empty or start with '/'", pointer)
	parts := strings.split(pointer[1:], "/", context.temp_allocator)
	for &part in parts {
		if strings.contains(part, "~") {
			for i := 0; i < len(part); i += 1 {
				if part[i] == '~' && (i + 1 >= len(part) || (part[i + 1] != '0' && part[i + 1] != '1')) do return nil, fmt.tprintf("JSON pointer %q has an invalid '~' escape", pointer)
			}
			part, _ = strings.replace_all(part, "~1", "/", context.temp_allocator)
			part, _ = strings.replace_all(part, "~0", "~", context.temp_allocator)
		}
	}
	return parts, ""
}

@(private = "file")
json_array_index :: proc(token: string, n: int, allow_end: bool) -> (int, bool) {
	if token == "-" do return n, allow_end
	if token == "" || (len(token) > 1 && token[0] == '0') do return 0, false
	for c in token do if c < '0' || c > '9' do return 0, false
	idx, ok := strconv.parse_int(token, 10)
	if !ok do return 0, false
	limit := n if allow_end else n - 1
	return idx, idx >= 0 && idx <= limit
}

// json_pointer_resolve walks tokens from root; returns nil when a step is missing.
json_pointer_resolve :: proc(root: ^Jspan, tokens: []string) -> ^Jspan {
	node := root
	for tok in tokens {
		#partial switch node.kind {
		case .Object:
			node = jspan_get(node, tok)
			if node == nil do return nil
		case .Array:
			idx, ok := json_array_index(tok, len(node.items), false)
			if !ok do return nil
			node = node.items[idx]
		case:
			return nil
		}
	}
	return node
}

// ── RFC 6902 operations, applied as byte splices ────────────────────────────

Json_Patch_Op :: struct {
	op:        string,
	path:      string,
	value_raw: string, // exact JSON text of "value" (add / replace / test)
	has_value: bool,
}

@(private = "file")
splice :: proc(src: string, start, end: int, insert: string) -> string {
	return strings.concatenate({src[:start], insert, src[end:]}, context.temp_allocator)
}

// separator_before returns the whitespace that precedes the first child of a
// container (e.g. "\n  "), used so an added member is indented like its siblings.
@(private = "file")
separator_before :: proc(src: string, container_start, first_child_start: int) -> string {
	gap := src[container_start + 1:first_child_start]
	if strings.contains(gap, "\n") do return gap
	return " "
}

// json_patch_apply_one applies a single operation to src and returns the new text.
json_patch_apply_one :: proc(src: string, op: Json_Patch_Op) -> (out: string, err: string) {
	root, parse_err := jspan_parse(src)
	if parse_err != "" do return "", parse_err
	tokens, ptr_err := json_pointer_tokens(op.path)
	if ptr_err != "" do return "", ptr_err
	switch op.op {
	case "add", "replace", "test":
		if !op.has_value do return "", fmt.tprintf("json_patch %s %q needs a value", op.op, op.path)
	case "remove":
	case "move", "copy":
		return "", fmt.tprintf("json_patch op %q is not supported (use add/remove/replace/test)", op.op)
	case:
		return "", fmt.tprintf("unknown json_patch op %q", op.op)
	}

	if op.op == "test" {
		target := json_pointer_resolve(root, tokens)
		if target == nil do return "", fmt.tprintf("json_patch test: path %q does not exist", op.path)
		want, want_err := jspan_parse(op.value_raw)
		if want_err != "" do return "", want_err
		if !jspan_equal(src, target, op.value_raw, want) do return "", fmt.tprintf("json_patch test failed at %q: the value differs", op.path)
		return src, ""
	}
	if op.op == "replace" {
		target := json_pointer_resolve(root, tokens)
		if target == nil do return "", fmt.tprintf("json_patch replace: path %q does not exist", op.path)
		return splice(src, target.start, target.end, op.value_raw), ""
	}
	if len(tokens) == 0 {
		if op.op == "remove" do return "", "json_patch remove: cannot remove the document root"
		return splice(src, root.start, root.end, op.value_raw), "" // add at root replaces the document
	}
	parent := json_pointer_resolve(root, tokens[:len(tokens) - 1])
	if parent == nil do return "", fmt.tprintf("json_patch %s: parent of %q does not exist", op.op, op.path)
	last := tokens[len(tokens) - 1]
	#partial switch parent.kind {
	case .Object:
		k := -1
		for m, i in parent.members do if m.key == last { k = i; break }
		if op.op == "remove" {
			if k < 0 do return "", fmt.tprintf("json_patch remove: path %q does not exist", op.path)
			n := len(parent.members)
			switch {
			case n == 1: return splice(src, parent.start + 1, parent.end - 1, ""), ""
			case k < n - 1: return splice(src, parent.members[k].key_start, parent.members[k + 1].key_start, ""), ""
			case: return splice(src, parent.members[k - 1].value.end, parent.members[k].value.end, ""), ""
			}
		}
		if k >= 0 do return splice(src, parent.members[k].value.start, parent.members[k].value.end, op.value_raw), "" // add on an existing member replaces it
		kb := strings.builder_make(context.temp_allocator)
		strings.write_byte(&kb, '"'); json_write_string(&kb, last); strings.write_byte(&kb, '"')
		if len(parent.members) == 0 {
			strings.write_string(&kb, ": "); strings.write_string(&kb, op.value_raw)
			return splice(src, parent.start + 1, parent.start + 1, strings.to_string(kb)), ""
		}
		first := parent.members[0]
		colon := src[first.key_end:first.value.start]
		sep := separator_before(src, parent.start, first.key_start)
		lastm := parent.members[len(parent.members) - 1]
		insert := strings.concatenate({",", sep, strings.to_string(kb), colon, op.value_raw}, context.temp_allocator)
		return splice(src, lastm.value.end, lastm.value.end, insert), ""
	case .Array:
		n := len(parent.items)
		if op.op == "remove" {
			k, ok := json_array_index(last, n, false)
			if !ok || last == "-" do return "", fmt.tprintf("json_patch remove: path %q does not exist", op.path)
			switch {
			case n == 1: return splice(src, parent.start + 1, parent.end - 1, ""), ""
			case k < n - 1: return splice(src, parent.items[k].start, parent.items[k + 1].start, ""), ""
			case: return splice(src, parent.items[k - 1].end, parent.items[k].end, ""), ""
			}
		}
		k, ok := json_array_index(last, n, true)
		if !ok do return "", fmt.tprintf("json_patch add: array index %q is out of range (length %d)", last, n)
		if n == 0 do return splice(src, parent.start + 1, parent.start + 1, op.value_raw), ""
		sep := separator_before(src, parent.start, parent.items[0].start)
		if k == n do return splice(src, parent.items[n - 1].end, parent.items[n - 1].end, strings.concatenate({",", sep, op.value_raw}, context.temp_allocator)), ""
		return splice(src, parent.items[k].start, parent.items[k].start, strings.concatenate({op.value_raw, ",", sep}, context.temp_allocator)), ""
	}
	return "", fmt.tprintf("json_patch %s: parent of %q is not an object or array", op.op, op.path)
}

// json_patch_apply applies ops in order; any failure aborts the whole patch.
json_patch_apply :: proc(src: string, ops: []Json_Patch_Op) -> (out: string, err: string) {
	out = src
	for op, i in ops {
		next, op_err := json_patch_apply_one(out, op)
		if op_err != "" do return "", fmt.tprintf("json_patch[%d]: %s", i, op_err)
		out = next
	}
	if _, check := jspan_parse(out); check != "" do return "", fmt.tprintf("json_patch produced invalid JSON: %s", check)
	return out, ""
}

// json_patch_ops_from_span reads an RFC 6902 array (from an ops file).
json_patch_ops_from_span :: proc(src: string, node: ^Jspan) -> (ops: []Json_Patch_Op, err: string) {
	if node == nil || node.kind != .Array do return nil, "json_patch needs \"patch\": [ {op, path, value?}, ... ]"
	out := make([dynamic]Json_Patch_Op, context.temp_allocator)
	for item, i in node.items {
		op, op_ok := jspan_text(src, jspan_get(item, "op"))
		path, path_ok := jspan_text(src, jspan_get(item, "path"))
		if !op_ok || !path_ok do return nil, fmt.tprintf("json_patch[%d] needs string \"op\" and \"path\"", i)
		entry := Json_Patch_Op{op = op, path = path}
		if v := jspan_get(item, "value"); v != nil {
			entry.value_raw = src[v.start:v.end]
			entry.has_value = true
		}
		append(&out, entry)
	}
	return out[:], ""
}
