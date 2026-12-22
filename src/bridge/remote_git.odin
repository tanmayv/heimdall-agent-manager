#+build !windows
// Git on a uid-separated remote bridge (C3.4, plan rev 3 §3.6; C12 plan §3.4).
//
// The bridge uid never runs git in a box-owned repository and never sets
// safe.directory. Every git command the bridge's runners (wd_git_process_run, vcs_run)
// would run with `-C <path inside box's home>` goes to the uid helper and runs as box.
// The network commands are translated:
//
//   clone   the bridge clones a bare MIRROR (~heimdall/mirrors/<repo>.git) through
//           wd_git_remote; box inits its clone and fetches every branch from a bundle
//   fetch   the bridge fetches origin into the mirror; box fetches the same refspecs
//           from a bundle of the mirror's branches (thin: only what box lacks)
//   push    box bundles the commit (helper bundle_out: straight into the root-owned
//           hand-off dir); the bridge fetches that bundle into the mirror, checks the
//           commit, and pushes it from the mirror
//   ls-remote  answered by the bridge against the mirror's URL
//
// wd_git_remote is the ONE proc that runs git as the bridge uid in remote mode: in a
// mirror (or no repository), with global/system config off, hooks off, no inherited
// credential helper, no ssh command. It is also the only place the GitHub credential
// is added (C12.3, remote_git_credential.odin): the network calls name the repo, and
// its URL comes from the work the hub gave this bridge, never from a repo's config.
package main

import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import local_socket "odin_test:lib/local_socket"

// ---- The helper client ---------------------------------------------------------------

// bridge_uid_helper_call sends one request to the uid helper and reads its answer.
bridge_uid_helper_call :: proc(req: Uid_Helper_Request) -> (resp: Uid_Helper_Response, ok: bool) {
	body, merr := json.marshal(req, allocator = context.temp_allocator)
	if merr != nil do return {}, false
	fd, dialed := local_socket.dial(bridge_remote_uid_layout.helper_socket)
	if !dialed do return {}, false
	defer local_socket.close(fd)
	sent := 0
	for sent < len(body) {
		n := local_socket.send(fd, body[sent:])
		if n <= 0 do break // the helper may already have answered (a refusal): read it
		sent += n
	}
	local_socket.shutdown(fd, .Write)
	data, rok := uid_helper_read_all(fd, 64 * 1024 * 1024)
	if !rok do return {}, false
	if json.unmarshal(data, &resp, allocator = context.temp_allocator) != nil do return {}, false
	return resp, true
}

// bridge_uid_helper_git runs git as box in a directory inside box's home.
bridge_uid_helper_git :: proc(cwd: string, args: []string, timeout: time.Duration, input := "", exact := false, join_stderr := false) -> (string, int) {
	resp, ok := bridge_uid_helper_call({op = "git", as = "box", cwd = cwd, args = args, stdin = input,
		timeout_ms = int(time.duration_milliseconds(timeout)), exact = exact, join_stderr = join_stderr})
	if !ok do return "the uid helper did not answer", -1
	if !resp.ok do return strings.concatenate({"the uid helper refused: ", resp.error}, context.temp_allocator), -1
	return resp.output, resp.exit
}

bridge_uid_helper_mkdir :: proc(path: string) -> bool {
	resp, ok := bridge_uid_helper_call({op = "mkdir", as = "box", path = path})
	return ok && resp.ok
}

// ---- The bridge's own git (mirrors only) ------------------------------------------------

@(rodata)
REMOTE_GIT_BRIDGE_HARDENING := [?]string{
	"core.hooksPath=/dev/null", "core.fsmonitor=false", "credential.helper=", "core.sshCommand=", "core.askPass=",
	"protocol.ext.allow=never", "gc.auto=0", "maintenance.auto=false", "submodule.recurse=false", "fetch.recurseSubmodules=false",
}

