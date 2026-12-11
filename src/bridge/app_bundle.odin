package main

// macOS app bundle for the Bridge (REQ-SIGN-1 follow-up). A bare Mach-O shows up
// in Keychain prompts, Login Items and Activity Monitor under its file name with
// the generic "exec" icon. Release bundles therefore also carry
//
//   bin/ninjy-bridge.app/Contents/MacOS/ninjy-bridge
//
// the same ham-bridge build, Developer ID signed as a bundle with the same
// identifier (ai.brolabs.ninjy.bridge) and team as bin/ham-bridge, so both
// satisfy one designated requirement — what the Keychain ACLs trust.
//
// bin/ham-bridge stays the entry point every service file, installer and update
// path names. On macOS it execs into the bundled copy first, keeping its pid and
// argv (ps, launchd and the runtime-pid checks still see bin/ham-bridge), so
// macOS attributes the process to ninjy-bridge.app. Code that locates siblings
// from its own executable path asks bridge_self_exe_path, which maps the bundled
// path back to bin/ham-bridge.

import "core:os"
import "core:strings"
import "core:sys/posix"
import bridgesvc "odin_test:lib/bridgesvc"

BRIDGE_APP_BUNDLE_DIR :: "ninjy-bridge.app"
BRIDGE_APP_EXECUTABLE :: "ninjy-bridge"
// Escape hatch: run the bare binary even when the bundle is present.
BRIDGE_APP_BUNDLE_DISABLE_ENV :: "HEIMDALL_BRIDGE_NO_APP_BUNDLE"

// bridge_app_bundle_exe is <bin_dir>/ninjy-bridge.app/Contents/MacOS/ninjy-bridge.
bridge_app_bundle_exe :: proc(bin_dir: string) -> string {
	return bridgesvc.pjoin(bin_dir, BRIDGE_APP_BUNDLE_DIR, "Contents", "MacOS", BRIDGE_APP_EXECUTABLE)
}

// bridge_app_bundle_launcher_for maps the bundled executable back to the
// bin/ham-bridge beside its bundle; ok=false for any other path.
bridge_app_bundle_launcher_for :: proc(exe: string) -> (launcher: string, ok: bool) {
	suffix := strings.concatenate({"/", BRIDGE_APP_BUNDLE_DIR, "/Contents/MacOS/", BRIDGE_APP_EXECUTABLE}, context.temp_allocator)
	if !strings.has_suffix(exe, suffix) do return "", false
	bin_dir := exe[:len(exe) - len(suffix)]
	if bin_dir == "" do return "", false
	return bridgesvc.pjoin(bin_dir, "ham-bridge"), true
}

// bridge_app_bundle_exec_target is the bundled executable that `exe` should exec
// into: only a file named ham-bridge whose bin dir holds the bundle.
bridge_app_bundle_exec_target :: proc(exe: string) -> (target: string, ok: bool) {
	if exe == "" || bridgesvc.pbase(exe) != "ham-bridge" do return "", false
	candidate := bridge_app_bundle_exe(bridgesvc.pdir(exe))
	if !os.is_file(candidate) do return "", false
	return candidate, true
}

// bridge_self_exe_path is this process's executable as the rest of the bridge
// should see it: bin/ham-bridge even while running from the app bundle.
bridge_self_exe_path :: proc(allocator := context.temp_allocator) -> (string, os.Error) {
	exe, err := os.get_executable_path(allocator)
	if err != nil do return exe, err
	if launcher, ok := bridge_app_bundle_launcher_for(exe); ok do return strings.clone(launcher, allocator), nil
	return exe, nil
}

// bridge_app_bundle_reexec replaces this process with the bundled executable on
// macOS, keeping pid, argv and environment. Returns when there is nothing to do
// or execv failed; the bare binary then simply carries on.
bridge_app_bundle_reexec :: proc() {
	when ODIN_OS != .Darwin || ODIN_TEST {
		return
	} else {
		if v, set := os.lookup_env(BRIDGE_APP_BUNDLE_DISABLE_ENV, context.temp_allocator); set && v != "" && v != "0" do return
		if len(os.args) == 0 do return
		exe, err := os.get_executable_path(context.temp_allocator)
		if err != nil do return
		target, ok := bridge_app_bundle_exec_target(exe)
		if !ok do return
		c_argv := make([]cstring, len(os.args) + 1, context.temp_allocator)
		for arg, i in os.args do c_argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
		posix.execv(strings.clone_to_cstring(target, context.temp_allocator), raw_data(c_argv))
	}
}
