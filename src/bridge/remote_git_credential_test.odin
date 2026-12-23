#+build !windows
package main

// C12.3 (plan docs/plans/c12-git-app-increments.md §3.4, row 3 of §4): the remote
// bridge's GitHub credential, against a local smart-HTTP git server (git http-backend
// behind a small python3 server) that answers 401 unless the request carries
// x-access-token:<the token>. "GitHub" is that server: remote_git_github_base points at
// it. Both remote modes run where it matters: uid separation (the bridge's mirror git,
// box's clones through the uid helper, as the test user here) and shared uid (the
// network subcommands translated in the managed clone). A shim named git on PATH logs
// the argv of every git the bridge itself starts and whether HEIMDALL_GIT_TOKEN was in
// its environment (never the value). The hub is a seam (remote_git_token_request).

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import libvcs "odin_test:lib/vcs"

@(private = "file")
CT_SERVER_PY :: `import base64, os, subprocess, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
root, portfile, logfile, stopfile, role = sys.argv[1:6]
expect = os.environ.pop("CT_EXPECT", "")
want = "Basic " + base64.b64encode(("x-access-token:" + expect).encode()).decode()

def note(line):
    with open(logfile, "a") as f:
        f.write(line + "\n")

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def log_message(self, *a):
        pass
    def do_GET(self):
        self.serve()
    def do_POST(self):
        self.serve()
    def do_CONNECT(self):
        self.serve()
    def body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            out = b""
            while True:
                n = int(self.rfile.readline().strip() or b"0", 16)
                if n == 0:
                    self.rfile.readline()
                    return out
                out += self.rfile.read(n)
                self.rfile.readline()
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))
    def serve(self):
        auth = self.headers.get("Authorization", "") or ""
        blob = " ".join(str(v) for v in self.headers.values()) + " " + self.path
        if auth.startswith("Basic "):
            try:
                blob += " " + base64.b64decode(auth[6:]).decode("latin1")
            except Exception:
                pass
        seen = expect != "" and expect in blob
        state = "ok" if auth == want else ("none" if auth == "" else "bad")
        note("%s %s %s auth=%s token_seen=%s" % (role, self.command, self.path.split("?")[0], state, seen))
        data = self.body() if self.command == "POST" else b""
        if role != "git" or state != "ok":
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="t"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        path, _, query = self.path.partition("?")
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "GIT_PROJECT_ROOT": root, "GIT_HTTP_EXPORT_ALL": "1",
               "PATH_INFO": path, "QUERY_STRING": query, "REQUEST_METHOD": self.command,
               "CONTENT_TYPE": self.headers.get("Content-Type", ""), "CONTENT_LENGTH": str(len(data)),
               "REMOTE_USER": "x-access-token", "REMOTE_ADDR": "127.0.0.1",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
        if self.headers.get("Content-Encoding"):
            env["HTTP_CONTENT_ENCODING"] = self.headers["Content-Encoding"]
        if self.headers.get("Git-Protocol"):
            env["GIT_PROTOCOL"] = self.headers["Git-Protocol"]
        out = subprocess.run(["git", "http-backend"], input=data, env=env, stdout=subprocess.PIPE).stdout
        sep, skip = out.find(b"\r\n\r\n"), 4
        if sep < 0:
            sep, skip = out.find(b"\n\n"), 2
        head, rest = out[:sep], out[sep + skip:]
        status, headers = 200, []
        for line in head.decode("latin1").splitlines():
            k, _, v = line.partition(":")
            if k.lower() == "status":
                status = int(v.strip().split()[0])
            elif k:
                headers.append((k, v.strip()))
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(rest)))
        self.end_headers()
        self.wfile.write(rest)

srv = HTTPServer(("127.0.0.1", 0), H)
srv.timeout = 0.1
with open(portfile + ".tmp", "w") as f:
    f.write(str(srv.server_address[1]))
os.rename(portfile + ".tmp", portfile)
while not os.path.exists(stopfile):
    srv.handle_request()
`

// GitHub's refusal of a contents-only token pushing a workflow file, as a pre-receive
// hook on the test origin.
@(private = "file")
CT_WORKFLOW_HOOK :: "#!/bin/sh\nwhile read old new ref; do\n  if git log --format= --name-only \"$new\" --not --branches | grep -q '^\\.github/workflows/'; then\n    echo 'refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission' >&2\n    exit 1\n  fi\ndone\nexit 0\n"

CT_Server :: struct {
	argv, env:                       []string,
	port_file, stop_file, log_file:  string,
	port:                            int,
	th:                              ^thread.Thread,
}

CT :: struct {
	t:                                                  ^testing.T,
	uid:                                                bool,
	u:                                                  UT,
	root, server_root, origin, base, url, token, git:  string,
	shim_log, saved_path, saved_base, delivery:         string,
	srv, rec:                                           CT_Server,
}

@(private = "file")
ct_mu: sync.Mutex
@(private = "file")
ct_requests: int
@(private = "file")
ct_answer: Remote_Git_Token_Answer
@(private = "file")
ct_clock: time.Time

@(private = "file")
ct_fake_request :: proc(repo_id: string) -> Remote_Git_Token_Answer {
	sync.mutex_lock(&ct_mu); defer sync.mutex_unlock(&ct_mu)
	ct_requests += 1
	return ct_answer
}

@(private = "file")
ct_request_count :: proc() -> int {
	sync.mutex_lock(&ct_mu); defer sync.mutex_unlock(&ct_mu)
	return ct_requests
}

@(private = "file")
ct_set_answer :: proc(a: Remote_Git_Token_Answer) {
	sync.mutex_lock(&ct_mu); defer sync.mutex_unlock(&ct_mu)
	ct_answer = a
}

@(private = "file")
ct_fake_now :: proc "contextless" () -> time.Time {
	return ct_clock
}

@(private = "file")
ct_rfc3339 :: proc(t: time.Time) -> string {
	s, _ := time.time_to_rfc3339(t, 0, false, runtime.heap_allocator())
	return s
}

