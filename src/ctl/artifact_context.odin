package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import hb "odin_test:lib/html_bundle"

// ── Anchored comment context (REQ-ART-C3) ───────────────────────────────────
// `artifact comments --with-context` attaches to each thread only the excerpt
// its anchor points at, extracted here from content that ham-ctl decrypted
// locally (the Hub is blind). Text anchors re-anchor by their decrypted quote
// (prefix/suffix disambiguate), falling back to the recorded line range on the
// same version; html_node anchors resolve their CSS selector against the page
// and return the element's outer HTML. Every excerpt is clipped to
// ARTIFACT_CONTEXT_MAX_BYTES so a minified one-line page cannot blow up an
// agent's input.

ARTIFACT_CONTEXT_DEFAULT_LINES :: 15
ARTIFACT_CONTEXT_MAX_LINES :: 200
ARTIFACT_CONTEXT_MAX_BYTES :: 4096

// Comment_Anchor is a thread anchor with its quote fields already DECRYPTED.
Comment_Anchor :: struct {
	kind:                     string,
	text_quote, prefix, suffix: string,
	line_start, line_end:     int,
	page_path, selector:      string,
	has_bbox:                 bool,
	version:                  int, // version the anchor was recorded on
}

// Comment_Context is the excerpt for one thread. ok=false means there is
// nothing to attach (general or purely visual anchors).
Comment_Context :: struct {
	ok:               bool,
	version:          int,
	file:             string, // html-bundle member
	line_a, line_b:   int,    // excerpt window (1-based, inclusive)
	match_a, match_b: int,    // anchored lines inside the window
	heading:          string, // enclosing Markdown heading
	anchored:         bool,   // the anchor was found in this version
	matches:          int,    // candidate matches (>1 = ambiguous, first/nearest used)
	truncated:        bool,
	note:             string,
	excerpt:          string,
}

// artifact_line_of returns the 1-based line holding byte offset off.
artifact_line_of :: proc(starts: []int, off: int) -> int {
	lo, hi := 0, len(starts) - 1
	if hi < 0 do return 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if starts[mid] <= off do lo = mid
		else do hi = mid - 1
	}
	return lo + 1
}

// artifact_clip_bytes keeps at most max bytes of text around [focus_a, focus_b),
// cut on UTF-8 boundaries, marking each cut with "…".
artifact_clip_bytes :: proc(text: string, focus_a, focus_b, limit: int) -> (string, bool) {
	if len(text) <= limit do return text, false
	fa := clamp(focus_a, 0, len(text))
	fb := clamp(focus_b, fa, len(text))
	span := fb - fa
	a, b: int
	if span >= limit {
		a, b = fa, fa + limit
	} else {
		pad := (limit - span) / 2
		a = fa - pad
		b = fb + pad
		if a < 0 { b -= a; a = 0 }
		if b > len(text) { a -= b - len(text); b = len(text) }
		a = max(a, 0)
	}
	for a > 0 && a < len(text) && !utf8.rune_start(text[a]) do a += 1
	for b < len(text) && b > a && !utf8.rune_start(text[b]) do b -= 1
	head := "…" if a > 0 else ""
	tail := "…" if b < len(text) else ""
	return strings.concatenate({head, text[a:b], tail}, context.temp_allocator), true
}

// Text_Hit is one occurrence of a quote: byte span in the searched text.
@(private = "file")
Text_Hit :: struct { a, b: int }

// text_find_all lists every occurrence of needle (overlapping ones too).
@(private = "file")
text_find_all :: proc(text, needle: string) -> []Text_Hit {
	out := make([dynamic]Text_Hit, context.temp_allocator)
	if needle == "" do return out[:]
	i := 0
	for i <= len(text) - len(needle) {
		at := strings.index(text[i:], needle)
		if at < 0 do break
		append(&out, Text_Hit{i + at, i + at + len(needle)})
		i += at + 1
	}
	return out[:]
}

