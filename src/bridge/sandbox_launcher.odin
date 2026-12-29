#+build !windows
package main

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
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
// clock, records the exit and logs, and removes the container. Nothing is ever
// launched on the host instead.

SANDBOX_BOX_RUN_DIR      :: "/agent/run"
SANDBOX_BOX_CHANNEL_DIR  :: "/run/heimdall"
SANDBOX_BOX_AGENT_SOCKET :: "/run/heimdall/agent.sock"
SANDBOX_BOX_HOME         :: "/home/box"
SANDBOX_BOX_WORK         :: "/work"
SANDBOX_BOX_UID          :: 1001

// Fixed defaults (the tool profile, M2.1, does not set resource limits). The tmpfs
// mounts are charged to the memory cgroup: 256m + 256m + 1m + 1g of the 4g limit
// at most. /work becomes a per-instance volume in M1.4 (box clone).
SANDBOX_DEFAULT_CPUS          :: "2"
SANDBOX_DEFAULT_MEMORY        :: "4g"
SANDBOX_DEFAULT_PIDS          :: 512
SANDBOX_DEFAULT_WALL_CLOCK_S  :: 8 * 3600
SANDBOX_LOG_RETENTION_DAYS    :: 14
SANDBOX_LOG_DIR_MAX_BYTES     :: 200 * 1024 * 1024
SANDBOX_DETECT_RETRY          :: 5 * time.Minute

// The in-box start script: start the channel forwarder, refuse to continue if
// the channel never comes up, seed the provider's non-secret first-run config in
// the tmpfs HOME, then exec the provider CLI ("$@") without fd 3, so only the
// forwarder holds the raw channel. Fixed text; nothing is interpolated into it.
SANDBOX_BOX_START_SCRIPT :: `ham-ctl sandbox forward --fd 3 --listen /run/heimdall/agent.sock &
i=0; while [ ! -S /run/heimdall/agent.sock ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i+1)); done
if [ ! -S /run/heimdall/agent.sock ]; then echo "heimdall: the sandbox channel did not come up" >&2; exit 70; fi
if [ -n "$HEIMDALL_SEED_PATH" ]; then mkdir -p "$(dirname "$HOME/$HEIMDALL_SEED_PATH")" && printf '%s' "$HEIMDALL_SEED" > "$HOME/$HEIMDALL_SEED_PATH"; fi
unset HEIMDALL_SEED HEIMDALL_SEED_PATH
exec "$@" 3<&-`

Sandbox_Launch_Spec :: struct {
	instance_id, chain_id, project_id, token_hash: string,
	bridge_id:      string, // labels the container so only this bridge reaps it
	image_ref:      string, // repo@sha256:<64 hex> (bridge_sandbox_image_check)
	run_dir:        string, // host run dir, mounted read-only at /agent/run
	shim_dir:       string, // host dir with the box ham-ctl shim, mounted over /agent/run/bin
	seed_path:      string, // provider descriptor sandbox_seed (HOME-relative); "" = none
	seed_content:   string,
	provider_argv:  []string, // argv inside the box (binary name, not a host path)
	// The box's routes-out env (bridge_sandbox_box_env): proxy, model base URL,
	// a non-secret placeholder credential. Set at spawn from the credential mode.
	box_env:        []string,
	// M1.4: the host repo's objects dir, mounted read-only at /host-objects (the
	// box clone's alternates), and the instance's host-side /out dir (bundles).
	// "" = no repo for this launch: no mounts, no box clone.
	host_objects:   string,
	out_dir:        string,
	// M2.1 tool profile (§5.11). managed_settings: the provider's read-only
	// settings path in the box (descriptor data, set at prepare). At spawn:
	// settings_file, the host file holding the profile's provider settings
	// ("" = none), and masked_paths, the catalog tools the profile leaves out.
	managed_settings: string,
	settings_file:    string,
	masked_paths:     []string,
	cpus, memory:   string,
	pids:           int,
	wall_clock_s:   int,
}

// Container labels: the reaper finds this bridge's boxes by SANDBOX_LABEL_BRIDGE
// (several bridges may share one Podman user).
SANDBOX_LABEL_BRIDGE   :: "org.heimdall.sandbox.bridge"
SANDBOX_LABEL_INSTANCE :: "org.heimdall.sandbox.instance"

bridge_sandbox_container_name :: proc(instance_id: string, allocator := context.allocator) -> string {
	return strings.concatenate({"heimdall-", instance_id}, allocator)
}

// bridge_sandbox_podman_run_args returns everything after `podman` (spec §5.8 +
// S1): no network, no capabilities, read-only rootfs, tmpfs HOME/tmp/channel dir,
// rootless userns mapped to the image's box user, limits, the run dir read-only,
// the channel as fd 3. No --rm: the wrapper records the exit state (OOM) and the
// logs, then removes the container; --replace clears a leftover of the same name.
// The image ref comes last before the command. Deliberately absent until M1.4:
// /out, /host-objects and the /work volume (box clone).
bridge_sandbox_podman_run_args :: proc(spec: Sandbox_Launch_Spec, allocator := context.allocator) -> []string {
	a := make([dynamic]string, allocator)
	add :: proc(a: ^[dynamic]string, args: ..string) { for x in args do append(a, x) }
	add(&a, "run", "-it", "--init", "--replace")
	add(&a, "--name", bridge_sandbox_container_name(spec.instance_id, allocator))
	add(&a, "--label", strings.concatenate({SANDBOX_LABEL_BRIDGE, "=", spec.bridge_id}, allocator))
	add(&a, "--label", strings.concatenate({SANDBOX_LABEL_INSTANCE, "=", spec.instance_id}, allocator))
	add(&a, "--log-driver", "k8s-file", "--log-opt", "max-size=10mb")
	add(&a, "--network", "none", "--cap-drop=all", "--security-opt", "no-new-privileges", "--read-only")
	add(&a, fmt.aprintf("--userns=keep-id:uid=%d,gid=%d", SANDBOX_BOX_UID, SANDBOX_BOX_UID, allocator = allocator))
	add(&a, "--cpus", spec.cpus if spec.cpus != "" else SANDBOX_DEFAULT_CPUS)
	mem := spec.memory if spec.memory != "" else SANDBOX_DEFAULT_MEMORY
	add(&a, "--memory", mem, "--memory-swap", mem)
	add(&a, "--pids-limit", fmt.aprintf("%d", spec.pids if spec.pids > 0 else SANDBOX_DEFAULT_PIDS, allocator = allocator))
	add(&a, "--tmpfs", "/home/box:rw,size=256m,mode=1777", "--tmpfs", "/tmp:rw,size=256m,mode=1777")
	// /work is owned by the box user (U): git refuses a repo in a dir owned by
	// another uid ("dubious ownership"), found by the M1.4 runtime check.
	add(&a, "--tmpfs", "/run/heimdall:rw,size=1m,mode=1777", "--tmpfs", "/work:rw,size=1g,mode=0755,U")
	// :Z relabels the bridge-owned run dir and shim for this box (SELinux would
	// otherwise deny container_t reads; a no-op on hosts without SELinux).
	add(&a, "-v", strings.concatenate({spec.run_dir, ":", SANDBOX_BOX_RUN_DIR, ":ro,Z"}, allocator))
	add(&a, "-v", strings.concatenate({spec.shim_dir, ":", SANDBOX_BOX_RUN_DIR, "/bin:ro,Z"}, allocator))
	if spec.host_objects != "" && spec.out_dir != "" {
		// Host objects are shared read-only (:z, shared label: several boxes may
		// borrow the same repo); /out is this box's alone (:Z).
		add(&a, "-v", strings.concatenate({spec.host_objects, ":", SANDBOX_BOX_OBJECTS, ":ro,z"}, allocator))
		add(&a, "-v", strings.concatenate({spec.out_dir, ":", SANDBOX_BOX_OUT, ":rw,Z"}, allocator))
	}
	// The tool profile (§5.11): optional tools the project leaves out are masked
	// (a file reads as /dev/null, a dir as empty; the box cannot unmount them),
	// and the provider settings are a read-only mount at the CLI's managed path.
	if len(spec.masked_paths) > 0 {
		add(&a, "--security-opt", strings.concatenate({"mask=", strings.join(spec.masked_paths, ":", allocator)}, allocator))
	}
	if spec.settings_file != "" && contracts.sandbox_managed_settings_path_valid(spec.managed_settings) {
		add(&a, "-v", strings.concatenate({spec.settings_file, ":", spec.managed_settings, ":ro,Z"}, allocator))
	}
	add(&a, "--preserve-fds", "1")
	add(&a, "-e", "HOME=" + SANDBOX_BOX_HOME, "-e", "TERM=xterm-256color")
	add(&a, "-e", "HEIMDALL_BRIDGE_ENDPOINT=unix:" + SANDBOX_BOX_AGENT_SOCKET)
	add(&a, "-e", strings.concatenate({"HEIMDALL_AGENT_INSTANCE_ID=", spec.instance_id}, allocator))
	for kv in spec.box_env do add(&a, "-e", strings.clone(kv, allocator))
	if spec.seed_path != "" && contracts.sandbox_seed_path_valid(spec.seed_path) {
		add(&a, "-e", strings.concatenate({"HEIMDALL_SEED_PATH=", spec.seed_path}, allocator))
		add(&a, "-e", strings.concatenate({"HEIMDALL_SEED=", spec.seed_content}, allocator))
	}
	add(&a, "-w", SANDBOX_BOX_RUN_DIR, "--entrypoint", "/bin/sh")
	// "--" ends podman's options: the image ref can never be read as a flag.
	add(&a, "--", spec.image_ref, "-c", SANDBOX_BOX_START_SCRIPT, "sh")
	for x in spec.provider_argv do append(&a, x)
	return a[:]
}

