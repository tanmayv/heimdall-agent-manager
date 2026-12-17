package main

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import hb "odin_test:lib/html_bundle"

// ── Atomic client-side patches (REQ-ART-P3) ─────────────────────────────────
// `artifact patch` decrypts version N locally, applies every operation in order
// to an in-memory copy and only uploads v(N+1) when ALL of them succeed: one
// failing op (a replace_text that matches 0 or >1 times, a missing section or
// JSON path, an invalid bundle) aborts the whole patch and nothing is written.
//
// Ops file: {"ops":[...]} or a bare array. Operations:
//   {"op":"replace_text","old":"…","new":"…"}            exactly one match
//   {"op":"replace_lines","start":A,"end":B,"text":"…"}   1-based, inclusive
//   {"op":"replace_section","heading":"## Setup","text":"…","include_heading":false}
//   {"op":"replace_id_outer","id":"hero","html":"<section id=\"hero\">…</section>"}
//   {"op":"json_patch","patch":[{"op":"replace","path":"/a/b","value":1}, …]}
//   html-bundle only:
//   {"op":"patch_file","path":"index.html","ops":[ <text/html/json ops> ]}
//   {"op":"put_file","path":"img/a.png","content":"…" | "content_base64":"…" | "from_file":"<local path>"}
//   {"op":"delete_file","path":"old.css"}
//   {"op":"rename_file","from":"a.html","to":"b.html"}

Artifact_Patch_Op :: struct {
	op:              string,
	old, new_text:   string, // replace_text
	start, end:      int,    // replace_lines
	heading:         string, // replace_section
	include_heading: bool,
	text:            string, // replace_lines / replace_section body
	id, html:        string, // replace_id_outer
	json_ops:        []Json_Patch_Op,
	path, to:        string, // bundle member ops (rename: path = from)
	data:            []byte, // put_file
	sub_ops:         []Artifact_Patch_Op,
}

ARTIFACT_PATCH_MAX_OPS :: 500

// artifact_patch_ops_parse reads an ops document. from_file paths are read here
// (relative to the working directory), so applying ops stays pure.
artifact_patch_ops_parse :: proc(src: string) -> (ops: []Artifact_Patch_Op, err: string) {
	root, parse_err := jspan_parse(src)
	if parse_err != "" do return nil, fmt.tprintf("ops file: %s", parse_err)
	list := root
	if root.kind == .Object do list = jspan_get(root, "ops")
	if list == nil || list.kind != .Array do return nil, "ops file must be {\"ops\":[...]} or a JSON array of operations"
	return artifact_patch_ops_from_span(src, list, false)
}

