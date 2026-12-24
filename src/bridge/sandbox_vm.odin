#+build !windows
package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"

// macOS sandbox runtime: the Podman VM (docs/specs/sandboxed-agents.md §5.2,
// §5.3; MR0 findings docs/spikes/macos-runtime-findings.md, MR2).
//
// The bridge owns the VM's lifetime from its own long-lived process: it starts a
// stopped machine detached (own session, so no short-lived parent takes it
// down), waits for the previous gvproxy/krunkit to exit first (MR0 restart
// race), and calls the VM healthy only after a successful ssh with the pinned
// host key. While the VM is unhealthy every sandbox launch fails closed. The
// Linux ham-ctl the VM side runs comes only from the digest-pinned image, keyed
// on the digest and recorded by sha256.

SANDBOX_VM_DEFAULT_MACHINE :: "podman-machine-default"
SANDBOX_VM_BOOT_WAIT       :: 90 * time.Second
SANDBOX_VM_HELPERS_WAIT    :: 30 * time.Second
SANDBOX_VM_MONITOR_EVERY   :: 30 * time.Second
SANDBOX_VM_HELPER_DIR      :: ".local/share/heimdall-sandbox/bin" // in the VM user's home

Sandbox_VM :: struct {
	podman:      string, // the Mac's podman client
	machine:     string,
	ssh_port:    int,
	ssh_user:    string,
	identity:    string,
	known_hosts: string, // bridge-owned, holds only the pinned VM host key
	helper:      string, // VM path of the image's ham-ctl
	helper_sha:  string,
	image_ref:   string, // the image the helper came from
}

@(private = "file")
sandbox_vm_mutex: sync.Mutex
@(private = "file")
sandbox_vm: Sandbox_VM // heap-owned strings, under sandbox_vm_mutex
sandbox_vm_healthy: bool // atomic

// sandbox_vm_runner runs a host command for the VM code (fake in tests).
sandbox_vm_runner: proc(args: []string) -> (string, bool) = vcs_run

// bridge_sandbox_vm_podman_path: the Mac's podman client. A launchd-started
// bridge has a short PATH, so the Homebrew and /usr/local locations are tried too.
bridge_sandbox_vm_podman_path :: proc() -> string {
	if p := strings.trim_space(os.get_env("HEIMDALL_PODMAN", context.temp_allocator)); strings.has_prefix(p, "/") do return p
	path := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split(path, ":", context.temp_allocator) {
		if dir == "" do continue
		cand, _ := filepath.join({dir, "podman"}, context.temp_allocator)
		if os.exists(cand) do return cand
	}
	for cand in ([]string{"/opt/homebrew/bin/podman", "/usr/local/bin/podman", "/opt/podman/bin/podman"}) {
		if os.exists(cand) do return cand
	}
	return ""
}

Sandbox_VM_Inspect :: struct {
	state:    string,
	rootful:  bool,
	port:     int,
	user:     string,
	identity: string,
}

SANDBOX_VM_INSPECT_FORMAT :: "{{.State}}|{{.Rootful}}|{{.SSHConfig.Port}}|{{.SSHConfig.RemoteUsername}}|{{.SSHConfig.IdentityPath}}"

// bridge_sandbox_vm_parse_inspect parses SANDBOX_VM_INSPECT_FORMAT output.
bridge_sandbox_vm_parse_inspect :: proc(out: string) -> (vi: Sandbox_VM_Inspect, ok: bool) {
	f := strings.split(strings.trim_space(out), "|", context.temp_allocator)
	if len(f) != 5 do return
	port, port_ok := strconv.parse_int(f[2], 10)
	if !port_ok || port <= 0 || port > 65535 || (f[1] != "true" && f[1] != "false") do return
	if f[3] == "" || !strings.has_prefix(f[4], "/") do return
	return {state = f[0], rootful = f[1] == "true", port = port, user = f[3], identity = f[4]}, true
}

