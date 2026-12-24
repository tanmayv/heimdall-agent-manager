#+build !windows
// The root uid helper (C3.4, plan rev 3 §3.6). Started by remote-entry (PID 1, root)
// as `ham-bridge uid-helper`, before the bridge is forked as heimdall. It is the only
// process that keeps the right to change uid.
//
// Protocol: one request per connection on a unix stream socket. The client writes one
// JSON object and shuts down its write side; the helper answers with one JSON object
// and closes. The socket's directory is root:heimdall 0750, and every connection's peer
// uid (SO_PEERCRED; getpeereid on macOS) must be the bridge's uid (1000): any other
// caller gets {"ok":false,"error":"caller_refused"} and nothing runs.
//
// Every request names its target user ("as") and that must be "box": the helper never
// runs anything as root, heimdall or any other uid. It runs only these templates, with
// a fixed environment (PATH, HOME=<box home>, LANG/LC_ALL, git's no-prompt switches: no
// token, no HEIMDALL_* value), in a child that drops to box (setgroups, setgid, setuid,
// checked) before exec:
//   git            git <allowlisted -c> <hardening -c> <allowlisted subcommand + args>
//                  in a directory inside box's home; `fetch` only from a bundle file in
//                  the inbound bundle dir; never clone, push, pull, ls-remote or remote
//                  access (network git is the bridge's, in its own mirror)
//   bundle_out     update-ref a scratch ref to <rev>, `git bundle create - <ref> --not
//                  --remotes=origin`, delete the ref: box's git writes the bundle to its
//                  stdout, a pipe the helper reads; the helper itself writes it into a
//                  new root-owned file in the hand-off dir (O_CREAT|O_EXCL|O_NOFOLLOW,
//                  root:heimdall 0640), at most UID_HELPER_HANDOFF_MAX_BYTES (more:
//                  box's command is killed and the file removed), renamed into place
//                  only after the box command exited 0. Box never holds a path or
//                  descriptor to the file: every child closes all descriptors above 2
//                  before it drops to box.
//   handoff_remove unlink one hand-off file by its generated name
//   mkdir          /bin/mkdir -p -- <path inside box's home>
//   pty_host_start <ham-pty-host> daemon --socket <pty socket>, detached, new session
//   quiesce        as box: SIGTERM the given process groups (and, really running as box,
//                  every box process), SIGKILL at the grace (≤ 5 s)
//   provider_cli   <provider CLI> <args>: a provider probe (`--version`, `plugin list
//                  --json`) or extension install, as box with box's fixed env (HOME is
//                  box's home, so it reads and writes box's provider config, which is
//                  what the agents use). The CLI must be a root-owned regular file that
//                  neither group nor others can write, in a root-owned directory; at
//                  most 16 plain arguments; at most 30 s. The verified real path is
//                  executed; argv[0] is the path the bridge invoked.
//   claude_home    <this ham-bridge> claude-home --home <box home> --trust <root>...:
//                  the agents' Claude home (onboarding and trust, C3.3/C3.5) written as
//                  box; every trust root is inside box's home or the agents dir
package main

import "base:runtime"
import "core:c"
import "core:crypto"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"

UID_HELPER_MAX_REQUEST :: 4 * 1024 * 1024
UID_HELPER_MAX_TIMEOUT_MS :: 10 * 60 * 1000
UID_HELPER_DEFAULT_TIMEOUT_MS :: 120 * 1000
UID_HELPER_QUIESCE_MAX_GRACE_MS :: 5_000
UID_HELPER_BOX_PATH :: "/usr/local/bin:/usr/bin:/bin"
UID_HELPER_HANDOFF_MAX_BYTES :: 2 * 1024 * 1024 * 1024
// umask 027 for box's git (files 0640/dirs 0750); 007 for ham-pty-host so its socket is
// group-writable (the pty dir's group, heimdall, is how the bridge connects).
UID_HELPER_UMASK_BOX :: posix.mode_t{.IWGRP, .IROTH, .IWOTH, .IXOTH}
UID_HELPER_UMASK_PTY :: posix.mode_t{.IROTH, .IWOTH, .IXOTH}

Uid_Helper_Peer_Uid :: #type proc(fd: posix.FD) -> (uid: u32, ok: bool)
// A test recorder: which user ran which command (op, target uid, cwd, argv).
Uid_Helper_Record :: #type proc(op: string, uid: u32, cwd: string, argv: []string)

Uid_Helper :: struct {
	layout:      Remote_Uid_Layout,
	allowed_uid: u32,  // the bridge's uid: the only caller served
	switch_uid:  bool, // drop each child to box (production, as root); tests run as themselves
	git:         string,
	pty_bin:     string,
	self_exe:    string, // this ham-bridge (claude_home); "" refuses that op
	peer_uid:    Uid_Helper_Peer_Uid,
	record:      Uid_Helper_Record,
	handoff_max: int, // bytes; 0: UID_HELPER_HANDOFF_MAX_BYTES (tests set less)
	// Tests: called in the helper with the pid of a box command whose stdout goes to
	// a hand-off file, before the helper reads it.
	sink_started: proc(pid: posix.pid_t),
	box_root:    string, // realpath of layout.box_home
	bundles_in:  string, // realpath of layout.bundles_in
	handoff:     string, // realpath of layout.handoff
	listener:    posix.FD,
	fork_mu:     sync.Mutex,
	pty_mu:      sync.Mutex,
	pty_pid:     posix.pid_t,
	stop:        bool,
}

Uid_Helper_Request :: struct {
	op:          string `json:"op"`,
	as:          string `json:"as"`,
	cwd:         string `json:"cwd"`,
	args:        []string `json:"args"`,
	stdin:       string `json:"stdin"`,
	timeout_ms:  int `json:"timeout_ms"`,
	exact:       bool `json:"exact"`,
	join_stderr: bool `json:"join_stderr"`,
	rev:         string `json:"rev"`,
	name:        string `json:"name"`,
	path:        string `json:"path"`,
	pids:        []int `json:"pids"`,
	grace_ms:    int `json:"grace_ms"`,
}

