#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// Sandbox launcher (docs/specs/sandboxed-agents.md §5.2, §5.7, §5.8; S1 findings).
//
// ham-pty-host keeps owning the terminal: for a sandbox launch the bridge wraps
// the provider argv so pty-host spawns the host wrapper `ham-ctl sandbox launch`
// (the launch root, so process-tree caller identity still holds). The wrapper
// attaches to the bridge with agent.sandbox.attach (the bridge adopts that
// connection as the instance's channel), then runs `podman run -it` with the
// connection inherited as fd 3 (--preserve-fds 1), waits, enforces the wall
// clock and records the exit. Nothing is ever launched on the host instead.

SANDBOX_BOX_RUN_DIR      :: "/agent/run"
SANDBOX_BOX_CHANNEL_DIR  :: "/run/heimdall"
SANDBOX_BOX_AGENT_SOCKET :: "/run/heimdall/agent.sock"
SANDBOX_BOX_HOME         :: "/home/box"
SANDBOX_BOX_UID          :: 1001

// Defaults until .ninjy/sandbox.json (M2.1) sets them per project.
SANDBOX_DEFAULT_CPUS          :: "2"
SANDBOX_DEFAULT_MEMORY        :: "4g"
SANDBOX_DEFAULT_PIDS          :: 512
SANDBOX_DEFAULT_WALL_CLOCK_S  :: 8 * 3600
SANDBOX_LOG_RETENTION_DAYS    :: 14

// Non-secret Claude Code seed (S1 check 4): without it the interactive CLI either
// blocks on onboarding or exits trying to reach api.anthropic.com directly.
SANDBOX_CLAUDE_SEED :: `{"hasCompletedOnboarding":true,"theme":"dark","bypassPermissionsModeAccepted":true,"projects":{"/agent/run":{"hasTrustDialogAccepted":true},"/work":{"hasTrustDialogAccepted":true}}}`

// The in-box start script: start the channel forwarder, seed the CLI config in
// the tmpfs HOME, then exec the provider CLI ("$@"). Fixed text; nothing is
// interpolated into it.
SANDBOX_BOX_START_SCRIPT :: `ham-ctl sandbox forward --fd 3 --listen /run/heimdall/agent.sock &
i=0; while [ ! -S /run/heimdall/agent.sock ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i+1)); done
printf '%s' "$HEIMDALL_CLAUDE_SEED" > "$HOME/.claude.json"; unset HEIMDALL_CLAUDE_SEED
exec "$@"`

Sandbox_Launch_Spec :: struct {
	instance_id, chain_id, project_id, token_hash: string,
	image_ref:      string, // repo@sha256:<64 hex> (bridge_sandbox_image_check)
	run_dir:        string, // host run dir, mounted read-only at /agent/run
	shim_dir:       string, // host dir with the box ham-ctl shim, mounted over /agent/run/bin
	provider_argv:  []string, // argv inside the box (binary name, not a host path)
	cpus, memory:   string,
	pids:           int,
	wall_clock_s:   int,
}

