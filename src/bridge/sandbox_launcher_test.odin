#+build !windows
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"

DIGEST_REF :: "ghcr.io/x/heimdall-sandbox:0.5.161@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
TEST_BOX_ARGV := []string{"claude", "--dangerously-skip-permissions"}

@(private = "file")
test_spec :: proc() -> Sandbox_Launch_Spec {
	return Sandbox_Launch_Spec{
		instance_id = "inst_box", bridge_id = "brg_test", image_ref = DIGEST_REF, run_dir = "/host/run/inst_box", shim_dir = "/host/run/inst_box.sandbox-bin",
		seed_path = ".claude.json", seed_content = contracts.CLAUDE_SANDBOX_SEED, provider_argv = TEST_BOX_ARGV,
	}
}

// The launch registry, the launcher flag and the remover are process globals:
// the tests that touch them run one at a time.
registry_test_mu: sync.Mutex

// Spec §5.8 + S1: the exact hardening flags, fixed box paths, channel on fd 3.
@(test)
test_sandbox_podman_args_match_spec :: proc(t: ^testing.T) {
	args := bridge_sandbox_podman_run_args(test_spec(), context.temp_allocator)
	joined := strings.join(args, " ", context.temp_allocator)
	wants := []string{
		"run -it --init --replace", "--name heimdall-inst_box", "--label org.heimdall.sandbox.bridge=brg_test",
		"--label org.heimdall.sandbox.instance=inst_box", "--log-driver k8s-file --log-opt max-size=10mb",
		"--network none", "--cap-drop=all", "--security-opt no-new-privileges", "--read-only", "--userns=keep-id:uid=1001,gid=1001",
		"--cpus 2", "--memory 4g --memory-swap 4g", "--pids-limit 512",
		"--tmpfs /home/box:rw,size=256m,mode=1777", "--tmpfs /tmp:rw,size=256m,mode=1777",
		"--tmpfs /run/heimdall:rw,size=1m,mode=1777", "--tmpfs /work:rw,size=1g,mode=0755,U",
		"-v /host/run/inst_box:/agent/run:ro,Z", "-v /host/run/inst_box.sandbox-bin:/agent/run/bin:ro,Z",
		"--preserve-fds 1", "-e HOME=/home/box", "-e HEIMDALL_BRIDGE_ENDPOINT=unix:/run/heimdall/agent.sock",
		"-e HEIMDALL_AGENT_INSTANCE_ID=inst_box", "-e HEIMDALL_SEED_PATH=.claude.json", "-w /agent/run", "--entrypoint /bin/sh",
	}
	for want in wants do testing.expectf(t, strings.contains(joined, want), "missing %q in: %s", want, joined)
	for never in ([]string{"--rm", "--privileged", "/var/run/docker.sock", "podman.sock", ".ssh", "--network host", "--network=host", "-v /home", "SYS_ADMIN"}) {
		testing.expectf(t, !strings.contains(joined, never), "must never contain %q", never)
	}
	// Deliberately absent until M1.4 (box clone + bundle ingest): /out,
	// /host-objects and the /work volume. Only the run dir and shim are mounted.
	mounts := 0
	for a, i in args do if a == "-v" { mounts += 1; testing.expect(t, i + 1 < len(args) && !strings.contains(args[i + 1], ":/out") && !strings.contains(args[i + 1], "host-objects"), "no M1.4 mounts yet") }
	testing.expect_value(t, mounts, 2)
	// Order: "--", the image ref, the fixed start script, then the provider argv.
	img := -1
	for a, i in args do if a == DIGEST_REF do img = i
	if !testing.expect(t, img > 1 && img + 4 < len(args), "image ref present") do return
	testing.expect_value(t, args[img - 1], "--")
	testing.expect_value(t, args[img + 1], "-c")
	testing.expect_value(t, args[img + 2], SANDBOX_BOX_START_SCRIPT)
	testing.expect_value(t, args[img + 3], "sh")
	testing.expect_value(t, args[img + 4], "claude")
	testing.expect_value(t, args[len(args) - 1], "--dangerously-skip-permissions")
	testing.expect(t, strings.contains(joined, `"hasCompletedOnboarding":true`), "non-secret CLI seed passed (S1 check 4)")
	// No seed for a provider without one; an unsafe seed path is never passed.
	bad := test_spec()
	bad.seed_path = "../.ssh/x"
	bad_joined := strings.join(bridge_sandbox_podman_run_args(bad, context.temp_allocator), " ", context.temp_allocator)
	testing.expect(t, !strings.contains(bad_joined, "-e HEIMDALL_SEED"), "unsafe seed path dropped")
}

