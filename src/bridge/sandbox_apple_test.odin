#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

@(private = "file")
APL_LOCAL_REF :: "localhost/ham-sandbox@sha256:0dac37471a0b499f4ed4b67f4a1d44378996254ad91368956adf273d6a677e49"
@(private = "file")
APL_LOCAL_INDEX :: "sha256:117b722d2f02377ed86563c479a9f94c1bdb342af6e4fff14fe52b6caba82fbf"
@(private = "file")
APL_REGISTRY_DIGEST :: "sha256:5784c438da98de6eb7de3352e48548da308dc7d6ccafb9d2057aa191a4cad993"
@(private = "file")
APL_REGISTRY_REF :: "ghcr.io/example/ham-sandbox@" + APL_REGISTRY_DIGEST

// sandbox_apple_test_mu serialises tests that swap bridge_config's run dir,
// the Apple runner seam or the Apple health flag.
sandbox_apple_test_mu: sync.Mutex

// Every selection rule: Linux is Podman, explicit apple never falls back,
// auto picks Apple only when preferred, eligible and healthy.
@(test)
test_sandbox_runtime_select_rules :: proc(t: ^testing.T) {
	mac := Sandbox_Runtime_Host{darwin = true, arm64 = true, macos_major = 27, container_ok = true}
	linux := Sandbox_Runtime_Host{}
	Case :: struct { setting: string, host: Sandbox_Runtime_Host, prefers: bool, want: Sandbox_Runtime }
	old_mac := mac
	old_mac.macos_major = 15
	intel := mac
	intel.arm64 = false
	no_cli := mac
	no_cli.container_ok = false
	cases := []Case{
		{"auto", linux, true, .Podman},
		{"podman", linux, false, .Podman},
		{"apple", linux, true, .None},
		{"podman", mac, true, .Podman},
		{"apple", mac, false, .Apple},
		{"apple", old_mac, false, .None},
		{"apple", intel, false, .None},
		{"apple", no_cli, false, .None},
		{"auto", mac, false, .Podman}, // until A4 flips the default
		{"auto", mac, true, .Apple},
		{"auto", old_mac, true, .Podman},
		{"auto", intel, true, .Podman},
		{"auto", no_cli, true, .Podman},
		{"docker", mac, true, .None},
		{"", mac, true, .None}, // callers normalise "" to auto first
	}
	for c in cases {
		rt, reason := bridge_sandbox_runtime_select(c.setting, c.host, c.prefers)
		testing.expectf(t, rt == c.want, "%v: got %v (%s)", c, rt, reason)
		testing.expectf(t, reason != "", "%v has a reason", c)
	}
}

@(test)
test_sandbox_apple_parse_version_status_macos :: proc(t: ^testing.T) {
	ma, mi, ok := bridge_sandbox_apple_parse_version("container CLI version 1.8.0 (build: release, commit: unspeci)\n")
	testing.expect(t, ok && ma == 1 && mi == 8, "1.8.0")
	testing.expect(t, bridge_sandbox_apple_version_at_least(1, 8) && bridge_sandbox_apple_version_at_least(2, 0) && !bridge_sandbox_apple_version_at_least(1, 7) && !bridge_sandbox_apple_version_at_least(0, 9), "minimum 1.8")
	for bad in ([]string{"", "container 1.8.0", "Docker version 27.0.1", "container CLI version x.y"}) {
		_, _, bok := bridge_sandbox_apple_parse_version(bad)
		testing.expectf(t, !bok, "%q refused", bad)
	}
	running, sok := bridge_sandbox_apple_parse_status(`{"client":{"version":"1.8.0"},"status":"running"}`)
	testing.expect(t, sok && running, "running")
	stopped, sok2 := bridge_sandbox_apple_parse_status(`{"status":"stopped"}`)
	testing.expect(t, sok2 && !stopped, "stopped")
	_, sok3 := bridge_sandbox_apple_parse_status("apiserver is not running")
	testing.expect(t, !sok3, "plain text is not a status")
	testing.expect(t, bridge_sandbox_apple_list_ok("[]") && bridge_sandbox_apple_list_ok(`[{"id":"x"}]`), "arrays")
	testing.expect(t, !bridge_sandbox_apple_list_ok(`{"a":1}`) && !bridge_sandbox_apple_list_ok("Error: XPC"), "non-arrays")
	testing.expect_value(t, bridge_sandbox_apple_parse_macos_major("27.2.1\n"), 27)
	testing.expect_value(t, bridge_sandbox_apple_parse_macos_major("26"), 26)
	testing.expect_value(t, bridge_sandbox_apple_parse_macos_major("garbage"), 0)
}