Uid_Helper_Response :: struct {
	ok:        bool `json:"ok"`,
	error:     string `json:"error"`,
	exit:      int `json:"exit"`,
	output:    string `json:"output"`,
	path:      string `json:"path"`,
	sha:       string `json:"sha"`,
	signalled: int `json:"signalled"`,
	survivors: int `json:"survivors"`,
	timed_out: bool `json:"timed_out"`,
}

@(private = "file")
refuse :: proc(reason: string) -> Uid_Helper_Response {
	return Uid_Helper_Response{ok = false, error = reason, exit = -1}
}

// uid_helper_init resolves the fixed directories (they must exist) and the binaries.
uid_helper_init :: proc(h: ^Uid_Helper) -> (ok: bool, why: string) {
	real :: proc(p: string) -> string {
		r, rok := bridge_os_real_path(p)
		return strings.clone(r, runtime.heap_allocator()) if rok else ""
	}
	h.box_root = real(h.layout.box_home)
	h.bundles_in = real(h.layout.bundles_in)
	h.handoff = real(h.layout.handoff)
	if h.box_root == "" || h.bundles_in == "" || h.handoff == "" do return false, "box home, inbound bundle dir and hand-off dir must exist"
	if h.git == "" || !strings.has_prefix(h.git, "/") do return false, "git must be an absolute path"
	if h.peer_uid == nil do h.peer_uid = uid_helper_peer_uid_os
	return true, ""
}

// ---- Validation --------------------------------------------------------------------

