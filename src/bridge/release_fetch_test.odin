package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import httpc "odin_test:lib/httpc"

RELEASE_TEST_LIST :: `[
 {"tag_name":"v0.9.0","draft":false,"prerelease":true,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.9.0.tar.gz"}]},
 {"tag_name":"v0.8.1","draft":true,"prerelease":false,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.8.1.tar.gz"}]},
 {"tag_name":"v0.8.0","draft":false,"prerelease":false,"assets":[{"name":"heimdall-local-linux-amd64-v0.8.0.tar.gz"}]},
 {"tag_name":"v0.7.0","draft":false,"prerelease":false,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.7.0.tar.gz"},{"name":"heimdall-local-windows-amd64-v0.7.0.zip"}]}
]`

@(test)
test_release_select_latest_promoted :: proc(t: ^testing.T) {
	// Skips the prerelease, the draft and the release without a signed manifest.
	tag, err := bridge_release_select(RELEASE_TEST_LIST, "linux-amd64", "latest")
	testing.expect_value(t, err, "")
	testing.expect_value(t, tag, "v0.7.0")
	tag, err = bridge_release_select(RELEASE_TEST_LIST, "windows-amd64", "latest")
	testing.expect_value(t, tag, "v0.7.0")
	_, err = bridge_release_select(RELEASE_TEST_LIST, "darwin-arm64", "latest")
	testing.expect(t, strings.contains(err, "no promoted release"), err)
}

@(test)
test_release_select_explicit :: proc(t: ^testing.T) {
	// An explicit tag may be a prerelease (canary candidate)...
	tag, err := bridge_release_select(RELEASE_TEST_LIST, "linux-amd64", "v0.9.0")
	testing.expect_value(t, err, "")
	testing.expect_value(t, tag, "v0.9.0")
	// ...but never a draft, an unverifiable release or an unknown tag.
	_, err = bridge_release_select(RELEASE_TEST_LIST, "linux-amd64", "v0.8.1")
	testing.expect(t, strings.contains(err, "draft"), err)
	_, err = bridge_release_select(RELEASE_TEST_LIST, "linux-amd64", "v0.8.0")
	testing.expect(t, strings.contains(err, "cannot be verified"), err)
	_, err = bridge_release_select(RELEASE_TEST_LIST, "linux-amd64", "v9.9.9")
	testing.expect(t, strings.contains(err, "not found"), err)
	// The single-object form GitHub returns for /releases/tags/<tag>.
	tag, err = bridge_release_select(`{"tag_name":"v0.7.0","draft":false,"prerelease":false,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.7.0.tar.gz"}]}`, "linux-amd64", "v0.7.0")
	testing.expect_value(t, tag, "v0.7.0")
	_, err = bridge_release_select(`{"message":"Not Found"`, "linux-amd64", "latest")
	testing.expect(t, err != "", "malformed document must be refused")
	testing.expect(t, !bridge_release_tag_valid("../v1"), "path tags are invalid")
}

// The fetch tests serve a correctly signed manifest for "genuine" bundle bytes
// (ephemeral test key); release_test_download then writes other bytes.
release_test_mutex: sync.Mutex
release_test_manifest, release_test_signature: string

release_test_signed_get :: proc(url: string) -> (string, bool, string, bool) {
	if strings.has_suffix(url, "/" + BRIDGE_RELEASE_MANIFEST) do return release_test_manifest, true, "", true
	if strings.has_suffix(url, "/" + BRIDGE_RELEASE_MANIFEST_SIG) do return release_test_signature, true, "", true
	return "", false, "", false
}

release_test_sign_for :: proc(tag: string) -> Bridge_Release_Pins {
	key := rel_test_key(0x30)
	release_test_manifest, release_test_signature = rel_test_release(&key, tag, "linux-amd64", transmute([]byte)string("genuine"))
	return key.pins
}

release_test_get :: proc(url: string) -> (string, bool, string) {
	if body, ok, detail, hit := release_test_signed_get(url); hit do return body, ok, detail
	if url == BRIDGE_RELEASE_LATEST_URL do return RELEASE_TEST_LIST_LATEST, true, ""
	return "", false, "HTTP 404"
}

// What GitHub's /releases/latest returns for RELEASE_TEST_LIST: one object.
RELEASE_TEST_LIST_LATEST :: `{"tag_name":"v0.7.0","draft":false,"prerelease":false,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.7.0.tar.gz"},{"name":"heimdall-local-windows-amd64-v0.7.0.zip"}]}`

