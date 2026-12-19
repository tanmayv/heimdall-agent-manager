#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

// M2.1 tool profile (spec §5.11, REQ-SBX-14).

sandbox_test_masks :: proc(b: ^Sandbox_Boundary) -> []string {
	masks, _ := bridge_sandbox_tool_masks(b)
	return masks
}

@(private = "file")
contains_str :: proc(xs: []string, x: string) -> bool {
	for y in xs do if y == x do return true
	return false
}

// The opt-in list is pinned like the M1 list: changing it is a reviewed edit of
// this golden list and of spec §5.11. Every entry is a real route, none is in the
// M1 profile, and the verbs a box must never get are not in it.
SANDBOX_CHANNEL_OPTIONAL_METHODS_GOLDEN :: []string{
	"agent.artifact.create",
	"agent.memory.propose",
}

@(test)
test_sandbox_profile_optional_verbs_pinned :: proc(t: ^testing.T) {
	opt := SANDBOX_CHANNEL_OPTIONAL_METHODS
	testing.expect_value(t, len(opt), len(SANDBOX_CHANNEL_OPTIONAL_METHODS_GOLDEN))
	for m, i in SANDBOX_CHANNEL_OPTIONAL_METHODS_GOLDEN {
		if i < len(opt) do testing.expectf(t, opt[i] == m, "optional entry %d changed: %s", i, opt[i])
		testing.expectf(t, bridge_agent_method_allowed(m), "%s is a real agent route", m)
		testing.expectf(t, !sandbox_channel_method_allowed(m), "%s is not already in the M1 profile", m)
	}
	never := []string{"agent.task.create", "agent.task.update", "agent.lease.transfer", "agent.memory.list", "agent.memory.show",
	                  "agent.topic.show", "agent.artifact.list", "agent.browser.open", "agent.shell.start", "agent.task_chain.publish",
	                  "agent.agents.instance_force_stop", "agent.cards.create",
	                  // by id, account-wide (owner check only): would lift the own-chain read bound
	                  "agent.artifact.show", "agent.artifact.content", "agent.artifact.versions", "agent.artifact.update"}
	for m in never do testing.expectf(t, !sandbox_optional_method(m), "%s can never be enabled by a profile", m)
}

