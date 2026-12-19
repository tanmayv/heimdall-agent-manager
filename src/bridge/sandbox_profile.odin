#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// The project's tool profile (docs/specs/sandboxed-agents.md §5.11, REQ-SBX-14;
// M2.1). Three user-owned sections of <project>/.ninjy/sandbox.json, read from
// the HOST checkout at every launch and enforced by the bridge:
//
//   {"tools":    {"allow": ["npm", "python3"]},
//    "ham_ctl":  {"allow": ["agent.artifact.create"]},
//    "provider": {"settings": {"permissions": {"deny": ["Bash(curl:*)"]}}}}
//
// tools.allow    which optional image tools are present. Every other catalog
//                tool's paths are masked (podman --security-opt mask=): a file
//                reads as /dev/null and a directory as empty, and the box can
//                neither unmount nor overwrite them (read-only rootfs, no caps).
//                Absent: the catalog default (what the M1 image had).
// ham_ctl.allow  channel methods beyond the M1 profile, only from
//                SANDBOX_CHANNEL_OPTIONAL_METHODS. Absent: none.
// provider.settings  a JSON object mounted READ-ONLY at the provider's managed
//                settings path (descriptor data), which outranks the CLI's own
//                user and project settings.
//
// Agents cannot change any of it: the bridge applies it outside the box, the
// settings file is a read-only mount, and bundle ingest refuses any box commit
// that touches the policy file (sandbox_bundle.odin).

SANDBOX_TOOLS_CATALOG_JSON :: #load("sandbox_tools.json", string)
SANDBOX_PROVIDER_SETTINGS_MAX_BYTES :: 16 * 1024
SANDBOX_PROVIDER_SETTINGS_FILE :: "provider-settings.json"

// SANDBOX_CHANNEL_OPTIONAL_METHODS: what a profile may add to the M1 profile
// (SANDBOX_CHANNEL_METHODS). Only verbs whose reach is already confined:
//   agent.artifact.create  the hub pins chain, task and project to the
//                          instance's own (agent_action_artifact_create_handler)
//   agent.memory.propose   a pending proposal the owner must approve; the bridge
//                          pins its scope to the channel's project
// Anything else stays refused whatever the profile says. The by-id artifact
// verbs (show/content/versions/update) and artifact.list reach every artifact
// of the account (owner check only), so they would lift the own-chain read
// bound vault.open relies on (§5.3, C7); also refused: task authoring, lease
// transfer, fleet and instance control, user verdicts, memory/topic reads
// (C8), browser, secure forms, host shell and apps.
SANDBOX_CHANNEL_OPTIONAL_METHODS :: []string{
	"agent.artifact.create",
	"agent.memory.propose",
}

Sandbox_Tool :: struct {
	name:  string,
	apk:   []string,
	paths: []string,
	globs: []string,
}

Sandbox_Tool_Catalog :: struct {
	default: []string,
	tools:   []Sandbox_Tool,
}

// sandbox_tool_catalog parses the embedded catalog (into the temp allocator).
sandbox_tool_catalog :: proc() -> (catalog: Sandbox_Tool_Catalog, ok: bool) {
	if err := json.unmarshal_string(SANDBOX_TOOLS_CATALOG_JSON, &catalog, allocator = context.temp_allocator); err != nil do return {}, false
	return catalog, true
}

sandbox_tool_known :: proc(catalog: Sandbox_Tool_Catalog, name: string) -> bool {
	for t in catalog.tools do if t.name == name do return true
	return false
}

sandbox_optional_method :: proc(method: string) -> bool {
	for m in SANDBOX_CHANNEL_OPTIONAL_METHODS do if m == method do return true
	return false
}

// Sandbox_Profile is the parsed, validated tool profile (heap-owned once
// adopted by a Sandbox_Boundary). nil slices / "" mean "section absent".
Sandbox_Profile :: struct {
	tools_set:         bool,
	tools_allow:       []string,
	ham_ctl_allow:     []string,
	provider_settings: string, // compact JSON object; "" = none
}

// sandbox_profile_parse validates the profile sections of a policy document.
// Every list entry must name a catalog tool / optional method; settings must be
// an object under SANDBOX_PROVIDER_SETTINGS_MAX_BYTES. Strings land in the heap.
sandbox_profile_parse :: proc(document: string) -> (p: Sandbox_Profile, ok: bool, reason: string) {
	ta := context.temp_allocator
	// A typo in a restricting control must not silently give the defaults:
	// unknown keys in the three sections, and a null list, are refused.
	if why := sandbox_profile_keys_check(document); why != "" do return {}, false, why
	Lists :: struct {
		tools:   struct { allow: Maybe([]string) },
		ham_ctl: struct { allow: Maybe([]string) },
	}
	lists: Lists
	if err := json.unmarshal_string(document, &lists, allocator = ta); err != nil do return {}, false, "tools.allow and ham_ctl.allow must be lists of strings"
	catalog, cok := sandbox_tool_catalog()
	if !cok do return {}, false, "the bridge's sandbox tool catalog is invalid"
	if list, has := lists.tools.allow.?; has {
		for name in list {
			if !sandbox_tool_known(catalog, name) do return {}, false, fmt.tprintf("tools.allow entry %q is not an optional tool of the sandbox image", name)
		}
		p.tools_set = true
		p.tools_allow = sandbox_strings_dedup_clone(list)
	}
	if list, has := lists.ham_ctl.allow.?; has {
		for m in list {
			if !sandbox_optional_method(m) do return sandbox_profile_fail(&p, fmt.tprintf("ham_ctl.allow entry %q is not a verb a profile may enable", m))
		}
		p.ham_ctl_allow = sandbox_strings_dedup_clone(list)
	}
	value, perr := json.parse(transmute([]byte)document, json.DEFAULT_SPECIFICATION, true, ta)
	if perr != .None do return sandbox_profile_fail(&p, "not valid JSON for the sandbox policy")
	root, _ := value.(json.Object)
	if provider, has := root["provider"]; has {
		pobj, is_obj := provider.(json.Object)
		if !is_obj do return sandbox_profile_fail(&p, "provider must be an object")
		if settings, has_settings := pobj["settings"]; has_settings {
			if _, is_settings_obj := settings.(json.Object); !is_settings_obj do return sandbox_profile_fail(&p, "provider.settings must be a JSON object")
			out, merr := json.marshal(settings, allocator = ta)
			if merr != nil do return sandbox_profile_fail(&p, "cannot encode provider.settings")
			if len(out) > SANDBOX_PROVIDER_SETTINGS_MAX_BYTES do return sandbox_profile_fail(&p, "provider.settings is larger than 16 KiB")
			p.provider_settings = strings.clone(string(out), runtime.heap_allocator())
		}
	}
	return p, true, ""
}