@(rodata)
UID_HELPER_GIT_SUBCOMMANDS := [?]string{
	"add", "branch", "cat-file", "check-ref-format", "cherry", "commit", "config", "diff", "fetch",
	"for-each-ref", "hash-object", "init", "log", "ls-files", "merge", "merge-base", "merge-tree",
	"remote", "reset", "restore", "rev-list", "rev-parse", "rm", "show", "show-ref", "status",
	"symbolic-ref", "update-ref", "worktree",
}
// -c settings a request may carry (the helper's hardening is appended after them, so
// it always wins).
@(rodata)
UID_HELPER_GIT_SETTINGS := [?]string{"core.fsmonitor", "core.untrackedCache", "user.name", "user.email", "commit.gpgsign", "tag.gpgsign"}
@(rodata)
UID_HELPER_GIT_HARDENING := [?]string{
	"core.hooksPath=/dev/null", "core.fsmonitor=false", "protocol.allow=never", "protocol.file.allow=always",
	"protocol.ext.allow=never", "gc.auto=0", "maintenance.auto=false", "submodule.recurse=false", "fetch.recurseSubmodules=false",
}
@(rodata)
UID_HELPER_FORBIDDEN_OPTIONS := [?]string{"--upload-pack", "--receive-pack", "--exec", "--config-env", "--git-dir", "--work-tree", "--namespace", "--super-prefix"}
@(rodata)
UID_HELPER_FETCH_OPTIONS := [?]string{"--quiet", "-q", "--prune", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--refmap=", "--update-head-ok", "--force", "-f"}
// The config keys the bridge may write in box's clone: the origin, and the commit
// identity (E8-F2). Neither makes git run anything.
@(rodata)
UID_HELPER_CONFIG_WRITABLE := [?]string{"remote.origin.url", "remote.origin.fetch", "user.name", "user.email"}

@(private = "file")
in_list :: proc(list: []string, v: string) -> bool {
	for x in list do if x == v do return true
	return false
}

// uid_helper_box_dir: an existing directory inside box's home (resolved).
uid_helper_box_dir :: proc(h: ^Uid_Helper, dir: string) -> (string, bool) {
	if !strings.has_prefix(dir, "/") do return "", false
	r, ok := bridge_os_real_path(dir)
	if !ok || !remote_uid_path_under(r, h.box_root) do return "", false
	return r, true
}

// uid_helper_box_target: an absolute path that is, or would be, inside box's home
// (lexically, its nearest existing ancestor resolved).
uid_helper_box_target :: proc(h: ^Uid_Helper, path: string) -> bool {
	if !strings.has_prefix(path, "/") || strings.contains(path, "/../") || strings.has_suffix(path, "/..") do return false
	cur := strings.trim_right(path, "/")
	for cur != "" {
		if r, ok := bridge_os_real_path(cur); ok {
			rest := strings.trim_prefix(strings.trim_right(path, "/"), cur)
			return remote_uid_path_under(strings.concatenate({r, rest}, context.temp_allocator), h.box_root)
		}
		i := strings.last_index_byte(cur, '/')
		if i <= 0 do break
		cur = cur[:i]
	}
	return false
}

// uid_helper_bundle_source: a regular file directly in the inbound bundle dir.
uid_helper_bundle_source :: proc(h: ^Uid_Helper, path: string) -> bool {
	r, ok := bridge_os_real_path(path)
	if !ok do return false
	i := strings.last_index_byte(r, '/')
	if i <= 0 || r[:i] != h.bundles_in do return false
	fi, err := os.lstat(r, context.temp_allocator)
	return err == nil && fi.type == .Regular
}

// uid_helper_git_args_ok checks a git request's argv (without "git"). "" is accepted.
uid_helper_git_args_ok :: proc(h: ^Uid_Helper, args: []string) -> string {
	i := 0
	for i < len(args) {
		if args[i] == "-c" && i + 1 < len(args) {
			eq := strings.index_byte(args[i + 1], '=')
			if eq <= 0 || !in_list(UID_HELPER_GIT_SETTINGS[:], args[i + 1][:eq]) do return "setting_refused"
			i += 2
			continue
		}
		if args[i] == "--no-replace-objects" {i += 1; continue}
		break
	}
	if i >= len(args) do return "no_subcommand"
	for a in args {
		for f in UID_HELPER_FORBIDDEN_OPTIONS do if strings.has_prefix(a, f) do return "option_refused"
		if strings.contains_rune(a, 0) do return "option_refused"
	}
	sub, rest := args[i], args[i + 1:]
	if !in_list(UID_HELPER_GIT_SUBCOMMANDS[:], sub) do return "subcommand_refused"
	switch sub {
	case "fetch":
		source := ""
		for a in rest {
			if strings.has_prefix(a, "-") {
				if !in_list(UID_HELPER_FETCH_OPTIONS[:], a) do return "option_refused"
				continue
			}
			source = a
			break
		}
		if source == "" || !uid_helper_bundle_source(h, source) do return "fetch_source_refused"
	case "config":
		// Reads: config --get <key> | config <key>. Writes: only UID_HELPER_CONFIG_WRITABLE.
		switch {
		case len(rest) == 2 && rest[0] == "--get":
		case len(rest) == 1 && !strings.has_prefix(rest[0], "-"):
		case len(rest) == 2 && in_list(UID_HELPER_CONFIG_WRITABLE[:], rest[0]):
		case: return "config_refused"
		}
	case "remote":
		if !(len(rest) == 2 && rest[0] == "get-url") do return "subcommand_refused"
	case "init":
		path := rest[len(rest) - 1] if len(rest) > 0 else ""
		for a in rest[:max(0, len(rest) - 1)] do if a != "--quiet" && a != "-q" && a != "--bare" do return "option_refused"
		if !uid_helper_box_target(h, path) do return "path_outside_box"
	case "worktree":
		if len(rest) > 0 && rest[0] == "add" {
			// The new worktree must be inside box's home too.
			for a in rest[1:] do if strings.has_prefix(a, "/") && !uid_helper_box_target(h, a) do return "path_outside_box"
		}
	}
	return ""
}

// ---- Running a command as box ------------------------------------------------------

Uid_Box_Run :: struct {
	exe:         string,
	argv:        []string, // argv[0] included
	env:         []string,
	cwd:         string,
	stdin:       string,
	// sink_fd >= 0: stdout is still a pipe the helper reads, but the helper writes it
	// to this file (box never gets the descriptor), at most sink_max bytes: past that
	// the command is killed and the result says overflow.
	sink_fd:     posix.FD,
	sink_max:    int,
	join_stderr: bool,
	timeout_ms:  int,
	detach:      bool, // start and return (new session, no wait)
	umask:       posix.mode_t,
}

Uid_Box_Result :: struct {
	started, timed_out:    bool,
	overflow, sink_failed: bool, // sink_fd: past sink_max, or a write to it failed
	exit:                  int,
	output:                string,
	pid:                   posix.pid_t,
}

uid_helper_box_env :: proc(h: ^Uid_Helper, exact := false, allocator := context.temp_allocator) -> []string {
	env := make([dynamic]string, allocator)
	append(&env, "PATH=" + UID_HELPER_BOX_PATH, fmt.aprintf("HOME=%s", h.box_root, allocator = allocator), "LANG=C", "LC_ALL=C",
		"GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0")
	if exact do append(&env, "GIT_GRAFT_FILE=/dev/null", "GIT_NO_REPLACE_OBJECTS=1", "GIT_NO_LAZY_FETCH=1")
	return env[:]
}

@(private = "file")
cstrs :: proc(list: []string) -> []cstring {
	out := make([]cstring, len(list) + 1, context.temp_allocator)
	for s, i in list do out[i] = strings.clone_to_cstring(s, context.temp_allocator)
	return out
}

// uid_helper_box_run forks a child that becomes box (when switch_uid) and execs. Every
// allocation happens before the fork; the child makes only async-signal-safe calls.
uid_helper_box_run :: proc(h: ^Uid_Helper, r: Uid_Box_Run) -> (res: Uid_Box_Result) {
	exe := strings.clone_to_cstring(r.exe, context.temp_allocator)
	argv := cstrs(r.argv)
	envp := cstrs(r.env)
	cwd := strings.clone_to_cstring(r.cwd, context.temp_allocator)
	devnull := posix.open("/dev/null", {.RDWR, .CLOEXEC})
	if devnull < 0 do return
	defer posix.close(devnull)
	in_fd := devnull
	if r.stdin != "" {
		tmpl := strings.clone_to_cstring("/tmp/ham-uid-helper-in-XXXXXX", context.temp_allocator)
		fd := posix.mkstemp(tmpl)
		if fd < 0 do return
		posix.unlink(tmpl)
		written := 0
		for written < len(r.stdin) {
			n := posix.write(fd, raw_data(r.stdin[written:]), uint(len(r.stdin)) - uint(written))
			if n <= 0 {posix.close(fd); return}
			written += int(n)
		}
		posix.lseek(fd, 0, .SET)
		in_fd = fd
	}
	defer if in_fd != devnull do posix.close(in_fd)
	box_uid, box_gid := posix.uid_t(h.layout.box_uid), posix.gid_t(h.layout.box_gid)
	groups := [1]posix.gid_t{box_gid}
	switch_uid := h.switch_uid
	mask := r.umask
	capture := !r.detach
	sink := r.sink_fd >= 0
	fds: [2]posix.FD = {-1, -1}

	sync.mutex_lock(&h.fork_mu)
	if capture && posix.pipe(&fds) != .OK {sync.mutex_unlock(&h.fork_mu); return}
	out_fd := fds[1] if capture else devnull
	// A sink gets only stdout: box's stderr never lands in the hand-off file.
	err_fd := out_fd if r.join_stderr && !sink else devnull
	pid := posix.fork()
	if pid == 0 {
		if r.detach do posix.setsid()
		else do posix.setpgid(0, 0)
		posix.dup2(in_fd, 0)
		posix.dup2(out_fd, 1)
		posix.dup2(err_fd, 2)
		for fd in 3 ..< 4096 do posix.close(posix.FD(fd))
		posix.umask(mask)
		if switch_uid {
			if uid_helper_setgroups(1, &groups[0]) != 0 do posix._exit(126)
			if posix.setgid(box_gid) != .OK do posix._exit(126)
			if posix.setuid(box_uid) != .OK do posix._exit(126)
			if posix.getuid() != box_uid || posix.geteuid() != box_uid || posix.getgid() != box_gid || posix.getegid() != box_gid do posix._exit(126)
			// Dropping must be irreversible.
			if posix.setuid(0) == .OK do posix._exit(126)
		}
		if posix.chdir(cwd) != .OK do posix._exit(126)
		posix.execve(exe, raw_data(argv), raw_data(envp))
		posix._exit(127)
	}
	if capture do posix.close(fds[1])
	sync.mutex_unlock(&h.fork_mu)
	if pid < 0 {
		if capture do posix.close(fds[0])
		return
	}
	res.started, res.pid = true, pid
	if r.detach do return
	if sink && h.sink_started != nil do h.sink_started(pid)
	out := make([dynamic]u8, 0, 4096, context.temp_allocator)
	sunk := 0
	deadline := time.tick_now()
	timeout := r.timeout_ms if r.timeout_ms > 0 else UID_HELPER_DEFAULT_TIMEOUT_MS
	if capture {
		defer posix.close(fds[0])
		chunk: [16384]u8
		for {
			left := timeout - int(time.duration_milliseconds(time.tick_since(deadline)))
			if left <= 0 {
				res.timed_out = true
				posix.kill(-pid, .SIGKILL); posix.kill(pid, .SIGKILL)
				break
			}
			pfd := posix.pollfd{fd = fds[0], events = {.IN}}
			n := posix.poll(&pfd, 1, c.int(min(left, 200)))
			if n < 0 && posix.errno() != .EINTR do break
			if n <= 0 do continue
			m := posix.read(fds[0], raw_data(chunk[:]), len(chunk))
			if m < 0 {if posix.errno() == .EINTR do continue; break}
			if m == 0 do break
			if sink {
				if sunk + int(m) > r.sink_max {
					res.overflow = true
					posix.kill(-pid, .SIGKILL); posix.kill(pid, .SIGKILL)
					break
				}
				if !uid_helper_write_all(r.sink_fd, chunk[:m]) {
					res.sink_failed = true
					posix.kill(-pid, .SIGKILL); posix.kill(pid, .SIGKILL)
					break
				}
				sunk += int(m)
				continue
			}
			if len(out) < BRIDGE_PROCESS_OUTPUT_LIMIT do append(&out, ..chunk[:min(int(m), BRIDGE_PROCESS_OUTPUT_LIMIT - len(out))])
		}
	}
	status: c.int
	for {
		w := posix.waitpid(pid, &status, {})
		if w == pid do break
		if w < 0 && posix.errno() != .EINTR do break
	}
	res.output = string(out[:])
	res.exit = -1
	if !res.timed_out && !res.overflow && !res.sink_failed && posix.WIFEXITED(status) do res.exit = int(posix.WEXITSTATUS(status))
	return
}

// ---- Ops -----------------------------------------------------------------------------

@(private = "file")
note :: proc(h: ^Uid_Helper, op, cwd: string, argv: []string) {
	if h.record != nil do h.record(op, h.layout.box_uid, cwd, argv)
}

uid_helper_git_argv :: proc(h: ^Uid_Helper, args: []string) -> []string {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, h.git)
	i := 0
	for i < len(args) && (args[i] == "-c" || args[i] == "--no-replace-objects") {
		if args[i] == "-c" {append(&argv, args[i], args[i + 1]); i += 2} else {append(&argv, args[i]); i += 1}
	}
	for s in UID_HELPER_GIT_HARDENING do append(&argv, "-c", s)
	append(&argv, ..args[i:])
	return argv[:]
}

