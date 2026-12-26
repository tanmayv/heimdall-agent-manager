package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// ── REQ-ART-C3 / C5: --with-context extraction, mentions, sealing ───────────

COMMENTS_TEST_KEY :: "3333333333333333333333333333333333333333333333333333333333333333"

@(private = "file")
CTX_MD :: "# Guide\nintro line\n## Install\nrun the installer\nthen restart\n## Usage\ncall it once\ncall it twice\n### Flags\nuse --fast carefully\n"
// lines:   1       2          3          4                 5            6        7            8             9        10

@(private = "file")
text_anchor :: proc(quote: string, version := 1, prefix := "", suffix := "", line_start := 0, line_end := 0) -> Comment_Anchor {
	return Comment_Anchor{kind = "text", text_quote = quote, prefix = prefix, suffix = suffix, line_start = line_start, line_end = line_end, version = version}
}

@(test)
test_comment_context_markdown_quote_window_and_heading :: proc(t: ^testing.T) {
	c := artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("use --fast"), 1)
	testing.expect(t, c.ok && c.anchored, "quote is found")
	testing.expect_value(t, c.match_a, 10)
	testing.expect_value(t, c.match_b, 10)
	testing.expect_value(t, c.line_a, 9)
	testing.expect_value(t, c.line_b, 10)
	testing.expect_value(t, c.excerpt, "### Flags\nuse --fast carefully\n")
	testing.expect_value(t, c.heading, "### Flags")

	// A quote spanning lines, ±0 lines: exactly the matched lines.
	c = artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("installer\nthen"), 0)
	testing.expect_value(t, c.excerpt, "run the installer\nthen restart\n")
	testing.expect_value(t, c.heading, "## Install")
}

@(test)
test_comment_context_prefix_suffix_and_near_line_disambiguate :: proc(t: ^testing.T) {
	// "call it" occurs twice: the suffix picks the second.
	c := artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("call it", suffix = " twice"), 0)
	testing.expect_value(t, c.match_a, 8)
	testing.expect_value(t, c.matches, 1)
	// No prefix/suffix: the recorded line (same version) picks the nearest.
	c = artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("call it", line_start = 8), 0)
	testing.expect_value(t, c.match_a, 8)
	testing.expect_value(t, c.matches, 2)
	// Neither: first match, ambiguity reported.
	c = artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("call it"), 0)
	testing.expect_value(t, c.match_a, 7)
	testing.expect_value(t, c.matches, 2)
}

@(test)
test_comment_context_whitespace_insensitive_and_fallbacks :: proc(t: ^testing.T) {
	// A rendered selection collapses the line break into a space.
	c := artifact_comment_context(.Markdown, CTX_MD, 1, text_anchor("installer then restart"), 0)
	testing.expect(t, c.anchored, "whitespace-insensitive match")
	testing.expect_value(t, c.match_a, 4)
	testing.expect_value(t, c.match_b, 5)

	// Quote gone, same version: the recorded line range is used.
	c = artifact_comment_context(.Markdown, CTX_MD, 2, text_anchor("deleted words", version = 2, line_start = 6, line_end = 6), 0)
	testing.expect(t, c.anchored, "line fallback on the same version")
	testing.expect_value(t, c.excerpt, "## Usage\n")

	// Quote gone on a NEWER version: line numbers are not trusted.
	c = artifact_comment_context(.Markdown, CTX_MD, 3, text_anchor("deleted words", version = 2, line_start = 6), 0)
	testing.expect(t, c.ok && !c.anchored, "not anchored on another version")
	testing.expect(t, strings.contains(c.note, "from v2 not found in v3"), c.note)

	// General and visual anchors carry no textual context.
	testing.expect(t, !artifact_comment_context(.Markdown, CTX_MD, 1, Comment_Anchor{kind = "general"}, 3).ok, "general")
	testing.expect(t, !artifact_comment_context(.Text, "x", 1, Comment_Anchor{kind = "image_bbox", has_bbox = true}, 3).ok, "bbox")
}