@(private = "file")
artifact_patch_ops_from_span :: proc(src: string, list: ^Jspan, nested: bool) -> (ops: []Artifact_Patch_Op, err: string) {
	if len(list.items) == 0 do return nil, "ops list is empty"
	if len(list.items) > ARTIFACT_PATCH_MAX_OPS do return nil, fmt.tprintf("too many ops (%d); the limit is %d", len(list.items), ARTIFACT_PATCH_MAX_OPS)
	out := make([dynamic]Artifact_Patch_Op, context.temp_allocator)
	for item, i in list.items {
		if item.kind != .Object do return nil, fmt.tprintf("ops[%d] must be an object", i)
		op, op_ok := jspan_text(src, jspan_get(item, "op"))
		if !op_ok do return nil, fmt.tprintf("ops[%d] needs a string \"op\"", i)
		o := Artifact_Patch_Op{op = op}
		need_text :: proc(src: string, item: ^Jspan, key: string, i: int, op: string) -> (string, string) {
			v, ok := jspan_text(src, jspan_get(item, key))
			if !ok do return "", fmt.tprintf("ops[%d] %s needs string %q", i, op, key)
			return v, ""
		}
		e: string
		switch op {
		case "replace_text":
			if o.old, e = need_text(src, item, "old", i, op); e != "" do return nil, e
			if o.new_text, e = need_text(src, item, "new", i, op); e != "" do return nil, e
		case "replace_lines":
			s_ok, e_ok: bool
			o.start, s_ok = jspan_int(src, jspan_get(item, "start"))
			o.end, e_ok = jspan_int(src, jspan_get(item, "end"))
			if !s_ok || !e_ok do return nil, fmt.tprintf("ops[%d] replace_lines needs integer \"start\" and \"end\"", i)
			if o.text, e = need_text(src, item, "text", i, op); e != "" do return nil, e
		case "replace_section":
			if o.heading, e = need_text(src, item, "heading", i, op); e != "" do return nil, e
			if o.text, e = need_text(src, item, "text", i, op); e != "" do return nil, e
			if v := jspan_get(item, "include_heading"); v != nil {
				ok: bool
				if o.include_heading, ok = jspan_bool(src, v); !ok do return nil, fmt.tprintf("ops[%d] include_heading must be a boolean", i)
			}
		case "replace_id_outer":
			if o.id, e = need_text(src, item, "id", i, op); e != "" do return nil, e
			if o.html, e = need_text(src, item, "html", i, op); e != "" do return nil, e
		case "json_patch":
			if o.json_ops, e = json_patch_ops_from_span(src, jspan_get(item, "patch")); e != "" do return nil, fmt.tprintf("ops[%d] %s", i, e)
		case "patch_file", "put_file", "delete_file", "rename_file":
			if nested do return nil, fmt.tprintf("ops[%d] %s cannot be nested inside patch_file", i, op)
			if op == "rename_file" {
				if o.path, e = need_text(src, item, "from", i, op); e != "" do return nil, e
				if o.to, e = need_text(src, item, "to", i, op); e != "" do return nil, e
			} else {
				if o.path, e = need_text(src, item, "path", i, op); e != "" do return nil, e
			}
			if op == "patch_file" {
				sub := jspan_get(item, "ops")
				if sub == nil || sub.kind != .Array do return nil, fmt.tprintf("ops[%d] patch_file needs \"ops\": [...]", i)
				if o.sub_ops, e = artifact_patch_ops_from_span(src, sub, true); e != "" do return nil, fmt.tprintf("ops[%d] %s", i, e)
			}
			if op == "put_file" {
				if text, ok := jspan_text(src, jspan_get(item, "content")); ok {
					o.data = transmute([]byte)text
				} else if b64, b64_ok := jspan_text(src, jspan_get(item, "content_base64")); b64_ok {
					decoded, d_err := base64.decode(b64, allocator = context.temp_allocator)
					if d_err != nil do return nil, fmt.tprintf("ops[%d] put_file content_base64 is not valid base64", i)
					o.data = decoded
				} else if from, from_ok := jspan_text(src, jspan_get(item, "from_file")); from_ok {
					data, read_err := os.read_entire_file(from, context.temp_allocator)
					if read_err != nil do return nil, fmt.tprintf("ops[%d] put_file cannot read from_file %q", i, from)
					if len(data) > hb.HTML_BUNDLE_MAX_MEMBER do return nil, fmt.tprintf("ops[%d] put_file %q is %d bytes; the per-member limit is %d (15 MiB)", i, from, len(data), hb.HTML_BUNDLE_MAX_MEMBER)
					o.data = data
				} else {
					return nil, fmt.tprintf("ops[%d] put_file needs \"content\", \"content_base64\" or \"from_file\"", i)
				}
			}
		case:
			return nil, fmt.tprintf("ops[%d] has unknown op %q", i, op)
		}
		append(&out, o)
	}
	return out[:], ""
}

// text_match_count counts every offset where needle occurs, OVERLAPPING ones
// included ("aa" occurs twice in "aaa"), and returns the first offset.
// strings.count skips overlaps, which would let an ambiguous replace_text
// through as a single match.
text_match_count :: proc(text, needle: string) -> (n: int, first: int) {
	first = -1
	if needle == "" do return 0, -1
	from := 0
	for from <= len(text) - len(needle) {
		at := strings.index(text[from:], needle)
		if at < 0 do break
		if first < 0 do first = from + at
		n += 1
		from += at + 1 // one-byte stride: overlapping matches count
	}
	return n, first
}

