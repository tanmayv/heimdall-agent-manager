#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

// Real Apple runtime launch on a Mac (opt-in: HEIMDALL_TEST_APPLE_REAL=1).
// Needs the S2 image in container's store or the host Podman store, and a
// Linux ham-ctl built from this branch at HEIMDALL_TEST_BOX_HAM_CTL (mounted
// over the image's ham-ctl, test only; A4 rebuilds the image). It runs the
// bridge's own spawn path (pin, channel paths, dialer with image check,
// argv) and the container CLI under a PTY, and checks the box end to end.

@(private = "file")
REAL_REF :: "localhost/ham-sandbox@sha256:0dac37471a0b499f4ed4b67f4a1d44378996254ad91368956adf273d6a677e49"

@(private = "file")
real_events: [dynamic]string

@(private = "file")
real_events_mu: sync.Mutex

@(private = "file")
real_has_event :: proc(prefix: string) -> bool {
	sync.lock(&real_events_mu)
	defer sync.unlock(&real_events_mu)
	for e in real_events do if strings.has_prefix(e, prefix) do return true
	return false
}

// real_run runs argv under a PTY (as ham-pty-host would give it one)
// and returns the combined output and exit code.
@(private = "file")
real_run :: proc(argv: []string) -> (out: string, code: int) {
	cmd := make([dynamic]string, context.temp_allocator)
	// A tiny PTY runner (HEIMDALL_TEST_PTY_RUNNER: python pty.fork + exec).
	append(&cmd, "/usr/bin/python3", os.get_env("HEIMDALL_TEST_PTY_RUNNER", context.temp_allocator))
	for a in argv do append(&cmd, a)
	state, stdout, stderr, err := os.process_exec({command = cmd[:]}, context.temp_allocator)
	if err != nil do return fmt.tprint("exec failed:", err), -1
	return strings.concatenate({string(stdout), string(stderr)}, context.temp_allocator), state.exit_code
}

// real_after_cli: the container CLI command from a wrapper argv (after "--").
@(private = "file")
real_after_cli :: proc(wrapped: []string) -> []string {
	for a, i in wrapped do if a == "--" do return wrapped[i + 1:]
	return nil
}

// real_insert_before_image adds args right before the image ref (test-only mounts).
@(private = "file")
real_insert_before_image :: proc(args: []string, image: string, extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for a in args {
		if a == image do append(&out, ..extra)
		append(&out, a)
	}
	return out[:]
}