// Tests record every git the bridge uid runs here (directory, argv); nil in production.
remote_git_bridge_exec_hook: proc(dir: string, args: []string)
remote_git_bridge_exec_hook_mu: sync.Mutex

// remote_uid_resolves_under: path (absolute) is, or would be, inside root: lexically,
// and with its nearest existing ancestor resolved (a symlink into root counts).
remote_uid_resolves_under :: proc(path, root: string) -> bool {
	clean, _ := filepath.clean(path, context.temp_allocator)
	if !strings.has_prefix(clean, "/") do return false
	if remote_uid_path_under(clean, root) do return true
	real_root := root
	if r, ok := bridge_os_real_path(root); ok do real_root = r
	cur := clean
	for cur != "" {
		if r, ok := bridge_os_real_path(cur); ok {
			rest := clean[len(cur):] if cur != "/" else clean
			return remote_uid_path_under(strings.concatenate({strings.trim_right(r, "/"), rest}, context.temp_allocator), real_root)
		}
		i := strings.last_index_byte(cur, '/')
		if i < 0 do break
		cur = cur[:i] if i > 0 else ("" if cur == "/" else "/")
	}
	return false
}

// remote_git_url_in_box: url names a local repository (a path, relative to base, or a
// file:// URL) that is, or would be, inside box's home. The bridge never runs
// upload-pack (or anything else) as its own uid in a box-owned repository.
remote_git_url_in_box :: proc(url, base: string) -> bool {
	if !bridge_remote_uid_active() do return false
	u := strings.trim_space(url)
	if u == "" || strings.has_prefix(u, "-") do return false
	path: string
	switch {
	case len(u) >= 7 && strings.equal_fold(u[:7], "file://"):
		rest := u[7:]
		slash := strings.index_byte(rest, '/')
		if slash < 0 do return true // not a usable file URL: refuse rather than guess
		decoded, ok := remote_git_percent_decode(rest[slash:])
		if !ok do return true
		path = decoded
	case strings.contains(u, "://"):
		return false
	case:
		// [user@]host:path (scp-like ssh) has a colon before any slash.
		colon, slash := strings.index_byte(u, ':'), strings.index_byte(u, '/')
		if colon > 0 && (slash < 0 || colon < slash) do return false
		path = u if strings.has_prefix(u, "/") else strings.concatenate({strings.trim_right(base, "/"), "/", u}, context.temp_allocator)
	}
	return remote_uid_resolves_under(path, bridge_remote_uid_layout.box_home)
}

@(private = "file")
remote_git_percent_decode :: proc(s: string) -> (string, bool) {
	if strings.index_byte(s, '%') < 0 do return s, true
	out := make([dynamic]u8, 0, len(s), context.temp_allocator)
	hexval :: proc(c: u8) -> (u8, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] != '%' {append(&out, s[i]); continue}
		if i + 2 >= len(s) do return "", false
		hi, hok := hexval(s[i + 1])
		lo, lok := hexval(s[i + 2])
		if !hok || !lok do return "", false
		append(&out, hi << 4 | lo)
		i += 2
	}
	return string(out[:]), true
}