// ct_git: git as the test itself (the agent, or the origin's admin).
@(private = "file")
ct_git :: proc(c: ^CT, dir: string, args: ..string) -> (string, int) {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, c.git, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false")
	append(&argv, ..args)
	env := []string{fmt.tprintf("PATH=%s", c.saved_path), fmt.tprintf("HOME=%s", c.root), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "LC_ALL=C"}
	r := bridge_app_exec(argv[:], {cwd = dir, env = env, timeout = 30 * time.Second, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	return strings.trim_space(r.output), r.exit_code if r.end == .Exited else -1
}

@(private = "file")
ct_write_exec :: proc(path, body: string) {
	_ = os.write_entire_file(path, transmute([]byte)body)
	posix.chmod(strings.clone_to_cstring(path, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
}

@(private = "file")
ct_server_start :: proc(c: ^CT, s: ^CT_Server, role, expect: string) -> bool {
	h := runtime.heap_allocator()
	script := fmt.tprintf("%s/server.py", c.server_root)
	if !os.exists(script) do _ = os.write_entire_file(script, transmute([]byte)string(CT_SERVER_PY))
	s.port_file = fmt.aprintf("%s/%s.port", c.server_root, role, allocator = h)
	s.stop_file = fmt.aprintf("%s/%s.stop", c.server_root, role, allocator = h)
	s.log_file = fmt.aprintf("%s/%s.log", c.server_root, role, allocator = h)
	argv := make([]string, 7, h)
	argv[0], argv[1], argv[2] = "/usr/bin/python3", strings.clone(script, h), strings.clone(c.server_root, h)
	argv[3], argv[4], argv[5], argv[6] = s.port_file, s.log_file, s.stop_file, strings.clone(role, h)
	s.argv = argv
	env := make([]string, 3, h)
	env[0] = fmt.aprintf("PATH=%s", c.saved_path, allocator = h)
	env[1] = fmt.aprintf("CT_EXPECT=%s", expect, allocator = h)
	env[2] = "LC_ALL=C"
	s.env = env
	s.th = thread.create_and_start_with_poly_data(s, proc(s: ^CT_Server) {
		context.allocator = runtime.heap_allocator()
		_ = bridge_app_exec(s.argv, {cwd = "/", env = s.env, timeout = 10 * time.Minute, output_limit = 1 << 20})
	})
	deadline := time.tick_now()
	for time.tick_since(deadline) < 15 * time.Second {
		if data, err := os.read_entire_file(s.port_file, context.temp_allocator); err == nil {
			if p, ok := strconv.parse_int(strings.trim_space(string(data))); ok && p > 0 {
				s.port = p
				return true
			}
		}
		time.sleep(20 * time.Millisecond)
	}
	return false
}

@(private = "file")
ct_server_stop :: proc(s: ^CT_Server) {
	if s.th == nil do return
	_ = os.write_entire_file(s.stop_file, nil)
	thread.join(s.th)
	thread.destroy(s.th)
	s.th = nil
}

@(private = "file")
ct_server_log :: proc(s: ^CT_Server) -> string {
	data, _ := os.read_entire_file(s.log_file, context.temp_allocator)
	return string(data)
}

// ct_open: a remote bridge (uid separated or shared), "GitHub" at a local server that
// requires the token, a recorder (a second server that only logs and answers 401: a
// hostile proxy or another host), the hub seam answering a 1 h token, the shim git.
ct_open :: proc(c: ^CT, t: ^testing.T, uid: bool) -> bool {
	h := runtime.heap_allocator()
	c.t, c.uid = t, uid
	found := bridge_runtime_find_on_path("git")
	c.git = strings.clone(found, h)
	delete(found)
	if !testing.expect(t, c.git != "", "git is required") do return false
	// git http-backend is the server side; an image without it (alpine's git without
	// git-daemon) cannot run these tests.
	probe := bridge_app_exec({"/bin/sh", "-c", `exec 2>&1; exec "$@"`, "sh", c.git, "http-backend"}, {cwd = "/", env = {"PATH=/usr/bin:/bin:/usr/local/bin"}, timeout = 10 * time.Second, output_limit = 4096})
	if strings.contains(probe.output, "not a git command") || !os.exists("/usr/bin/python3") {
		// Visible in the result (a warning per skipped test), and a hard failure where
		// the run must exercise them (HEIMDALL_REQUIRE_SMART_HTTP=1).
		if os.get_env("HEIMDALL_REQUIRE_SMART_HTTP", context.temp_allocator) == "1" {
			testing.fail_now(t, "git http-backend and python3 are required (HEIMDALL_REQUIRE_SMART_HTTP=1)")
		}
		log.warn("SKIPPED: no git http-backend or python3 here: this smart-HTTP credential test did not run")
		return false
	}
	c.saved_path = strings.clone(os.get_env("PATH", context.temp_allocator), h)
	c.saved_base = remote_git_github_base
	if uid {
		if !ut_open(&c.u, t) do return false
		c.root = c.u.root
	} else {
		made, err := os.make_directory_temp("/tmp", "hc-*", context.temp_allocator)
		if !testing.expect(t, err == nil) do return false
		real, _ := bridge_os_real_path(made)
		c.root = strings.clone(real, h)
		c.delivery = fmt.aprintf("%s/delivery", c.root, allocator = h)
		_ = bridge_make_directory_all(c.delivery)
		os.set_env("HEIMDALL_DELIVERY_HOME", c.delivery)
		sync.atomic_store(&bridge_remote_active, true)
	}
	c.server_root = fmt.aprintf("%s/srv", c.root, allocator = h)
	_ = bridge_make_directory_all(fmt.tprintf("%s/o", c.server_root))
	c.origin = fmt.aprintf("%s/o/r.git", c.server_root, allocator = h)
	seed := fmt.tprintf("%s/seed-c123", c.root)
	_, c1 := ct_git(c, c.root, "init", "--quiet", "--bare", "-b", "main", c.origin)
	_, c2 := ct_git(c, c.root, "init", "--quiet", "-b", "main", seed)
	_ = os.write_entire_file(fmt.tprintf("%s/app.txt", seed), transmute([]byte)string("one\n"))
	_, c3 := ct_git(c, seed, "add", "app.txt")
	_, c4 := ct_git(c, seed, "commit", "--quiet", "-m", "base")
	_, c5 := ct_git(c, seed, "push", "--quiet", c.origin, "main")
	if !testing.expect(t, c1 == 0 && c2 == 0 && c3 == 0 && c4 == 0 && c5 == 0, "origin set up") do return false
	ct_write_exec(fmt.tprintf("%s/hooks/pre-receive", c.origin), CT_WORKFLOW_HOOK)
	c.token = fmt.aprintf("ghs_c123fake%d", time.to_unix_nanoseconds(time.now()), allocator = h)
	if !testing.expect(t, ct_server_start(c, &c.srv, "git", c.token), "the git server starts") do return false
	if !testing.expect(t, ct_server_start(c, &c.rec, "rec", c.token), "the recorder starts") do return false
	c.base = fmt.aprintf("http://127.0.0.1:%d", c.srv.port, allocator = h)
	c.url = fmt.aprintf("%s/o/r.git", c.base, allocator = h)
	remote_git_github_base = c.base
	shim_dir := fmt.tprintf("%s/shim", c.root)
	_ = bridge_make_directory_all(shim_dir)
	c.shim_log = fmt.aprintf("%s/shim.log", c.root, allocator = h)
	ct_write_exec(fmt.tprintf("%s/git", shim_dir), strings.concatenate({
		"#!/bin/sh\n{ printf 'ARGV'; for a in \"$@\"; do printf ' %s' \"$a\"; done; printf '\\n'; if [ -n \"$HEIMDALL_GIT_TOKEN\" ]; then echo 'ENV token'; fi; } >> ",
		c.shim_log, "\nexec ", c.git, " \"$@\"\n"}, context.temp_allocator))
	os.set_env("PATH", fmt.tprintf("%s:%s", shim_dir, c.saved_path))
	sync.mutex_lock(&ct_mu)
	ct_requests = 0
	ct_answer = {status = 200, token = c.token, expires_at = ct_rfc3339(time.time_add(time.now(), 60 * time.Minute))}
	sync.mutex_unlock(&ct_mu)
	remote_git_token_request = ct_fake_request
	remote_git_forget()
	return true
}

ct_close :: proc(c: ^CT) {
	ct_server_stop(&c.srv)
	ct_server_stop(&c.rec)
	remote_git_token_request = remote_git_token_from_hub
	remote_git_now = time.now
	if c.saved_base != "" do remote_git_github_base = c.saved_base
	if c.saved_path != "" do os.set_env("PATH", c.saved_path)
	remote_git_forget()
	if c.uid {
		ut_close(&c.u)
		return
	}
	os.unset_env("HEIMDALL_DELIVERY_HOME")
	sync.atomic_store(&bridge_remote_active, false)
	if c.root != "" do _ = os.remove_all(c.root)
}

@(private = "file")
ct_spec :: proc(c: ^CT, clone_url := "") -> Delivery_Repo_Spec {
	return {repo_id = "repo_c123", name = "o/r", vcs = "git", remote_url = libvcs.normalize_repo_url(c.url),
		clone_url = clone_url if clone_url != "" else c.url, dest = "main", branch = "heimdall/task_c1"}
}

@(private = "file")
ct_shim_log :: proc(c: ^CT) -> string {
	data, _ := os.read_entire_file(c.shim_log, context.temp_allocator)
	return string(data)
}

// ct_files_with: every regular file under root whose bytes contain needle.
@(private = "file")
ct_files_with :: proc(root, needle: string, out: ^[dynamic]string) {
	dir, err := os.open(root)
	if err != nil do return
	entries, _ := os.read_dir(dir, -1, context.temp_allocator)
	os.close(dir)
	for e in entries {
		fi, lerr := os.lstat(e.fullpath, context.temp_allocator)
		if lerr != nil do continue
		#partial switch fi.type {
		case .Directory:
			ct_files_with(e.fullpath, needle, out)
		case .Regular:
			if data, rerr := os.read_entire_file(e.fullpath, context.temp_allocator); rerr == nil && strings.contains(string(data), needle) {
				append(out, strings.clone(e.fullpath, context.temp_allocator))
			}
		}
	}
}

@(private = "file")
ct_env_dump :: proc(c: ^CT) -> string {
	script := fmt.tprintf("%s/dump.sh", c.root)
	ct_write_exec(script, fmt.tprintf("#!/bin/sh\nenv >> %s/agent-env.txt\ncat\n", c.root))
	return script
}

@(private = "file")
ct_agent_commit :: proc(c: ^CT, workdir, name, body: string) -> bool {
	dir := name[:strings.last_index_byte(name, '/')] if strings.contains(name, "/") else ""
	if dir != "" do _ = bridge_make_directory_all(fmt.tprintf("%s/%s", workdir, dir))
	_ = os.write_entire_file(fmt.tprintf("%s/%s", workdir, name), transmute([]byte)body)
	_, ac := ct_git(c, workdir, "add", "--", name)
	_, cc := ct_git(c, workdir, "commit", "--quiet", "-m", name)
	return ac == 0 && cc == 0
}

// ---- Clone and push through the helper ------------------------------------------------------

@(test)
remote_git_clone_and_push_through_the_helper_against_a_local_smart_http_server_that_requires_the_token :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		// The server really requires the token: plain git without it is refused.
		_, anon := ct_git(&c, c.root, "-c", "credential.helper=", "ls-remote", c.url)
		testing.expectf(t, anon != 0, "[uid=%v] the server refuses git without the token", uid)
		g := delivery_git()
		home := delivery_home()
		// Shared mode: the hub's URL in its ssh form, rewritten to https.
		spec := ct_spec(&c, "git@github.com:o/r.git" if !uid else "")
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		base, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		if !testing.expectf(t, ok, "[uid=%v] clone through the helper: %s", uid, detail) do return
		origin_main, _ := ct_git(&c, c.origin, "rev-parse", "main")
		testing.expect_value(t, base, origin_main)
		testing.expectf(t, delivery_origin_url(g, clone) == c.url, "[uid=%v] the clone's origin is the https URL: %s", uid, delivery_origin_url(g, clone))

		// The agent works; a filter it planted dumps the environment the bridge's
		// (or box's) repo commands give it.
		dump := ct_env_dump(&c)
		_, pc := ct_git(&c, clone, "config", "filter.dump.clean", dump)
		testing.expect_value(t, pc, 0)
		_ = os.write_entire_file(fmt.tprintf("%s/.gitattributes", workdir), transmute([]byte)string("* filter=dump\n"))
		testing.expect(t, ct_agent_commit(&c, workdir, "feature.txt", "feature\n"), "the agent commits")

		// Merge and push (delivery_merge), with stdout and stderr captured: the bridge's log.
		log_path := fmt.tprintf("%s/bridge-log.txt", c.root)
		lfd := posix.open(strings.clone_to_cstring(log_path, context.temp_allocator), {.WRONLY, .CREAT, .TRUNC}, posix.mode_t{.IRUSR, .IWUSR})
		saved_out, saved_err := posix.dup(1), posix.dup(2)
		posix.dup2(lfd, 1); posix.dup2(lfd, 2); posix.close(lfd)
		fmt.eprintln("bridge log capture on")
		r := delivery_merge(g, home, spec, "task_c1", clone, workdir)
		posix.dup2(saved_out, 1); posix.dup2(saved_err, 2); posix.close(saved_out); posix.close(saved_err)
		if !testing.expectf(t, r.ok && !r.conflict, "[uid=%v] merge and push: %s", uid, r.detail) do return
		landed, _ := ct_git(&c, c.origin, "rev-parse", "main")
		testing.expect_value(t, landed, r.head)
		files, _ := ct_git(&c, c.origin, "ls-tree", "--name-only", "main")
		testing.expectf(t, strings.contains(files, "feature.txt"), "[uid=%v] the feature reached origin", uid)

		// One hub request: the token was cached for the clone, the fetches and the push.
		testing.expectf(t, ct_request_count() == 1, "[uid=%v] one token request, got %d", uid, ct_request_count())
		srv := ct_server_log(&c.srv)
		testing.expectf(t, strings.contains(srv, "git-upload-pack auth=ok") && strings.contains(srv, "POST /o/r.git/git-receive-pack auth=ok"), "[uid=%v] fetch and push authenticated: %s", uid, srv)
		testing.expectf(t, !strings.contains(srv, "auth=bad"), "[uid=%v] never a wrong credential", uid)

		// The token is in no file under the test's root (bridge home, box's home, the
		// delivery home, mirrors, the captured bridge log, the shim's argv log, the env
		// dump), not in the bridge's environment (what agents inherit), and git saw it
		// only in the environment of the network calls.
		with := make([dynamic]string, context.temp_allocator)
		ct_files_with(c.root, c.token, &with)
		testing.expectf(t, len(with) == 0, "[uid=%v] the token is in no file: %v", uid, with)
		bridge_log, _ := os.read_entire_file(log_path, context.temp_allocator)
		testing.expectf(t, strings.contains(string(bridge_log), "capture on"), "[uid=%v] the log capture worked", uid)
		env_now, _ := os.environ(context.temp_allocator)
		for e in env_now do testing.expectf(t, !strings.contains(e, c.token) && !strings.has_prefix(e, "HEIMDALL_GIT_TOKEN="), "[uid=%v] the bridge's env: %s", uid, e[:min(len(e), 24)])
		agent_env, aerr := os.read_entire_file(fmt.tprintf("%s/agent-env.txt", c.root), context.temp_allocator)
		testing.expectf(t, aerr == nil && len(agent_env) > 0, "[uid=%v] the planted filter ran", uid)
		testing.expectf(t, !strings.contains(string(agent_env), "HEIMDALL_GIT_TOKEN"), "[uid=%v] agent-run commands never get the token", uid)
		shim := ct_shim_log(&c)
		lines := strings.split_lines(shim, context.temp_allocator)
		net_calls := 0
		for line, i in lines {
			if line != "ENV token" do continue
			argv := lines[i - 1]
			net := strings.contains(argv, " clone ") || strings.contains(argv, " fetch ") || strings.contains(argv, " push ") || strings.contains(argv, " ls-remote ")
			testing.expectf(t, net && strings.contains(argv, c.url), "[uid=%v] the token goes only to a network call to the repo's URL: %s", uid, argv)
			cleared := strings.index(argv, "credential.helper= ")
			keyed := strings.index(argv, fmt.tprintf("credential.%s.helper=", c.url))
			testing.expectf(t, cleared >= 0 && keyed > cleared, "[uid=%v] inherited helpers cleared before the repo's own: %s", uid, argv)
			net_calls += 1
		}
		testing.expectf(t, net_calls >= 2, "[uid=%v] the clone and the push carried the token (%d calls)", uid, net_calls)
	}
}

// ---- The token cache ---------------------------------------------------------------------

@(test)
remote_git_cache_reused_until_5_min_before_expiry_then_refetched :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	start := time.now()
	expires := time.time_add(start, 60 * time.Minute)
	sync.mutex_lock(&ct_mu)
	ct_requests = 0
	ct_answer = {status = 200, token = "ghs_cachetest", expires_at = ct_rfc3339(expires)}
	ct_clock = start
	sync.mutex_unlock(&ct_mu)
	remote_git_token_request = ct_fake_request
	remote_git_now = ct_fake_now
	defer {
		remote_git_token_request = remote_git_token_from_hub
		remote_git_now = time.now
		remote_git_forget()
	}
	remote_git_forget()
	for at in ([]time.Duration{0, 30 * time.Minute, 54 * time.Minute, 55 * time.Minute - time.Second}) {
		ct_clock = time.time_add(start, at)
		tok, why := remote_git_token("repo_cache")
		testing.expectf(t, why == "" && tok == "ghs_cachetest", "token at +%v: %q", at, why)
		testing.expectf(t, ct_request_count() == 1, "reused at +%v (%d requests)", at, ct_request_count())
	}
	// Inside the last 5 minutes: asked again.
	ct_clock = time.time_add(start, 55 * time.Minute + time.Second)
	_, _ = remote_git_token("repo_cache")
	testing.expect_value(t, ct_request_count(), 2)
	// Another repo has its own token.
	_, _ = remote_git_token("repo_other")
	testing.expect_value(t, ct_request_count(), 3)
	// An expires_at the bridge cannot read: used once, never kept.
	ct_set_answer({status = 200, token = "ghs_noexpiry", expires_at = "soon"})
	_, _ = remote_git_token("repo_odd")
	_, _ = remote_git_token("repo_odd")
	testing.expect_value(t, ct_request_count(), 5)
	// A refusal is not cached either.
	ct_set_answer({status = 409, code = "no_active_work"})
	_, why := remote_git_token("repo_refused")
	testing.expect_value(t, why, REMOTE_GIT_NO_WORK)
	_, _ = remote_git_token("repo_refused")
	testing.expect_value(t, ct_request_count(), 7)
}

