package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import hb "odin_test:lib/html_bundle"

// ── Outline and scoped reads (REQ-ART-P1/P2) ────────────────────────────────
// Everything here runs on DECRYPTED content inside ham-ctl: the Hub only ever
// stores the sealed payload, so structure can only be derived client-side. The
// procs are pure (no I/O) so tests drive them directly.

ARTIFACT_OUTLINE_MAX_LANDMARKS :: 200 // per HTML file
ARTIFACT_OUTLINE_MAX_JSON_PATHS :: 300
ARTIFACT_OUTLINE_JSON_DEPTH :: 2

// ── Artifact references ─────────────────────────────────────────────────────

// artifact_ref_parse accepts `art_x`, `artifact://art_x` and `artifact://art_x@vN`
// (REQ-ART-V5) and returns the id plus the pinned version (0 = none).
artifact_ref_parse :: proc(raw: string) -> (id: string, version: int, err: string) {
	s := strings.trim_space(raw)
	s = strings.trim_prefix(s, "artifact://")
	if at := strings.last_index_byte(s, '@'); at >= 0 {
		v := s[at + 1:]
		s = s[:at]
		n, ok := artifact_version_arg(v)
		if !ok || n < 1 do return "", 0, fmt.tprintf("invalid version %q in artifact reference %q (use @vN)", v, raw)
		version = n
	}
	if s == "" do return "", 0, fmt.tprintf("artifact reference %q has no id", raw)
	return s, version, ""
}

// artifact_version_arg parses N or vN (N >= 1).
artifact_version_arg :: proc(raw: string) -> (int, bool) {
	s := strings.trim_space(raw)
	if len(s) > 1 && (s[0] == 'v' || s[0] == 'V') do s = s[1:]
	if s == "" do return 0, false
	for c in s do if c < '0' || c > '9' do return 0, false
	n, ok := strconv.parse_int(s, 10)
	return n, ok && n >= 1
}

// artifact_ref_with_version merges an @vN pin with a --version flag; they must
// agree when both are given.
artifact_ref_with_version :: proc(raw, flag_version: string) -> (id: string, version: int, err: string) {
	id, version, err = artifact_ref_parse(raw)
	if err != "" do return
	if strings.trim_space(flag_version) == "" do return
	n, ok := artifact_version_arg(flag_version)
	if !ok do return "", 0, fmt.tprintf("--version %q must be a positive version number (N or vN)", flag_version)
	if version != 0 && version != n do return "", 0, fmt.tprintf("%q pins v%d but --version is %d", raw, version, n)
	return id, n, ""
}

// ── Lines ───────────────────────────────────────────────────────────────────

// text_line_starts returns the byte offset of every line start. A trailing
// newline does not open an extra (empty) line.
text_line_starts :: proc(text: string) -> []int {
	starts := make([dynamic]int, context.temp_allocator)
	if len(text) == 0 do return starts[:]
	append(&starts, 0)
	for i in 0 ..< len(text) {
		if text[i] == '\n' && i + 1 < len(text) do append(&starts, i + 1)
	}
	return starts[:]
}

text_line_count :: proc(text: string) -> int { return len(text_line_starts(text)) }

// text_lines_span is the byte span of lines a..b (1-based, inclusive), including
// the final newline of line b.
text_lines_span :: proc(text: string, a, b: int) -> (start, end: int, err: string) {
	starts := text_line_starts(text)
	n := len(starts)
	if a < 1 || b < a || b > n do return 0, 0, fmt.tprintf("line range %d-%d is outside 1-%d", a, b, n)
	start = starts[a - 1]
	end = starts[b] if b < n else len(text)
	return start, end, ""
}

// parse_line_range reads "A-B", "A" or "A-" (to the end).
parse_line_range :: proc(raw: string, total: int) -> (a, b: int, err: string) {
	s := strings.trim_space(raw)
	dash := strings.index_byte(s, '-')
	left, right := s, s
	if dash >= 0 { left = s[:dash]; right = s[dash + 1:] }
	ok_a, ok_b: bool
	a, ok_a = strconv.parse_int(strings.trim_space(left), 10)
	if dash >= 0 && strings.trim_space(right) == "" {
		b, ok_b = total, true
	} else {
		b, ok_b = strconv.parse_int(strings.trim_space(right), 10)
	}
	if !ok_a || !ok_b || a < 1 || b < a do return 0, 0, fmt.tprintf("--lines %q must be A-B with 1 <= A <= B", raw)
	return a, b, ""
}

