package main

// Child processes for app code preparation: git, and the manifest's build commands.
//
// bridge_process_run_capture is not used: it kills only the direct child, has no working
// directory, and silently truncates output at 1 MiB, which would turn a long file list into a
// wrong one. Here every child leads its own process group, the whole group is killed at the end,
// and too much output is an error.

import "core:crypto"
import "core:os"
import "core:strings"
import "core:time"

Bridge_App_Exec_End :: enum {Exited, Not_Started, Busy, Timed_Out, Output_Limit}

Bridge_App_Exec :: struct {
	end:       Bridge_App_Exec_End,
	exit_code: int,
	output:    string, // temp-allocated
}

Bridge_App_Exec_Options :: struct {
	cwd:          string,
	stdin:        ^os.File, // optional caller-owned input
	env:          []string,
	timeout:      time.Duration,
	output_limit: int, // more than this ends the child
	tail:         int, // > 0 keeps only the last bytes instead of everything
	sensitive:    bool, // bounded fixed capture, caller wipes returned bytes
}

// bridge_app_exec runs argv (argv[0] is an absolute path) with no input. The result lives in the
// temp allocator.
bridge_app_exec :: proc(argv: []string, opts: Bridge_App_Exec_Options) -> (result: Bridge_App_Exec) {
	result.end = .Not_Started
	result.exit_code = -1
	if !bridge_process_slot_try_acquire() {
		result.end = .Busy
		return
	}
	defer bridge_process_slot_release()

	input := opts.stdin
	is_default_input := input==nil
	if is_default_input {
		var_err: os.Error
		input,var_err=os.open("NUL" when ODIN_OS == .Windows else "/dev/null")
		if var_err!=nil do return
	}
	defer if is_default_input do os.close(input)
	out_r, out_w, pipe_err := os.pipe()
	if pipe_err != nil do return
	defer os.close(out_r)
	process, started := bridge_model_process_start({command = argv, env = opts.env, working_dir = opts.cwd, stdin = input, stdout = out_w, stderr = out_w})
	os.close(out_w)
	if !started do return

	kept := make([dynamic]byte, 0, opts.output_limit if opts.sensitive else 0, context.temp_allocator)
	total := 0
	// drain empties the pipe; it returns false once the output limit is passed.
	drain :: proc(pipe: ^os.File, kept: ^[dynamic]byte, total: ^int, opts: Bridge_App_Exec_Options) -> (read_any, ok: bool) {
		buf: [16 * 1024]byte
		defer if opts.sensitive do crypto.zero_explicit(&buf, size_of(buf))
		for {
			ready, ready_err := os.pipe_has_data(pipe)
			if ready_err != nil || !ready do return read_any, true
			n, read_err := os.read(pipe, buf[:])
			if read_err != nil || n <= 0 do return read_any, true
			read_any = true
			total^ += n
			if total^ > opts.output_limit do return read_any, false
			append(kept, ..buf[:n])
			if opts.tail > 0 && len(kept) > 2 * opts.tail do remove_range(kept, 0, len(kept) - opts.tail)
		}
	}
	deadline := time.time_add(time.now(), opts.timeout)
	for {
		exited := bridge_app_process_exited(process)
		read_any, within := drain(out_r, &kept, &total, opts)
		if !within {
			result.end = .Output_Limit
			break
		}
		if exited {
			result.end = .Exited
			break
		}
		if time.diff(time.now(), deadline) <= 0 {
			result.end = .Timed_Out
			break
		}
		if !read_any do time.sleep(5 * time.Millisecond)
	}
	// Always before reaping, so nothing the child left behind outlives it and the group id
	// cannot have been reused.
	bridge_model_process_kill(process)
	state, wait_err := os.process_wait(process, 2 * time.Second)
	if wait_err == nil && state.exited && result.end == .Exited do result.exit_code = state.exit_code
	if opts.tail > 0 && len(kept) > opts.tail do remove_range(&kept, 0, len(kept) - opts.tail)
	result.output = string(kept[:])
	return
}

// bridge_app_env is the bridge's environment without its own settings and without GIT_*
// variables, which could redirect git to another repository. Extra entries are appended.
bridge_app_env :: proc(extra: []string) -> []string {
	env := make([dynamic]string, context.temp_allocator)
	current, err := os.environ(context.temp_allocator)
	if err == nil {
		next: for entry in current {
			for prefix in ([]string{"HEIMDALL_", "HAM_", "NINJY_", "BRIDGE_", "GIT_", "SSH_ASKPASS=", "CLAUDECODE="}) {
				if strings.has_prefix(entry, prefix) do continue next
			}
			for item in extra {
				if equals := strings.index_byte(item, '='); equals > 0 && strings.has_prefix(entry, item[:equals + 1]) do continue next
			}
			append(&env, entry)
		}
	}
	append(&env, ..extra)
	return env[:]
}

// bridge_app_git runs git with no prompts, hooks, fsmonitor, background maintenance or optional
// index locks, so reading the owner's checkout never writes to it. The owner's own git
// configuration and credential helpers apply. git's error text is dropped on purpose: it can
// contain a remote URL with credentials.
bridge_app_git :: proc(cwd: string, args: []string, config: []Bridge_App_Git_Config = nil, timeout := VCS_LOCAL_TIMEOUT, output_limit := BRIDGE_APP_GIT_OUTPUT_MAX) -> Bridge_App_Exec {
	// Uid-separated remote mode (C3.4): never as the bridge uid in box's repositories.
	if !bridge_remote_git_direct_allowed(cwd) do return {end = .Not_Started, exit_code = -1}
	git := bridge_runtime_find_on_path("git")
	defer delete(git)
	if git == "" do return {end = .Not_Started, exit_code = -1}
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, git)
	for setting in ([]string{
		"core.hooksPath=/dev/null", "core.fsmonitor=false", "protocol.ext.allow=never",
		"gc.auto=0", "maintenance.auto=false", "submodule.recurse=false", "fetch.recurseSubmodules=false",
	}) {
		append(&argv, "-c", setting)
	}
	append(&argv, ..args)
	extra := make([dynamic]string, context.temp_allocator)
	append(&extra, "LC_ALL=C", "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0")
	if len(config) > 0 {
		// Through the environment: a URL or header can hold a credential and argv is public.
		append(&extra, bridge_app_join("GIT_CONFIG_COUNT=", bridge_app_itoa(len(config))))
		for entry, i in config {
			append(&extra, bridge_app_join("GIT_CONFIG_KEY_", bridge_app_itoa(i), "=", entry.key))
			append(&extra, bridge_app_join("GIT_CONFIG_VALUE_", bridge_app_itoa(i), "=", entry.value))
		}
	}
	return bridge_app_exec(argv[:], {cwd = cwd, env = bridge_app_env(extra[:]), timeout = timeout, output_limit = output_limit})
}

bridge_app_git_ok :: proc(run: Bridge_App_Exec) -> bool {
	return run.end == .Exited && run.exit_code == 0
}