// bridge_sandbox_wrapped_argv is what pty-host spawns for a sandbox launch.
bridge_sandbox_wrapped_argv :: proc(spec: Sandbox_Launch_Spec, ham_ctl_path, log_dir: string, allocator := context.allocator) -> []string {
	a := make([dynamic]string, allocator)
	append(&a, ham_ctl_path, "sandbox", "launch", "--instance", spec.instance_id,
		"--container", bridge_sandbox_container_name(spec.instance_id, allocator), "--log-dir", log_dir,
		"--wall-clock", fmt.aprintf("%d", spec.wall_clock_s if spec.wall_clock_s > 0 else SANDBOX_DEFAULT_WALL_CLOCK_S, allocator = allocator),
		"--", "podman")
	for x in bridge_sandbox_podman_run_args(spec, allocator) do append(&a, x)
	return a[:]
}

// bridge_sandbox_wrapped_argv_vm is the macOS form (sandbox_vm.odin, ham-ctl
// sandbox_vm.odin): the same hardened podman argv, run by the VM side over a
// pinned ssh; the Mac wrapper stops and finishes the box with the Mac podman.
bridge_sandbox_wrapped_argv_vm :: proc(spec: Sandbox_Launch_Spec, ham_ctl_path, log_dir: string, vm: Sandbox_VM, allocator := context.allocator) -> []string {
	a := make([dynamic]string, allocator)
	append(&a, ham_ctl_path, "sandbox", "launch", "--instance", spec.instance_id,
		"--container", bridge_sandbox_container_name(spec.instance_id, allocator), "--log-dir", log_dir,
		"--wall-clock", fmt.aprintf("%d", spec.wall_clock_s if spec.wall_clock_s > 0 else SANDBOX_DEFAULT_WALL_CLOCK_S, allocator = allocator),
		"--podman", strings.clone(vm.podman, allocator),
		"--vm-helper", strings.clone(vm.helper, allocator),
		"--vm-ssh-port", fmt.aprintf("%d", vm.ssh_port, allocator = allocator),
		"--vm-ssh-user", strings.clone(vm.ssh_user, allocator),
		"--vm-ssh-identity", strings.clone(vm.identity, allocator),
		"--vm-known-hosts", strings.clone(vm.known_hosts, allocator),
		"--", "podman")
	for x in bridge_sandbox_podman_run_args(spec, allocator) do append(&a, x)
	return a[:]
}

// sandbox_launch_in_vm: boxes run in the Podman VM (macOS). Tests turn it on.
sandbox_launch_in_vm := ODIN_OS == .Darwin

// bridge_sandbox_vm_mounts_ok: every host path a macOS box mounts is under
// $HOME (the only tree the VM shares at the same path).
bridge_sandbox_vm_mounts_ok :: proc(spec: Sandbox_Launch_Spec, home: string) -> bool {
	for p in ([]string{spec.run_dir, spec.shim_dir}) do if !bridge_sandbox_path_in_home(p, home) do return false
	for p in ([]string{spec.host_objects, spec.out_dir, spec.settings_file}) do if p != "" && !bridge_sandbox_path_in_home(p, home) do return false
	return true
}

// bridge_sandbox_box_argv turns the host provider argv into the box argv: the
// CLI by name (found on the image's PATH), arguments under the host run dir
// mapped to /agent/run, and any other host path refused (it would be wrong in
// the box, and naming host files to the box is what the sandbox prevents).
bridge_sandbox_box_argv :: proc(agent_argv: []string, run_dir: string, allocator := context.allocator) -> ([]string, bool) {
	if len(agent_argv) == 0 do return nil, false
	root := strings.trim_right(run_dir, "/")
	out := make([dynamic]string, allocator)
	append(&out, strings.clone(filepath.base(agent_argv[0]), allocator))
	for arg in agent_argv[1:] {
		// A value may be the whole argument or follow "--flag=".
		prefix, value := "", arg
		if eq := strings.index_byte(arg, '='); eq > 0 && strings.has_prefix(arg, "-") do prefix, value = arg[:eq + 1], arg[eq + 1:]
		if root != "" && (value == root || strings.has_prefix(value, strings.concatenate({root, "/"}, context.temp_allocator))) {
			append(&out, strings.concatenate({prefix, SANDBOX_BOX_RUN_DIR, value[len(root):]}, allocator))
			continue
		}
		if strings.has_prefix(value, "/") || strings.has_prefix(value, "~/") {
			for x in out do delete(x, allocator)
			delete(out)
			return nil, false
		}
		append(&out, strings.clone(arg, allocator))
	}
	return out[:], true
}

// ---- launch registry --------------------------------------------------------------
//
// One entry per instance for the lifetime of its sandbox launch: written by
// prepare (start_agent), read by the spawn wrapper and bootstrap, claimed once by
// the wrapper's attach, removed on stop and on any host-mode launch of the
// instance. A stale entry can therefore never wrap or attach a later launch.

@(private = "file")
Sandbox_Launch_Entry :: struct {
	spec:     Sandbox_Launch_Spec, // heap-owned strings
	attached: bool,
	boundary: ^Sandbox_Boundary, // the registry's reference; the channel takes its own
	registered_ms: i64, // a box record older than this belongs to an earlier launch
	// How the box's channel reaches the bridge (sandbox_stream.odin). The zero
	// value is the Linux socketpair attach; bridge_sandbox_stream_open selects
	// the authenticated stream. Attach succeeds only over the selected transport.
	transport: Sandbox_Channel_Transport,
}

@(private = "file")
sandbox_launches_mutex: sync.Mutex
@(private = "file")
sandbox_launches: map[string]Sandbox_Launch_Entry