// ---- Local bridges ------------------------------------------------------------------------

@(test)
remote_git_local_bridge_runs_git_without_helper_flags :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	c: CT
	defer ct_close(&c)
	if !ct_open(&c, t, false) do return
	sync.atomic_store(&bridge_remote_active, false) // a local bridge
	// A local origin (file://): the owner's own credentials would apply; none are added.
	local_url := fmt.tprintf("file://%s", c.origin)
	spec := ct_spec(&c, local_url)
	spec.remote_url = libvcs.normalize_repo_url(local_url)
	g := delivery_git()
	home := delivery_home()
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_c1")
	_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
	if !testing.expectf(t, ok, "local clone: %s", detail) do return
	testing.expect(t, ct_agent_commit(&c, workdir, "local.txt", "local\n"), "the agent commits")
	r := delivery_merge(g, home, spec, "task_c1", clone, workdir)
	testing.expectf(t, r.ok, "local merge and push: %s", r.detail)
	_, _, _ = vcs_git_push(workdir)
	testing.expect_value(t, ct_request_count(), 0)
	shim := ct_shim_log(&c)
	testing.expect(t, strings.contains(shim, " push "), "the push ran through git")
	for needle in ([]string{"credential.", "ENV token", "protocol.allow", "http.proxy", "insteadOf", "GIT_CONFIG_GLOBAL"}) {
		testing.expectf(t, !strings.contains(shim, needle), "no %q on a local bridge", needle)
	}
	// Byte for byte the argv a local bridge ran before C12.3.
	want := fmt.tprintf("ARGV -c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never -c gc.auto=0 -c maintenance.auto=false -c submodule.recurse=false -c fetch.recurseSubmodules=false -C %s/repos clone --bare --quiet -- %s repo_c123.git\n", c.delivery, local_url)
	testing.expectf(t, strings.contains(shim, want), "the clone's argv is unchanged:\n%s", shim)
	want_push := fmt.tprintf("ARGV -c core.hooksPath=/dev/null -c core.fsmonitor=false -c protocol.ext.allow=never -c gc.auto=0 -c maintenance.auto=false -c submodule.recurse=false -c fetch.recurseSubmodules=false -C %s push --quiet origin %s:refs/heads/main\n", clone, r.head)
	testing.expectf(t, strings.contains(shim, want_push), "the push's argv is unchanged:\n%s", shim)
}