// wd_git_remote: the one place a remote bridge runs git as its own uid against a
// remote. With uid separation dir is a bridge-owned mirror (or the mirrors directory,
// for a URL-only ls-remote); anything inside box's home is refused before any process
// starts, and so is any argument naming a local repository in box's home (a clone,
// fetch, push or ls-remote source given as a path or file:// URL). Without it (agents
// share the bridge's uid) dir is a managed clone (or the clones directory).
//
// repo (C12.3): the call reaches that repo's remote and carries its token. The URL it
// uses must be one of args, exactly the one recorded for the repo's work; the token
// comes from memory or the hub and goes only into this git's environment.
wd_git_remote :: proc(dir: string, args: []string, timeout: time.Duration, input := "", repo := "") -> (string, int) {
	if !remote_git_dir_ok(dir) {
		return "fatal: the bridge runs git only in its own mirrors", -1
	}
	for a in args {
		if remote_git_url_in_box(a, dir) do return "fatal: the bridge never runs git against a repository in box's home", -1
	}
	credential: []string
	token := ""
	if repo != "" {
		url, auth, why := remote_git_resolve(repo, "")
		if why != "" do return refused(why)
		if auth {
			named := false
			for a in args do if a == url do named = true
			if !named do return refused("the bridge names the repo's URL explicitly")
			t, terr := remote_git_token(repo)
			if terr != "" do return refused(terr)
			token, credential = t, remote_git_credential_args(url)
		}
	}
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	hook := remote_git_bridge_exec_hook
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
	if hook != nil do hook(dir, args)
	git := bridge_runtime_find_on_path("git")
	defer delete(git)
	if git == "" do return "", -1
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "/bin/sh", "-c", `exec 2>&1; exec "$@"`, "sh", git)
	for s in REMOTE_GIT_BRIDGE_HARDENING do append(&argv, "-c", s)
	append(&argv, ..credential)
	append(&argv, ..args)
	in_file, input_dir, ok := wd_git_input(input)
	if !ok do return "", -1
	defer wd_git_input_close(in_file, input_dir)
	path := os.get_env("PATH", context.temp_allocator)
	env := make([dynamic]string, context.temp_allocator)
	append(&env,
		fmt.tprintf("PATH=%s", path if path != "" else "/usr/local/bin:/usr/bin:/bin"),
		strings.concatenate({"HOME=", remote_git_home()}, context.temp_allocator),
		"GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1", "GIT_TERMINAL_PROMPT=0", "GIT_ASKPASS=", "SSH_ASKPASS=", "LC_ALL=C",
	)
	if token != "" do append(&env, strings.concatenate({"HEIMDALL_GIT_TOKEN=", token}, context.temp_allocator))
	result := bridge_app_exec(argv[:], {cwd = dir, stdin = in_file, env = env[:], timeout = timeout, output_limit = BRIDGE_PROCESS_OUTPUT_LIMIT})
	code := result.exit_code if result.end == .Exited else -1
	if token != "" && code != 0 {
		// A rejected token is dropped, so the next call mints a fresh one.
		if remote_git_rejected_token(result.output) do remote_git_token_forget(repo)
		return remote_git_explain(result.output), code
	}
	return result.output, code
}

// remote_git_mirror_repo: the repo id a mirror is named after (mirrors/<id>.git).
remote_git_mirror_repo :: proc(mirror: string) -> string {
	name := filepath.base(mirror)
	return name[:len(name) - 4] if strings.has_suffix(name, ".git") else ""
}

// remote_git_mirror_for: the mirror of a managed clone (<box delivery>/repos/<id>.git).
remote_git_mirror_for :: proc(clone: string) -> (string, bool) {
	repos := strings.concatenate({remote_uid_box_delivery_home(), "/repos/"}, context.temp_allocator)
	c := strings.trim_right(clone, "/")
	if !strings.has_prefix(c, repos) do return "", false
	name := c[len(repos):]
	if !strings.has_suffix(name, ".git") || !delivery_id_ok(name[:len(name) - 4]) do return "", false
	return strings.concatenate({remote_uid_mirrors_dir(), "/", name}, context.temp_allocator), true
}

remote_git_mirror_url :: proc(mirror: string) -> string {
	out, code := wd_git_remote(mirror, {"config", "--get", "remote.origin.url"}, 10 * time.Second)
	return strings.clone(strings.trim_space(out), context.temp_allocator) if code == 0 else ""
}

remote_git_ensure_mirrors_dir :: proc() -> bool {
	dir := remote_uid_mirrors_dir()
	if os.is_dir(dir) do return true
	return bridge_make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) == nil
}

@(private = "file")
refused :: proc(why: string) -> (string, int) {
	return strings.concatenate({"fatal: ", why}, context.temp_allocator), 128
}

// ---- Bundles ---------------------------------------------------------------------------

@(private = "file")
random_name :: proc() -> string {
	return uid_helper_random_name()
}

