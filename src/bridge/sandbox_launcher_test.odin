#+build !windows
package main

import "core:strings"
import "core:sync"
import "core:testing"

@(private = "file")
DIGEST_REF :: "ghcr.io/x/heimdall-sandbox:0.5.161@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
TEST_BOX_ARGV := []string{"claude", "--dangerously-skip-permissions"}

@(private = "file")
test_spec :: proc() -> Sandbox_Launch_Spec {
	return Sandbox_Launch_Spec{
		instance_id = "inst_box", image_ref = DIGEST_REF, run_dir = "/host/run/inst_box", shim_dir = "/host/run/inst_box.sandbox-bin",
		provider_argv = TEST_BOX_ARGV,
	}
}

// Spec §5.8 + S1: the exact hardening flags, fixed box paths, channel on fd 3.
@(test)
test_sandbox_podman_args_match_spec :: proc(t: ^testing.T) {
	args := bridge_sandbox_podman_run_args(test_spec(), context.temp_allocator)
	joined := strings.join(args, " ", context.temp_allocator)
	wants := []string{
		"run -it --rm --init", "--name heimdall-inst_box", "--network none", "--cap-drop=all",
		"--security-opt no-new-privileges", "--read-only", "--userns=keep-id:uid=1001,gid=1001",
		"--cpus 2", "--memory 4g --memory-swap 4g", "--pids-limit 512",
		"--tmpfs /home/box:rw,size=256m,mode=1777", "--tmpfs /tmp:rw,size=512m,mode=1777",
		"--tmpfs /run/heimdall:rw,size=1m,mode=1777", "--tmpfs /work:rw,size=2g,mode=1777",
		"-v /host/run/inst_box:/agent/run:ro,Z", "-v /host/run/inst_box.sandbox-bin:/agent/run/bin:ro,Z",
		"--preserve-fds 1", "-e HOME=/home/box", "-e HEIMDALL_BRIDGE_ENDPOINT=unix:/run/heimdall/agent.sock",
		"-e HEIMDALL_AGENT_INSTANCE_ID=inst_box", "-w /agent/run", "--entrypoint /bin/sh",
	}
	for want in wants do testing.expectf(t, strings.contains(joined, want), "missing %q in: %s", want, joined)
	for never in ([]string{"--privileged", "/var/run/docker.sock", "podman.sock", ".ssh", "--network host", "--network=host", "-v /home", "SYS_ADMIN"}) {
		testing.expectf(t, !strings.contains(joined, never), "must never contain %q", never)
	}
	// Order: the image ref, then the fixed start script, then the provider argv.
	img := -1
	for a, i in args do if a == DIGEST_REF do img = i
	if !testing.expect(t, img > 0 && img + 4 < len(args), "image ref present") do return
	testing.expect_value(t, args[img + 1], "-c")
	testing.expect_value(t, args[img + 2], SANDBOX_BOX_START_SCRIPT)
	testing.expect_value(t, args[img + 3], "sh")
	testing.expect_value(t, args[img + 4], "claude")
	testing.expect_value(t, args[len(args) - 1], "--dangerously-skip-permissions")
	testing.expect(t, strings.contains(joined, `"hasCompletedOnboarding":true`), "non-secret CLI seed passed (S1 check 4)")
}

@(test)
test_sandbox_wrapped_argv_runs_the_host_wrapper :: proc(t: ^testing.T) {
	argv := bridge_sandbox_wrapped_argv(test_spec(), "/opt/ham/ham-ctl", "/state/sandbox-logs", context.temp_allocator)
	testing.expect(t, len(argv) > 10, "argv")
	testing.expect_value(t, argv[0], "/opt/ham/ham-ctl")
	joined := strings.join(argv, " ", context.temp_allocator)
	testing.expect(t, strings.has_prefix(joined, "/opt/ham/ham-ctl sandbox launch --instance inst_box --log-dir /state/sandbox-logs --wall-clock 28800 -- podman run -it"), joined)
}

// A registered launch wraps the spawn; the box runs the CLI by name, never a host path.
@(test)
test_sandbox_spawn_argv_only_for_registered_launches :: proc(t: ^testing.T) {
	_, none := bridge_sandbox_spawn_argv("inst_unregistered", []string{"/usr/local/bin/claude"}, context.temp_allocator)
	testing.expect(t, !none, "no registration, no wrapping")
	bridge_sandbox_register_launch({instance_id = "inst_reg", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/r.sandbox-bin"})
	argv, wrapped := bridge_sandbox_spawn_argv("inst_reg", []string{"/Users/me/.local/bin/claude", "--model", "opus"}, context.temp_allocator)
	testing.expect(t, wrapped, "wrapped")
	joined := strings.join(argv, " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "sh claude --model opus"), joined)
	testing.expect(t, !strings.contains(joined, "/Users/me/.local/bin/claude"), "no host path inside the box")
}

// Fail closed: with no verified launcher nothing is prepared, and an attach with
// no pending launch is not adopted.
@(test)
test_sandbox_fail_closed_without_launcher_or_pending_launch :: proc(t: ^testing.T) {
	saved := sync.atomic_load(&bridge_sandbox_launcher_available)
	defer sync.atomic_store(&bridge_sandbox_launcher_available, saved)
	sync.atomic_store(&bridge_sandbox_launcher_available, false)
	testing.expect(t, !bridge_sandbox_prepare_launch("inst_x", `{"chain_id":"c"}`, "hlat_x", "/tmp/run_x"), "no launcher: refused")
	testing.expect(t, !bridge_sandbox_attach(0, Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_nobody", token_hash = "h"}), "no pending launch: not adopted")
	bridge_sandbox_register_launch({instance_id = "inst_tok", token_hash = "right", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	testing.expect(t, !bridge_sandbox_attach(0, Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_tok", token_hash = "wrong"}), "another launch's key: not adopted")
}