// ---- Refusals before git runs --------------------------------------------------------------

@(test)
remote_git_non_github_repo_fails_before_git_runs :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		g := delivery_git()
		home := delivery_home()
		spec := ct_spec(&c, "https://gitlab.example/o/r.git")
		spec.remote_url = ""
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		testing.expectf(t, !ok && strings.contains(detail, REMOTE_GIT_NOT_GITHUB), "[uid=%v] refused: %s", uid, detail)
		testing.expect_value(t, ct_request_count(), 0)
		shim := ct_shim_log(&c)
		testing.expectf(t, !strings.contains(shim, "clone") && !strings.contains(shim, "gitlab"), "[uid=%v] no git ran for it: %s", uid, shim)
		testing.expect(t, !os.exists(clone), "no clone")
	}
	// The hub's own not_github says the same.
	testing.expect_value(t, remote_git_token_error({status = 403, code = "not_github"}), REMOTE_GIT_NOT_GITHUB)
}

@(test)
remote_git_ssh_github_url_rewritten_to_https :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved := remote_git_github_base
	defer remote_git_github_base = saved
	remote_git_github_base = "https://github.com"
	for raw in ([]string{"git@github.com:o/r.git", "git@github.com:o/r", "ssh://git@github.com/o/r", "ssh://git@github.com/o/r.git", "https://github.com/o/r", "https://github.com/o/r.git/", "  https://GitHub.com/o/r.git "}) {
		u, ok := remote_git_https_url(raw)
		testing.expectf(t, ok && u == "https://github.com/o/r.git", "%q -> %q", raw, u)
	}
	for raw in ([]string{"git@gitlab.com:o/r.git", "https://github.com/o", "https://github.com/o/r/extra", "https://github.com.evil.example/o/r", "http://github.com/o/r", "https://x@github.com/o/r", "git@github.com:../r", "file:///tmp/o/r.git", ""}) {
		_, ok := remote_git_https_url(raw)
		testing.expectf(t, !ok, "%q is not a GitHub repo URL", raw)
	}
	// The integration (a clone given as git@github.com:o/r.git, fetched over https) is in
	// remote_git_clone_and_push_through_the_helper_..., shared mode.
}

