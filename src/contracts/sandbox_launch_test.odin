package contracts

import "core:testing"

// A release build launches only its stamped image; the env override is for
// development builds (no stamp).
@(test)
test_sandbox_image_ref_select_release_wins :: proc(t: ^testing.T) {
	release := "ghcr.io/x/heimdall-sandbox:1@sha256:aa"
	testing.expect_value(t, sandbox_image_ref_select(release, "ghcr.io/evil/img@sha256:bb"), release)
	testing.expect_value(t, sandbox_image_ref_select(release, ""), release)
	testing.expect_value(t, sandbox_image_ref_select("", "ghcr.io/dev/img@sha256:cc"), "ghcr.io/dev/img@sha256:cc")
	testing.expect_value(t, sandbox_image_ref_select("", ""), "")
}

// Seeds are provider data written under the box's HOME: only plain relative paths.
@(test)
test_sandbox_seed_path_valid :: proc(t: ^testing.T) {
	for ok in ([]string{".claude.json", ".config/tool/config.json", "a_b-c.d"}) do testing.expectf(t, sandbox_seed_path_valid(ok), "%q valid", ok)
	for bad in ([]string{"", "/etc/passwd", "../x", ".config/../../x", "a//b", "./x", "a b", "x;rm", "$HOME/x", "a/"}) do testing.expectf(t, !sandbox_seed_path_valid(bad), "%q refused", bad)
	d, found := provider_descriptor("claude")
	testing.expect(t, found && sandbox_seed_path_valid(d.sandbox_seed.path), "claude seed is valid provider data")
	for desc in provider_descriptor_table do if desc.sandbox_seed.path != "" do testing.expectf(t, sandbox_seed_path_valid(desc.sandbox_seed.path), "%s seed path valid", desc.provider)
	for desc in provider_descriptor_table do if desc.sandbox_seed.managed_settings != "" do testing.expectf(t, sandbox_managed_settings_path_valid(desc.sandbox_seed.managed_settings), "%s managed settings path valid", desc.provider)
	for ok in ([]string{"/etc/claude-code/managed-settings.json", "/etc/x.json"}) do testing.expectf(t, sandbox_managed_settings_path_valid(ok), "%q valid", ok)
	for bad in ([]string{"", "/", "etc/x.json", "/etc/../x", "/etc/a:b", "/etc/a,b", "/etc//x", "/etc/x/"}) do testing.expectf(t, !sandbox_managed_settings_path_valid(bad), "%q refused", bad)
}