@(test)
test_comment_context_json_and_byte_clip :: proc(t: ^testing.T) {
	doc := "{\n  \"name\": \"demo\",\n  \"retries\": 3,\n  \"mode\": \"fast\"\n}\n"
	c := artifact_comment_context(.Json, doc, 1, text_anchor("\"retries\": 3"), 1)
	testing.expect_value(t, c.match_a, 3)
	testing.expect_value(t, c.excerpt, "  \"name\": \"demo\",\n  \"retries\": 3,\n  \"mode\": \"fast\"\n")

	// A minified single line cannot exceed the byte cap: the excerpt is clipped
	// around the quote and marked.
	big := strings.concatenate({strings.repeat("a", 10000, context.temp_allocator), "NEEDLE", strings.repeat("b", 10000, context.temp_allocator)}, context.temp_allocator)
	c = artifact_comment_context(.Text, big, 1, text_anchor("NEEDLE"), 15)
	testing.expect(t, c.truncated, "clipped")
	testing.expect(t, len(c.excerpt) <= ARTIFACT_CONTEXT_MAX_BYTES + 2 * len("…"), "bounded")
	testing.expect(t, strings.contains(c.excerpt, "NEEDLE"), "keeps the anchor")
	testing.expect(t, strings.has_prefix(c.excerpt, "…") && strings.has_suffix(c.excerpt, "…"), "marks both cuts")
}

@(private = "file")
CTX_PAGE :: "<body>\n<section id=\"hero\">\n<h1>Hi</h1>\n</section>\n<section data-section=\"pricing\" class=\"card wide\">\n<p>Basic $5</p>\n<p>Pro $9</p>\n</section>\n<ul><li>a</li><li>b</li></ul>\n</body>\n"

@(test)
test_css_selectors_resolve_elements :: proc(t: ^testing.T) {
	doc := html_parse_elements(CTX_PAGE)
	check :: proc(t: ^testing.T, doc: ^Html_Doc, selector, want_prefix: string, want_n := 1) {
		sel, err := css_selector_parse(selector)
		testing.expectf(t, err == "", "%s parses: %s", selector, err)
		found := css_select(doc, sel)
		testing.expectf(t, len(found) == want_n, "%s: %d matches, want %d", selector, len(found), want_n)
		if len(found) > 0 {
			e := doc.elems[found[0]]
			testing.expectf(t, strings.has_prefix(doc.src[e.start:e.end], want_prefix), "%s -> %q", selector, doc.src[e.start:e.end])
		}
	}
	check(t, &doc, "#hero", "<section id=\"hero\">")
	check(t, &doc, "section#hero > h1", "<h1>Hi</h1>")
	check(t, &doc, "[data-section=\"pricing\"]", "<section data-section")
	check(t, &doc, "section.card.wide p:nth-of-type(2)", "<p>Pro $9</p>")
	check(t, &doc, "body > section:nth-of-type(2) > p:last-child", "<p>Pro $9</p>")
	// Browsers add <html>; the source lacks it, so html matches the virtual root.
	check(t, &doc, "html > body > ul > li:nth-child(2)", "<li>b</li>")
	check(t, &doc, "li", "<li>a</li>", 2)
	check(t, &doc, "#missing", "", 0)
	whole := doc.elems[css_select(&doc, Css_Selector{parts = {Css_Compound{id = "hero"}}, child_combs = {}})[0]]
	testing.expect_value(t, doc.src[whole.start:whole.end], "<section id=\"hero\">\n<h1>Hi</h1>\n</section>")

	for bad in ([]string{"a, b", "a + b", "a ~ b", "p::before", "p:hover", "[x~=y]", "> p", "p >", ""}) {
		_, err := css_selector_parse(bad)
		testing.expectf(t, err != "", "%q is refused", bad)
	}
}

@(private = "file")
ctx_bundle :: proc() -> string {
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "<main>\n<div id=\"long\">\n")
	for i in 0 ..< 40 do fmt.sbprintf(&big, "<p>row %d</p>\n", i)
	strings.write_string(&big, "</div>\n</main>\n")
	files := []Html_Bundle_File{
		{path = HTML_BUNDLE_MANIFEST, data = transmute([]byte)string("{\"format_version\":1,\"entrypoint\":\"index.html\"}\n")},
		{path = "index.html", data = transmute([]byte)string(CTX_PAGE)},
		{path = "docs/long.html", data = transmute([]byte)strings.to_string(big)},
		{path = "notes.md", data = transmute([]byte)string("# Notes\nremember the milk\n")},
	}
	return string(html_bundle_write_zip(files, context.temp_allocator))
}

