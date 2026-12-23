#+build !windows
package main

// C3.5: the remote-bridge image and what the bridge needs from it (portable checks;
// the in-image ones are remote_uid_linux_test.odin remote_image_*, run by
// scripts/remote-bridge/image-tests.sh, and the container runs by local-run.sh).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// The Dockerfile installs the ACP adapter the bridge pins, at the path the bridge uses.
@(test)
remote_image_dockerfile_pins_the_bridge_acp_adapter :: proc(t: ^testing.T) {
	path := strings.concatenate({#directory, "/../../scripts/remote-bridge/Dockerfile"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if !testing.expectf(t, err == nil, "read %s", path) do return
	text := string(data)
	d, _ := contracts.acp_provider_descriptor("claude")
	want := []string{
		fmt.tprintf("ARG ACP_ADAPTER_PACKAGE=%s\n", d.pkg.name),
		fmt.tprintf("ARG ACP_ADAPTER_VERSION=%s\n", d.pkg.version),
		fmt.tprintf("ARG ACP_ADAPTER_INTEGRITY=%s\n", d.pkg.integrity),
		fmt.tprintf("ARG ACP_ADAPTER_ROOT=%s/%s/%s-r%d/%s\n", REMOTE_ACP_RUNTIMES_DIR, d.provider, d.id, d.revision, d.pkg.version),
		// The canonical profile's probe receipt (acp_adapter_marker_path), or every launch
		// falls back to the terminal (E8-F5).
		// (concatenated: braces are fmt syntax)
		strings.concatenate({`"${ACP_ADAPTER_ROOT}" "${ACP_ADAPTER_PACKAGE}" "${ACP_ADAPTER_VERSION}" "${ACP_ADAPTER_INTEGRITY}" `, d.id, fmt.tprintf(" %d", d.revision)}, context.temp_allocator),
		`"${ACP_ADAPTER_ROOT}/heimdall-probes/claude.json"`,
		`ENTRYPOINT ["/usr/local/bin/ham-bridge", "remote-entry"]`,
	}
	for w in want do testing.expectf(t, strings.contains(text, w), "the Dockerfile has %q", strings.trim_space(w))
}

// Uid-separated remote mode: the adapter root is the image's (box can read it); a
// local bridge keeps its data dir.
@(test)
remote_image_acp_adapter_root_is_the_image_s_under_uid_separation :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	d, _ := contracts.acp_provider_descriptor("claude")
	local := acp_adapter_root("claude"); defer delete(local)
	testing.expect(t, !strings.has_prefix(local, REMOTE_ACP_RUNTIMES_DIR), "a local bridge uses its data dir")
	bridge_remote_uid_set_for_test(remote_uid_layout_default(), true)
	defer bridge_remote_uid_set_for_test({}, false)
	root := acp_adapter_root("claude"); defer delete(root)
	testing.expect_value(t, root, fmt.tprintf("%s/claude/%s-r%d/%s", REMOTE_ACP_RUNTIMES_DIR, d.id, d.revision, d.pkg.version))
}

// Agents run as box: their HOME/USER/LOGNAME are box's in every spawn request.
@(test)
remote_image_agent_spawn_env_is_box_s_home :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	env := []string{"HOME=/home/heimdall", "USER=heimdall", "LOGNAME=heimdall", "PATH=/usr/bin", "HOMEX=keep"}
	check :: proc(t: ^testing.T, env: []string, want: [][2]string) {
		pairs := bridge_pty_host_env_pairs(env)
		defer {for kv in pairs {delete(kv[0]); delete(kv[1])}; delete(pairs)}
		for w in want {
			found := false
			for kv in pairs do if kv[0] == w[0] {found = true; testing.expectf(t, kv[1] == w[1], "%s=%s (want %s)", kv[0], kv[1], w[1])}
			testing.expectf(t, found, "%s is passed", w[0])
		}
	}
	check(t, env, {{"HOME", "/home/heimdall"}, {"USER", "heimdall"}, {"PATH", "/usr/bin"}, {"HOMEX", "keep"}})
	bridge_remote_uid_set_for_test(remote_uid_layout_default(), true)
	defer bridge_remote_uid_set_for_test({}, false)
	check(t, env, {{"HOME", "/home/box"}, {"USER", "box"}, {"LOGNAME", "box"}, {"PATH", "/usr/bin"}, {"HOMEX", "keep"}})
}

