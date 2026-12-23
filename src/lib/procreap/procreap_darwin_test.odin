#+build darwin
package procreap

// Regression tests for nix/patches/odin-core-os-process-posix-reap.patch
// (RCA art_18f3d292fcf28752 H1/H5). Each test counts the zombie children the
// test process is left with, by reaping every exited child with waitpid(-1).
// The two tests share reap_mutex so one never reaps the other's live child.

import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
reap_mutex: sync.Mutex

// reap_children reaps every exited child of this process, waiting up to grace
// for children that are still running to exit. zombies is how many it reaped;
// still_running is true when children were left alive after grace.
@(private = "file")
reap_children :: proc(grace: time.Duration) -> (zombies: int, still_running: bool) {
	start := time.tick_now()
	for {
		status: c.int
		pid := posix.waitpid(-1, &status, {.NOHANG})
		switch {
		case pid > 0:
			zombies += 1
		case pid == -1 && posix.errno() == .EINTR:
		case pid == -1:
			return // ECHILD: no children left.
		case time.tick_since(start) >= grace:
			return zombies, true
		case:
			time.sleep(10 * time.Millisecond)
		}
	}
}

// RT2: /bin/ps is setuid root on macOS, so the unpatched _process_open fails
// (proc_pid_rusage EPERM), process_start returns pid 0, process_wait returns
// Permission_Denied and the ps child is never reaped.
@(test)
test_process_exec_setuid_reaped_darwin :: proc(t: ^testing.T) {
	sync.mutex_lock(&reap_mutex)
	defer sync.mutex_unlock(&reap_mutex)

	baseline, _ := reap_children(0)
	testing.expect_value(t, baseline, 0)

	// Precondition: the binary must be setuid, or this proves nothing.
	st: posix.stat_t
	if !testing.expect(t, posix.stat("/bin/ps", &st) == .OK, "stat /bin/ps") do return
	if !testing.expect(t, .ISUID in st.st_mode, "/bin/ps is expected to be setuid on macOS") do return

	state, stdout, stderr, err := os.process_exec({command = {"/bin/ps", "-p", "1"}}, context.allocator)
	defer delete(stdout)
	defer delete(stderr)
	testing.expectf(t, err == nil, "process_exec(/bin/ps -p 1) error: %v", err)
	testing.expect(t, state.exited, "ps exited")
	testing.expect_value(t, state.exit_code, 0)
	testing.expect(t, state.pid > 0, "process state carries the real pid")

	zombies, running := reap_children(2 * time.Second)
	testing.expectf(t, zombies == 0, "zombie children after process_exec(/bin/ps): %d", zombies)
	testing.expect(t, !running, "no child left running")
}

// RT3 (RCA T2 repro): process_start fails after fork in three ways, four times
// each. The unpatched failure path waits on process.pid (0) instead of the
// forked pid, leaking one zombie per failure.
@(test)
test_process_start_post_fork_failures_reaped_darwin :: proc(t: ^testing.T) {
	sync.mutex_lock(&reap_mutex)
	defer sync.mutex_unlock(&reap_mutex)

	baseline, _ := reap_children(0)
	testing.expect_value(t, baseline, 0)

	dir, derr := os.make_directory_temp("", "procreap-*", context.allocator)
	if !testing.expectf(t, derr == nil, "make_directory_temp: %v", derr) do return
	defer delete(dir)
	defer os.remove_all(dir)

	exe_perm := os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User}
	// execve -> ENOENT: the interpreter does not exist.
	bad_shebang, _ := filepath.join({dir, "missing-interpreter.sh"}, context.allocator)
	defer delete(bad_shebang)
	testing.expect_value(t, os.write_entire_file(bad_shebang, "#!/nonexistent/procreap-interpreter\n", exe_perm), nil)
	// execve -> ENOEXEC: executable, but no shebang and not a binary.
	no_shebang, _ := filepath.join({dir, "no-shebang"}, context.allocator)
	defer delete(no_shebang)
	testing.expect_value(t, os.write_entire_file(no_shebang, "echo procreap\n", exe_perm), nil)
	// chdir -> ENOENT: the working directory does not exist.
	missing_dir, _ := filepath.join({dir, "does-not-exist"}, context.allocator)
	defer delete(missing_dir)

	cases := [3]os.Process_Desc{
		{command = {bad_shebang}},
		{command = {no_shebang}},
		{command = {"/usr/bin/true"}, working_dir = missing_dir},
	}

	ROUNDS :: 4
	errors := 0
	for desc in cases {
		for _ in 0 ..< ROUNDS {
			p, err := os.process_start(desc)
			if err != nil {
				errors += 1
				continue
			}
			// Unexpected success: do not leak it either.
			fmt.eprintfln("procreap: process_start(%v) unexpectedly succeeded", desc.command)
			_, _ = os.process_wait(p)
		}
	}
	testing.expect_value(t, errors, len(cases) * ROUNDS)

	zombies, running := reap_children(2 * time.Second)
	testing.expectf(t, zombies == 0, "zombie children after %d post-fork failures: %d", len(cases) * ROUNDS, zombies)
	testing.expect(t, !running, "no child left running")
}