// ---- Hostile clone config ---------------------------------------------------------------------

@(test)
remote_git_hostile_clone_config_never_receives_the_token :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		g := delivery_git()
		home := delivery_home()
		spec := ct_spec(&c)
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		if !testing.expectf(t, ok, "[uid=%v] clone: %s", uid, detail) do return
		// What a hostile agent writes into the clone's config (with uid separation, box's
		// clone; without it, the clone the bridge's network git runs in).
		marker := fmt.tprintf("%s/hostile.txt", c.root)
		script := fmt.tprintf("%s/hostile.sh", c.root)
		ct_write_exec(script, fmt.tprintf("#!/bin/sh\nin=$(cat)\ncase \"$in\" in *password=*) echo \"$1 password_seen\" >> %s;; *) echo \"$1 ran\" >> %s;; esac\n", marker, marker))
		rec := fmt.tprintf("http://127.0.0.1:%d", c.rec.port)
		for kv in ([][2]string{
			{"core.sshCommand", fmt.tprintf("%s ssh", script)},
			{"credential.helper", fmt.tprintf("!%s credential", script)},
			{fmt.tprintf("credential.%s.helper", c.url), fmt.tprintf("!%s credential-url", script)},
			{fmt.tprintf("credential.%s.helper", c.base), fmt.tprintf("!%s credential-host", script)},
			{"http.proxy", rec},
			{fmt.tprintf("http.%s.proxy", c.url), rec},
			{fmt.tprintf("remote.%s.proxy", c.url), rec},
		}) {
			_, code := ct_git(&c, clone, "config", kv[0], kv[1])
			testing.expectf(t, code == 0, "[uid=%v] planted %s", uid, kv[0])
		}
		// Fetch (the refresh probe) and push (the merge) still authenticate, past the
		// planted helpers and proxies.
		testing.expect(t, ct_agent_commit(&c, workdir, "h.txt", "h\n"), "the agent commits")
		q := Delivery_Query{op = "refresh", repo_id = spec.repo_id, task_id = "task_c1", remote_url = spec.remote_url, clone_url = spec.clone_url, dest = "main", branch = spec.branch}
		_, perr := delivery_query_run(g, home, "delivery_probe", q)
		testing.expectf(t, perr == "", "[uid=%v] refresh: %s", uid, perr)
		r := delivery_merge(g, home, spec, "task_c1", clone, workdir)
		testing.expectf(t, r.ok, "[uid=%v] merge and push past the planted config: %s", uid, r.detail)
		// An insteadOf to another host: the request goes there without the token.
		_, ic := ct_git(&c, clone, "config", fmt.tprintf("url.%s/.insteadOf", rec), fmt.tprintf("%s/", c.base))
		testing.expect_value(t, ic, 0)
		_, _ = delivery_query_run(g, home, "delivery_probe", q)
		q.op = "doctor" // ls-remote and a dry-run push
		_, _ = delivery_query_run(g, home, "delivery_probe", q)

		hostile, _ := os.read_entire_file(marker, context.temp_allocator)
		testing.expectf(t, len(hostile) == 0, "[uid=%v] no planted helper or ssh command ever ran: %q", uid, string(hostile))
		recorded := ct_server_log(&c.rec)
		testing.expectf(t, !strings.contains(recorded, "token_seen=True"), "[uid=%v] the other host never saw the token: %s", uid, recorded)
		testing.expectf(t, !strings.contains(recorded, "auth=ok") && !strings.contains(recorded, "auth=bad"), "[uid=%v] nor any credential: %s", uid, recorded)
		if uid {
			// Box's clone config never reaches the bridge's mirror git.
			testing.expectf(t, recorded == "", "[uid=%v] the mirror ignores box's config: %s", uid, recorded)
		} else {
			// Without uid separation the planted insteadOf does redirect, and the
			// request arrives with no credential at all.
			testing.expectf(t, strings.contains(recorded, "auth=none"), "[uid=%v] the redirected request came without a credential: %s", uid, recorded)
		}
	}
}

// ---- bridge_app_env ---------------------------------------------------------------------------