uid_helper_op_git :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	cwd, ok := uid_helper_box_dir(h, req.cwd)
	if !ok do return refuse("cwd_outside_box")
	if why := uid_helper_git_args_ok(h, req.args); why != "" do return refuse(why)
	argv := uid_helper_git_argv(h, req.args)
	note(h, "git", cwd, argv)
	timeout := clamp(req.timeout_ms, 1, UID_HELPER_MAX_TIMEOUT_MS) if req.timeout_ms > 0 else UID_HELPER_DEFAULT_TIMEOUT_MS
	r := uid_helper_box_run(h, {exe = h.git, argv = argv, env = uid_helper_box_env(h, req.exact), cwd = cwd, stdin = req.stdin,
		sink_fd = -1, join_stderr = req.join_stderr, timeout_ms = timeout, umask = UID_HELPER_UMASK_BOX})
	if !r.started do return refuse("not_started")
	return Uid_Helper_Response{ok = true, exit = r.exit, output = r.output}
}

uid_helper_op_mkdir :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	if !uid_helper_box_target(h, req.path) do return refuse("path_outside_box")
	argv := []string{"/bin/mkdir", "-p", "--", req.path}
	note(h, "mkdir", h.box_root, argv)
	r := uid_helper_box_run(h, {exe = "/bin/mkdir", argv = argv, env = uid_helper_box_env(h), cwd = h.box_root, sink_fd = -1, timeout_ms = 10_000, umask = UID_HELPER_UMASK_BOX})
	if !r.started do return refuse("not_started")
	return Uid_Helper_Response{ok = r.exit == 0, exit = r.exit, error = "" if r.exit == 0 else "mkdir_failed"}
}

