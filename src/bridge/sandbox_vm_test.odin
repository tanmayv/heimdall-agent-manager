#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

@(private = "file")
VM_REF :: "localhost/ham-sandbox@sha256:5784c438da98de6eb7de3352e48548da308dc7d6ccafb9d2057aa191a4cad993"

@(private = "file")
test_vm :: proc() -> Sandbox_VM {
	return Sandbox_VM{
		podman = "/opt/homebrew/bin/podman", machine = "podman-machine-default", ssh_port = 55552, ssh_user = "core",
		identity = "/Users/me/.local/share/containers/podman/machine/machine", known_hosts = "/Users/me/run/sandbox-vm/known_hosts",
		helper = "/var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl-5784c438da98de6e",
	}
}

@(private = "file")
Vm_Events :: struct { mu: sync.Mutex, list: [dynamic]string }
@(private = "file")
vm_events: Vm_Events

@(private = "file")
vm_observe :: proc(kind, instance_id, decision, detail: string) {
	if !strings.has_prefix(instance_id, "inst_mr2_") do return
	sync.lock(&vm_events.mu)
	defer sync.unlock(&vm_events.mu)
	if vm_events.list == nil do vm_events.list = make([dynamic]string, runtime.heap_allocator())
	append(&vm_events.list, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), runtime.heap_allocator()))
}

@(private = "file")
vm_events_take :: proc() -> string {
	sync.lock(&vm_events.mu)
	defer sync.unlock(&vm_events.mu)
	out := strings.join(vm_events.list[:], "\n", context.temp_allocator)
	for e in vm_events.list do delete(e, runtime.heap_allocator())
	clear(&vm_events.list)
	return out
}

@(test)
test_sandbox_vm_inspect_known_hosts_and_helper_script :: proc(t: ^testing.T) {
	vi, ok := bridge_sandbox_vm_parse_inspect("running|false|55552|core|/Users/me/.local/share/containers/podman/machine/machine\n")
	testing.expect(t, ok && vi.state == "running" && !vi.rootful && vi.port == 55552 && vi.user == "core", "parsed")
	for bad in ([]string{"", "running|false|0|core|/i", "running|maybe|1|core|/i", "running|false|1||/i", "running|false|1|core|rel", "a|b"}) {
		_, bok := bridge_sandbox_vm_parse_inspect(bad)
		testing.expectf(t, !bok, "%q refused", bad)
	}
	testing.expect_value(t, bridge_sandbox_vm_known_hosts_line("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIabc+/= root@localhost\n"), "heimdall-podman-vm ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIabc+/=\n")
	for bad in ([]string{"", "garbage", "ssh-dss AAAA", "ssh-ed25519 AAA;rm"}) {
		testing.expectf(t, bridge_sandbox_vm_known_hosts_line(bad) == "", "%q is not a host key", bad)
	}
	script, rel, sok := bridge_sandbox_vm_helper_script(VM_REF)
	testing.expect(t, sok, "pinned ref")
	testing.expect_value(t, rel, ".local/share/heimdall-sandbox/bin/ham-ctl-5784c438da98de6e")
	testing.expect(t, strings.contains(script, "podman create --pull=never -- '" + VM_REF + "'"), script)
	testing.expect(t, strings.contains(script, `"$c:/usr/local/bin/ham-ctl"`), "only the image's ham-ctl")
	for bad in ([]string{"localhost/ham-sandbox:latest", "x'$(id)@sha256:5784c438da98de6eb7de3352e48548da308dc7d6ccafb9d2057aa191a4cad993", ""}) {
		_, _, bok := bridge_sandbox_vm_helper_script(bad)
		testing.expectf(t, !bok, "%q refused", bad)
	}
}