@(private = "file")
apl_inspect_json :: proc(name, digest, arch, version: string) -> string {
	// Concatenated, not fmt: braces are fmt syntax.
	return strings.concatenate({
		`[{"configuration":{"creationDate":"2026-12-20T05:12:42Z","descriptor":{"digest":"`, digest,
		`","mediaType":"application/vnd.oci.image.index.v1+json","size":523},"name":"`, name,
		`"},"id":"x","variants":[{"config":{"architecture":"`, arch,
		`","config":{"Entrypoint":["/sbin/tini","--"],"Labels":{"org.heimdall.version":"`, version,
		`","org.opencontainers.image.title":"ham-sandbox"},"User":"box"}}}]}]`,
	}, context.temp_allocator)
}

@(test)
test_sandbox_apple_parse_image :: proc(t: ^testing.T) {
	img, ok := bridge_sandbox_apple_parse_image(apl_inspect_json(APL_LOCAL_REF, APL_LOCAL_INDEX, "arm64", "0.5.161"), APL_LOCAL_REF)
	testing.expect(t, ok, "parsed")
	testing.expect_value(t, img.index_digest, APL_LOCAL_INDEX)
	testing.expect_value(t, img.version_label, "0.5.161")
	_, other := bridge_sandbox_apple_parse_image(apl_inspect_json("localhost/other@sha256:00", APL_LOCAL_INDEX, "arm64", "0.5.161"), APL_LOCAL_REF)
	testing.expect(t, !other, "another name is not this image")
	_, amd := bridge_sandbox_apple_parse_image(apl_inspect_json(APL_LOCAL_REF, APL_LOCAL_INDEX, "amd64", "0.5.161"), APL_LOCAL_REF)
	testing.expect(t, !amd, "no arm64 variant")
	_, bad_digest := bridge_sandbox_apple_parse_image(apl_inspect_json(APL_LOCAL_REF, "sha256:XYZ", "arm64", "0.5.161"), APL_LOCAL_REF)
	testing.expect(t, !bad_digest, "malformed stored digest")
	_, garbage := bridge_sandbox_apple_parse_image("Error: image not found", APL_LOCAL_REF)
	testing.expect(t, !garbage, "error text")
}

@(test)
test_sandbox_apple_pin_rules :: proc(t: ^testing.T) {
	registry_digest := APL_REGISTRY_DIGEST
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_REGISTRY_REF, registry_digest, ""), Sandbox_Apple_Pin_Verdict.Ok)
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_REGISTRY_REF, APL_LOCAL_INDEX, ""), Sandbox_Apple_Pin_Verdict.Mismatch)
	// A recorded pin never widens a registry ref.
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_REGISTRY_REF, APL_LOCAL_INDEX, APL_LOCAL_INDEX), Sandbox_Apple_Pin_Verdict.Mismatch)
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_LOCAL_REF, APL_LOCAL_INDEX, ""), Sandbox_Apple_Pin_Verdict.Pin_New)
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_LOCAL_REF, APL_LOCAL_INDEX, APL_LOCAL_INDEX), Sandbox_Apple_Pin_Verdict.Ok)
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_LOCAL_REF, registry_digest, APL_LOCAL_INDEX), Sandbox_Apple_Pin_Verdict.Mismatch)
	testing.expect_value(t, bridge_sandbox_apple_pin_check(APL_LOCAL_REF, "sha256:short", ""), Sandbox_Apple_Pin_Verdict.Mismatch)
	pins := strings.concatenate({"other@sha256:aa sha256:bb\n", APL_LOCAL_REF, " ", APL_LOCAL_INDEX, "\n"}, context.temp_allocator)
	testing.expect_value(t, bridge_sandbox_apple_pin_lookup(pins, APL_LOCAL_REF), APL_LOCAL_INDEX)
	testing.expect_value(t, bridge_sandbox_apple_pin_lookup(pins, "missing"), "")
}

// ---- ensure_image with a fake container CLI ----------------------------------------