@(test)
test_sandbox_profile_parse_defaults_and_refusals :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	// Defaults: the M1 tool set (npm), no extra verbs, no provider settings.
	masks, _ := bridge_sandbox_tool_masks(b)
	testing.expect(t, !contains_str(masks, "/usr/local/bin/npm"), "npm present by default")
	for p in ([]string{"/usr/bin/python3", "/usr/lib/python3.14", "/usr/bin/rg", "/usr/bin/jq", "/usr/bin/make"}) do testing.expectf(t, contains_str(masks, p), "%s masked by default", p)
	testing.expect(t, !bridge_sandbox_method_enabled(b, "agent.artifact.create"), "no extra verb by default")
	testing.expect_value(t, bridge_sandbox_provider_settings(b), "")

	ok, reason := bridge_sandbox_policy_apply(b, `{"tools":{"allow":["python3","jq","jq"]},"ham_ctl":{"allow":["agent.artifact.create"]},"provider":{"settings":{"permissions":{"deny":["Bash(curl:*)"]}}}}`)
	testing.expectf(t, ok, "valid profile: %s", reason)
	masks, _ = bridge_sandbox_tool_masks(b)
	for p in ([]string{"/usr/local/bin/npm", "/usr/local/lib/node_modules/npm", "/opt/yarn-v1.22.22", "/usr/bin/rg", "/usr/bin/make"}) do testing.expectf(t, contains_str(masks, p), "%s masked (not listed)", p)
	for p in ([]string{"/usr/bin/python3", "/usr/bin/pip", "/usr/lib/python3.14", "/usr/bin/jq"}) do testing.expectf(t, !contains_str(masks, p), "%s present (listed)", p)
	testing.expect(t, bridge_sandbox_method_enabled(b, "agent.artifact.create"), "listed verb enabled")
	testing.expect(t, !bridge_sandbox_method_enabled(b, "agent.memory.propose"), "unlisted optional verb stays off")
	testing.expect_value(t, bridge_sandbox_provider_settings(b), `{"permissions":{"deny":["Bash(curl:*)"]}}`)
	summary := bridge_sandbox_policy_summary(b)
	testing.expectf(t, strings.contains(summary, "tools [python3, jq]") && strings.contains(summary, "ham-ctl extra [agent.artifact.create]") && strings.contains(summary, "provider settings 41 bytes"), "spawn event names the profile: %s", summary)

	big := strings.repeat("x", SANDBOX_PROVIDER_SETTINGS_MAX_BYTES, context.temp_allocator)
	for bad in ([]string{
		`{"tools":{"allow":["gcc"]}}`, `{"tools":{"allow":"python3"}}`, `{"tools":{"allow":[1]}}`,
		`{"ham_ctl":{"allow":["agent.task.create"]}}`, `{"ham_ctl":{"allow":["agent.lease.transfer"]}}`,
		`{"ham_ctl":{"allow":["agent.memory.list"]}}`, `{"ham_ctl":{"allow":["agent.chat.send"]}}`,
		`{"provider":{"settings":"x"}}`, `{"provider":{"settings":[1]}}`, `{"provider":"x"}`,
		// typos and unknown keys in a restricting control fail closed
		`{"tools":{"alow":[]}}`, `{"tools":{"deny":["npm"]}}`, `{"provider":{"setting":{"x":1}}}`,
		`{"ham_ctl":{"allow":[],"extra":1}}`, `{"tools":{"allow":null}}`, `{"tools":[]}`,
		`{"ham_ctl":{"allow":["agent.artifact.show"]}}`, `{"ham_ctl":{"allow":["agent.artifact.update"]}}`,
		fmt.tprintf(`{{"provider":{{"settings":{{"k":"%s"}}}}}}`, big),
	}) {
		bad_ok, _ := bridge_sandbox_policy_apply(b, bad)
		testing.expectf(t, !bad_ok, "refused: %.80s", bad)
	}
	// A refused file leaves the previous profile untouched.
	testing.expect(t, bridge_sandbox_method_enabled(b, "agent.artifact.create"), "unchanged after refusals")
	testing.expect(t, !contains_str(sandbox_test_masks(b), "/usr/bin/python3"), "unchanged after refusals")
	// An explicit empty list removes every optional tool.
	ok2, _ := bridge_sandbox_policy_apply(b, `{"tools":{"allow":[]}}`)
	testing.expect(t, ok2, "empty tools list")
	testing.expect(t, contains_str(sandbox_test_masks(b), "/usr/local/bin/npm"), "empty list masks npm too")
}

// The catalog is the single source for the bridge's masks AND the image build's
// check: every apk package is installed by the Dockerfile, the image runs the
// check, and every path is something podman's mask= list can carry.
@(private = "file")
SANDBOX_DOCKERFILE :: #load("../../deploy/sandbox/Dockerfile", string)

@(test)
test_sandbox_profile_catalog_matches_image :: proc(t: ^testing.T) {
	catalog, ok := sandbox_tool_catalog()
	if !testing.expect(t, ok, "catalog parses") do return
	testing.expect(t, len(catalog.tools) >= 5, "catalog lists the optional tools")
	apk_line := ""
	for line in strings.split_lines(SANDBOX_DOCKERFILE, context.temp_allocator) {
		if strings.contains(line, "apk add --no-cache") && strings.contains(line, " tini ") do apk_line = line
	}
	testing.expect(t, apk_line != "", "runtime apk line found")
	apk_words := strings.fields(apk_line, context.temp_allocator)
	// Claude Code's Bash tool refuses busybox sh: the box needs bash.
	testing.expect(t, contains_str(apk_words, "bash"), "the runtime image installs bash")
	names := make(map[string]bool, context.temp_allocator)
	for tool in catalog.tools {
		testing.expectf(t, !(tool.name in names), "%s listed once", tool.name)
		names[tool.name] = true
		testing.expectf(t, len(tool.paths) > 0, "%s has paths", tool.name)
		for p in tool.paths do testing.expectf(t, strings.has_prefix(p, "/") && !strings.contains_any(p, ":,") && !strings.contains(p, ".."), "%s path %q is mask-safe", tool.name, p)
		for pkg in tool.apk do testing.expectf(t, contains_str(apk_words, pkg), "%s package %s installed by the Dockerfile", tool.name, pkg)
	}
	for name in catalog.default do testing.expectf(t, name in names, "default %s is in the catalog", name)
	testing.expect(t, strings.contains(SANDBOX_DOCKERFILE, "COPY src/bridge/sandbox_tools.json /etc/heimdall/sandbox-tools.json"), "the image carries the catalog")
	testing.expect(t, strings.contains(SANDBOX_DOCKERFILE, "RUN node /tmp/check-tools.js /etc/heimdall/sandbox-tools.json"), "the image build checks it")
	testing.expect(t, strings.contains(SANDBOX_DOCKERFILE, "/etc/claude-code"), "the managed settings mount point exists")
}