// The start script refuses to run the CLI without a channel and closes fd 3 for it.
@(test)
test_sandbox_start_script_fails_closed_and_hides_the_channel :: proc(t: ^testing.T) {
	testing.expect(t, strings.contains(SANDBOX_BOX_START_SCRIPT, `if [ ! -S /run/heimdall/agent.sock ]; then`), "checks the forwarder socket")
	testing.expect(t, strings.contains(SANDBOX_BOX_START_SCRIPT, "exit 70"), "exits when the channel is missing")
	testing.expect(t, strings.has_suffix(SANDBOX_BOX_START_SCRIPT, `exec "$@" 3<&-`), "the CLI runs without fd 3")
	testing.expect(t, !strings.contains(SANDBOX_BOX_START_SCRIPT, "claude"), "no provider-specific text in the script")
}

@(test)
test_sandbox_wrapped_argv_runs_the_host_wrapper :: proc(t: ^testing.T) {
	argv := bridge_sandbox_wrapped_argv(test_spec(), "/opt/ham/ham-ctl", "/state/sandbox-logs", context.temp_allocator)
	testing.expect(t, len(argv) > 10, "argv")
	testing.expect_value(t, argv[0], "/opt/ham/ham-ctl")
	joined := strings.join(argv, " ", context.temp_allocator)
	testing.expect(t, strings.has_prefix(joined, "/opt/ham/ham-ctl sandbox launch --instance inst_box --container heimdall-inst_box --log-dir /state/sandbox-logs --wall-clock 28800 -- podman run -it"), joined)
}

// Host paths in the provider argv: the run dir maps to /agent/run; any other
// absolute or home path refuses the launch.
@(test)
test_sandbox_box_argv_maps_run_dir_and_refuses_host_paths :: proc(t: ^testing.T) {
	out, ok := bridge_sandbox_box_argv({"/Users/me/.local/bin/claude", "--model", "opus", "--settings", "/host/run/i/settings.json", "--mcp-config=/host/run/i/mcp.json", "/host/run/i"}, "/host/run/i/", context.temp_allocator)
	testing.expect(t, ok, "mapped")
	testing.expect_value(t, strings.join(out, " ", context.temp_allocator), "claude --model opus --settings /agent/run/settings.json --mcp-config=/agent/run/mcp.json /agent/run")
	for host in ([]string{"/etc/passwd", "--config=/home/me/.claude", "~/.ssh/id_ed25519", "/host/run/iX/other"}) {
		_, refused := bridge_sandbox_box_argv({"claude", host}, "/host/run/i", context.temp_allocator)
		testing.expectf(t, !refused, "host path %q refused", host)
	}
	_, empty := bridge_sandbox_box_argv({}, "/r", context.temp_allocator)
	testing.expect(t, !empty, "empty argv refused")
}