// remote_git_bundle_in bundles the mirror's branches for box's clone: thin against the
// commits box reports (only those the mirror has; a tip box already has contributes
// just itself, so the bundle always carries every branch). "" when the mirror has no
// branch. The file is 0640 in the inbound dir (heimdall:box, setgid).
remote_git_bundle_in :: proc(mirror, clone: string) -> (path: string, detail: string) {
	known_out, known_code := bridge_uid_helper_git(clone, {"for-each-ref", "--format=%(objectname)", "refs/heads", "refs/remotes/origin"}, 30 * time.Second)
	excludes := strings.builder_make(context.temp_allocator)
	if known_code == 0 && strings.trim_space(known_out) != "" {
		present, pcode := wd_git_remote(mirror, {"cat-file", "--batch-check=%(objectname) %(objecttype)"}, 30 * time.Second, known_out)
		tips_out, _ := wd_git_remote(mirror, {"for-each-ref", "--format=%(objectname)", "refs/heads"}, 30 * time.Second)
		tips := make(map[string]bool, 16, context.temp_allocator)
		t := tips_out
		for line in strings.split_lines_iterator(&t) do tips[strings.trim_space(line)] = true
		if pcode == 0 {
			p := present
			for line in strings.split_lines_iterator(&p) {
				fields := strings.fields(line, context.temp_allocator)
				if len(fields) != 2 || fields[1] != "commit" || !wd_sha(fields[0]) do continue
				if fields[0] in tips {
					parents, _ := wd_git_remote(mirror, {"rev-parse", strings.concatenate({fields[0], "^@"}, context.temp_allocator)}, 10 * time.Second)
					pp := parents
					for pl in strings.split_lines_iterator(&pp) do if wd_sha(strings.trim_space(pl)) do fmt.sbprintf(&excludes, "^%s\n", strings.trim_space(pl))
				} else {
					fmt.sbprintf(&excludes, "^%s\n", fields[0])
				}
			}
		}
	}
	path = strings.concatenate({strings.trim_right(bridge_remote_uid_layout.bundles_in, "/"), "/", random_name(), ".bundle"}, context.temp_allocator)
	out, code := wd_git_remote(mirror, {"bundle", "create", "--quiet", path, "--branches", "--stdin"}, DELIVERY_CLONE_TIMEOUT, strings.to_string(excludes))
	if code != 0 {
		_ = os.remove(path)
		if strings.contains(out, "empty bundle") do return "", ""
		return "", strings.concatenate({"could not bundle the mirror: ", strings.trim_space(out)}, context.temp_allocator)
	}
	_ = os.chmod(path, {.Read_User, .Write_User, .Read_Group})
	return path, ""
}

