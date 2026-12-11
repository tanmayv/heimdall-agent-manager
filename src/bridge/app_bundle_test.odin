package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import bridgesvc "odin_test:lib/bridgesvc"

@(test)
test_bridge_app_bundle_launcher_maps_back_to_bin :: proc(t: ^testing.T) {
	launcher, ok := bridge_app_bundle_launcher_for("/Users/u/.local/share/heimdall/bridges/s/bin/ninjy-bridge.app/Contents/MacOS/ninjy-bridge")
	testing.expect(t, ok)
	testing.expect_value(t, launcher, "/Users/u/.local/share/heimdall/bridges/s/bin/ham-bridge")
	_, ok = bridge_app_bundle_launcher_for("/Users/u/.local/share/heimdall/bridges/s/bin/ham-bridge")
	testing.expect(t, !ok, "the bare binary is not the bundle")
	_, ok = bridge_app_bundle_launcher_for("/Applications/Other.app/Contents/MacOS/ninjy-bridge")
	testing.expect(t, !ok, "only ninjy-bridge.app maps back")
}

@(test)
test_bridge_app_bundle_exec_target_needs_bundle :: proc(t: ^testing.T) {
	root := bridge_app_bundle_test_dir(t)
	defer os.remove_all(root)
	bin := bridgesvc.pjoin(root, "bin")
	testing.expect(t, os.make_directory_all(bin) == nil)
	bare := bridgesvc.pjoin(bin, "ham-bridge")
	testing.expect(t, os.write_entire_file(bare, []byte{0}) == nil)

	_, ok := bridge_app_bundle_exec_target(bare)
	testing.expect(t, !ok, "no bundle: stay the bare binary")

	exe := bridge_app_bundle_exe(bin)
	testing.expect(t, os.make_directory_all(bridgesvc.pdir(exe)) == nil)
	testing.expect(t, os.write_entire_file(exe, []byte{0}) == nil)
	target, found := bridge_app_bundle_exec_target(bare)
	testing.expect(t, found)
	testing.expect_value(t, target, exe)

	_, ok = bridge_app_bundle_exec_target(exe)
	testing.expect(t, !ok, "the bundled executable never execs again")
	_, ok = bridge_app_bundle_exec_target(bridgesvc.pjoin(bin, "ham-ctl"))
	testing.expect(t, !ok, "only ham-bridge execs into the bundle")
}

@(test)
test_bridge_setup_stage_app_bundle_copies_when_present :: proc(t: ^testing.T) {
	root := bridge_app_bundle_test_dir(t)
	defer os.remove_all(root)
	bundle := bridgesvc.pjoin(root, "bundle")
	staging := bridgesvc.pjoin(root, "staging")
	testing.expect(t, os.make_directory_all(bundle) == nil)
	testing.expect(t, os.make_directory_all(staging) == nil)

	ok, msg := bridge_setup_stage_app_bundle(bundle, staging)
	testing.expect(t, ok, msg)
	testing.expect(t, !os.exists(bridgesvc.pjoin(staging, BRIDGE_APP_BUNDLE_DIR)), "no bundle shipped: nothing staged")

	src_exe := bridge_app_bundle_exe(bundle)
	testing.expect(t, os.make_directory_all(bridgesvc.pdir(src_exe)) == nil)
	testing.expect(t, os.write_entire_file(src_exe, []byte{1, 2, 3}) == nil)
	plist := bridgesvc.pjoin(bundle, BRIDGE_APP_BUNDLE_DIR, "Contents", "Info.plist")
	testing.expect(t, os.write_entire_file(plist, transmute([]byte)string("<plist/>")) == nil)

	ok, msg = bridge_setup_stage_app_bundle(bundle, staging)
	testing.expect(t, ok, msg)
	testing.expect(t, os.is_file(bridge_app_bundle_exe(staging)))
	testing.expect(t, os.is_file(bridgesvc.pjoin(staging, BRIDGE_APP_BUNDLE_DIR, "Contents", "Info.plist")))
}

@(private = "file")
bridge_app_bundle_test_dir :: proc(t: ^testing.T) -> string {
	home := os.get_env("HOME", context.temp_allocator)
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-bundle-%d", home, time.tick_now()._nsec)
	_ = os.remove_all(dir)
	testing.expect(t, os.make_directory_all(dir) == nil)
	return dir
}
