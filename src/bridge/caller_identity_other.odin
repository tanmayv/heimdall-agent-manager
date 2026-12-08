#+build !linux
#+build !darwin
package main

// No process identity here (Windows keeps the per-launch local token; see
// caller_identity.odin), so there is nothing to read.
caller_process_os_read :: proc(pid: i32) -> (Caller_Process, bool) {
	return {}, false
}
