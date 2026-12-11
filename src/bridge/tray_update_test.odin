package main

import "core:fmt"
import "core:testing"

@(private = "file")
tray_update_test_doc: string

@(private = "file")
tray_update_test_get :: proc(url: string) -> (body: string, ok: bool, detail: string) {
	if tray_update_test_doc == "" do return "", false, "offline"
	return tray_update_test_doc, true, ""
}

@(test)
bridge_tray_update_offers_only_a_newer_signed_release :: proc(t: ^testing.T) {
	target, blocked := bridge_release_target()
	if blocked do return
	signed :: proc(target, tag: string) -> string {
		return fmt.tprintf(`{{"tag_name":"%s","draft":false,"prerelease":false,"assets":[{{"name":"%s"}},{{"name":"%s"}},{{"name":"%s"}}]}}`,
			tag, BRIDGE_RELEASE_MANIFEST, BRIDGE_RELEASE_MANIFEST_SIG, bridge_release_bundle_name(target, tag))
	}
	tray_update_test_doc = signed(target, "v0.5.157")
	tag, ok := bridge_tray_update_newer("0.5.156", tray_update_test_get)
	testing.expect(t, ok && tag == "v0.5.157", fmt.tprintf("newer release offered, got %q %v", tag, ok))
	tag, ok = bridge_tray_update_newer("0.5.157", tray_update_test_get)
	testing.expect(t, ok && tag == "", "the same version is not offered")
	tag, ok = bridge_tray_update_newer("0.6.0", tray_update_test_get)
	testing.expect(t, ok && tag == "", "an older release is not offered")

	// A release without this platform's signed bundle cannot be installed here.
	tray_update_test_doc = `{"tag_name":"v0.9.0","draft":false,"prerelease":false,"assets":[]}`
	tag, ok = bridge_tray_update_newer("0.5.156", tray_update_test_get)
	testing.expect(t, ok && tag == "", "unsigned or bundle-less release is not offered")

	tray_update_test_doc = ""
	tag, ok = bridge_tray_update_newer("0.5.156", tray_update_test_get)
	testing.expect(t, !ok && tag == "", "a failed lookup keeps the last answer")
}

@(test)
bridge_tray_update_found_is_shared :: proc(t: ^testing.T) {
	bridge_tray_update_set("v1.0.0")
	testing.expect_value(t, bridge_tray_update_get(), "v1.0.0")
	bridge_tray_update_set("")
	testing.expect_value(t, bridge_tray_update_get(), "")
}
