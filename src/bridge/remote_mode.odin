// Remote mode (C3.1, plan docs/plans/c3-remote-bridge-runtime-increments.md rev 3 §3.1,
// §3.2, §3.7): the unchanged ham-bridge running in the per-user Cloudflare container.
//
// The container's entrypoint is `ham-bridge remote-entry` (PID 1). The Worker passes
// the bootstrap values as HEIMDALL_* environment variables (deploy/cloudflare README).
// remote-entry reads them, overwrites them in its own environment block, and forks the
// bridge with a CLEAN environment: the values go to the bridge over an inherited pipe
// (fd 3, HEIMDALL_REMOTE_BOOT_FD=3), which the bridge reads once and closes. So no
// process the bridge or an agent spawns inherits them, and the bridge's
// /proc/<pid>/environ never holds them. PID 1 forwards SIGTERM/SIGINT to the bridge,
// reaps children, and exits with the bridge's status.
//
// In the bridge, remote mode restores the state blob before anything reads config,
// saves it after every credential publication (bridge_refresh_after_publish) and on
// drain, and drains on SIGTERM: stop taking work, stop agents (SIGTERM, SIGKILL at
// 5 s), save state, exit 0, inside the Worker's 30 s deadline.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import procs "odin_test:supervisor/procs"
import httpc "odin_test:lib/httpc"

// The bootstrap names the Worker's Durable Object sets (deploy/cloudflare README).
@(rodata)
REMOTE_BOOT_VARS := [?]string{
	"HEIMDALL_REMOTE_OWNER", "HEIMDALL_HUB_URL", "HEIMDALL_STATE_URL", "HEIMDALL_STATE_TOKEN",
	"HEIMDALL_BOOT_TOKEN", "HEIMDALL_START_ID", "HEIMDALL_STATE_SECRET", "HEIMDALL_PAIR_CODE", "HEIMDALL_PAIR_SALT",
}
REMOTE_BOOT_FD_ENV :: "HEIMDALL_REMOTE_BOOT_FD"
REMOTE_BOOT_FD :: 3
REMOTE_BOOT_MAX_BYTES :: 16 * 1024

Remote_Boot :: struct {
	owner, hub_url, state_url, state_token, boot_token, start_id, state_secret, pair_code, pair_salt: string,
}

// bridge_remote: set once at start in remote mode (heap strings, never logged).
bridge_remote: Remote_Boot
bridge_remote_active: bool
bridge_remote_saver: Remote_State_Saver
bridge_remote_root: string
// Set once a drain starts: agent launches are refused from then on.
bridge_remote_draining: bool
// The served generation was older than the newest (fallback restore).
bridge_remote_fallback_restore: bool
bridge_remote_first_boot: bool

bridge_remote_mode_active :: proc() -> bool {
	return sync.atomic_load(&bridge_remote_active)
}

bridge_remote_is_draining :: proc() -> bool {
	return sync.atomic_load(&bridge_remote_draining)
}

@(private = "file")
remote_boot_field :: proc(b: ^Remote_Boot, name: string) -> ^string {
	switch name {
	case "HEIMDALL_REMOTE_OWNER":  return &b.owner
	case "HEIMDALL_HUB_URL":       return &b.hub_url
	case "HEIMDALL_STATE_URL":     return &b.state_url
	case "HEIMDALL_STATE_TOKEN":   return &b.state_token
	case "HEIMDALL_BOOT_TOKEN":    return &b.boot_token
	case "HEIMDALL_START_ID":      return &b.start_id
	case "HEIMDALL_STATE_SECRET":  return &b.state_secret
	case "HEIMDALL_PAIR_CODE":     return &b.pair_code
	case "HEIMDALL_PAIR_SALT":     return &b.pair_salt
	}
	return nil
}

// remote_boot_is_bootstrap_name: a name that must never reach the bridge's or an
// agent's environment (the bootstrap set, and every HEIMDALL_PAIR_/STATE_/BOOT_ name).
remote_boot_is_bootstrap_name :: proc(name: string) -> bool {
	upper := strings.to_upper(name, context.temp_allocator)
	for v in REMOTE_BOOT_VARS do if upper == v do return true
	for p in ([]string{"HEIMDALL_PAIR_", "HEIMDALL_STATE_", "HEIMDALL_BOOT_"}) do if strings.has_prefix(upper, p) do return true
	return upper == "HEIMDALL_START_ID"
}