uid_helper_rev_ok :: proc(rev: string) -> bool {
	if wd_sha(rev) || rev == "HEAD" do return true
	return strings.has_prefix(rev, "refs/heads/") && wd_fetch_branch(rev[len("refs/heads/"):])
}

uid_helper_random_name :: proc() -> string {
	raw: [12]u8
	crypto.rand_bytes(raw[:])
	return string(hex.encode(raw[:], context.temp_allocator))
}

uid_helper_handoff_name_ok :: proc(name: string) -> bool {
	if !strings.has_suffix(name, ".bundle") do return false
	stem := name[:len(name) - len(".bundle")]
	if len(stem) != 24 do return false
	for b in transmute([]u8)stem do if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) do return false
	return true
}

// uid_helper_op_bundle_out: box bundles <rev> (everything origin's tracking refs do not
// have) to its stdout, a pipe; the helper copies it (bounded) into a fresh root-owned
// file in the hand-off dir and renames it into place only after box's command exited 0.
uid_helper_op_bundle_out :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	cwd, ok := uid_helper_box_dir(h, req.cwd)
	if !ok do return refuse("cwd_outside_box")
	if !uid_helper_rev_ok(req.rev) do return refuse("rev_refused")
	env := uid_helper_box_env(h)
	run_git :: proc(h: ^Uid_Helper, cwd: string, env: []string, args: ..string) -> Uid_Box_Result {
		argv := uid_helper_git_argv(h, args)
		note(h, "bundle_out", cwd, argv)
		return uid_helper_box_run(h, {exe = h.git, argv = argv, env = env, cwd = cwd, sink_fd = -1, timeout_ms = 60_000, umask = UID_HELPER_UMASK_BOX})
	}
	sha_run := run_git(h, cwd, env, "rev-parse", "--verify", "--quiet", "--end-of-options", strings.concatenate({req.rev, "^{commit}"}, context.temp_allocator))
	sha := strings.trim_space(sha_run.output)
	if sha_run.exit != 0 || !wd_sha(sha) do return refuse("rev_unknown")
	id := uid_helper_random_name()
	ref := strings.concatenate({"refs/heimdall/outbound/", id}, context.temp_allocator)
	if r := run_git(h, cwd, env, "update-ref", ref, sha); r.exit != 0 do return refuse("ref_failed")
	defer run_git(h, cwd, env, "update-ref", "-d", ref)
	name := strings.concatenate({id, ".bundle"}, context.temp_allocator)
	tmp := strings.concatenate({h.handoff, "/.", id, ".partial"}, context.temp_allocator)
	final := strings.concatenate({h.handoff, "/", name}, context.temp_allocator)
	ctmp := strings.clone_to_cstring(tmp, context.temp_allocator)
	fd := uid_helper_open_nofollow(tmp, create = true, mode = 0o640)
	if fd < 0 do return refuse("handoff_failed")
	if h.switch_uid do posix.fchown(fd, 0, posix.gid_t(h.layout.bridge_gid))
	posix.fchmod(fd, posix.mode_t{.IRUSR, .IWUSR, .IRGRP})
	argv := uid_helper_git_argv(h, {"bundle", "create", "--quiet", "-", ref, "--not", "--remotes=origin"})
	note(h, "bundle_out", cwd, argv)
	limit := h.handoff_max if h.handoff_max > 0 else UID_HELPER_HANDOFF_MAX_BYTES
	r := uid_helper_box_run(h, {exe = h.git, argv = argv, env = env, cwd = cwd, sink_fd = fd, sink_max = limit, timeout_ms = 120_000, umask = UID_HELPER_UMASK_BOX})
	fsync_ok := posix.fsync(fd) == .OK
	posix.close(fd)
	if r.overflow || r.sink_failed {
		posix.unlink(ctmp)
		return refuse("bundle_too_large" if r.overflow else "handoff_failed")
	}
	if !r.started || r.exit != 0 || !fsync_ok {
		posix.unlink(ctmp)
		// An empty bundle: origin's tracking refs already hold <rev>.
		return Uid_Helper_Response{ok = true, exit = r.exit, sha = sha, error = "empty_or_failed"}
	}
	if posix.rename(ctmp, strings.clone_to_cstring(final, context.temp_allocator)) != 0 {
		posix.unlink(ctmp)
		return refuse("handoff_failed")
	}
	return Uid_Helper_Response{ok = true, exit = 0, sha = sha, path = final}
}

uid_helper_op_handoff_remove :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	if !uid_helper_handoff_name_ok(req.name) do return refuse("name_refused")
	posix.unlink(strings.clone_to_cstring(strings.concatenate({h.handoff, "/", req.name}, context.temp_allocator), context.temp_allocator))
	return Uid_Helper_Response{ok = true}
}

uid_helper_op_pty_host_start :: proc(h: ^Uid_Helper) -> Uid_Helper_Response {
	if h.pty_bin == "" do return refuse("no_pty_host")
	sync.mutex_lock(&h.pty_mu)
	defer sync.mutex_unlock(&h.pty_mu)
	if h.pty_pid > 0 {
		status: c.int
		w := posix.waitpid(h.pty_pid, &status, {.NOHANG})
		if w == 0 do return Uid_Helper_Response{ok = true, error = "already_running"}
		h.pty_pid = 0
	}
	socket := remote_uid_pty_socket_of(h.layout)
	argv := []string{h.pty_bin, "daemon", "--socket", socket}
	note(h, "pty_host_start", h.box_root, argv)
	env := make([dynamic]string, context.temp_allocator)
	append(&env, ..uid_helper_box_env(h))
	append(&env, "TERM=xterm-256color")
	// umask 007: the socket is group-writable, and its directory's group (heimdall,
	// setgid) lets the bridge connect.
	r := uid_helper_box_run(h, {exe = h.pty_bin, argv = argv, env = env[:], cwd = h.box_root, sink_fd = -1, detach = true, umask = UID_HELPER_UMASK_PTY})
	if !r.started do return refuse("not_started")
	h.pty_pid = r.pid
	return Uid_Helper_Response{ok = true}
}

