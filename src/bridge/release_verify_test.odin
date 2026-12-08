package main

// Signed-release checks on the bridge update paths. Bundles are signed with an
// ephemeral test key (never a real release key). The staged bundle's
// ham-bridge is a shell script that leaves a marker file when it runs, so each
// refusal test proves the staged binary was never executed.

import "core:crypto/blake2b"
import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import httpc "odin_test:lib/httpc"
import relsig "odin_test:supervisor/fetch"

Rel_Test_Key :: struct {
	priv:   ed25519.Private_Key,
	id_le:  [8]byte,
	key_id: string,
	pins:   Bridge_Release_Pins,
}

rel_test_key :: proc(id_byte: byte) -> Rel_Test_Key {
	k: Rel_Test_Key
	ok := ed25519.private_key_generate(&k.priv)
	assert(ok)
	for i in 0 ..< 8 do k.id_le[i] = id_byte + byte(i)
	pub: [32]byte
	ed25519.private_key_public_bytes(&k.priv, pub[:])
	blob := make([]byte, 42, context.temp_allocator)
	blob[0], blob[1] = 'E', 'd'
	copy(blob[2:10], k.id_le[:])
	copy(blob[10:], pub[:])
	text := fmt.tprintf("untrusted comment: minisign public key\n%s\n", base64.encode(blob, allocator = context.temp_allocator))
	parsed, err := relsig.parse_public_key(text)
	assert(err == nil)
	k.key_id = parsed.key_id
	pins := make([]relsig.Public_Key, 1, context.temp_allocator)
	pins[0] = parsed
	k.pins = pins
	return k
}

// rel_test_sign builds a prehashed minisign signature (what the release job's
// `minisign -S` writes) over message with the given trusted comment.
rel_test_sign :: proc(k: ^Rel_Test_Key, message: string, trusted_comment: string) -> string {
	digest: [blake2b.DIGEST_SIZE]byte
	ctx: blake2b.Context
	blake2b.init(&ctx)
	blake2b.update(&ctx, transmute([]byte)message)
	blake2b.final(&ctx, digest[:])
	sig: [64]byte
	ed25519.sign(&k.priv, digest[:], sig[:])
	blob := make([]byte, 74, context.temp_allocator)
	blob[0], blob[1] = 'E', 'D'
	copy(blob[2:10], k.id_le[:])
	copy(blob[10:], sig[:])
	global := make([]byte, 64 + len(trusted_comment), context.temp_allocator)
	copy(global, sig[:])
	copy(global[64:], trusted_comment)
	gsig: [64]byte
	ed25519.sign(&k.priv, global, gsig[:])
	return fmt.tprintf("untrusted comment: signature from minisign secret key\n%s\ntrusted comment: %s\n%s\n",
		base64.encode(blob, allocator = context.temp_allocator), trusted_comment,
		base64.encode(gsig[:], allocator = context.temp_allocator))
}

// rel_test_release returns a canonical manifest (release-manifest.py's form)
// for one bundle and its signature by k.
rel_test_release :: proc(k: ^Rel_Test_Key, tag, target: string, bundle: []byte) -> (manifest, signature: string) {
	sum := rel_test_sha256(bundle)
	b := strings.builder_make(context.temp_allocator)
	w :: strings.write_string
	w(&b, `{"commit":"`)
	w(&b, strings.repeat("ab", 20, context.temp_allocator))
	w(&b, `","journal_schema":0,"key_id":"`)
	w(&b, k.key_id)
	w(&b, `","kind":"heimdall-release-manifest","min_engine":0,"schema":1,"tag":"`)
	w(&b, tag)
	w(&b, `","targets":{"`)
	w(&b, target)
	w(&b, `":{"asset":"`)
	w(&b, bridge_release_bundle_name(target, tag))
	w(&b, `","sha256":"`)
	w(&b, sum)
	w(&b, `","size":`)
	strings.write_int(&b, len(bundle))
	w(&b, `}},"version":"`)
	w(&b, tag[1:])
	w(&b, "\"}\n")
	manifest = strings.to_string(b)
	now := time.time_to_unix(time.now())
	comment := strings.concatenate({`{"expires":`, fmt.tprint(now + 86400), `,"seq":`, fmt.tprint(now), `,"version":"`, tag, `"}`}, context.temp_allocator)
	return manifest, rel_test_sign(k, manifest, comment)
}