// release_test_many_get serves a 150-release repository: 130 prereleases above
// the promoted v0.5.0. A reader that pages the list from the top (the F9 bug)
// sees only prereleases on the first 100; only /releases/latest names v0.5.0.
release_test_many_get :: proc(url: string) -> (string, bool, string) {
	if body, ok, detail, hit := release_test_signed_get(url); hit do return body, ok, detail
	release :: proc(tag: string, pre: bool) -> string {
		// Not fmt: braces are fmt directives.
		return strings.concatenate({`{"tag_name":"`, tag, `","draft":false,"prerelease":`, "true" if pre else "false",
			`,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-`, tag, `.tar.gz"}]}`}, context.temp_allocator)
	}
	if url == BRIDGE_RELEASE_LATEST_URL do return release("v0.5.0", false), true, ""
	if strings.contains(url, "/releases?") {
		items := make([dynamic]string, context.temp_allocator)
		for i := 129; i >= 30; i -= 1 do append(&items, release(fmt.tprintf("v0.6.%d", i), true))
		return fmt.tprintf("[%s]", strings.join(items[:], ",", context.temp_allocator)), true, ""
	}
	return "", false, "HTTP 404"
}

@(test)
test_release_fetch_latest_beyond_one_hundred_releases :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/ham-release-many-%d", "/tmp", os.get_pid())
	_ = bridge_make_directory_all(dir)
	defer os.remove_all(dir)
	sync.mutex_lock(&release_test_mutex)
	defer sync.mutex_unlock(&release_test_mutex)
	pins := release_test_sign_for("v0.5.0")
	_, tag, err := bridge_release_fetch("latest", "linux-amd64", dir, release_test_many_get, release_test_download, pins)
	testing.expect_value(t, tag, "v0.5.0")
	testing.expect(t, strings.contains(err, "SHA-256 mismatch"), err) // the fake bundle is "tampered"
	// The latest object alone qualifies; a prerelease object never does.
	tag, err = bridge_release_select(`{"tag_name":"v0.6.1","draft":false,"prerelease":true,"assets":[{"name":"heimdall-release-manifest.json"},{"name":"heimdall-release-manifest.json.minisig"},{"name":"heimdall-local-linux-amd64-v0.6.1.tar.gz"}]}`, "linux-amd64", "latest")
	testing.expect_value(t, tag, "")
	testing.expect(t, strings.contains(err, "no promoted release"), err)
}

release_test_download :: proc(req: httpc.Request, dest: string) -> (int, httpc.Error) {
	_ = os.write_entire_file(dest, transmute([]byte)string("tampered"))
	return 200, .None
}

release_test_genuine_download :: proc(req: httpc.Request, dest: string) -> (int, httpc.Error) {
	_ = os.write_entire_file(dest, transmute([]byte)string("genuine"))
	return 200, .None
}

@(test)
test_release_fetch_refuses_unverified_bundle :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/ham-release-fetch-%d", "/tmp", os.get_pid())
	_ = bridge_make_directory_all(dir)
	defer os.remove_all(dir)
	sync.mutex_lock(&release_test_mutex)
	defer sync.mutex_unlock(&release_test_mutex)
	pins := release_test_sign_for("v0.7.0")
	bundle, tag, err := bridge_release_fetch("latest", "linux-amd64", dir, release_test_get, release_test_download, pins)
	testing.expect_value(t, tag, "v0.7.0")
	testing.expect_value(t, bundle, "")
	testing.expect(t, strings.contains(err, "SHA-256 mismatch"), err)
	testing.expect(t, !os.exists(fmt.tprintf("%s/heimdall-local-linux-amd64-v0.7.0.tar.gz", dir)), "a failed bundle is removed")
	// Correct bytes, but only the build's real pins: the test key is not trusted.
	_, _, err = bridge_release_fetch("latest", "linux-amd64", dir, release_test_get, release_test_genuine_download)
	testing.expect(t, strings.contains(err, "not signed by a trusted"), err)
	// A manifest or signature that cannot be fetched is a refusal, not a skip.
	release_test_signature = ""
	_, _, err = bridge_release_fetch("latest", "linux-amd64", dir, proc(url: string) -> (string, bool, string) {
		if strings.has_suffix(url, ".minisig") do return "", false, "HTTP 404"
		return release_test_get(url)
	}, release_test_genuine_download, pins)
	testing.expect(t, strings.contains(err, "cannot download " + BRIDGE_RELEASE_MANIFEST_SIG), err)
	_, _, err = bridge_release_fetch("v9.9.9", "linux-amd64", dir, release_test_get, release_test_download)
	testing.expect(t, strings.contains(err, "cannot list releases"), err)
	_, _, err = bridge_release_fetch("../x", "linux-amd64", dir, release_test_get, release_test_download)
	testing.expect(t, strings.contains(err, "invalid release tag"), err)
}