// artifact_patch_apply_text applies text-level ops to one document (a whole
// artifact or one bundle member) of the given format.
artifact_patch_apply_text :: proc(format: Artifact_Format, content: string, ops: []Artifact_Patch_Op) -> (string, string) {
	text := content
	for o, i in ops {
		switch o.op {
		case "replace_text":
			if o.old == "" do return "", fmt.tprintf("op %d replace_text: \"old\" must not be empty", i)
			n, at := text_match_count(text, o.old)
			if n == 0 do return "", fmt.tprintf("op %d replace_text: text not found (0 matches); nothing was changed", i)
			if n > 1 do return "", fmt.tprintf("op %d replace_text: text matches %d times; include more surrounding context so it matches exactly once (nothing was changed)", i, n)
			text = strings.concatenate({text[:at], o.new_text, text[at + len(o.old):]}, context.temp_allocator)
		case "replace_lines":
			next, err := text_splice_lines(text, o.start, o.end, o.text)
			if err != "" do return "", fmt.tprintf("op %d replace_lines: %s", i, err)
			text = next
		case "replace_section":
			h, err := md_find_section(text, o.heading)
			if err != "" do return "", fmt.tprintf("op %d replace_section: %s", i, err)
			first := h.line if o.include_heading else h.line + 1
			next, splice_err := text_splice_lines(text, first, h.end_line, o.text)
			if splice_err != "" do return "", fmt.tprintf("op %d replace_section: %s", i, splice_err)
			text = next
		case "replace_id_outer":
			if format != .Html do return "", fmt.tprintf("op %d replace_id_outer only applies to HTML", i)
			s, e, err := html_find_id_outer(text, o.id)
			if err != "" do return "", fmt.tprintf("op %d replace_id_outer: %s", i, err)
			text = strings.concatenate({text[:s], o.html, text[e:]}, context.temp_allocator)
		case "json_patch":
			if format != .Json do return "", fmt.tprintf("op %d json_patch only applies to JSON", i)
			next, err := json_patch_apply(text, o.json_ops)
			if err != "" do return "", fmt.tprintf("op %d %s", i, err)
			text = next
		case "patch_file", "put_file", "delete_file", "rename_file":
			return "", fmt.tprintf("op %d %s only applies to html-bundle artifacts", i, o.op)
		case:
			return "", fmt.tprintf("op %d: unknown op %q", i, o.op)
		}
	}
	return text, ""
}

@(private = "file")
Bundle_Work :: struct {
	data:    []byte,
	deleted: bool,
}