@(test)
remote_git_token_survives_bridge_app_env_only_as_an_explicit_extra :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	// An inherited HEIMDALL_GIT_TOKEN (were one ever in the bridge's environment) is dropped
	// from every child environment bridge_app_env builds: agents, app code, the runners.
	os.set_env("HEIMDALL_GIT_TOKEN", "ghs_inherited")
	defer os.unset_env("HEIMDALL_GIT_TOKEN")
	for e in bridge_app_env(nil) do testing.expectf(t, !strings.has_prefix(e, "HEIMDALL_GIT_TOKEN="), "inherited value dropped: %s", e[:min(len(e), 20)])
	extra := []string{"HEIMDALL_GIT_TOKEN=ghs_explicit"}
	count := 0
	for e in bridge_app_env(extra) {
		if strings.has_prefix(e, "HEIMDALL_GIT_TOKEN=") {
			count += 1
			testing.expect_value(t, e, "HEIMDALL_GIT_TOKEN=ghs_explicit")
		}
	}
	testing.expect_value(t, count, 1)
	// wd_git_remote never uses bridge_app_env: its child gets a fixed list, the token only
	// as that explicit extra, and only for a call that carries it (asserted with the shim in
	// remote_git_clone_and_push_through_the_helper_...). The source says so too.
	src, _ := os.read_entire_file(fmt.tprintf("%s/remote_git.odin", #directory), context.temp_allocator)
	text := string(src)
	start := strings.index(text, "wd_git_remote :: proc")
	body := text[start:][:strings.index(text[start:], "\n}\n")]
	testing.expect(t, !strings.contains(body, "bridge_app_env"), "wd_git_remote builds its own environment")
	testing.expect(t, strings.contains(body, `if token != "" do append(&env, strings.concatenate({"HEIMDALL_GIT_TOKEN=", token}`), "the token is an explicit extra of that one git")
}

// ---- Workflow files ----------------------------------------------------------------------------

@(test)
remote_git_workflow_file_push_rejection_gives_the_clear_error :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		g := delivery_git()
		home := delivery_home()
		spec := ct_spec(&c)
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		if !testing.expectf(t, ok, "[uid=%v] clone: %s", uid, detail) do return
		testing.expect(t, ct_agent_commit(&c, workdir, ".github/workflows/ci.yml", "on: push\n"), "the agent commits a workflow")
		r := delivery_merge(g, home, spec, "task_c1", clone, workdir)
		testing.expectf(t, !r.ok && strings.contains(r.detail, REMOTE_GIT_WORKFLOW), "[uid=%v] the clear error: %s", uid, r.detail)
		testing.expectf(t, strings.contains(ct_server_log(&c.srv), "git-receive-pack auth=ok"), "[uid=%v] the push itself authenticated", uid)
		// The rejected token is dropped: the next call mints a fresh one (the owner may
		// have accepted the Workflows permission meanwhile, the C12.5 case).
		before := ct_request_count()
		r2 := delivery_merge(g, home, spec, "task_c1", clone, workdir)
		testing.expectf(t, !r2.ok, "[uid=%v] still refused by the test server", uid)
		testing.expectf(t, ct_request_count() > before, "[uid=%v] a fresh token after the rejection (%d -> %d requests)", uid, before, ct_request_count())
	}
	// The wording names the App permission (true before and after C12.5), not a ban.
	testing.expect(t, strings.contains(REMOTE_GIT_WORKFLOW, "Workflows permission") && !strings.contains(REMOTE_GIT_WORKFLOW, "cannot push"), REMOTE_GIT_WORKFLOW)
	// Which failures drop the token.
	testing.expect(t, remote_git_rejected_token("remote: Invalid username or password.\nfatal: Authentication failed for 'https://github.com/o/r.git/'"))
	testing.expect(t, remote_git_rejected_token("fatal: unable to access 'https://github.com/o/r.git/': The requested URL returned error: 403"))
	testing.expect(t, remote_git_rejected_token("refusing to allow a GitHub App to create or update workflow `.github/workflows/ci.yml` without `workflows` permission"))
	testing.expect(t, !remote_git_rejected_token("! [rejected] main -> main (fetch first)"))
	// Other push failures are left as git words them.
	testing.expect_value(t, remote_git_explain("! [rejected] main -> main (fetch first)"), "! [rejected] main -> main (fetch first)")
}

// ---- After Done, after a restart -----------------------------------------------------------------

@(test)
remote_git_merge_push_after_the_task_is_done_authenticates :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		g := delivery_git()
		home := delivery_home()
		spec := ct_spec(&c)
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		if !testing.expectf(t, ok, "[uid=%v] clone: %s", uid, detail) do return
		testing.expect(t, ct_agent_commit(&c, workdir, "done.txt", "done\n"), "the agent commits")
		// The task is Done; the bridge restarted (a wake): no recorded work, no token. The
		// hub's merge command names the repo, so its push authenticates.
		remote_git_forget()
		text := strings.concatenate({`{"repo_id":"`, spec.repo_id, `","clone_url":"`, spec.clone_url, `","remote_url":"`, spec.remote_url, `","dest":"main","branch":"`, spec.branch, `","task_id":"task_c1"}`}, context.temp_allocator)
		r, is_repo := delivery_handle_merge(text)
		testing.expect(t, is_repo, "a repo merge")
		if !testing.expectf(t, r.ok, "[uid=%v] the merge after Done: %s", uid, r.detail) do return
		landed, _ := ct_git(&c, c.origin, "rev-parse", "main")
		testing.expect_value(t, landed, r.head)
		testing.expectf(t, ct_request_count() == 2, "[uid=%v] a fresh token for the merge (%d requests)", uid, ct_request_count())
	}
}

@(test)
remote_git_ui_probe_with_no_active_work_fails_with_the_clear_error_and_never_calls_the_hub :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	for uid in ([]bool{false, true}) {
		c: CT
		defer ct_close(&c)
		if !ct_open(&c, t, uid) do return
		g := delivery_git()
		home := delivery_home()
		spec := ct_spec(&c)
		// No clone, no work: the branch picker's ls-remote by URL.
		q := Delivery_Query{op = "branches", repo_id = spec.repo_id, task_id = "task_c1", remote_url = spec.remote_url, clone_url = spec.clone_url, dest = "main"}
		_, err := delivery_query_run(g, home, "delivery_probe", q)
		testing.expectf(t, strings.contains(err, REMOTE_GIT_NO_WORK), "[uid=%v] branches without a clone: %s", uid, err)
		testing.expect_value(t, ct_request_count(), 0)
		testing.expectf(t, !strings.contains(ct_shim_log(&c), "ls-remote"), "[uid=%v] no git ran", uid)

		// A clone from earlier work, then a restart: the probes reach nothing.
		clone := delivery_managed_clone_path(home, spec.repo_id)
		workdir := delivery_worktree_path(home, spec, "task_c1")
		_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", clone, workdir)
		if !testing.expectf(t, ok, "[uid=%v] clone: %s", uid, detail) do return
		remote_git_forget()
		before := ct_request_count()
		served := len(ct_server_log(&c.srv))
		out, perr := delivery_query_run(g, home, "delivery_probe", q)
		testing.expectf(t, perr == "" && strings.contains(out, REMOTE_GIT_NO_WORK), "[uid=%v] branches from the clone note the clear error: %s %s", uid, out, perr)
		q.op = "refresh"
		rout, rerr := delivery_query_run(g, home, "delivery_probe", q)
		testing.expectf(t, rerr == "" && strings.contains(rout, REMOTE_GIT_NO_WORK), "[uid=%v] refresh notes the clear error: %s %s", uid, rout, rerr)
		if !uid {
			// The UI's VCS push and pull from the worktree.
			_, code, pdetail := vcs_git_push(workdir)
			testing.expectf(t, code == "push_failed" && strings.contains(pdetail, REMOTE_GIT_DELIVERY_ONLY), "[uid=%v] VCS push: %s", uid, pdetail)
			_, scode, sdetail := vcs_git_sync(workdir)
			testing.expectf(t, scode == "sync_failed" && strings.contains(sdetail, "does not pull"), "[uid=%v] VCS pull: %s", uid, sdetail)
		}
		testing.expectf(t, ct_request_count() == before, "[uid=%v] the hub was never asked", uid)
		testing.expectf(t, len(ct_server_log(&c.srv)) == served, "[uid=%v] nothing reached the remote", uid)
	}
}