@(test)
test_comment_context_html_bundle_nodes :: proc(t: ^testing.T) {
	bundle := ctx_bundle()
	// page_path omitted: the manifest entry page.
	c := artifact_comment_context(.Bundle, bundle, 4, Comment_Anchor{kind = "html_node", selector = "[data-section=pricing] > p:nth-of-type(2)", version = 4}, 15)
	testing.expect(t, c.anchored, "selector resolves on the entry page")
	testing.expect_value(t, c.file, "index.html")
	testing.expect_value(t, c.excerpt, "<p>Pro $9</p>")
	testing.expect_value(t, c.line_a, 7)

	// A long element keeps its first 2n+1 lines and says so.
	c = artifact_comment_context(.Bundle, bundle, 4, Comment_Anchor{kind = "html_node", page_path = "docs/long.html", selector = "#long", version = 4}, 2)
	testing.expect(t, c.anchored && c.truncated, "truncated")
	testing.expect_value(t, c.file, "docs/long.html")
	testing.expect_value(t, c.line_a, 2)
	testing.expect_value(t, c.line_b, 6)
	testing.expect(t, strings.has_prefix(c.excerpt, "<div id=\"long\">\n<p>row 0</p>") && strings.count(c.excerpt, "\n") == 5, c.excerpt)
	testing.expect(t, strings.contains(c.note, "lines 2-43"), c.note)

	// Selector gone: falls back to the quote on the same page.
	c = artifact_comment_context(.Bundle, bundle, 4, Comment_Anchor{kind = "html_node", page_path = "index.html", selector = "#gone", text_quote = "Basic $5", version = 4}, 0)
	testing.expect(t, c.anchored, "quote fallback")
	testing.expect_value(t, c.excerpt, "<p>Basic $5</p>\n")

	// A text anchor without a page searches the text members.
	c = artifact_comment_context(.Bundle, bundle, 4, text_anchor("the milk", version = 4), 0)
	testing.expect_value(t, c.file, "notes.md")
	testing.expect_value(t, c.heading, "# Notes")

	c = artifact_comment_context(.Bundle, bundle, 4, Comment_Anchor{kind = "html_node", page_path = "index.html", selector = "#gone", version = 4}, 0)
	testing.expect(t, c.ok && !c.anchored && strings.contains(c.note, "selector not found"), c.note)

	// Plain HTML artifacts resolve selectors too.
	c = artifact_comment_context(.Html, CTX_PAGE, 1, Comment_Anchor{kind = "html_node", selector = "#hero h1", version = 1}, 0)
	testing.expect_value(t, c.excerpt, "<h1>Hi</h1>")
}

@(test)
test_artifact_mentions_parse_and_extract :: proc(t: ^testing.T) {
	m, err := artifact_mention_parse("inst_abc")
	testing.expect(t, err == "" && m.kind == "instance" && m.id == "inst_abc", err)
	m, err = artifact_mention_parse("@agt_x1")
	testing.expect(t, err == "" && m.kind == "agent" && m.id == "agt_x1", err)
	m, err = artifact_mention_parse("user:tanmay")
	testing.expect(t, err == "" && m.kind == "user" && m.id == "tanmay", err)
	for bad in ([]string{"bob", "team:x", "inst_a b", "agent:", "inst_\"x"}) {
		_, e := artifact_mention_parse(bad)
		testing.expectf(t, e != "", "%q is refused", bad)
	}
	body := artifact_body_mentions("ping @agt_rev and @inst_9, not me@inst_mail.com or @bob")
	testing.expect_value(t, len(body), 2)
	testing.expect(t, body[0] == Artifact_Mention_Ref{"agent", "agt_rev"} && body[1] == Artifact_Mention_Ref{"instance", "inst_9"}, "body mentions in order")

	all, cerr := artifact_collect_mentions([]string{"--mention", "inst_9,user:u1", "--mention", "agt_rev"}, "hi @agt_rev @inst_9")
	testing.expect_value(t, cerr, "")
	testing.expect_value(t, len(all), 3) // de-duplicated
	testing.expect_value(t, artifact_mentions_json(all), `[{"kind":"instance","id":"inst_9"},{"kind":"user","id":"u1"},{"kind":"agent","id":"agt_rev"}]`)

	many := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< ARTIFACT_MENTIONS_MAX + 1 do append(&many, "--mention", fmt.tprintf("inst_%d", i))
	_, cerr = artifact_collect_mentions(many[:], "")
	testing.expect(t, cerr != "", "mention cap enforced locally")
}