// artifact_patch_apply_bundle applies member ops to an html-bundle ZIP. Members
// that no op touches are carried over byte-for-byte (hb.html_bundle_rewrite) and
// the result is re-validated as a whole bundle: manifest, entrypoint, type
// allowlist, path grammar, entry count and the 15 MiB / 50 MiB limits.
artifact_patch_apply_bundle :: proc(content: string, ops: []Artifact_Patch_Op) -> (string, string) {
	archive, parse_err := hb.html_bundle_parse_zip(transmute([]byte)content)
	if parse_err != "" do return "", fmt.tprintf("html-bundle: %s", parse_err)
	in_archive := make(map[string]hb.Html_Bundle_Member, allocator = context.temp_allocator)
	for m in archive.members do if !m.is_dir do in_archive[m.path] = m
	work := make(map[string]Bundle_Work, allocator = context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)

	exists :: proc(work: map[string]Bundle_Work, in_archive: map[string]hb.Html_Bundle_Member, path: string) -> bool {
		if w, touched := work[path]; touched do return !w.deleted
		return path in in_archive
	}
	current :: proc(archive: ^hb.Html_Bundle_Archive, work: map[string]Bundle_Work, in_archive: map[string]hb.Html_Bundle_Member, path: string) -> ([]byte, string) {
		if w, touched := work[path]; touched {
			if w.deleted do return nil, fmt.tprintf("html-bundle has no file %q", path)
			return w.data, ""
		}
		m, ok := in_archive[path]
		if !ok do return nil, fmt.tprintf("html-bundle has no file %q (paths are case-sensitive)", path)
		return hb.html_bundle_read_member(archive, m, context.temp_allocator)
	}
	touch :: proc(work: ^map[string]Bundle_Work, order: ^[dynamic]string, path: string, w: Bundle_Work) {
		if !(path in work^) do append(order, path)
		work^[path] = w
	}
	member_ok :: proc(path: string) -> string {
		if reason := hb.html_bundle_validate_path(path); reason != "" do return fmt.tprintf("%s: %q", reason, path)
		if strings.has_suffix(path, "/") do return fmt.tprintf("%q names a directory, not a file", path)
		if hb.html_bundle_is_nested_archive(path) do return fmt.tprintf("member %q is a nested archive; nested archives are not allowed", path)
		if !hb.html_bundle_member_type_allowed(path) do return hb.html_bundle_unsupported_type_error(path)
		return ""
	}

	for o, i in ops {
		switch o.op {
		case "patch_file":
			data, err := current(&archive, work, in_archive, o.path)
			if err != "" do return "", fmt.tprintf("op %d patch_file: %s", i, err)
			next, apply_err := artifact_patch_apply_text(artifact_format_for_member(o.path), string(data), o.sub_ops)
			if apply_err != "" do return "", fmt.tprintf("op %d patch_file %q: %s", i, o.path, apply_err)
			touch(&work, &order, o.path, Bundle_Work{data = transmute([]byte)next})
		case "put_file":
			if reason := member_ok(o.path); reason != "" do return "", fmt.tprintf("op %d put_file: %s", i, reason)
			if len(o.data) > hb.HTML_BUNDLE_MAX_MEMBER do return "", fmt.tprintf("op %d put_file %q is %d bytes; the per-member limit is %d (15 MiB)", i, o.path, len(o.data), hb.HTML_BUNDLE_MAX_MEMBER)
			touch(&work, &order, o.path, Bundle_Work{data = o.data})
		case "delete_file":
			if o.path == hb.HTML_BUNDLE_MANIFEST do return "", fmt.tprintf("op %d delete_file: %s cannot be deleted", i, hb.HTML_BUNDLE_MANIFEST)
			if !exists(work, in_archive, o.path) do return "", fmt.tprintf("op %d delete_file: html-bundle has no file %q", i, o.path)
			touch(&work, &order, o.path, Bundle_Work{deleted = true})
		case "rename_file":
			if o.path == hb.HTML_BUNDLE_MANIFEST || o.to == hb.HTML_BUNDLE_MANIFEST do return "", fmt.tprintf("op %d rename_file: %s cannot be renamed or replaced", i, hb.HTML_BUNDLE_MANIFEST)
			if reason := member_ok(o.to); reason != "" do return "", fmt.tprintf("op %d rename_file: %s", i, reason)
			if exists(work, in_archive, o.to) do return "", fmt.tprintf("op %d rename_file: %q already exists", i, o.to)
			data, err := current(&archive, work, in_archive, o.path)
			if err != "" do return "", fmt.tprintf("op %d rename_file: %s", i, err)
			touch(&work, &order, o.path, Bundle_Work{deleted = true})
			touch(&work, &order, o.to, Bundle_Work{data = data})
		case:
			return "", fmt.tprintf("op %d %s: html-bundle artifacts take patch_file, put_file, delete_file or rename_file (wrap text edits in patch_file)", i, o.op)
		}
	}

	changes := make([dynamic]hb.Html_Bundle_Change, context.temp_allocator)
	for path in order {
		w := work[path]
		m, was_there := in_archive[path]
		if w.deleted {
			if was_there do append(&changes, hb.Html_Bundle_Change{path = path, delete = true})
			continue
		}
		if was_there {
			// An edit that restores the original bytes leaves the member untouched.
			original, read_err := hb.html_bundle_read_member(&archive, m, context.temp_allocator)
			if read_err == "" && string(original) == string(w.data) do continue
		}
		append(&changes, hb.Html_Bundle_Change{path = path, data = w.data})
	}
	if len(changes) == 0 do return content, ""
	out, rewrite_err := hb.html_bundle_rewrite(&archive, changes[:], context.temp_allocator)
	if rewrite_err != "" do return "", fmt.tprintf("html-bundle: %s", rewrite_err)
	validated, validate_err := hb.html_bundle_from_zip(out, "", context.temp_allocator)
	if validate_err != "" do return "", fmt.tprintf("html-bundle: patched bundle is invalid: %s", validate_err)
	if len(validated.zip) != len(out) do return "", "html-bundle: patched bundle lost its manifest"
	return string(out), ""
}