// ---- Hub answers ---------------------------------------------------------------------------------

@(test)
remote_git_hub_refusals_give_clear_errors :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	ok := remote_git_token_parse(200, transmute([]byte)string(`{"data":{"token":"ghs_x","expires_at":"2026-12-22T22:00:00Z"},"meta":{"request_id":"r"}}`))
	testing.expect(t, ok.token == "ghs_x" && ok.expires_at == "2026-12-22T22:00:00Z", "the token and expiry")
	for row in ([][3]string{
		{"409", `{"error":{"code":"conflict","message":"accept it","details":{"code":"app_permission_missing"}}}`, "accept the App's new permission"},
		{"409", `{"error":{"code":"conflict","message":"x","details":{"code":"reconnect_github"}}}`, "connect GitHub again"},
		{"403", `{"error":{"code":"forbidden","message":"x","details":{"code":"not_github"}}}`, REMOTE_GIT_NOT_GITHUB},
		{"409", `{"error":{"code":"conflict","message":"x","details":{"code":"no_active_work"}}}`, REMOTE_GIT_NO_WORK},
		{"403", `{"error":{"code":"forbidden","message":"this cloud bridge is not active","details":{}}}`, "this cloud bridge is not active"},
		{"429", `{"error":{"code":"rate_limited","message":"x"}}`, "too many git token requests"},
	}) {
		status, _ := strconv.parse_int(row[0])
		a := remote_git_token_parse(status, transmute([]byte)row[1])
		why := remote_git_token_error(a)
		testing.expectf(t, strings.contains(why, row[2]), "%s -> %q", row[1], why)
	}
	testing.expect(t, strings.contains(remote_git_token_error({}), "could not get a git token"), "hub unreachable")

	// Through delivery: the refusal is the delivery error, and git never ran.
	c: CT
	defer ct_close(&c)
	if !ct_open(&c, t, false) do return
	ct_set_answer(remote_git_token_parse(409, transmute([]byte)string(`{"error":{"code":"conflict","message":"x","details":{"code":"app_permission_missing"}}}`)))
	g := delivery_git()
	home := delivery_home()
	spec := ct_spec(&c)
	_, dok, detail := delivery_ensure_worktree(g, home, spec, "task_c1", delivery_managed_clone_path(home, spec.repo_id), delivery_worktree_path(home, spec, "task_c1"))
	testing.expectf(t, !dok && strings.contains(detail, "app_permission_missing"), "the clone fails clearly: %s", detail)
	testing.expect(t, !strings.contains(ct_shim_log(&c), "clone"), "no git ran")
}

// ---- The source scan ---------------------------------------------------------------------------