@(private = "file")
is_space :: proc(c: byte) -> bool { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v' }

// Collapsed text: runs of whitespace become one space; offs maps every byte of
// the collapsed text back to its source offset.
@(private = "file")
Collapsed :: struct {
	text: string,
	offs: []int,
}

@(private = "file")
collapse_space :: proc(src: string) -> Collapsed {
	b := make([dynamic]byte, 0, len(src), context.temp_allocator)
	offs := make([dynamic]int, 0, len(src) + 1, context.temp_allocator)
	in_space := false
	for i in 0 ..< len(src) {
		c := src[i]
		if is_space(c) {
			if in_space do continue
			in_space = true
			append(&b, ' ')
		} else {
			in_space = false
			append(&b, c)
		}
		append(&offs, i)
	}
	append(&offs, len(src))
	return Collapsed{text = string(b[:]), offs = offs[:]}
}

// artifact_locate_quote finds the quote in text: exact matches first, then
// whitespace-insensitive ones (rendered selections collapse line breaks).
// prefix/suffix narrow several candidates; near_line (0 = none) picks among
// the rest. Returns the chosen span and the number of candidates.
artifact_locate_quote :: proc(text, quote, prefix, suffix: string, near_line: int) -> (hit_a, hit_b: int, matches: int, found: bool) {
	q := strings.trim_space(quote)
	if q == "" do return 0, 0, 0, false
	hits := text_find_all(text, q)
	if len(hits) == 0 {
		// Whitespace-insensitive pass, mapped back to source offsets.
		ct := collapse_space(text)
		cq := collapse_space(q)
		chits := text_find_all(ct.text, cq.text)
		mapped := make([dynamic]Text_Hit, 0, len(chits), context.temp_allocator)
		for h in chits do append(&mapped, Text_Hit{ct.offs[h.a], ct.offs[h.b - 1] + 1})
		hits = mapped[:]
	}
	if len(hits) == 0 do return 0, 0, 0, false
	if len(hits) > 1 && (prefix != "" || suffix != "") {
		p := strings.trim_left_space(prefix)
		s := strings.trim_right_space(suffix)
		narrowed := make([dynamic]Text_Hit, context.temp_allocator)
		for h in hits {
			before := strings.trim_right_space(text[:h.a])
			after := strings.trim_left_space(text[h.b:])
			ok_p := p == "" || strings.has_suffix(before, strings.trim_right_space(p))
			ok_s := s == "" || strings.has_prefix(after, strings.trim_left_space(s))
			if ok_p && ok_s do append(&narrowed, h)
		}
		if len(narrowed) > 0 do hits = narrowed[:]
	}
	best := hits[0]
	if len(hits) > 1 && near_line > 0 {
		starts := text_line_starts(text)
		best_d := max(int)
		for h in hits {
			d := abs(artifact_line_of(starts, h.a) - near_line)
			if d < best_d { best_d = d; best = h }
		}
	}
	return best.a, best.b, len(hits), true
}

// artifact_line_window builds a ±n line excerpt around byte span [a, b).
@(private = "file")
artifact_line_window :: proc(ctx: ^Comment_Context, text: string, a, b, n: int) {
	starts := text_line_starts(text)
	total := len(starts)
	if total == 0 {
		ctx.excerpt = ""
		return
	}
	la := artifact_line_of(starts, a)
	lb := artifact_line_of(starts, max(a, b - 1))
	ctx.match_a, ctx.match_b = la, lb
	ctx.line_a = max(1, la - n)
	ctx.line_b = min(total, lb + n)
	s, e, _ := text_lines_span(text, ctx.line_a, ctx.line_b)
	ctx.excerpt, ctx.truncated = artifact_clip_bytes(text[s:e], a - s, b - s, ARTIFACT_CONTEXT_MAX_BYTES)
}

@(private = "file")
md_heading_for_line :: proc(text: string, line: int) -> string {
	best := ""
	for h in md_headings(text) {
		if h.line <= line && line <= h.end_line do best = fmt.tprintf("%s %s", strings.repeat("#", h.level, context.temp_allocator), h.title)
	}
	return best
}

// artifact_text_context resolves a text-like anchor inside one text.
@(private = "file")
artifact_text_context :: proc(ctx: ^Comment_Context, format: Artifact_Format, text: string, anchor: Comment_Anchor, n: int) -> bool {
	near := anchor.line_start if anchor.version == ctx.version else 0
	if a, b, matches, found := artifact_locate_quote(text, anchor.text_quote, anchor.prefix, anchor.suffix, near); found {
		ctx.anchored = true
		ctx.matches = matches
		artifact_line_window(ctx, text, a, b, n)
	} else if anchor.line_start > 0 && anchor.version == ctx.version {
		// Same version: the recorded lines are still exact.
		total := text_line_count(text)
		if anchor.line_start > total do return false
		le := clamp(anchor.line_end if anchor.line_end >= anchor.line_start else anchor.line_start, anchor.line_start, total)
		s, _, _ := text_lines_span(text, anchor.line_start, anchor.line_start)
		_, e, _ := text_lines_span(text, le, le)
		ctx.anchored = true
		artifact_line_window(ctx, text, s, e, n)
	} else {
		return false
	}
	if format == .Markdown do ctx.heading = md_heading_for_line(text, ctx.match_a)
	return true
}

// artifact_comment_context extracts the excerpt for one anchor from content
// (one decrypted version). n is the ±line window.
artifact_comment_context :: proc(format: Artifact_Format, content: string, version: int, anchor: Comment_Anchor, n: int) -> Comment_Context {
	ctx := Comment_Context{version = version}
	switch anchor.kind {
	case "", "general", "image_bbox", "video_bbox":
		return {} // nothing textual to excerpt: the anchor coordinates say it all
	}
	if format == .Bundle {
		return artifact_bundle_context(content, version, anchor, n)
	}
	if anchor.kind == "html_node" && anchor.selector != "" && format == .Html {
		if artifact_html_node_context(&ctx, content, anchor, n) do return ctx
	}
	if artifact_text_context(&ctx, format, content, anchor, n) {
		ctx.ok = true
		return ctx
	}
	return artifact_context_not_found(version, anchor)
}

@(private = "file")
artifact_context_not_found :: proc(version: int, anchor: Comment_Anchor) -> Comment_Context {
	what := "selector" if anchor.kind == "html_node" && anchor.selector != "" else "quote"
	if anchor.text_quote == "" && anchor.selector == "" && anchor.line_start == 0 do what = "anchor"
	note := fmt.tprintf("%s not found in v%d", what, version)
	if anchor.version > 0 && anchor.version != version do note = fmt.tprintf("%s from v%d not found in v%d (the text may have changed; read v%d)", what, anchor.version, version, anchor.version)
	return Comment_Context{ok = true, version = version, anchored = false, note = note}
}

// artifact_bundle_context: html_node anchors resolve on their page (page_path,
// else the bundle entry page); text anchors search the text members.
@(private = "file")
artifact_bundle_context :: proc(content: string, version: int, anchor: Comment_Anchor, n: int) -> Comment_Context {
	archive, perr := hb.html_bundle_parse_zip(transmute([]byte)content)
	if perr != "" do return Comment_Context{ok = true, version = version, note = fmt.tprintf("html-bundle: %s", perr)}
	page := anchor.page_path
	if page == "" {
		for m in archive.members {
			if m.path != hb.HTML_BUNDLE_MANIFEST || m.is_dir do continue
			data, _ := hb.html_bundle_read_member(&archive, m, context.temp_allocator)
			if entry, merr := hb.html_bundle_parse_manifest(data); merr == "" do page = entry
		}
	}
	try_member :: proc(archive: ^hb.Html_Bundle_Archive, path: string, version: int, anchor: Comment_Anchor, n: int) -> (Comment_Context, bool) {
		for m in archive.members {
			if m.path != path || m.is_dir do continue
			data, rerr := hb.html_bundle_read_member(archive, m, context.temp_allocator)
			if rerr != "" do return {}, false
			ctx := Comment_Context{version = version, file = path}
			text := string(data)
			if anchor.kind == "html_node" && anchor.selector != "" && hb.html_bundle_is_html(path) {
				if artifact_html_node_context(&ctx, text, anchor, n) do return ctx, true
			}
			if artifact_text_context(&ctx, artifact_format_for_member(path), text, anchor, n) {
				ctx.ok = true
				return ctx, true
			}
			return {}, false
		}
		return {}, false
	}
	if page != "" {
		if ctx, ok := try_member(&archive, page, version, anchor, n); ok do return ctx
	}
	if anchor.text_quote != "" && anchor.page_path == "" {
		// A quote without a page: the first text member that holds it.
		for m in archive.members {
			if m.is_dir || m.path == page || m.path == hb.HTML_BUNDLE_MANIFEST do continue
			lower := strings.to_lower(m.path, context.temp_allocator)
			if !(hb.html_bundle_is_html(lower) || strings.has_suffix(lower, ".md") || strings.has_suffix(lower, ".txt") || strings.has_suffix(lower, ".css") || strings.has_suffix(lower, ".json") || strings.has_suffix(lower, ".csv") || strings.has_suffix(lower, ".xml")) do continue
			if ctx, ok := try_member(&archive, m.path, version, anchor, n); ok do return ctx
		}
	}
	ctx := artifact_context_not_found(version, anchor)
	ctx.file = page
	return ctx
}

// artifact_html_node_context resolves anchor.selector in an HTML page and
// excerpts the element's outer HTML (at most 2n+1 lines and
// ARTIFACT_CONTEXT_MAX_BYTES). A selector that matches nothing returns false
// so the caller can fall back to the quote.
@(private = "file")
artifact_html_node_context :: proc(ctx: ^Comment_Context, page: string, anchor: Comment_Anchor, n: int) -> bool {
	doc := html_parse_elements(page)
	sel, serr := css_selector_parse(anchor.selector)
	if serr != "" {
		ctx.note = serr
		return false
	}
	found := css_select(&doc, sel)
	if len(found) == 0 do return false
	el := doc.elems[found[0]]
	starts := text_line_starts(page)
	la := artifact_line_of(starts, el.start)
	lb := artifact_line_of(starts, max(el.start, el.end - 1))
	ctx.ok = true
	ctx.anchored = true
	ctx.matches = len(found)
	ctx.match_a, ctx.match_b = la, lb
	ctx.line_a, ctx.line_b = la, lb
	outer := page[el.start:el.end]
	limit := 2 * n + 1
	if lb - la + 1 > limit {
		// Keep the opening of the element; the reader can `read --lines` the rest.
		s, e, _ := text_lines_span(page, la, la + limit - 1)
		outer = page[max(s, el.start):min(e, el.end)]
		ctx.line_b = la + limit - 1
		ctx.truncated = true
		ctx.note = fmt.tprintf("element spans lines %d-%d; showing the first %d", la, lb, limit)
	}
	clipped, cut := artifact_clip_bytes(outer, 0, 0, ARTIFACT_CONTEXT_MAX_BYTES)
	ctx.excerpt = clipped
	if cut do ctx.truncated = true
	if len(found) > 1 && ctx.note == "" do ctx.note = fmt.tprintf("selector matches %d elements; showing the first", len(found))
	return true
}

// ── A small HTML element tree + CSS selector matcher ────────────────────────
// Enough for the selectors annotation UIs record: compound selectors (tag, *,
// #id, .class, [attr], [attr=value], :nth-of-type(n), :nth-child(n),
// :first-child, :last-child, :first-of-type, :last-of-type) joined by
// descendant (space) or child (>) combinators. `html`/`body`/`head` match a
// virtual root when the source omits them (browsers add them when parsing).

Html_Elem :: struct {
	name:             string,
	start, end:       int, // outer HTML span
	open_end:         int,
	parent:           int, // -1 = document root
	child_index:      int, // 1-based among element siblings
	type_index:       int, // 1-based among same-name siblings
	child_count:      int, // siblings in its parent (incl. itself)
	type_count:       int,
}

Html_Doc :: struct {
	src:   string,
	elems: []Html_Elem,
	names: map[string]bool,
}

html_parse_elements :: proc(src: string) -> Html_Doc {
	elems := make([dynamic]Html_Elem, context.temp_allocator)
	stack := make([dynamic]int, context.temp_allocator)
	names := make(map[string]bool, context.temp_allocator)
	i := 0
	for {
		tag, next, ok := html_next_tag(src, i)
		if !ok do break
		i = next
		if tag.closing {
			// Pop to the matching open element; anything above it closes implicitly.
			for k := len(stack) - 1; k >= 0; k -= 1 {
				if elems[stack[k]].name != tag.name do continue
				for len(stack) > k + 1 {
					top := pop(&stack)
					elems[top].end = tag.start
				}
				top := pop(&stack)
				elems[top].end = tag.end
				break
			}
			continue
		}
		parent := stack[len(stack) - 1] if len(stack) > 0 else -1
		append(&elems, Html_Elem{name = tag.name, start = tag.start, end = tag.end, open_end = tag.end, parent = parent})
		names[tag.name] = true
		if !tag.self_closing && !html_is_void(tag.name) {
			// Raw-text elements end where html_next_tag resumed (at their close tag).
			append(&stack, len(elems) - 1)
		}
	}
	for len(stack) > 0 {
		top := pop(&stack)
		elems[top].end = len(src)
	}
	// Sibling positions for :nth-* pseudo-classes.
	child_n := make(map[int]int, context.temp_allocator)
	type_n := make(map[string]int, context.temp_allocator)
	for &e in elems {
		child_n[e.parent] += 1
		e.child_index = child_n[e.parent]
		key := fmt.tprintf("%d/%s", e.parent, e.name)
		type_n[key] += 1
		e.type_index = type_n[key]
	}
	for &e in elems {
		e.child_count = child_n[e.parent]
		e.type_count = type_n[fmt.tprintf("%d/%s", e.parent, e.name)]
	}
	return Html_Doc{src = src, elems = elems[:], names = names}
}

Css_Attr_Test :: struct {
	name, value: string,
	has_value:   bool,
}

Css_Pseudo :: enum { None, Nth_Child, Nth_Of_Type, Last_Child, Last_Of_Type }

Css_Compound :: struct {
	tag:     string, // "" or "*" = any
	id:      string,
	classes: []string,
	attrs:   []Css_Attr_Test,
	pseudos: [][2]int, // {Css_Pseudo, n}
}

Css_Selector :: struct {
	parts:       []Css_Compound,
	child_combs: []bool, // child_combs[i]: parts[i] and parts[i+1] joined by '>'
}

@(private = "file")
css_ident_char :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c >= 0x80
}

