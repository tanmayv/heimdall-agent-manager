package main

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// ── REQ-ART-P2..P4 end to end against a fake Bridge ─────────────────────────
// The fake Bridge records every request line, so these tests pin what leaves
// ham-ctl: the method, the version, and that content + change_summary are
// sealed (never plaintext) under the vault keyring.

VERSIONS_TEST_KEY :: "2222222222222222222222222222222222222222222222222222222222222222"

@(private = "file")
show_response :: proc(t: ^testing.T, plaintext: string, kind, content_type: string, version_no, current: int) -> string {
	context.allocator = context.temp_allocator // json_kv allocates on the context allocator
	sealed, ok := ctl_vault_seal(plaintext, tkr(VERSIONS_TEST_KEY), context.temp_allocator)
	testing.expect(t, ok, "fixture seals")
	fields := []string{
		json_kv("artifact_id", "art_1"), json_kv("kind", kind), json_kv("name", "vault:v2:name"),
		json_kv("content_type", content_type), json_kv("mime", content_type), json_kv("ext", "md"),
		json_kv("content", sealed), json_kv_raw("current_version", fmt.tprintf("%d", current)),
		json_kv_raw("version_no", fmt.tprintf("%d", version_no)),
	}
	return strings.concatenate({`{"v":1,"id":"r","ok":true,"data":{"data":`, json_object_from_slice(fields), "}}\n"}, context.temp_allocator)
}

@(private = "file")
version_written_response :: proc(version_no, rollback_of: int) -> string {
	return fmt.tprintf(`{{"v":1,"id":"r","ok":true,"data":{{"data":{{"artifact":{{"artifact_id":"art_1","link":"artifact://art_1","current_version":%d}},"version":{{"artifact_id":"art_1","version_no":%d,"link":"artifact://art_1@v%d","rollback_of":%d}}}}}}}}`+"\n", version_no, version_no, version_no, rollback_of)
}

CONFLICT_RESPONSE :: `{"v":1,"id":"r","ok":false,"error":{"code":"hub_error","message":"{\"error\":{\"code\":\"version_conflict\",\"message\":\"artifact changed\",\"details\":{\"current_version\":5}}}"}}` + "\n"

@(private = "file")
request_field :: proc(request, key: string) -> (json.Value, bool) {
	root, ok := jsonx.parse_body(request, context.temp_allocator)
	if !ok do return nil, false
	return jsonx.find_value(root, key)
}

@(private = "file")
request_string :: proc(request, key: string) -> string {
	v, ok := request_field(request, key)
	if !ok do return ""
	if s, is_s := v.(json.String); is_s do return string(s)
	return ""
}

@(private = "file")
request_int :: proc(request, key: string) -> int {
	v, ok := request_field(request, key)
	if !ok do return -1
	if n, is_n := v.(json.Integer); is_n do return int(n)
	return -1
}

@(private = "file")
open_field :: proc(t: ^testing.T, request, key: string) -> string {
	sealed := request_string(request, key)
	testing.expectf(t, vault.is_armored(sealed), "%s must be vault-sealed", key)
	plain, res := ctl_vault_open(sealed, tkr(VERSIONS_TEST_KEY), context.temp_allocator)
	testing.expectf(t, res == .Ok, "%s must open with the account key", key)
	return plain
}

@(private = "file")
key_args :: proc(extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, ..extra)
	append(&out, "--vault-keyring", tkr_b64(VERSIONS_TEST_KEY))
	return out[:]
}

