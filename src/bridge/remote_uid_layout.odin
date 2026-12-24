// Agent uid separation (C3.4, plan docs/plans/c3-remote-bridge-runtime-increments.md
// rev 3 §3.6). Remote mode only: a local bridge never reads anything in this file
// beyond bridge_remote_uid_active(), which is false for it.
//
// Users in the remote container:
//   root (PID 1, remote-entry)  starts the uid helper, then forks the bridge as heimdall
//   heimdall (uid 1000)         the bridge: tokens, keyring, state blob, bare mirrors
//   box (uid 1001)              ham-pty-host and every agent; the managed clones and
//                               worktrees are box's
//   uid helper (root)           the only process that keeps CAP_SETUID: accepts uid 1000
//                               only, runs a fixed set of commands as box only
//
// Paths (remote_uid_layout_default; tests point them at a scratch tree):
//   /home/heimdall                       bridge HOME and state root (0700)
//   /home/heimdall/mirrors/<repo>.git     bridge-owned bare mirrors (network git)
//   /home/heimdall/.heimdall              bridge delivery files (merge receipts, marks)
//   /home/box                            box HOME; /home/box/.heimdall is the delivery
//                                        home (repos/<repo>.git clones, worktrees/)
//   /run/heimdall/helper/uid-helper.sock root:heimdall 0750 dir: the helper's socket
//   /run/heimdall/pty/pty-host.sock      box:heimdall 2750 dir: ham-pty-host's socket
//   /run/heimdall/agents                 heimdall:box 2750: agent run dirs + bridge.sock
//   /run/heimdall/bundles-in             heimdall:box 2750: inbound bundles (box reads)
//   /run/heimdall/handoff                root:heimdall 0750: outbound bundles (0640)
//
//   /opt/heimdall/acp-runtimes           heimdall:box 2750: the ACP adapters the image
//                                        installs at build time (box reads and runs them)
//
// The agents' environment (C3.5): HOME=/home/box, USER=LOGNAME=box in every spawn the
// bridge sends to ham-pty-host (remote_uid_agent_env_pair), so the Claude home the
// provider-home bootstrap writes as box (op claude_home) is the one agents use.
//
// Left for C3.5 (processes that still run as heimdall on box-influenced input, and
// cross-uid gaps; status after C3.5 in scripts/remote-bridge/RESULTS.md):
//   - language servers run as heimdall with their working directory in box's tree
//     (lsp_session.odin, the lsp spawn; gated by the sealed start and
//     lsp_allowed_commands)
//   - the shared browser runs as heimdall: a file:// URL reads as heimdall if an agent
//     can drive it (browser_session.odin, the browser spawn)
//   - bridge_agent_process_find_by_instance reads /proc/<pid>/environ, which fails
//     across uids, so it reports "not found" for box's agents
//   - UI VCS push/pull is refused on a cloud bridge (delivery's mirror path only)
//   - liveness reap and force reset still signal agent pids directly from the bridge
//     (heimdall cannot signal box; only the drain goes through the helper)
//   - agent write access to their run dirs depends on the image (the agents dir is
//     heimdall:box 2750: box reads, cannot write)
package main

import "base:runtime"
import "core:strings"
import "core:sync"

REMOTE_BRIDGE_UID :: u32(1000)
REMOTE_BOX_UID :: u32(1001)
// The env marker remote-entry gives the bridge when the helper runs (its socket path).
REMOTE_UID_HELPER_ENV :: "HEIMDALL_UID_HELPER_SOCKET"

Remote_Uid_Layout :: struct {
	bridge_uid, bridge_gid, box_uid, box_gid: u32,
	bridge_home, box_home:                    string,
	helper_socket, pty_dir, agents_dir:       string,
	bundles_in, handoff:                      string,
	acp_runtimes:                             string,
}

remote_uid_layout_default :: proc() -> Remote_Uid_Layout {
	return Remote_Uid_Layout{
		bridge_uid = REMOTE_BRIDGE_UID, bridge_gid = REMOTE_BRIDGE_UID, box_uid = REMOTE_BOX_UID, box_gid = REMOTE_BOX_UID,
		bridge_home = "/home/heimdall", box_home = "/home/box",
		helper_socket = "/run/heimdall/helper/uid-helper.sock", pty_dir = "/run/heimdall/pty",
		agents_dir = "/run/heimdall/agents", bundles_in = "/run/heimdall/bundles-in", handoff = "/run/heimdall/handoff",
		acp_runtimes = REMOTE_ACP_RUNTIMES_DIR,
	}
}