// css_read_ident reads an identifier, honouring backslash escapes.
@(private = "file")
css_read_ident :: proc(s: string, i: ^int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i^ < len(s) {
		c := s[i^]
		if c == '\\' && i^ + 1 < len(s) {
			// "\31 " style hex escapes and "\:" literal escapes.
			j := i^ + 1
			hex := 0
			for j < len(s) && hex < 6 && ((s[j] >= '0' && s[j] <= '9') || (s[j] >= 'a' && s[j] <= 'f') || (s[j] >= 'A' && s[j] <= 'F')) { j += 1; hex += 1 }
			if hex > 0 {
				cp, _ := strconv.parse_int(s[i^ + 1:j], 16)
				strings.write_rune(&b, rune(cp))
				if j < len(s) && s[j] == ' ' do j += 1
				i^ = j
			} else {
				strings.write_byte(&b, s[j])
				i^ = j + 1
			}
			continue
		}
		if !css_ident_char(c) do break
		strings.write_byte(&b, c)
		i^ += 1
	}
	return strings.to_string(b)
}

css_selector_parse :: proc(raw: string) -> (Css_Selector, string) {
	s := strings.trim_space(raw)
	if s == "" do return {}, "empty selector"
	parts := make([dynamic]Css_Compound, context.temp_allocator)
	combs := make([dynamic]bool, context.temp_allocator)
	i := 0
	pending_child := false
	for i < len(s) {
		for i < len(s) && is_space(s[i]) do i += 1
		if i >= len(s) do break
		if s[i] == '>' {
			if len(parts) == 0 || pending_child do return {}, fmt.tprintf("selector %q has a dangling '>'", raw)
			pending_child = true
			i += 1
			continue
		}
		c: Css_Compound
		classes := make([dynamic]string, context.temp_allocator)
		attrs := make([dynamic]Css_Attr_Test, context.temp_allocator)
		pseudos := make([dynamic][2]int, context.temp_allocator)
		if s[i] == '*' {
			c.tag = "*"
			i += 1
		} else if css_ident_char(s[i]) {
			c.tag = strings.to_lower(css_read_ident(s, &i), context.temp_allocator)
		}
		compound: for i < len(s) {
			switch s[i] {
			case '#':
				i += 1
				c.id = css_read_ident(s, &i)
				if c.id == "" do return {}, fmt.tprintf("selector %q has an empty #id", raw)
			case '.':
				i += 1
				cls := css_read_ident(s, &i)
				if cls == "" do return {}, fmt.tprintf("selector %q has an empty .class", raw)
				append(&classes, cls)
			case '[':
				close := strings.index_byte(s[i:], ']')
				if close < 0 do return {}, fmt.tprintf("selector %q has an unclosed [", raw)
				body := s[i + 1:i + close]
				i += close + 1
				t: Css_Attr_Test
				if eq := strings.index_byte(body, '='); eq >= 0 {
					if eq > 0 && strings.contains_rune("~|^$*", rune(body[eq - 1])) do return {}, fmt.tprintf("selector %q uses an unsupported attribute operator", raw)
					t.name = strings.to_lower(strings.trim_space(body[:eq]), context.temp_allocator)
					v := strings.trim_space(body[eq + 1:])
					if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v) - 1] == v[0] do v = v[1:len(v) - 1]
					t.value, t.has_value = v, true
				} else {
					t.name = strings.to_lower(strings.trim_space(body), context.temp_allocator)
				}
				if t.name == "" do return {}, fmt.tprintf("selector %q has an empty attribute test", raw)
				append(&attrs, t)
			case ':':
				i += 1
				if i < len(s) && s[i] == ':' do return {}, fmt.tprintf("selector %q uses a pseudo-element", raw)
				name := strings.to_lower(css_read_ident(s, &i), context.temp_allocator)
				arg := 1
				if i < len(s) && s[i] == '(' {
					close := strings.index_byte(s[i:], ')')
					if close < 0 do return {}, fmt.tprintf("selector %q has an unclosed (", raw)
					n, ok := strconv.parse_int(strings.trim_space(s[i + 1:i + close]), 10)
					if !ok || n < 1 do return {}, fmt.tprintf("selector %q: only :%s(<positive integer>) is supported", raw, name)
					arg = n
					i += close + 1
				}
				switch name {
				case "nth-child", "first-child": append(&pseudos, [2]int{int(Css_Pseudo.Nth_Child), arg})
				case "nth-of-type", "first-of-type": append(&pseudos, [2]int{int(Css_Pseudo.Nth_Of_Type), arg})
				case "last-child": append(&pseudos, [2]int{int(Css_Pseudo.Last_Child), 0})
				case "last-of-type": append(&pseudos, [2]int{int(Css_Pseudo.Last_Of_Type), 0})
				case: return {}, fmt.tprintf("selector %q uses unsupported :%s", raw, name)
				}
			case:
				if is_space(s[i]) || s[i] == '>' do break compound
				if strings.contains_rune(",+~", rune(s[i])) do return {}, fmt.tprintf("selector %q uses an unsupported combinator or list", raw)
				return {}, fmt.tprintf("selector %q has an unexpected %q", raw, s[i:i + 1])
			}
		}
		c.classes, c.attrs, c.pseudos = classes[:], attrs[:], pseudos[:]
		if c.tag == "" && c.id == "" && len(c.classes) == 0 && len(c.attrs) == 0 && len(c.pseudos) == 0 do return {}, fmt.tprintf("selector %q could not be parsed", raw)
		if len(parts) > 0 do append(&combs, pending_child)
		pending_child = false
		append(&parts, c)
	}
	if pending_child || len(parts) == 0 do return {}, fmt.tprintf("selector %q has a dangling '>'", raw)
	return Css_Selector{parts = parts[:], child_combs = combs[:]}, ""
}

