package main

// Signed-release check for every bridge update path (the Hub's bridge_update
// command and `ham-bridge update --version`). A bundle is trusted only when the
// release's minisign-signed manifest (docs/release-signing.md) verifies with a
// key pinned in this build (scripts/release/minisign/*.pub, embedded by
// supervisor/fetch), names the expected tag, and lists this target's bundle
// with exactly the downloaded size and SHA-256. Download URLs and digests from
// the Hub or from GitHub's API are hints: they never stand in for the signature.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"
import relsig "odin_test:supervisor/fetch"

BRIDGE_RELEASE_MANIFEST :: relsig.MANIFEST_ASSET
BRIDGE_RELEASE_MANIFEST_SIG :: relsig.SIGNATURE_ASSET

// Bridge_Release_Pins selects the trusted keys: nil means the keys pinned in
// this build. Tests pass an ephemeral key.
Bridge_Release_Pins :: []relsig.Public_Key

// bridge_release_verify_bundle checks archive against the signed manifest for
// target at tag. digest is the verified lower-case SHA-256 (temp-allocated);
// detail is a user-facing refusal when ok is false.
bridge_release_verify_bundle :: proc(
	manifest, signature: []byte,
	target, tag, archive: string,
	pins: Bridge_Release_Pins = nil,
) -> (
	digest: string,
	ok: bool,
	detail: string,
) {
	asset := bridge_release_bundle_name(target, tag)
	opts := relsig.Verify_Options {
		target         = target,
		expected_tag   = tag,
		expected_asset = asset,
		now            = time.time_to_unix(time.now()),
		check_expiry   = true,
		pins           = pins,
	}
	m, err := relsig.verify_manifest(manifest, signature, opts, context.temp_allocator)
	if err != nil {
		return "", false, fmt.tprintf("release %s is not signed by a trusted Heimdall release key (%s: %s)", tag, relsig.code_name(relsig.error_code(err)), relsig.error_detail(err))
	}
	data, rerr := os.read_entire_file_from_path(archive, context.allocator)
	if rerr != nil do return "", false, fmt.tprintf("cannot read %s", archive)
	defer delete(data)
	sum: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, data, sum[:])
	actual := string(hex.encode(sum[:], context.temp_allocator))
	if actual != m.sha256 {
		return "", false, fmt.tprintf("SHA-256 mismatch for %s (signed %s, got %s)", asset, m.sha256, actual)
	}
	if i64(len(data)) != m.size {
		return "", false, fmt.tprintf("size mismatch for %s (signed %d bytes, got %d)", asset, m.size, len(data))
	}
	return actual, true, ""
}

// bridge_update_source_refusal vets the Hub's bundle location before anything
// is drained or downloaded (temp-allocated refusal, "" when acceptable). Only
// absolute http(s) URLs and Hub API paths are fetched; a local path or file://
// URL is refused, and the Hub's digest is required (it must also match the
// signed manifest later).
bridge_update_source_refusal :: proc(download_url, sha256: string) -> string {
	url := strings.trim_space(download_url)
	if url == "" do return "missing download_url"
	lower := strings.to_lower(url, context.temp_allocator)
	remote := strings.has_prefix(lower, "https://") || strings.has_prefix(lower, "http://")
	hub_api := strings.has_prefix(url, "/api/") && !strings.contains(url, "..") && !strings.contains(url, "\\")
	if !remote && !hub_api do return "refusing an update bundle that is not an http(s) or Hub URL"
	if strings.trim_space(sha256) == "" do return "refusing an update without a bundle SHA-256"
	return ""
}

// bridge_update_sibling_url names an asset next to the bundle at download_url
// (release assets share a directory; query and fragment are dropped).
bridge_update_sibling_url :: proc(download_url, name: string) -> string {
	base := download_url
	if q := strings.index_any(base, "?#"); q >= 0 do base = base[:q]
	if slash := strings.last_index_byte(base, '/'); slash >= 0 do base = base[:slash + 1]
	return strings.concatenate({base, name}, context.temp_allocator)
}

// bridge_update_read_small reads a downloaded manifest or signature, refusing
// anything over the verifier's 1 MiB cap before loading it.
bridge_update_read_small :: proc(path: string) -> (data: []byte, ok: bool) {
	info, serr := os.stat(path, context.temp_allocator)
	if serr != nil || info.size > relsig.MAX_MANIFEST_BYTES do return nil, false
	bytes, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	return bytes, rerr == nil
}

