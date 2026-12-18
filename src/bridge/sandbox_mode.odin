package main

import "core:strings"
import "core:sync"

// Sandboxed agents (docs/specs/sandboxed-agents.md). The hub resolves each
// instance's execution mode and sends it in the launch payload. M1.1 only admits
// or refuses: the Podman launcher arrives in M1.2, and until a launcher is
// registered (and the bridge advertises contracts.BRIDGE_FEATURE_SANDBOX_PODMAN)
// every sandbox launch fails closed.
SANDBOX_EXECUTION_MODE :: "sandbox"

// bridge_sandbox_launcher_available is set by the sandbox launcher once it has
// verified its runtime (M1.2). Nothing sets it yet.
bridge_sandbox_launcher_available := false

bridge_sandbox_launch_admitted :: proc(command_json: string) -> bool {
	mode := extract_json_string(command_json, "execution_mode", "")
	defer delete(mode)
	if strings.trim_space(mode) != SANDBOX_EXECUTION_MODE do return true
	return sync.atomic_load(&bridge_sandbox_launcher_available)
}