// text_splice_lines replaces lines a..b (1-based, inclusive; b = a-1 inserts
// before line a) with replacement. A replacement without a final newline gets
// one when the replaced lines had one, so the following line is never joined.
text_splice_lines :: proc(text: string, a, b: int, replacement: string) -> (string, string) {
	starts := text_line_starts(text)
	n := len(starts)
	start, end: int
	if b == a - 1 {
		if a < 1 || a > n + 1 do return "", fmt.tprintf("cannot insert at line %d (document has %d lines)", a, n)
		start = starts[a - 1] if a <= n else len(text)
		end = start
	} else {
		s, e, err := text_lines_span(text, a, b)
		if err != "" do return "", err
		start, end = s, e
	}
	repl := replacement
	if repl != "" && !strings.has_suffix(repl, "\n") && (end > start && text[end - 1] == '\n' || end == start && start < len(text)) {
		repl = strings.concatenate({repl, "\n"}, context.temp_allocator)
	}
	if start == len(text) && start > 0 && text[start - 1] != '\n' && repl != "" {
		repl = strings.concatenate({"\n", repl}, context.temp_allocator)
	}
	return strings.concatenate({text[:start], repl, text[end:]}, context.temp_allocator), ""
}

// ── Markdown headings and sections ──────────────────────────────────────────

Md_Heading :: struct {
	level:    int,
	title:    string,
	line:     int, // heading line (1-based)
	end_line: int, // last line of its section (inclusive)
}

// md_headings lists ATX headings (`#`..`######`) outside fenced code blocks, each
// with the line range of its section (up to the next heading of the same or a
// higher level).
md_headings :: proc(text: string) -> []Md_Heading {
	out := make([dynamic]Md_Heading, context.temp_allocator)
	starts := text_line_starts(text)
	fence := ""
	for s, i in starts {
		e := starts[i + 1] if i + 1 < len(starts) else len(text)
		line := strings.trim_right(text[s:e], "\r\n")
		indent := 0
		for indent < len(line) && indent < 4 && line[indent] == ' ' do indent += 1
		body := line[indent:]
		if indent <= 3 && (strings.has_prefix(body, "```") || strings.has_prefix(body, "~~~")) {
			marker := body[:3]
			if fence == "" do fence = marker
			else if marker == fence do fence = ""
			continue
		}
		if fence != "" || indent > 3 do continue
		level := 0
		for level < len(body) && body[level] == '#' do level += 1
		if level < 1 || level > 6 do continue
		if level < len(body) && body[level] != ' ' && body[level] != '\t' do continue
		title := strings.trim_space(body[level:])
		// A closing sequence of #s is not part of the title.
		closed := strings.trim_right(title, "#")
		if closed != title && (closed == "" || strings.has_suffix(closed, " ") || strings.has_suffix(closed, "\t")) do title = strings.trim_space(closed)
		append(&out, Md_Heading{level = level, title = title, line = i + 1})
	}
	total := len(starts)
	for &h, i in out {
		h.end_line = total
		for j in i + 1 ..< len(out) {
			if out[j].level <= h.level { h.end_line = out[j].line - 1; break }
		}
	}
	return out[:]
}

// md_find_section resolves "Title" or "## Title" to exactly one heading; zero
// or several matches fail closed with the candidates' lines.
md_find_section :: proc(text, query: string) -> (Md_Heading, string) {
	q := strings.trim_space(query)
	want_level := 0
	for want_level < len(q) && q[want_level] == '#' do want_level += 1
	if want_level > 0 do q = strings.trim_space(q[want_level:])
	if q == "" do return {}, "--section needs a heading title"
	matches := make([dynamic]Md_Heading, context.temp_allocator)
	for h in md_headings(text) {
		if h.title == q && (want_level == 0 || h.level == want_level) do append(&matches, h)
	}
	if len(matches) == 1 do return matches[0], ""
	if len(matches) == 0 do return {}, fmt.tprintf("section %q not found (0 matching headings; run `artifact outline`)", query)
	lines := make([dynamic]string, context.temp_allocator)
	for m in matches do append(&lines, fmt.tprintf("%d", m.line))
	return {}, fmt.tprintf("section %q is ambiguous: %d headings match (lines %s); qualify it with its level (e.g. '## %s') or use --lines", query, len(matches), strings.join(lines[:], ", ", context.temp_allocator), q)
}