@(private = "file")
SANDBOX_PROFILE_SECTION_KEYS :: [][2]string{{"tools", "allow"}, {"ham_ctl", "allow"}, {"provider", "settings"}}

@(private = "file")
sandbox_profile_keys_check :: proc(document: string) -> string {
	value, perr := json.parse(transmute([]byte)document, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != .None do return "not valid JSON for the sandbox policy"
	root, is_obj := value.(json.Object)
	if !is_obj do return "the sandbox policy must be a JSON object"
	for pair in SANDBOX_PROFILE_SECTION_KEYS {
		section, has := root[pair[0]]
		if !has do continue
		obj, sec_obj := section.(json.Object)
		if !sec_obj do return fmt.tprintf("%s must be an object", pair[0])
		for key, v in obj {
			if key != pair[1] do return fmt.tprintf("unknown key %s.%s in the sandbox profile (only %s.%s)", pair[0], key, pair[0], pair[1])
			if _, is_null := v.(json.Null); is_null do return fmt.tprintf("%s.%s must not be null (omit it for the default)", pair[0], key)
		}
	}
	return ""
}

@(private = "file")
sandbox_profile_fail :: proc(p: ^Sandbox_Profile, reason: string) -> (Sandbox_Profile, bool, string) {
	sandbox_profile_free(p^)
	return {}, false, reason
}

sandbox_profile_free :: proc(p: Sandbox_Profile) {
	heap := runtime.heap_allocator()
	for s in p.tools_allow do delete(s, heap)
	delete(p.tools_allow, heap)
	for s in p.ham_ctl_allow do delete(s, heap)
	delete(p.ham_ctl_allow, heap)
	delete(p.provider_settings, heap)
}

@(private = "file")
sandbox_strings_dedup_clone :: proc(xs: []string) -> []string {
	heap := runtime.heap_allocator()
	out := make([dynamic]string, 0, len(xs), heap)
	outer: for x in xs {
		for y in out do if y == x do continue outer
		append(&out, strings.clone(x, heap))
	}
	return out[:]
}

// sandbox_default_tools: the catalog default as a heap list (a boundary's
// starting profile).
sandbox_default_tools :: proc() -> []string {
	catalog, ok := sandbox_tool_catalog()
	if !ok do return nil
	return sandbox_strings_dedup_clone(catalog.default)
}

// bridge_sandbox_tool_masks: every path of every catalog tool the boundary's
// profile does not allow. ok=false when the embedded catalog does not parse:
// the launch is refused then (fail closed), never run with every tool visible.
bridge_sandbox_tool_masks :: proc(b: ^Sandbox_Boundary, allocator := context.temp_allocator) -> (masks: []string, ok: bool) {
	catalog, cok := sandbox_tool_catalog()
	if !cok || b == nil do return nil, false
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	out := make([dynamic]string, allocator)
	for t in catalog.tools {
		allowed := false
		for a in b.tools_allow do if a == t.name do allowed = true
		if allowed do continue
		for p in t.paths do append(&out, strings.clone(p, allocator))
	}
	return out[:], true
}

// bridge_sandbox_method_enabled: the launch's profile adds method (an optional
// method listed in ham_ctl.allow).
bridge_sandbox_method_enabled :: proc(b: ^Sandbox_Boundary, method: string) -> bool {
	if b == nil || !sandbox_optional_method(method) do return false
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	for m in b.ham_ctl_allow do if m == method do return true
	return false
}

// bridge_sandbox_provider_settings: the profile's provider settings ("" = none).
bridge_sandbox_provider_settings :: proc(b: ^Sandbox_Boundary, allocator := context.temp_allocator) -> string {
	if b == nil do return ""
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	return strings.clone(b.provider_settings, allocator)
}

// bridge_sandbox_write_provider_settings writes the settings into a host file
// beside the run dir (mounted read-only into the box). Empty settings remove
// any earlier file and return "". ok=false only on a write failure.
bridge_sandbox_write_provider_settings :: proc(run_dir, settings: string) -> (path: string, ok: bool) {
	dir := strings.concatenate({strings.trim_right(run_dir, "/"), ".sandbox-etc"}, context.temp_allocator)
	file := strings.concatenate({dir, "/", SANDBOX_PROVIDER_SETTINGS_FILE}, context.temp_allocator)
	if settings == "" {
		_ = os.remove(file)
		return "", true
	}
	if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil && !os.is_dir(dir) do return "", false
	// 0644: the box user reads it; nobody in the box can write it (ro mount).
	if os.write_entire_file(file, settings) != nil do return "", false
	return file, true
}