// remote_git_bundle_out: box bundles rev; the bridge fetches it from the hand-off dir
// into the mirror and checks the commit landed. Returns the commit.
remote_git_bundle_out :: proc(mirror, clone, rev: string) -> (sha: string, detail: string) {
	resp, ok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = clone, rev = rev})
	if !ok do return "", "the uid helper did not answer"
	if !resp.ok do return "", strings.concatenate({"the uid helper refused: ", resp.error}, context.temp_allocator)
	sha = strings.clone(resp.sha, context.temp_allocator)
	if !wd_sha(sha) do return "", "box reported no commit"
	if resp.path == "" {
		// Nothing to bundle: origin's tracking refs already hold the commit.
		if _, c := wd_git_remote(mirror, {"cat-file", "-e", strings.concatenate({sha, "^{commit}"}, context.temp_allocator)}, 10 * time.Second); c != 0 {
			return "", "the commit is not in the mirror"
		}
		return sha, ""
	}
	name := filepath.base(resp.path)
	defer _, _ = bridge_uid_helper_call({op = "handoff_remove", as = "box", name = name})
	if !uid_helper_handoff_name_ok(name) || resp.path != strings.concatenate({strings.trim_right(bridge_remote_uid_layout.handoff, "/"), "/", name}, context.temp_allocator) {
		return "", "the hand-off path is not in the hand-off dir"
	}
	fi, lerr := os.lstat(resp.path, context.temp_allocator)
	if lerr != nil || fi.type != .Regular do return "", "the hand-off bundle is not a regular file"
	id := name[:len(name) - len(".bundle")]
	incoming := strings.concatenate({"refs/heimdall/incoming/", id}, context.temp_allocator)
	out, code := wd_git_remote(mirror, {"fetch", "--quiet", "--no-tags", "--no-write-fetch-head", resp.path,
		strings.concatenate({"+refs/heimdall/outbound/", id, ":", incoming}, context.temp_allocator)}, DELIVERY_NETWORK_TIMEOUT)
	if code != 0 do return "", strings.concatenate({"could not take the bundle into the mirror: ", strings.trim_space(out)}, context.temp_allocator)
	got, _ := wd_git_remote(mirror, {"rev-parse", "--verify", "--quiet", incoming}, 10 * time.Second)
	_, _ = wd_git_remote(mirror, {"update-ref", "-d", incoming}, 10 * time.Second)
	if strings.trim_space(got) != sha do return "", "the bundle does not hold the commit box reported"
	return sha, ""
}

// ---- Translating the runners' argv -----------------------------------------------------

// remote_git_split: argv = git -C <path> [-c k=v | --no-replace-objects]* <sub> <rest...>
remote_git_split :: proc(argv: []string) -> (path: string, globals: []string, sub: string, rest: []string, ok: bool) {
	if len(argv) < 4 || argv[1] != "-C" do return
	path = argv[2]
	tail := argv[3:]
	i := 0
	for i < len(tail) {
		if tail[i] == "-c" && i + 1 < len(tail) {i += 2; continue}
		if tail[i] == "--no-replace-objects" {i += 1; continue}
		break
	}
	if i >= len(tail) do return
	return path, tail[:i], tail[i], tail[i + 1:], true
}

// bridge_remote_git_run: the runner behind wd_git_process_run and vcs_run in
// uid-separated remote mode. argv[0] is "git".
bridge_remote_git_run :: proc(argv: []string, timeout: time.Duration, input: string, exact := false, join_stderr := false) -> (string, int) {
	path, globals, sub, rest, ok := remote_git_split(argv)
	if !ok do return refused("the bridge runs git only with -C in a known repository")
	switch sub {
	case "clone":     return remote_git_clone(path, rest)
	case "fetch":     return remote_git_fetch(path, globals, rest, timeout)
	case "push":      return remote_git_push(path, rest, timeout)
	case "ls-remote": return remote_git_ls_remote(path, rest, timeout)
	case "pull":      return refused("a cloud bridge does not pull in a worktree; delivery updates the clone")
	}
	if !bridge_remote_box_path(path) do return refused("the bridge runs git only in box's repositories (as box) or in its own mirrors")
	all := make([dynamic]string, context.temp_allocator)
	append(&all, ..argv[3:])
	return bridge_uid_helper_git(path, all[:], timeout, input, exact, join_stderr)
}

@(private = "file")
split_options :: proc(args: []string) -> (opts: []string, positional: []string) {
	o := make([dynamic]string, context.temp_allocator)
	p := make([dynamic]string, context.temp_allocator)
	dashdash := false
	for a in args {
		if !dashdash && a == "--" {dashdash = true; continue}
		if !dashdash && strings.has_prefix(a, "-") && len(p) == 0 {append(&o, a); continue}
		append(&p, a)
	}
	return o[:], p[:]
}