@(private = "file")
css_virtual_root_ok :: proc(doc: ^Html_Doc, c: Css_Compound) -> bool {
	if c.id != "" || len(c.classes) > 0 || len(c.attrs) > 0 || len(c.pseudos) > 0 do return false
	return (c.tag == "html" || c.tag == "body" || c.tag == "head") && !doc.names[c.tag]
}

@(private = "file")
css_compound_match :: proc(doc: ^Html_Doc, c: Css_Compound, idx: int) -> bool {
	if idx < 0 do return css_virtual_root_ok(doc, c)
	e := doc.elems[idx]
	if c.tag != "" && c.tag != "*" && c.tag != e.name do return false
	if c.id == "" && len(c.classes) == 0 && len(c.attrs) == 0 && len(c.pseudos) == 0 do return true
	attrs := html_tag_attrs(doc.src, Html_Tag{name = e.name, start = e.start, end = e.open_end})
	if c.id != "" {
		v, has := html_attr(attrs, "id")
		if !has || v != c.id do return false
	}
	if len(c.classes) > 0 {
		v, has := html_attr(attrs, "class")
		if !has do return false
		for want in c.classes {
			found := false
			for cls in strings.fields(v, context.temp_allocator) do if cls == want { found = true; break }
			if !found do return false
		}
	}
	for t in c.attrs {
		v, has := html_attr(attrs, t.name)
		if !has || (t.has_value && v != t.value) do return false
	}
	for p in c.pseudos {
		switch Css_Pseudo(p[0]) {
		case .None:
		case .Nth_Child: if e.child_index != p[1] do return false
		case .Nth_Of_Type: if e.type_index != p[1] do return false
		case .Last_Child: if e.child_index != e.child_count do return false
		case .Last_Of_Type: if e.type_index != e.type_count do return false
		}
	}
	return true
}

@(private = "file")
css_match_from :: proc(doc: ^Html_Doc, sel: Css_Selector, part, idx: int) -> bool {
	if !css_compound_match(doc, sel.parts[part], idx) do return false
	if part == 0 do return true
	parent := doc.elems[idx].parent if idx >= 0 else -1
	if sel.child_combs[part - 1] do return css_match_from(doc, sel, part - 1, parent)
	for anc := parent; ; anc = doc.elems[anc].parent {
		if css_match_from(doc, sel, part - 1, anc) do return true
		if anc < 0 do break
	}
	return false
}

// css_select returns the indexes of matching elements in document order.
css_select :: proc(doc: ^Html_Doc, sel: Css_Selector) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for _, i in doc.elems do if css_match_from(doc, sel, len(sel.parts) - 1, i) do append(&out, i)
	return out[:]
}