// remote_boot_valid: the values remote mode needs (pairing values only on first boot).
remote_boot_valid :: proc(b: Remote_Boot) -> bool {
	return b.owner != "" && b.hub_url != "" && b.state_url != "" && b.state_token != ""
}

// remote_boot_encode: "NAME=value\n" lines (values never contain a newline or NUL).
remote_boot_encode :: proc(b: Remote_Boot, allocator := context.allocator) -> (out: []byte, ok: bool) {
	sb := strings.builder_make(allocator)
	bb := b
	for name in REMOTE_BOOT_VARS {
		v := remote_boot_field(&bb, name)^
		if v == "" do continue
		if strings.contains_any(v, "\n\x00") {strings.builder_destroy(&sb); return nil, false}
		fmt.sbprintf(&sb, "%s=%s\n", name, v)
	}
	return sb.buf[:], true
}

// remote_boot_decode parses remote_boot_encode's output (strings cloned to allocator).
remote_boot_decode :: proc(data: []byte, allocator := context.allocator) -> (b: Remote_Boot, ok: bool) {
	if len(data) > REMOTE_BOOT_MAX_BYTES do return {}, false
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if line == "" do continue
		eq := strings.index_byte(line, '=')
		if eq <= 0 do return {}, false
		field := remote_boot_field(&b, line[:eq])
		if field == nil do return {}, false
		field^ = strings.clone(line[eq + 1:], allocator)
	}
	return b, remote_boot_valid(b)
}

// remote_boot_from_env reads the bootstrap values from an environment list ("K=V").
remote_boot_from_env :: proc(env: []string, allocator := context.allocator) -> (b: Remote_Boot) {
	for entry in env {
		eq := strings.index_byte(entry, '=')
		if eq <= 0 do continue
		if field := remote_boot_field(&b, entry[:eq]); field != nil do field^ = strings.clone(entry[eq + 1:], allocator)
	}
	return
}

// remote_entry_child_env: the bridge's environment, the parent's minus every bootstrap
// name, plus the boot fd marker.
remote_entry_child_env :: proc(env: []string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, 0, len(env) + 1, allocator)
	for entry in env {
		eq := strings.index_byte(entry, '=')
		name := entry[:eq] if eq > 0 else entry
		if remote_boot_is_bootstrap_name(name) || name == REMOTE_BOOT_FD_ENV do continue
		append(&out, entry)
	}
	append(&out, fmt.aprintf("%s=%d", REMOTE_BOOT_FD_ENV, REMOTE_BOOT_FD, allocator = allocator))
	return out[:]
}

// remote_entry_wipe_environ overwrites the value bytes of every bootstrap variable in
// a C environment block in place (PID 1's own block; root-only readable anyway), so a
// later read of the block finds no value.
remote_entry_wipe_environ :: proc(envp: [^]cstring) {
	if envp == nil do return
	for i := 0; envp[i] != nil; i += 1 {
		entry := string(envp[i])
		eq := strings.index_byte(entry, '=')
		if eq <= 0 || !remote_boot_is_bootstrap_name(entry[:eq]) do continue
		raw := ([^]u8)(envp[i])
		for j in eq + 1 ..< len(entry) do raw[j] = 0
	}
}

@(private = "file")
remote_entry_child_pid: posix.pid_t

@(private = "file")
remote_entry_forward :: proc "c" (sig: posix.Signal) {
	pid := sync.atomic_load(&remote_entry_child_pid)
	if pid > 0 do posix.kill(pid, sig)
}

// bridge_remote_entry_command: `ham-bridge remote-entry [bridge args...]` (PID 1).
// Returns the exit code.
bridge_remote_entry_command :: proc(args: []string) -> int {
	env, _ := os.environ(context.temp_allocator)
	boot := remote_boot_from_env(env, context.temp_allocator)
	if !remote_boot_valid(boot) {
		fmt.eprintln("remote-entry: HEIMDALL_REMOTE_OWNER, HEIMDALL_HUB_URL, HEIMDALL_STATE_URL and HEIMDALL_STATE_TOKEN are required")
		return 2
	}
	payload, ok := remote_boot_encode(boot, context.temp_allocator)
	if !ok do return 2
	child_env := remote_entry_child_env(env, context.temp_allocator)
	remote_entry_wipe_environ(posix.environ)
	for name in REMOTE_BOOT_VARS do posix.unsetenv(strings.clone_to_cstring(name, context.temp_allocator))
	exe, exe_err := os.get_executable_path(context.temp_allocator)
	if exe_err != nil do return 2
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, exe)
	for a in args[2:] do append(&argv, a)
	pid, spawn_err := remote_entry_spawn(exe, argv[:], child_env, payload)
	for &b in payload do b = 0
	if spawn_err != "" {
		fmt.eprintln("remote-entry:", spawn_err)
		return 2
	}
	return remote_entry_supervise(pid)
}