remote_git_clone :: proc(parent: string, args: []string) -> (string, int) {
	_, pos := split_options(args)
	if len(pos) != 2 do return refused("unsupported clone")
	given, name := pos[0], pos[1]
	if remote_git_url_in_box(given, remote_uid_mirrors_dir()) do return refused("the bridge never clones a repository in box's home")
	clone := strings.concatenate({strings.trim_right(parent, "/"), "/", name}, context.temp_allocator)
	if !bridge_remote_box_path(clone) do return refused("clones live in box's home")
	mirror, mok := remote_git_mirror_for(clone)
	if !mok do return refused("not a managed clone")
	repo := remote_git_mirror_repo(mirror)
	url, auth, why := remote_git_resolve(repo, given)
	if why != "" do return refused(why)
	net_repo := repo if auth else ""
	if !remote_git_ensure_mirrors_dir() do return refused("cannot create the mirrors directory")
	if os.is_dir(mirror) {
		_, _ = wd_git_remote(mirror, {"config", "remote.origin.url", url}, 10 * time.Second)
		if out, code := wd_git_remote(mirror, {"fetch", "--quiet", "--prune", "--no-tags", url, "+refs/heads/*:refs/heads/*"}, DELIVERY_CLONE_TIMEOUT, repo = net_repo); code != 0 do return out, code
	} else {
		if out, code := wd_git_remote(remote_uid_mirrors_dir(), {"clone", "--bare", "--quiet", "--", url, mirror}, DELIVERY_CLONE_TIMEOUT, repo = net_repo); code != 0 {
			_ = os.remove_all(mirror)
			return out, code
		}
		_, _ = wd_git_remote(mirror, {"config", "remote.origin.fetch", "+refs/heads/*:refs/heads/*"}, 10 * time.Second)
	}
	if out, code := bridge_uid_helper_git(bridge_remote_uid_layout.box_home, {"init", "--quiet", "--bare", clone}, 30 * time.Second); code != 0 do return out, code
	bundle, detail := remote_git_bundle_in(mirror, clone)
	if detail != "" do return refused(detail)
	if bundle != "" {
		defer _ = os.remove(bundle)
		if out, code := bridge_uid_helper_git(clone, {"fetch", "--quiet", "--no-tags", bundle, "+refs/heads/*:refs/heads/*"}, DELIVERY_CLONE_TIMEOUT, join_stderr = true); code != 0 do return out, code
	}
	if head, code := wd_git_remote(mirror, {"symbolic-ref", "HEAD"}, 10 * time.Second); code == 0 && strings.has_prefix(strings.trim_space(head), "refs/heads/") {
		_, _ = bridge_uid_helper_git(clone, {"symbolic-ref", "HEAD", strings.trim_space(head)}, 10 * time.Second)
	}
	if out, code := bridge_uid_helper_git(clone, {"config", "remote.origin.url", url}, 10 * time.Second); code != 0 do return out, code
	return "", 0
}

remote_git_fetch :: proc(clone: string, globals, args: []string, timeout: time.Duration) -> (string, int) {
	opts, pos := split_options(args)
	if len(pos) < 1 || pos[0] != "origin" do return refused("a cloud bridge fetches only origin, through its mirror")
	mirror, mok := remote_git_mirror_for(clone)
	if !mok || !os.is_dir(mirror) do return refused("a cloud bridge reaches the remote only through task delivery, from a managed clone and its mirror")
	repo := remote_git_mirror_repo(mirror)
	url, auth, why := remote_git_resolve(repo, remote_git_mirror_url(mirror))
	if why != "" do return refused(why)
	if out, code := wd_git_remote(mirror, {"fetch", "--quiet", "--prune", "--no-tags", url, "+refs/heads/*:refs/heads/*"}, timeout, repo = repo if auth else ""); code != 0 do return out, code
	bundle, detail := remote_git_bundle_in(mirror, clone)
	if detail != "" do return refused(detail)
	if bundle == "" do return "", 0
	defer _ = os.remove(bundle)
	box := make([dynamic]string, context.temp_allocator)
	append(&box, ..globals)
	append(&box, "fetch")
	for o in opts do if in_fetch_options(o) do append(&box, o)
	append(&box, bundle)
	append(&box, ..pos[1:])
	return bridge_uid_helper_git(clone, box[:], timeout, join_stderr = true)
}