@(private = "file")
sandbox_launch_spec_clone :: proc(s: Sandbox_Launch_Spec, a: runtime.Allocator) -> Sandbox_Launch_Spec {
	return Sandbox_Launch_Spec{
		instance_id = strings.clone(s.instance_id, a), chain_id = strings.clone(s.chain_id, a), bridge_id = strings.clone(s.bridge_id, a),
		project_id = strings.clone(s.project_id, a), token_hash = strings.clone(s.token_hash, a),
		image_ref = strings.clone(s.image_ref, a), run_dir = strings.clone(s.run_dir, a),
		shim_dir = strings.clone(s.shim_dir, a), seed_path = strings.clone(s.seed_path, a), seed_content = strings.clone(s.seed_content, a),
		cpus = s.cpus, memory = s.memory, pids = s.pids, wall_clock_s = s.wall_clock_s,
		box_env = sandbox_strings_clone(s.box_env, a),
		host_objects = strings.clone(s.host_objects, a), out_dir = strings.clone(s.out_dir, a),
		managed_settings = strings.clone(s.managed_settings, a), settings_file = strings.clone(s.settings_file, a),
		masked_paths = sandbox_strings_clone(s.masked_paths, a),
	}
}

@(private = "file")
sandbox_strings_clone :: proc(xs: []string, a: runtime.Allocator) -> []string {
	if len(xs) == 0 do return nil
	out := make([]string, len(xs), a)
	for x, i in xs do out[i] = strings.clone(x, a)
	return out
}

@(private = "file")
sandbox_launch_spec_free :: proc(s: Sandbox_Launch_Spec) {
	heap := runtime.heap_allocator()
	delete(s.instance_id, heap); delete(s.chain_id, heap); delete(s.project_id, heap); delete(s.token_hash, heap); delete(s.bridge_id, heap)
	delete(s.image_ref, heap); delete(s.run_dir, heap); delete(s.shim_dir, heap); delete(s.seed_path, heap); delete(s.seed_content, heap)
	delete(s.host_objects, heap); delete(s.out_dir, heap)
	delete(s.managed_settings, heap); delete(s.settings_file, heap)
	for x in s.box_env do delete(x, heap)
	delete(s.box_env, heap)
	for x in s.masked_paths do delete(x, heap)
	delete(s.masked_paths, heap)
}

// sandbox_wall_clock_override_s: [bridge].sandbox_wall_clock_s from the
// bridge's own config (tests and short demos). It can only shorten the default
// (60 s .. SANDBOX_DEFAULT_WALL_CLOCK_S); anything else means the default.
sandbox_wall_clock_override_s :: proc() -> int {
	n := bridge_config.sandbox_wall_clock_s
	if n < 60 || n > SANDBOX_DEFAULT_WALL_CLOCK_S do return 0
	return n
}

// bridge_sandbox_register_launch records (or replaces) the instance's launch.
bridge_sandbox_register_launch :: proc(spec: Sandbox_Launch_Spec, boundary: ^Sandbox_Boundary = nil) {
	heap := runtime.heap_allocator()
	c := sandbox_launch_spec_clone(spec, heap)
	if c.wall_clock_s <= 0 do c.wall_clock_s = sandbox_wall_clock_override_s()
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	if sandbox_launches == nil do sandbox_launches = make(map[string]Sandbox_Launch_Entry, heap)
	if old, exists := sandbox_launches[c.instance_id]; exists {
		delete_key(&sandbox_launches, c.instance_id)
		sandbox_launch_spec_free(old.spec)
		bridge_sandbox_boundary_release(old.boundary)
	}
	sandbox_launches[c.instance_id] = Sandbox_Launch_Entry{spec = c, boundary = boundary, registered_ms = bridge_sandbox_now_ms()}
}

// bridge_sandbox_launch_since_ms: when the instance's current launch began: the
// registry entry, or (after a bridge restart) its launch marker's mtime; 0 if
// neither exists. Box records older than this are an earlier launch's.
bridge_sandbox_launch_since_ms :: proc(instance_id: string) -> i64 {
	sync.mutex_lock(&sandbox_launches_mutex)
	entry, ok := sandbox_launches[instance_id]
	sync.mutex_unlock(&sandbox_launches_mutex)
	if ok do return entry.registered_ms
	if m := sandbox_launch_marker(instance_id); m != "" {
		if info, err := os.stat(m, context.temp_allocator); err == nil do return time.to_unix_nanoseconds(info.modification_time) / 1_000_000
	}
	return 0
}

// bridge_sandbox_forget_launch drops the instance's launch (stop, host-mode launch)
// and then any stream listener still waiting for its VM-side launcher. The
// launch goes first so claim_attach is the single gate: a stream handshake
// that finishes after this point finds no launch to claim.
bridge_sandbox_forget_launch :: proc(instance_id: string) {
	sync.mutex_lock(&sandbox_launches_mutex)
	if old, exists := sandbox_launches[instance_id]; exists {
		delete_key(&sandbox_launches, instance_id)
		sandbox_launch_spec_free(old.spec)
		bridge_sandbox_boundary_release(old.boundary)
	}
	sync.mutex_unlock(&sandbox_launches_mutex)
	bridge_sandbox_stream_cancel(instance_id)
}

// bridge_sandbox_select_transport marks the instance's pending launch (this
// launch key, not attached yet) as using `transport`. false when there is no
// such launch.
bridge_sandbox_select_transport :: proc(instance_id, token_hash: string, transport: Sandbox_Channel_Transport) -> bool {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	entry, ok := &sandbox_launches[instance_id]
	if !ok || entry.attached || token_hash == "" || entry.spec.token_hash != token_hash do return false
	entry.transport = transport
	return true
}

// bridge_sandbox_launch_boundary returns the pending launch's boundary (not
// retained; valid while the registry entry lives, i.e. under the launch).
@(private = "file")
bridge_sandbox_launch_boundary_locked :: proc(instance_id: string) -> ^Sandbox_Boundary {
	entry, ok := sandbox_launches[instance_id]
	return entry.boundary if ok else nil
}

// bridge_sandbox_set_repo records the launch's host repo (the project checkout):
// its objects are mounted read-only for the box clone, and a fresh 0700 /out dir
// is made. A project that is not a git repo gets neither (no box clone).
bridge_sandbox_set_repo :: proc(instance_id, project_path: string) {
	objects := bridge_sandbox_host_objects_dir(project_path)
	out := bridge_sandbox_out_dir(instance_id)
	if objects == "" || out == "" do return
	_ = os.remove_all(out) // a previous launch's bundles are never re-read
	if os.make_directory_all(out, {.Read_User, .Write_User, .Execute_User}) != nil && !os.is_dir(out) do return
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	entry, ok := &sandbox_launches[instance_id]
	if !ok do return
	delete(entry.spec.host_objects, heap); delete(entry.spec.out_dir, heap)
	entry.spec.host_objects = strings.clone(objects, heap)
	entry.spec.out_dir = strings.clone(out, heap)
}

// bridge_sandbox_launch_objects: the objects dir mounted into the instance's box.
bridge_sandbox_launch_objects :: proc(instance_id: string) -> string {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	if entry, ok := sandbox_launches[instance_id]; ok do return strings.clone(entry.spec.host_objects, context.temp_allocator)
	return ""
}

// bridge_sandbox_launch_scope: the chain and project of the registered launch.
bridge_sandbox_launch_scope :: proc(instance_id: string) -> (chain_id, project_id: string) {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	if entry, ok := sandbox_launches[instance_id]; ok {
		return strings.clone(entry.spec.chain_id, context.temp_allocator), strings.clone(entry.spec.project_id, context.temp_allocator)
	}
	return "", ""
}