rel_test_sha256 :: proc(data: []byte) -> string {
	d: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, data, d[:])
	return string(hex.encode(d[:], context.temp_allocator))
}

// ---- verify_bundle: the shared check ----

@(test)
test_release_verify_bundle_signed_and_refusals :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/ham-relverify-%d", os.get_pid())
	_ = bridge_make_directory_all(dir)
	defer os.remove_all(dir)
	key := rel_test_key(0x10)
	other := rel_test_key(0x40)
	bundle := transmute([]byte)string("bundle-bytes")
	archive := fmt.tprintf("%s/b.tar.gz", dir)
	_ = os.write_entire_file(archive, bundle)
	manifest, sig := rel_test_release(&key, "v1.2.3", "linux-amd64", bundle)

	digest, ok, detail := bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)sig, "linux-amd64", "v1.2.3", archive, key.pins)
	testing.expect(t, ok, detail)
	testing.expect_value(t, digest, rel_test_sha256(bundle))

	// Signed by a key this build does not pin.
	_, foreign_sig := rel_test_release(&other, "v1.2.3", "linux-amd64", bundle)
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)foreign_sig, "linux-amd64", "v1.2.3", archive, key.pins)
	testing.expect(t, !ok && strings.contains(detail, "not signed by a trusted"), detail)
	// The embedded production pins never accept the test key.
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)sig, "linux-amd64", "v1.2.3", archive)
	testing.expect(t, !ok && strings.contains(detail, "key_unpinned"), detail)
	// An edited manifest (a different digest) no longer matches its signature.
	edited, _ := strings.replace_all(manifest, rel_test_sha256(bundle), strings.repeat("0", 64, context.temp_allocator), context.temp_allocator)
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)edited, transmute([]byte)sig, "linux-amd64", "v1.2.3", archive, key.pins)
	testing.expect(t, !ok && strings.contains(detail, "signature_invalid"), detail)
	// No signature at all.
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, nil, "linux-amd64", "v1.2.3", archive, key.pins)
	testing.expect(t, !ok, detail)
	// A genuine manifest for another release or target is not this bundle's.
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)sig, "linux-amd64", "v1.2.4", archive, key.pins)
	testing.expect(t, !ok && strings.contains(detail, "manifest_mismatch"), detail)
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)sig, "linux-arm64", "v1.2.3", archive, key.pins)
	testing.expect(t, !ok && strings.contains(detail, "manifest_mismatch"), detail)
	// Swapped bundle bytes.
	_ = os.write_entire_file(archive, transmute([]byte)string("bundle-bytez"))
	_, ok, detail = bridge_release_verify_bundle(transmute([]byte)manifest, transmute([]byte)sig, "linux-amd64", "v1.2.3", archive, key.pins)
	testing.expect(t, !ok && strings.contains(detail, "SHA-256 mismatch"), detail)
}

@(test)
test_bridge_update_source_refusal :: proc(t: ^testing.T) {
	sum := strings.repeat("a", 64, context.temp_allocator)
	testing.expect_value(t, bridge_update_source_refusal("https://github.com/o/r/releases/download/v1/x.tar.gz", sum), "")
	testing.expect_value(t, bridge_update_source_refusal("/api/v1/bridge/update/bundle", sum), "")
	for bad in ([]string{"file:///tmp/x.tar.gz", "/tmp/x.tar.gz", "x.tar.gz", "C:\\x.zip", "/api/../etc/x", "ftp://h/x"}) {
		testing.expectf(t, bridge_update_source_refusal(bad, sum) != "", "%s must be refused", bad)
	}
	testing.expect(t, strings.contains(bridge_update_source_refusal("https://h/x.tar.gz", ""), "SHA-256"))
	testing.expect(t, strings.contains(bridge_update_source_refusal("https://h/x.tar.gz", "  "), "SHA-256"))
	testing.expect_value(t, bridge_update_sibling_url("https://h/a/b/x.tar.gz?t=1", "m.json"), "https://h/a/b/m.json")
}