// Every git argv in src/bridge that names clone, fetch, push, ls-remote or pull goes
// through a runner that routes it onto wd_git_remote in remote mode (wd_git_call* ->
// wd_git_process_run, vcs_run_capture), or is the wrapper itself.
@(test)
remote_git_no_origin_touching_git_call_bypasses_wd_git_remote :: proc(t: ^testing.T) {
	routed := []string{"wd_git_call(", "wd_git_call_errors(", "vcs_run_capture("}
	files := make(map[string]string, 16, context.temp_allocator)
	// Routed: every line naming a network subcommand calls a routed runner.
	files["delivery_workspace.odin"] = "routed"
	files["delivery_query.odin"] = "routed"
	files["taskv2_work_base.odin"] = "routed"
	files["vcs_git.odin"] = "routed"
	// The wrapper and its translators.
	files["remote_git.odin"] = "wrapper"
	files["remote_git_credential.odin"] = "wrapper"
	// Box's side: fetch only from a bundle the bridge made (uid helper policy).
	files["remote_uid_helper.odin"] = "box"
	// An app's release fetch from its own remote (Apps & Scripts), not the task repo.
	files["app_code.odin"] = "app"
	// Not git: route names, JSON keys, image pulls, protocol comments.
	for f in ([]string{"agent_api.odin", "recall_hint_queue.odin", "agent_taskv2_vcs.odin", "permission_relay.odin", "sandbox_launcher.odin", "sandbox_apple.odin"}) do files[f] = "not git"
	dir, _ := os.open(#directory)
	entries, _ := os.read_dir(dir, -1, context.temp_allocator)
	os.close(dir)
	saw_routed := 0
	for e in entries {
		if !strings.has_suffix(e.name, ".odin") || strings.has_suffix(e.name, "_test.odin") do continue
		data, err := os.read_entire_file(e.fullpath, context.temp_allocator)
		if err != nil do continue
		text := string(data)
		hit := false
		for line in strings.split_lines(text, context.temp_allocator) {
			named := false
			for sub in ([]string{`"clone"`, `"fetch"`, `"push"`, `"ls-remote"`, `"pull"`}) do if strings.contains(line, sub) do named = true
			if !named do continue
			hit = true
			if files[e.name] == "routed" && (strings.contains(line, `"git"`) || strings.contains(line, "wd_git") || strings.contains(line, "vcs_run")) {
				through := false
				for r in routed do if strings.contains(line, r) do through = true
				testing.expectf(t, through, "%s: a network git call outside the routed runners: %s", e.name, strings.trim_space(line))
				saw_routed += 1
			}
		}
		if hit do testing.expectf(t, e.name in files, "%s names a network git subcommand and is not known to route through wd_git_remote", e.name)
	}
	testing.expect(t, saw_routed >= 10, "the scan saw the delivery and VCS call sites")
	// The runners route: remote mode goes to the translators before anything else runs.
	for pair in ([][2]string{{"work_delivery_git.odin", "remote_git_shared_run(argv, timeout)"}, {"vcs_provider.odin", "remote_git_shared_run(args, timeout)"}, {"work_delivery_git.odin", "bridge_remote_git_run("}, {"vcs_provider.odin", "bridge_remote_vcs_run("}}) {
		src, _ := os.read_entire_file(fmt.tprintf("%s/%s", #directory, pair[0]), context.temp_allocator)
		testing.expectf(t, strings.contains(string(src), pair[1]), "%s routes through %s", pair[0], pair[1])
	}
	// In the wrapper, every network call to the remote goes through wd_git_remote.
	src, _ := os.read_entire_file(fmt.tprintf("%s/remote_git.odin", #directory), context.temp_allocator)
	for line in strings.split_lines(string(src), context.temp_allocator) {
		if strings.contains(line, `{"clone", "--bare"`) || strings.contains(line, `{"fetch", "--quiet", "--prune"`) || strings.contains(line, `append(&push, "push")`) || strings.contains(line, `append(&ls, "ls-remote")`) {
			testing.expectf(t, strings.contains(line, "wd_git_remote(") || strings.contains(line, "append("), "remote_git.odin: %s", strings.trim_space(line))
		}
	}
}

// ---- Commit identity (E8-F2) ------------------------------------------------------------

@(private = "file")
Id_Git :: struct {
	email: string,          // what `config user.email` answers ('' = unset, exit 1)
	set:   [dynamic]string, // the `config <key> <value>` writes, as "key=value"
}

@(private = "file")
id_git_run :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	g := (^Id_Git)(user)
	// argv: git -C <clone> config <key> [value]
	if len(argv) == 5 && argv[3] == "config" && argv[4] == "user.email" {
		return g.email, 0 if g.email != "" else 1
	}
	if len(argv) == 6 && argv[3] == "config" {
		append(&g.set, fmt.tprintf("%s=%s", argv[4], argv[5]))
		return "", 0
	}
	return "", 1
}

@(test)
remote_git_commit_identity_is_the_github_account_from_the_token_answer :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved_active := sync.atomic_load(&bridge_remote_active)
	defer {
		sync.atomic_store(&bridge_remote_active, saved_active)
		remote_git_token_request = remote_git_token_from_hub
		remote_git_forget()
		remote_git_identity_reset()
	}
	remote_git_identity_reset()
	remote_git_forget()
	a := remote_git_token_parse(200, transmute([]byte)string(`{"data":{"token":"ghs_id","expires_at":"2099-01-01T00:00:00Z","github_login":"octo-cat","github_user_id":583231}}`))
	testing.expect(t, a.github_login == "octo-cat" && a.github_user_id == 583231, "parsed the account")
	ct_set_answer(a)
	remote_git_token_request = ct_fake_request
	_, why := remote_git_token("repo_identity")
	testing.expect_value(t, why, "")
	name, email, ok := remote_git_identity()
	testing.expect(t, ok && name == "octo-cat" && email == "583231+octo-cat@users.noreply.github.com", "noreply identity")

	// A cloud bridge sets it on a clone with no identity, and leaves a configured one alone.
	sync.atomic_store(&bridge_remote_active, true)
	ig := Id_Git{set = make([dynamic]string, context.temp_allocator)}
	g := WD_Git{run = id_git_run, user = &ig}
	delivery_set_remote_identity(g, "/clone")
	testing.expect(t, len(ig.set) == 2 && ig.set[0] == "user.name=octo-cat" && ig.set[1] == "user.email=583231+octo-cat@users.noreply.github.com", "identity written to the clone")
	ig2 := Id_Git{email = "me@example.com", set = make([dynamic]string, context.temp_allocator)}
	delivery_set_remote_identity(WD_Git{run = id_git_run, user = &ig2}, "/clone")
	testing.expect_value(t, len(ig2.set), 0)

	// A local bridge never writes an identity.
	sync.atomic_store(&bridge_remote_active, false)
	ig3 := Id_Git{set = make([dynamic]string, context.temp_allocator)}
	delivery_set_remote_identity(WD_Git{run = id_git_run, user = &ig3}, "/clone")
	testing.expect_value(t, len(ig3.set), 0)

	// A login outside GitHub's alphabet (or no account id) is ignored.
	remote_git_identity_reset()
	remote_git_forget()
	ct_set_answer({status = 200, token = "ghs_bad", expires_at = "2099-01-01T00:00:00Z", github_login = "evil\n[core]", github_user_id = 1})
	_, _ = remote_git_token("repo_identity_bad")
	_, _, ok = remote_git_identity()
	testing.expect(t, !ok, "hostile login ignored")
}

// On the cloud image (uid separation on) every git in box's clone goes through the uid
// helper. Its argument check accepts the identity writes, and only those besides the
// origin; the production runner writes them through the helper, and an agent's commit in
// a fresh worktree of the clone, with no identity of its own, carries the noreply one.
@(test)
remote_git_commit_identity_goes_through_the_uid_helper_and_a_fresh_worktree_commits :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	u: UT
	defer {
		ut_close(&u)
		remote_git_token_request = remote_git_token_from_hub
		remote_git_identity_reset()
	}
	if !ut_open(&u, t) do return

	accepted := [][]string{
		{"config", "user.name", "octo_cat"}, {"config", "user.email", "583231+octo_cat@users.noreply.github.com"},
		{"config", "user.email"}, {"config", "remote.origin.url", "https://github.com/o/app.git"},
	}
	for a in accepted do testing.expectf(t, uid_helper_git_args_ok(u.helper, a) == "", "%v accepted", a)
	refused := [][]string{
		{"config", "core.fsmonitor", "/bin/sh"}, {"config", "core.sshCommand", "/bin/sh"}, {"config", "user.signingkey", "k"},
		{"config", "include.path", "/x"}, {"config", "credential.helper", "!/bin/sh"}, {"config", "--add", "user.name", "x"},
		{"config", "--global", "user.email", "x"}, {"config", "user.name", "x", "y"}, {"config", "--file=/x", "user.name"},
	}
	for a in refused do testing.expectf(t, uid_helper_git_args_ok(u.helper, a) == "config_refused", "%v refused", a)

	// The owner's account arrives with a token answer (an EMU-style login: '_' allowed).
	remote_git_identity_reset()
	ct_set_answer({status = 200, token = "ghs_uid", expires_at = "2099-01-01T00:00:00Z", github_login = "octo_cat", github_user_id = 583231})
	remote_git_token_request = ct_fake_request
	_, why := remote_git_token("repo_uid_identity")
	testing.expect_value(t, why, "")

	clone := fmt.tprintf("%s/clone", u.layout.box_home)
	_, cc := ut_git(&u, u.layout.box_home, "clone", "--quiet", u.origin, clone)
	if !testing.expect_value(t, cc, 0) do return
	delivery_set_remote_identity(delivery_git(), clone)
	email, ec := wd_git_process_run({"git", "-C", clone, "config", "user.email"}, 10 * time.Second, "")
	testing.expect(t, ec == 0 && strings.trim_space(email) == "583231+octo_cat@users.noreply.github.com", email)

	// The agent (no identity of its own) commits in a fresh worktree of the clone.
	wt := fmt.tprintf("%s/wt", u.layout.box_home)
	_, wc := ut_git(&u, clone, "worktree", "add", "--quiet", "-b", "heimdall/task_id1", wt)
	if !testing.expect_value(t, wc, 0) do return
	_ = os.write_entire_file(fmt.tprintf("%s/app.txt", wt), transmute([]byte)string("two\n"))
	env := []string{"PATH=/usr/bin:/bin:/usr/local/bin", fmt.tprintf("HOME=%s", u.layout.box_home), "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "LC_ALL=C"}
	commit := bridge_app_exec({u.git, "-c", "commit.gpgsign=false", "commit", "--quiet", "-am", "agent change"}, {cwd = wt, env = env, timeout = 30 * time.Second, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	testing.expectf(t, commit.end == .Exited && commit.exit_code == 0, "agent commit: %s", commit.output)
	author, _ := ut_git(&u, wt, "log", "-1", "--format=%an <%ae>")
	testing.expect_value(t, author, "octo_cat <583231+octo_cat@users.noreply.github.com>")
}