// bridge_sandbox_load_project_policy applies <project>/.ninjy/sandbox.json to the
// instance's pending launch. false (fail closed) when the file is invalid.
bridge_sandbox_load_project_policy :: proc(instance_id, project_path: string) -> (bool, string) {
	sync.mutex_lock(&sandbox_launches_mutex)
	b := bridge_sandbox_launch_boundary_locked(instance_id)
	bridge_sandbox_boundary_retain(b)
	sync.mutex_unlock(&sandbox_launches_mutex)
	if b == nil do return false, "no sandbox launch is registered"
	defer bridge_sandbox_boundary_release(b)
	ok, reason := bridge_sandbox_policy_load(b, project_path)
	// The policy comes from the host checkout, which merged agent work can change:
	// record the effective policy with every launch so a widening is visible.
	chain_id, project_id := bridge_sandbox_launch_scope(instance_id)
	if ok {
		bridge_sandbox_event_emit("spawn", instance_id, chain_id, project_id, "ok", bridge_sandbox_policy_summary(b))
	} else {
		bridge_sandbox_event_emit("launch_failed", instance_id, chain_id, project_id, "refused", reason)
	}
	return ok, reason
}

// bridge_sandbox_launch_active: the instance's current launch is a sandbox launch
// (bootstrap renders its run dir for the box).
bridge_sandbox_launch_active :: proc(instance_id: string) -> bool {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	_, exists := sandbox_launches[instance_id]
	return exists
}

// bridge_sandbox_pending_launch returns a copy (in `allocator`) of the
// instance's launch while it is not yet attached.
bridge_sandbox_pending_launch :: proc(instance_id: string, allocator := context.temp_allocator) -> (Sandbox_Launch_Spec, bool) {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	entry, ok := sandbox_launches[instance_id]
	if !ok || entry.attached do return {}, false
	return sandbox_launch_spec_clone(entry.spec, allocator), true
}

// bridge_sandbox_claim_attach marks the launch attached when the caller holds
// this launch's own key and arrives over the launch's transport. One-shot: a
// second attach is refused.
bridge_sandbox_claim_attach :: proc(instance_id, token_hash: string, allocator := context.temp_allocator, transport := Sandbox_Channel_Transport.Socketpair) -> (Sandbox_Launch_Spec, bool) {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	entry, ok := &sandbox_launches[instance_id]
	if !ok || entry.attached || token_hash == "" || entry.spec.token_hash != token_hash || entry.transport != transport do return {}, false
	entry.attached = true
	return sandbox_launch_spec_clone(entry.spec, allocator), true
}

// bridge_sandbox_retain_boundary: the launch's boundary with a reference for the caller.
@(private = "file")
bridge_sandbox_retain_boundary :: proc(instance_id: string) -> ^Sandbox_Boundary {
	sync.mutex_lock(&sandbox_launches_mutex)
	defer sync.mutex_unlock(&sandbox_launches_mutex)
	b := bridge_sandbox_launch_boundary_locked(instance_id)
	bridge_sandbox_boundary_retain(b)
	return b
}

// bridge_sandbox_attach claims the caller's launch and adopts `client` as its
// channel. Over .Socketpair the caller was authenticated by process tree (the
// launch root pty-host spawned); over .Stream_Authenticated by the stream
// handshake. Either way it must hold this launch's own key.
bridge_sandbox_attach :: proc(client: local_socket.Socket, rec: Bridge_Local_Agent_Token_Record, transport := Sandbox_Channel_Transport.Socketpair) -> bool {
	spec, ok := bridge_sandbox_claim_attach(rec.agent_instance_id, rec.token_hash, transport = transport)
	if !ok do return false
	b := bridge_sandbox_retain_boundary(spec.instance_id)
	defer bridge_sandbox_boundary_release(b)
	if !bridge_sandbox_channel_adopt(client, spec.instance_id, spec.token_hash, spec.chain_id, spec.project_id, b) do return false
	bridge_sandbox_event_emit("ready", spec.instance_id, spec.chain_id, spec.project_id, "ok", sandbox_ready_detail(spec.image_ref))
	return true
}

// bridge_sandbox_try_attach handles agent.sandbox.attach on a bridge.sock
// connection. The reply is sent only after the launch key matched and the
// channel adopted the connection; any failed attach is Refused, and the caller
// closes the connection instead of serving it as an ordinary (unprofiled)
// bridge.sock client.
bridge_sandbox_try_attach :: proc(line: string, caller: ^Caller_Conn, client: local_socket.Socket) -> Sandbox_Attach_Outcome {
	method := bridge_local_extract_json_string(line, "method", "")
	defer bridge_local_free_extracted(method)
	if method != contracts.SANDBOX_ATTACH_METHOD && method != contracts.SANDBOX_PRE_STOP_METHOD do return .Not_Attach
	id := bridge_local_extract_json_string(line, "id", "")
	defer bridge_local_free_extracted(id)
	if caller == nil || caller.transport != .Unix do return .Refused
	rec, _, ok := caller_identity_authenticate(caller, "")
	if !ok do return .Refused
	if method == contracts.SANDBOX_PRE_STOP_METHOD {
		checkpointed, allowed := bridge_sandbox_pre_stop(rec.agent_instance_id, rec.token_hash)
		if !allowed do return .Refused
		reply := strings.concatenate({bridge_local_response_data(id, `{"checkpointed":true}` if checkpointed else `{"checkpointed":false}`), "\n"}, context.temp_allocator)
		_ = sandboxchan.send_all(client, transmute([]byte)reply)
		return .Granted // answered; the caller closes the connection
	}
	transport := bridge_local_extract_json_string(line, "transport", "")
	defer bridge_local_free_extracted(transport)
	if transport == contracts.SANDBOX_ATTACH_TRANSPORT_STREAM do return bridge_sandbox_grant_stream(id, rec, client)
	if transport != "" do return .Refused
	if !bridge_sandbox_attach(client, rec) {
		fmt.println("bridge sandbox: refused agent.sandbox.attach for instance", rec.agent_instance_id)
		return .Refused
	}
	// The channel owns the socket now. The wrapper sends nothing until it reads
	// this reply, so no channel frame can interleave with it.
	reply := strings.concatenate({bridge_local_response_data(id, `{"attached":true}`), "\n"}, context.temp_allocator)
	if !sandboxchan.send_all(client, transmute([]byte)reply) do bridge_sandbox_channel_close(rec.agent_instance_id)
	return .Attached
}

// bridge_sandbox_pre_stop: the wrapper of this launch (process tree and launch
// key, as for attach) reached its wall clock: checkpoint the box's work now,
// before the stop (REQ-SBX-RES-3). allowed=false: not this instance's current
// launch.
bridge_sandbox_pre_stop :: proc(instance_id, token_hash: string) -> (checkpointed: bool, allowed: bool) {
	sync.mutex_lock(&sandbox_launches_mutex)
	entry, found := sandbox_launches[instance_id]
	matches := found && entry.spec.token_hash == token_hash
	sync.mutex_unlock(&sandbox_launches_mutex)
	if !matches {
		fmt.println("bridge sandbox: refused agent.sandbox.pre_stop for instance", instance_id)
		return false, false
	}
	st, seeded := sandbox_vcs_state_get(instance_id)
	if !seeded do return false, true
	return bridge_sandbox_checkpoint_now(instance_id, st, "before the wall clock"), true
}

// sandbox_stream_grant_enabled: only the macOS bridge hands out the
// authenticated stream (its boxes run in the Podman VM); Linux keeps the
// socketpair. Tests turn it on.
sandbox_stream_grant_enabled := ODIN_OS == .Darwin