// ── HTML tags (landmarks, replace_id_outer) ─────────────────────────────────

Html_Tag :: struct {
	name:         string, // lowercase
	start, end:   int,    // '<' .. one past '>'
	closing:      bool,
	self_closing: bool,
}

HTML_VOID_ELEMENTS :: [?]string{"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}

html_is_void :: proc(name: string) -> bool {
	voids := HTML_VOID_ELEMENTS
	for v in voids do if v == name do return true
	return false
}

@(private = "file")
html_name_char :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == ':' || c == '_'
}

// html_next_tag finds the next element tag at or after i, skipping comments,
// doctypes and the raw text of script/style/textarea/title.
html_next_tag :: proc(src: string, i: int) -> (tag: Html_Tag, next: int, ok: bool) {
	j := i
	for j < len(src) {
		lt := strings.index_byte(src[j:], '<')
		if lt < 0 do return {}, len(src), false
		j += lt
		rest := src[j:]
		if strings.has_prefix(rest, "<!--") {
			close := strings.index(rest[4:], "-->")
			if close < 0 do return {}, len(src), false
			j += 4 + close + 3
			continue
		}
		if strings.has_prefix(rest, "<!") || strings.has_prefix(rest, "<?") {
			gt := strings.index_byte(rest, '>')
			if gt < 0 do return {}, len(src), false
			j += gt + 1
			continue
		}
		closing := len(rest) > 1 && rest[1] == '/'
		name_at := 2 if closing else 1
		if name_at >= len(rest) || !((rest[name_at] >= 'a' && rest[name_at] <= 'z') || (rest[name_at] >= 'A' && rest[name_at] <= 'Z')) {
			j += 1
			continue
		}
		k := name_at
		for k < len(rest) && html_name_char(rest[k]) do k += 1
		name := strings.to_lower(rest[name_at:k], context.temp_allocator)
		// Scan to the closing '>' honouring quoted attribute values.
		quote: byte = 0
		for k < len(rest) {
			c := rest[k]
			if quote != 0 {
				if c == quote do quote = 0
			} else if c == '"' || c == '\'' {
				quote = c
			} else if c == '>' {
				break
			}
			k += 1
		}
		if k >= len(rest) do return {}, len(src), false
		tag = Html_Tag{name = name, start = j, end = j + k + 1, closing = closing, self_closing = !closing && k > 0 && rest[k - 1] == '/'}
		next = tag.end
		if !closing && (name == "script" || name == "style" || name == "textarea" || name == "title") {
			lower := strings.to_lower(src[next:], context.temp_allocator)
			if close := strings.index(lower, strings.concatenate({"</", name}, context.temp_allocator)); close >= 0 do next += close
			else do next = len(src)
		}
		return tag, next, true
	}
	return {}, len(src), false
}

Html_Attr :: struct { name, value: string }

// html_tag_attrs parses the attributes of an opening tag.
html_tag_attrs :: proc(src: string, tag: Html_Tag) -> []Html_Attr {
	out := make([dynamic]Html_Attr, context.temp_allocator)
	s := src[tag.start + 1:tag.end - 1]
	i := 0
	for i < len(s) && html_name_char(s[i]) do i += 1 // tag name
	for i < len(s) {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r' || s[i] == '/') do i += 1
		if i >= len(s) do break
		ns := i
		for i < len(s) && s[i] != '=' && s[i] != ' ' && s[i] != '\t' && s[i] != '\n' && s[i] != '\r' && s[i] != '/' && s[i] != '>' do i += 1
		if i == ns { i += 1; continue }
		name := strings.to_lower(s[ns:i], context.temp_allocator)
		for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') do i += 1
		value := ""
		if i < len(s) && s[i] == '=' {
			i += 1
			for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') do i += 1
			if i < len(s) && (s[i] == '"' || s[i] == '\'') {
				q := s[i]
				i += 1
				vs := i
				for i < len(s) && s[i] != q do i += 1
				value = s[vs:i]
				if i < len(s) do i += 1
			} else {
				vs := i
				for i < len(s) && s[i] != ' ' && s[i] != '\t' && s[i] != '\n' && s[i] != '\r' && s[i] != '>' do i += 1
				value = s[vs:i]
			}
		}
		append(&out, Html_Attr{name = name, value = value})
	}
	return out[:]
}