@(test)
test_artifact_anchor_seal_seals_quotes_only :: proc(t: ^testing.T) {
	kr := tkr(COMMENTS_TEST_KEY)
	out, err := artifact_anchor_seal(`{"kind":"html_node","page_path":"index.html","selector":"#hero","text_quote":"secret words","bbox":{"x":0.1,"y":0.2,"w":0.3,"h":0.4}}`, kr)
	testing.expect_value(t, err, "")
	testing.expect(t, !strings.contains(out, "secret words"), "quote never leaves in plaintext")
	testing.expect(t, strings.contains(out, `"selector":"#hero"`) && strings.contains(out, `"page_path":"index.html"`) && strings.contains(out, `"bbox":`), out)
	root, _ := jsonx.parse_body(out, context.temp_allocator)
	q, _ := jsonx.find_value(root, "text_quote")
	plain, res := ctl_vault_open(string(q.(json.String)), kr, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == "secret words", "quote opens with the account key")

	_, err = artifact_anchor_seal(`{"kind":"text","comment":"stray prose"}`, kr)
	testing.expect(t, strings.contains(err, "not supported"), err)
	_, err = artifact_anchor_seal(`{"text_quote":"x"}`, kr)
	testing.expect(t, err != "", "kind is required")
	_, err = artifact_anchor_seal(`[1]`, kr)
	testing.expect(t, err != "", "object required")
}

// ── End to end against a fake Bridge ────────────────────────────────────────

@(private = "file")
seal :: proc(t: ^testing.T, s: string) -> string {
	out, ok := ctl_vault_seal(s, tkr(COMMENTS_TEST_KEY), context.temp_allocator)
	testing.expect(t, ok, "fixture seals")
	return out
}

@(private = "file")
envelope :: proc(data: string) -> string {
	return strings.concatenate({`{"v":1,"id":"r","ok":true,"data":{"data":`, data, "}}\n"}, context.temp_allocator)
}

@(private = "file")
req_value :: proc(request, key: string) -> json.Value {
	root, ok := jsonx.parse_body(request, context.temp_allocator)
	if !ok do return nil
	v, _ := jsonx.find_value(root, key)
	return v
}

@(private = "file")
req_string :: proc(request, key: string) -> string {
	if s, ok := req_value(request, key).(json.String); ok do return string(s)
	return ""
}

@(private = "file")
opens_to :: proc(t: ^testing.T, sealed, want: string) {
	testing.expectf(t, vault.is_armored(sealed), "%q must be sealed", sealed)
	plain, res := ctl_vault_open(sealed, tkr(COMMENTS_TEST_KEY), context.temp_allocator)
	testing.expect(t, res == .Ok, "opens with the account key")
	testing.expect_value(t, plain, want)
}

@(private = "file")
kargs :: proc(extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..extra)
	append(&out, "--vault-keyring", tkr_b64(COMMENTS_TEST_KEY))
	return out[:]
}

@(private = "file")
thread_json :: proc(t: ^testing.T, tid, kind, anchor: string, version: int, body: string) -> string {
	context.allocator = context.temp_allocator
	comment := json_object(json_kv("comment_id", "acmt_1"), json_kv("thread_id", tid), json_kv("body", seal(t, body)), json_kv("author_kind", "user"), json_kv("author_id", "tanmay"), json_kv_raw("artifact_version", fmt.tprintf("%d", version)), json_kv_raw("mentions", `[{"kind":"agent","id":"agt_w"}]`), json_kv("created_at", "2026-12-16T10:00:00Z"))
	return json_object(json_kv("thread_id", tid), json_kv("status", "open"), json_kv("anchor_kind", kind), json_kv_raw("artifact_version", fmt.tprintf("%d", version)), json_kv_raw("resolved_in_version", "0"), json_kv_raw("anchor", anchor), json_kv_raw("comments", strings.concatenate({"[", comment, "]"})))
}

