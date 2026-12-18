#+build windows
package main

import "core:fmt"
import "core:os"

ctl_sandbox_command :: proc(cmd: []string, args: []string) {
	fmt.eprintln("ham-ctl sandbox: sandboxed agents run on Linux only")
	os.exit(2)
}