// The helper's claude_home op writes only inside box's home and trusts only roots in
// box's home or the agents dir; the subcommand writes the onboarding and trust keys.
@(test)
remote_image_claude_home_op_and_command :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	made, err := os.make_directory_temp("/tmp", "hci-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(made)
	real, _ := bridge_os_real_path(made)
	h := Uid_Helper{layout = ut_layout_under(real), box_root = strings.concatenate({real, "/box"}, context.temp_allocator)}
	testing.expect(t, uid_helper_handle(&h, {op = "claude_home", as = "box", args = {h.box_root}}).error == "op_refused", "no ham-bridge path: refused")
	h.self_exe = "/nonexistent/ham-bridge"
	for bad in ([][]string{{}, {"/etc"}, {"relative"}, {h.box_root, "/home/heimdall"}, {strings.concatenate({h.box_root, "/../x"}, context.temp_allocator)}}) {
		r := uid_helper_handle(&h, {op = "claude_home", as = "box", args = bad})
		testing.expectf(t, !r.ok && r.error == "trust_refused", "%v refused (%s)", bad, r.error)
	}
	testing.expect(t, uid_helper_trust_root_ok(&h, h.layout.agents_dir), "the agents dir may be trusted")
	testing.expect(t, uid_helper_handle(&h, {op = "claude_home", as = "heimdall", args = {h.box_root}}).error == "target_not_box")
	// The subcommand (what the helper runs as box).
	home := strings.concatenate({real, "/box"}, context.temp_allocator)
	_ = bridge_make_directory_all(home)
	testing.expect_value(t, bridge_claude_home_command({"ham-bridge", "claude-home", "--home", home}), 2)
	testing.expect_value(t, bridge_claude_home_command({"ham-bridge", "claude-home", "--home", home, "--trust", home, "--trust", "/run/heimdall/agents"}), 0)
	data, rerr := os.read_entire_file(strings.concatenate({home, "/.claude.json"}, context.temp_allocator), context.temp_allocator)
	if !testing.expect(t, rerr == nil) do return
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if !testing.expect(t, perr == nil) do return
	root := v.(json.Object)
	testing.expect(t, root["hasCompletedOnboarding"].(json.Boolean) == true)
	projects := root["projects"].(json.Object)
	for r in ([]string{home, "/run/heimdall/agents"}) {
		entry, has := projects[r]
		testing.expectf(t, has && entry.(json.Object)["hasTrustDialogAccepted"].(json.Boolean) == true, "%s trusted", r)
	}
}

// C3.5b review: provider extension install and uninstall are refused under agent uid
// separation (no step runs: they would act in the bridge's home while the CLI is box's).
@(test)
remote_image_extension_install_is_refused_under_uid_separation :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	made, err := os.make_directory_temp("/tmp", "hext-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(made)
	marker := strings.concatenate({made, "/ran"}, context.temp_allocator)
	argv := []string{"/bin/sh", "-c", strings.concatenate({"touch ", marker}, context.temp_allocator)}
	bridge_remote_uid_set_for_test(remote_uid_layout_default(), true)
	_, why, ok := bridge_extension_install_step(argv, time.time_add(time.now(), 5 * time.Second))
	bridge_remote_uid_set_for_test({}, false)
	testing.expect(t, !ok && why == BRIDGE_EXTENSION_REMOTE_REFUSAL, "refused")
	testing.expect(t, !os.exists(marker), "nothing ran")
	// A local bridge still runs the step.
	_, _, lok := bridge_extension_install_step(argv, time.time_add(time.now(), 5 * time.Second))
	testing.expect(t, lok && os.exists(marker), "a local bridge runs it")
}