// artifact_patch_apply dispatches on the artifact format.
artifact_patch_apply :: proc(format: Artifact_Format, content: string, ops: []Artifact_Patch_Op) -> (string, string) {
	if format == .Bundle do return artifact_patch_apply_bundle(content, ops)
	return artifact_patch_apply_text(format, content, ops)
}

// artifact_patch_ops_from_flags builds one op from the shorthand flags:
//   --replace <old> --with <new> | --lines A-B --with <text> |
//   --section <heading> --with <text> | --element-id <id> --with <html>
// (--with-file <path> instead of --with), wrapped in patch_file when --file
// <member> names an html-bundle member.
artifact_patch_ops_from_flags :: proc(args: []string) -> (ops: []Artifact_Patch_Op, err: string) {
	with := option_value(args, "--with", "")
	has_with := has_flag(args, "--with")
	if wf := option_value(args, "--with-file", ""); wf != "" {
		if has_with do return nil, "use --with or --with-file, not both"
		data, read_err := os.read_entire_file(wf, context.temp_allocator)
		if read_err != nil do return nil, fmt.tprintf("cannot read --with-file %q", wf)
		with = string(data)
		has_with = true
	}
	selectors := 0
	o: Artifact_Patch_Op
	if has_flag(args, "--replace") {
		selectors += 1
		o = Artifact_Patch_Op{op = "replace_text", old = option_value(args, "--replace", ""), new_text = with}
	}
	if r := option_value(args, "--lines", ""); r != "" {
		selectors += 1
		a, b, range_err := parse_line_range(r, max(int))
		if range_err != "" || b == max(int) do return nil, fmt.tprintf("--lines %q must be A-B (or A) for patch", r)
		o = Artifact_Patch_Op{op = "replace_lines", start = a, end = b, text = with}
	}
	if s := option_value(args, "--section", ""); s != "" {
		selectors += 1
		o = Artifact_Patch_Op{op = "replace_section", heading = s, text = with, include_heading = has_flag(args, "--include-heading")}
	}
	if id := option_value(args, "--element-id", ""); id != "" {
		selectors += 1
		o = Artifact_Patch_Op{op = "replace_id_outer", id = id, html = with}
	}
	if selectors == 0 do return nil, "patch needs --ops-file <json>, or one of --replace/--lines/--section/--element-id with --with <text>"
	if selectors > 1 do return nil, "give exactly one of --replace, --lines, --section or --element-id (use --ops-file for several edits)"
	if !has_with do return nil, "patch needs --with <text> (or --with-file <path>); --with '' deletes"
	out := make([]Artifact_Patch_Op, 1, context.temp_allocator)
	if member := option_value(args, "--file", ""); member != "" {
		sub := make([]Artifact_Patch_Op, 1, context.temp_allocator)
		sub[0] = o
		out[0] = Artifact_Patch_Op{op = "patch_file", path = member, sub_ops = sub}
	} else {
		out[0] = o
	}
	return out, ""
}