html_attr :: proc(attrs: []Html_Attr, name: string) -> (string, bool) {
	for a in attrs do if a.name == name do return a.value, true
	return "", false
}

// html_find_id_outer returns the outer-HTML span of the one element whose id is
// id. Zero or several matches, or a missing close tag, fail closed.
html_find_id_outer :: proc(src, id: string) -> (start, end: int, err: string) {
	found := make([dynamic]Html_Tag, context.temp_allocator)
	i := 0
	for {
		tag, next, ok := html_next_tag(src, i)
		if !ok do break
		i = next
		if tag.closing do continue
		if v, has := html_attr(html_tag_attrs(src, tag), "id"); has && v == id do append(&found, tag)
	}
	if len(found) == 0 do return 0, 0, fmt.tprintf("no element has id=%q", id)
	if len(found) > 1 do return 0, 0, fmt.tprintf("id=%q matches %d elements; ids must be unique to patch by id", id, len(found))
	open := found[0]
	if open.self_closing || html_is_void(open.name) do return open.start, open.end, ""
	depth := 1
	i = open.end
	for {
		tag, next, ok := html_next_tag(src, i)
		if !ok do break
		i = next
		if tag.name != open.name do continue
		if tag.closing {
			depth -= 1
			if depth == 0 do return open.start, tag.end, ""
		} else if !tag.self_closing {
			depth += 1
		}
	}
	return 0, 0, fmt.tprintf("element <%s id=%q> has no matching </%s>", open.name, id, open.name)
}

// html_landmarks lists elements carrying an id or data-* attributes, with line.
html_landmarks :: proc(src: string, limit: int) -> (lines: []string, total: int) {
	out := make([dynamic]string, context.temp_allocator)
	starts := text_line_starts(src)
	i := 0
	for {
		tag, next, ok := html_next_tag(src, i)
		if !ok do break
		i = next
		if tag.closing do continue
		attrs := html_tag_attrs(src, tag)
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, tag.name)
		has := false
		if v, ok_id := html_attr(attrs, "id"); ok_id && v != "" { strings.write_byte(&b, '#'); strings.write_string(&b, v); has = true }
		for a in attrs {
			if !strings.has_prefix(a.name, "data-") do continue
			v := a.value
			if len(v) > 40 do v = strings.concatenate({v[:40], "…"}, context.temp_allocator)
			fmt.sbprintf(&b, "[%s=%q]", a.name, v)
			has = true
		}
		if !has do continue
		total += 1
		if len(out) >= limit do continue
		line, _ := slice.binary_search(starts, tag.start)
		if line >= len(starts) || starts[line] != tag.start do line -= 1
		append(&out, fmt.tprintf("L%d %s", line + 1, strings.to_string(b)))
	}
	return out[:], total
}

// ── Kinds ───────────────────────────────────────────────────────────────────

Artifact_Format :: enum { Text, Markdown, Json, Html, Bundle }

// artifact_format picks how outline/read/patch interpret content: kind and
// content type first, then the bytes (a ZIP is a bundle).
artifact_format :: proc(kind, content_type, content: string) -> Artifact_Format {
	k := strings.to_lower(kind, context.temp_allocator)
	ct := strings.to_lower(content_type, context.temp_allocator)
	if k == hb.HTML_BUNDLE_KIND || (ct == hb.HTML_BUNDLE_CONTENT_TYPE && strings.has_prefix(content, "PK\x03\x04")) do return .Bundle
	if k == "json" || strings.contains(ct, "json") do return .Json
	if k == "html" || strings.contains(ct, "text/html") do return .Html
	if k == "markdown" || k == "md" || strings.contains(ct, "markdown") do return .Markdown
	return .Text
}

