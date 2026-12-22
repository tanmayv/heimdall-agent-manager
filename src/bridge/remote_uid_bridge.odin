#+build !windows
// Agent uid separation (C3.4): the root side in remote-entry (directories, the helper,
// dropping the bridge to heimdall) and the bridge side (activation, file modes,
// ham-pty-host as box, quiescing agents through the helper).
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// ---- Root side (remote-entry, PID 1) ---------------------------------------------------

Remote_Uid_Dir :: struct {
	path:       string,
	uid, gid:   u32,
	mode:       posix.mode_t,
}

// remote_entry_uid_dirs: every directory the layout needs, its owner and mode.
remote_entry_uid_dirs :: proc(l: Remote_Uid_Layout) -> []Remote_Uid_Dir {
	rwx_u :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR}
	rx_g :: posix.mode_t{.IRGRP, .IXGRP}
	out := make([dynamic]Remote_Uid_Dir, context.temp_allocator)
	append(&out,
		Remote_Uid_Dir{l.bridge_home, l.bridge_uid, l.bridge_gid, rwx_u},
		// Box's home: setgid group heimdall, so the bridge can read box's worktrees
		// (never write them).
		Remote_Uid_Dir{l.box_home, l.box_uid, l.bridge_gid, rwx_u + rx_g + {.ISGID}},
		Remote_Uid_Dir{remote_uid_parent(l.helper_socket), 0, l.bridge_gid, rwx_u + rx_g},
		Remote_Uid_Dir{l.pty_dir, l.box_uid, l.bridge_gid, rwx_u + rx_g + {.ISGID}},
		Remote_Uid_Dir{l.agents_dir, l.bridge_uid, l.box_gid, rwx_u + rx_g + {.ISGID}},
		Remote_Uid_Dir{l.bundles_in, l.bridge_uid, l.box_gid, rwx_u + rx_g + {.ISGID}},
		Remote_Uid_Dir{l.handoff, 0, l.bridge_gid, rwx_u + rx_g},
	)
	return out[:]
}

// remote_entry_prepare_uid_dirs: as root, create the layout with its owners and modes
// (chmod after chown: chown clears the setgid bit).
remote_entry_prepare_uid_dirs :: proc(l: Remote_Uid_Layout) -> (ok: bool, why: string) {
	for d in remote_entry_uid_dirs(l) {
		if err := bridge_make_directory_all(d.path); err != nil && err != .Exist do return false, fmt.tprintf("mkdir %s", d.path)
		c := strings.clone_to_cstring(d.path, context.temp_allocator)
		if posix.chown(c, posix.uid_t(d.uid), posix.gid_t(d.gid)) != .OK do return false, fmt.tprintf("chown %s", d.path)
		if posix.chmod(c, d.mode) != .OK do return false, fmt.tprintf("chmod %s", d.path)
	}
	return true, ""
}

// remote_entry_pty_host_bin: what the helper starts as box (root's view).
remote_entry_pty_host_bin :: proc() -> string {
	if v := os.get_env("HEIMDALL_HAM_PTY_HOST_BIN", context.temp_allocator); strings.trim_space(v) != "" do return v
	if exe, err := os.get_executable_path(context.temp_allocator); err == nil {
		beside := strings.concatenate({remote_uid_parent(exe), "/ham-pty-host"}, context.temp_allocator)
		if os.exists(beside) do return beside
	}
	found := bridge_runtime_find_on_path("ham-pty-host")
	return strings.clone(found, context.temp_allocator) if found != "" else ""
}

// remote_entry_start_uid_helper: as root, prepare the layout and start
// `ham-bridge uid-helper` (root, minimal env); wait for its socket.
remote_entry_start_uid_helper :: proc(exe: string, l: Remote_Uid_Layout) -> (ok: bool, why: string) {
	if dok, dwhy := remote_entry_prepare_uid_dirs(l); !dok do return false, dwhy
	git := bridge_runtime_find_on_path("git")
	defer delete(git)
	if git == "" do return false, "git not found"
	argv := []string{exe, "uid-helper", "--socket", l.helper_socket, "--git", git, "--pty-host", remote_entry_pty_host_bin()}
	env := []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C"}
	_, err := os.process_start(os.Process_Desc{command = argv, env = env})
	if err != nil do return false, "cannot start the uid helper"
	for _ in 0 ..< 100 {
		if os.exists(l.helper_socket) do return true, ""
		time.sleep(50 * time.Millisecond)
	}
	return false, "the uid helper did not open its socket"
}

// remote_entry_uid_child_env: the bridge's env as heimdall (HOME, USER, the helper
// socket marker).
remote_entry_uid_child_env :: proc(env: []string, l: Remote_Uid_Layout, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, len(env) + 4, allocator)
	for e in env {
		if strings.has_prefix(e, "HOME=") || strings.has_prefix(e, "USER=") || strings.has_prefix(e, "LOGNAME=") || strings.has_prefix(e, REMOTE_UID_HELPER_ENV + "=") do continue
		append(&out, e)
	}
	append(&out, fmt.aprintf("HOME=%s", l.bridge_home, allocator = allocator), "USER=heimdall", "LOGNAME=heimdall",
		fmt.aprintf("%s=%s", REMOTE_UID_HELPER_ENV, l.helper_socket, allocator = allocator))
	return out[:]
}

// ---- Bridge side ---------------------------------------------------------------------------