// bridge_sandbox_vm_ssh_args: ssh into the VM with the pinned host key only
// (user ssh config ignored). Matches ctl_sandbox_vm_ssh_args in ham-ctl.
bridge_sandbox_vm_ssh_args :: proc(vm: Sandbox_VM, remote: string, allocator := context.temp_allocator) -> []string {
	a := make([dynamic]string, allocator)
	append(&a, "/usr/bin/ssh", "-F", "/dev/null", "-p", fmt.aprintf("%d", vm.ssh_port, allocator = allocator), "-i", vm.identity,
		"-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
		"-o", strings.concatenate({"UserKnownHostsFile=", vm.known_hosts}, allocator), "-o", "GlobalKnownHostsFile=/dev/null",
		"-o", strings.concatenate({"HostKeyAlias=", contracts.SANDBOX_VM_HOST_KEY_ALIAS}, allocator),
		"-o", "LogLevel=ERROR", "-o", "ConnectTimeout=10", "-T",
		strings.concatenate({vm.ssh_user, "@127.0.0.1"}, allocator), "--", remote)
	return a[:]
}

// bridge_sandbox_vm_known_hosts_line: the pinned entry for a host key line
// ("<type> <base64> [comment]") read from the VM. "" when it is not a key.
bridge_sandbox_vm_known_hosts_line :: proc(pub: string, allocator := context.temp_allocator) -> string {
	f := strings.fields(strings.trim_space(pub), context.temp_allocator)
	if len(f) < 2 do return ""
	switch f[0] {
	case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa":
	case: return ""
	}
	for ch in transmute([]byte)f[1] {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '+', '/', '=':
		case: return ""
		}
	}
	return strings.concatenate({contracts.SANDBOX_VM_HOST_KEY_ALIAS, " ", f[0], " ", f[1], "\n"}, allocator)
}

// bridge_sandbox_vm_helper_script extracts the image's ham-ctl into the VM user's
// home, keyed on the image digest, and prints its sha256. The ref is checked
// (repo@sha256:<64 hex>) and quoted, so nothing from it reaches the shell.
bridge_sandbox_vm_helper_script :: proc(image_ref: string, allocator := context.temp_allocator) -> (script: string, helper_rel: string, ok: bool) {
	at := strings.last_index(image_ref, "@sha256:")
	if at <= 0 || !bridge_sandbox_image_ref_pinned(image_ref) do return
	for ch in transmute([]byte)image_ref {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '/', ':', '-', '_', '@':
		case: return
		}
	}
	digest := image_ref[at + len("@sha256:"):]
	helper_rel = strings.concatenate({SANDBOX_VM_HELPER_DIR, "/ham-ctl-", digest[:16]}, allocator)
	script = strings.concatenate({
		"set -eu; umask 077; d=\"$HOME/", SANDBOX_VM_HELPER_DIR, "\"; f=\"$HOME/", helper_rel, "\"; mkdir -p \"$d\"; ",
		"if [ ! -x \"$f\" ]; then c=$(podman create --pull=never -- '", image_ref, "'); ",
		"trap 'podman rm -f \"$c\" >/dev/null 2>&1' EXIT; ",
		"podman cp \"$c:/usr/local/bin/ham-ctl\" \"$f.tmp\"; chmod 0700 \"$f.tmp\"; mv \"$f.tmp\" \"$f\"; fi; ",
		"printf '%s ' \"$f\"; sha256sum \"$f\" | cut -d' ' -f1",
	}, allocator)
	return script, helper_rel, true
}

// bridge_sandbox_vm_snapshot copies the current VM settings (temp strings).
bridge_sandbox_vm_snapshot :: proc() -> (vm: Sandbox_VM, healthy: bool) {
	sync.mutex_lock(&sandbox_vm_mutex)
	defer sync.mutex_unlock(&sandbox_vm_mutex)
	a := context.temp_allocator
	vm = Sandbox_VM{
		podman = strings.clone(sandbox_vm.podman, a), machine = strings.clone(sandbox_vm.machine, a),
		ssh_port = sandbox_vm.ssh_port, ssh_user = strings.clone(sandbox_vm.ssh_user, a), identity = strings.clone(sandbox_vm.identity, a),
		known_hosts = strings.clone(sandbox_vm.known_hosts, a), helper = strings.clone(sandbox_vm.helper, a),
		helper_sha = strings.clone(sandbox_vm.helper_sha, a), image_ref = strings.clone(sandbox_vm.image_ref, a),
	}
	return vm, sync.atomic_load(&sandbox_vm_healthy)
}