// remote_entry_spawn forks exe with argv and env, the payload readable on fd 3.
remote_entry_spawn :: proc(exe: string, argv, env: []string, payload: []byte) -> (pid: posix.pid_t, err: string) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return 0, "pipe failed"
	c_exe := strings.clone_to_cstring(exe, context.temp_allocator)
	c_argv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do c_argv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	c_env := make([]cstring, len(env) + 1, context.temp_allocator)
	for e, i in env do c_env[i] = strings.clone_to_cstring(e, context.temp_allocator)
	pid = posix.fork()
	switch pid {
	case -1:
		posix.close(fds[0]); posix.close(fds[1])
		return 0, "fork failed"
	case 0:
		// Child: async-signal-safe calls only.
		dfl: posix.sigaction_t
		dfl.sa_handler = auto_cast posix.SIG_DFL
		posix.sigemptyset(&dfl.sa_mask)
		posix.sigaction(.SIGTERM, &dfl, nil)
		posix.sigaction(.SIGINT, &dfl, nil)
		posix.close(fds[1])
		if fds[0] != REMOTE_BOOT_FD {
			if posix.dup2(fds[0], REMOTE_BOOT_FD) == -1 do posix._exit(127)
			posix.close(fds[0])
		}
		posix.execve(c_exe, raw_data(c_argv), raw_data(c_env))
		posix._exit(127)
	}
	posix.close(fds[0])
	written := 0
	for written < len(payload) {
		n := posix.write(fds[1], raw_data(payload[written:]), uint(len(payload)) - uint(written))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		written += int(n)
	}
	posix.close(fds[1])
	return pid, ""
}

// remote_entry_supervise forwards SIGTERM/SIGINT to the bridge, reaps every child
// (PID 1 inherits orphans), and returns the bridge's exit status.
remote_entry_supervise :: proc(bridge: posix.pid_t) -> int {
	sync.atomic_store(&remote_entry_child_pid, bridge)
	act: posix.sigaction_t
	act.sa_handler = remote_entry_forward
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(.SIGTERM, &act, nil)
	posix.sigaction(.SIGINT, &act, nil)
	for {
		status: c.int
		pid := posix.waitpid(-1, &status, {})
		if pid == -1 {
			if posix.errno() == .EINTR do continue
			return 1
		}
		if pid != bridge do continue // an orphan: reaped
		if posix.WIFEXITED(status) do return int(posix.WEXITSTATUS(status))
		if posix.WIFSIGNALED(status) do return 128 + int(posix.WTERMSIG(status))
		return 1
	}
}

// bridge_remote_boot_load: in the bridge, read the boot values from fd 3 once (remote
// mode), close it and drop the marker. Returns false when not in remote mode.
bridge_remote_boot_load :: proc() -> bool {
	fd_text := os.get_env(REMOTE_BOOT_FD_ENV, context.temp_allocator)
	if fd_text == "" do return false
	posix.unsetenv(REMOTE_BOOT_FD_ENV)
	fd_num, ok := strconv.parse_int(fd_text)
	if !ok || fd_num != REMOTE_BOOT_FD do return false
	buf := make([dynamic]u8, 0, 1024, context.temp_allocator)
	chunk: [1024]u8
	for len(buf) <= REMOTE_BOOT_MAX_BYTES {
		n := posix.read(posix.FD(fd_num), raw_data(chunk[:]), len(chunk))
		if n < 0 {
			if posix.errno() == .EINTR do continue
			break
		}
		if n == 0 do break
		append(&buf, ..chunk[:n])
	}
	posix.close(posix.FD(fd_num))
	boot, valid := remote_boot_decode(buf[:], runtime.heap_allocator())
	for &b in buf do b = 0
	if !valid {
		fmt.eprintln("bridge remote mode: boot values missing or malformed")
		return false
	}
	bridge_remote = boot
	sync.atomic_store(&bridge_remote_active, true)
	return true
}

