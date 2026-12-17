package main

import "core:encoding/endian"
import "core:hash"
import "core:strings"
import "core:testing"
import hb "odin_test:lib/html_bundle"

// ── REQ-ART-P1..P3: outline, scoped reads and atomic patches (pure) ─────────

PATCH_TEST_MD :: "# Title\nintro\n## Setup\nstep 1\n```sh\n## not a heading\n```\n## Usage\nuse it\n### Details\nmore\n## Setup\ndup\n"
// lines:          1        2     3        4      5      6                 7    8        9      10           11   12       13

@(private = "file")
one_op :: proc(o: Artifact_Patch_Op) -> []Artifact_Patch_Op {
	out := make([]Artifact_Patch_Op, 1, context.temp_allocator)
	out[0] = o
	return out
}

@(test)
test_artifact_ref_parse_forms :: proc(t: ^testing.T) {
	id, v, err := artifact_ref_parse("art_abc")
	testing.expect_value(t, id, "art_abc"); testing.expect_value(t, v, 0); testing.expect_value(t, err, "")
	id, v, err = artifact_ref_parse("artifact://art_abc@v7")
	testing.expect_value(t, id, "art_abc"); testing.expect_value(t, v, 7); testing.expect_value(t, err, "")
	id, v, err = artifact_ref_parse("artifact://art_abc")
	testing.expect_value(t, id, "art_abc"); testing.expect_value(t, v, 0)
	_, _, err = artifact_ref_parse("artifact://art_abc@vx")
	testing.expect(t, err != "", "@vx is rejected")
	_, _, err = artifact_ref_parse("art_abc@v0")
	testing.expect(t, err != "", "@v0 is rejected")
	id, v, err = artifact_ref_with_version("art_abc", "v3")
	testing.expect_value(t, v, 3); testing.expect_value(t, err, "")
	id, v, err = artifact_ref_with_version("artifact://art_abc@v3", "3")
	testing.expect_value(t, v, 3); testing.expect_value(t, err, "")
	_, _, err = artifact_ref_with_version("artifact://art_abc@v3", "4")
	testing.expect(t, strings.contains(err, "pins v3"), "a disagreeing --version is rejected")
}

@(test)
test_artifact_replace_text_exactly_one_match :: proc(t: ^testing.T) {
	src := "alpha beta gamma beta\n"
	out, err := artifact_patch_apply_text(.Text, src, one_op({op = "replace_text", old = "alpha", new_text = "ALPHA"}))
	testing.expect_value(t, err, "")
	testing.expect_value(t, out, "ALPHA beta gamma beta\n")

	// Fail closed: zero matches and several matches both abort with no output.
	out, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_text", old = "delta", new_text = "x"}))
	testing.expect(t, strings.contains(err, "0 matches"), err)
	testing.expect_value(t, out, "")
	out, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_text", old = "beta", new_text = "x"}))
	testing.expect(t, strings.contains(err, "matches 2 times"), err)
	testing.expect_value(t, out, "")
	// Overlapping occurrences are ambiguous too: "aa" sits at offsets 0 and 1 of
	// "aaa" (strings.count would report 1 and let the edit through).
	for c in ([][2]string{{"aaa", "aa"}, {"x\n\n\ny", "\n\n"}, {"a === b", "=="}}) {
		out, err = artifact_patch_apply_text(.Text, c[0], one_op({op = "replace_text", old = c[1], new_text = "Z"}))
		testing.expectf(t, strings.contains(err, "matches 2 times") && out == "", "%q in %q must be ambiguous, got %q", c[1], c[0], err)
	}
	n, first := text_match_count("abababa", "aba")
	testing.expect(t, n == 3 && first == 0, "overlapping matches are all counted")
	_, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_text", old = "", new_text = "x"}))
	testing.expect(t, err != "", "empty old is rejected")

	// Atomic: a later failing op discards the earlier successful one.
	ops := []Artifact_Patch_Op{{op = "replace_text", old = "alpha", new_text = "A"}, {op = "replace_text", old = "beta", new_text = "B"}}
	out, err = artifact_patch_apply_text(.Text, src, ops)
	testing.expect(t, err != "" && out == "", "one failing op fails the whole patch")
}