// bridge_sandbox_vm_set replaces the VM settings (cloned to the heap).
bridge_sandbox_vm_set :: proc(vm: Sandbox_VM) {
	h := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_vm_mutex)
	defer sync.mutex_unlock(&sandbox_vm_mutex)
	old := sandbox_vm
	sandbox_vm = Sandbox_VM{
		podman = strings.clone(vm.podman, h), machine = strings.clone(vm.machine, h), ssh_port = vm.ssh_port,
		ssh_user = strings.clone(vm.ssh_user, h), identity = strings.clone(vm.identity, h), known_hosts = strings.clone(vm.known_hosts, h),
		helper = strings.clone(vm.helper, h), helper_sha = strings.clone(vm.helper_sha, h), image_ref = strings.clone(vm.image_ref, h),
	}
	for s in ([]string{old.podman, old.machine, old.ssh_user, old.identity, old.known_hosts, old.helper, old.helper_sha, old.image_ref}) do delete(s, h)
}

@(private = "file")
sandbox_vm_machine_name :: proc() -> string {
	if m := strings.trim_space(os.get_env("HEIMDALL_PODMAN_MACHINE", context.temp_allocator)); m != "" do return m
	return SANDBOX_VM_DEFAULT_MACHINE
}

@(private = "file")
sandbox_vm_inspect :: proc(podman, machine: string) -> (Sandbox_VM_Inspect, bool) {
	out, ok := sandbox_vm_runner({podman, "machine", "inspect", "--format", SANDBOX_VM_INSPECT_FORMAT, "--", machine})
	defer delete(out)
	if !ok do return {}, false
	// The parsed fields point into `out`: copy them before it is freed.
	vi, parsed := bridge_sandbox_vm_parse_inspect(strings.clone(out, context.temp_allocator))
	return vi, parsed
}

// sandbox_vm_helpers_alive: a previous run of THIS machine's gvproxy/krunkit/
// vfkit is still exiting. Matched on the command line, which names the machine
// (gvproxy's socket and pid files, krunkit's EFI store), so another VM on the
// same Mac does not hold this one back.
@(private = "file")
sandbox_vm_helpers_alive :: proc(machine: string) -> bool {
	out, found := sandbox_vm_runner({"/usr/bin/pgrep", "-f", "--", bridge_sandbox_vm_helper_pattern(machine)})
	delete(out)
	return found
}