// Set once at start (bridge_remote_uid_activate) or by a test; read everywhere.
bridge_remote_uid_layout: Remote_Uid_Layout
@(private = "file")
bridge_remote_uid_on: bool

// bridge_remote_uid_active: remote mode with the uid helper running. Everything in C3.4
// is gated on it; a local bridge (and a remote bridge started without root, the C3.1
// harness) keeps its unchanged behaviour.
bridge_remote_uid_active :: proc() -> bool {
	return sync.atomic_load(&bridge_remote_uid_on)
}

// bridge_remote_uid_activate: called in the bridge after the boot values are read. The
// helper socket comes from remote-entry (root); the layout is the fixed default.
bridge_remote_uid_activate :: proc(socket: string) -> bool {
	if !bridge_remote_mode_active() || strings.trim_space(socket) == "" do return false
	l := remote_uid_layout_default()
	l.helper_socket = strings.clone(socket, runtime.heap_allocator())
	bridge_remote_uid_layout = l
	sync.atomic_store(&bridge_remote_uid_on, true)
	return true
}

// bridge_remote_uid_set_for_test switches the gate on or off with a scratch layout.
bridge_remote_uid_set_for_test :: proc(l: Remote_Uid_Layout, on: bool) {
	bridge_remote_uid_layout = l
	sync.atomic_store(&bridge_remote_uid_on, on)
}

// The image's pre-installed ACP adapters (scripts/remote-bridge/Dockerfile, C0 change 6).
REMOTE_ACP_RUNTIMES_DIR :: "/opt/heimdall/acp-runtimes"

// remote_uid_acp_runtimes_base: in uid-separated remote mode, the directory the ACP
// adapter roots live under (box must read and run them; the bridge's own data dir is
// 0700). "" elsewhere: the data dir as on any bridge.
remote_uid_acp_runtimes_base :: proc() -> string {
	if !bridge_remote_uid_active() do return ""
	return strings.trim_right(bridge_remote_uid_layout.acp_runtimes, "/")
}

// remote_uid_agent_env_pair: an agent spawn's (name, value) in uid-separated remote
// mode: the agents run as box, so their HOME, USER and LOGNAME are box's, never the
// bridge's (which box can neither read nor write). Other pairs are unchanged.
remote_uid_agent_env_pair :: proc(name, value: string) -> string {
	if !bridge_remote_uid_active() do return value
	switch name {
	case "HOME":            return bridge_remote_uid_layout.box_home
	case "USER", "LOGNAME": return "box"
	}
	return value
}

// remote_uid_path_under: path is root itself or inside it (lexically; both absolute).
remote_uid_path_under :: proc(path, root: string) -> bool {
	r := strings.trim_right(root, "/")
	p := strings.trim_right(path, "/")
	if r == "" || !strings.has_prefix(p, "/") do return false
	if strings.contains(p, "/../") || strings.has_suffix(p, "/..") || strings.contains(p, "/./") do return false
	return p == r || strings.has_prefix(p, strings.concatenate({r, "/"}, context.temp_allocator))
}

// bridge_remote_box_path: in uid-separated remote mode, a path the bridge must never
// run git in (or write to): it belongs to box.
bridge_remote_box_path :: proc(path: string) -> bool {
	return bridge_remote_uid_active() && remote_uid_path_under(path, bridge_remote_uid_layout.box_home)
}

// The delivery home (clones, worktrees) is box's; the bridge keeps its own delivery
// files (merge receipts, worktree marks) and the mirrors in its home.
remote_uid_box_delivery_home :: proc() -> string {
	return strings.concatenate({strings.trim_right(bridge_remote_uid_layout.box_home, "/"), "/.heimdall"}, context.temp_allocator)
}

remote_uid_bridge_delivery_home :: proc() -> string {
	return strings.concatenate({strings.trim_right(bridge_remote_uid_layout.bridge_home, "/"), "/.heimdall"}, context.temp_allocator)
}

remote_uid_mirrors_dir :: proc() -> string {
	return strings.concatenate({strings.trim_right(bridge_remote_uid_layout.bridge_home, "/"), "/mirrors"}, context.temp_allocator)
}

remote_uid_pty_socket :: proc() -> string {
	return strings.concatenate({strings.trim_right(bridge_remote_uid_layout.pty_dir, "/"), "/pty-host.sock"}, context.temp_allocator)
}

// delivery_bridge_home: where the BRIDGE writes its own delivery files (merge receipts,
// worktree marks). The delivery home itself everywhere else.
delivery_bridge_home :: proc() -> string {
	if bridge_remote_uid_active() do return remote_uid_bridge_delivery_home()
	return delivery_home()
}