@(private = "file")
in_fetch_options :: proc(o: string) -> bool {
	for x in UID_HELPER_FETCH_OPTIONS do if x == o do return true
	return false
}

remote_git_push :: proc(clone: string, args: []string, timeout: time.Duration) -> (string, int) {
	opts, pos := split_options(args)
	if len(pos) != 2 || pos[0] != "origin" do return refused("a cloud bridge pushes one commit to origin, through its mirror")
	colon := strings.index_byte(pos[1], ':')
	if colon <= 0 do return refused("unsupported refspec")
	src, dst := pos[1][:colon], pos[1][colon + 1:]
	if !strings.has_prefix(dst, "refs/heads/") || !wd_fetch_branch(dst[len("refs/heads/"):]) do return refused("unsupported destination")
	for o in opts do if o != "--quiet" && o != "--dry-run" && o != "--porcelain" do return refused("unsupported push option")
	mirror, mok := remote_git_mirror_for(clone)
	if !mok || !os.is_dir(mirror) do return refused("a cloud bridge reaches the remote only through task delivery, from a managed clone and its mirror")
	repo := remote_git_mirror_repo(mirror)
	url, auth, why := remote_git_resolve(repo, remote_git_mirror_url(mirror))
	if why != "" do return refused(why)
	sha, detail := remote_git_bundle_out(mirror, clone, src)
	if detail != "" do return refused(detail)
	push := make([dynamic]string, context.temp_allocator)
	append(&push, "push")
	append(&push, ..opts)
	append(&push, url, strings.concatenate({sha, ":", dst}, context.temp_allocator))
	out, code := wd_git_remote(mirror, push[:], timeout, repo = repo if auth else "")
	dry := false
	for o in opts do if o == "--dry-run" do dry = true
	if code == 0 && !dry {
		branch := dst[len("refs/heads/"):]
		_, _ = wd_git_remote(mirror, {"update-ref", dst, sha}, 10 * time.Second)
		_, _ = bridge_uid_helper_git(clone, {"update-ref", strings.concatenate({"refs/remotes/origin/", branch}, context.temp_allocator), sha}, 10 * time.Second)
	}
	return out, code
}

remote_git_ls_remote :: proc(path: string, args: []string, timeout: time.Duration) -> (string, int) {
	opts, pos := split_options(args)
	if len(pos) < 1 do return refused("unsupported ls-remote")
	for o in opts do if o != "--heads" && o != "--symref" && o != "--quiet" && o != "-q" do return refused("unsupported ls-remote option")
	url := pos[0]
	dir := remote_uid_mirrors_dir()
	repo := ""
	if url == "origin" {
		mirror, mok := remote_git_mirror_for(path)
		if !mok || !os.is_dir(mirror) do return refused("a cloud bridge reaches the remote only through task delivery, from a managed clone and its mirror")
		url = remote_git_mirror_url(mirror)
		repo = remote_git_mirror_repo(mirror)
		dir = mirror
	} else if !remote_git_ensure_mirrors_dir() {
		return refused("cannot create the mirrors directory")
	} else {
		repo = remote_git_repo_for_url(url)
	}
	if url == "" || strings.has_prefix(url, "-") do return refused("no origin")
	if remote_git_url_in_box(url, dir) do return refused("the bridge never lists a repository in box's home")
	resolved, auth, why := remote_git_resolve(repo, url)
	if why != "" do return refused(why)
	url = resolved
	ls := make([dynamic]string, context.temp_allocator)
	append(&ls, "ls-remote")
	append(&ls, ..opts)
	append(&ls, "--", url)
	append(&ls, ..pos[1:])
	return wd_git_remote(dir, ls[:], timeout, repo = repo if auth else "")
}