@(test)
test_artifact_replace_lines :: proc(t: ^testing.T) {
	src := "one\ntwo\nthree\nfour\n"
	out, err := artifact_patch_apply_text(.Text, src, one_op({op = "replace_lines", start = 2, end = 3, text = "TWO-THREE"}))
	testing.expect_value(t, err, "")
	testing.expect_value(t, out, "one\nTWO-THREE\nfour\n")
	out, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_lines", start = 4, end = 4, text = ""}))
	testing.expect_value(t, out, "one\ntwo\nthree\n")
	out, err = artifact_patch_apply_text(.Text, "a\nb", one_op({op = "replace_lines", start = 2, end = 2, text = "B"}))
	testing.expect_value(t, out, "a\nB")
	// Insert before line 2 (end = start - 1).
	out, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_lines", start = 2, end = 1, text = "inserted"}))
	testing.expect_value(t, out, "one\ninserted\ntwo\nthree\nfour\n")
	_, err = artifact_patch_apply_text(.Text, src, one_op({op = "replace_lines", start = 3, end = 9, text = "x"}))
	testing.expect(t, strings.contains(err, "outside 1-4"), err)
}

@(test)
test_artifact_markdown_sections :: proc(t: ^testing.T) {
	hs := md_headings(PATCH_TEST_MD)
	testing.expect_value(t, len(hs), 5) // the fenced "## not a heading" is skipped
	testing.expect_value(t, hs[0].title, "Title"); testing.expect_value(t, hs[0].end_line, 13)
	testing.expect_value(t, hs[2].title, "Usage"); testing.expect_value(t, hs[2].line, 8); testing.expect_value(t, hs[2].end_line, 11)

	// Ambiguous headings fail closed and name the candidate lines.
	_, err := md_find_section(PATCH_TEST_MD, "Setup")
	testing.expect(t, strings.contains(err, "ambiguous") && strings.contains(err, "lines 3, 12"), err)
	_, err = md_find_section(PATCH_TEST_MD, "Nope")
	testing.expect(t, strings.contains(err, "not found"), err)

	out, apply_err := artifact_patch_apply_text(.Markdown, PATCH_TEST_MD, one_op({op = "replace_section", heading = "## Usage", text = "new usage\n"}))
	testing.expect_value(t, apply_err, "")
	testing.expect_value(t, out, "# Title\nintro\n## Setup\nstep 1\n```sh\n## not a heading\n```\n## Usage\nnew usage\n## Setup\ndup\n")
	out, apply_err = artifact_patch_apply_text(.Markdown, PATCH_TEST_MD, one_op({op = "replace_section", heading = "### Details", text = "### Specifics\nless", include_heading = true}))
	testing.expect_value(t, apply_err, "")
	testing.expect(t, strings.contains(out, "### Specifics\nless\n## Setup\ndup\n") && !strings.contains(out, "Details"), out)
	_, apply_err = artifact_patch_apply_text(.Markdown, PATCH_TEST_MD, one_op({op = "replace_section", heading = "Setup", text = "x"}))
	testing.expect(t, strings.contains(apply_err, "ambiguous"), apply_err)
}

@(test)
test_artifact_scoped_reads :: proc(t: ^testing.T) {
	s, err := artifact_read_slice(.Markdown, PATCH_TEST_MD, {lines = "8-9"})
	testing.expect_value(t, err, ""); testing.expect_value(t, s, "## Usage\nuse it\n")
	s, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {lines = "12-"})
	testing.expect_value(t, s, "## Setup\ndup\n")
	s, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {lines = "13-99"}) // clamped to the end
	testing.expect_value(t, s, "dup\n")
	_, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {lines = "20-30"})
	testing.expect(t, err != "", "a range past the end is an error")
	s, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {section = "## Usage"})
	testing.expect_value(t, s, "## Usage\nuse it\n### Details\nmore\n")
	_, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {section = "Usage", lines = "1-2"})
	testing.expect(t, err != "", "--lines and --section are exclusive")
	_, err = artifact_read_slice(.Markdown, PATCH_TEST_MD, {member = "index.html"})
	testing.expect(t, err != "", "--file needs a bundle")
}

PATCH_TEST_JSON :: "{\n  \"name\": \"demo\",\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"

@(private = "file")
jp :: proc(op, path: string, value := "") -> Json_Patch_Op {
	return Json_Patch_Op{op = op, path = path, value_raw = value, has_value = value != ""}
}