// bridge_sandbox_podman_run_args returns everything after `podman` (spec §5.8 +
// S1): no network, no capabilities, read-only rootfs, tmpfs HOME/tmp/channel dir,
// rootless userns mapped to the image's box user, limits, the run dir read-only,
// the channel as fd 3. The image ref comes last before the command.
bridge_sandbox_podman_run_args :: proc(spec: Sandbox_Launch_Spec, allocator := context.allocator) -> []string {
	a := make([dynamic]string, allocator)
	add :: proc(a: ^[dynamic]string, args: ..string) { for x in args do append(a, x) }
	add(&a, "run", "-it", "--rm", "--init")
	add(&a, "--name", fmt.aprintf("heimdall-%s", spec.instance_id, allocator = allocator))
	add(&a, "--network", "none", "--cap-drop=all", "--security-opt", "no-new-privileges", "--read-only")
	add(&a, fmt.aprintf("--userns=keep-id:uid=%d,gid=%d", SANDBOX_BOX_UID, SANDBOX_BOX_UID, allocator = allocator))
	add(&a, "--cpus", spec.cpus if spec.cpus != "" else SANDBOX_DEFAULT_CPUS)
	mem := spec.memory if spec.memory != "" else SANDBOX_DEFAULT_MEMORY
	add(&a, "--memory", mem, "--memory-swap", mem)
	add(&a, "--pids-limit", fmt.aprintf("%d", spec.pids if spec.pids > 0 else SANDBOX_DEFAULT_PIDS, allocator = allocator))
	add(&a, "--tmpfs", "/home/box:rw,size=256m,mode=1777", "--tmpfs", "/tmp:rw,size=512m,mode=1777")
	add(&a, "--tmpfs", "/run/heimdall:rw,size=1m,mode=1777", "--tmpfs", "/work:rw,size=2g,mode=1777")
	// :Z relabels the bridge-owned run dir and shim for this box (SELinux would
	// otherwise deny container_t reads; a no-op on hosts without SELinux).
	add(&a, "-v", strings.concatenate({spec.run_dir, ":", SANDBOX_BOX_RUN_DIR, ":ro,Z"}, allocator))
	add(&a, "-v", strings.concatenate({spec.shim_dir, ":", SANDBOX_BOX_RUN_DIR, "/bin:ro,Z"}, allocator))
	add(&a, "--preserve-fds", "1")
	add(&a, "-e", "HOME=" + SANDBOX_BOX_HOME, "-e", "TERM=xterm-256color")
	add(&a, "-e", "HEIMDALL_BRIDGE_ENDPOINT=unix:" + SANDBOX_BOX_AGENT_SOCKET)
	add(&a, "-e", strings.concatenate({"HEIMDALL_AGENT_INSTANCE_ID=", spec.instance_id}, allocator))
	add(&a, "-e", strings.concatenate({"HEIMDALL_CLAUDE_SEED=", SANDBOX_CLAUDE_SEED}, allocator))
	add(&a, "-w", SANDBOX_BOX_RUN_DIR, "--entrypoint", "/bin/sh")
	add(&a, spec.image_ref, "-c", SANDBOX_BOX_START_SCRIPT, "sh")
	for x in spec.provider_argv do append(&a, x)
	return a[:]
}

// bridge_sandbox_wrapped_argv is what pty-host spawns for a sandbox launch.
bridge_sandbox_wrapped_argv :: proc(spec: Sandbox_Launch_Spec, ham_ctl_path, log_dir: string, allocator := context.allocator) -> []string {
	a := make([dynamic]string, allocator)
	append(&a, ham_ctl_path, "sandbox", "launch", "--instance", spec.instance_id, "--log-dir", log_dir,
		"--wall-clock", fmt.aprintf("%d", spec.wall_clock_s if spec.wall_clock_s > 0 else SANDBOX_DEFAULT_WALL_CLOCK_S, allocator = allocator),
		"--", "podman")
	for x in bridge_sandbox_podman_run_args(spec, allocator) do append(&a, x)
	return a[:]
}

// ---- launch registry (spawn -> attach) --------------------------------------------

@(private = "file")
sandbox_pending_mutex: sync.Mutex
@(private = "file")
sandbox_pending: map[string]Sandbox_Launch_Spec // heap-owned strings

// bridge_sandbox_register_launch records the launch the next spawn of instance_id
// wraps and the next attach from it adopts. Strings are cloned.
bridge_sandbox_register_launch :: proc(spec: Sandbox_Launch_Spec) {
	heap := runtime.heap_allocator()
	c := Sandbox_Launch_Spec{
		instance_id = strings.clone(spec.instance_id, heap), chain_id = strings.clone(spec.chain_id, heap),
		project_id = strings.clone(spec.project_id, heap), token_hash = strings.clone(spec.token_hash, heap),
		image_ref = strings.clone(spec.image_ref, heap), run_dir = strings.clone(spec.run_dir, heap),
		shim_dir = strings.clone(spec.shim_dir, heap), cpus = spec.cpus, memory = spec.memory, pids = spec.pids, wall_clock_s = spec.wall_clock_s,
	}
	sync.mutex_lock(&sandbox_pending_mutex)
	defer sync.mutex_unlock(&sandbox_pending_mutex)
	if sandbox_pending == nil do sandbox_pending = make(map[string]Sandbox_Launch_Spec, heap)
	if old, exists := sandbox_pending[c.instance_id]; exists {
		delete_key(&sandbox_pending, c.instance_id)
		sandbox_launch_spec_free(old)
	}
	sandbox_pending[c.instance_id] = c
}

