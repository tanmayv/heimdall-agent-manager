#+build windows
// Remote mode (C3.1) runs only in the Linux container. Its POSIX half
// (remote_entry_unix.odin, remote_reexec_unix.odin) and the forge credential helper
// (remote_git_credential.odin) are !windows; on Windows the bridge is never in remote
// mode, and these keep the shared code compiling.
package main

import "core:fmt"

bridge_remote_entry_command :: proc(args: []string) -> int {
	fmt.eprintln("ham-bridge: remote-entry runs only in the Linux container")
	return 2
}

bridge_remote_boot_load :: proc() -> Remote_Boot_Load {return .Not_Remote}

bridge_remote_drain_install :: proc() {}

bridge_remote_reexec :: proc(args: []string) -> int {return 1}

remote_git_identity :: proc() -> (name, email: string, ok: bool) {return "", "", false}

remote_git_forget :: proc() {}
