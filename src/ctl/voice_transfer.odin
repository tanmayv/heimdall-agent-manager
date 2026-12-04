package main

import "core:fmt"
import "core:os"
import "core:strings"
import c "odin_test:contracts"

ctl_agent_voice :: proc(endpoint, token: string, tokens, args: []string) {
	target := strings.trim_space(pos(tokens, 1))
	back := has_flag(args, "--back")
	summary := strings.trim_space(option_value(args, "--summary", ""))
	if pos(tokens, 0) != "transfer" || len(tokens) > 2 || (target != "") == back || summary == "" || len(summary) > c.VOICE_HANDOFF_MAX_BYTES {
		fmt.println(`{"ok":false,"message":"Use ham-ctl voice transfer <instance-id|name> --summary <text> or ham-ctl voice transfer --back --summary <text>. Summary must be 1 to 1024 bytes."}`)
		os.exit(1)
	}
	// Handoff text takes the same sealed message path as agent chat.
	body := ctl_seal_or_exit(summary, ctl_vault_keyring_for_write(args))
	fields := json_object(json_kv("target", target), json_kv("summary", body), json_kv_raw("back", "true" if back else "false"))
	ctl_agent_call_task(endpoint, token, "agent.voice.transfer", fields, args)
}