@(test)
test_sandbox_apple_real_launch :: proc(t: ^testing.T) {
	if os.get_env("HEIMDALL_TEST_APPLE_REAL", context.temp_allocator) != "1" do return
	box_ctl := os.get_env("HEIMDALL_TEST_BOX_HAM_CTL", context.temp_allocator)
	if !testing.expect(t, os.exists(strings.concatenate({box_ctl, "/ham-ctl"}, context.temp_allocator)), "HEIMDALL_TEST_BOX_HAM_CTL is a directory holding this branch's Linux ham-ctl") do return
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		if !strings.has_prefix(instance_id, "inst_a3real") do return
		sync.lock(&real_events_mu)
		defer sync.unlock(&real_events_mu)
		append(&real_events, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), runtime.heap_allocator()))
	}
	old_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = old_root
	home := os.get_env("HOME", context.temp_allocator)
	// A stable state dir keeps the image pin between runs (a first pin needs the
	// host Podman VM up for the export).
	root, _ := filepath.join({home, ".cache", "a3real"}, context.temp_allocator)
	_ = os.make_directory_all(root)
	bridge_config.local_endpoint_run_dir = root
	defer sync.atomic_store(&sandbox_apple_healthy, false)

	// 1. Runtime and pin (real services, real store).
	cli := bridge_sandbox_apple_container_path()
	if !testing.expect(t, bridge_sandbox_apple_ensure_image(REAL_REF, cli), "runtime healthy with the S2 image") do return
	pin := bridge_sandbox_apple_current_pin()
	testing.expect(t, bridge_sandbox_apple_digest_valid(pin), pin)

	// 2. A pending launch with a run dir and shim, as prepare would make them.
	run_dir, _ := filepath.join({root, "run"}, context.temp_allocator)
	_ = os.make_directory_all(run_dir)
	shim_dir := strings.concatenate({run_dir, ".sandbox-bin"}, context.temp_allocator)
	testing.expect(t, bridge_sandbox_write_shim(shim_dir), "shim")
	log_dir, _ := filepath.join({root, "logs"}, context.temp_allocator)
	_ = os.make_directory_all(log_dir)
	inst := "inst_a3real"
	defer bridge_sandbox_forget_launch(inst)
	defer bridge_sandbox_channel_close(inst)
	defer bridge_sandbox_apple_channel_cleanup(inst)
	spec := Sandbox_Launch_Spec{
		instance_id = inst, chain_id = "chain_a3", project_id = "proj_a3", token_hash = "k_a3", bridge_id = "brg_a3real",
		image_ref = REAL_REF, run_dir = run_dir, shim_dir = shim_dir,
		provider_argv = {"sh", "-c", "ham-ctl shell run --cmd true; cat /etc/claude-code/managed-settings.json; echo; touch /etc/claude-code/x 2>/dev/null && echo SETTINGS-WRITABLE; head -c 1 /usr/bin/jq | wc -c; echo BOX-DONE; exit 5"},
		masked_paths = {"/usr/bin/jq"},
		managed_settings = "/etc/claude-code/managed-settings.json",
	}
	settings_host, _ := filepath.join({root, "provider-settings.json"}, context.temp_allocator)
	_ = os.write_entire_file(settings_host, `{"a3":"settings-visible"}`)
	spec.settings_file = settings_host
	bridge_sandbox_register_launch(spec)

	// 3. The bridge's spawn path: pin, channel paths, dialer (image check), argv.
	sync.atomic_store(&sandbox_launch_on_apple, true)
	defer sync.atomic_store(&sandbox_launch_on_apple, false)
	wrapped, refused := sandbox_spawn_apple_argv(spec, "/unused/ham-ctl", log_dir)
	if !testing.expect(t, !refused, "spawn prepared") do return
	argv := real_after_cli(wrapped)
	// Test only: this branch's Linux ham-ctl (a directory holding "ham-ctl";
	// Apple mounts directories only) first on PATH.
	argv = real_insert_before_image(argv, REAL_REF, "--mount", strings.concatenate({"type=bind,source=", box_ctl, ",target=/hamtest,readonly"}, context.temp_allocator),
		"-e", "PATH=/hamtest:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")
	start := time.now()
	out, code := real_run(argv)
	took := time.since(start)
	fmt.println("real apple launch:", code, "in", took, "\n", out)
	testing.expect_value(t, code, 5) // the box's own exit, through the client
	testing.expect(t, strings.contains(out, "BOX-DONE"), "the provider command ran")
	testing.expect(t, strings.contains(out, "settings-visible") && !strings.contains(out, "SETTINGS-WRITABLE"), "provider settings readable, read-only")
	testing.expect(t, strings.contains(out, "not available to sandboxed agents"), "ham-ctl in the box reached the bridge over the channel; the sandbox profile answered")
	testing.expect(t, real_has_event("ready|inst_a3real|ok|"), "channel adopted (ready)")
	testing.expect(t, !real_has_event("launch_failed|inst_a3real"), "no launch failure")
	_, secret_dir, secret_file, _ := bridge_sandbox_apple_channel_paths(inst)
	testing.expect(t, !os.exists(secret_file), "secret removed")
	_ = secret_dir
	name := bridge_sandbox_container_name(inst, context.temp_allocator)
	ids := real_list_ids("brg_a3real")
	testing.expect(t, len(ids) == 1 && ids[0] == inst, fmt.tprint("orphan lister sees the stopped box by label:", ids))
	// The adoption check against the real container record.
	testing.expect(t, bridge_sandbox_apple_container_image_matches(name, pin), "the real box runs the pinned image")
	testing.expect(t, !bridge_sandbox_apple_container_image_matches(name, "sha256:1111111111111111111111111111111111111111111111111111111111111111"), "another pin does not match the real box")
	_, _ = real_run({cli, "delete", "--force", name})
}

