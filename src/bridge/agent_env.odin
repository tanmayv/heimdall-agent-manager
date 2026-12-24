package main

// Agent launch environment. Agents (PTY and ACP) inherit the user's environment,
// cloud and API credentials included, but never this bridge's own secrets: its
// Hub/bridge tokens, vault and enrolment material, or control tokens. The user can
// remove more names with [bridge].agent_env_deny. User shells are not filtered
// here (ham-pty-host itself drops the bridge's secrets from every child it starts).
//
// ham-pty-host spawns children from its own inherited environment plus the
// request's env pairs, so a PTY launch carries AGENT_ENV_REMOVE_MARKER naming what
// to remove: a current host removes those names, and each one is also sent empty
// so an older host, which only adds pairs, blanks it.

import "core:os"
import "core:strings"

AGENT_ENV_REMOVE_MARKER :: "HEIMDALL_ENV_REMOVE"

// The bridge's own secret names, matched by prefix and a credential-shaped word.
@(rodata)
AGENT_ENV_SECRET_PREFIXES := [?]string{"HEIMDALL_", "HAM_", "NINJY_"}
@(rodata)
AGENT_ENV_SECRET_WORDS := [?]string{"TOKEN", "SECRET", "KEYRING", "PASSWORD", "PRIVATE_KEY", "CREDENTIAL"}

// bridge_agent_env_is_bridge_secret: a HEIMDALL_/HAM_/NINJY_ variable that names a
// token, secret, keyring, password, credential or key.
bridge_agent_env_is_bridge_secret :: proc(name: string) -> bool {
	upper := strings.to_upper(name, context.temp_allocator)
	prefixed := false
	for p in AGENT_ENV_SECRET_PREFIXES do if strings.has_prefix(upper, p) do prefixed = true
	if !prefixed do return false
	// Remote mode bootstrap values (C3.1): never in an agent's environment.
	if remote_boot_is_bootstrap_name(name) do return true
	for w in AGENT_ENV_SECRET_WORDS do if strings.contains(upper, w) do return true
	return strings.has_suffix(upper, "_KEY")
}

// bridge_agent_env_denied: removed from an agent's inherited environment.
bridge_agent_env_denied :: proc(name: string, deny: []string) -> bool {
	if bridge_agent_env_is_bridge_secret(name) do return true
	for d in deny do if profile_env_name_equal(strings.trim_space(d), name) do return true
	return false
}

@(private = "file")
agent_env_name :: proc(entry: string) -> string {
	eq := strings.index_byte(entry, '=')
	return entry[:eq] if eq >= 0 else entry
}

// bridge_agent_env_strip drops denied names from an inherited "K=V" environment
// (temp allocator), except names the user set explicitly (keep: a provider
// profile's own environment). Apply it before the launch's own variables.
bridge_agent_env_strip :: proc(env: []string, deny: []string, keep: [][2]string = nil) -> []string {
	out := make([dynamic]string, 0, len(env), context.temp_allocator)
	outer: for entry in env {
		name := agent_env_name(entry)
		if bridge_agent_env_denied(name, deny) {
			for kv in keep do if profile_env_name_equal(kv[0], name) {
				append(&out, entry)
				continue outer
			}
			continue
		}
		append(&out, entry)
	}
	return out[:]
}

// bridge_agent_env_removals lists the inherited names a PTY launch must remove:
// denied names present in base (the environment ham-pty-host inherited from this
// bridge) that the launch does not set itself. Returns the marker and the empty
// pairs for older hosts (all strings cloned with allocator), or nil.
bridge_agent_env_removals :: proc(base: []string, spawn_env: [][2]string, deny: []string, allocator := context.allocator) -> [][2]string {
	names := make([dynamic]string, context.temp_allocator)
	outer: for entry in base {
		name := agent_env_name(entry)
		if name == "" || !bridge_agent_env_denied(name, deny) do continue
		for kv in spawn_env do if profile_env_name_equal(kv[0], name) do continue outer
		for n in names do if profile_env_name_equal(n, name) do continue outer
		append(&names, name)
	}
	if len(names) == 0 do return nil
	out := make([dynamic][2]string, 0, len(names) + 1, allocator)
	append(&out, [2]string{strings.clone(AGENT_ENV_REMOVE_MARKER, allocator), strings.join(names[:], ",", allocator)})
	for n in names do append(&out, [2]string{strings.clone(n, allocator), strings.clone("", allocator)})
	return out[:]
}

// bridge_agent_env_inherited is this process's environment (temp allocator); the
// pty-host daemon this bridge starts inherits the same one.
bridge_agent_env_inherited :: proc() -> []string {
	base, _ := os.environ(context.temp_allocator)
	return base
}