// ---- State HTTP (the Worker's container routes) -------------------------------------

@(private = "file")
remote_state_request :: proc(method: httpc.Method, generation: i64, body: []byte) -> (resp: httpc.Response, err: httpc.Error) {
	url, perr := httpc.parse_url(bridge_remote.state_url, context.temp_allocator)
	if perr != .None do return {}, perr
	path: []string
	if generation > 0 do path = []string{fmt.tprintf("%d", generation)}
	req := httpc.Request {
		method        = method,
		url           = url,
		path          = path,
		headers       = []httpc.Header{{name = "Authorization", value = fmt.tprintf("Bearer %s", bridge_remote.state_token)}},
		timeout_ms    = 20_000,
		max_redirects = 0,
		max_response_bytes = REMOTE_STATE_MAX_BYTES + 1024 * 1024,
	}
	if body != nil do req.body = httpc.raw_body("application/octet-stream", body)
	return httpc.send(req, context.temp_allocator)
}

@(private = "file")
remote_state_http_put :: proc(ctx: rawptr, generation: i64, body: []byte) -> (int, string, bool, bool) {
	resp, err := remote_state_request(.PUT, generation, body)
	if err != .None do return 0, "", resp.may_have_sent, false
	return resp.status, string(resp.body), true, true
}

@(private = "file")
remote_state_snapshot_root :: proc(ctx: rawptr, prune: bool) -> ([]byte, bool) {
	blob, _, ok := remote_state_pack(bridge_remote_root, runtime.heap_allocator())
	return blob, ok
}

@(private = "file")
remote_state_real_sleep :: proc(ctx: rawptr, ms: int) {
	time.sleep(time.Duration(ms) * time.Millisecond)
}

@(private = "file")
header_i64 :: proc(resp: httpc.Response, name: string) -> (i64, bool) {
	for h in resp.headers do if strings.equal_fold(h.name, name) {
		v, ok := strconv.parse_i64(strings.trim_space(h.value))
		return v, ok
	}
	return 0, false
}

Remote_Boot_Outcome :: enum u8 {
	Restored,
	First_Boot,
	Report_And_Exit, // missing or lost state: C3.2 reports it (boot token); exit non-zero
	Exit,
}

// bridge_remote_restore_at_start: before anything reads config, restore the state
// blob into root (the container's $HOME). Starts the saver on success.
bridge_remote_restore_at_start :: proc(root: string) -> Remote_Boot_Outcome {
	bridge_remote_root = strings.clone(root, runtime.heap_allocator())
	for attempt in 0 ..< 4 {
		resp, err := remote_state_request(.GET, 0, nil)
		status := 0 if err != .None else resp.status
		switch remote_restore_action(status, bridge_remote.pair_code != "") {
		case .Unpack:
			served, ok1 := header_i64(resp, "X-Heimdall-Generation")
			next, ok2 := header_i64(resp, "X-Heimdall-Next-Generation")
			if !ok1 || !ok2 {fmt.eprintln("bridge remote mode: state answer without generation headers"); return .Exit}
			files, uerr := remote_state_unpack(root, resp.body)
			if uerr != "" {
				fmt.eprintln("bridge remote mode: state does not unpack:", uerr)
				return .Report_And_Exit
			}
			bridge_remote_fallback_restore = remote_restore_is_fallback(served, next)
			if bridge_remote_fallback_restore do fmt.eprintfln("bridge remote mode: restored generation %d, newest was %d (fallback); the refresh token may be spent", served, next - 1)
			fmt.printfln("bridge remote mode: restored %d files (generation %d)", files, served)
			bridge_remote_saver_start(next)
			return .Restored
		case .First_Boot:
			bridge_remote_first_boot = true
			bridge_remote_saver_start(1)
			return .First_Boot
		case .Report_Missing:
			fmt.eprintln("bridge remote mode: no saved state and no pairing values (state missing)")
			return .Report_And_Exit
		case .Report_Lost:
			fmt.eprintln("bridge remote mode: the saved state is lost (410)")
			return .Report_And_Exit
		case .Retry:
			time.sleep(time.Duration(1 << uint(attempt)) * time.Second)
			continue
		case .Fail:
			fmt.eprintfln("bridge remote mode: state restore refused (HTTP %d)", status)
			return .Exit
		}
	}
	fmt.eprintln("bridge remote mode: the state store did not answer")
	return .Exit
}