@(private = "file")
show_md :: proc(t: ^testing.T, plaintext: string, version, current: int) -> string {
	context.allocator = context.temp_allocator
	return envelope(json_object(json_kv("artifact_id", "art_1"), json_kv("kind", "markdown"), json_kv("content_type", "text/markdown"), json_kv("content", seal(t, plaintext)), json_kv_raw("version_no", fmt.tprintf("%d", version)), json_kv_raw("current_version", fmt.tprintf("%d", current))))
}

@(test)
test_artifact_comments_with_context_fetches_once :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	text_a := json_object(json_kv("text_quote", seal(t, "use --fast")), json_kv_raw("line_start", "10"))
	text_b := json_object(json_kv("text_quote", seal(t, "call it")), json_kv("suffix", seal(t, " twice")))
	threads := strings.concatenate({"[", thread_json(t, "ath_1", "text", text_a, 2, "is this safe?"), ",", thread_json(t, "ath_2", "text", text_b, 1, "typo here"), ",", thread_json(t, "ath_3", "general", "{}", 2, "overall fine"), "]"})
	list := envelope(strings.concatenate({`{"threads":`, threads, `,"count":3,"open_count":3}`}))
	fb := fake_bridge_start(t, []string{list, show_md(t, CTX_MD, 2, 2)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_comments_run(fb.endpoint, "tok", []string{"comments", "art_1"}, kargs("--open-only", "--with-context", "--context-lines", "1"))
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, fb.served, 2) // one list + ONE content fetch for three threads

	list_req := fake_bridge_request(fb, 0)
	testing.expect_value(t, req_string(list_req, "method"), "agent.artifact.threads.list")
	testing.expect_value(t, req_string(list_req, "status"), "open")
	testing.expect_value(t, req_string(fake_bridge_request(fb, 1), "method"), "agent.artifact.show")

	root, ok := jsonx.parse_body(r.out, context.temp_allocator)
	testing.expect(t, ok, r.out)
	threads_v, _ := jsonx.find_value(root, "threads")
	arr := threads_v.(json.Array)
	testing.expect_value(t, len(arr), 3)
	t1 := arr[0].(json.Object)
	testing.expect_value(t, string(t1["comments"].(json.Array)[0].(json.Object)["body"].(json.String)), "is this safe?")
	testing.expect_value(t, string(t1["anchor"].(json.Object)["text_quote"].(json.String)), "use --fast")
	ctx1 := t1["context"].(json.Object)
	testing.expect_value(t, string(ctx1["excerpt"].(json.String)), "### Flags\nuse --fast carefully\n")
	testing.expect_value(t, string(ctx1["lines"].(json.String)), "9-10")
	testing.expect_value(t, string(ctx1["heading"].(json.String)), "### Flags")
	// Thread 2 was made on v1 and is re-anchored in v2 by its quote + suffix.
	ctx2 := arr[1].(json.Object)["context"].(json.Object)
	testing.expect_value(t, string(ctx2["match_lines"].(json.String)), "8-8")
	_, general_ctx := arr[2].(json.Object)["context"]
	testing.expect(t, !general_ctx, "general threads carry no context")
	testing.expect(t, !strings.contains(r.out, "vault:v2:"), "everything is decrypted")
	testing.expect(t, !strings.contains(r.out, "## Install"), "only the anchored excerpt, never the whole document")
}

@(test)
test_artifact_comments_without_context_never_fetches_content :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	list := envelope(strings.concatenate({`{"threads":[`, thread_json(t, "ath_1", "text", json_object(json_kv("text_quote", seal(t, "q"))), 1, "hello"), `],"count":1,"open_count":1}`}))
	fb := fake_bridge_start(t, []string{list})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_comments_run(fb.endpoint, "tok", []string{"comments", "artifact://art_1@v1"}, kargs())
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, fb.served, 1)
	v, _ := req_value(fake_bridge_request(fb, 0), "version").(json.Integer)
	testing.expect_value(t, int(v), 1)
	testing.expect(t, strings.contains(r.out, `"body":"hello"`) && !strings.contains(r.out, `"context"`), r.out)
}