artifact_format_for_member :: proc(path: string) -> Artifact_Format {
	lower := strings.to_lower(path, context.temp_allocator)
	if hb.html_bundle_is_html(lower) do return .Html
	if strings.has_suffix(lower, ".json") || strings.has_suffix(lower, ".webmanifest") || strings.has_suffix(lower, ".map") do return .Json
	if strings.has_suffix(lower, ".md") do return .Markdown
	return .Text
}

artifact_human_size :: proc(n: int) -> string {
	if n < 1024 do return fmt.tprintf("%d B", n)
	if n < 1024 * 1024 do return fmt.tprintf("%.1f KB", f64(n) / 1024)
	return fmt.tprintf("%.1f MB", f64(n) / (1024 * 1024))
}

// ── Outline ─────────────────────────────────────────────────────────────────

outline_markdown :: proc(b: ^strings.Builder, text: string, indent: string) {
	for h in md_headings(text) {
		fmt.sbprintf(b, "%sL%d-%d %s %s\n", indent, h.line, h.end_line, strings.repeat("#", h.level, context.temp_allocator), h.title)
	}
}

@(private = "file")
outline_json_node :: proc(b: ^strings.Builder, src: string, starts: []int, node: ^Jspan, path: string, depth: int, count: ^int) {
	if count^ >= ARTIFACT_OUTLINE_MAX_JSON_PATHS do return
	line_of :: proc(starts: []int, at: int) -> int {
		i, found := slice.binary_search(starts, at)
		if !found do i -= 1
		return i + 1
	}
	shape := ""
	#partial switch node.kind {
	case .Object: shape = strings.concatenate({"object{", fmt.tprintf("%d", len(node.members)), "}"}, context.temp_allocator) // no braces in fmt formats
	case .Array: shape = fmt.tprintf("array[%d]", len(node.items))
	case: shape = strings.to_lower(fmt.tprintf("%v", node.kind), context.temp_allocator)
	}
	if path != "" {
		a, z := line_of(starts, node.start), line_of(starts, max(node.end - 1, node.start))
		where_ := fmt.tprintf("L%d", a) if a == z else fmt.tprintf("L%d-%d", a, z)
		fmt.sbprintf(b, "%s %s %s\n", where_, path, shape)
		count^ += 1
	}
	if depth >= ARTIFACT_OUTLINE_JSON_DEPTH || node.kind != .Object do return
	for m in node.members {
		esc, _ := strings.replace_all(m.key, "~", "~0", context.temp_allocator)
		esc, _ = strings.replace_all(esc, "/", "~1", context.temp_allocator)
		outline_json_node(b, src, starts, m.value, strings.concatenate({path, "/", esc}, context.temp_allocator), depth + 1, count)
	}
}

outline_json :: proc(b: ^strings.Builder, text: string) -> string {
	root, err := jspan_parse(text)
	if err != "" do return err
	count := 0
	if root.kind == .Array do fmt.sbprintf(b, "/ array[%d]\n", len(root.items))
	outline_json_node(b, text, text_line_starts(text), root, "", 0, &count)
	if count >= ARTIFACT_OUTLINE_MAX_JSON_PATHS do fmt.sbprintf(b, "… (first %d paths)\n", ARTIFACT_OUTLINE_MAX_JSON_PATHS)
	return ""
}

outline_html :: proc(b: ^strings.Builder, text: string, indent: string) {
	marks, total := html_landmarks(text, ARTIFACT_OUTLINE_MAX_LANDMARKS)
	for m in marks do fmt.sbprintf(b, "%s%s\n", indent, m)
	if total > len(marks) do fmt.sbprintf(b, "%s… %d more landmarks\n", indent, total - len(marks))
}