@(test)
test_artifact_patch_round_trip_seals_content_and_summary :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{show_response(t, "# Doc\nhello teh world\n", "markdown", "text/markdown", 3, 3), version_written_response(4, 0)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "art_1"}, key_args("--base-version", "3", "--summary", "fix typo", "--replace", "teh", "--with", "the"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"version_no":4`) && strings.contains(r.out, `"link":"artifact://art_1@v4"`) && strings.contains(r.out, `"base_version":3`), r.out)
	testing.expect_value(t, fb.served, 2)

	show := fake_bridge_request(fb, 0)
	testing.expect_value(t, request_string(show, "method"), "agent.artifact.show")
	testing.expect_value(t, request_int(show, "version"), 3)

	update := fake_bridge_request(fb, 1)
	testing.expect_value(t, request_string(update, "method"), "agent.artifact.update")
	testing.expect_value(t, request_int(update, "base_version"), 3)
	testing.expect_value(t, request_string(update, "content_type"), "text/markdown")
	testing.expect_value(t, open_field(t, update, "content"), "# Doc\nhello the world\n")
	testing.expect_value(t, open_field(t, update, "change_summary"), "fix typo")
	testing.expect(t, !strings.contains(update, "hello the") && !strings.contains(update, "fix typo"), "no plaintext reaches the Bridge")
}

@(test)
test_artifact_patch_conflict_on_upload_exits_3 :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{show_response(t, "a\nb\n", "text", "text/plain", 3, 3), CONFLICT_RESPONSE})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "art_1"}, key_args("--base-version", "3", "--summary", "s", "--lines", "1", "--with", "A"))
	testing.expect_value(t, r.code, ARTIFACT_EXIT_CONFLICT)
	testing.expect(t, strings.contains(r.out, `"code":"version_conflict"`) && strings.contains(r.out, `"current_version":5`) && strings.contains(r.out, "--base-version 5"), r.out)
}

@(test)
test_artifact_patch_stale_base_fails_before_upload :: proc(t: ^testing.T) {
	// v3 is served, but the head has moved to v5: no update is ever sent.
	fb := fake_bridge_start(t, []string{show_response(t, "a\n", "text", "text/plain", 3, 5)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "artifact://art_1@v3"}, key_args("--base-version", "3", "--summary", "s", "--replace", "a", "--with", "b"))
	testing.expect_value(t, r.code, ARTIFACT_EXIT_CONFLICT)
	testing.expect(t, strings.contains(r.out, `"current_version":5`), r.out)
	testing.expect_value(t, fb.served, 1)
}

@(test)
test_artifact_patch_ambiguous_match_uploads_nothing :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{show_response(t, "x x\n", "text", "text/plain", 2, 2)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "art_1"}, key_args("--base-version", "2", "--summary", "s", "--replace", "x", "--with", "y"))
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.out, "nothing was uploaded") && strings.contains(r.out, "matches 2 times"), r.out)
	testing.expect_value(t, fb.served, 1)
}

@(test)
test_artifact_patch_overlapping_match_uploads_nothing :: proc(t: ^testing.T) {
	// "\n\n" occurs at offsets 1 and 2 of "x\n\n\ny": ambiguous, so only the
	// read happens and no agent.artifact.update is ever sent.
	fb := fake_bridge_start(t, []string{show_response(t, "x\n\n\ny", "text", "text/plain", 2, 2)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "art_1"}, key_args("--base-version", "2", "--summary", "s", "--replace", "\n\n", "--with", "\n"))
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.out, "nothing was uploaded") && strings.contains(r.out, "matches 2 times"), r.out)
	testing.expect_value(t, fb.served, 1)
}

@(test)
test_artifact_patch_bundle_round_trip :: proc(t: ^testing.T) {
	zip := bundle_fixture_for_versions()
	fb := fake_bridge_start(t, []string{show_response(t, zip, "html-bundle", "application/zip", 1, 1), version_written_response(2, 0)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_patch_run(fb.endpoint, "tok", []string{"patch", "art_1"}, key_args("--base-version", "1", "--summary", "hero", "--file", "index.html", "--element-id", "hero", "--with", "<section id=\"hero\">new</section>"))
	testing.expect_value(t, r.code, 0)
	uploaded := open_field(t, fake_bridge_request(fb, 1), "content")
	index, err := artifact_bundle_member(uploaded, "index.html")
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(index, "<section id=\"hero\">new</section>"), index)
	css, css_err := artifact_bundle_member(uploaded, "site.css")
	testing.expect(t, css_err == "" && css == "p{}", "untouched member survives the vault round trip")
	testing.expect_value(t, request_string(fake_bridge_request(fb, 1), "content_type"), "application/zip")
}

@(private = "file")
bundle_fixture_for_versions :: proc() -> string {
	files := []Html_Bundle_File{
		{path = HTML_BUNDLE_MANIFEST, data = transmute([]byte)string("{\"format_version\":1,\"entrypoint\":\"index.html\"}\n")},
		{path = "index.html", data = transmute([]byte)string("<body><section id=\"hero\">old</section></body>\n")},
		{path = "site.css", data = transmute([]byte)string("p{}")},
	}
	return string(html_bundle_write_zip(files, context.temp_allocator))
}

@(test)
test_artifact_update_preserves_type_and_seals :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{show_response(t, "old", "markdown", "text/markdown", 4, 4), version_written_response(5, 0)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_update_run(fb.endpoint, "tok", []string{"update", "art_1"}, key_args("--base-version", "4", "--summary", "rewrite", "--content", "# New body"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"version_no":5`), r.out)
	meta := fake_bridge_request(fb, 0)
	testing.expect(t, !strings.contains(meta, "with_content"), "update reads metadata only")
	update := fake_bridge_request(fb, 1)
	testing.expect_value(t, request_int(update, "base_version"), 4)
	testing.expect_value(t, request_string(update, "content_type"), "text/markdown")
	testing.expect_value(t, open_field(t, update, "content"), "# New body")
	testing.expect_value(t, open_field(t, update, "change_summary"), "rewrite")
}