// bridge_update_stage carries a Hub bridge_update from download to a staged,
// verified binary under stage_dir: download the bundle and the release's signed
// manifest, verify both (and the Hub's digest hint) BEFORE anything is
// extracted, then unpack and run the staged `ham-bridge --version` preflight.
// On failure the caller removes stage_dir. Each milestone goes to the Hub as
// progress so the UI shows it live.
bridge_update_stage :: proc(
	conn: ^ws.Connection,
	command_id, target, target_version, download_url, sha256, stage_dir: string,
	download: Bridge_Update_Download = httpc.download_to_file,
	pins: Bridge_Release_Pins = nil,
) -> (
	bridge_binary: string,
	ok: bool,
	detail: string,
) {
	if refusal := bridge_update_source_refusal(download_url, sha256); refusal != "" do return "", false, refusal
	tag := bridge_release_tag_for(target_version)
	if !bridge_release_tag_valid(tag) do return "", false, fmt.tprintf("invalid target_version %q", target_version)

	_ = bridge_update_send_progress(conn, command_id, "downloading", 20, "Downloading update tarball...")
	tarball_path := fmt.tprintf("%s/bundle.tar.gz", stage_dir)
	if dl_ok, dl_error := bridge_update_download(download_url, tarball_path, download); !dl_ok {
		blog_error(.update_download_failed, blog_sym(.stage, .download))
		return "", false, dl_error
	}
	manifest_path := fmt.tprintf("%s/%s", stage_dir, BRIDGE_RELEASE_MANIFEST)
	signature_path := fmt.tprintf("%s/%s", stage_dir, BRIDGE_RELEASE_MANIFEST_SIG)
	for pair in ([][2]string{{BRIDGE_RELEASE_MANIFEST, manifest_path}, {BRIDGE_RELEASE_MANIFEST_SIG, signature_path}}) {
		if dl_ok, dl_error := bridge_update_download(bridge_update_sibling_url(download_url, pair[0]), pair[1], download); !dl_ok {
			blog_error(.update_download_failed, blog_sym(.stage, .download))
			return "", false, fmt.tprintf("cannot download the signed release manifest (%s): %s", pair[0], dl_error)
		}
	}
	_ = bridge_update_send_progress(conn, command_id, "downloaded", 40, "Update tarball downloaded.")

	// 4. Signature, tag, target, size and digest, before extraction.
	_ = bridge_update_send_progress(conn, command_id, "verifying", 45, "Verifying the signed release manifest...")
	manifest, m_ok := bridge_update_read_small(manifest_path)
	signature, s_ok := bridge_update_read_small(signature_path)
	if !m_ok || !s_ok {
		blog_error(.update_apply_failed, blog_sym(.stage, .verify))
		return "", false, "the release manifest or its signature is missing or too large"
	}
	digest, verified, why := bridge_release_verify_bundle(manifest, signature, target, tag, tarball_path, pins)
	if !verified {
		blog_error(.update_apply_failed, blog_sym(.stage, .verify))
		return "", false, why
	}
	hinted := strings.trim_space(sha256)
	if strings.has_prefix(hinted, "sha256:") do hinted = hinted[len("sha256:"):]
	if !strings.equal_fold(hinted, digest) {
		blog_error(.update_apply_failed, blog_sym(.stage, .verify))
		return "", false, fmt.tprintf("SHA-256 mismatch for bundle (Hub said %s, signed %s)", hinted, digest)
	}
	_ = bridge_update_send_progress(conn, command_id, "verified", 55, "Signed release manifest and bundle checksum verified.")

	// 5. Extract.
	_ = bridge_update_send_progress(conn, command_id, "extracting", 60, "Extracting update tarball...")
	tar_out, tar_err, tar_ok, _ := bridge_process_run_capture({"tar", "-xzf", tarball_path, "-C", stage_dir}, 30 * time.Second)
	defer {delete(tar_out); delete(tar_err)}
	if !tar_ok {
		blog_error(.update_apply_failed, blog_sym(.stage, .extract))
		return "", false, "tarball extraction failed"
	}

	// 6. In-situ preflight: locate ham-bridge and run `<stage>/bin/ham-bridge --version`.
	_ = bridge_update_send_progress(conn, command_id, "preflight", 70, "Validating staged bridge binaries...")
	stage_bin_dir := fmt.tprintf("%s/bin", stage_dir)
	bridge_binary = fmt.tprintf("%s/ham-bridge%s", stage_bin_dir, BRIDGE_EXE_SUFFIX)
	if !os.exists(bridge_binary) {
		candidates := []string {
			fmt.tprintf("%s/extract/bin/ham-bridge%s", stage_dir, BRIDGE_EXE_SUFFIX),
			fmt.tprintf("%s/heimdall-cloudtop/bin/ham-bridge%s", stage_dir, BRIDGE_EXE_SUFFIX),
			fmt.tprintf("%s/ham-bridge%s", stage_dir, BRIDGE_EXE_SUFFIX),
		}
		found := false
		for c in candidates {
			if os.exists(c) {
				_ = bridge_make_directory_all(stage_bin_dir)
				if bridge_update_copy_file(c, bridge_binary) {
					found = true
					break
				}
			}
		}
		if !found {
			blog_error(.update_apply_failed, blog_sym(.stage, .preflight), blog_sym(.reason, .missing_binary))
			return "", false, "ham-bridge executable not found in staged bundle"
		}
	}
	_ = os.chmod(bridge_binary, os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other})
	pf_out, pf_err, pf_ok, _ := bridge_process_run_capture({bridge_binary, "--version"}, 5 * time.Second)
	defer {delete(pf_out); delete(pf_err)}
	if !pf_ok {
		blog_error(.update_apply_failed, blog_sym(.stage, .preflight), blog_sym(.reason, .not_executable))
		return "", false, fmt.tprintf("preflight execution check failed (%s --version)", bridge_binary)
	}
	if !bridge_update_staged_version_matches(pf_out, target_version) {
		return "", false, fmt.tprintf("staged bridge version does not match requested %s", target_version)
	}
	return bridge_binary, true, ""
}
