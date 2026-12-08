package main

import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// Agents keep the user's environment (cloud and API credentials included) but
// never inherit this bridge's own secrets; [bridge].agent_env_deny removes more.

@(test)
test_agent_env_bridge_secrets_by_name :: proc(t: ^testing.T) {
	for name in ([]string{"HEIMDALL_VAULT_KEYRING", "HEIMDALL_VAULT_KEY", "HEIMDALL_AGENT_TOKEN", "HEIMDALL_STARTUP_KEY",
		"HAM_BRIDGE_TOKEN_FILE", "HAM_USER_TOKEN", "HEIMDALL_TELEMETRY_TOKEN", "NINJY_SPIKE_WA_SECRET"}) {
		testing.expectf(t, bridge_agent_env_is_bridge_secret(name), "%s is a bridge secret", name)
	}
	// Kept: the user's credentials and non-secret Heimdall settings.
	for name in ([]string{"PATH", "HOME", "GH_TOKEN", "AWS_SECRET_ACCESS_KEY", "ANTHROPIC_API_KEY",
		"HEIMDALL_BRIDGE_ENDPOINT", "HEIMDALL_AGENT_INSTANCE_ID", "HEIMDALL_HOME"}) {
		testing.expectf(t, !bridge_agent_env_is_bridge_secret(name), "%s is not a bridge secret", name)
	}
}

@(test)
test_agent_env_strip_keeps_user_credentials_and_explicit_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	env := []string{"PATH=/bin", "GH_TOKEN=gh", "AWS_SECRET_ACCESS_KEY=aws", "HEIMDALL_VAULT_KEYRING=k", "HAM_BRIDGE_TOKEN_FILE=/t", "CORP_TOKEN=c", "OTHER=o"}
	stripped := bridge_agent_env_strip(env, {"CORP_TOKEN"})
	testing.expectf(t, slice.equal(stripped, []string{"PATH=/bin", "GH_TOKEN=gh", "AWS_SECRET_ACCESS_KEY=aws", "OTHER=o"}), "got %v", stripped)
	// A provider profile that sets a denied name explicitly keeps it.
	kept := bridge_agent_env_strip(env, {"CORP_TOKEN"}, {{"CORP_TOKEN", "c"}})
	testing.expect(t, slice.contains(kept, "CORP_TOKEN=c"))
	testing.expect(t, !slice.contains(kept, "HEIMDALL_VAULT_KEYRING=k"))
}

@(test)
test_agent_env_removals_name_inherited_secrets_not_launch_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	base := []string{"PATH=/bin", "HEIMDALL_VAULT_KEYRING=k", "HEIMDALL_STARTUP_KEY=old", "CORP_TOKEN=c", "GH_TOKEN=gh"}
	spawn := [][2]string{{"HEIMDALL_STARTUP_KEY", "launch"}}
	removals := bridge_agent_env_removals(base, spawn, {"CORP_TOKEN"})
	testing.expect_value(t, len(removals), 3)
	if len(removals) != 3 do return
	testing.expect_value(t, removals[0][0], AGENT_ENV_REMOVE_MARKER)
	testing.expect_value(t, removals[0][1], "HEIMDALL_VAULT_KEYRING,CORP_TOKEN")
	testing.expect(t, removals[1] == [2]string{"HEIMDALL_VAULT_KEYRING", ""} && removals[2] == [2]string{"CORP_TOKEN", ""})
	testing.expect(t, bridge_agent_env_removals([]string{"PATH=/bin", "GH_TOKEN=gh"}, nil, nil) == nil)
}

F9_BRIDGE_SECRET :: "HEIMDALL_F9_TEST_TOKEN"