@(test)
test_artifact_update_conflict_exits_3 :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{show_response(t, "old", "text", "text/plain", 4, 4), CONFLICT_RESPONSE})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_update_run(fb.endpoint, "tok", []string{"update", "art_1"}, key_args("--base-version", "4", "--summary", "x", "--content", "y"))
	testing.expect_value(t, r.code, ARTIFACT_EXIT_CONFLICT)
	testing.expect(t, strings.contains(r.out, "version_conflict"), r.out)
}

@(test)
test_artifact_rollback_seals_summary :: proc(t: ^testing.T) {
	fb := fake_bridge_start(t, []string{version_written_response(6, 2)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_rollback_run(fb.endpoint, "tok", []string{"rollback", "art_1"}, key_args("--to-version", "2", "--base-version", "5", "--summary", "restore v2"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"version_no":6`) && strings.contains(r.out, `"rollback_of":2`), r.out)
	req := fake_bridge_request(fb, 0)
	testing.expect_value(t, request_string(req, "method"), "agent.artifact.rollback")
	testing.expect_value(t, request_int(req, "target_version"), 2)
	testing.expect_value(t, request_int(req, "base_version"), 5)
	testing.expect_value(t, open_field(t, req, "change_summary"), "restore v2")
}

@(test)
test_artifact_versions_decrypts_summaries :: proc(t: ^testing.T) {
	sealed, _ := ctl_vault_seal("tightened intro", tkr(VERSIONS_TEST_KEY), context.temp_allocator)
	list := strings.concatenate({`{"v":1,"id":"r","ok":true,"data":{"data":[{"artifact_id":"art_1","version_no":2,"change_summary":"`, sealed, `"}],"meta":{"has_more":false}}}`, "\n"}, context.temp_allocator)
	fb := fake_bridge_start(t, []string{list})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_versions_run(fb.endpoint, "tok", []string{"versions", "artifact://art_1"}, key_args("--limit", "5"))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, "tightened intro") && !strings.contains(r.out, "vault:v2:"), r.out)
	req := fake_bridge_request(fb, 0)
	testing.expect_value(t, request_string(req, "method"), "agent.artifact.versions")
	testing.expect_value(t, request_string(req, "artifact_id"), "art_1")
	testing.expect_value(t, request_int(req, "limit"), 5)
}

@(test)
test_artifact_read_and_outline_pinned_version :: proc(t: ^testing.T) {
	doc := "# A\none\n## B\ntwo\n"
	fb := fake_bridge_start(t, []string{show_response(t, doc, "markdown", "text/markdown", 2, 4), show_response(t, doc, "markdown", "text/markdown", 2, 4)})
	if fb == nil do return
	defer fake_bridge_stop(fb)
	r := artifact_read_run(fb.endpoint, "tok", []string{"read", "artifact://art_1@v2"}, key_args("--section", "## B"))
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.out, "## B\ntwo\n")
	testing.expect_value(t, request_int(fake_bridge_request(fb, 0), "version"), 2)
	o := artifact_outline_run(fb.endpoint, "tok", []string{"outline", "art_1"}, key_args("--version", "2"))
	testing.expect_value(t, o.code, 0)
	testing.expect(t, strings.has_prefix(o.out, "art_1@v2 (current v4) markdown") && strings.contains(o.out, "L3-4 ## B") && !strings.contains(o.out, "two"), o.out)
}

@(test)
test_hub_show_version_picks_exact_version :: proc(t: ^testing.T) {
	page := `{"data":[{"artifact_id":"art_1","version_no":3,"size_bytes":9}],"meta":{"has_more":true}}`
	out, err := ctl_hub_pick_version(page, "art_1", 3)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.has_prefix(out, "{") && strings.contains(out, `"version_no":3`) && !strings.contains(out, "has_more"), out)
	// v7 does not exist: the page holds the newest version below it (v3); never show that.
	out, err = ctl_hub_pick_version(page, "art_1", 7)
	testing.expect(t, out == "" && strings.contains(err, `"code":"not_found"`) && strings.contains(err, "no version 7"), err)
	_, err = ctl_hub_pick_version(`{"data":[],"meta":{}}`, "art_1", 1)
	testing.expect(t, strings.contains(err, "not_found"), err)
	_, err = ctl_hub_pick_version(`{"error":{"code":"not_found","message":"artifact not found"}}`, "art_x", 1)
	testing.expect(t, strings.contains(err, "artifact not found"), "a Hub error body passes through")
}

@(test)
test_artifact_version_commands_validate_flags_before_calling :: proc(t: ^testing.T) {
	// No Bridge is listening: every case must be rejected locally with exit 2.
	cases := [][]string{
		{"--summary", "s", "--replace", "a", "--with", "b"},                        // no --base-version
		{"--base-version", "0", "--summary", "s", "--replace", "a", "--with", "b"}, // not positive
		{"--base-version", "2", "--replace", "a", "--with", "b"},                   // no --summary
		{"--base-version", "2", "--summary", "s"},                                  // no edit
	}
	for args in cases {
		r := artifact_patch_run("tcp:127.0.0.1:1", "tok", []string{"patch", "art_1"}, key_args(..args))
		testing.expectf(t, r.code == 2, "patch %v must be a usage error, got %d %s", args, r.code, r.out)
	}
	r := artifact_patch_run("tcp:127.0.0.1:1", "tok", []string{"patch", "artifact://art_1@v2"}, key_args("--base-version", "3", "--summary", "s", "--replace", "a", "--with", "b"))
	testing.expect_value(t, r.code, 2)
	r = artifact_update_run("tcp:127.0.0.1:1", "tok", []string{"update", "art_1"}, key_args("--base-version", "1", "--summary", "s", "--content", "a", "--stdin"))
	testing.expect_value(t, r.code, 2)
	r = artifact_rollback_run("tcp:127.0.0.1:1", "tok", []string{"rollback", "art_1"}, key_args("--to-version", "2", "--summary", "s"))
	testing.expect_value(t, r.code, 2)
	testing.expect(t, ctl_artifact_value_flag("--base-version") && ctl_artifact_value_flag("--with"), "artifact value flags are registered")
	tokens := command_tokens([]string{"ham-ctl", "artifact", "patch", "art_1", "--replace", "x", "--with", "y", "--base-version", "2"})
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 3)
}