remote_uid_pty_socket_of :: proc(l: Remote_Uid_Layout) -> string {
	return strings.concatenate({strings.trim_right(l.pty_dir, "/"), "/pty-host.sock"}, context.temp_allocator)
}

// uid_helper_op_quiesce: a child that becomes box sends the signals (the given process
// groups and, really running as box, kill(-1): every process box owns and nothing
// else); the helper watches them go, and after the grace (≤ 5 s) a second box child
// sends SIGKILL. Without the uid switch (tests) there is no kill(-1) sweep: only the
// listed groups. kill(-1) cannot tell whether anything is left (it succeeds while any
// process exists, even one it may not signal), so liveness is read from /proc.
uid_helper_op_quiesce :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	grace := clamp(req.grace_ms, 0, UID_HELPER_QUIESCE_MAX_GRACE_MS)
	pids := make([dynamic]posix.pid_t, 0, len(req.pids), context.temp_allocator)
	for p in req.pids do if p > 1 do append(&pids, posix.pid_t(p))
	sweep := h.switch_uid && h.layout.box_uid != 0
	note(h, "quiesce", h.box_root, nil)
	if !uid_helper_signal_as_box(h, pids[:], sweep, .SIGTERM) do return refuse("not_started")
	started := time.tick_now()
	for int(time.duration_milliseconds(time.tick_since(started))) < grace && uid_helper_any_alive(h, pids[:], sweep) {
		time.sleep(50 * time.Millisecond)
	}
	if uid_helper_any_alive(h, pids[:], sweep) {
		_ = uid_helper_signal_as_box(h, pids[:], sweep, .SIGKILL)
		for i := 0; i < 20 && uid_helper_any_alive(h, pids[:], sweep); i += 1 do time.sleep(50 * time.Millisecond)
	}
	return Uid_Helper_Response{ok = true, signalled = len(pids), survivors = 1 if uid_helper_any_alive(h, pids[:], sweep) else 0}
}

// uid_helper_signal_as_box: fork, become box, signal, exit. Box can only signal box.
uid_helper_signal_as_box :: proc(h: ^Uid_Helper, pids: []posix.pid_t, sweep: bool, sig: posix.Signal) -> bool {
	box_uid, box_gid := posix.uid_t(h.layout.box_uid), posix.gid_t(h.layout.box_gid)
	groups := [1]posix.gid_t{box_gid}
	switch_uid := h.switch_uid
	sync.mutex_lock(&h.fork_mu)
	pid := posix.fork()
	if pid == 0 {
		for fd in 3 ..< 4096 do posix.close(posix.FD(fd))
		if switch_uid {
			if uid_helper_setgroups(1, &groups[0]) != 0 do posix._exit(126)
			if posix.setgid(box_gid) != .OK || posix.setuid(box_uid) != .OK do posix._exit(126)
			if posix.getuid() != box_uid || posix.geteuid() != box_uid do posix._exit(126)
		}
		for p in pids {posix.kill(-p, sig); posix.kill(p, sig)}
		if sweep do posix.kill(-1, sig)
		posix._exit(0)
	}
	sync.mutex_unlock(&h.fork_mu)
	if pid < 0 do return false
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0
}

uid_helper_any_alive :: proc(h: ^Uid_Helper, pids: []posix.pid_t, sweep: bool) -> bool {
	for p in pids do if posix.kill(p, posix.Signal(0)) == .OK && !uid_helper_proc_is_zombie(int(p)) do return true
	return sweep && uid_helper_box_process_count(h.layout.box_uid) > 0
}

// uid_helper_box_process_count: live (non-zombie) processes owned by uid (Linux /proc;
// 0 elsewhere, where the sweep is never made).
uid_helper_box_process_count :: proc(uid: u32) -> int {
	when ODIN_OS != .Linux do return 0
	entries, err := os.read_all_directory_by_path("/proc", context.temp_allocator)
	if err != nil do return 0
	n := 0
	for e in entries {
		pid, ok := strconv.parse_int(e.name)
		if !ok || pid <= 1 do continue
		// /proc/<pid>/status "Uid: real effective saved fs" (the directory's owner is
		// root for a process that is not dumpable, so it is not used).
		status, serr := os.read_entire_file(fmt.tprintf("/proc/%d/status", pid), context.temp_allocator)
		if serr != nil do continue
		owned := false
		text := string(status)
		for line in strings.split_lines_iterator(&text) {
			if !strings.has_prefix(line, "Uid:") do continue
			fields := strings.fields(line[4:], context.temp_allocator)
			for f in fields[:min(2, len(fields))] do if v, vok := strconv.parse_int(f); vok && u32(v) == uid do owned = true
			break
		}
		if owned && !uid_helper_proc_is_zombie(pid) do n += 1
	}
	return n
}

uid_helper_proc_is_zombie :: proc(pid: int) -> bool {
	when ODIN_OS != .Linux do return false
	data, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.temp_allocator)
	if err != nil do return true // gone
	text := string(data)
	close := strings.last_index_byte(text, ')')
	if close < 0 || close + 2 >= len(text) do return false
	return text[close + 2] == 'Z'
}