// bridge_remote_vcs_run: vcs_run's path in uid-separated remote mode (git routed as
// above; another VCS is refused rather than run as the bridge in box's tree).
bridge_remote_vcs_run :: proc(args: []string, timeout: time.Duration) -> (out: string, err_out: string, ok: bool) {
	if len(args) == 0 || args[0] != "git" do return "", strings.clone("this VCS is not available on a cloud bridge"), false
	text, code := bridge_remote_git_run(args, timeout, "")
	if code == 0 do return strings.clone(text), "", true
	return "", strings.clone(text), false
}

// bridge_remote_git_direct_allowed: a runner outside the two above (app code, the
// sandbox jail) may run git in dir as the bridge uid.
bridge_remote_git_direct_allowed :: proc(dir: string) -> bool {
	return !bridge_remote_uid_active() || !remote_uid_path_under(dir, bridge_remote_uid_layout.box_home)
}

// delivery_make_dirs: mkdir -p, as box for a path in box's home.
delivery_make_dirs :: proc(path: string) -> bool {
	if bridge_remote_box_path(path) do return os.is_dir(path) || bridge_uid_helper_mkdir(path)
	err := bridge_make_directory_all(path)
	return err == nil || err == .Exist
}

// remote_uid_marker_path: in uid-separated remote mode a worktree's markers live in the
// bridge's own dir (~heimdall/.heimdall/worktree-marks/<sha256 of the workdir>/<name>),
// keyed by the workdir path the bridge itself names (resolved by the bridge), and only
// for a workdir in box's home. Nothing git reports as box (a git dir, a .git file's
// gitdir: line) ever picks the path: box controls those.
remote_uid_marker_path :: proc(workdir, name: string) -> (string, bool) {
	key := strings.trim_right(strings.trim_space(workdir), "/")
	if key == "" || name == "" || strings.contains_any(name, "/\x00") do return "", false
	if real, ok := bridge_os_real_path(key); ok do key = real
	box_home := bridge_remote_uid_layout.box_home
	if real_home, ok := bridge_os_real_path(box_home); ok do box_home = real_home
	if !remote_uid_path_under(key, box_home) || key == strings.trim_right(box_home, "/") do return "", false
	digest: [sha2.DIGEST_SIZE_256]byte
	c: sha2.Context_256
	sha2.init_256(&c)
	sha2.update(&c, transmute([]byte)key)
	sha2.final(&c, digest[:])
	dir := strings.concatenate({remote_uid_bridge_delivery_home(), "/worktree-marks/", string(hex.encode(digest[:16], context.temp_allocator))}, context.temp_allocator)
	_ = bridge_make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	if fi, err := os.lstat(dir, context.temp_allocator); err != nil || fi.type != .Directory do return "", false
	return strings.concatenate({dir, "/", name}, context.temp_allocator), true
}

// delivery_marker_read: a marker's content. In uid-separated remote mode the file is
// opened with O_NOFOLLOW and must be a regular file (a symlink or anything else is
// treated as no marker).
delivery_marker_read :: proc(path: string) -> (string, bool) {
	if !bridge_remote_uid_active() {
		data, err := os.read_entire_file(path, context.temp_allocator)
		return string(data), err == nil
	}
	fd := uid_helper_open_nofollow(path)
	if fd < 0 do return "", false
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) do return "", false
	buf: [4096]u8
	n := posix.read(fd, raw_data(buf[:]), len(buf))
	if n < 0 do return "", false
	return strings.clone(string(buf[:n]), context.temp_allocator), true
}

// delivery_marker_write replaces a marker. In uid-separated remote mode it never
// follows a symlink and never writes into anything but a regular file: the old marker
// is unlinked and a new one created with O_CREAT|O_EXCL|O_NOFOLLOW (0600).
delivery_marker_write :: proc(path, data: string) -> bool {
	if !bridge_remote_uid_active() do return os.write_entire_file(path, transmute([]byte)data) == nil
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	posix.unlink(cpath)
	fd := uid_helper_open_nofollow(path, create = true, mode = 0o600)
	if fd < 0 do return false
	defer posix.close(fd)
	return uid_helper_write_all(fd, transmute([]u8)data)
}