// macOS mounts: only paths under $HOME (which must be under /Users) reach a box.
@(test)
test_sandbox_vm_mounts_only_under_home :: proc(t: ^testing.T) {
	home := "/Users/me"
	testing.expect(t, bridge_sandbox_path_in_home("/Users/me/run/inst_a", home), "home path")
	for bad in ([]string{"/tmp/run", "/private/var/folders/x", "/Users/me", "/Users/meX/run", "/Users/me/run/../../other", "relative", ""}) {
		testing.expectf(t, !bridge_sandbox_path_in_home(bad, home), "%q refused", bad)
	}
	testing.expect(t, !bridge_sandbox_path_in_home("/home/me/run", "/home/me"), "a non-/Users home is not shared")
	spec := Sandbox_Launch_Spec{run_dir = "/Users/me/run/i", shim_dir = "/Users/me/run/i.sandbox-bin"}
	testing.expect(t, bridge_sandbox_vm_mounts_ok(spec, home), "run dir and shim")
	spec.out_dir, spec.host_objects = "/Users/me/run/out", "/Users/me/src/repo/.git/objects"
	testing.expect(t, bridge_sandbox_vm_mounts_ok(spec, home), "repo mounts")
	spec.host_objects = "/Volumes/ext/repo/.git/objects"
	testing.expect(t, !bridge_sandbox_vm_mounts_ok(spec, home), "a repo outside $HOME refused")
	spec.host_objects, spec.settings_file = "", "/tmp/settings.json"
	testing.expect(t, !bridge_sandbox_vm_mounts_ok(spec, home), "settings outside $HOME refused")
}

// The macOS wrapper argv: the same hardened podman args as Linux after "--",
// with the pinned-ssh options before it.
@(test)
test_sandbox_vm_wrapped_argv_golden :: proc(t: ^testing.T) {
	spec := Sandbox_Launch_Spec{
		instance_id = "inst_box", bridge_id = "brg_test", image_ref = DIGEST_REF, run_dir = "/Users/me/run/inst_box", shim_dir = "/Users/me/run/inst_box.sandbox-bin",
		provider_argv = []string{"claude"},
	}
	argv := bridge_sandbox_wrapped_argv_vm(spec, "/opt/ham/ham-ctl", "/Users/me/run/sandbox-logs", test_vm(), context.temp_allocator)
	joined := strings.join(argv, " ", context.temp_allocator)
	want := "/opt/ham/ham-ctl sandbox launch --instance inst_box --container heimdall-inst_box --log-dir /Users/me/run/sandbox-logs --wall-clock 28800 --podman /opt/homebrew/bin/podman --vm-helper /var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl-5784c438da98de6e --vm-ssh-port 55552 --vm-ssh-user core --vm-ssh-identity /Users/me/.local/share/containers/podman/machine/machine --vm-known-hosts /Users/me/run/sandbox-vm/known_hosts -- podman "
	testing.expectf(t, strings.has_prefix(joined, want), "got: %s", joined)
	sep := -1
	for a, i in argv do if a == "--" { sep = i; break }
	linux := bridge_sandbox_podman_run_args(spec, context.temp_allocator)
	same := sep > 0 && len(argv) - sep - 2 == len(linux)
	if same do for a, i in linux do if argv[sep + 2 + i] != a { same = false; break }
	testing.expect(t, same, "the podman run args are the Linux ones, unchanged")
}

