package main

import "core:strings"
import "core:sync"

// Sandboxed agents (docs/specs/sandboxed-agents.md). The hub resolves each
// instance's execution mode and sends it in the launch payload. A sandbox launch
// fails closed unless the Podman launcher (sandbox_launcher.odin) has verified
// its runtime and image and the bridge advertises
// contracts.BRIDGE_FEATURE_SANDBOX_PODMAN.
SANDBOX_EXECUTION_MODE :: "sandbox"

// bridge_sandbox_launcher_available is set by launcher detection once it has
// verified rootless Podman and the pinned image.
bridge_sandbox_launcher_available := false

// bridge_sandbox_can_launch: what the bridge advertises as sandbox.podman: a
// detected launcher and, when boxes run in the Podman VM, a healthy VM (the
// feature is withdrawn while the VM is down; REQ-SBX-RES-1).
bridge_sandbox_can_launch :: proc() -> bool {
	if !sync.atomic_load(&bridge_sandbox_launcher_available) do return false
	when ODIN_OS == .Windows {
		return true
	} else {
		// Apple runtime: withdrawn while its services or the pinned image are
		// unhealthy, as for the Podman VM.
		if sync.atomic_load(&sandbox_launch_on_apple) do return sync.atomic_load(&sandbox_apple_healthy)
		return !sandbox_launch_in_vm || sync.atomic_load(&sandbox_vm_healthy)
	}
}

// bridge_launch_is_sandbox is the one reading of a launch payload's execution
// mode (trimmed), shared by admission and the launch path so they never disagree.
bridge_launch_is_sandbox :: proc(command_json: string) -> bool {
	mode := extract_json_string(command_json, "execution_mode", "")
	defer delete(mode)
	return strings.trim_space(mode) == SANDBOX_EXECUTION_MODE
}

bridge_sandbox_launch_admitted :: proc(command_json: string) -> bool {
	if !bridge_launch_is_sandbox(command_json) do return true
	return sync.atomic_load(&bridge_sandbox_launcher_available)
}

// What agent.sandbox.attach did with a bridge.sock connection.
Sandbox_Attach_Outcome :: enum {
	Not_Attach, // another method: serve the line normally
	Attached,   // the channel owns the socket now
	Refused,    // an attach that failed: close the connection, never serve it
	Granted,    // macOS: the stream grant was sent; close the connection
}

// What the spawn path does with an instance's provider argv.
Sandbox_Spawn_Outcome :: enum {
	Host,    // no sandbox launch registered: run as usual
	Wrapped, // run through the sandbox wrapper
	Refused, // a sandbox launch that cannot be wrapped: fail closed, never run on the host
}