// bridge_sandbox_grant_stream answers the Mac wrapper's
// agent.sandbox.attach {"transport":"stream"}: the caller (the launch root,
// authenticated by process tree and this launch's key) gets the one-shot
// listener's port and secret for its VM side (sandbox_stream.odin). The
// connection is then closed; the channel is the stream, adopted only after the
// VM side proves the secret.
bridge_sandbox_grant_stream :: proc(id: string, rec: Bridge_Local_Agent_Token_Record, client: local_socket.Socket) -> Sandbox_Attach_Outcome {
	// Apple launches get their channel from the bridge's dialer, never a grant.
	if !sandbox_stream_grant_enabled || sync.atomic_load(&sandbox_launch_on_apple) do return .Refused
	spec, pending := bridge_sandbox_pending_launch(rec.agent_instance_id)
	if !pending || spec.token_hash != rec.token_hash {
		fmt.println("bridge sandbox: refused the stream grant for instance", rec.agent_instance_id)
		return .Refused
	}
	port, secret, opened := bridge_sandbox_stream_open(spec.instance_id, spec.token_hash, spec.chain_id, spec.project_id)
	defer sandboxchan.stream_secret_wipe(&secret)
	if !opened do return .Refused
	hex: sandboxchan.Stream_Secret_Hex
	sandboxchan.stream_secret_to_hex(&secret, &hex)
	defer sandboxchan.stream_secret_hex_wipe(&hex)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"v":1,"id":"`)
	bridge_local_write_json_string(&b, id)
	strings.write_string(&b, `","ok":true,"data":{"stream":{"port":`)
	strings.write_int(&b, port)
	strings.write_string(&b, `,"instance":"`)
	bridge_local_write_json_string(&b, spec.instance_id)
	strings.write_string(&b, `","token_hash":"`)
	bridge_local_write_json_string(&b, spec.token_hash)
	strings.write_string(&b, `","secret":"`)
	strings.write_bytes(&b, hex[:])
	strings.write_string(&b, `"}}}`)
	strings.write_byte(&b, '\n')
	if !sandboxchan.send_all(client, b.buf[:]) {
		// Nobody got the secret: stop the listener now instead of at its deadline.
		bridge_sandbox_stream_cancel(spec.instance_id)
	}
	crypto.zero_explicit(raw_data(b.buf), len(b.buf))
	return .Granted
}

// ---- stop and reap ----------------------------------------------------------------
//
// A box must be finished (exit code, OOM flag and output recorded, container
// removed) whether or not its wrapper survives: pty-host kills the wrapper 750 ms
// after SIGTERM, and a bridge restart loses the in-memory registry. So:
//   - prepare writes a marker <state>/sandbox-launches/<instance>; stop knows the
//     instance was sandboxed from the registry OR the marker, never from detection;
//   - agent stop runs `ham-ctl sandbox reap` BEFORE the PTY close (the wrapper is
//     still alive; whichever finishes first records it, under a lock);
//   - at bridge start every box labelled with this bridge is reaped: its channel
//     died with the old bridge process and attach is one-shot, so it can never
//     reach the bridge again (uncommitted /work is lost; M1.4 adds checkpoints).

// sandbox_container_reaper finishes and removes an instance's box (fake in tests).
sandbox_container_reaper: proc(instance_id: string) = sandbox_container_reap_default

bridge_sandbox_state_dir :: proc(name: string) -> string {
	root := strings.trim_right(bridge_config.local_endpoint_run_dir, "/")
	if root == "" do return ""
	dir, _ := filepath.join({root, name}, context.temp_allocator)
	return dir
}

@(private = "file")
sandbox_launch_marker :: proc(instance_id: string) -> string {
	dir := bridge_sandbox_state_dir("sandbox-launches")
	if dir == "" || instance_id == "" do return ""
	p, _ := filepath.join({dir, instance_id}, context.temp_allocator)
	return p
}

@(private = "file")
sandbox_launch_marker_write :: proc(instance_id: string) {
	p := sandbox_launch_marker(instance_id)
	if p == "" do return
	_ = os.make_directory_all(bridge_sandbox_state_dir("sandbox-launches"))
	_ = os.write_entire_file(p, "")
}

@(private = "file")
sandbox_container_reap_default :: proc(instance_id: string) {
	ctl := bridge_bootstrap_ham_ctl_path()
	defer delete(ctl)
	log_dir := bridge_sandbox_state_dir("sandbox-logs")
	if log_dir != "" do _ = os.make_directory_all(log_dir)
	name := bridge_sandbox_container_name(instance_id, context.temp_allocator)
	if sync.atomic_load(&sandbox_launch_on_apple) {
		sandbox_container_reap_apple(instance_id)
		return
	}
	podman := "podman"
	when ODIN_OS == .Darwin do podman = bridge_sandbox_vm_podman_path()
	out, _ := vcs_run({ctl, "sandbox", "reap", "--instance", instance_id, "--container", name, "--log-dir", log_dir, "--podman", podman})
	delete(out)
}

// sandbox_container_reap_apple finishes an Apple box (live stop or orphan) and
// removes its channel paths.
sandbox_container_reap_apple :: proc(instance_id: string) {
	ctl := bridge_bootstrap_ham_ctl_path()
	defer delete(ctl)
	log_dir := bridge_sandbox_state_dir("sandbox-logs")
	if log_dir != "" do _ = os.make_directory_all(log_dir)
	out, _ := vcs_run({ctl, "sandbox", "reap", "--instance", instance_id, "--container", bridge_sandbox_container_name(instance_id, context.temp_allocator), "--log-dir", log_dir, "--runtime", "apple", "--container-cli", bridge_sandbox_apple_container_path()})
	delete(out)
	bridge_sandbox_apple_channel_cleanup(instance_id)
}

// bridge_sandbox_on_stop runs on agent stop BEFORE the PTY close: a sandboxed
// instance (registry or persisted marker) is reaped while its wrapper still
// lives; then the launch and channel are dropped. Host-mode stops do nothing.
bridge_sandbox_on_stop :: proc(instance_id: string) {
	marker := sandbox_launch_marker(instance_id)
	sandboxed := bridge_sandbox_launch_active(instance_id) || (marker != "" && os.exists(marker))
	// Graceful stop: checkpoint the box's work first (§5.7); the box still runs.
	if st, has := sandbox_vcs_state_get(instance_id); has && sandboxed {
		ops := sandbox_box_ops_lock(instance_id)
		defer sync.mutex_unlock(ops)
		if bridge_sandbox_box_checkpoint(instance_id) {
			chain, project := bridge_sandbox_launch_scope(instance_id)
			_, _ = bridge_sandbox_export_and_ingest(instance_id, st, false, chain, project)
		}
	}
	chain_id, project_id := bridge_sandbox_launch_scope(instance_id)
	since_ms := bridge_sandbox_launch_since_ms(instance_id)
	bridge_sandbox_vcs_forget(instance_id)
	bridge_sandbox_forget_launch(instance_id)
	bridge_sandbox_channel_close(instance_id)
	if !sandboxed do return
	if sandbox_container_reaper != nil do sandbox_container_reaper(instance_id)
	if marker != "" do _ = os.remove(marker)
	// The reap wrote the box's record: report its end (once per box, §5.10).
	_ = bridge_sandbox_report_box_end(instance_id, chain_id, project_id, since_ms = since_ms)
}

// sandbox_orphan_lister lists this bridge's boxes (fake in tests). ok=false:
// the listing failed (podman error or timeout, the Podman VM still starting),
// which is NOT the same as "no boxes".
sandbox_orphan_lister: proc(bridge_id: string) -> (ids: []string, ok: bool) = sandbox_orphan_list_default