@(test)
test_sandbox_profile_podman_args :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	spec := Sandbox_Launch_Spec{
		instance_id = "i", bridge_id = "b", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/r.sandbox-bin",
		managed_settings = d.sandbox_seed.managed_settings, settings_file = "/r.sandbox-etc/provider-settings.json",
		masked_paths = []string{"/usr/bin/jq", "/usr/lib/python3.14"},
	}
	joined := strings.join(bridge_sandbox_podman_run_args(spec, context.temp_allocator), " ", context.temp_allocator)
	testing.expectf(t, strings.contains(joined, "--security-opt mask=/usr/bin/jq:/usr/lib/python3.14 "), "masks: %s", joined)
	testing.expectf(t, strings.contains(joined, "-v /r.sandbox-etc/provider-settings.json:/etc/claude-code/managed-settings.json:ro,Z "), "read-only settings mount: %s", joined)
	// The mounts come before the image (podman options end at "--").
	testing.expect(t, strings.index(joined, "mask=") < strings.index(joined, " -- "), "masks are podman options")
	spec.settings_file, spec.masked_paths = "", nil
	plain := strings.join(bridge_sandbox_podman_run_args(spec, context.temp_allocator), " ", context.temp_allocator)
	testing.expect(t, !strings.contains(plain, "mask=") && !strings.contains(plain, "managed-settings"), "nothing to mask or mount: no options")
	spec.settings_file, spec.managed_settings = "/x", "/etc/a:b"
	odd := strings.join(bridge_sandbox_podman_run_args(spec, context.temp_allocator), " ", context.temp_allocator)
	testing.expect(t, !strings.contains(odd, "/etc/a:b"), "an invalid managed path is never mounted")
}

