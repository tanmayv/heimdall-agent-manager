package main

import "core:testing"

@(test)
test_sandbox_image_digest_pin_and_version_label :: proc(t: ^testing.T) {
	d :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	pinned :: "ghcr.io/tanmayv/heimdall-sandbox@sha256:" + d
	testing.expect(t, bridge_sandbox_image_ref_pinned(pinned), "digest reference is pinned")
	testing.expect(t, bridge_sandbox_image_ref_pinned("ghcr.io/x/y:0.5.161@sha256:" + d), "tag plus digest is pinned")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/tanmayv/heimdall-sandbox:0.5.161"), "a tag alone is not pinned")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y@sha256:ABC"), "short digest refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y@sha256:" + "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef"), "uppercase hex refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("@sha256:" + d), "no repository refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y@sha256:" + d + "0"), "65-char digest refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y@sha256:" + d + "x"), "trailing characters refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y@sha256:" + d + "@sha256:" + d), "a second digest refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("-ghcr.io/x/y@sha256:" + d), "a ref that reads as an option refused")
	testing.expect(t, !bridge_sandbox_image_ref_pinned("ghcr.io/x/y @sha256:" + d), "whitespace refused")

	testing.expect_value(t, bridge_sandbox_image_check(pinned, "0.5.161", "0.5.161"), Sandbox_Image_Refusal.None)
	testing.expect_value(t, bridge_sandbox_image_check(pinned, "v0.5.161", "0.5.161"), Sandbox_Image_Refusal.None)
	testing.expect_value(t, bridge_sandbox_image_check(pinned, "  0.5.161 ", "0.5.161"), Sandbox_Image_Refusal.None)
	testing.expect_value(t, bridge_sandbox_image_check(pinned, "0.5.161", "v0.5.161"), Sandbox_Image_Refusal.None)
	testing.expect_value(t, bridge_sandbox_image_check(pinned, "0.5.160", "0.5.161"), Sandbox_Image_Refusal.Version_Mismatch)
	testing.expect_value(t, bridge_sandbox_image_check(pinned, "", "0.5.161"), Sandbox_Image_Refusal.Version_Missing)
	testing.expect_value(t, bridge_sandbox_image_check("ham-sandbox:0.5.161", "0.5.161", "0.5.161"), Sandbox_Image_Refusal.Not_Digest_Pinned)
	testing.expect(t, bridge_sandbox_image_refusal_text(.Version_Mismatch) != "", "every refusal has text")
}