// ---- bridge_update_stage: the Hub-commanded path end to end ----

when ODIN_OS != .Windows {

rel_stage_mutex: sync.Mutex
rel_stage_bundle: []byte
rel_stage_manifest: string
rel_stage_signature: string
rel_stage_downloads: int

rel_stage_download :: proc(req: httpc.Request, dest: string) -> (int, httpc.Error) {
	rel_stage_downloads += 1
	url, _ := httpc.build_url(req.url, allocator = context.temp_allocator)
	if req.relay_target != "" do url = req.relay_target
	body: []byte
	switch {
	case strings.has_suffix(url, "/" + BRIDGE_RELEASE_MANIFEST_SIG):
		if rel_stage_signature == "" do return 404, .None
		body = transmute([]byte)rel_stage_signature
	case strings.has_suffix(url, "/" + BRIDGE_RELEASE_MANIFEST):
		if rel_stage_manifest == "" do return 404, .None
		body = transmute([]byte)rel_stage_manifest
	case:
		body = rel_stage_bundle
	}
	if os.write_entire_file(dest, body) != nil do return 0, .Io
	return 200, .None
}

Rel_Stage_Fixture :: struct {
	dir, stage, marker: string,
	bundle:             []byte,
	key:                Rel_Test_Key,
}

// rel_stage_fixture builds a real bundle whose bin/ham-bridge records that it ran.
rel_stage_fixture :: proc(t: ^testing.T, name: string) -> Rel_Stage_Fixture {
	f: Rel_Stage_Fixture
	f.dir = fmt.tprintf("/tmp/ham-relstage-%s-%d", name, os.get_pid())
	_ = os.remove_all(f.dir)
	src := fmt.tprintf("%s/src", f.dir)
	f.stage = fmt.tprintf("%s/stage", f.dir)
	f.marker = fmt.tprintf("%s/ran", f.dir)
	_ = bridge_make_directory_all(fmt.tprintf("%s/bin", src))
	_ = bridge_make_directory_all(f.stage)
	script := fmt.tprintf("#!/bin/sh\ntouch '%s'\necho 'ham-bridge 9.9.9 protocol 1'\n", f.marker)
	exe := fmt.tprintf("%s/bin/ham-bridge", src)
	_ = os.write_entire_file(exe, transmute([]byte)script)
	_ = os.chmod(exe, {.Read_User, .Write_User, .Execute_User})
	tarball := fmt.tprintf("%s/bundle.tar.gz", f.dir)
	_, terr, tok, _ := bridge_process_run_capture({"tar", "-czf", tarball, "-C", src, "bin"}, 30 * time.Second)
	testing.expect(t, tok, terr)
	data, _ := os.read_entire_file_from_path(tarball, context.temp_allocator)
	f.bundle = data
	f.key = rel_test_key(0x20)
	return f
}

rel_stage_run :: proc(f: ^Rel_Stage_Fixture, url, sha: string) -> (bool, string) {
	rel_stage_downloads = 0
	rel_stage_bundle = f.bundle
	_ = os.remove_all(f.stage)
	_ = bridge_make_directory_all(f.stage)
	_, ok, detail := bridge_update_stage(nil, "", "linux-amd64", "9.9.9", url, sha, f.stage, rel_stage_download, f.key.pins)
	return ok, detail
}

REL_STAGE_URL :: "https://github.com/o/r/releases/download/v9.9.9/heimdall-local-linux-amd64-v9.9.9.tar.gz"

@(test)
test_bridge_update_stage_signed_bundle_updates :: proc(t: ^testing.T) {
	sync.mutex_lock(&rel_stage_mutex)
	defer sync.mutex_unlock(&rel_stage_mutex)
	f := rel_stage_fixture(t, "ok")
	defer os.remove_all(f.dir)
	rel_stage_manifest, rel_stage_signature = rel_test_release(&f.key, "v9.9.9", "linux-amd64", f.bundle)
	ok, detail := rel_stage_run(&f, REL_STAGE_URL, rel_test_sha256(f.bundle))
	testing.expect(t, ok, detail)
	testing.expect(t, os.exists(f.marker), "a correctly signed bundle reaches the preflight")
	testing.expect_value(t, rel_stage_downloads, 3)
	// The Hub's digest may carry the sha256: prefix and any case.
	_ = os.remove(f.marker)
	ok, detail = rel_stage_run(&f, REL_STAGE_URL, strings.concatenate({"sha256:", strings.to_upper(rel_test_sha256(f.bundle), context.temp_allocator)}, context.temp_allocator))
	testing.expect(t, ok, detail)
}

@(test)
test_bridge_update_stage_never_runs_unverified_bundles :: proc(t: ^testing.T) {
	sync.mutex_lock(&rel_stage_mutex)
	defer sync.mutex_unlock(&rel_stage_mutex)
	f := rel_stage_fixture(t, "refuse")
	defer os.remove_all(f.dir)
	good_sum := rel_test_sha256(f.bundle)
	signed_manifest, signed_sig := rel_test_release(&f.key, "v9.9.9", "linux-amd64", f.bundle)
	other := rel_test_key(0x60)
	_, foreign_sig := rel_test_release(&other, "v9.9.9", "linux-amd64", f.bundle)

	Case :: struct {
		name, url, sha, manifest, signature, want: string,
	}
	local := fmt.tprintf("%s/bundle.tar.gz", f.dir) // a real file on this machine
	cases := []Case {
		{"unsigned (no manifest)", REL_STAGE_URL, good_sum, "", "", "signed release manifest"},
		{"unsigned (no signature)", REL_STAGE_URL, good_sum, signed_manifest, "", "signed release manifest"},
		{"signed by an unpinned key", REL_STAGE_URL, good_sum, signed_manifest, foreign_sig, "not signed by a trusted"},
		{"manifest edited after signing", REL_STAGE_URL, good_sum, strings.concatenate({signed_manifest[:len(signed_manifest) - 3], "X\"}\n"}, context.temp_allocator), signed_sig, "not signed by a trusted"},
		{"Hub-supplied local path", local, good_sum, signed_manifest, signed_sig, "not an http(s) or Hub URL"},
		{"Hub-supplied file:// URL", strings.concatenate({"file://", local}, context.temp_allocator), good_sum, signed_manifest, signed_sig, "not an http(s) or Hub URL"},
		{"empty sha256", REL_STAGE_URL, "", signed_manifest, signed_sig, "without a bundle SHA-256"},
		{"Hub digest disagrees with the signed one", REL_STAGE_URL, strings.repeat("0", 64, context.temp_allocator), signed_manifest, signed_sig, "SHA-256 mismatch"},
	}
	for c in cases {
		rel_stage_manifest, rel_stage_signature = c.manifest, c.signature
		ok, detail := rel_stage_run(&f, c.url, c.sha)
		testing.expectf(t, !ok, "%s: must be refused", c.name)
		testing.expectf(t, strings.contains(detail, c.want), "%s: got %q", c.name, detail)
		testing.expectf(t, !os.exists(f.marker), "%s: the staged binary ran", c.name)
		testing.expectf(t, !os.exists(fmt.tprintf("%s/bin/ham-bridge", f.stage)), "%s: the bundle was extracted", c.name)
		if strings.has_prefix(c.name, "Hub-supplied") || c.name == "empty sha256" {
			testing.expectf(t, rel_stage_downloads == 0, "%s: nothing may be fetched (%d downloads)", c.name, rel_stage_downloads)
		}
	}
}

}