// bridge_remote_uid_start: in the bridge after the restore. On when remote-entry started
// the helper (its socket in the env); then the bridge's files are made private and the
// bridge creates files 0640/0750 from here on (box reaches only the setgid dirs).
bridge_remote_uid_start :: proc() {
	if !bridge_remote_mode_active() do return
	socket := os.get_env(REMOTE_UID_HELPER_ENV, context.temp_allocator)
	posix.unsetenv(REMOTE_UID_HELPER_ENV)
	if socket == "" {
		fmt.eprintln("bridge remote mode: agent uid separation is OFF (remote-entry did not run as root): agents share the bridge's uid")
		return
	}
	if !bridge_remote_uid_activate(socket) do return
	if bridge_remote_root != "" do bridge_remote_uid_layout.bridge_home = bridge_remote_root
	posix.umask(posix.mode_t{.IWGRP, .IROTH, .IWOTH, .IXOTH})
	bridge_remote_uid_secure_files()
	fmt.println("bridge remote mode: agent uid separation on (agents run as box through the uid helper)")
}

// bridge_remote_uid_secure_files: HOME 0700; every dir under the bridge's config and
// data trees 0700 and every file 0600 (config, credential pair and journals, identity
// key, sealed wrap key, local-tokens.jsonl, the blob inputs).
bridge_remote_uid_secure_files :: proc() {
	home := bridge_remote_uid_layout.bridge_home
	if home == "" do return
	posix.chmod(strings.clone_to_cstring(home, context.temp_allocator), posix.mode_t{.IRUSR, .IWUSR, .IXUSR})
	for sub in ([]string{".config/heimdall", ".local/share/heimdall", "mirrors", ".heimdall"}) {
		remote_uid_chmod_tree(strings.concatenate({home, "/", sub}, context.temp_allocator))
	}
}

remote_uid_chmod_tree :: proc(path: string) {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil do return
	c := strings.clone_to_cstring(path, context.temp_allocator)
	#partial switch fi.type {
	case .Directory:
		posix.chmod(c, posix.mode_t{.IRUSR, .IWUSR, .IXUSR})
		entries, rerr := os.read_all_directory_by_path(path, context.temp_allocator)
		if rerr != nil do return
		for e in entries do remote_uid_chmod_tree(e.fullpath)
	case .Regular:
		posix.chmod(c, posix.mode_t{.IRUSR, .IWUSR})
	}
}

// bridge_remote_uid_pty_ensure: ham-pty-host runs as box, started by the helper; the
// bridge only connects to its socket.
bridge_remote_uid_pty_ensure :: proc(socket: string) -> bool {
	if bridge_pty_host_ping(socket) do return true
	resp, ok := bridge_uid_helper_call({op = "pty_host_start", as = "box"})
	if !ok || !resp.ok {
		fmt.eprintln("bridge pty-host: the uid helper did not start ham-pty-host as box:", resp.error)
		return false
	}
	deadline := time.tick_now()
	for time.duration_seconds(time.tick_since(deadline)) < 5 {
		if bridge_pty_host_ping(socket) do return true
		time.sleep(50 * time.Millisecond)
	}
	return false
}

// bridge_remote_uid_quiesce: drain step 2 through the helper, as box.
bridge_remote_uid_quiesce :: proc(pids: []int, grace_ms: int) -> (stopped, survivors: int, ok: bool) {
	resp, called := bridge_uid_helper_call({op = "quiesce", as = "box", pids = pids, grace_ms = grace_ms})
	if !called || !resp.ok do return 0, 0, false
	return resp.signalled, resp.survivors, true
}

// bridge_remote_uid_claude_home: the agents' Claude home (box's), written as box by
// the helper (op claude_home), trusting roots.
bridge_remote_uid_claude_home :: proc(roots: []string) -> bool {
	resp, called := bridge_uid_helper_call({op = "claude_home", as = "box", args = roots})
	return called && resp.ok
}

// bridge_provider_cli_run runs a provider CLI (`--version`, `plugin list --json`, an
// extension install step). In uid-separated remote mode it runs as box through the
// helper (op provider_cli), with box's fixed environment: the bridge's uid never runs
// a provider CLI against its own HOME, and the probe sees box's provider config, which
// is the one the agents use (C3.5b). env is then not used (a provider profile's env
// such as a config dir is not carried). Elsewhere: unchanged, as the bridge.
bridge_provider_cli_run :: proc(argv: []string, timeout: time.Duration, env: []string = nil) -> (stdout, stderr: string, exit_code: int, ok, timed_out: bool) {
	if !bridge_remote_uid_active() do return bridge_process_run_capture_status_env(argv, timeout, env)
	resp, called := bridge_uid_helper_call({op = "provider_cli", as = "box", args = argv, timeout_ms = int(time.duration_milliseconds(timeout))})
	if !called || !resp.ok do return strings.clone(""), strings.clone(resp.error if called else "the uid helper did not answer"), -1, false, false
	return strings.clone(resp.output), strings.clone(""), resp.exit, !resp.timed_out && resp.exit == 0, resp.timed_out
}

// bridge_remote_uid_share_socket: the bridge's agent socket, reachable by box: 0660,
// group box (set by the setgid agents dir; set again explicitly when possible).
bridge_remote_uid_share_socket :: proc(path: string) -> bool {
	c := strings.clone_to_cstring(path, context.temp_allocator)
	if posix.geteuid() == posix.uid_t(bridge_remote_uid_layout.bridge_uid) do posix.chown(c, posix.uid_t(~u32(0)), posix.gid_t(bridge_remote_uid_layout.box_gid))
	return posix.chmod(c, posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IWGRP}) == .OK
}

remote_uid_parent :: proc(path: string) -> string {
	i := strings.last_index_byte(strings.trim_right(path, "/"), '/')
	return path[:i] if i > 0 else "/"
}