// A PTY agent launch tells ham-pty-host to remove the bridge's own secrets and the
// deny list from what it inherited, and keeps the launch's own variables.
@(test)
test_agent_pty_launch_removes_bridge_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	prev_deny := bridge_config.agent_env_deny
	bridge_config.agent_env_deny = {"F9_DENIED_CREDENTIAL"}
	defer bridge_config.agent_env_deny = prev_deny
	// A bridge-secret-shaped name of its own: the real vault variable is shared
	// with the sealed-op tests.
	_ = os.set_env(F9_BRIDGE_SECRET, "f9-test-secret")
	_ = os.set_env("F9_DENIED_CREDENTIAL", "x")
	_ = os.set_env("F9_USER_CREDENTIAL", "kept")
	defer {
		os.unset_env(F9_BRIDGE_SECRET)
		os.unset_env("F9_DENIED_CREDENTIAL")
		os.unset_env("F9_USER_CREDENTIAL")
	}
	profile := Bridge_Provider_Profile{name = "claude", command = {"claude"}, model_flag = "--model", prompt_delivery = "flag-injection", starter_prompt = "go"}
	req, ok := bridge_pty_host_build_spawn_for_profile("inst_f9_env", "/managed/run", profile, "model", "token", []string{"HEIMDALL_AGENT_INSTANCE_ID=inst_f9_env"})
	if !testing.expect(t, ok) do return
	defer bridge_pty_host_spawn_request_delete(req)
	defer bridge_pty_host_untrack_instance_provider("inst_f9_env")
	marker := ""
	for kv in req.env do if kv[0] == AGENT_ENV_REMOVE_MARKER do marker = kv[1]
	names := strings.split(marker, ",")
	testing.expectf(t, slice.contains(names, F9_BRIDGE_SECRET) && slice.contains(names, "F9_DENIED_CREDENTIAL"), "marker %q", marker)
	testing.expectf(t, !slice.contains(names, "F9_USER_CREDENTIAL") && !slice.contains(names, "HEIMDALL_STARTUP_KEY") && !slice.contains(names, "HEIMDALL_AGENT_INSTANCE_ID"), "marker %q", marker)
	for kv in req.env {
		if kv[0] == F9_BRIDGE_SECRET || kv[0] == "F9_DENIED_CREDENTIAL" do testing.expectf(t, kv[1] == "", "%s blanked for older hosts", kv[0])
		if kv[0] == "HEIMDALL_STARTUP_KEY" do testing.expect(t, kv[1] != "", "the launch's own startup key is kept")
	}
}

// An ACP launch sends its inherited environment whole: the bridge's own secrets
// and the deny list are dropped from it, and named for removal by the host.
@(test)
test_agent_acp_launch_drops_bridge_secrets :: proc(t: ^testing.T) {
	// p1c_test_setup holds bridge_test_config_mutex until teardown.
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	context.allocator = context.temp_allocator
	prev_deny := bridge_config.agent_env_deny
	bridge_config.agent_env_deny = {"F9_DENIED_CREDENTIAL"}
	defer bridge_config.agent_env_deny = prev_deny
	_ = os.set_env(F9_BRIDGE_SECRET, "f9-test-secret")
	_ = os.set_env("F9_DENIED_CREDENTIAL", "x")
	_ = os.set_env("F9_USER_CREDENTIAL", "kept")
	defer {
		os.unset_env(F9_BRIDGE_SECRET)
		os.unset_env("F9_DENIED_CREDENTIAL")
		os.unset_env("F9_USER_CREDENTIAL")
	}
	binary := profile_join(st.dir, "profile-claude")
	p1c_put(t, binary, "#!/bin/sh\nexit 0\n")
	bridge_os_make_owner_executable(binary)
	pp := Provider_Profile{provider = "claude", profile_id = "claude", enabled = true,
		config = {binary_path = "profile-claude", config_dir = profile_join(st.dir, "claude-config")},
		environment = {{name = "PATH", value = st.dir}}}
	r := ACP_Runtime{run_dir = st.dir, instance = "inst_f9_acp", epoch = "epoch_f9"}
	req, built := acp_runtime_build_spawn(&r, "unix:/tmp/unused", "test-token", &pp)
	if !testing.expect(t, built) do return
	user, marker := "", ""
	for kv in req.env {
		if kv[0] == F9_BRIDGE_SECRET || kv[0] == "F9_DENIED_CREDENTIAL" do testing.expectf(t, kv[1] == "", "%s must not reach the agent: %q", kv[0], kv[1])
		if kv[0] == "F9_USER_CREDENTIAL" do user = kv[1]
		if kv[0] == AGENT_ENV_REMOVE_MARKER do marker = kv[1]
		// The launch's own HEIMDALL_STARTUP_KEY is set by the plan, never removed.
		if kv[0] == AGENT_ENV_REMOVE_MARKER do testing.expect(t, !strings.contains(kv[1], "HEIMDALL_STARTUP_KEY"))
	}
	testing.expect_value(t, user, "kept")
	names := strings.split(marker, ",")
	testing.expectf(t, slice.contains(names, F9_BRIDGE_SECRET) && slice.contains(names, "F9_DENIED_CREDENTIAL"), "marker %q", marker)
}