@(private = "file")
Apl_Fake :: struct {
	mu:            sync.Mutex,
	running:       bool,
	start_works:   bool,
	have_image:    bool,
	stored_digest: string,
	version:       string,
	calls:         [dynamic]string,
}
@(private = "file")
apl_fake: Apl_Fake

@(private = "file")
apl_fake_runner :: proc(args: []string, budget: time.Duration) -> (string, bool) {
	sync.lock(&apl_fake.mu)
	defer sync.unlock(&apl_fake.mu)
	line := strings.join(args, " ", context.temp_allocator)
	append(&apl_fake.calls, fmt.aprintf("%v| %s", budget, line))
	sub := strings.join(args[1:], " ", context.temp_allocator)
	switch {
	case sub == "system status --format json":
		return strings.clone(`{"status":"running"}` if apl_fake.running else `{"status":"stopped"}`), true
	case strings.has_prefix(sub, "system start"):
		if apl_fake.start_works do apl_fake.running = true
		return strings.clone(""), apl_fake.start_works
	case sub == "list --all --format json":
		return strings.clone("[]"), apl_fake.running
	case strings.has_prefix(sub, "image inspect"):
		if !apl_fake.have_image do return strings.clone("Error: image not found"), false
		return strings.clone(apl_inspect_json(args[len(args) - 1], apl_fake.stored_digest, "arm64", apl_fake.version)), true
	case strings.has_prefix(sub, "image pull"), strings.has_prefix(sub, "image load"):
		apl_fake.have_image = true
		return strings.clone(""), true
	case strings.has_prefix(sub, "image delete"):
		apl_fake.have_image = false
		return strings.clone(""), true
	case strings.has_prefix(sub, "save --format oci-archive"):
		return strings.clone(""), true
	}
	return strings.clone(""), false
}

