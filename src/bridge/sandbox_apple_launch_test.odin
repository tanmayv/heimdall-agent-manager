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

// scripts/sandbox/launcher-args-apple.json is the Apple launcher's exact argv
// (after `container`) with placeholders, as launcher-args.json is for Podman.
@(private = "file")
APPLE_ARGS_GOLDEN :: #load("../../scripts/sandbox/launcher-args-apple.json", string)

@(private = "file")
APPLE_TEST_BOX_ARGV := []string{"claude", "--dangerously-skip-permissions"}

@(private = "file")
apple_test_spec :: proc(b: ^Sandbox_Boundary) -> Sandbox_Launch_Spec {
	d, _ := contracts.provider_descriptor("claude")
	return Sandbox_Launch_Spec{
		instance_id = "@INSTANCE@", bridge_id = "@BRIDGE@", image_ref = "@IMAGE@", run_dir = "@RUN_DIR@", shim_dir = "@SHIM_DIR@",
		seed_path = d.sandbox_seed.path, seed_content = d.sandbox_seed.content, provider_argv = APPLE_TEST_BOX_ARGV,
		box_env = bridge_sandbox_box_env(d.sandbox_model, .Api_Key, context.temp_allocator),
		masked_paths = sandbox_test_masks(b),
	}
}

@(test)
test_sandbox_apple_launcher_args_golden_matches :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	args := bridge_sandbox_apple_run_args(apple_test_spec(b), Sandbox_Apple_Paths{sock_path = "@SOCK@", secret_dir = "@SECRET_DIR@"}, context.temp_allocator)
	golden: []string
	uerr := json.unmarshal_string(APPLE_ARGS_GOLDEN, &golden, allocator = context.temp_allocator)
	same := uerr == nil && len(golden) == len(args)
	if same do for a, i in args do if golden[i] != a { same = false; break }
	if !same {
		got, _ := json.marshal(args, {pretty = true}, context.temp_allocator)
		testing.expectf(t, false, "scripts/sandbox/launcher-args-apple.json is stale; replace it with:\n%s", string(got))
	}
}

@(private = "file")
has_pair :: proc(args: []string, flag, value: string) -> bool {
	for i := 0; i + 1 < len(args); i += 1 do if args[i] == flag && args[i + 1] == value do return true
	return false
}