@(test)
test_artifact_json_patch_preserves_formatting :: proc(t: ^testing.T) {
	cases := []struct { op: Json_Patch_Op, want: string } {
		{jp("replace", "/name", `"x"`), "{\n  \"name\": \"x\",\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("add", "/version", "2"), "{\n  \"name\": \"demo\",\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true,\n  \"version\": 2\n}\n"},
		{jp("add", "/items/-", "3"), "{\n  \"name\": \"demo\",\n  \"items\": [1, 2, 3],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("add", "/items/0", "0"), "{\n  \"name\": \"demo\",\n  \"items\": [0, 1, 2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("add", "/nested/b", `{"c": [true]}`), "{\n  \"name\": \"demo\",\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1, \"b\": {\"c\": [true]}},\n  \"a/b\": true\n}\n"},
		{jp("remove", "/items/0"), "{\n  \"name\": \"demo\",\n  \"items\": [2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("remove", "/items/1"), "{\n  \"name\": \"demo\",\n  \"items\": [1],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("remove", "/nested/a"), "{\n  \"name\": \"demo\",\n  \"items\": [1, 2],\n  \"nested\": {},\n  \"a/b\": true\n}\n"},
		{jp("remove", "/name"), "{\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1},\n  \"a/b\": true\n}\n"},
		{jp("remove", "/a~1b"), "{\n  \"name\": \"demo\",\n  \"items\": [1, 2],\n  \"nested\": {\"a\": 1}\n}\n"},
		{jp("test", "/nested", `{ "a" : 1.0 }`), PATCH_TEST_JSON},
	}
	for c in cases {
		ops := []Json_Patch_Op{c.op}
		out, err := json_patch_apply(PATCH_TEST_JSON, ops)
		testing.expectf(t, err == "", "%s %s: %s", c.op.op, c.op.path, err)
		testing.expectf(t, out == c.want, "%s %s produced:\n%s", c.op.op, c.op.path, out)
	}
	// Fail closed: missing paths, failed tests and unsupported ops abort.
	for op in ([]Json_Patch_Op{jp("replace", "/missing", "1"), jp("remove", "/items/5"), jp("test", "/name", `"other"`), jp("add", "/items/9", "1"), jp("add", "/missing/x", "1"), jp("move", "/name"), jp("replace", "name", "1")}) {
		ops := []Json_Patch_Op{op}
		_, err := json_patch_apply(PATCH_TEST_JSON, ops)
		testing.expectf(t, err != "", "%s %s must fail", op.op, op.path)
	}
	// Through the ops-file front: the inserted value is the caller's exact text.
	ops_src := `{"ops":[{"op":"json_patch","patch":[{"op":"replace","path":"/items","value":[ "a" ,"b"]},{"op":"test","path":"/name","value":"demo"}]}]}`
	parsed, perr := artifact_patch_ops_parse(ops_src)
	testing.expect_value(t, perr, "")
	out, err := artifact_patch_apply(.Json, PATCH_TEST_JSON, parsed)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(out, `"items": [ "a" ,"b"],`), out)
	_, err = artifact_patch_apply(.Markdown, PATCH_TEST_MD, parsed)
	testing.expect(t, strings.contains(err, "only applies to JSON"), err)
}

@(test)
test_artifact_jspan_rejects_invalid_json :: proc(t: ^testing.T) {
	for bad in ([]string{"", "{", `{"a":}`, `{"a":1,}`, `[1 2]`, `"\x"`, "01", `{"a":1} x`, "\"tab\there\""}) {
		_, err := jspan_parse(bad)
		testing.expectf(t, err != "", "%q must not parse", bad)
	}
	root, err := jspan_parse(`{"kéy":"v😀"}`)
	testing.expect_value(t, err, "")
	testing.expect_value(t, root.members[0].key, "kéy")
	v, _ := jspan_text(`{"kéy":"v😀"}`, root.members[0].value)
	testing.expect_value(t, v, "v😀")
}

PATCH_TEST_HTML :: "<html><body>\n<section id=\"hero\" data-slot=\"top\"><div><section>inner</section></div></section>\n<!-- <p id=\"hero\"> -->\n<img id=\"logo\" src=\"a.png\">\n<p id=\"dup\">1</p><p id=\"dup\">2</p>\n<script>var s = '<section id=\"hero\">';</script>\n</body></html>\n"

@(test)
test_artifact_replace_id_outer :: proc(t: ^testing.T) {
	out, err := artifact_patch_apply_text(.Html, PATCH_TEST_HTML, one_op({op = "replace_id_outer", id = "hero", html = "<section id=\"hero\">new</section>"}))
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(out, "<body>\n<section id=\"hero\">new</section>\n<!--"), out)
	out, err = artifact_patch_apply_text(.Html, PATCH_TEST_HTML, one_op({op = "replace_id_outer", id = "logo", html = "<img id=\"logo\" src=\"b.png\">"}))
	testing.expect(t, strings.contains(out, "src=\"b.png\">\n<p"), out)
	_, err = artifact_patch_apply_text(.Html, PATCH_TEST_HTML, one_op({op = "replace_id_outer", id = "dup", html = "x"}))
	testing.expect(t, strings.contains(err, "matches 2 elements"), err)
	_, err = artifact_patch_apply_text(.Html, PATCH_TEST_HTML, one_op({op = "replace_id_outer", id = "none", html = "x"}))
	testing.expect(t, err != "", "a missing id fails")
	_, err = artifact_patch_apply_text(.Markdown, "# x\n", one_op({op = "replace_id_outer", id = "hero", html = "x"}))
	testing.expect(t, err != "", "replace_id_outer is HTML-only")

	marks, total := html_landmarks(PATCH_TEST_HTML, 100)
	testing.expect_value(t, total, 4) // hero, logo, dup, dup: not the comment or the script text
	testing.expect_value(t, marks[0], `L2 section#hero[data-slot="top"]`)
	testing.expect_value(t, marks[1], "L4 img#logo")
}

// ── html-bundle fixtures ────────────────────────────────────────────────────

@(private = "file")
Zip_Fixture_Member :: struct {
	path:       string,
	data:       []byte,
	deflate:    bool, // method 8 using a stored deflate block
	descriptor: bool, // general purpose bit 3 + signed data descriptor
	extra:      []byte,
}

@(private = "file")
p16 :: proc(b: ^[dynamic]byte, v: int) { append(b, byte(v), byte(v >> 8)) }
@(private = "file")
p32 :: proc(b: ^[dynamic]byte, v: u32) { append(b, byte(v), byte(v >> 8), byte(v >> 16), byte(v >> 24)) }

// zip_fixture writes an archive by hand so the test controls what the packer
// never produces: deflate members, local extra fields and data descriptors.
@(private = "file")
zip_fixture :: proc(members: []Zip_Fixture_Member) -> []byte {
	out := make([dynamic]byte, context.temp_allocator)
	offsets := make([]int, len(members), context.temp_allocator)
	sizes := make([]int, len(members), context.temp_allocator)
	for m, i in members {
		payload := m.data
		if m.deflate {
			blk := make([dynamic]byte, context.temp_allocator)
			n := len(m.data)
			append(&blk, 0x01, byte(n), byte(n >> 8), ~byte(n), ~byte(n >> 8))
			append(&blk, ..m.data)
			payload = blk[:]
		}
		sizes[i] = len(payload)
		offsets[i] = len(out)
		crc := hash.crc32(m.data)
		flags := 0x0800 | (0x0008 if m.descriptor else 0)
		p32(&out, 0x04034b50); p16(&out, 20); p16(&out, flags); p16(&out, 8 if m.deflate else 0); p16(&out, 0); p16(&out, 0x21)
		if m.descriptor { p32(&out, 0); p32(&out, 0); p32(&out, 0) } else { p32(&out, crc); p32(&out, u32(len(payload))); p32(&out, u32(len(m.data))) }
		p16(&out, len(m.path)); p16(&out, len(m.extra))
		append(&out, ..transmute([]byte)m.path)
		append(&out, ..m.extra)
		append(&out, ..payload)
		if m.descriptor { p32(&out, 0x08074b50); p32(&out, crc); p32(&out, u32(len(payload))); p32(&out, u32(len(m.data))) }
	}
	cd := len(out)
	for m, i in members {
		flags := 0x0800 | (0x0008 if m.descriptor else 0)
		p32(&out, 0x02014b50); p16(&out, (3 << 8) | 20); p16(&out, 20); p16(&out, flags); p16(&out, 8 if m.deflate else 0); p16(&out, 0); p16(&out, 0x21)
		p32(&out, hash.crc32(m.data)); p32(&out, u32(sizes[i])); p32(&out, u32(len(m.data)))
		p16(&out, len(m.path)); p16(&out, 0); p16(&out, 0); p16(&out, 0); p16(&out, 0)
		p32(&out, u32(0o100644) << 16); p32(&out, u32(offsets[i]))
		append(&out, ..transmute([]byte)m.path)
	}
	cd_size := len(out) - cd
	p32(&out, 0x06054b50); p16(&out, 0); p16(&out, 0); p16(&out, len(members)); p16(&out, len(members)); p32(&out, u32(cd_size)); p32(&out, u32(cd)); p16(&out, 0)
	return out[:]
}

@(private = "file")
binary_png :: proc() -> []byte {
	b := make([dynamic]byte, context.temp_allocator)
	append(&b, 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a)
	for i in 0 ..< 256 do append(&b, byte(i))
	return b[:]
}

BUNDLE_TEST_INDEX :: "<html><body>\n<h1 id=\"title\">Hello</h1>\n<section id=\"hero\" data-slot=\"top\">old hero</section>\n</body></html>\n"

@(private = "file")
bundle_fixture :: proc() -> string {
	members := []Zip_Fixture_Member{
		{path = "heimdall-artifact.json", data = transmute([]byte)string("{\"format_version\":1,\"entrypoint\":\"index.html\"}\n")},
		{path = "index.html", data = transmute([]byte)string(BUNDLE_TEST_INDEX)},
		{path = "css/site.css", data = transmute([]byte)string("body { color: #222; }\n"), deflate = true, descriptor = true, extra = []byte{0xfe, 0xca, 0x02, 0x00, 0xab, 0xcd}},
		{path = "img/logo.png", data = binary_png()},
		{path = "about.html", data = transmute([]byte)string("<p id=\"about\">About</p>\n"), deflate = true},
	}
	return string(zip_fixture(members))
}

// local_record returns member path's raw local record (header, data, descriptor).
@(private = "file")
local_record :: proc(zip: string, path: string) -> (record: string, central: []byte) {
	archive, err := hb.html_bundle_parse_zip(transmute([]byte)zip)
	if err != "" do return "", nil
	for m, i in archive.members {
		if m.path != path do continue
		end := archive.cd_offset
		for other in archive.members do if other.local_offset > m.local_offset && other.local_offset < end do end = other.local_offset
		_ = i
		return zip[m.local_offset:end], m.central_record
	}
	return "", nil
}

@(private = "file")
bundle_member_text :: proc(zip, path: string) -> (string, bool) {
	s, err := artifact_bundle_member(zip, path)
	return s, err == ""
}

@(test)
test_artifact_bundle_fixture_is_valid :: proc(t: ^testing.T) {
	zip := bundle_fixture()
	_, err := hb.html_bundle_from_zip(transmute([]byte)zip, "", context.temp_allocator)
	testing.expect_value(t, err, "")
	css, ok := bundle_member_text(zip, "css/site.css")
	testing.expect(t, ok, "deflate member with a data descriptor reads back")
	testing.expect_value(t, css, "body { color: #222; }\n")
}

@(test)
test_artifact_bundle_patch_file_preserves_untouched_members :: proc(t: ^testing.T) {
	zip := bundle_fixture()
	sub := []Artifact_Patch_Op{{op = "replace_id_outer", id = "hero", html = "<section id=\"hero\" data-slot=\"top\">new hero</section>"}}
	ops := []Artifact_Patch_Op{{op = "patch_file", path = "index.html", sub_ops = sub}}
	out, err := artifact_patch_apply(.Bundle, zip, ops)
	testing.expect_value(t, err, "")
	index, _ := bundle_member_text(out, "index.html")
	testing.expect(t, strings.contains(index, "new hero") && !strings.contains(index, "old hero"), index)
	// Untouched members: identical local records (compressed bytes, extra field,
	// data descriptor) and identical central records apart from the offset.
	for path in ([]string{"heimdall-artifact.json", "css/site.css", "img/logo.png", "about.html"}) {
		before, before_central := local_record(zip, path)
		after, after_central := local_record(out, path)
		testing.expectf(t, before != "" && before == after, "%s local record must be byte-identical", path)
		testing.expectf(t, len(before_central) == len(after_central) && string(before_central[:42]) == string(after_central[:42]) && string(before_central[46:]) == string(after_central[46:]), "%s central record must be unchanged but for its offset", path)
		after_offset, _ := endian.get_u32(after_central[42:46], .Little)
		testing.expectf(t, strings.has_prefix(out[after_offset:], after), "%s central offset points at its record", path)
	}
	png, _ := bundle_member_text(out, "img/logo.png")
	testing.expect(t, png == string(binary_png()), "binary asset stays byte-identical")
	_, valid_err := hb.html_bundle_from_zip(transmute([]byte)out, "", context.temp_allocator)
	testing.expect_value(t, valid_err, "")
}

@(test)
test_artifact_bundle_member_ops :: proc(t: ^testing.T) {
	zip := bundle_fixture()
	ops := []Artifact_Patch_Op{
		{op = "put_file", path = "img/new.svg", data = transmute([]byte)string("<svg/>")},
		{op = "delete_file", path = "about.html"},
		{op = "rename_file", path = "css/site.css", to = "css/main.css"},
		{op = "patch_file", path = "css/main.css", sub_ops = []Artifact_Patch_Op{{op = "replace_text", old = "#222", new_text = "#111"}}},
	}
	out, err := artifact_patch_apply(.Bundle, zip, ops)
	testing.expect_value(t, err, "")
	svg, svg_ok := bundle_member_text(out, "img/new.svg")
	testing.expect(t, svg_ok && svg == "<svg/>", "put_file adds a member")
	_, about_ok := bundle_member_text(out, "about.html")
	testing.expect(t, !about_ok, "delete_file removes a member")
	_, old_ok := bundle_member_text(out, "css/site.css")
	css, css_ok := bundle_member_text(out, "css/main.css")
	testing.expect(t, !old_ok && css_ok && css == "body { color: #111; }\n", "rename then patch the renamed member")
	before, _ := local_record(zip, "img/logo.png")
	after, _ := local_record(out, "img/logo.png")
	testing.expect(t, before == after, "untouched binary member stays byte-identical")

	// Outline lists files, sizes and landmarks without printing content.
	outline, outline_err := artifact_outline("art_b@v2", .Bundle, out)
	testing.expect_value(t, outline_err, "")
	testing.expect(t, strings.contains(outline, "entrypoint index.html") && strings.contains(outline, "img/logo.png  264 B") && strings.contains(outline, `L3 section#hero[data-slot="top"]`), outline)
	testing.expect(t, !strings.contains(outline, "old hero"), "outline never prints raw content")
	// Scoped read of one member slice.
	s, read_err := artifact_read_slice(.Bundle, out, {member = "index.html", lines = "2-2"})
	testing.expect_value(t, read_err, "")
	testing.expect_value(t, s, "<h1 id=\"title\">Hello</h1>\n")
	_, read_err = artifact_read_slice(.Bundle, out, {lines = "1-2"})
	testing.expect(t, strings.contains(read_err, "--file"), read_err)
}

@(test)
test_artifact_bundle_ops_fail_closed :: proc(t: ^testing.T) {
	zip := bundle_fixture()
	big := make([]byte, 8 * 1024 * 1024, context.temp_allocator)
	bad := [][]Artifact_Patch_Op{
		{{op = "delete_file", path = "heimdall-artifact.json"}},
		{{op = "rename_file", path = "index.html", to = "heimdall-artifact.json"}},
		{{op = "delete_file", path = "missing.css"}},
		{{op = "put_file", path = "evil.exe", data = []byte{1}}},
		{{op = "put_file", path = "../escape.html", data = []byte{1}}},
		{{op = "put_file", path = "nested.zip", data = []byte{1}}},
		{{op = "put_file", path = "sneaky.png", data = transmute([]byte)string("PK\x03\x04rest")}},
		{{op = "rename_file", path = "about.html", to = "index.html"}},
		{{op = "delete_file", path = "index.html"}}, // the manifest entrypoint must still exist
		{{op = "put_file", path = "a.png", data = big}, {op = "put_file", path = "b.png", data = big}}, // 16 MiB > 15 MiB
		{{op = "patch_file", path = "index.html", sub_ops = []Artifact_Patch_Op{{op = "replace_text", old = "e", new_text = "x"}}}},
		{{op = "replace_text", old = "Hello", new_text = "Hi"}}, // text ops must go through patch_file
	}
	for ops, i in bad {
		out, err := artifact_patch_apply(.Bundle, zip, ops)
		testing.expectf(t, err != "" && out == "", "bad bundle op set %d must fail closed (got %q)", i, err)
	}
	// Restoring the original bytes is a no-op: the archive is returned unchanged.
	same, err := artifact_patch_apply(.Bundle, zip, []Artifact_Patch_Op{{op = "patch_file", path = "index.html", sub_ops = []Artifact_Patch_Op{{op = "replace_text", old = "old hero", new_text = "old hero"}}}})
	testing.expect_value(t, err, "")
	testing.expect(t, same == zip, "no effective change keeps the archive")
}

@(test)
test_artifact_outline_markdown_and_json :: proc(t: ^testing.T) {
	md, err := artifact_outline("art_m@v1", .Markdown, PATCH_TEST_MD)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(md, "L8-11 ## Usage") && strings.contains(md, "L10-11 ### Details") && strings.contains(md, "13 lines"), md)
	testing.expect(t, !strings.contains(md, "not a heading") && !strings.contains(md, "use it"), "no fenced headings, no body text")
	js, js_err := artifact_outline("art_j@v1", .Json, PATCH_TEST_JSON)
	testing.expect_value(t, js_err, "")
	testing.expect(t, strings.contains(js, "L2 /name string") && strings.contains(js, "L3 /items array[2]") && strings.contains(js, "L4 /nested object{1}") && strings.contains(js, "L4 /nested/a number") && strings.contains(js, "L5 /a~1b bool"), js)
	_, bad := artifact_outline("art_j@v1", .Json, "{nope")
	testing.expect(t, bad != "", "invalid JSON outline is an error")
}

@(test)
test_artifact_patch_ops_file_parsing :: proc(t: ^testing.T) {
	ops, err := artifact_patch_ops_parse(`[{"op":"replace_lines","start":1,"end":2,"text":"x"},{"op":"replace_section","heading":"## A","text":"b","include_heading":true},{"op":"patch_file","path":"index.html","ops":[{"op":"replace_id_outer","id":"x","html":"<p id=\"x\"></p>"}]},{"op":"put_file","path":"a.png","content_base64":"AP8="},{"op":"rename_file","from":"a","to":"b"}]`)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(ops), 5)
	testing.expect_value(t, ops[1].include_heading, true)
	testing.expect_value(t, ops[2].sub_ops[0].id, "x")
	testing.expect_value(t, string(ops[3].data), "\x00\xff")
	testing.expect_value(t, ops[4].path, "a"); testing.expect_value(t, ops[4].to, "b")
	for bad in ([]string{`[]`, `{"ops":{}}`, `[{"op":"nope"}]`, `[{"op":"replace_text","old":"a"}]`, `[{"op":"replace_lines","start":"1","end":2,"text":""}]`, `[{"op":"patch_file","path":"a.html","ops":[{"op":"put_file","path":"b","content":"x"}]}]`, `[{"op":"put_file","path":"a.png"}]`}) {
		_, perr := artifact_patch_ops_parse(bad)
		testing.expectf(t, perr != "", "%s must be rejected", bad)
	}
	// Shorthand flags.
	flag_ops, flag_err := artifact_patch_ops_from_flags([]string{"--replace", "teh", "--with", "the"})
	testing.expect_value(t, flag_err, "")
	testing.expect_value(t, flag_ops[0].op, "replace_text")
	flag_ops, flag_err = artifact_patch_ops_from_flags([]string{"--file", "index.html", "--element-id", "hero", "--with", "<p id=\"hero\"></p>"})
	testing.expect_value(t, flag_ops[0].op, "patch_file")
	testing.expect_value(t, flag_ops[0].sub_ops[0].op, "replace_id_outer")
	_, flag_err = artifact_patch_ops_from_flags([]string{"--replace", "a"})
	testing.expect(t, strings.contains(flag_err, "--with"), flag_err)
	_, flag_err = artifact_patch_ops_from_flags([]string{"--replace", "a", "--lines", "1-2", "--with", "b"})
	testing.expect(t, flag_err != "", "two selectors are rejected")
	flag_ops, flag_err = artifact_patch_ops_from_flags([]string{"--lines", "3", "--with", ""})
	testing.expect_value(t, flag_err, "")
	testing.expect(t, flag_ops[0].start == 3 && flag_ops[0].end == 3 && flag_ops[0].text == "", "--lines A with --with '' deletes line A")
}