// uid_helper_trust_root_ok: an absolute, clean path inside box's home or the agents dir
// (lexically; the CLI only records it as a trusted project root).
uid_helper_trust_root_ok :: proc(h: ^Uid_Helper, path: string) -> bool {
	if !strings.has_prefix(path, "/") || strings.contains_any(path, "\x00\n") do return false
	return remote_uid_path_under(path, h.box_root) || remote_uid_path_under(path, h.layout.agents_dir)
}

// uid_helper_op_claude_home: write box's Claude home (onboarding, trust) as box, with
// this ham-bridge's own claude-home subcommand. HOME is box's home and nothing else.
uid_helper_op_claude_home :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	if h.self_exe == "" do return refuse("op_refused")
	if len(req.args) == 0 || len(req.args) > 8 do return refuse("trust_refused")
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, h.self_exe, "claude-home", "--home", h.box_root)
	for r in req.args {
		if !uid_helper_trust_root_ok(h, r) do return refuse("trust_refused")
		append(&argv, "--trust", r)
	}
	note(h, "claude_home", h.box_root, argv[:])
	r := uid_helper_box_run(h, {exe = h.self_exe, argv = argv[:], env = uid_helper_box_env(h), cwd = h.box_root, sink_fd = -1, timeout_ms = 10_000, umask = UID_HELPER_UMASK_BOX})
	if !r.started do return refuse("not_started")
	return Uid_Helper_Response{ok = r.exit == 0, exit = r.exit, error = "" if r.exit == 0 else "claude_home_failed"}
}

UID_HELPER_PROVIDER_CLI_MAX_ARGS :: 16
UID_HELPER_PROVIDER_CLI_MAX_MS :: 30_000

// uid_helper_root_owned_not_writable: path is root's and neither group nor others may
// write it (so neither the bridge nor box can have put it there).
uid_helper_root_owned_not_writable :: proc(path: string, want_dir: bool) -> bool {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return false
	if st.st_uid != 0 || .IWGRP in st.st_mode || .IWOTH in st.st_mode do return false
	return posix.S_ISDIR(st.st_mode) if want_dir else posix.S_ISREG(st.st_mode)
}

// uid_helper_provider_cli_ok: the request's argv is a root-owned CLI and plain args.
uid_helper_provider_cli_ok :: proc(args: []string) -> (exe: string, why: string) {
	if len(args) == 0 || len(args) > UID_HELPER_PROVIDER_CLI_MAX_ARGS + 1 do return "", "argv_refused"
	if !strings.has_prefix(args[0], "/") do return "", "cli_refused"
	real, ok := bridge_os_real_path(args[0])
	if !ok || !uid_helper_root_owned_not_writable(real, false) || !uid_helper_root_owned_not_writable(remote_uid_parent(real), true) do return "", "cli_refused"
	for a in args[1:] do if len(a) > 256 || strings.contains_any(a, "\x00\n\r") do return "", "argv_refused"
	return real, ""
}

// uid_helper_op_provider_cli: run a provider CLI as box (provider probes and the
// extension install). Stdout in output, stderr in error_output.
uid_helper_op_provider_cli :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	exe, why := uid_helper_provider_cli_ok(req.args)
	if why != "" do return refuse(why)
	// exec the verified real path, but argv[0] stays the name the bridge invoked (a CLI
	// reached through a symlink, such as npm's claude link, may dispatch on it).
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, req.args[0])
	append(&argv, ..req.args[1:])
	note(h, "provider_cli", h.box_root, argv[:])
	timeout := clamp(req.timeout_ms, 1, UID_HELPER_PROVIDER_CLI_MAX_MS) if req.timeout_ms > 0 else UID_HELPER_PROVIDER_CLI_MAX_MS
	env := make([dynamic]string, context.temp_allocator)
	append(&env, ..uid_helper_box_env(h))
	append(&env, "TERM=dumb", "NO_COLOR=1")
	r := uid_helper_box_run(h, {exe = exe, argv = argv[:], env = env[:], cwd = h.box_root, sink_fd = -1, timeout_ms = timeout, umask = UID_HELPER_UMASK_BOX})
	if !r.started do return refuse("not_started")
	return Uid_Helper_Response{ok = true, exit = r.exit, output = r.output, timed_out = r.timed_out}
}

// uid_helper_handle: the whole policy for one request from an accepted caller.
uid_helper_handle :: proc(h: ^Uid_Helper, req: Uid_Helper_Request) -> Uid_Helper_Response {
	if req.as != "box" do return refuse("target_not_box")
	switch req.op {
	case "git":            return uid_helper_op_git(h, req)
	case "mkdir":          return uid_helper_op_mkdir(h, req)
	case "bundle_out":     return uid_helper_op_bundle_out(h, req)
	case "handoff_remove": return uid_helper_op_handoff_remove(h, req)
	case "pty_host_start": return uid_helper_op_pty_host_start(h)
	case "quiesce":        return uid_helper_op_quiesce(h, req)
	case "claude_home":    return uid_helper_op_claude_home(h, req)
	case "provider_cli":   return uid_helper_op_provider_cli(h, req)
	}
	return refuse("op_refused")
}

// ---- Socket server ---------------------------------------------------------------------

uid_helper_read_all :: proc(fd: posix.FD, max_bytes: int, allocator := context.temp_allocator) -> ([]u8, bool) {
	buf := make([dynamic]u8, 0, 4096, allocator)
	chunk: [16384]u8
	for {
		n := posix.read(fd, raw_data(chunk[:]), len(chunk))
		if n < 0 {if posix.errno() == .EINTR do continue; return nil, false}
		if n == 0 do break
		if len(buf) + int(n) > max_bytes do return nil, false
		append(&buf, ..chunk[:n])
	}
	return buf[:], true
}

uid_helper_write_all :: proc(fd: posix.FD, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		n := posix.write(fd, raw_data(data[written:]), uint(len(data)) - uint(written))
		if n < 0 {if posix.errno() == .EINTR do continue; return false}
		written += int(n)
	}
	return true
}