// Fail closed: a macOS launch never proceeds while the VM is down, and a box
// mount outside $HOME refuses the spawn. Both are launch_failed events.
@(test)
test_sandbox_vm_launch_fails_closed :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = vm_observe
	_ = vm_events_take()
	saved_vm := sandbox_launch_in_vm
	defer sandbox_launch_in_vm = saved_vm
	sandbox_launch_in_vm = true
	saved_healthy := sync.atomic_load(&sandbox_vm_healthy)
	defer sync.atomic_store(&sandbox_vm_healthy, saved_healthy)
	saved_avail := sync.atomic_load(&bridge_sandbox_launcher_available)
	defer sync.atomic_store(&bridge_sandbox_launcher_available, saved_avail)
	saved_settings, _ := bridge_sandbox_vm_snapshot()
	defer bridge_sandbox_vm_set(saved_settings)

	sync.atomic_store(&bridge_sandbox_launcher_available, true)
	sync.atomic_store(&sandbox_vm_healthy, false)
	testing.expect(t, !bridge_sandbox_prepare_launch("inst_mr2_down", `{"chain_id":"c","project_id":"p"}`, "hlat_x", "/Users/me/run/x", "claude"), "VM down: prepare refused")
	testing.expect(t, strings.contains(vm_events_take(), "launch_failed|inst_mr2_down|unavailable|the Podman VM is not running"), "audited")

	d, _ := contracts.provider_descriptor("claude")
	env := []string{"ANTHROPIC_API_KEY=sk-ant-api03-TEST"}
	bridge_sandbox_register_launch({instance_id = "inst_mr2_spawn", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/tmp/run", shim_dir = "/tmp/run.sandbox-bin"}, bridge_sandbox_boundary_new(d.sandbox_model))
	defer bridge_sandbox_forget_launch("inst_mr2_spawn")
	_, down := bridge_sandbox_spawn_argv("inst_mr2_spawn", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, down, Sandbox_Spawn_Outcome.Refused)
	testing.expect(t, strings.contains(vm_events_take(), "launch_failed|inst_mr2_spawn|unavailable|the Podman VM is not running"), "spawn refused while down")

	// Healthy VM but no helper extracted from the image: its own audit detail.
	no_helper := test_vm()
	no_helper.helper = ""
	bridge_sandbox_vm_set(no_helper)
	sync.atomic_store(&sandbox_vm_healthy, true)
	_, nohelp := bridge_sandbox_spawn_argv("inst_mr2_spawn", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, nohelp, Sandbox_Spawn_Outcome.Refused)
	testing.expect(t, strings.contains(vm_events_take(), "launch_failed|inst_mr2_spawn|unavailable|the sandbox helper is missing in the Podman VM"), "helper missing audited")
	sync.atomic_store(&sandbox_vm_healthy, false)

	bridge_sandbox_vm_set(test_vm())
	sync.atomic_store(&sandbox_vm_healthy, true)
	_, outside := bridge_sandbox_spawn_argv("inst_mr2_spawn", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, outside, Sandbox_Spawn_Outcome.Refused)
	testing.expect(t, strings.contains(vm_events_take(), "launch_failed|inst_mr2_spawn|refused|a box mount is outside $HOME"), "mount outside $HOME audited")

	// With a $HOME run dir the launch is wrapped for the VM (on a Mac only:
	// elsewhere $HOME is not under /Users and the launch is refused the same way).
	home := os.get_env("HOME", context.temp_allocator)
	if strings.has_prefix(home, "/Users/") {
		run := fmt.tprintf("%s/.cache/ham-mr2-test-%d", home, time.to_unix_nanoseconds(time.now()))
		bridge_sandbox_register_launch({instance_id = "inst_mr2_spawn", token_hash = "h", image_ref = DIGEST_REF, run_dir = run, shim_dir = strings.concatenate({run, ".sandbox-bin"}, context.temp_allocator)}, bridge_sandbox_boundary_new(d.sandbox_model))
		argv, wrapped := bridge_sandbox_spawn_argv("inst_mr2_spawn", []string{"claude"}, env, allocator = context.temp_allocator)
		testing.expect_value(t, wrapped, Sandbox_Spawn_Outcome.Wrapped)
		joined := strings.join(argv, " ", context.temp_allocator)
		testing.expect(t, strings.contains(joined, "--vm-helper /var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl-5784c438da98de6e"), joined)
		testing.expect(t, !strings.contains(joined, "sk-ant-api03-TEST"), "the real credential never reaches the argv")
	}
}

// The stream grant (macOS attach): only for the pending launch with this key,
// only when enabled; the reply carries what the VM side needs to authenticate,
// and the VM side's stream then becomes the channel.
@(test)
test_sandbox_vm_stream_grant_end_to_end :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = vm_observe
	saved := sandbox_stream_grant_enabled
	defer sandbox_stream_grant_enabled = saved

	a, b, paired := local_socket.pair()
	if !testing.expect(t, paired, "pair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	defer bridge_sandbox_forget_launch("inst_mr2_grant")
	defer bridge_sandbox_channel_close("inst_mr2_grant")
	bridge_sandbox_register_launch({instance_id = "inst_mr2_grant", chain_id = "chain_g", project_id = "proj_g", token_hash = "k1", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})

	sandbox_stream_grant_enabled = false
	testing.expect_value(t, bridge_sandbox_grant_stream("q", {agent_instance_id = "inst_mr2_grant", token_hash = "k1"}, a), Sandbox_Attach_Outcome.Refused)
	sandbox_stream_grant_enabled = true
	testing.expect_value(t, bridge_sandbox_grant_stream("q", {agent_instance_id = "inst_mr2_grant", token_hash = "other"}, a), Sandbox_Attach_Outcome.Refused)
	testing.expect_value(t, bridge_sandbox_grant_stream("q", {agent_instance_id = "inst_mr2_nobody", token_hash = "k1"}, a), Sandbox_Attach_Outcome.Refused)

	testing.expect_value(t, bridge_sandbox_grant_stream("q", {agent_instance_id = "inst_mr2_grant", token_hash = "k1"}, a), Sandbox_Attach_Outcome.Granted)
	line: [1024]byte
	n := 0
	for n < len(line) {
		if local_socket.recv(b, line[n:n + 1]) <= 0 do break
		if line[n] == '\n' do break
		n += 1
	}
	Reply :: struct { id: string, ok: bool, data: struct { stream: struct { port: int, instance, token_hash, secret: string } } }
	r: Reply
	if !testing.expect(t, json.unmarshal(line[:n], &r, allocator = context.temp_allocator) == nil && r.ok && r.id == "q", string(line[:n])) do return
	s := r.data.stream
	testing.expect(t, s.instance == "inst_mr2_grant" && s.token_hash == "k1" && len(s.secret) == 64, "grant fields")
	secret, hex_ok := sandboxchan.stream_secret_from_hex(s.secret)
	if !testing.expect(t, hex_ok, "hex secret") do return
	// The VM side (vm-hold) proves the secret; the stream becomes the channel.
	c, connected, why := sandboxchan.stream_connect({127, 0, 0, 1}, s.port, &secret, s.instance, s.token_hash)
	if !testing.expectf(t, connected, "connect: %s", why) do return
	defer local_socket.close(c)
	live := false
	start := time.tick_now()
	for time.tick_since(start) < 3 * time.Second && !live {
		live = bridge_sandbox_channel_live("inst_mr2_grant")
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, live, "adopted as the channel")
	// The launch is claimed: a second grant (or a socketpair attach) is refused.
	testing.expect_value(t, bridge_sandbox_grant_stream("q", {agent_instance_id = "inst_mr2_grant", token_hash = "k1"}, a), Sandbox_Attach_Outcome.Refused)
}

@(test)
test_sandbox_vm_helper_pattern_scoped_to_machine :: proc(t: ^testing.T) {
	testing.expect_value(t, bridge_sandbox_vm_helper_pattern("podman-machine-default"), "(gvproxy|krunkit|vfkit) .*podman-machine-default")
	testing.expect_value(t, bridge_sandbox_vm_helper_pattern("a.b+c"), `(gvproxy|krunkit|vfkit) .*a\.b\+c`)
}

// R2: sandbox.podman is advertised only while the VM is healthy, and a health
// change has the bridge re-advertise its features (the hub's recovery waits for
// the feature to come back after a VM restart).
@(test)
test_sandbox_vm_health_drives_the_advertised_feature :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved_vm := sandbox_launch_in_vm
	defer sandbox_launch_in_vm = saved_vm
	saved_healthy := sync.atomic_load(&sandbox_vm_healthy)
	defer sync.atomic_store(&sandbox_vm_healthy, saved_healthy)
	saved_avail := sync.atomic_load(&bridge_sandbox_launcher_available)
	defer sync.atomic_store(&bridge_sandbox_launcher_available, saved_avail)
	saved_dirty := sync.atomic_load(&bridge_acp_features_dirty)
	defer sync.atomic_store(&bridge_acp_features_dirty, saved_dirty)
	sandbox_launch_in_vm = true
	sync.atomic_store(&bridge_sandbox_launcher_available, true)
	sync.atomic_store(&sandbox_vm_healthy, true)
	testing.expect(t, bridge_sandbox_can_launch(), "healthy VM: advertised")
	sync.atomic_store(&bridge_acp_features_dirty, false)
	testing.expect(t, bridge_sandbox_vm_set_healthy(false), "was healthy")
	testing.expect(t, !bridge_sandbox_can_launch(), "VM down: withdrawn")
	testing.expect(t, sync.atomic_load(&bridge_acp_features_dirty), "a change re-advertises")
	sync.atomic_store(&bridge_acp_features_dirty, false)
	_ = bridge_sandbox_vm_set_healthy(false)
	testing.expect(t, !sync.atomic_load(&bridge_acp_features_dirty), "no change, no re-advertise")
	_ = bridge_sandbox_vm_set_healthy(true)
	testing.expect(t, bridge_sandbox_can_launch() && sync.atomic_load(&bridge_acp_features_dirty), "back: advertised again")
	sandbox_launch_in_vm = false
	sync.atomic_store(&sandbox_vm_healthy, false)
	testing.expect(t, bridge_sandbox_can_launch(), "Linux (no VM): the launcher alone decides")
}
