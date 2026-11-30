package main

import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_scope_argv_wraps_verbatim :: proc(t: ^testing.T) {
	got := bridge_scope_argv("/usr/bin/systemd-run", {"sh", "-c", "echo $X; exit 3"})
	testing.expect_value(t, got[0], "/usr/bin/systemd-run")
	testing.expect_value(t, got[len(got) - 4], "--")
	testing.expect_value(t, got[len(got) - 1], "echo $X; exit 3")
}

@(test)
test_scope_skipped_when_child_overrides_bus :: proc(t: ^testing.T) {
	req := Pty_Host_Spawn_Request{argv = {"sh", "-c", "true"}, env = {{"DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent"}}}
	testing.expect_value(t, len(bridge_scope_spawn_request(req).argv), 3)
	own := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	testing.expect(t, bridge_scope_env_matches({{"XDG_RUNTIME_DIR", own}, {"OTHER", "x"}}))
}

@(test)
test_scope_probe_fails_without_systemd_run :: proc(t: ^testing.T) {
	testing.expect(t, !bridge_scope_probe(""))
}

// Runs a real scope; skipped where there is no user manager.
@(test)
test_scope_execs_in_place :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		context.allocator = context.temp_allocator
		run := bridge_runtime_find_on_path("systemd-run")
		if !bridge_scope_probe(run) do return
		argv := bridge_scope_argv(run, {"sh", "-c", "cat /proc/self/cgroup; exit 7"})
		state, out, _, err := os.process_exec(os.Process_Desc{command = argv}, context.temp_allocator)
		testing.expect(t, err == nil)
		testing.expect_value(t, state.exit_code, 7)
		testing.expect(t, strings.contains(string(out), ".scope"))
	}
}