bridge_remote_saver_start :: proc(next_gen: i64) {
	s := &bridge_remote_saver
	s.next_gen = next_gen
	s.put, s.snapshot, s.sleep = remote_state_http_put, remote_state_snapshot_root, remote_state_real_sleep
	thread.run_with_data(rawptr(s), proc(data: rawptr) {
		remote_state_saver_loop((^Remote_State_Saver)(data))
	})
}

// bridge_remote_state_changed: a save trigger (credential publication, enrolment, pin,
// unlock). No-op outside remote mode.
bridge_remote_state_changed :: proc() {
	if !bridge_remote_mode_active() do return
	remote_state_saver_mark_dirty(&bridge_remote_saver)
}

// ---- Drain on SIGTERM (§3.7; 3.1 does steps 1, 2, 5 and 6) ----------------------------

REMOTE_DRAIN_AGENT_GRACE_MS :: 5_000
REMOTE_DRAIN_SAVE_BUDGET_MS :: 8_000

Remote_Drain_Deps :: struct {
	ctx:         rawptr,
	stop_work:   proc(ctx: rawptr),
	stop_agents: proc(ctx: rawptr, grace_ms: int) -> (stopped, survivors: int),
	save:        proc(ctx: rawptr, budget_ms: int) -> bool,
}

Remote_Drain_Report :: struct {
	stopped, survivors: int,
	saved:              bool,
}

// remote_drain runs the drain steps in order: stop taking work, stop agents, save.
remote_drain :: proc(deps: Remote_Drain_Deps) -> (r: Remote_Drain_Report) {
	deps.stop_work(deps.ctx)
	r.stopped, r.survivors = deps.stop_agents(deps.ctx, REMOTE_DRAIN_AGENT_GRACE_MS)
	r.saved = deps.save(deps.ctx, REMOTE_DRAIN_SAVE_BUDGET_MS)
	return
}

@(private = "file")
remote_drain_stop_work :: proc(ctx: rawptr) {
	sync.atomic_store(&bridge_remote_draining, true)
}

@(private = "file")
remote_drain_stop_agents :: proc(ctx: rawptr, grace_ms: int) -> (int, int) {
	targets, _, _ := bridge_gate_end_sessions(allocator = context.temp_allocator)
	if len(targets) == 0 do return 0, 0
	r := procs.stop(targets, grace_ms = grace_ms, wait_ms = 1_000)
	return r.signalled, r.survivors
}

@(private = "file")
remote_drain_save :: proc(ctx: rawptr, budget_ms: int) -> bool {
	s := &bridge_remote_saver
	remote_state_saver_stop(s)
	deadline := time.tick_now()
	for time.duration_milliseconds(time.tick_since(deadline)) < f64(budget_ms) {
		switch remote_state_save(s, force = true) {
		case .Saved, .Clean:
			return true
		case .Failed, .Snapshot_Failed:
			time.sleep(500 * time.Millisecond)
		}
	}
	return false
}

@(private = "file")
remote_drain_signal: sync.Sema
@(private = "file")
remote_drain_requested: i32

@(private = "file")
remote_on_sigterm :: proc "c" (sig: posix.Signal) {
	if sync.atomic_exchange(&remote_drain_requested, 1) == 0 do sync.sema_post(&remote_drain_signal)
}

// bridge_remote_drain_install: remote mode only. SIGTERM/SIGINT start the drain on its
// own thread, which exits the process with 0 once state is saved (1 if not).
bridge_remote_drain_install :: proc() {
	if !bridge_remote_mode_active() do return
	act: posix.sigaction_t
	act.sa_handler = remote_on_sigterm
	posix.sigemptyset(&act.sa_mask)
	posix.sigaction(.SIGTERM, &act, nil)
	posix.sigaction(.SIGINT, &act, nil)
	thread.run(proc() {
		sync.sema_wait(&remote_drain_signal)
		started := time.tick_now()
		r := remote_drain(Remote_Drain_Deps{stop_work = remote_drain_stop_work, stop_agents = remote_drain_stop_agents, save = remote_drain_save})
		fmt.printfln("bridge remote mode: drained in %.1f s (agents stopped %d, survivors %d, state saved %v)", time.duration_seconds(time.tick_since(started)), r.stopped, r.survivors, r.saved)
		os.exit(0 if r.saved else 1)
	})
}