// The whole launch path: the profile in the boundary reaches the argv (masks and
// the read-only settings mount, file written by the bridge), and settings for a
// provider without a managed settings path refuse the launch (fail closed).
@(test)
test_sandbox_profile_spawn_applies_profile :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved_vm := sandbox_launch_in_vm
	defer sandbox_launch_in_vm = saved_vm
	sandbox_launch_in_vm = false
	root := fmt.tprintf("/tmp/sbx-profile-%d", os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	run_dir, _ := filepath.join({root, "run"}, context.temp_allocator)
	_ = os.make_directory_all(run_dir)
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	ok, _ := bridge_sandbox_policy_apply(b, `{"tools":{"allow":["python3"]},"provider":{"settings":{"permissions":{"deny":["WebFetch"]}}}}`)
	testing.expect(t, ok, "profile")
	bridge_sandbox_register_launch({instance_id = "inst_prof", token_hash = "h", image_ref = DIGEST_REF, run_dir = run_dir, shim_dir = "/s",
	                                managed_settings = d.sandbox_seed.managed_settings}, b)
	defer bridge_sandbox_forget_launch("inst_prof")
	env := []string{"ANTHROPIC_API_KEY=sk-ant-api03-test"}
	argv, outcome := bridge_sandbox_spawn_argv("inst_prof", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, outcome, Sandbox_Spawn_Outcome.Wrapped)
	joined := strings.join(argv, " ", context.temp_allocator)
	settings_file := strings.concatenate({run_dir, ".sandbox-etc/provider-settings.json"}, context.temp_allocator)
	testing.expectf(t, strings.contains(joined, strings.concatenate({"-v ", settings_file, ":/etc/claude-code/managed-settings.json:ro,Z"}, context.temp_allocator)), "settings mounted read-only: %s", joined)
	testing.expect(t, strings.contains(joined, "/usr/local/bin/npm") && strings.contains(joined, "/usr/bin/jq"), "unlisted tools masked")
	testing.expect(t, !strings.contains(joined, "/usr/bin/python3"), "listed tool not masked")
	written, _ := os.read_entire_file(settings_file, context.temp_allocator)
	testing.expect_value(t, string(written), `{"permissions":{"deny":["WebFetch"]}}`)

	b2 := bridge_sandbox_boundary_new(d.sandbox_model)
	_, _ = bridge_sandbox_policy_apply(b2, `{"provider":{"settings":{"x":1}}}`)
	bridge_sandbox_register_launch({instance_id = "inst_prof2", token_hash = "h", image_ref = DIGEST_REF, run_dir = run_dir, shim_dir = "/s"}, b2)
	defer bridge_sandbox_forget_launch("inst_prof2")
	_, refused := bridge_sandbox_spawn_argv("inst_prof2", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, refused, Sandbox_Spawn_Outcome.Refused)
}

// Verbs beyond the M1 profile: refused unless THIS launch's profile enables them,
// never acting for the user, and nothing the box sends changes the profile.
@(test)
test_sandbox_profile_channel_verbs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	d, _ := contracts.provider_descriptor("claude")
	hash := caller_test_record("inst_sbx_prof", "hlat_sbx_prof")
	defer caller_test_forget("inst_sbx_prof", hash)
	plain_hash := caller_test_record("inst_sbx_plain", "hlat_sbx_plain")
	defer caller_test_forget("inst_sbx_plain", plain_hash)
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	ok, _ := bridge_sandbox_policy_apply(b, `{"ham_ctl":{"allow":["agent.artifact.create"]}}`)
	testing.expect(t, ok, "profile")
	box, opened := bridge_sandbox_channel_open("inst_sbx_prof", hash, "chain_p", "proj_p", b)
	bridge_sandbox_boundary_release(b) // the channel holds its own reference
	if !testing.expect(t, opened, "open channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_prof"); local_socket.close(box) }
	plain_b := bridge_sandbox_boundary_new(d.sandbox_model)
	plain_box, plain_ok := bridge_sandbox_channel_open("inst_sbx_plain", plain_hash, "chain_p", "proj_p", plain_b)
	bridge_sandbox_boundary_release(plain_b)
	if !testing.expect(t, plain_ok, "open plain channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_plain"); local_socket.close(plain_box) }

	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_prof", channel_token_hash = hash}
	plain := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_plain", channel_token_hash = plain_hash}
	_, r1, _ := bridge_sandbox_channel_admit(&conn, "agent.artifact.create", `{"title":"t"}`)
	testing.expect(t, !r1, "enabled by this launch's profile")
	_, r2, m2 := bridge_sandbox_channel_admit(&plain, "agent.artifact.create", `{"title":"t"}`)
	testing.expectf(t, r2 && strings.contains(m2, "ham_ctl.allow"), "another launch without it is refused, naming the profile: %s", m2)
	_, r3, m3 := bridge_sandbox_channel_admit(&conn, "agent.memory.propose", `{"title":"t"}`)
	testing.expectf(t, r3 && strings.contains(m3, "ham_ctl.allow"), "an optional verb the profile does not list stays refused: %s", m3)
	_, r3b, _ := bridge_sandbox_channel_admit(&conn, "agent.artifact.show", `{"artifact_id":"art_x"}`)
	testing.expect(t, r3b, "by-id artifact reads are never available")
	_, r4, _ := bridge_sandbox_channel_admit(&conn, "agent.task.create", `{}`)
	testing.expect(t, r4, "a never-verb stays refused")
	_, r5, _ := bridge_sandbox_channel_admit(&conn, "agent.artifact.create", `{"title":"t","x":{"on_behalf_of":"user"}}`)
	testing.expect(t, r5, "an enabled verb never acts for the user")
	// A stale launch key does not inherit the profile.
	stale := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_prof", channel_token_hash = "other"}
	_, r6, _ := bridge_sandbox_channel_admit(&stale, "agent.artifact.create", `{}`)
	testing.expect(t, r6, "another key is not this launch")
}