// The boundary properties of the S2 table, on the argv itself.
@(test)
test_sandbox_apple_run_args_boundary :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	spec := apple_test_spec(b)
	spec.instance_id, spec.bridge_id = "inst_a3", "brg_a3"
	spec.host_objects, spec.out_dir = "/Users/me/repo/.git/objects", "/Users/me/run/out"
	spec.memory, spec.pids = "2g", 256
	spec.managed_settings = "/etc/claude-code/managed-settings.json"
	args := bridge_sandbox_apple_run_args(spec, Sandbox_Apple_Paths{sock_path = "/tmp/s/ch.sock", secret_dir = "/Users/me/state/launch/inst_a3", settings_dir = "/Users/me/run/i.sandbox-etc-apple"}, context.temp_allocator)
	testing.expect(t, has_pair(args, "--mount", "type=bind,source=/Users/me/run/i.sandbox-etc-apple,target=/etc/claude-code,readonly"), "settings: a directory mount over the managed dir (files cannot be mounted)")
	testing.expect(t, has_pair(args, "--network", "none"), "no network")
	testing.expect(t, has_pair(args, "--cap-drop", "ALL"), "no capabilities")
	testing.expect(t, has_pair(args, "--uid", "1001") && has_pair(args, "--gid", "1001"), "box uid")
	testing.expect(t, has_pair(args, "--memory", "2G") && has_pair(args, "--ulimit", "nproc=256:256"), "limits")
	testing.expect(t, has_pair(args, "--label", "org.heimdall.sandbox.bridge=brg_a3") && has_pair(args, "--name", "heimdall-inst_a3"), "label and name for reaping")
	for p in SANDBOX_APPLE_RO_PATHS do testing.expectf(t, has_pair(args, "--read-only-path", p), "%s read-only", p)
	testing.expect(t, has_pair(args, "--mount", "type=bind,source=/Users/me/repo/.git/objects,target=/host-objects,readonly"), "git objects read-only")
	testing.expect(t, has_pair(args, "--mount", "type=bind,source=/Users/me/run/out,target=/out"), "/out writable")
	testing.expect(t, has_pair(args, "--mount", "type=bind,source=/Users/me/state/launch/inst_a3,target=/run/heimdall-channel,readonly"), "secret dir read-only")
	testing.expect(t, has_pair(args, "--publish-socket", "/tmp/s/ch.sock:/home/box/.heimdall/ch.sock"), "channel socket published")
	for a in args {
		testing.expectf(t, a != "--preserve-fds" && a != "--read-only" && a != "--privileged" && !strings.has_prefix(a, "--cap-add") && a != "--virtualization" && a != "--ssh" && a != "--rosetta", "unexpected %s", a)
		testing.expectf(t, !strings.contains(a, "HEIMDALL_CHANNEL_SECRET") && !strings.contains(a, "secret="), "no secret in argv: %s", a)
	}
	testing.expect(t, strings.contains(SANDBOX_APPLE_BOX_START_SCRIPT, "for p in /usr /etc /bin /sbin /lib /opt;"), "the self-check covers every read-only path")
	ro := SANDBOX_APPLE_RO_PATHS
	testing.expect_value(t, strings.join(ro[:], " ", context.temp_allocator), "/usr /etc /bin /sbin /lib /opt")
	testing.expect(t, strings.contains(SANDBOX_APPLE_BOX_START_SCRIPT, "--listen-channel " + contracts.SANDBOX_APPLE_BOX_CHANNEL_SOCK + " --channel-secret-file " + contracts.SANDBOX_APPLE_BOX_SECRET_FILE), "listen mode")

	w := bridge_sandbox_wrapped_argv_apple(spec, "/ham-ctl", "/logs", "/opt/homebrew/bin/container", Sandbox_Apple_Paths{sock_path = "/tmp/s/ch.sock", secret_dir = "/x"}, context.temp_allocator)
	testing.expect(t, len(w) > 12 && w[1] == "sandbox" && w[2] == "launch" && has_pair(w, "--runtime", "apple") && has_pair(w, "--", "/opt/homebrew/bin/container"), strings.join(w[:14], " ", context.temp_allocator))
}

@(test)
test_sandbox_apple_mount_paths_and_parsers :: proc(t: ^testing.T) {
	testing.expect(t, bridge_sandbox_apple_mount_path_ok("/Users/me/run/inst_a"), "plain path")
	for bad in ([]string{"", "rel/path", "/a,b", "/a:b", "/a=b", "/a\nb"}) do testing.expectf(t, !bridge_sandbox_apple_mount_path_ok(bad), "%q refused", bad)
	spec := Sandbox_Launch_Spec{run_dir = "/r", shim_dir = "/s", masked_paths = {"/usr/bin/jq"}}
	paths := Sandbox_Apple_Paths{sock_path = "/t/ch.sock", secret_dir = "/d"}
	testing.expect(t, bridge_sandbox_apple_mounts_ok(spec, paths), "ok")
	spec.out_dir = "/out,readonly=false"
	testing.expect(t, !bridge_sandbox_apple_mounts_ok(spec, paths), "a comma cannot add mount options")

	inspect := `[{"configuration":{"id":"heimdall-inst_a3","image":{"descriptor":{"digest":"sha256:117b722d2f02377ed86563c479a9f94c1bdb342af6e4fff14fe52b6caba82fbf"},"reference":"localhost/x"}},"status":{"state":"running"}}]`
	dg, ok := bridge_sandbox_apple_parse_container_image(inspect, "heimdall-inst_a3")
	testing.expect(t, ok && dg == "sha256:117b722d2f02377ed86563c479a9f94c1bdb342af6e4fff14fe52b6caba82fbf", dg)
	_, other := bridge_sandbox_apple_parse_container_image(inspect, "heimdall-other")
	testing.expect(t, !other, "another container")
	list := `[{"configuration":{"id":"heimdall-inst_a","labels":{"org.heimdall.sandbox.bridge":"brg_me"}}},{"configuration":{"id":"heimdall-inst_b","labels":{"org.heimdall.sandbox.bridge":"brg_other"}}},{"configuration":{"id":"stranger","labels":{"org.heimdall.sandbox.bridge":"brg_me"}}},{"configuration":{"id":"heimdall-inst_c","labels":{}}}]`
	ids := bridge_sandbox_apple_parse_list(list, "brg_me")
	testing.expect(t, len(ids) == 1 && ids[0] == "inst_a", fmt.tprint(ids))
	testing.expect_value(t, len(bridge_sandbox_apple_parse_list(list, "")), 0)
	testing.expect_value(t, len(bridge_sandbox_apple_parse_list("Error: XPC", "brg_me")), 0)
}

