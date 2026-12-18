package main

import "core:strings"
import "core:testing"

// REQ-SBX-2: a sandbox launch fails closed until a sandbox launcher is available;
// host (or absent) modes are admitted as before.
@(test)
test_sandbox_launch_admission_fails_closed :: proc(t: ^testing.T) {
	saved := bridge_sandbox_launcher_available
	defer bridge_sandbox_launcher_available = saved
	bridge_sandbox_launcher_available = false
	testing.expect(t, bridge_sandbox_launch_admitted(`{"payload":{"agent_instance_id":"i"}}`), "absent mode is a host launch")
	testing.expect(t, bridge_sandbox_launch_admitted(`{"execution_mode":"host"}`), "host admitted")
	testing.expect(t, !bridge_sandbox_launch_admitted(`{"execution_mode":"sandbox"}`), "sandbox refused without a launcher")
	bridge_sandbox_launcher_available = true
	testing.expect(t, bridge_sandbox_launch_admitted(`{"execution_mode":"sandbox"}`), "sandbox admitted with a launcher")
}

// The legacy wake path carries the mode through to the launch command.
@(test)
test_wake_launch_json_carries_execution_mode :: proc(t: ^testing.T) {
	with := bridge_wake_launch_command_json("cmd", "inst", "", "worker", "claude", "opus", "agt", "A", "chain", "C", "", "proj", "/p", execution_mode = "sandbox")
	defer delete(with)
	testing.expect(t, strings.contains(with, `"execution_mode":"sandbox"`), "sandbox mode present")
	without := bridge_wake_launch_command_json("cmd", "inst", "", "worker", "claude", "opus", "agt", "A", "chain", "C", "", "proj", "/p")
	defer delete(without)
	testing.expect(t, !strings.contains(without, "execution_mode"), "omitted when empty")
}