uid_helper_reply :: proc(fd: posix.FD, resp: Uid_Helper_Response) {
	out, err := json.marshal(resp, allocator = context.temp_allocator)
	if err == nil do uid_helper_write_all(fd, out)
}

uid_helper_serve_conn :: proc(h: ^Uid_Helper, fd: posix.FD) {
	defer posix.close(fd)
	// A caller that never finishes its request does not hold a thread for ever.
	local_socket.set_recv_timeout(fd, 30 * time.Second)
	// The request is read (bounded, with a timeout) before any answer, so a refused
	// caller reliably gets its refusal; nothing of it is parsed or run.
	data, rok := uid_helper_read_all(fd, UID_HELPER_MAX_REQUEST)
	uid, ok := h.peer_uid(fd)
	if !ok || uid != h.allowed_uid {
		uid_helper_reply(fd, refuse("caller_refused"))
		return
	}
	if !rok {uid_helper_reply(fd, refuse("bad_request")); return}
	req: Uid_Helper_Request
	if json.unmarshal(data, &req, allocator = context.temp_allocator) != nil {uid_helper_reply(fd, refuse("bad_request")); return}
	uid_helper_reply(fd, uid_helper_handle(h, req))
}

// uid_helper_listen binds the socket (0660; its directory gates who reaches it).
uid_helper_listen :: proc(h: ^Uid_Helper) -> bool {
	path := h.layout.helper_socket
	fd := posix.socket(.UNIX, .STREAM)
	if fd < 0 do return false
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	posix.unlink(cpath)
	addr: posix.sockaddr_un
	when ODIN_OS == .Darwin do addr.sun_len = c.uchar(size_of(addr))
	addr.sun_family = .UNIX
	if len(path) >= len(addr.sun_path) {posix.close(fd); return false}
	for i in 0 ..< len(path) do addr.sun_path[i] = c.char(path[i])
	if posix.bind(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) != .OK {posix.close(fd); return false}
	posix.chmod(cpath, posix.mode_t{.IRUSR, .IWUSR, .IRGRP, .IWGRP})
	if h.switch_uid do posix.chown(cpath, 0, posix.gid_t(h.layout.bridge_gid))
	if posix.listen(fd, 32) != .OK {posix.close(fd); return false}
	flags := posix.fcntl(fd, .GETFD)
	posix.fcntl(fd, .SETFD, flags | i32(posix.FD_CLOEXEC))
	h.listener = fd
	return true
}

uid_helper_accept_loop :: proc(h: ^Uid_Helper) {
	for !sync.atomic_load(&h.stop) {
		// Every child closes all descriptors above 2 before it execs, so an accepted
		// socket never reaches a box command even before it is close-on-exec.
		conn := posix.accept(h.listener, nil, nil)
		if conn >= 0 {
			flags := posix.fcntl(conn, .GETFD)
			posix.fcntl(conn, .SETFD, flags | i32(posix.FD_CLOEXEC))
		}
		if sync.atomic_load(&h.stop) {
			if conn >= 0 do posix.close(conn)
			return
		}
		if conn < 0 {
			if posix.errno() == .EINTR || posix.errno() == .ECONNABORTED do continue
			time.sleep(50 * time.Millisecond)
			continue
		}
		thread.run_with_poly_data2(h, conn, proc(h: ^Uid_Helper, conn: posix.FD) {
			context.allocator = runtime.heap_allocator()
			uid_helper_serve_conn(h, conn)
			free_all(context.temp_allocator)
		})
	}
}

// uid_helper_stop asks the accept loop to end (and wakes it with one connection);
// join the loop's thread, then uid_helper_close.
uid_helper_stop :: proc(h: ^Uid_Helper) {
	sync.atomic_store(&h.stop, true)
	if fd, ok := local_socket.dial(h.layout.helper_socket); ok do local_socket.close(fd)
}

uid_helper_close :: proc(h: ^Uid_Helper) {
	posix.close(h.listener)
	posix.unlink(strings.clone_to_cstring(h.layout.helper_socket, context.temp_allocator))
}

// ---- `ham-bridge uid-helper` -------------------------------------------------------------

// bridge_uid_helper_command: the helper process. Only remote-entry starts it, as root;
// it refuses to run as anyone else (it would have nothing to drop to).
bridge_uid_helper_command :: proc(args: []string) -> int {
	context.allocator = runtime.heap_allocator()
	if posix.geteuid() != 0 {
		fmt.eprintln("uid-helper: must run as root (started by remote-entry)")
		return 2
	}
	h := new(Uid_Helper)
	h.layout = remote_uid_layout_default()
	h.layout.helper_socket = option_value(args, "--socket", h.layout.helper_socket)
	h.allowed_uid = h.layout.bridge_uid
	h.switch_uid = true
	h.git = option_value(args, "--git", "")
	h.pty_bin = option_value(args, "--pty-host", "")
	if exe, err := os.get_executable_path(runtime.heap_allocator()); err == nil do h.self_exe = exe
	if ok, why := uid_helper_init(h); !ok {
		fmt.eprintln("uid-helper:", why)
		return 2
	}
	if !uid_helper_listen(h) {
		fmt.eprintln("uid-helper: cannot listen on", h.layout.helper_socket)
		return 2
	}
	// Reap our detached children (ham-pty-host) is done on its next start; SIGCHLD stays
	// default. SIGTERM ends the helper with the container.
	fmt.println("uid-helper: serving uid", h.allowed_uid, "as box uid", h.layout.box_uid)
	uid_helper_accept_loop(h)
	return 0
}

// remote_uid_parse_int: a strict non-negative int.
remote_uid_parse_int :: proc(s: string) -> (int, bool) {
	v, ok := strconv.parse_int(s)
	return v, ok && v >= 0
}