// Spawn fails closed while the runtime is unhealthy or the image is unpinned.
@(test)
test_sandbox_apple_spawn_refusals :: proc(t: ^testing.T) {
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	@(static) seen: [dynamic]string
	saved := sandbox_event_observer
	defer sandbox_event_observer = saved
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		if instance_id == "inst_a3_spawn" do append(&seen, strings.clone(fmt.tprintf("%s|%s|%s", kind, decision, detail), runtime.heap_allocator()))
	}
	defer { for s in seen do delete(s, runtime.heap_allocator()); delete(seen); seen = nil }
	spec := Sandbox_Launch_Spec{instance_id = "inst_a3_spawn", run_dir = "/r", shim_dir = "/s"}
	sync.atomic_store(&sandbox_apple_healthy, false)
	_, refused := sandbox_spawn_apple_argv(spec, "/ham-ctl", "/logs")
	testing.expect(t, refused, "unhealthy runtime refused")
	sync.atomic_store(&sandbox_apple_healthy, true)
	defer sync.atomic_store(&sandbox_apple_healthy, false)
	_, refused2 := sandbox_spawn_apple_argv(spec, "/ham-ctl", "/logs")
	testing.expect(t, refused2, "no pinned image refused")
	testing.expect(t, len(seen) == 2 && strings.has_prefix(seen[0], "launch_failed|unavailable|") && strings.contains(seen[1], "not pinned"), fmt.tprint(seen))
}

@(private = "file")
APL_PIN :: "sha256:117b722d2f02377ed86563c479a9f94c1bdb342af6e4fff14fe52b6caba82fbf"

// The matcher reads the running container's image digest: an existing
// container with another digest never matches; the pinned one does.
@(test)
test_sandbox_apple_container_image_matcher :: proc(t: ^testing.T) {
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	saved := sandbox_apple_runner
	defer sandbox_apple_runner = saved
	@(static) stored: string
	sandbox_apple_runner = proc(args: []string, _: time.Duration) -> (string, bool) {
		if len(args) == 3 && args[1] == "inspect" && args[2] == "heimdall-inst_m" {
			return strings.concatenate({`[{"configuration":{"id":"heimdall-inst_m","image":{"descriptor":{"digest":"`, stored, `"}}}}]`}), true
		}
		return strings.clone("Error: container not found"), false
	}
	stored = APL_PIN
	testing.expect(t, bridge_sandbox_apple_container_image_matches("heimdall-inst_m", APL_PIN), "pinned image matches")
	stored = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	testing.expect(t, !bridge_sandbox_apple_container_image_matches("heimdall-inst_m", APL_PIN), "another digest never matches")
	stored = "sha256:XYZ"
	testing.expect(t, !bridge_sandbox_apple_container_image_matches("heimdall-inst_m", "sha256:XYZ"), "a malformed digest never matches")
	testing.expect(t, !bridge_sandbox_apple_container_image_matches("heimdall-other", APL_PIN), "a missing container never matches")
	testing.expect(t, !bridge_sandbox_apple_container_image_matches("heimdall-inst_m", ""), "no pin never matches")
}