bridge_sandbox_pending_launch :: proc(instance_id: string) -> (Sandbox_Launch_Spec, bool) {
	sync.mutex_lock(&sandbox_pending_mutex)
	defer sync.mutex_unlock(&sandbox_pending_mutex)
	spec, ok := sandbox_pending[instance_id]
	return spec, ok
}

@(private = "file")
sandbox_launch_spec_free :: proc(s: Sandbox_Launch_Spec) {
	heap := runtime.heap_allocator()
	delete(s.instance_id, heap); delete(s.chain_id, heap); delete(s.project_id, heap); delete(s.token_hash, heap)
	delete(s.image_ref, heap); delete(s.run_dir, heap); delete(s.shim_dir, heap)
}

// bridge_sandbox_attach adopts `client` as the channel of the caller's pending
// sandbox launch. The caller was authenticated by process tree (it is the launch
// root pty-host spawned) and must hold the launch's own token. Returns false
// (caller keeps and closes the socket) when there is no matching launch.
bridge_sandbox_attach :: proc(client: local_socket.Socket, rec: Bridge_Local_Agent_Token_Record) -> bool {
	spec, ok := bridge_sandbox_pending_launch(rec.agent_instance_id)
	if !ok || spec.token_hash != rec.token_hash do return false
	return bridge_sandbox_channel_adopt(client, spec.instance_id, spec.token_hash, spec.chain_id, spec.project_id)
}

// ---- the box ham-ctl shim ---------------------------------------------------------

// bridge_sandbox_write_shim writes <dir>/ham-ctl, which the box sees as
// /agent/run/bin/ham-ctl: the image's ham-ctl against the in-box forwarder.
bridge_sandbox_write_shim :: proc(dir: string) -> bool {
	_ = os.make_directory(dir)
	shim := "#!/bin/sh\nexec /usr/local/bin/ham-ctl \"$@\"\n"
	path, _ := filepath.join({dir, "ham-ctl"}, context.temp_allocator)
	if os.write_entire_file(path, shim) != nil do return false
	return os.chmod(path, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}) == nil
}

// ---- detection --------------------------------------------------------------------

bridge_sandbox_image_ref_configured :: proc() -> string {
	if ref := strings.trim_space(os.get_env("HEIMDALL_SANDBOX_IMAGE", context.temp_allocator)); ref != "" do return ref
	return contracts.SANDBOX_IMAGE_RELEASE_REF
}

// bridge_sandbox_log_dir holds one JSONL record per launch (exit, duration,
// timed_out), pruned after SANDBOX_LOG_RETENTION_DAYS.
bridge_sandbox_log_dir :: proc(state_root: string) -> string {
	dir, _ := filepath.join({state_root, "sandbox-logs"}, context.temp_allocator)
	return dir
}

bridge_sandbox_prune_logs :: proc(dir: string, now: time.Time) {
	handle, err := os.open(dir)
	if err != nil do return
	defer os.close(handle)
	entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil do return
	cutoff := time.time_add(now, -time.Duration(SANDBOX_LOG_RETENTION_DAYS) * 24 * time.Hour)
	for e in entries {
		if e.type == .Regular && time.diff(e.modification_time, cutoff) > 0 do _ = os.remove(e.fullpath)
	}
}

// ---- detection (Linux, rootless Podman, pinned image) ------------------------------

@(private = "file")
sandbox_detect_once: sync.Once

// bridge_sandbox_detect runs once: on Linux with rootless Podman and a
// digest-pinned image whose org.heimdall.version equals this bridge's version
// (pulled if missing), the launcher becomes available and the bridge advertises
// contracts.BRIDGE_FEATURE_SANDBOX_PODMAN. Anything else leaves it unavailable,
// so sandbox launches fail closed. macOS is out of M1 (S1: host sockets do not
// cross the Podman VM).
bridge_sandbox_detect :: proc() {
	sync.once_do(&sandbox_detect_once, proc() {
		when ODIN_OS != .Linux do return
		ref := bridge_sandbox_image_ref_configured()
		if !bridge_sandbox_image_ref_pinned(ref) do return
		rootless, ok := vcs_run({"podman", "info", "--format", "{{.Host.Security.Rootless}}"})
		if !ok || strings.trim_space(rootless) != "true" do return
		inspect := []string{"podman", "image", "inspect", "--format", `{{index .Labels "org.heimdall.version"}}`, ref}
		label, have := vcs_run(inspect)
		if !have {
			if _, pulled := vcs_run({"podman", "pull", "--quiet", ref}); !pulled do return
			label, have = vcs_run(inspect)
			if !have do return
		}
		if bridge_sandbox_image_check(ref, strings.trim_space(label)) != .None do return
		sync.atomic_store(&bridge_sandbox_launcher_available, true)
	})
}