@(private = "file")
write_result :: proc(thread_id: string, status := "open") -> string {
	return envelope(strings.concatenate({`{"threads":[],"thread":{"thread_id":"`, thread_id, `","status":"`, status, `"},"batch_id":"","comment_ids":["acmt_9"],"deliveries":[{"kind":"agent","id":"agt_rev","target_instance_id":"inst_r","delivery":"wake"}],"wakes":1}`}, context.temp_allocator))
}

@(test)
test_artifact_comment_create_anchored_seals_prose_and_sends_plain_mentions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/ctl-artifact-comment-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	anchor_path := fmt.tprintf("%s/anchor.json", dir)
	testing.expect(t, os.write_entire_file(anchor_path, transmute([]byte)string(`{"kind":"text","text_quote":"use --fast","prefix":"Flags\n","line_start":10}`)) == nil, "anchor file")

	fb := fake_bridge_start(t, []string{write_result("ath_new")})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_comment_run(fb.endpoint, "tok", []string{"comment", "artifact://art_1@v2"}, kargs("--body", "Is --fast safe? @agt_rev", "--anchor-file", anchor_path, "--mention", "inst_9"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"thread_id":"ath_new"`) && strings.contains(r.out, `"comment_id":"acmt_9"`) && strings.contains(r.out, `"wakes":1`), r.out)

	req := fake_bridge_request(fb, 0)
	testing.expect_value(t, req_string(req, "method"), "agent.artifact.threads.create")
	v, _ := req_value(req, "artifact_version").(json.Integer)
	testing.expect_value(t, int(v), 2)
	opens_to(t, req_string(req, "body"), "Is --fast safe? @agt_rev")
	anchor := req_value(req, "anchor").(json.Object)
	opens_to(t, string(anchor["text_quote"].(json.String)), "use --fast")
	opens_to(t, string(anchor["prefix"].(json.String)), "Flags\n")
	testing.expect_value(t, int(anchor["line_start"].(json.Integer)), 10)
	testing.expect_value(t, string(anchor["kind"].(json.String)), "text")
	mentions := req_value(req, "mentions").(json.Array)
	testing.expect_value(t, len(mentions), 2)
	m0, m1 := mentions[0].(json.Object), mentions[1].(json.Object)
	testing.expect(t, m0["kind"].(json.String) == "instance" && m0["id"].(json.String) == "inst_9" && m1["kind"].(json.String) == "agent" && m1["id"].(json.String) == "agt_rev", "plaintext routing ids, in order")
	testing.expect(t, !strings.contains(req, "safe?") && !strings.contains(req, "use --fast"), "no prose reaches the Bridge")
}

@(test)
test_artifact_comment_reply_then_resolve_and_resolve_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	fb := fake_bridge_start(t, []string{write_result("ath_1"), write_result("ath_1", "resolved")})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_comment_run(fb.endpoint, "tok", []string{"comment", "art_1"}, kargs("--thread", "ath_1", "--body", "Fixed in v4", "--addressed-in-version", "4"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"status":"resolved"`) && strings.contains(r.out, `"resolved_in_version":4`) && strings.contains(r.out, `"comment_id":"acmt_9"`), r.out)
	testing.expect_value(t, fb.served, 2)
	reply := fake_bridge_request(fb, 0)
	testing.expect_value(t, req_string(reply, "method"), "agent.artifact.threads.reply")
	testing.expect_value(t, req_string(reply, "thread_id"), "ath_1")
	opens_to(t, req_string(reply, "body"), "Fixed in v4")
	resolve := fake_bridge_request(fb, 1)
	testing.expect_value(t, req_string(resolve, "method"), "agent.artifact.threads.resolve")
	rv, _ := req_value(resolve, "resolved_in_version").(json.Integer)
	testing.expect_value(t, int(rv), 4)

	fb2 := fake_bridge_start(t, []string{write_result("ath_1", "resolved")})
	if fb2 == nil do return
	defer fake_bridge_stop(fb2)
	r = artifact_comment_run(fb2.endpoint, "tok", []string{"comment", "art_1"}, kargs("--thread", "ath_1", "--resolve"))
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, fb2.served, 1)
	testing.expect_value(t, req_string(fake_bridge_request(fb2, 0), "method"), "agent.artifact.threads.resolve")
}