// bridge_sandbox_vm_helper_pattern: the pgrep -f (extended regex) pattern for
// this machine's VM helpers; regex metacharacters in the name are escaped.
bridge_sandbox_vm_helper_pattern :: proc(machine: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "(gvproxy|krunkit|vfkit) .*")
	for c in machine {
		if strings.contains_rune(`\.^$|?*+()[]{}`, c) do strings.write_byte(&b, '\\')
		strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

// sandbox_vm_start_detached starts the machine in its own session with output
// to <state>/sandbox-vm/start.log. The bridge does not wait for the start
// command: health is a successful ssh (MR0 rule 5).
@(private = "file")
sandbox_vm_start_detached :: proc(podman, machine, log_path: string) -> bool {
	argv := []cstring{
		strings.clone_to_cstring(podman, context.temp_allocator), "machine", "start", "--no-info",
		strings.clone_to_cstring(machine, context.temp_allocator), nil,
	}
	clog := strings.clone_to_cstring(log_path, context.temp_allocator)
	// The VM helpers (gvproxy, krunkit) outlive the bridge: they must inherit
	// none of its fds (hub connection, listeners, sockets). The fd bound is read
	// before fork; the child only makes async-signal-safe calls.
	max_fd := sandbox_vm_child_fd_bound()
	pid := posix.fork()
	if pid < 0 do return false
	if pid == 0 {
		_ = posix.setsid()
		_ = posix.chdir("/") // never pin the bridge's cwd
		null := posix.open("/dev/null", {})
		if null >= 0 do posix.dup2(null, 0)
		out := posix.open(clog, {.WRONLY, .CREAT, .APPEND}, {.IRUSR, .IWUSR})
		if out >= 0 {
			posix.dup2(out, 1)
			posix.dup2(out, 2)
		} else if null >= 0 {
			posix.dup2(null, 1)
			posix.dup2(null, 2)
		}
		// Every fd above stderr, including null/out themselves.
		for fd in 3..<max_fd do posix.close(posix.FD(fd))
		posix.execv(argv[0], raw_data(argv))
		posix._exit(127)
	}
	// Reap the start command whenever it ends; the VM itself lives on.
	thread.run_with_poly_data(int(pid), proc(pid: int) {
		status: i32
		for posix.waitpid(posix.pid_t(pid), &status, {}) < 0 && posix.errno() == .EINTR {}
	})
	return true
}

// sandbox_vm_child_fd_bound: one past the highest fd the start child closes:
// the soft RLIMIT_NOFILE, capped so an "unlimited" limit stays a short loop.
@(private = "file")
sandbox_vm_child_fd_bound :: proc() -> int {
	SANDBOX_VM_CHILD_FD_CAP :: 65536
	rl: posix.rlimit
	if posix.getrlimit(.NOFILE, &rl) != .OK || rl.rlim_cur == posix.RLIM_INFINITY || rl.rlim_cur > SANDBOX_VM_CHILD_FD_CAP do return SANDBOX_VM_CHILD_FD_CAP
	return max(int(rl.rlim_cur), 3)
}

// sandbox_vm_ssh_ok: the VM answers ssh with the pinned key.
@(private = "file")
sandbox_vm_ssh_ok :: proc(vm: Sandbox_VM) -> bool {
	out, ok := sandbox_vm_runner(bridge_sandbox_vm_ssh_args(vm, "true"))
	delete(out)
	return ok
}

// sandbox_vm_pin_host_key writes the bridge-owned known_hosts once, from the
// VM's own host key read over podman's ssh (first use). Afterwards every ssh
// requires exactly that key.
@(private = "file")
sandbox_vm_pin_host_key :: proc(vm: Sandbox_VM) -> bool {
	if os.exists(vm.known_hosts) do return true
	out, ok := sandbox_vm_runner({vm.podman, "machine", "ssh", vm.machine, "cat /etc/ssh/ssh_host_ed25519_key.pub"})
	defer delete(out)
	if !ok do return false
	line := bridge_sandbox_vm_known_hosts_line(out)
	if line == "" do return false
	_ = os.make_directory_all(filepath.dir(vm.known_hosts))
	tmp := strings.concatenate({vm.known_hosts, ".tmp"}, context.temp_allocator)
	f, err := os.open(tmp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if err != nil do return false
	_, werr := os.write(f, transmute([]byte)line)
	os.close(f)
	if werr != nil do return false
	return os.rename(tmp, vm.known_hosts) == nil
}

// bridge_sandbox_vm_ensure_image brings the VM to healthy for image_ref: the
// VM running and answering ssh with its pinned key, the image present with the
// bridge's version label (bridge_sandbox_detect_run, through the Mac's podman
// client), and the image's ham-ctl extracted into the VM. Any missing piece
// leaves the VM unhealthy, so launches fail closed.
bridge_sandbox_vm_ensure_image :: proc(image_ref, podman: string) -> bool {
	vm, running := sandbox_vm_ensure_running(podman)
	if !running do return false
	if !bridge_sandbox_detect_run(image_ref, podman) {
		fmt.println("bridge sandbox: image", image_ref, "is missing in the Podman VM or its version label does not match")
		return false
	}
	return sandbox_vm_extract_helper(&vm, image_ref)
}

@(private = "file")
sandbox_vm_ensure_running :: proc(podman: string) -> (vm: Sandbox_VM, ok: bool) {
	if podman == "" {
		fmt.println("bridge sandbox: no podman client found (PATH, /opt/homebrew/bin, /usr/local/bin)")
		return
	}
	machine := sandbox_vm_machine_name()
	state_dir := bridge_sandbox_state_dir("sandbox-vm")
	if state_dir == "" do return
	_ = os.make_directory_all(state_dir)
	vi, inspected := sandbox_vm_inspect(podman, machine)
	if !inspected {
		fmt.println("bridge sandbox: podman machine", machine, "not found")
		return
	}
	if vi.rootful {
		fmt.println("bridge sandbox: podman machine", machine, "is rootful; sandbox boxes need a rootless machine")
		return
	}
	known, _ := filepath.join({state_dir, "known_hosts"}, context.temp_allocator)
	vm = Sandbox_VM{podman = podman, machine = machine, ssh_port = vi.port, ssh_user = vi.user, identity = vi.identity, known_hosts = known}
	if vi.state != "running" {
		// MR0 rule 5: a start while the old helpers are still exiting rolls back
		// yet reports running. Wait for them to be gone first.
		deadline := time.time_add(time.now(), SANDBOX_VM_HELPERS_WAIT)
		for sandbox_vm_helpers_alive(machine) {
			if time.diff(time.now(), deadline) <= 0 {
				fmt.println("bridge sandbox: the previous Podman VM helpers did not exit; not starting the VM")
				return
			}
			time.sleep(500 * time.Millisecond)
		}
		log_path, _ := filepath.join({state_dir, "start.log"}, context.temp_allocator)
		fmt.println("bridge sandbox: starting podman machine", machine)
		if !sandbox_vm_start_detached(podman, machine, log_path) do return
	}
	boot_deadline := time.time_add(time.now(), SANDBOX_VM_BOOT_WAIT)
	for {
		// The forwarded ssh port can change across starts: re-read it.
		if again, ok := sandbox_vm_inspect(podman, machine); ok {
			vm.ssh_port, vm.ssh_user, vm.identity = again.port, again.user, again.identity
			if again.state == "running" && sandbox_vm_pin_host_key(vm) && sandbox_vm_ssh_ok(vm) do break
		}
		if time.diff(time.now(), boot_deadline) <= 0 {
			fmt.println("bridge sandbox: the Podman VM did not answer ssh with its pinned host key; if the machine was recreated, remove", vm.known_hosts, "so the bridge pins the new key")
			return
		}
		time.sleep(time.Second)
	}
	return vm, true
}

@(private = "file")
sandbox_vm_extract_helper :: proc(vm: ^Sandbox_VM, image_ref: string) -> bool {
	script, _, script_ok := bridge_sandbox_vm_helper_script(image_ref)
	if !script_ok do return false
	out, extracted := sandbox_vm_runner(bridge_sandbox_vm_ssh_args(vm^, script))
	defer delete(out)
	f := strings.fields(strings.trim_space(strings.clone(out, context.temp_allocator)), context.temp_allocator)
	if !extracted || len(f) != 2 || len(f[1]) != 64 {
		fmt.println("bridge sandbox: cannot extract ham-ctl from", image_ref, "in the Podman VM")
		return false
	}
	vm.helper, vm.helper_sha, vm.image_ref = f[0], f[1], image_ref
	bridge_sandbox_vm_set(vm^)
	bridge_sandbox_vm_set_healthy(true)
	fmt.println("bridge sandbox: Podman VM", vm.machine, "healthy; helper", vm.helper, "sha256", vm.helper_sha)
	return true
}

@(private = "file")
sandbox_vm_monitor_running: bool

// bridge_sandbox_vm_set_healthy flips VM health and, on a change, has the
// bridge re-advertise its features: sandbox.podman is withdrawn while the VM is
// down and offered again once it is healthy (the hub's recovery waits for that,
// REQ-SBX-RES-1). Returns the previous value.
bridge_sandbox_vm_set_healthy :: proc(healthy: bool) -> bool {
	was := sync.atomic_exchange(&sandbox_vm_healthy, healthy)
	if was != healthy do sync.atomic_store(&bridge_acp_features_dirty, true)
	return was
}

// bridge_sandbox_vm_monitor_start checks the VM every SANDBOX_VM_MONITOR_EVERY
// (ssh with the pinned key). A failed check marks it unhealthy (launches fail
// closed) and runs bridge_sandbox_vm_ensure again, which restarts a stopped VM.
bridge_sandbox_vm_monitor_start :: proc() {
	if _, won := sync.atomic_compare_exchange_strong(&sandbox_vm_monitor_running, false, true); !won do return
	thread.run(proc() {
		for {
			time.sleep(SANDBOX_VM_MONITOR_EVERY)
			vm, _ := bridge_sandbox_vm_snapshot()
			if vm.ssh_port > 0 && sandbox_vm_ssh_ok(vm) {
				bridge_sandbox_vm_set_healthy(true)
			} else {
				if bridge_sandbox_vm_set_healthy(false) do fmt.println("bridge sandbox: the Podman VM stopped answering; sandbox launches fail until it is back")
				_ = bridge_sandbox_vm_ensure_image(vm.image_ref if vm.image_ref != "" else bridge_sandbox_image_ref_configured(), bridge_sandbox_vm_podman_path())
			}
			free_all(context.temp_allocator)
		}
	})
}

// bridge_sandbox_path_in_home: macOS mounts only $HOME paths into a box (the VM
// shares /Users over virtiofs at the same path; /tmp and /private are refused).
bridge_sandbox_path_in_home :: proc(path, home: string) -> bool {
	h := strings.trim_right(home, "/")
	if path == "" || h == "" || !strings.has_prefix(h, "/Users/") do return false
	clean, _ := filepath.clean(path, context.temp_allocator)
	return clean == path && strings.has_prefix(clean, strings.concatenate({h, "/"}, context.temp_allocator))
}