// The in-box read-only self-check, on fixture mount tables (CI-safe): every
// path ro passes; one rw path or a missing mount exits 71 naming it.
@(test)
test_sandbox_apple_ro_self_check_fixture :: proc(t: ^testing.T) {
	script_all := SANDBOX_APPLE_BOX_START_SCRIPT
	first := script_all[:strings.index_byte(script_all, '\n')]
	dir := fmt.tprintf("/tmp/hro-%d", os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	line :: proc(p, opts: string) -> string { return fmt.tprintf("42 45 254:16 %s %s %s,relatime - ext4 /dev/vdb rw\n", p, p, opts) }
	all_ro := strings.concatenate({line("/usr", "ro"), line("/etc", "ro"), line("/bin", "ro"), line("/sbin", "ro"), line("/lib", "ro"), line("/opt", "ro"), "49 45 0:31 / /tmp rw,relatime - tmpfs tmpfs rw\n"}, context.temp_allocator)
	opt_rw, _ := strings.replace(all_ro, "/opt /opt ro,", "/opt /opt rw,", 1, context.temp_allocator)
	no_lib, _ := strings.replace(all_ro, line("/lib", "ro"), "", 1, context.temp_allocator)
	Case :: struct { table: string, code: int, says: string }
	for c in ([]Case{{all_ro, 0, ""}, {opt_rw, 71, "/opt is not read-only"}, {no_lib, 71, "/lib is not read-only"}}) {
		fixture := fmt.tprintf("%s/mountinfo", dir)
		_ = os.write_entire_file(fixture, c.table)
		script, _ := strings.replace(first, "/proc/self/mountinfo", fixture, 1, context.temp_allocator)
		state, _, stderr, err := os.process_exec({command = {"/bin/sh", "-c", script}}, context.temp_allocator)
		testing.expectf(t, err == nil && state.exit_code == c.code && strings.contains(string(stderr), c.says), "want %d %q, got %d %q", c.code, c.says, state.exit_code, string(stderr))
	}
}

// Start-up reap on macOS covers both stores whatever runtime is selected.
@(test)
test_sandbox_reap_orphans_all_covers_both_stores :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin do return
	@(static) reaped: [dynamic]string
	saved_l, saved_r := sandbox_orphan_lister, sandbox_container_reaper
	saved_al, saved_ar := sandbox_apple_orphan_lister, sandbox_apple_orphan_reaper
	saved_ender := sandbox_orphan_session_ender
	defer {
		sandbox_orphan_lister, sandbox_container_reaper = saved_l, saved_r
		sandbox_apple_orphan_lister, sandbox_apple_orphan_reaper = saved_al, saved_ar
		sandbox_orphan_session_ender = saved_ender
		for r in reaped do delete(r, runtime.heap_allocator()); delete(reaped); reaped = nil
	}
	sandbox_orphan_lister = proc(_: string) -> ([]string, bool) {
		ids := make([]string, 1, context.temp_allocator)
		ids[0] = "inst_pod"
		return ids, true
	}
	sandbox_container_reaper = proc(id: string) { append(&reaped, strings.clone(strings.concatenate({"podman:", id}, context.temp_allocator), runtime.heap_allocator())) }
	sandbox_apple_orphan_lister = proc(_: string) -> []string {
		ids := make([]string, 1, context.temp_allocator)
		ids[0] = "inst_apl"
		return ids
	}
	sandbox_apple_orphan_reaper = proc(id: string) { append(&reaped, strings.clone(strings.concatenate({"apple:", id}, context.temp_allocator), runtime.heap_allocator())) }
	sandbox_orphan_session_ender = proc(_: string) {}
	sync.atomic_store(&sandbox_launch_on_apple, true) // the selection must not matter
	defer sync.atomic_store(&sandbox_launch_on_apple, false)
	bridge_sandbox_reap_orphans_all("brg_x")
	testing.expect_value(t, strings.join(reaped[:], ",", context.temp_allocator), "podman:inst_pod,apple:inst_apl")
}