// artifact_outline renders the compact structural outline of decrypted content.
// header names the artifact (e.g. "art_x@v3"); the raw content is never printed.
artifact_outline :: proc(header: string, format: Artifact_Format, content: string) -> (string, string) {
	b := strings.builder_make(context.temp_allocator)
	switch format {
	case .Bundle:
		archive, parse_err := hb.html_bundle_parse_zip(transmute([]byte)content)
		if parse_err != "" do return "", fmt.tprintf("html-bundle: %s", parse_err)
		entry := ""
		files := 0
		for m in archive.members do if !m.is_dir do files += 1
		for m in archive.members {
			if m.path != hb.HTML_BUNDLE_MANIFEST do continue
			data, read_err := hb.html_bundle_read_member(&archive, m, context.temp_allocator)
			if read_err == "" do entry, _ = hb.html_bundle_parse_manifest(data)
		}
		fmt.sbprintf(&b, "%s html-bundle %s, %d files, entrypoint %s\n", header, artifact_human_size(len(content)), files, entry)
		for m in archive.members {
			if m.is_dir do continue
			fmt.sbprintf(&b, "%s  %s\n", m.path, artifact_human_size(m.size))
			mf := artifact_format_for_member(m.path)
			if mf != .Html && mf != .Markdown do continue
			data, read_err := hb.html_bundle_read_member(&archive, m, context.temp_allocator)
			if read_err != "" do return "", fmt.tprintf("html-bundle: %s", read_err)
			fmt.sbprintf(&b, "  L1-%d\n", text_line_count(string(data)))
			if mf == .Html do outline_html(&b, string(data), "  ")
			else do outline_markdown(&b, string(data), "  ")
		}
	case .Markdown, .Text:
		fmt.sbprintf(&b, "%s %s %s, %d lines\n", header, "markdown" if format == .Markdown else "text", artifact_human_size(len(content)), text_line_count(content))
		outline_markdown(&b, content, "")
	case .Json:
		fmt.sbprintf(&b, "%s json %s, %d lines\n", header, artifact_human_size(len(content)), text_line_count(content))
		if err := outline_json(&b, content); err != "" do return "", err
	case .Html:
		fmt.sbprintf(&b, "%s html %s, %d lines\n", header, artifact_human_size(len(content)), text_line_count(content))
		outline_html(&b, content, "")
	}
	return strings.to_string(b), ""
}

// ── Scoped reads ────────────────────────────────────────────────────────────

Artifact_Read_Scope :: struct {
	lines:   string, // "A-B"
	section: string, // heading
	member:  string, // html-bundle file
}

// artifact_bundle_member returns one member's bytes.
artifact_bundle_member :: proc(content, member: string) -> (string, string) {
	archive, parse_err := hb.html_bundle_parse_zip(transmute([]byte)content)
	if parse_err != "" do return "", fmt.tprintf("html-bundle: %s", parse_err)
	for m in archive.members {
		if m.path != member || m.is_dir do continue
		data, read_err := hb.html_bundle_read_member(&archive, m, context.temp_allocator)
		if read_err != "" do return "", fmt.tprintf("html-bundle: %s", read_err)
		return string(data), ""
	}
	return "", fmt.tprintf("html-bundle has no file %q (paths are case-sensitive; run `artifact outline`)", member)
}

// artifact_read_slice returns only the requested part of decrypted content.
artifact_read_slice :: proc(format: Artifact_Format, content: string, scope: Artifact_Read_Scope) -> (string, string) {
	text := content
	if scope.member != "" {
		if format != .Bundle do return "", "--file <member> only applies to html-bundle artifacts"
		member, err := artifact_bundle_member(content, scope.member)
		if err != "" do return "", err
		text = member
	} else if format == .Bundle && (scope.lines != "" || scope.section != "") {
		return "", "html-bundle reads need --file <member> (see `artifact outline`)"
	}
	if scope.lines != "" && scope.section != "" do return "", "use --lines or --section, not both"
	if scope.section != "" {
		h, err := md_find_section(text, scope.section)
		if err != "" do return "", err
		s, e, span_err := text_lines_span(text, h.line, h.end_line)
		if span_err != "" do return "", span_err
		return text[s:e], ""
	}
	if scope.lines != "" {
		total := text_line_count(text)
		a, b, err := parse_line_range(scope.lines, total)
		if err != "" do return "", err
		if a > total do return "", fmt.tprintf("--lines %s starts past the end (%d lines)", scope.lines, total)
		s, e, span_err := text_lines_span(text, a, min(b, total))
		if span_err != "" do return "", span_err
		return text[s:e], ""
	}
	return text, ""
}