// bridge_sandbox_prepare_launch registers a sandbox launch of instance_id: the
// launch key (hash of this launch's agent token), the chain/project the channel
// is confined to, the pinned image, and a box ham-ctl shim beside the run dir.
bridge_sandbox_prepare_launch :: proc(instance_id, command_json, agent_token, run_dir: string) -> bool {
	if !sync.atomic_load(&bridge_sandbox_launcher_available) do return false
	chain_id := extract_json_string(command_json, "chain_id", "")
	defer delete(chain_id)
	project_id := extract_json_string(command_json, "project_id", "")
	defer delete(project_id)
	shim_dir := strings.concatenate({strings.trim_right(run_dir, "/"), ".sandbox-bin"}, context.temp_allocator)
	if !bridge_sandbox_write_shim(shim_dir) do return false
	hash := bridge_local_hash_token(agent_token)
	defer delete(hash)
	bridge_sandbox_register_launch({
		instance_id = instance_id, chain_id = chain_id, project_id = project_id, token_hash = hash,
		image_ref = bridge_sandbox_image_ref_configured(), run_dir = run_dir, shim_dir = shim_dir,
	})
	return true
}

// bridge_sandbox_spawn_argv turns the provider argv pty-host would run into the
// wrapper argv when instance_id has a registered sandbox launch. Inside the box
// the CLI is found on the image's PATH, never by a host path.
bridge_sandbox_spawn_argv :: proc(instance_id: string, agent_argv: []string, allocator := context.allocator) -> (argv: []string, sandboxed: bool) {
	spec, ok := bridge_sandbox_pending_launch(instance_id)
	if !ok || len(agent_argv) == 0 do return nil, false
	box_argv := make([dynamic]string, context.temp_allocator)
	append(&box_argv, filepath.base(agent_argv[0]))
	for x in agent_argv[1:] do append(&box_argv, x)
	spec.provider_argv = box_argv[:]
	log_dir := bridge_sandbox_log_dir(strings.trim_right(bridge_config.local_endpoint_run_dir, "/"))
	_ = os.make_directory_all(log_dir)
	bridge_sandbox_prune_logs(log_dir, time.now())
	ctl := bridge_bootstrap_ham_ctl_path()
	defer delete(ctl)
	out := bridge_sandbox_wrapped_argv(spec, ctl, log_dir, context.temp_allocator)
	cloned := make([]string, len(out), allocator)
	for x, i in out do cloned[i] = strings.clone(x, allocator)
	return cloned, true
}

// bridge_sandbox_try_attach handles agent.sandbox.attach on a bridge.sock
// connection: authenticate the caller by process tree (the wrapper is the launch
// root pty-host spawned), reply ok, and adopt the connection as the channel.
bridge_sandbox_try_attach :: proc(line: string, caller: ^Caller_Conn, client: local_socket.Socket) -> bool {
	method := bridge_local_extract_json_string(line, "method", "")
	defer bridge_local_free_extracted(method)
	if method != contracts.SANDBOX_ATTACH_METHOD do return false
	id := bridge_local_extract_json_string(line, "id", "")
	defer bridge_local_free_extracted(id)
	rec, _, ok := caller_identity_authenticate(caller, "")
	if !ok || caller == nil || caller.transport != .Unix do return false
	if _, pending := bridge_sandbox_pending_launch(rec.agent_instance_id); !pending do return false
	reply := strings.concatenate({bridge_local_response_data(id, `{"attached":true}`), "\n"}, context.temp_allocator)
	if !sandboxchan.send_all(client, transmute([]byte)reply) do return false
	return bridge_sandbox_attach(client, rec)
}
