// The remote bootstrap names (C3.1). Portable: agent_env.odin scrubs them from every
// agent environment on every OS, although only the Linux container ever sets them.
package main

import "core:strings"

// The bootstrap names the Worker's Durable Object sets (deploy/cloudflare README).
@(rodata)
REMOTE_BOOT_VARS := [?]string{
	"HEIMDALL_REMOTE_OWNER", "HEIMDALL_HUB_URL", "HEIMDALL_STATE_URL", "HEIMDALL_STATE_TOKEN",
	"HEIMDALL_BOOT_TOKEN", "HEIMDALL_START_ID", "HEIMDALL_STATE_SECRET", "HEIMDALL_PAIR_CODE", "HEIMDALL_PAIR_SALT",
}

// remote_boot_is_bootstrap_name: a name that must never reach the bridge's or an
// agent's environment (the bootstrap set, and every HEIMDALL_PAIR_/STATE_/BOOT_ name).
remote_boot_is_bootstrap_name :: proc(name: string) -> bool {
	upper := strings.to_upper(name, context.temp_allocator)
	for v in REMOTE_BOOT_VARS do if upper == v do return true
	for p in ([]string{"HEIMDALL_PAIR_", "HEIMDALL_STATE_", "HEIMDALL_BOOT_"}) do if strings.has_prefix(upper, p) do return true
	return upper == "HEIMDALL_START_ID"
}