@(test)
test_artifact_comment_validates_before_calling :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := [][]string{
		{"--body", ""},                                   // no body, no status change
		{"--resolve", "--body", "x"},                     // resolve without a thread
		{"--thread", "ath_1", "--resolve", "--reopen"},  // conflicting status changes
		{"--thread", "ath_1", "--anchor-file", "a.json", "--body", "x"},
		{"--body", "x", "--mention", "bob"},
		{"--thread", "ath_1", "--addressed-in-version", "zero"},
	}
	for c in cases {
		r := artifact_comment_run("127.0.0.1:1", "tok", []string{"comment", "art_1"}, kargs(..c))
		testing.expectf(t, r.code == 2, "%v -> %d %s", c, r.code, r.out)
	}
	r := artifact_comments_run("127.0.0.1:1", "tok", []string{"comments", "art_1"}, kargs("--context-lines", "5"))
	testing.expect_value(t, r.code, 2) // needs --with-context
	r = artifact_comments_run("127.0.0.1:1", "tok", []string{"comments", "art_1"}, kargs("--with-context", "--context-lines", "999"))
	testing.expect_value(t, r.code, 2)
	r = artifact_comments_run("127.0.0.1:1", "tok", []string{"comments", "art_1"}, kargs("--status", "closed"))
	testing.expect_value(t, r.code, 2)
}

// REQ-AML-4: `artifact mentions` calls the cross-artifact lookup, opens the
// sealed comments only with --with-comments, and prints ready-to-run
// resolve / reopen commands for each thread.
@(test)
test_artifact_mentions_lists_with_resolve_commands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	open_t := thread_json(t, "ath_1", "general", "{}", 1, "please look @inst_me")
	resolved_t := strings.concatenate({`{"thread_id":"ath_2","artifact_id":"art_b","status":"resolved","anchor_kind":"general","artifact_version":2,"resolved_in_version":2,"comment_count":3,"comments":[]}`})
	open_t = strings.concatenate({`{"artifact_id":"art_a",`, open_t[1:]})
	rows := strings.concatenate({`[{"mentioned_as":"instance","last_mentioned_at":"2026-12-26T10:00:00Z","mentioning_comment_ids":["acmt_1"],"thread":`, open_t, `},`,
		`{"mentioned_as":"agent","last_mentioned_at":"2026-12-26T09:00:00Z","mentioning_comment_ids":["acmt_7"],"thread":`, resolved_t, `}]`})
	resp := envelope(strings.concatenate({`{"threads":`, rows, `,"count":2,"open_count":1,"next_cursor":"2026-12-26T09:00:00Z|ath_2"}`}))
	fb := fake_bridge_start(t, []string{resp})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_mentions_run(fb.endpoint, "tok", []string{"mentions"}, kargs("--status", "any", "--limit", "2", "--with-comments"))
	testing.expect_value(t, r.code, 0)
	req := fake_bridge_request(fb, 0)
	testing.expect_value(t, req_string(req, "method"), "agent.artifact.threads.mentions")
	testing.expect_value(t, req_string(req, "status"), "any")
	lim, _ := req_value(req, "limit").(json.Integer)
	testing.expect_value(t, int(lim), 2)
	inc, _ := req_value(req, "include_comments").(json.Boolean)
	testing.expect(t, bool(inc))
	testing.expect(t, strings.contains(r.out, `"resolve":"ham-ctl artifact comment art_a --thread ath_1 --resolve"`), r.out)
	testing.expect(t, strings.contains(r.out, `"reopen":"ham-ctl artifact comment art_b --thread ath_2 --reopen"`), r.out)
	testing.expect(t, strings.contains(r.out, `"body":"please look @inst_me"`), "comments are opened locally")
	testing.expect(t, strings.contains(r.out, `"next_cursor":"2026-12-26T09:00:00Z|ath_2"`), r.out)
	testing.expect(t, strings.contains(r.out, `"open_count":1`), r.out)

	for bad in ([][]string{{"--status", "closed"}, {"--limit", "0"}, {"--limit", "500"}}) {
		br := artifact_mentions_run("127.0.0.1:1", "tok", []string{"mentions"}, kargs(..bad))
		testing.expect_value(t, br.code, 2)
	}
}