// A failed listing is retried this many times, this far apart.
SANDBOX_ORPHAN_LIST_TRIES    :: 3
SANDBOX_ORPHAN_LIST_RETRY_MS :: 2_000
// Seam (tests): the wait between listing attempts.
sandbox_orphan_list_wait: proc(ms: int) = proc(ms: int) { time.sleep(time.Duration(ms) * time.Millisecond) }

@(private = "file")
sandbox_orphan_list_default :: proc(bridge_id: string) -> ([]string, bool) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin do return nil, true
	podman := "podman"
	when ODIN_OS == .Darwin do podman = bridge_sandbox_vm_podman_path() // remote client: boxes in the VM
	// `podman ps` exposes .Labels as a list, so list names (heimdall-<instance>,
	// set by the launcher) of the boxes labelled with this bridge.
	out, ok := vcs_run({podman, "ps", "--all", "--filter", strings.concatenate({"label=", SANDBOX_LABEL_BRIDGE, "=", bridge_id}, context.temp_allocator), "--format", "{{.Names}}"})
	defer delete(out)
	if !ok do return nil, false
	return bridge_sandbox_instances_from_names(out), true
}

// bridge_sandbox_instances_from_names maps `podman ps --format {{.Names}}` lines
// to instance ids (temp-allocated); names without the launcher prefix are ignored.
bridge_sandbox_instances_from_names :: proc(out: string) -> []string {
	ids := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(out, context.temp_allocator) {
		name := strings.trim_space(line)
		if !strings.has_prefix(name, "heimdall-") || len(name) == len("heimdall-") do continue
		append(&ids, strings.clone(name[len("heimdall-"):], context.temp_allocator))
	}
	return ids[:]
}

// bridge_sandbox_reap_orphans finishes every box this bridge left behind (and
// clears stale markers). Called once at bridge start (see _async for when it
// blocks the start path).
bridge_sandbox_reap_orphans :: proc(bridge_id: string) {
	if bridge_id == "" do return
	listed: []string
	listed_ok := false
	for try in 0..<SANDBOX_ORPHAN_LIST_TRIES {
		if try > 0 && sandbox_orphan_list_wait != nil do sandbox_orphan_list_wait(SANDBOX_ORPHAN_LIST_RETRY_MS)
		listed, listed_ok = sandbox_orphan_lister(bridge_id)
		if listed_ok do break
	}
	if !listed_ok {
		// Unknown is not "none": a box may still run with unsaved work. Keep
		// every seed record (the next start checkpoints and reaps it) and reap
		// nothing now.
		fmt.println("bridge sandbox: could not list leftover boxes; seed records kept for the next start")
		return
	}
	// Seed records whose box is already gone (a Mac reboot, a recreated VM)
	// have nothing left to save: drop them, so later starts stay async.
	for id in sandbox_vcs_persisted_ids() {
		alive := false
		for l in listed do if l == id { alive = true; break }
		if !alive do sandbox_vcs_unpersist(id)
	}
	sandbox_checkpoint_index_prune()
	sandbox_reap_listed(listed, sandbox_container_reaper, true)
}

// sandbox_apple_orphan_lister lists this bridge's boxes in Apple's store (fake
// in tests). Empty when the container CLI or its services are absent.
sandbox_apple_orphan_lister: proc(bridge_id: string) -> []string = sandbox_apple_orphan_list_default
sandbox_apple_orphan_reaper: proc(instance_id: string) = sandbox_container_reap_apple

@(private = "file")
sandbox_apple_orphan_list_default :: proc(bridge_id: string) -> []string {
	when ODIN_OS != .Darwin do return nil
	cli := bridge_sandbox_apple_container_path()
	if cli == "" do return nil
	out, ok := sandbox_apple_runner({cli, "list", "--all", "--format", "json"}, SANDBOX_APPLE_PROBE_TIMEOUT)
	defer delete(out)
	if !ok do return nil
	return bridge_sandbox_apple_parse_list(strings.clone(out, context.temp_allocator), bridge_id)
}

// bridge_sandbox_reap_orphans_all: at bridge start, both stores on macOS. The
// runtime is chosen later, and a previous run may have used either, so the
// Podman and the Apple pass each reap with their own CLI, independent of the
// current selection.
bridge_sandbox_reap_orphans_all :: proc(bridge_id: string) {
	bridge_sandbox_reap_orphans(bridge_id)
	when ODIN_OS == .Darwin {
		if bridge_id != "" && sandbox_apple_orphan_lister != nil do sandbox_reap_listed(sandbox_apple_orphan_lister(bridge_id), sandbox_apple_orphan_reaper, false)
	}
}

// sandbox_reap_listed finishes the listed leftover boxes of one store. Only
// Podman boxes have seed records and checkpoints (sandbox_box_git runs `podman
// exec`), so the Apple pass leaves the records alone (checkpoint = false).
@(private = "file")
sandbox_reap_listed :: proc(ids: []string, reaper: proc(instance_id: string), checkpoint: bool) {
	for id in ids {
		fmt.println("bridge sandbox: reaping box left by a previous bridge run:", id)
		// A box still running keeps uncommitted work: checkpoint it first from
		// the seed record the previous bridge run persisted (R3).
		if checkpoint {
			if st, has := sandbox_vcs_load_persisted(id); has && !st.review && sandbox_orphan_checkpointer != nil do sandbox_orphan_checkpointer(id, st)
			sandbox_vcs_unpersist(id)
		}
		since_ms := bridge_sandbox_launch_since_ms(id)
		if reaper != nil do reaper(id)
		if m := sandbox_launch_marker(id); m != "" do _ = os.remove(m)
		// Its chain and project died with the old process; the stop still counts.
		_ = bridge_sandbox_report_box_end(id, "", "", since_ms = since_ms)
		// The wrapper's PTY session survived in ham-pty-host, so the start-up
		// reconcile may keep the instance "running", and its exit (after the
		// box is gone) is not published for a carried-over session. End the
		// session and report the instance as exited: the hub then sees
		// agent_not_running and its recovery relaunches it (REQ-SBX-RES-1).
		if sandbox_orphan_session_ender != nil do sandbox_orphan_session_ender(id)
	}
}

// sandbox_orphan_session_ender ends a reaped box's agent session (seam: tests).
sandbox_orphan_session_ender: proc(instance_id: string) = sandbox_orphan_end_session_default

@(private = "file")
sandbox_orphan_end_session_default :: proc(instance_id: string) {
	socket := pty_host_socket_path()
	_ = bridge_pty_host_close(socket, instance_id)
	bridge_sandbox_mark_reaped_instance(instance_id)
}

// bridge_sandbox_mark_reaped_instance: the instance's process is gone with its
// box; publish it as stopped. ("failed" needs the PTY child's own exit proof,
// which a carried-over session no longer has; the reap record is the proof
// here.) The hub's terminal handling then parks the lease as agent_not_running
// and its recovery restarts the agent unless a person stopped it.
bridge_sandbox_mark_reaped_instance :: proc(instance_id: string) {
	now := bridge_runtime_now_ms()
	sync.mutex_lock(&bridge_runtime_mutex)
	defer sync.mutex_unlock(&bridge_runtime_mutex)
	for &inst in bridge_runtime_instances {
		if inst.agent_instance_id != instance_id do continue
		bridge_runtime_set_pty_process_alive_locked(instance_id, false)
		bridge_runtime_set_status_locked(instance_id, "stopped", "idle", now, true, .pty_reconcile_no_live_child)
		fmt.println("bridge sandbox: instance", instance_id, "stopped - its box was reaped after a bridge restart")
		return
	}
}