// A registered launch wraps the spawn; unregistered runs as usual; a launch that
// cannot be wrapped (host path, already attached) is refused, never run on the host.
@(test)
test_sandbox_spawn_argv_outcomes :: proc(t: ^testing.T) {
	// Emits launch_failed: serialised with the tests that count events.
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	// The Linux path (sandbox_vm_test.odin covers the macOS one).
	saved_vm := sandbox_launch_in_vm
	defer sandbox_launch_in_vm = saved_vm
	sandbox_launch_in_vm = false
	_, none := bridge_sandbox_spawn_argv("inst_unregistered", []string{"/usr/local/bin/claude"}, allocator = context.temp_allocator)
	testing.expect_value(t, none, Sandbox_Spawn_Outcome.Host)
	d, _ := contracts.provider_descriptor("claude")
	bridge_sandbox_register_launch({instance_id = "inst_reg", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/r.sandbox-bin"}, bridge_sandbox_boundary_new(d.sandbox_model))
	defer bridge_sandbox_forget_launch("inst_reg")
	// No model credential in the launch env (and none in the bridge env): refused.
	if os.get_env("ANTHROPIC_API_KEY", context.temp_allocator) == "" {
		_, no_cred := bridge_sandbox_spawn_argv("inst_reg", []string{"claude"}, allocator = context.temp_allocator)
		testing.expect_value(t, no_cred, Sandbox_Spawn_Outcome.Refused)
	}
	env := []string{"ANTHROPIC_API_KEY=sk-ant-api03-REAL-SECRET-FOR-TEST"}
	argv, wrapped := bridge_sandbox_spawn_argv("inst_reg", []string{"/Users/me/.local/bin/claude", "--model", "opus"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, wrapped, Sandbox_Spawn_Outcome.Wrapped)
	joined := strings.join(argv, " ", context.temp_allocator)
	// The box env carries the endpoint and a placeholder, never the real key.
	testing.expect(t, !strings.contains(joined, "REAL-SECRET"), "the real credential never reaches the box argv")
	testing.expect(t, strings.contains(joined, "-e ANTHROPIC_BASE_URL=http://127.0.0.1:8080"), joined)
	testing.expect(t, strings.contains(joined, "-e ANTHROPIC_AUTH_TOKEN=" + contracts.SANDBOX_MODEL_PLACEHOLDER), joined)
	testing.expect(t, strings.contains(joined, "-e HTTPS_PROXY=http://127.0.0.1:3128"), joined)
	// The CLI's own background calls would each raise a boundary_access card (M1.8b).
	testing.expect(t, strings.contains(joined, "-e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"), joined)
	testing.expect(t, strings.contains(joined, "sh claude --model opus"), joined)
	testing.expect(t, !strings.contains(joined, "/Users/me/.local/bin/claude"), "no host path inside the box")
	_, host_path := bridge_sandbox_spawn_argv("inst_reg", []string{"claude", "--settings", "/etc/claude.json"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, host_path, Sandbox_Spawn_Outcome.Refused)
	_, claimed := bridge_sandbox_claim_attach("inst_reg", "h")
	testing.expect(t, claimed, "attached")
	_, again := bridge_sandbox_spawn_argv("inst_reg", []string{"claude"}, env, allocator = context.temp_allocator)
	testing.expect_value(t, again, Sandbox_Spawn_Outcome.Refused)
}

// Fail closed: with no verified launcher nothing is prepared, and an attach with
// no launch or another launch's key is not adopted.
@(test)
test_sandbox_fail_closed_without_launcher_or_launch :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := sync.atomic_load(&bridge_sandbox_launcher_available)
	defer sync.atomic_store(&bridge_sandbox_launcher_available, saved)
	sync.atomic_store(&bridge_sandbox_launcher_available, false)
	testing.expect(t, !bridge_sandbox_prepare_launch("inst_x", `{"chain_id":"c"}`, "hlat_x", "/tmp/run_x", "claude"), "no launcher: refused")
	testing.expect(t, !bridge_sandbox_attach(0, Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_nobody", token_hash = "h"}), "no launch: not adopted")
	bridge_sandbox_register_launch({instance_id = "inst_tok", token_hash = "right", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_forget_launch("inst_tok")
	testing.expect(t, !bridge_sandbox_attach(0, Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_tok", token_hash = "wrong"}), "another launch's key: not adopted")
}

// The review blocker: a stale launch must never attach a later launch, attach is
// one-shot, and a host-mode launch or stop drops the registration.
@(test)
test_sandbox_attach_is_one_shot_and_never_stale :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	// Launch 1 registered; the instance relaunches with a new token (prepare
	// replaces the entry): launch 1's key no longer attaches.
	bridge_sandbox_register_launch({instance_id = "inst_stale", token_hash = "key1", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	bridge_sandbox_register_launch({instance_id = "inst_stale", token_hash = "key2", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	_, old_key := bridge_sandbox_claim_attach("inst_stale", "key1")
	testing.expect(t, !old_key, "superseded launch key refused")
	_, first := bridge_sandbox_claim_attach("inst_stale", "key2")
	testing.expect(t, first, "current launch attaches")
	_, second := bridge_sandbox_claim_attach("inst_stale", "key2")
	testing.expect(t, !second, "second attach refused (one-shot)")
	testing.expect(t, bridge_sandbox_launch_active("inst_stale"), "attached launch stays active for bootstrap")
	// Host-mode relaunch (hub_runtime_client) forgets it: nothing wraps or attaches.
	bridge_sandbox_forget_launch("inst_stale")
	testing.expect(t, !bridge_sandbox_launch_active("inst_stale"), "forgotten")
	_, spawn := bridge_sandbox_spawn_argv("inst_stale", []string{"claude"}, allocator = context.temp_allocator)
	testing.expect_value(t, spawn, Sandbox_Spawn_Outcome.Host)
	_, after := bridge_sandbox_claim_attach("inst_stale", "key2")
	testing.expect(t, !after, "no attach after forget")
}

// A failed attach is Refused before anything is written: the wrapper never reads
// ok, and wrapper_endpoint closes the connection instead of serving it.
@(test)
test_sandbox_try_attach_refuses_without_reply :: proc(t: ^testing.T) {
	a, b, ok := local_socket.pair()
	if !testing.expect(t, ok, "socket pair") do return
	defer local_socket.close(a)
	defer local_socket.close(b)
	line := `{"v":1,"id":"sandbox-attach","method":"agent.sandbox.attach","params":{}}`
	testing.expect_value(t, bridge_sandbox_try_attach(line, nil, a), Sandbox_Attach_Outcome.Refused)
	tcp := Caller_Conn{transport = .TCP}
	testing.expect_value(t, bridge_sandbox_try_attach(line, &tcp, a), Sandbox_Attach_Outcome.Refused)
	testing.expect_value(t, bridge_sandbox_try_attach(`{"v":1,"id":"1","method":"agent.vault.status"}`, nil, a), Sandbox_Attach_Outcome.Not_Attach)
	local_socket.set_recv_timeout(b, 100 * time.Millisecond)
	buf: [64]byte
	testing.expect(t, local_socket.recv(b, buf[:]) <= 0, "no reply was sent on a refused attach")
}

@(private = "file")
reaped: [dynamic]string

@(private = "file")
with_fake_reaper :: proc() -> (saved: proc(instance_id: string)) {
	saved = sandbox_container_reaper
	for r in reaped do delete(r)
	clear(&reaped)
	sandbox_container_reaper = proc(id: string) { append(&reaped, strings.clone(id)) }
	return
}

@(private = "file")
restore_reaper :: proc(saved: proc(instance_id: string)) {
	sandbox_container_reaper = saved
	for r in reaped do delete(r)
	delete(reaped)
	reaped = nil
}

// Stop reaps a sandboxed instance's box (registry OR persisted marker) whether or
// not detection has succeeded; a host-mode stop does nothing.
@(test)
test_sandbox_on_stop_reaps_sandboxed_instances_only :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := with_fake_reaper()
	defer restore_reaper(saved)
	saved_avail := sync.atomic_load(&bridge_sandbox_launcher_available)
	defer sync.atomic_store(&bridge_sandbox_launcher_available, saved_avail)
	sync.atomic_store(&bridge_sandbox_launcher_available, false) // e.g. right after a bridge restart
	saved_root := bridge_config.local_endpoint_run_dir
	defer bridge_config.local_endpoint_run_dir = saved_root
	root := fmt.tprintf("/tmp/ham-sbx-stop-%d", time.tick_now()._nsec)
	defer os.remove_all(root)
	bridge_config.local_endpoint_run_dir = root

	bridge_sandbox_register_launch({instance_id = "inst_live", token_hash = "k", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	bridge_sandbox_on_stop("inst_live")
	testing.expect(t, !bridge_sandbox_launch_active("inst_live"), "launch dropped")
	bridge_sandbox_on_stop("inst_host") // never sandboxed
	// After a restart the registry is empty; the marker written at prepare remains.
	marker := fmt.tprintf("%s/sandbox-launches/inst_restarted", root)
	_ = os.make_directory_all(fmt.tprintf("%s/sandbox-launches", root))
	_ = os.write_entire_file(marker, "")
	bridge_sandbox_on_stop("inst_restarted")
	testing.expect(t, !os.exists(marker), "marker removed after the reap")
	testing.expect_value(t, strings.join(reaped[:], ",", context.temp_allocator), "inst_live,inst_restarted")
}

// The agent-stop path reaps the box BEFORE the PTY close (which kills the wrapper
// 750 ms after SIGTERM), so the record and output are written while it lives.
@(test)
test_sandbox_stop_path_reaps_before_pty_close :: proc(t: ^testing.T) {
	@(static) order: [dynamic]string
	defer { delete(order); order = nil }
	ops := Bridge_Stop_Ops{
		roster = proc(_: string) -> Pty_Host_Reply {
			agents := make([]Pty_Host_Agent_Info, 1)
			agents[0] = {instance_id = strings.clone("inst_stop_order"), alive = true}
			return Pty_Host_Reply{kind = .Agent_List, agents = agents}
		},
		close = proc(_, _: string) -> bool { append(&order, "close"); return true },
		sandbox_stop = proc(id: string) { append(&order, "reap") },
	}
	_ = bridge_runtime_stop_agent_process_with("inst_stop_order", false, false, ops)
	testing.expect_value(t, len(order), 2)
	if len(order) == 2 {
		testing.expect_value(t, order[0], "reap")
		testing.expect_value(t, order[1], "close")
	}
}

// At bridge start every box labelled with this bridge is reaped (its channel died
// with the old process) and its marker cleared; the listing is bridge-scoped.
@(test)
test_sandbox_reap_orphans_at_start :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := with_fake_reaper()
	defer restore_reaper(saved)
	saved_lister := sandbox_orphan_lister
	defer sandbox_orphan_lister = saved_lister
	@(static) asked: string
	sandbox_orphan_lister = proc(bridge_id: string) -> ([]string, bool) {
		asked = bridge_id
		@(static) ids := [2]string{"inst_a", "inst_b"}
		return ids[:], true
	}
	// Leftover boxes are checkpointed from their persisted seed record first (R3).
	saved_cp := sandbox_orphan_checkpointer
	defer sandbox_orphan_checkpointer = saved_cp
	saved_root := sandbox_vcs_root_override
	defer sandbox_vcs_root_override = saved_root
	sandbox_vcs_root_override = fmt.tprintf("/tmp/sbx-reap-ckpt-%d", os.get_pid())
	defer os.remove_all(sandbox_vcs_root_override)
	sandbox_vcs_persist("inst_a", Sandbox_Vcs_State{task_id = "task_a", repo = "/repo", start = "s"})
	sandbox_vcs_persist("inst_b", Sandbox_Vcs_State{task_id = "task_b", review = true})
	@(static) checkpointed: [dynamic]string
	clear(&checkpointed)
	sandbox_orphan_checkpointer = proc(id: string, st: Sandbox_Vcs_State) { append(&checkpointed, strings.concatenate({id, ":", st.task_id})) }
	saved_ender := sandbox_orphan_session_ender
	defer sandbox_orphan_session_ender = saved_ender
	@(static) ended: [dynamic]string
	clear(&ended)
	sandbox_orphan_session_ender = proc(id: string) { append(&ended, id) }
	bridge_sandbox_reap_orphans("brg_me")
	testing.expect_value(t, strings.join(checkpointed[:], ",", context.temp_allocator), "inst_a:task_a") // a review box never exports
	_, left := sandbox_vcs_load_persisted("inst_a")
	testing.expect(t, !left, "the seed record is dropped with the box")
	for c in checkpointed do delete(c)
	delete(checkpointed)
	checkpointed = nil
	testing.expect_value(t, asked, "brg_me")
	testing.expect_value(t, strings.join(reaped[:], ",", context.temp_allocator), "inst_a,inst_b")
	// Each reaped box's agent session is ended so the hub sees the exit (R2).
	testing.expect_value(t, strings.join(ended[:], ",", context.temp_allocator), "inst_a,inst_b")
	delete(ended)
	ended = nil
	clear(&reaped)
	bridge_sandbox_reap_orphans("") // no bridge id: never lists or reaps another bridge's boxes
	testing.expect_value(t, len(reaped), 0)
	ids := bridge_sandbox_instances_from_names("heimdall-inst_a\nsomeone-else\n\nheimdall-\nheimdall-inst_b\n")
	testing.expect_value(t, strings.join(ids, ",", context.temp_allocator), "inst_a,inst_b")
}

// Box operations lock per instance: the same instance waits, another instance
// on a different stripe does not.
@(test)
test_sandbox_box_ops_lock_is_per_instance :: proc(t: ^testing.T) {
	a := sandbox_box_ops_lock("inst_lock_a")
	again := sandbox_box_ops_lock_peek("inst_lock_a")
	testing.expect(t, again == a && !sync.mutex_try_lock(again), "the same instance waits")
	other := ""
	for i in 0..<256 {
		id := fmt.tprintf("inst_lock_%d", i)
		if sandbox_box_ops_lock_peek(id) != a { other = id; break }
	}
	testing.expect(t, other != "", "another stripe exists")
	b := sandbox_box_ops_lock_peek(other)
	testing.expect(t, sync.mutex_try_lock(b), "another instance does not wait")
	sync.mutex_unlock(b)
	sync.mutex_unlock(a)
}

// A failed box listing (podman error, the VM still starting) is not "no boxes":
// it is retried, and when it keeps failing every seed record survives and
// nothing is reaped, so a still-running box keeps its unsaved work for the
// next start. A listing that recovers on a retry proceeds normally.
@(test)
test_sandbox_reap_orphans_listing_failure_keeps_records :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved := with_fake_reaper()
	defer restore_reaper(saved)
	saved_lister := sandbox_orphan_lister
	defer sandbox_orphan_lister = saved_lister
	saved_wait := sandbox_orphan_list_wait
	defer sandbox_orphan_list_wait = saved_wait
	@(static) waits: int
	waits = 0
	sandbox_orphan_list_wait = proc(ms: int) { waits += 1 }
	saved_cp := sandbox_orphan_checkpointer
	defer sandbox_orphan_checkpointer = saved_cp
	@(static) checkpoints: int
	checkpoints = 0
	sandbox_orphan_checkpointer = proc(id: string, st: Sandbox_Vcs_State) { checkpoints += 1 }
	saved_ender := sandbox_orphan_session_ender
	defer sandbox_orphan_session_ender = saved_ender
	sandbox_orphan_session_ender = proc(id: string) {}
	saved_root := sandbox_vcs_root_override
	defer sandbox_vcs_root_override = saved_root
	sandbox_vcs_root_override = fmt.tprintf("/tmp/sbx-reap-listfail-%d", os.get_pid())
	defer os.remove_all(sandbox_vcs_root_override)
	sandbox_vcs_persist("inst_live", Sandbox_Vcs_State{task_id = "task_l", repo = "/repo", start = "s"})
	sandbox_vcs_persist("inst_gone", Sandbox_Vcs_State{task_id = "task_g", repo = "/repo", start = "s"})

	@(static) calls: int
	calls = 0
	sandbox_orphan_lister = proc(bridge_id: string) -> ([]string, bool) { calls += 1; return nil, false }
	bridge_sandbox_reap_orphans("brg_me")
	testing.expect_value(t, calls, SANDBOX_ORPHAN_LIST_TRIES)
	testing.expect_value(t, waits, SANDBOX_ORPHAN_LIST_TRIES - 1)
	_, live_kept := sandbox_vcs_load_persisted("inst_live")
	_, gone_kept := sandbox_vcs_load_persisted("inst_gone")
	testing.expect(t, live_kept && gone_kept, "a failed listing keeps every seed record")
	testing.expect_value(t, len(reaped), 0)
	testing.expect_value(t, checkpoints, 0)

	// The listing recovers on its second try: the live box is checkpointed and
	// reaped, and the record of the box that is gone is dropped.
	calls = 0
	sandbox_orphan_lister = proc(bridge_id: string) -> ([]string, bool) {
		calls += 1
		if calls == 1 do return nil, false
		@(static) ids := [1]string{"inst_live"}
		return ids[:], true
	}
	bridge_sandbox_reap_orphans("brg_me")
	testing.expect_value(t, calls, 2)
	testing.expect_value(t, checkpoints, 1)
	testing.expect_value(t, strings.join(reaped[:], ",", context.temp_allocator), "inst_live")
	_, live_left := sandbox_vcs_load_persisted("inst_live")
	_, gone_left := sandbox_vcs_load_persisted("inst_gone")
	testing.expect(t, !live_left && !gone_left, "records dropped once the listing is known")
	clear(&reaped)
}

// Detection with a fake runtime: rootless + pinned image + matching label only.
@(test)
test_sandbox_detect_run_with_fake_runtime :: proc(t: ^testing.T) {
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	@(static) rootless: string
	@(static) label: string
	@(static) have_image: bool
	@(static) pulls: int
	saved := sandbox_detect_runner
	defer sandbox_detect_runner = saved
	sandbox_detect_runner = proc(args: []string) -> (string, bool) {
		cmd := strings.join(args, " ", context.temp_allocator)
		switch {
		case strings.has_prefix(cmd, "podman info"): return strings.clone(rootless), true
		case strings.has_prefix(cmd, "podman pull"): pulls += 1; have_image = true; return strings.clone(""), true
		case strings.has_prefix(cmd, "podman image inspect"):
			if !strings.has_suffix(cmd, "-- " + DIGEST_REF_FOR_DETECT) do return strings.clone(""), false
			if !have_image do return strings.clone(""), false
			return strings.clone(label), true
		}
		return strings.clone(""), false
	}
	version := fmt.tprintf("%s\n", contracts.APP_VERSION)
	rootless, label, have_image, pulls = "false\n", version, true, 0
	testing.expect(t, !bridge_sandbox_detect_run(DIGEST_REF_FOR_DETECT), "rootful podman refused")
	rootless, label = "true\n", "0.0.1\n"
	testing.expect(t, !bridge_sandbox_detect_run(DIGEST_REF_FOR_DETECT), "version label mismatch refused")
	testing.expect(t, !bridge_sandbox_detect_run("ghcr.io/x/heimdall-sandbox:latest"), "tag-only ref refused")
	rootless, label, have_image = "true\n", version, false
	testing.expect(t, bridge_sandbox_detect_run(DIGEST_REF_FOR_DETECT), "pulled, matching label: available")
	testing.expect_value(t, pulls, 1)
}

@(private = "file")
DIGEST_REF_FOR_DETECT :: "ghcr.io/x/heimdall-sandbox:1@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// Retention: files older than 14 days go; then the oldest until under the cap.
@(test)
test_sandbox_prune_logs_age_and_size :: proc(t: ^testing.T) {
	dir := fmt.tprintf("%s/ham-sbx-prune-%d", os.get_env("TMPDIR", context.temp_allocator) if os.get_env("TMPDIR", context.temp_allocator) != "" else "/tmp", time.to_unix_nanoseconds(time.now()))
	testing.expect(t, os.make_directory_all(dir) == nil, "dir")
	defer os.remove_all(dir)
	now := time.now()
	write :: proc(dir, name: string, size: int, mtime: time.Time) {
		p, _ := filepath.join({dir, name}, context.temp_allocator)
		data := make([]byte, size, context.temp_allocator)
		_ = os.write_entire_file(p, data)
		_ = os.change_times(p, mtime, mtime)
	}
	write(dir, "ancient.log", 10, time.time_add(now, -15 * 24 * time.Hour))
	write(dir, "old.log", 400, time.time_add(now, -3 * time.Hour))
	write(dir, "mid.log", 400, time.time_add(now, -2 * time.Hour))
	write(dir, "new.log", 400, time.time_add(now, -1 * time.Hour))
	bridge_sandbox_prune_logs(dir, now, max_bytes = 900)
	exists :: proc(dir, name: string) -> bool { p, _ := filepath.join({dir, name}, context.temp_allocator); return os.exists(p) }
	testing.expect(t, !exists(dir, "ancient.log"), "past retention removed")
	testing.expect(t, !exists(dir, "old.log"), "oldest removed to meet the size cap")
	testing.expect(t, exists(dir, "mid.log") && exists(dir, "new.log"), "newest kept")
}

// C8: a sandboxed run dir carries only agent, project and role memories.
@(test)
test_sandbox_memory_keeps_only_box_scoped_entries :: proc(t: ^testing.T) {
	entries := []contracts.Bootstrap_Memory_Entry{
		{id = "m_global", title = "VPS deploy", body = "ssh vps 66.0.0.1"},
		{id = "m_bridge", title = "this mac", bridge = true},
		{id = "m_agent", title = "agent habit", agent = true},
		{id = "m_project", title = "project fact", project = true},
		{id = "m_role", title = "role guidance", template = true},
	}
	kept := bridge_bootstrap_memory_box_scoped(entries)
	ids := make([dynamic]string, context.temp_allocator)
	for e in kept do append(&ids, e.id)
	testing.expect_value(t, strings.join(ids[:], ",", context.temp_allocator), "m_agent,m_project,m_role")
	// Legacy whole-file MEMORY.md cannot be filtered: the box gets the empty file.
	content, ok := bridge_bootstrap_memory_content(`{"hash":"h"}`, strings.clone("# Applicable Memories\n\nVPS at 66.0.0.1"), sandboxed = true)
	defer delete(content)
	testing.expect(t, ok, "rendered")
	testing.expect_value(t, content, BOOTSTRAP_MEMORY_EMPTY)
}

// scripts/sandbox/launcher-args.json is the launcher's exact podman argv with
// placeholders; the real-runtime smoke test (scripts/sandbox/smoke-onboarding.py)
// runs it, so it must never drift from bridge_sandbox_podman_run_args.
@(private = "file")
LAUNCHER_ARGS_GOLDEN :: #load("../../scripts/sandbox/launcher-args.json", string)

@(test)
test_sandbox_launcher_args_golden_matches :: proc(t: ^testing.T) {
	d, _ := contracts.provider_descriptor("claude")
	// A project with no .ninjy/sandbox.json: the default tool profile's masks.
	b := bridge_sandbox_boundary_new(d.sandbox_model)
	defer bridge_sandbox_boundary_release(b)
	spec := Sandbox_Launch_Spec{
		instance_id = "@INSTANCE@", bridge_id = "@BRIDGE@", image_ref = "@IMAGE@", run_dir = "@RUN_DIR@", shim_dir = "@SHIM_DIR@",
		seed_path = d.sandbox_seed.path, seed_content = d.sandbox_seed.content, provider_argv = TEST_BOX_ARGV,
		box_env = bridge_sandbox_box_env(d.sandbox_model, .Api_Key, context.temp_allocator),
		masked_paths = sandbox_test_masks(b),
	}
	args := bridge_sandbox_podman_run_args(spec, context.temp_allocator)
	golden: []string
	uerr := json.unmarshal_string(LAUNCHER_ARGS_GOLDEN, &golden, allocator = context.temp_allocator)
	same := uerr == nil && len(golden) == len(args)
	if same do for a, i in args do if golden[i] != a { same = false; break }
	if !same {
		got, _ := json.marshal(args, {pretty = true}, context.temp_allocator)
		testing.expectf(t, false, "scripts/sandbox/launcher-args.json is stale; replace it with:\n%s", string(got))
	}
}

// A box reaped after a bridge restart takes its agent with it: the instance the
// start-up reconcile may have kept "running" is published as stopped, so the
// hub parks its lease and its recovery relaunches it (R2).
@(test)
test_sandbox_reaped_instance_is_reported_exited :: proc(t: ^testing.T) {
	now := bridge_runtime_now_ms()
	add :: proc(id: string, now: i64, stopping: bool) {
		sync.mutex_lock(&bridge_runtime_mutex)
		defer sync.mutex_unlock(&bridge_runtime_mutex)
		if bridge_runtime_instances == nil do bridge_runtime_instances = make([dynamic]Bridge_Runtime_Instance, runtime.heap_allocator())
		h := runtime.heap_allocator()
		append(&bridge_runtime_instances, Bridge_Runtime_Instance{
			agent_instance_id = strings.clone(id, h), state_seq = 1,
			runtime_status = strings.clone("running", h), activity_status = strings.clone("idle", h),
			activity_source = strings.clone("", h), activity_updated_unix_ms = now,
			last_seen_unix_ms = now, start_success_seen = true, pty_process_alive = true,
			stopped_intent_unix_ms = now if stopping else 0,
		})
	}
	remove :: proc(id: string) {
		sync.mutex_lock(&bridge_runtime_mutex)
		defer sync.mutex_unlock(&bridge_runtime_mutex)
		for i := len(bridge_runtime_instances) - 1; i >= 0; i -= 1 {
			inst := bridge_runtime_instances[i]
			if inst.agent_instance_id != id do continue
			// runtime_status/activity_status now hold the setter's literals.
			delete(inst.agent_instance_id, runtime.heap_allocator())
			ordered_remove(&bridge_runtime_instances, i)
		}
	}
	add("inst_r2_reaped", now, false)
	add("inst_r2_stopping", now, true)
	defer remove("inst_r2_reaped")
	defer remove("inst_r2_stopping")
	bridge_sandbox_mark_reaped_instance("inst_r2_reaped")
	bridge_sandbox_mark_reaped_instance("inst_r2_stopping")
	bridge_sandbox_mark_reaped_instance("inst_r2_unknown") // not tracked: nothing to do
	a, _ := bridge_runtime_instance_snapshot("inst_r2_reaped")
	testing.expect_value(t, a.runtime_status, "stopped")
	testing.expect(t, !a.pty_process_alive, "process marked gone")
	b, _ := bridge_runtime_instance_snapshot("inst_r2_stopping")
	testing.expect_value(t, b.runtime_status, "stopped")
}