@(private = "file")
apl_fake_reset :: proc(t: ^testing.T) -> (state_root: string) {
	for c in apl_fake.calls do delete(c)
	delete(apl_fake.calls)
	apl_fake = {}
	sandbox_apple_runner = apl_fake_runner
	sync.atomic_store(&sandbox_apple_healthy, false)
	dir, _ := filepath.join({os.get_env("TMPDIR", context.temp_allocator), fmt.tprintf("apl-test-%d", os.get_pid())}, context.temp_allocator)
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
apl_calls_joined :: proc() -> string {
	return strings.join(apl_fake.calls[:], "\n", context.temp_allocator)
}

// One test drives the stateful scenarios in order (they share the runner seam
// and bridge_config's run dir).
@(test)
test_sandbox_apple_ensure_image_fake_runtime :: proc(t: ^testing.T) {
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	old_runner := sandbox_apple_runner
	old_root := bridge_config.local_endpoint_run_dir
	old_podman := os.get_env("HEIMDALL_PODMAN", context.temp_allocator)
	defer {
		sandbox_apple_runner = old_runner
		bridge_config.local_endpoint_run_dir = old_root
		_ = os.set_env("HEIMDALL_PODMAN", old_podman)
		sync.atomic_store(&sandbox_apple_healthy, false)
	}
	_ = os.set_env("HEIMDALL_PODMAN", "/fake/podman")
	cli := "/fake/container"
	version := strings.trim_prefix(strings.trim_space(contracts.APP_VERSION), "v")

	// 1. Services down and the start fails: unhealthy, launches fail closed.
	root := apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	testing.expect(t, !bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "start fails")
	testing.expect(t, !sync.atomic_load(&sandbox_apple_healthy), "unhealthy")
	testing.expect(t, strings.contains(apl_calls_joined(), "system start --disable-kernel-install"), "never downloads a kernel")

	// 2. Services start, local image missing: exported from podman, loaded, pinned.
	root = apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	apl_fake.start_works, apl_fake.stored_digest, apl_fake.version = true, APL_LOCAL_INDEX, version
	testing.expect(t, bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "healthy")
	testing.expect(t, sync.atomic_load(&sandbox_apple_healthy), "healthy flag")
	calls := apl_calls_joined()
	testing.expect(t, strings.contains(calls, "/fake/podman save --format oci-archive -o "), calls)
	testing.expect(t, strings.contains(calls, "/fake/container image load -i "), calls)
	// Budgets: image transfers get minutes, the start outlives its --timeout, probes stay short.
	testing.expect(t, strings.contains(calls, fmt.tprintf("%v| /fake/podman save --format oci-archive", SANDBOX_APPLE_IMAGE_BUDGET)), calls)
	testing.expect(t, strings.contains(calls, fmt.tprintf("%v| /fake/container image load -i ", SANDBOX_APPLE_IMAGE_BUDGET)), calls)
	testing.expect(t, strings.contains(calls, fmt.tprintf("%v| /fake/container system start --disable-kernel-install --timeout 60", SANDBOX_APPLE_START_BUDGET)), calls)
	testing.expect(t, strings.contains(calls, fmt.tprintf("%v| /fake/container system status --format json", SANDBOX_APPLE_PROBE_TIMEOUT)), calls)
	testing.expect(t, SANDBOX_APPLE_START_BUDGET > 60 * time.Second && SANDBOX_APPLE_IMAGE_BUDGET >= 5 * time.Minute, "budgets")
	pins_path, _ := filepath.join({root, "sandbox-apple", SANDBOX_APPLE_PINS_FILE}, context.temp_allocator)
	pins, _ := os.read_entire_file(pins_path, context.temp_allocator)
	testing.expect_value(t, bridge_sandbox_apple_pin_lookup(string(pins), APL_LOCAL_REF), APL_LOCAL_INDEX)
	fi, st_err := os.stat(filepath.dir(pins_path), context.temp_allocator)
	testing.expect(t, st_err == nil && (transmute(u32)fi.mode & 0o077) == 0, "state dir is owner-only")

	// 3. Monitor: healthy, then the store holds a different digest while the
	// services keep answering: the tick turns unhealthy and stays unhealthy
	// (a passing service probe never restores health for a refused image).
	testing.expect(t, bridge_sandbox_apple_monitor_tick(APL_LOCAL_REF, cli), "tick while all is well")
	apl_fake.stored_digest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"
	testing.expect(t, !bridge_sandbox_apple_monitor_tick(APL_LOCAL_REF, cli), "pin mismatch refused")
	testing.expect(t, !sync.atomic_load(&sandbox_apple_healthy), "unhealthy")
	testing.expect(t, apl_fake.running, "services still answer")
	testing.expect(t, !bridge_sandbox_apple_monitor_tick(APL_LOCAL_REF, cli), "next tick: still refused")
	testing.expect(t, !sync.atomic_load(&sandbox_apple_healthy), "stays unhealthy")
	// Services stop, then come back: still the refused image, still unhealthy.
	apl_fake.running = false
	testing.expect(t, !bridge_sandbox_apple_monitor_tick(APL_LOCAL_REF, cli), "restarted services, image still refused")
	testing.expect(t, !sync.atomic_load(&sandbox_apple_healthy), "unhealthy after restart")

	// 3b. A local ref already in container's store but never pinned: the first
	// pin still comes from a fresh Podman export (export first, then replace).
	root = apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	apl_fake.running, apl_fake.have_image, apl_fake.stored_digest, apl_fake.version = true, true, APL_LOCAL_INDEX, version
	testing.expect(t, bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "pinned from podman")
	calls = apl_calls_joined()
	save_at, del_at, load_at := strings.index(calls, "podman save"), strings.index(calls, "image delete"), strings.index(calls, "image load")
	testing.expect(t, save_at >= 0 && del_at > save_at && load_at > del_at, calls)

	// 4. Version label mismatch: refused.
	root = apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	apl_fake.running, apl_fake.have_image, apl_fake.stored_digest, apl_fake.version = true, true, APL_LOCAL_INDEX, "0.0.1"
	testing.expect(t, !bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "version mismatch refused")

	// 5. Registry ref: pulled (no podman), must be stored under its own digest.
	root = apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	apl_fake.running, apl_fake.version = true, version
	apl_fake.stored_digest = APL_REGISTRY_DIGEST
	testing.expect(t, bridge_sandbox_apple_ensure_image(APL_REGISTRY_REF, cli), "registry ref healthy")
	calls = apl_calls_joined()
	testing.expect(t, strings.contains(calls, "image pull -- " + APL_REGISTRY_REF) && !strings.contains(calls, "podman"), calls)
	sync.atomic_store(&sandbox_apple_healthy, false)
	apl_fake.stored_digest = APL_LOCAL_INDEX
	testing.expect(t, !bridge_sandbox_apple_ensure_image(APL_REGISTRY_REF, cli), "registry ref under another digest refused")

	// 6. Unpinned refs are refused before any command runs.
	root = apl_fake_reset(t)
	bridge_config.local_endpoint_run_dir = root
	testing.expect(t, !bridge_sandbox_apple_ensure_image("localhost/ham-sandbox:latest", cli), "tag refused")
	testing.expect_value(t, len(apl_fake.calls), 0)
	_ = os.remove_all(root)
}

// Resolve is sticky: once chosen, later setting changes do not move the runtime.
@(test)
test_sandbox_runtime_resolve_sticky :: proc(t: ^testing.T) {
	bridge_sandbox_runtime_reset_for_tests()
	defer bridge_sandbox_runtime_reset_for_tests()
	old_env := os.get_env("HEIMDALL_SANDBOX_RUNTIME", context.temp_allocator)
	defer { _ = os.set_env("HEIMDALL_SANDBOX_RUNTIME", old_env) }
	// The setting: config value, env override, "" = auto.
	old_cfg := bridge_config.sandbox_runtime
	defer bridge_config.sandbox_runtime = old_cfg
	_ = os.unset_env("HEIMDALL_SANDBOX_RUNTIME")
	bridge_config.sandbox_runtime = ""
	testing.expect_value(t, bridge_sandbox_runtime_setting(), "auto")
	bridge_config.sandbox_runtime = " Apple "
	testing.expect_value(t, bridge_sandbox_runtime_setting(), "apple")
	_ = os.set_env("HEIMDALL_SANDBOX_RUNTIME", "podman")
	testing.expect_value(t, bridge_sandbox_runtime_setting(), "podman")
	rt, reason := bridge_sandbox_runtime_resolve()
	testing.expect_value(t, rt, Sandbox_Runtime.Podman)
	testing.expect_value(t, reason, "sandbox_runtime = podman")
	_ = os.set_env("HEIMDALL_SANDBOX_RUNTIME", "docker")
	rt2, _ := bridge_sandbox_runtime_resolve()
	testing.expect_value(t, rt2, Sandbox_Runtime.Podman)
	cur, _ := bridge_sandbox_runtime_current()
	testing.expect_value(t, cur, Sandbox_Runtime.Podman)
	testing.expect(t, strings.contains(sandbox_ready_detail(APL_LOCAL_REF), `"runtime":"podman"`), sandbox_ready_detail(APL_LOCAL_REF))
	bridge_sandbox_runtime_reset_for_tests()
	_ = os.set_env("HEIMDALL_SANDBOX_RUNTIME", "docker")
	rt3, why := bridge_sandbox_runtime_resolve()
	testing.expect_value(t, rt3, Sandbox_Runtime.None)
	testing.expect(t, why != "", "reason for none")
}

// Real Apple runtime on a Mac (opt-in: HEIMDALL_TEST_APPLE_REAL=1, with the S2
// image in the host Podman store or in container's store). Drives the real CLI:
// start the services if they are down, load the image if missing, pin it.
@(test)
test_sandbox_apple_real_runtime :: proc(t: ^testing.T) {
	sync.lock(&sandbox_apple_test_mu)
	defer sync.unlock(&sandbox_apple_test_mu)
	if os.get_env("HEIMDALL_TEST_APPLE_REAL", context.temp_allocator) != "1" do return
	old_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = old_root
	dir, _ := filepath.join({os.get_env("HOME", context.temp_allocator), ".cache", fmt.tprintf("apl-real-%d", os.get_pid())}, context.temp_allocator)
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	bridge_config.local_endpoint_run_dir = dir
	cli := bridge_sandbox_apple_container_path()
	testing.expect(t, cli != "", "container CLI found")
	testing.expect(t, bridge_sandbox_apple_version_ok(cli), "version >= 1.8")
	testing.expect(t, bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "healthy with the S2 image")
	pins_path, _ := filepath.join({dir, "sandbox-apple", SANDBOX_APPLE_PINS_FILE}, context.temp_allocator)
	pins, _ := os.read_entire_file(pins_path, context.temp_allocator)
	pinned := bridge_sandbox_apple_pin_lookup(string(pins), APL_LOCAL_REF)
	fmt.println("real runtime pin:", pinned)
	testing.expect(t, bridge_sandbox_apple_digest_valid(pinned), "pinned")
	testing.expect(t, bridge_sandbox_apple_ensure_image(APL_LOCAL_REF, cli), "second ensure matches the pin")
	sync.atomic_store(&sandbox_apple_healthy, false)
}
