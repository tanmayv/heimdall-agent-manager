package main

import "core:strings"
import contracts "odin_test:contracts"

// ham-sandbox image policy (docs/specs/sandboxed-agents.md §5.9, REQ-SBX-9).
// The Sandbox_Launcher (M1.2) calls bridge_sandbox_image_check with the image
// reference it is about to run and the labels `podman image inspect` reports;
// a refusal fails the launch closed.
SANDBOX_IMAGE_LABEL_VERSION     :: "org.heimdall.version"
SANDBOX_IMAGE_LABEL_CLAUDE_CODE :: "org.heimdall.claude_code"

Sandbox_Image_Refusal :: enum {
	None,
	Not_Digest_Pinned, // reference is not repo@sha256:<64 lowercase hex>
	Version_Missing,   // no org.heimdall.version label
	Version_Mismatch,  // label differs from this bridge's version
}

// bridge_sandbox_image_ref_pinned: only digest references are launched, so the
// bytes that run are exactly the ones the release pinned (tags can move).
// A ref may never start with '-' (it would read as a podman option); the launcher
// (M1.2) must still pass it after `--`, never as a bare argv option. The version
// label is a compatibility check only: the trusted control is the digest recorded
// in the release manifest (M1.2), which the launcher compares against.
bridge_sandbox_image_ref_pinned :: proc(ref: string) -> bool {
	if strings.has_prefix(ref, "-") || strings.count(ref, "@sha256:") != 1 do return false
	if strings.contains_any(ref, " \t\r\n") do return false
	at := strings.last_index(ref, "@sha256:")
	if at <= 0 do return false
	digest := ref[at + len("@sha256:"):]
	if len(digest) != 64 do return false
	for c in digest do if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	return true
}

// bridge_sandbox_image_check: the image must be digest-pinned and its
// org.heimdall.version label must equal the bridge version (ham-ctl and the
// agent-socket protocol inside the box track the bridge release).
bridge_sandbox_image_check :: proc(ref, label_version: string, bridge_version := contracts.APP_VERSION) -> Sandbox_Image_Refusal {
	if !bridge_sandbox_image_ref_pinned(ref) do return .Not_Digest_Pinned
	v := strings.trim_space(label_version)
	if v == "" do return .Version_Missing
	if strings.trim_prefix(v, "v") != strings.trim_prefix(strings.trim_space(bridge_version), "v") do return .Version_Mismatch
	return .None
}

bridge_sandbox_image_refusal_text :: proc(r: Sandbox_Image_Refusal) -> string {
	switch r {
	case .None:              return ""
	case .Not_Digest_Pinned: return "sandbox image must be referenced by digest (repo@sha256:...)"
	case .Version_Missing:   return "sandbox image has no org.heimdall.version label"
	case .Version_Mismatch:  return "sandbox image version does not match this bridge"
	}
	return "sandbox image refused"
}