// Agents cannot modify the profile through the host checkout: a symlinked .ninjy
// dir or policy file fails the launch closed (merged work cannot point the
// bridge at a file it controls). Bundle-side refusal: sandbox_bundle_test.odin.
@(test)
test_sandbox_profile_loader_refuses_symlinks :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	root := fmt.tprintf("/tmp/sbx-profile-ln-%d", os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	elsewhere, _ := filepath.join({root, "elsewhere"}, context.temp_allocator)
	_ = os.make_directory_all(elsewhere)
	evil, _ := filepath.join({elsewhere, "sandbox.json"}, context.temp_allocator)
	_ = os.write_entire_file(evil, `{"ham_ctl":{"allow":["agent.artifact.create"]}}`)
	// .ninjy is a symlink to a dir the agent controls.
	p1, _ := filepath.join({root, "p1"}, context.temp_allocator)
	_ = os.make_directory_all(p1)
	_, lok := vcs_run({"/bin/sh", "-c", fmt.tprintf("ln -s '%s' '%s/.ninjy'", elsewhere, p1)})
	testing.expect(t, lok, "symlink made")
	ok1, reason1 := bridge_sandbox_policy_load(b, p1)
	testing.expectf(t, !ok1 && strings.contains(reason1, "symlink"), "symlinked .ninjy refused: %s", reason1)
	// .ninjy/sandbox.json is a symlink.
	p2, _ := filepath.join({root, "p2", ".ninjy"}, context.temp_allocator)
	_ = os.make_directory_all(p2)
	_, lok2 := vcs_run({"/bin/sh", "-c", fmt.tprintf("ln -s '%s' '%s/sandbox.json'", evil, p2)})
	testing.expect(t, lok2, "symlink made")
	ok2, reason2 := bridge_sandbox_policy_load(b, filepath.dir(p2))
	testing.expectf(t, !ok2 && strings.contains(reason2, "symlink"), "symlinked policy file refused: %s", reason2)
	testing.expect(t, !bridge_sandbox_method_enabled(b, "agent.artifact.create"), "nothing from the symlink target applied")
}

// memory.propose (when enabled) is pinned to the channel's project: a box cannot
// propose a global memory or one for another project.
@(test)
test_sandbox_profile_memory_propose_scope_pinned :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	d, _ := contracts.provider_descriptor("claude")
	hash := caller_test_record("inst_sbx_mem", "hlat_sbx_mem")
	defer caller_test_forget("inst_sbx_mem", hash)
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	ok, _ := bridge_sandbox_policy_apply(b, `{"ham_ctl":{"allow":["agent.memory.propose"]}}`)
	testing.expect(t, ok, "profile")
	box, opened := bridge_sandbox_channel_open("inst_sbx_mem", hash, "chain_m", "proj_m", b)
	bridge_sandbox_boundary_release(b)
	if !testing.expect(t, opened, "open channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_mem"); local_socket.close(box) }
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_mem", channel_token_hash = hash}
	for params in ([]string{`{"title":"t","scope":"global"}`, `{"title":"t","project_id":"proj_other"}`, `{"title":"t"}`}) {
		out, r, why := bridge_sandbox_channel_admit(&conn, "agent.memory.propose", params)
		testing.expectf(t, !r, "admitted: %s", why)
		testing.expectf(t, strings.contains(out, `"project_id":"proj_m"`) && !strings.contains(out, "global") && !strings.contains(out, "proj_other"), "pinned to the own project: %s", out)
	}
}