// sandbox_orphan_checkpointer checkpoints a leftover box before its reap (seam).
sandbox_orphan_checkpointer: proc(instance_id: string, st: Sandbox_Vcs_State) = proc(instance_id: string, st: Sandbox_Vcs_State) {
	_ = bridge_sandbox_checkpoint_now(instance_id, st, "before the bridge-restart reap")
}

bridge_sandbox_reap_orphans_async :: proc() {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin do return
	// Boxes with work to save (a persisted seed record) are checkpointed and
	// reaped BEFORE the bridge reaches the hub (R3): the hub's reconnect check
	// then finds them gone and its recovery relaunches them (R2). Checkpointing
	// after that check would leave the hub believing they still run. With
	// nothing to save, the reap stays off the start path.
	if sandbox_vcs_persisted_any() {
		bridge_sandbox_apple_sweep_channel_leftovers()
		bridge_sandbox_reap_orphans_all(bridge_config.daemon_id)
		free_all(context.temp_allocator)
		return
	}
	id := strings.clone(bridge_config.daemon_id, runtime.heap_allocator())
	thread.run_with_poly_data(id, proc(id: string) {
		bridge_sandbox_apple_sweep_channel_leftovers()
		bridge_sandbox_reap_orphans_all(id)
		delete(id, runtime.heap_allocator())
		free_all(context.temp_allocator)
	})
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

// ---- logs -------------------------------------------------------------------------

// <state>/sandbox-logs (bridge_sandbox_state_dir) holds, per launch, the exit
// record (<instance>.jsonl) and the box's captured output
// (<instance>-<started_ms>.log), written by `ham-ctl sandbox launch|reap`.

// bridge_sandbox_prune_logs deletes files older than SANDBOX_LOG_RETENTION_DAYS,
// then the oldest files until the directory is under SANDBOX_LOG_DIR_MAX_BYTES.
bridge_sandbox_prune_logs :: proc(dir: string, now: time.Time, max_bytes: i64 = SANDBOX_LOG_DIR_MAX_BYTES) {
	handle, err := os.open(dir)
	if err != nil do return
	defer os.close(handle)
	entries, read_err := os.read_dir(handle, -1, context.temp_allocator)
	if read_err != nil do return
	cutoff := time.time_add(now, -time.Duration(SANDBOX_LOG_RETENTION_DAYS) * 24 * time.Hour)
	kept := make([dynamic]os.File_Info, context.temp_allocator)
	total: i64
	for e in entries {
		if e.type != .Regular do continue
		if time.diff(e.modification_time, cutoff) > 0 {
			_ = os.remove(e.fullpath)
			continue
		}
		append(&kept, e)
		total += e.size
	}
	if total <= max_bytes do return
	slice.sort_by(kept[:], proc(a, b: os.File_Info) -> bool { return time.diff(a.modification_time, b.modification_time) > 0 })
	for e in kept {
		if total <= max_bytes do break
		if os.remove(e.fullpath) == nil do total -= e.size
	}
}

// ---- detection (Linux, rootless Podman, pinned image) ------------------------------

// bridge_sandbox_image_ref_configured: the release-stamped image, or (development
// builds only) the HEIMDALL_SANDBOX_IMAGE override.
bridge_sandbox_image_ref_configured :: proc() -> string {
	env := strings.trim_space(os.get_env("HEIMDALL_SANDBOX_IMAGE", context.temp_allocator))
	return contracts.sandbox_image_ref_select(contracts.SANDBOX_IMAGE_RELEASE_REF, env)
}

// sandbox_detect_runner runs podman for detection (fake in tests).
sandbox_detect_runner: proc(args: []string) -> (string, bool) = vcs_run

// bridge_sandbox_detect_run: rootless Podman and a digest-pinned image whose
// org.heimdall.version equals this bridge's version (pulled if missing).
bridge_sandbox_detect_run :: proc(ref: string, podman := "podman") -> bool {
	if !bridge_sandbox_image_ref_pinned(ref) do return false
	rootless, ok := sandbox_detect_runner({podman, "info", "--format", "{{.Host.Security.Rootless}}"})
	defer delete(rootless)
	if !ok || strings.trim_space(rootless) != "true" do return false
	inspect := []string{podman, "image", "inspect", "--format", `{{index .Labels "org.heimdall.version"}}`, "--", ref}
	label, have := sandbox_detect_runner(inspect)
	defer delete(label)
	if !have {
		pulled_out, pulled := sandbox_detect_runner({podman, "pull", "--quiet", "--", ref})
		delete(pulled_out)
		if !pulled do return false
		delete(label)
		label, have = sandbox_detect_runner(inspect)
		if !have do return false
	}
	return bridge_sandbox_image_check(ref, strings.trim_space(label)) == .None
}

@(private = "file")
sandbox_detect_running: bool
@(private = "file")
sandbox_detect_next_ns: i64

// bridge_sandbox_detect starts detection off the caller's thread (the hello and
// the hub loop call it) and retries every SANDBOX_DETECT_RETRY until it
// succeeds. Success marks the feature list dirty so the bridge re-advertises
// contracts.BRIDGE_FEATURE_SANDBOX_PODMAN. Until then sandbox launches fail
// closed. On macOS the Podman VM comes first (sandbox_vm.odin): it is started
// if needed, its host key pinned and the image's ham-ctl extracted into it.
bridge_sandbox_detect :: proc() {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin do return
	if sync.atomic_load(&bridge_sandbox_launcher_available) do return
	if time.to_unix_nanoseconds(time.now()) < sync.atomic_load(&sandbox_detect_next_ns) do return
	if _, won := sync.atomic_compare_exchange_strong(&sandbox_detect_running, false, true); !won do return
	thread.run(proc() {
		if sandbox_detect_once() {
			sync.atomic_store(&bridge_sandbox_launcher_available, true)
			sync.atomic_store(&bridge_acp_features_dirty, true) // re-advertise features
		} else {
			sync.atomic_store(&sandbox_detect_next_ns, time.to_unix_nanoseconds(time.time_add(time.now(), SANDBOX_DETECT_RETRY)))
		}
		free_all(context.temp_allocator)
		sync.atomic_store(&sandbox_detect_running, false)
	})
}

// sandbox_detect_once: one detection pass for the selected runtime
// (sandbox_apple.odin). True when sandbox launches may be advertised.
@(private = "file")
sandbox_detect_once :: proc() -> bool {
	rt, _ := bridge_sandbox_runtime_resolve()
	ref := strings.clone(bridge_sandbox_image_ref_configured(), context.temp_allocator)
	switch rt {
	case .None:
		return false
	case .Apple:
		container := bridge_sandbox_apple_container_path()
		if !bridge_sandbox_apple_ensure_image(ref, container) do return false
		bridge_sandbox_apple_monitor_start()
		if !sync.atomic_load(&sandbox_apple_launch_ready) {
			fmt.println("bridge sandbox: Apple container runtime verified, but its launcher is not in this build yet; sandbox launches stay off")
			return false
		}
		// Boxes run in Apple micro-VMs, not the Podman VM.
		sandbox_launch_in_vm = false
		sync.atomic_store(&sandbox_launch_on_apple, true)
		fmt.println("bridge sandbox: Apple container launcher available with", ref)
		return true
	case .Podman:
		podman := "podman"
		when ODIN_OS == .Darwin {
			podman = bridge_sandbox_vm_podman_path()
			// The image must be in the VM's store before the helper comes from it.
			if podman == "" || !bridge_sandbox_vm_ensure_image(ref, podman) do return false
			bridge_sandbox_vm_monitor_start()
		}
		if !bridge_sandbox_detect_run(ref, podman) do return false
		fmt.println("bridge sandbox: Podman launcher available with", ref)
		return true
	}
	return false
}

// ---- launch -----------------------------------------------------------------------

// bridge_sandbox_prepare_launch registers a sandbox launch of instance_id: the
// launch key (hash of this launch's agent token), the chain/project the channel
// is confined to, the pinned image, the provider's non-secret seed, and a box
// ham-ctl shim beside the run dir.
bridge_sandbox_prepare_launch :: proc(instance_id, command_json, agent_token, run_dir, provider: string) -> bool {
	if !sync.atomic_load(&bridge_sandbox_launcher_available) do return false
	chain_id := extract_json_string(command_json, "chain_id", "")
	defer delete(chain_id)
	project_id := extract_json_string(command_json, "project_id", "")
	defer delete(project_id)
	// macOS: fail closed while the Podman VM is down (never a host launch).
	if sync.atomic_load(&sandbox_launch_on_apple) && !sync.atomic_load(&sandbox_apple_healthy) {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- Apple container services or the pinned image are not healthy")
		bridge_sandbox_event_emit("launch_failed", instance_id, chain_id, project_id, "unavailable", "the Apple container runtime is not healthy")
		return false
	}
	if sandbox_launch_in_vm && !sync.atomic_load(&sandbox_vm_healthy) {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- the Podman VM is not running")
		bridge_sandbox_event_emit("launch_failed", instance_id, chain_id, project_id, "unavailable", "the Podman VM is not running")
		return false
	}
	shim_dir := strings.concatenate({strings.trim_right(run_dir, "/"), ".sandbox-bin"}, context.temp_allocator)
	if !bridge_sandbox_write_shim(shim_dir) do return false
	hash := bridge_local_hash_token(agent_token)
	defer delete(hash)
	seed: contracts.Provider_Sandbox_Seed
	d, found := contracts.provider_descriptor(provider)
	if found && contracts.sandbox_seed_path_valid(d.sandbox_seed.path) do seed = d.sandbox_seed
	// No model endpoint for this provider: it cannot run sandboxed (fail closed).
	if !found || d.sandbox_model.upstream == "" {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- provider", provider, "has no sandbox model endpoint")
		return false
	}
	boundary := bridge_sandbox_boundary_new(d.sandbox_model)
	sandbox_launch_marker_write(instance_id)
	bridge_sandbox_register_launch({
		instance_id = instance_id, chain_id = chain_id, project_id = project_id, token_hash = hash, bridge_id = bridge_config.daemon_id,
		image_ref = bridge_sandbox_image_ref_configured(), run_dir = run_dir, shim_dir = shim_dir,
		seed_path = seed.path, seed_content = seed.content,
		managed_settings = d.sandbox_seed.managed_settings if contracts.sandbox_managed_settings_path_valid(d.sandbox_seed.managed_settings) else "",
	}, boundary)
	return true
}

// bridge_sandbox_spawn_argv turns the provider argv pty-host would run into the
// wrapper argv when instance_id has a pending sandbox launch. Refused (never the
// host argv) when the launch exists but the argv cannot run in the box.
// env is the host launch env (provider profile + launch env): the model
// credential is taken from it into bridge memory, never into the box.
bridge_sandbox_spawn_argv :: proc(instance_id: string, agent_argv: []string, env: []string = nil, allocator := context.allocator) -> (argv: []string, outcome: Sandbox_Spawn_Outcome) {
	spec, ok := bridge_sandbox_pending_launch(instance_id)
	if !ok {
		// Attached already (a second spawn of the same launch) is not a host launch either.
		return nil, .Refused if bridge_sandbox_launch_active(instance_id) else .Host
	}
	box_argv, mapped := bridge_sandbox_box_argv(agent_argv, spec.run_dir, context.temp_allocator)
	if !mapped {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- the provider argv names a host path outside the run dir")
		return nil, .Refused
	}
	spec.provider_argv = box_argv
	b := bridge_sandbox_retain_boundary(instance_id)
	defer bridge_sandbox_boundary_release(b)
	mode := Sandbox_Credential_Mode.None
	if b != nil do mode = bridge_sandbox_boundary_set_credential(b, env, bridge_config.sandbox_model_oauth)
	if mode == .None {
		// No usable credential: the box could only stop at a login prompt.
		fmt.println("bridge sandbox: refused launch of", instance_id, "- no model credential (log in with the provider CLI on this host, or set its API key in the profile env; [bridge].sandbox_model_oauth = false disables the login)")
		bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "refused", "no model credential for the sandbox model endpoint")
		return nil, .Refused
	}
	spec.box_env = bridge_sandbox_box_env(b.model, mode, context.temp_allocator)
	// The project's tool profile (§5.11), applied outside the box.
	masks, masks_ok := bridge_sandbox_tool_masks(b)
	if !masks_ok {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- the sandbox tool catalog is invalid")
		bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "refused", "the bridge's sandbox tool catalog is invalid")
		return nil, .Refused
	}
	spec.masked_paths = masks
	settings := bridge_sandbox_provider_settings(b)
	if settings != "" && spec.managed_settings == "" {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- the tool profile sets provider.settings but this provider takes none")
		bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "refused", "provider.settings is set but the provider has no managed settings path")
		return nil, .Refused
	}
	settings_file, wrote := bridge_sandbox_write_provider_settings(spec.run_dir, settings)
	if !wrote {
		fmt.println("bridge sandbox: refused launch of", instance_id, "- cannot write the provider settings file")
		bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "refused", "cannot write the provider settings file")
		return nil, .Refused
	}
	spec.settings_file = settings_file
	// Declared host services (§5.12): the box forwarder listens for each one;
	// reaching it still needs the user's approval on the host side.
	if services := bridge_sandbox_services_env(b); services != "" {
		env := make([dynamic]string, context.temp_allocator)
		append(&env, ..spec.box_env)
		append(&env, strings.concatenate({"HEIMDALL_SANDBOX_SERVICES=", services}, context.temp_allocator))
		spec.box_env = env[:]
	}
	log_dir := bridge_sandbox_state_dir("sandbox-logs")
	_ = os.make_directory_all(log_dir)
	bridge_sandbox_prune_logs(log_dir, time.now())
	ctl := bridge_bootstrap_ham_ctl_path()
	defer delete(ctl)
	out: []string
	if sync.atomic_load(&sandbox_launch_on_apple) {
		apple, refused := sandbox_spawn_apple_argv(spec, ctl, log_dir)
		if refused do return nil, .Refused
		out = apple
	} else if sandbox_launch_in_vm {
		vm, healthy := bridge_sandbox_vm_snapshot()
		if !healthy {
			fmt.println("bridge sandbox: refused launch of", instance_id, "- the Podman VM is not running")
			bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "unavailable", "the Podman VM is not running")
			return nil, .Refused
		}
		if vm.helper == "" {
			fmt.println("bridge sandbox: refused launch of", instance_id, "- the sandbox helper is missing in the Podman VM (image not extracted)")
			bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "unavailable", "the sandbox helper is missing in the Podman VM")
			return nil, .Refused
		}
		if !bridge_sandbox_vm_mounts_ok(spec, os.get_env("HOME", context.temp_allocator)) {
			fmt.println("bridge sandbox: refused launch of", instance_id, "- a box mount is outside $HOME (the Podman VM shares only $HOME)")
			bridge_sandbox_event_emit("launch_failed", instance_id, spec.chain_id, spec.project_id, "refused", "a box mount is outside $HOME, which the Podman VM cannot see")
			return nil, .Refused
		}
		out = bridge_sandbox_wrapped_argv_vm(spec, ctl, log_dir, vm, context.temp_allocator)
	} else {
		out = bridge_sandbox_wrapped_argv(spec, ctl, log_dir, context.temp_allocator)
	}
	cloned := make([]string, len(out), allocator)
	for x, i in out do cloned[i] = strings.clone(x, allocator)
	return cloned, .Wrapped
}