@(private = "file")
real_list_ids :: proc(bridge_id: string) -> []string {
	out, ok := sandbox_apple_runner({bridge_sandbox_apple_container_path(), "list", "--all", "--format", "json"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	if !ok do return nil
	return bridge_sandbox_apple_parse_list(strings.clone(out, context.temp_allocator), bridge_id)
}

// The in-box read-only self-check refuses a box whose system path is writable;
// a wrong image is refused before the channel is adopted (image check).
@(test)
test_sandbox_apple_real_refusals :: proc(t: ^testing.T) {
	if os.get_env("HEIMDALL_TEST_APPLE_REAL", context.temp_allocator) != "1" do return
	cli := bridge_sandbox_apple_container_path()
	// /opt left writable (its --read-only-path dropped): exit 71 before anything runs.
	base := []string{cli, "run", "--rm", "--progress", "none", "--network", "none", "--uid", "1001", "--gid", "1001"}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, ..base)
	for p in SANDBOX_APPLE_RO_PATHS do if p != "/opt" do append(&args, "--read-only-path", p)
	append(&args, "--entrypoint", "/bin/sh", REAL_REF, "-c", SANDBOX_APPLE_BOX_START_SCRIPT, "sh", "true")
	out, code := real_run(args[:])
	testing.expectf(t, code == 71 && strings.contains(out, "/opt is not read-only"), "self-check refused: %d %s", code, out)
	// The image check: a container name running another digest does not match.
	testing.expect(t, !bridge_sandbox_apple_container_image_matches("heimdall-does-not-exist", "sha256:117b722d2f02377ed86563c479a9f94c1bdb342af6e4fff14fe52b6caba82fbf"), "a missing container never matches")
}

// ---- A5: ham-ctl browser from a real Apple box (opt-in, as above) -----------------

@(private = "file")
Real_User :: struct {
	instance: string,
	answers:  []string, // the decision for each card, in order
	cards:    int,      // atomic: cards seen
	stop:     bool,     // atomic
	done:     sync.Sema,
}

// real_user answers the box's boundary_access cards as the user's device would
// (an allow is sealed and names the request), and counts every card raised.
@(private = "file")
real_user :: proc(u: ^Real_User) {
	defer sync.sema_post(&u.done)
	for !sync.atomic_load(&u.stop) {
		rid := ""
		sync.mutex_lock(&bridge_permission_mutex)
		for p in bridge_permission_pending {
			if p.agent_instance_id == u.instance && p.kind == SANDBOX_ACCESS_BLOCKER_KIND && !p.decided {
				rid = strings.clone(p.request_id, context.temp_allocator)
				break
			}
		}
		sync.mutex_unlock(&bridge_permission_mutex)
		if rid == "" {
			time.sleep(20 * time.Millisecond)
			continue
		}
		n := sync.atomic_add(&u.cards, 1) + 1 // atomic_add returns the previous value
		answer := u.answers[n - 1] if n <= len(u.answers) else "deny"
		seal := Bridge_Permission_Seal{sealed = true, target = SANDBOX_BROWSER_TARGET, resource = SANDBOX_BROWSER_RESOURCE} if answer == "allow" else Bridge_Permission_Seal{}
		_ = bridge_ext_permission_decide(u.instance, rid, answer, "", seal)
	}
}

// A real box runs `ham-ctl browser` over its real channel: the first command
// raises the browser card and is refused with the user's answer; after an
// allow the commands pass the sandbox gate with no further card. (The test
// process is not an enrolled bridge with a running agent, so past the gate the
// browser route answers `unauthenticated`; the commands themselves are
// covered by the browser tests and the live demo.)
@(test)
test_sandbox_apple_real_browser_verbs_ask_the_user :: proc(t: ^testing.T) {
	if os.get_env("HEIMDALL_TEST_APPLE_REAL", context.temp_allocator) != "1" do return
	box_ctl := os.get_env("HEIMDALL_TEST_BOX_HAM_CTL", context.temp_allocator)
	if !testing.expect(t, os.exists(strings.concatenate({box_ctl, "/ham-ctl"}, context.temp_allocator)), "HEIMDALL_TEST_BOX_HAM_CTL is a directory holding a Linux ham-ctl") do return
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	saved_obs := sandbox_event_observer
	defer sandbox_event_observer = saved_obs
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		if !strings.has_prefix(instance_id, "inst_a5real") do return
		sync.lock(&real_events_mu)
		defer sync.unlock(&real_events_mu)
		append(&real_events, strings.clone(fmt.tprintf("%s|%s|%s|%s", kind, instance_id, decision, detail), runtime.heap_allocator()))
	}
	// The test process has no unlocked vault and no hub: stand in for both. No
	// decision is remembered, so every answer here is the card's.
	saved_tag, saved_lookup, saved_mint, saved_remember := sandbox_access_tagger, sandbox_access_lookup, sandbox_access_minter, sandbox_access_rememberer
	defer sandbox_access_tagger, sandbox_access_lookup, sandbox_access_minter, sandbox_access_rememberer = saved_tag, saved_lookup, saved_mint, saved_remember
	sandbox_access_tagger = proc(resource, target, project_id: string) -> (string, string, bool) {
		return "a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5", "vault:v2:sealed-target", true
	}
	sandbox_access_lookup = proc(instance_id, resource, target_key: string) -> (Sandbox_Access_Remembered, bool) { return {}, true }
	sandbox_access_minter = proc(project_id, chain_id, resource, target_key, decision, scope: string) -> (string, bool) { return "", false }
	sandbox_access_rememberer = proc(instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string) -> bool { return false }

	old_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = old_root
	home := os.get_env("HOME", context.temp_allocator)
	root, _ := filepath.join({home, ".cache", "a3real"}, context.temp_allocator)
	_ = os.make_directory_all(root)
	bridge_config.local_endpoint_run_dir = root
	defer sync.atomic_store(&sandbox_apple_healthy, false)
	cli := bridge_sandbox_apple_container_path()
	if !testing.expect(t, bridge_sandbox_apple_ensure_image(REAL_REF, cli), "runtime healthy with the S2 image") do return

	run_dir, _ := filepath.join({root, "run5"}, context.temp_allocator)
	_ = os.make_directory_all(run_dir)
	shim_dir := strings.concatenate({run_dir, ".sandbox-bin"}, context.temp_allocator)
	testing.expect(t, bridge_sandbox_write_shim(shim_dir), "shim")
	log_dir, _ := filepath.join({root, "logs"}, context.temp_allocator)
	_ = os.make_directory_all(log_dir)
	inst := "inst_a5real"
	defer bridge_sandbox_forget_launch(inst)
	defer bridge_sandbox_channel_close(inst)
	defer bridge_sandbox_apple_channel_cleanup(inst)
	spec := Sandbox_Launch_Spec{
		instance_id = inst, chain_id = "chain_a5", project_id = "proj_a5", token_hash = "k_a5", bridge_id = "brg_a5real",
		image_ref = REAL_REF, run_dir = run_dir, shim_dir = shim_dir,
		provider_argv = {"sh", "-c", "ham-ctl browser open https://example.com; echo RC1=$?; ham-ctl browser open https://example.com; echo RC2=$?; ham-ctl browser tabs; echo RC3=$?; echo BOX-DONE; exit 5"},
	}
	// A real launch always carries a boundary (the launch takes this reference).
	d, _ := contracts.provider_descriptor("claude")
	bridge_sandbox_register_launch(spec, bridge_sandbox_boundary_new(d.sandbox_model))
	sync.atomic_store(&sandbox_launch_on_apple, true)
	defer sync.atomic_store(&sandbox_launch_on_apple, false)
	wrapped, refused := sandbox_spawn_apple_argv(spec, "/unused/ham-ctl", log_dir)
	if !testing.expect(t, !refused, "spawn prepared") do return
	argv := real_after_cli(wrapped)
	argv = real_insert_before_image(argv, REAL_REF, "--mount", strings.concatenate({"type=bind,source=", box_ctl, ",target=/hamtest,readonly"}, context.temp_allocator),
		"-e", "PATH=/hamtest:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")

	user := new(Real_User, runtime.heap_allocator())
	user.instance = inst
	user.answers = {"deny", "allow"}
	thread.run_with_poly_data(user, real_user)
	start := time.now()
	out, code := real_run(argv)
	took := time.since(start)
	sync.atomic_store(&user.stop, true)
	sync.sema_wait(&user.done)
	fmt.println("real apple browser verbs:", code, "in", took, "\n", out)
	testing.expect_value(t, code, 5)
	testing.expect(t, strings.contains(out, "BOX-DONE"), "the box ran to the end")
	rc1 := strings.index(out, "RC1=")
	rc2 := strings.index(out, "RC2=")
	rc3 := strings.index(out, "RC3=")
	if !testing.expect(t, rc1 > 0 && rc2 > rc1 && rc3 > rc2, "three commands ran") do return
	first, second, third := out[:rc1], out[rc1:rc2], out[rc2:rc3]
	testing.expectf(t, strings.contains(first, "the user denied this sandbox access to the shared browser") && strings.contains(first, "capability_refused") && strings.has_prefix(out[rc1:], "RC1=1"), "deny: a clear refusal, exit 1: %q", first)
	testing.expectf(t, !strings.contains(second, "capability_refused") && strings.contains(second, "unauthenticated"), "allow: the command passed the sandbox gate: %q", second)
	testing.expectf(t, !strings.contains(third, "capability_refused") && strings.contains(third, "unauthenticated"), "the next command needed no card: %q", third)
	testing.expect_value(t, sync.atomic_load(&user.cards), 2)
	testing.expect(t, real_has_event("boundary_access|inst_a5real|asked|"), "asked is recorded")
	testing.expect(t, real_has_event("boundary_access|inst_a5real|deny|"), "the user's deny is recorded")
	testing.expect(t, real_has_event("boundary_access|inst_a5real|allow|"), "the user's allow is recorded")
	testing.expect(t, !real_has_event("launch_failed|inst_a5real"), "no launch failure")
	_, _ = real_run({cli, "delete", "--force", bridge_sandbox_container_name(inst, context.temp_allocator)})
}
