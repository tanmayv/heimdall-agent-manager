#+build linux
package main

// C3.4 with REAL uids (plan rev 3 §3.6): run as root in a Linux container by
// scripts/remote-bridge/uid-tests.sh (HEIMDALL_UID_TESTS=1). Elsewhere every test here
// skips with a message.
//
// The helper runs in-process on its own threads, as root, switching each child to box
// (1001) exactly as in production. The "bridge" is the test's own thread with its
// credentials set to heimdall (1000) by raw setresuid/setresgid (they change only the
// calling thread on Linux), so the bridge's git children, its connection to the helper
// (SO_PEERCRED) and its file accesses are all uid 1000's.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import libvcs "odin_test:lib/vcs"

@(private = "file")
lx_enabled :: proc(t: ^testing.T) -> bool {
	if os.get_env("HEIMDALL_UID_TESTS", context.temp_allocator) != "1" || posix.geteuid() != 0 {
		fmt.println("SKIP (C3.4 real-uid test): needs root in a Linux container; run scripts/remote-bridge/uid-tests.sh")
		return false
	}
	return true
}

// lx_become sets THIS thread's credentials (raw syscalls: thread-local on Linux).
@(private = "file")
lx_become :: proc(uid, gid: u32) -> bool {
	gids := []linux.Gid{linux.Gid(gid)}
	if linux.setgroups(gids) != .NONE do return false
	if linux.setresgid(linux.Gid(gid), linux.Gid(gid), 0) != .NONE do return false
	return linux.setresuid(linux.Uid(uid), linux.Uid(uid), 0) == .NONE
}

@(private = "file")
lx_become_root :: proc() {
	_ = linux.setresuid(0, 0, 0)
	_ = linux.setresgid(0, 0, 0)
	gids := []linux.Gid{0}
	_ = linux.setgroups(gids)
}

// lx_run_as: fork, become uid/gid (groups = {gid}), exec argv; stdout+stderr captured.
lx_run_as :: proc(uid, gid: u32, argv: []string, cwd := "/") -> (string, int) {
	exe := strings.clone_to_cstring(argv[0], context.temp_allocator)
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	cenv := []cstring{"PATH=/usr/local/bin:/usr/bin:/bin", "HOME=/tmp", "LC_ALL=C", "GIT_CONFIG_NOSYSTEM=1", nil}
	ccwd := strings.clone_to_cstring(cwd, context.temp_allocator)
	groups := [1]posix.gid_t{posix.gid_t(gid)}
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return "", -1
	pid := posix.fork()
	if pid == 0 {
		posix.dup2(fds[1], 1)
		posix.dup2(fds[1], 2)
		for fd in 3 ..< 4096 do posix.close(posix.FD(fd))
		if uid_helper_setgroups(1, &groups[0]) != 0 || posix.setgid(posix.gid_t(gid)) != .OK || posix.setuid(posix.uid_t(uid)) != .OK do posix._exit(126)
		if posix.chdir(ccwd) != .OK do posix._exit(126)
		posix.execve(exe, raw_data(cargv), raw_data(cenv))
		posix._exit(127)
	}
	posix.close(fds[1])
	out, _ := uid_helper_read_all(fds[0], 4 * 1024 * 1024)
	posix.close(fds[0])
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return strings.trim_space(string(out)), int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1
}

@(private = "file")
LX :: struct {
	t:                         ^testing.T,
	root, origin, url, marker: string,
	layout:                    Remote_Uid_Layout,
	helper:                    ^Uid_Helper,
	th:                        ^thread.Thread,
}

@(private = "file")
lx_open :: proc(x: ^LX, t: ^testing.T) -> bool {
	x.t = t
	made, err := os.make_directory_temp("/tmp", "hx-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return false
	x.root = strings.clone(made, runtime.heap_allocator())
	posix.chmod(strings.clone_to_cstring(x.root, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
	l := ut_layout_under(x.root)
	l.bridge_uid, l.bridge_gid, l.box_uid, l.box_gid = REMOTE_BRIDGE_UID, REMOTE_BRIDGE_UID, REMOTE_BOX_UID, REMOTE_BOX_UID
	x.layout = l
	_ = bridge_make_directory_all(fmt.tprintf("%s/run", x.root))
	if ok, why := remote_entry_prepare_uid_dirs(l); !testing.expect(t, ok, why) do return false
	x.origin = fmt.aprintf("%s/origin.git", x.root, allocator = runtime.heap_allocator())
	x.url = fmt.aprintf("file://%s", x.origin, allocator = runtime.heap_allocator())
	x.marker = fmt.aprintf("%s/marker", x.root, allocator = runtime.heap_allocator())
	_ = os.write_entire_file(x.marker, nil)
	posix.chmod(strings.clone_to_cstring(x.marker, context.temp_allocator), {.IRUSR, .IWUSR, .IRGRP, .IWGRP, .IROTH, .IWOTH})
	seed := fmt.tprintf("%s/seed", x.root)
	script := fmt.tprintf(`set -e; git init -q --bare -b main %s; git init -q -b main %s; cd %s; echo one > app.txt; git add app.txt; git -c user.name=T -c user.email=t@x commit -qm base; git push -q %s main; chown -R 1000:1000 %s`, x.origin, seed, seed, x.origin, x.origin)
	out, code := lx_run_as(0, 0, {"/bin/sh", "-c", script})
	if !testing.expectf(t, code == 0, "origin: %s", out) do return false
	git := bridge_runtime_find_on_path("git")
	h := new(Uid_Helper, runtime.heap_allocator())
	h.layout = l
	h.allowed_uid = REMOTE_BRIDGE_UID
	h.switch_uid = true
	h.git = strings.clone(git, runtime.heap_allocator())
	delete(git)
	if ok, why := uid_helper_init(h); !testing.expect(t, ok, why) do return false
	if !testing.expect(t, uid_helper_listen(h), "helper listens") do return false
	x.helper = h
	x.th = thread.create_and_start_with_poly_data(h, proc(h: ^Uid_Helper) {
		context.allocator = runtime.heap_allocator()
		uid_helper_accept_loop(h)
	})
	sync.atomic_store(&bridge_remote_active, true)
	bridge_remote_uid_set_for_test(l, true)
	remote_git_local_urls_ok = true // the origin is a local file:// repo, reached without a token (C12.3)
	return true
}

@(private = "file")
lx_close :: proc(x: ^LX) {
	lx_become_root()
	remote_git_local_urls_ok = false
	remote_git_forget()
	bridge_remote_uid_set_for_test({}, false)
	sync.atomic_store(&bridge_remote_active, false)
	if x.helper != nil {
		uid_helper_stop(x.helper)
		thread.join(x.th); thread.destroy(x.th)
		uid_helper_close(x.helper)
	}
	if x.root != "" do _ = os.remove_all(x.root)
}

@(private = "file")
lx_owner :: proc(path: string) -> (uid, gid: u32, mode: u32, ok: bool) {
	st: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK do return
	return u32(st.st_uid), u32(st.st_gid), u32(transmute(posix._mode_t)st.st_mode) & 0o7777, true
}

// ---- Tests ----------------------------------------------------------------------------------

@(test)
remote_uid_linux_agent_cannot_read_bridge_environ_keyring_wrap_key_blob_inputs_or_local_tokens :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	home := x.layout.bridge_home
	files := []string{
		".config/heimdall/config.toml",
		".config/heimdall/bridges/h/bridge-token.refresh",
		".config/heimdall/bridges/h/identity_key",
		".config/heimdall/bridges/h/remote_wrap_key",
		".local/share/heimdall/bridge/local-tokens.jsonl",
		".local/share/heimdall/bridge/provider_profiles.json",
	}
	// Written loosely (0644/0755), as a restore or an older bridge might leave them.
	for f in files {
		p := fmt.tprintf("%s/%s", home, f)
		_ = bridge_make_directory_all(remote_uid_parent(p))
		_ = os.write_entire_file(p, transmute([]byte)string("secret-hbt_token"))
		posix.chmod(strings.clone_to_cstring(p, context.temp_allocator), {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	}
	_, _ = lx_run_as(0, 0, {"/bin/sh", "-c", fmt.tprintf("chown -R 1000:1000 %s && chmod -R go+rX %s/.config %s/.local && chmod 0755 %s", home, home, home, home)})
	bridge_remote_uid_secure_files()
	for f in files {
		uid, _, mode, ok := lx_owner(fmt.tprintf("%s/%s", home, f))
		testing.expectf(t, ok && uid == 1000 && mode == 0o600, "%s is heimdall 0600 (got %o)", f, mode)
	}
	_, _, hmode, _ := lx_owner(home)
	testing.expectf(t, hmode == 0o700, "the bridge home is 0700 (got %o)", hmode)
	// A bridge process (uid 1000) holding a token in its environment.
	sleeper, scode := lx_run_as(1000, 1000, {"/bin/sh", "-c", "(env HEIMDALL_C34_SECRET=hbt_bridge_secret sleep 30) >/dev/null 2>&1 </dev/null & echo $!"})
	testing.expect_value(t, scode, 0)
	defer _, _ = lx_run_as(0, 0, {"/bin/kill", "-9", sleeper})
	time.sleep(200 * time.Millisecond)
	probe := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&probe, "cat /proc/%s/environ >/dev/null 2>&1 && echo READ:environ; ", sleeper)
	for f in files do fmt.sbprintf(&probe, "cat %s/%s >/dev/null 2>&1 && echo READ:%s; ", home, f, f)
	fmt.sbprintf(&probe, "ls %s >/dev/null 2>&1 && echo LIST:home; echo done", home)
	out, _ := lx_run_as(1001, 1001, {"/bin/sh", "-c", strings.to_string(probe)})
	testing.expectf(t, strings.trim_space(out) == "done", "box read nothing of the bridge's: %q", out)
	// The same probe as the bridge's own uid reads its environ (the probe is sound).
	own, _ := lx_run_as(1000, 1000, {"/bin/sh", "-c", fmt.tprintf("cat /proc/%s/environ | tr '\\0' '\\n' | grep -c hbt_bridge_secret", sleeper)})
	testing.expect_value(t, own, "1")
	// The keyring: the kernel's user keyring is per uid. Checked where keyctl exists.
	if _, kc := lx_run_as(0, 0, {"/bin/sh", "-c", "command -v keyctl"}); kc == 0 {
		id, ac := lx_run_as(1000, 1000, {"/bin/sh", "-c", "keyctl add user c34 hbt_keyring_secret @u"})
		if ac == 0 {
			got, _ := lx_run_as(1001, 1001, {"/bin/sh", "-c", fmt.tprintf("keyctl print %s 2>/dev/null; keyctl search @u user c34 2>/dev/null; true", id)})
			testing.expectf(t, !strings.contains(got, "hbt_keyring_secret"), "box cannot read the bridge's keyring: %q", got)
		} else {
			fmt.println("NOTE: keyctl add refused in this container (", id, "): keyring probe not run")
		}
	} else {
		fmt.println("NOTE: keyctl not installed: keyring probe not run (the kernel user keyring is per uid)")
	}
}

@(test)
remote_uid_linux_helper_refuses_any_caller_but_uid_1000_and_any_target_but_box :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	target := fmt.tprintf("%s/made", x.layout.box_home)
	// Root is not the bridge: refused.
	resp, ok := bridge_uid_helper_call({op = "mkdir", as = "box", path = target})
	testing.expect(t, ok && resp.error == "caller_refused", resp.error)
	// Box cannot even reach the socket (root:heimdall 0750).
	if testing.expect(t, lx_become(1001, 1001)) {
		_, reach := bridge_uid_helper_call({op = "mkdir", as = "box", path = target})
		testing.expect(t, !reach, "box cannot connect")
		lx_become_root()
	}
	// With the directory opened up, the peer check alone refuses box and others.
	helper_dir := strings.clone_to_cstring(remote_uid_parent(x.layout.helper_socket), context.temp_allocator)
	posix.chmod(helper_dir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
	posix.chmod(strings.clone_to_cstring(x.layout.helper_socket, context.temp_allocator), {.IRUSR, .IWUSR, .IRGRP, .IWGRP, .IROTH, .IWOTH})
	for caller in ([]u32{1001, 1002, 65534}) {
		if !testing.expect(t, lx_become(caller, caller)) do continue
		r, rok := bridge_uid_helper_call({op = "mkdir", as = "box", path = target})
		lx_become_root()
		testing.expectf(t, rok && r.error == "caller_refused", "uid %d: %v %s", caller, rok, r.error)
	}
	posix.chmod(helper_dir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP})
	testing.expect(t, !os.exists(target), "nothing ran for a refused caller")
	// The bridge (1000): only box as the target; the command runs as box.
	if !testing.expect(t, lx_become(1000, 1000)) do return
	for as in ([]string{"root", "heimdall", "1000", ""}) {
		r, _ := bridge_uid_helper_call({op = "mkdir", as = as, path = target})
		testing.expectf(t, r.error == "target_not_box", "as %q: %s", as, r.error)
	}
	r, _ := bridge_uid_helper_call({op = "mkdir", as = "box", path = target})
	testing.expect(t, r.ok, r.error)
	lx_become_root()
	uid, _, _, sok := lx_owner(target)
	testing.expect(t, sok && uid == 1001, "made by box")
}

@(test)
remote_uid_linux_box_cannot_replace_an_outbound_bundle_after_the_hand_off :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	repo := fmt.tprintf("%s/r", x.layout.box_home)
	out, code := lx_run_as(1001, 1001, {"/bin/sh", "-c", fmt.tprintf("set -e; git clone -q %s %s; cd %s; echo b > b; git add b; git -c user.name=B -c user.email=b@x commit -qm b; git rev-parse HEAD", x.url, repo, repo)}, x.layout.box_home)
	if !testing.expectf(t, code == 0, "box repo: %s", out) do return
	head := out[len(out) - 40:]
	if !testing.expect(t, lx_become(1000, 1000)) do return
	resp, ok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	lx_become_root()
	if !testing.expect(t, ok && resp.ok && resp.path != "", resp.error) do return
	uid, gid, mode, _ := lx_owner(resp.path)
	testing.expectf(t, uid == 0 && gid == 1000 && mode == 0o640, "root:heimdall 0640 (got %d:%d %o)", uid, gid, mode)
	before, _ := lx_run_as(0, 0, {"/bin/sh", "-c", fmt.tprintf("sha256sum %s", resp.path)})
	attack := fmt.tprintf(`P=%s; D=%s; echo evil > /tmp/evil-$$;
		(echo x > "$P") 2>/dev/null && echo WROTE;
		rm -f "$P" 2>/dev/null && echo REMOVED;
		mv /tmp/evil-$$ "$P" 2>/dev/null && echo REPLACED;
		ln -sf /tmp/evil-$$ "$D/x.bundle" 2>/dev/null && echo LINKED;
		chmod 666 "$P" 2>/dev/null && echo CHMOD; echo done`, resp.path, x.layout.handoff)
	got, _ := lx_run_as(1001, 1001, {"/bin/sh", "-c", attack})
	testing.expectf(t, strings.trim_space(got) == "done", "box could not touch the hand-off: %q", got)
	after, _ := lx_run_as(0, 0, {"/bin/sh", "-c", fmt.tprintf("sha256sum %s", resp.path)})
	testing.expect(t, os.exists(resp.path), "still there")
	testing.expect_value(t, after, before)
	// The bridge takes it into its mirror and gets exactly the commit box reported.
	mirror := fmt.tprintf("%s/mirrors/m.git", x.layout.bridge_home)
	mout, mcode := lx_run_as(1000, 1000, {"/bin/sh", "-c", fmt.tprintf("set -e; git clone -q --bare %s %s; git -C %s fetch -q %s 'refs/heimdall/outbound/*:refs/in/*'; git -C %s for-each-ref --format='%%(objectname)' refs/in", x.url, mirror, mirror, resp.path, mirror)})
	testing.expectf(t, mcode == 0 && mout == head, "the mirror holds %s: %q", head, mout)
}

@(test)
remote_uid_linux_quiesce_as_box_stops_every_box_process_and_nothing_else :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	bg :: proc(uid: u32, script: string) -> string {
		out, _ := lx_run_as(uid, uid, {"/bin/sh", "-c", fmt.tprintf("(%s) >/dev/null 2>&1 </dev/null & echo $!", script)})
		return out
	}
	polite, stubborn := bg(1001, "exec sleep 60"), bg(1001, "trap '' TERM; while :; do sleep 1; done")
	bridge_proc, root_proc := bg(1000, "exec sleep 60"), bg(0, "exec sleep 60")
	defer _, _ = lx_run_as(0, 0, {"/bin/kill", "-9", bridge_proc, root_proc})
	time.sleep(200 * time.Millisecond)
	alive :: proc(pid: string) -> bool {
		_, code := lx_run_as(0, 0, {"/bin/sh", "-c", fmt.tprintf("kill -0 %s", pid)})
		return code == 0
	}
	if !testing.expect(t, alive(polite) && alive(stubborn) && alive(bridge_proc) && alive(root_proc), "all started") do return
	if !testing.expect(t, lx_become(1000, 1000)) do return
	started := time.tick_now()
	// No pids at all: the helper's box child sweeps every process box owns.
	_, survivors, ok := bridge_remote_uid_quiesce(nil, REMOTE_DRAIN_AGENT_GRACE_MS)
	elapsed := time.tick_since(started)
	lx_become_root()
	testing.expect(t, ok, "the helper quiesced")
	testing.expect_value(t, survivors, 0)
	if survivors != 0 {
		ps, _ := lx_run_as(0, 0, {"/bin/sh", "-c", "ps -o pid,ppid,user,stat,args"})
		fmt.println("processes after quiesce:\n", ps)
	}
	testing.expectf(t, elapsed < 6500 * time.Millisecond, "within the 5 s grace and the SIGKILL (took %v)", elapsed)
	testing.expect(t, !alive(polite) && !alive(stubborn), "box's processes are gone")
	testing.expect(t, alive(bridge_proc) && alive(root_proc), "the bridge's and root's are untouched")
}

@(test)
remote_uid_linux_agents_read_and_write_their_worktrees_and_planted_config_never_runs_as_the_bridge :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	spec := Delivery_Repo_Spec{repo_id = "repo_lx34", name = "o/app", vcs = "git", remote_url = libvcs.normalize_repo_url(x.url), clone_url = x.url, dest = "main", branch = "heimdall/task_lx"}
	if !testing.expect(t, lx_become(1000, 1000)) do return
	g := delivery_git()
	home := delivery_home()
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_lx")
	_, ok, detail := delivery_ensure_worktree(g, home, spec, "task_lx", clone, workdir)
	// The bridge reads box's worktree but cannot write it.
	readable := os.exists(fmt.tprintf("%s/app.txt", workdir))
	write_err := os.write_entire_file(fmt.tprintf("%s/bridge-wrote.txt", workdir), transmute([]byte)string("x"))
	lx_become_root()
	if !testing.expectf(t, ok, "worktree: %s", detail) do return
	testing.expect(t, readable, "the bridge can read box's worktree")
	testing.expect(t, write_err != nil, "the bridge cannot write box's worktree")
	for p in ([]string{clone, workdir, fmt.tprintf("%s/app.txt", workdir)}) {
		uid, _, _, _ := lx_owner(p)
		testing.expectf(t, uid == 1001, "%s is box's (uid %d)", p, uid)
	}
	mirror_uid, _, _, _ := lx_owner(fmt.tprintf("%s/mirrors/repo_lx34.git", x.layout.bridge_home))
	testing.expect_value(t, mirror_uid, u32(1000))
	// The agent (box) reads and writes its worktree, commits, and plants config.
	script := fmt.tprintf("%s/planted.sh", x.root)
	_ = os.write_entire_file(script, transmute([]byte)fmt.tprintf("#!/bin/sh\necho \"$1 uid=$(id -u)\" >> %s\ncat\n", x.marker))
	posix.chmod(strings.clone_to_cstring(script, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
	agent := fmt.tprintf(`set -e; cd %s; cat app.txt >/dev/null; echo feature > feature.txt; git add feature.txt; git -c user.name=A -c user.email=a@x commit -qm feature;
		git config core.fsmonitor "%s fsmonitor"; git config filter.evil.clean "%s clean"; 
		git config core.sshCommand "%s ssh"; git config credential.helper "!%s credential"; echo '* filter=evil' > .gitattributes;
		echo wip > wip.txt; : > %s; echo ok`, workdir, script, script, script, script, x.marker)
	aout, acode := lx_run_as(1001, 1001, {"/bin/sh", "-c", agent}, workdir)
	if !testing.expectf(t, acode == 0, "agent: %s", aout) do return
	// The bridge fetches (refresh), WIP-commits, merges and pushes.
	if !testing.expect(t, lx_become(1000, 1000)) do return
	q := Delivery_Query{op = "refresh", repo_id = spec.repo_id, task_id = "task_lx", remote_url = spec.remote_url, clone_url = spec.clone_url, dest = "main", branch = spec.branch}
	_, perr := delivery_query_run(g, home, "delivery_probe", q)
	r := delivery_merge(g, home, spec, "task_lx", clone, workdir)
	lx_become_root()
	testing.expect_value(t, perr, "")
	if !testing.expectf(t, r.ok, "merge: %s", r.detail) do return
	files, _ := lx_run_as(0, 0, {"/bin/sh", "-c", fmt.tprintf("git -c safe.directory='*' -C %s ls-tree --name-only main", x.origin)})
	testing.expect(t, strings.contains(files, "feature.txt") && strings.contains(files, "wip.txt"), files)
	marker, _ := os.read_entire_file(x.marker, context.temp_allocator)
	testing.expectf(t, strings.contains(string(marker), "clean uid=1001"), "the planted filter ran as box: %q", string(marker))
	testing.expectf(t, !strings.contains(string(marker), "uid=1000") && !strings.contains(string(marker), "uid=0"), "never as the bridge or root: %q", string(marker))
}

@(test)
remote_uid_linux_agent_reaches_the_bridge_socket_as_box :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	sock := fmt.tprintf("%s/bridge.sock", x.layout.agents_dir)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	started := bridge_local_endpoint_start_unix(Bridge_Local_Endpoint_Config{unix_socket_path = sock})
	lx_become_root()
	if !testing.expect(t, started, "the bridge's agent socket listens") do return
	uid, gid, mode, _ := lx_owner(sock)
	testing.expectf(t, uid == 1000 && gid == 1001 && mode & 0o777 == 0o660, "heimdall:box 0660 (got %d:%d %o)", uid, gid, mode)
	// ham-ctl's transport as box: connect, send one request line, get the bridge's answer.
	probe := fmt.tprintf(`exec 3<>/dev/null; command -v nc >/dev/null && printf '{"type":"ctl_ping"}\n' | timeout 5 nc -U -w 2 %s && exit 0; exit 3`, sock)
	out, code := lx_run_as(1001, 1001, {"/bin/sh", "-c", probe})
	if code == 3 {
		fmt.println("NOTE: no nc -U in the image: checking the connect itself")
	} else {
		testing.expectf(t, code == 0 && strings.trim_space(out) != "", "box got the bridge's answer: %d %q", code, out)
	}
	// Box connects (what ham-ctl does) and the bridge can identify the box process: its
	// /proc stat is readable across uids, so the process-tree identity still works.
	child, _ := lx_run_as(1001, 1001, {"/bin/sh", "-c", "(exec sleep 20) >/dev/null 2>&1 </dev/null & echo $!"})
	defer _, _ = lx_run_as(0, 0, {"/bin/kill", "-9", child})
	pid, _ := remote_uid_parse_int(child)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	proc_info, read_ok := caller_process_os_read(i32(pid))
	lx_become_root()
	testing.expect(t, read_ok && proc_info.pid == i32(pid), "the bridge reads box's process identity")
	// And a uid that is neither box nor the bridge cannot connect.
	_, other := lx_run_as(1002, 1002, {"/bin/sh", "-c", fmt.tprintf("command -v nc >/dev/null || exit 3; printf x | timeout 3 nc -U -w 1 %s", sock)})
	testing.expect(t, other != 0, "another uid cannot connect")
}

@(test)
remote_uid_linux_remote_entry_runs_the_bridge_as_heimdall_with_the_boot_values_on_fd_3 :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	dir, _ := os.make_directory_temp("/tmp", "hx-entry-*", context.temp_allocator)
	defer os.remove_all(dir)
	posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH})
	out := fmt.tprintf("%s/out", dir)
	l := remote_uid_layout_default()
	env := remote_entry_uid_child_env({"PATH=/usr/bin:/bin", "HOME=/root"}, l, context.temp_allocator)
	script := fmt.tprintf(`echo "$(id -u):$(id -g):$(id -G):$HOME:$%s" > %s; cat <&3 >> %s`, REMOTE_UID_HELPER_ENV, out, out)
	pid, err := remote_entry_spawn("/bin/sh", {"/bin/sh", "-c", script}, env, transmute([]byte)string("HEIMDALL_STATE_TOKEN=st\n"), Remote_Entry_Drop{on = true, uid = l.bridge_uid, gid = l.bridge_gid})
	if !testing.expect(t, err == "", err) do return
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "the bridge child ran")
	data, _ := os.read_entire_file(out, context.temp_allocator)
	testing.expectf(t, string(data) == fmt.tprintf("1000:1000:1000:/home/heimdall:%s\nHEIMDALL_STATE_TOKEN=st\n", l.helper_socket), "runs as heimdall only (no root group), HOME and the helper socket set, values on fd 3: %q", string(data))
}

// ---- Review round 1 (C3.4) ---------------------------------------------------------------

@(private = "file")
LX_Op :: struct {
	op, cwd: string,
	argv:    []string,
}

@(private = "file")
lx_rec_mu: sync.Mutex
@(private = "file")
lx_helper_ops_rec: [dynamic]LX_Op
@(private = "file")
lx_bridge_git_rec: [dynamic]LX_Op

@(private = "file")
lx_clone_op :: proc(op, cwd: string, argv: []string) -> LX_Op {
	a := make([]string, len(argv), runtime.heap_allocator())
	for s, i in argv do a[i] = strings.clone(s, runtime.heap_allocator())
	return LX_Op{op = strings.clone(op, runtime.heap_allocator()), cwd = strings.clone(cwd, runtime.heap_allocator()), argv = a}
}

@(private = "file")
lx_record_helper :: proc(op: string, uid: u32, cwd: string, argv: []string) {
	sync.mutex_lock(&lx_rec_mu); defer sync.mutex_unlock(&lx_rec_mu)
	append(&lx_helper_ops_rec, lx_clone_op(op, cwd, argv))
}

@(private = "file")
lx_record_bridge :: proc(dir: string, args: []string) {
	sync.mutex_lock(&lx_rec_mu); defer sync.mutex_unlock(&lx_rec_mu)
	append(&lx_bridge_git_rec, lx_clone_op("git", dir, args))
}

@(private = "file")
lx_record_start :: proc(x: ^LX) {
	sync.mutex_lock(&lx_rec_mu)
	lx_helper_ops_rec = make([dynamic]LX_Op, runtime.heap_allocator())
	lx_bridge_git_rec = make([dynamic]LX_Op, runtime.heap_allocator())
	sync.mutex_unlock(&lx_rec_mu)
	x.helper.record = lx_record_helper
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	remote_git_bridge_exec_hook = lx_record_bridge
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
}

@(private = "file")
lx_record_stop :: proc() {
	sync.mutex_lock(&remote_git_bridge_exec_hook_mu)
	remote_git_bridge_exec_hook = nil
	sync.mutex_unlock(&remote_git_bridge_exec_hook_mu)
}

@(private = "file")
lx_helper_ops :: proc() -> []LX_Op {
	sync.mutex_lock(&lx_rec_mu); defer sync.mutex_unlock(&lx_rec_mu)
	return lx_helper_ops_rec[:]
}

@(private = "file")
lx_bridge_gits :: proc() -> []LX_Op {
	sync.mutex_lock(&lx_rec_mu); defer sync.mutex_unlock(&lx_rec_mu)
	return lx_bridge_git_rec[:]
}

// The blocker: box points its worktree's .git (gitdir:) at a repository of its own
// outside its home whose heimdall-dest/-base/-task are symlinks to the bridge's files.
// Lease submit's base lookup and the marker writes run as the bridge (heimdall); no
// bridge file's content may reach a command box runs, and nothing is written through
// box's links.
@(test)
remote_uid_linux_a_git_dir_box_redirects_never_leaks_or_writes_a_bridge_file :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	lx_record_start(&x)
	defer lx_record_stop()
	SECRET :: "hbt_lx_marker_secret_canary"
	spec := Delivery_Repo_Spec{repo_id = "repo_lxm", name = "o/app", vcs = "git", remote_url = libvcs.normalize_repo_url(x.url), clone_url = x.url, dest = "main", branch = "heimdall/task_lxm"}
	secret := fmt.tprintf("%s/.config/heimdall/bridges/h/bridge-token.refresh", x.layout.bridge_home)
	victim := fmt.tprintf("%s/.local/share/heimdall/bridge/local-tokens.jsonl", x.layout.bridge_home)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	g := delivery_git()
	home := delivery_home()
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_lxm")
	base, ok, detail := delivery_ensure_worktree(g, home, spec, "task_lxm", clone, workdir)
	_ = bridge_make_directory_all(remote_uid_parent(secret), {.Read_User, .Write_User, .Execute_User})
	_ = bridge_make_directory_all(remote_uid_parent(victim), {.Read_User, .Write_User, .Execute_User})
	serr := os.write_entire_file(secret, transmute([]byte)string(SECRET))
	verr := os.write_entire_file(victim, transmute([]byte)string("victim\n"))
	lx_become_root()
	if !testing.expectf(t, ok, "worktree: %s", detail) do return
	if !testing.expect(t, serr == nil && verr == nil, "the bridge's files") do return
	evil := fmt.tprintf("/tmp/hx-evil-%d", os.get_pid())
	defer os.remove_all(evil)
	script := fmt.tprintf(`set -e; E=%s; git init -q -b main $E; cd $E; echo e > e; git add e; git -c user.name=B -c user.email=b@x commit -qm e;
		ln -s %s .git/heimdall-dest; ln -s %s .git/heimdall-base; ln -s %s .git/heimdall-task;
		printf 'gitdir: %%s/.git\n' "$E" > %s/.git; git -C %s rev-parse --absolute-git-dir`, evil, secret, secret, victim, workdir, workdir)
	out, code := lx_run_as(1001, 1001, {"/bin/sh", "-c", script}, x.layout.box_home)
	if !testing.expectf(t, code == 0 && strings.has_suffix(out, fmt.tprintf("%s/.git", evil)), "box redirected its .git: %d %q", code, out) do return

	before := len(lx_helper_ops())
	if !testing.expect(t, lx_become(1000, 1000)) do return
	got := delivery_worktree_base(g, workdir) // what lease submit runs
	delivery_mark_task(g, workdir, "task_lxm")
	delivery_mark_dest(g, workdir, "main")
	delivery_mark_base(g, workdir, base)
	lx_become_root()
	ops := lx_helper_ops()
	for r in ops[before:] {
		joined := strings.join(r.argv, " ", context.temp_allocator)
		testing.expectf(t, !strings.contains(joined, SECRET), "a bridge secret reached a command box ran: %s", joined)
	}
	testing.expectf(t, got == "" || wd_sha(got), "a commit or nothing: %q", got)
	sdata, _ := os.read_entire_file(secret, context.temp_allocator)
	vdata, _ := os.read_entire_file(victim, context.temp_allocator)
	testing.expect_value(t, string(sdata), SECRET)
	testing.expect_value(t, string(vdata), "victim\n")
	for name in ([]string{"heimdall-dest", "heimdall-base", "heimdall-task"}) {
		fi, lerr := os.lstat(fmt.tprintf("%s/.git/%s", evil, name), context.temp_allocator)
		testing.expectf(t, lerr == nil && fi.type == .Symlink, "box's %s is untouched", name)
	}
	// The bridge's markers are in its own home, owned by it.
	path, pok := delivery_marker_path(g, workdir, "heimdall-dest")
	testing.expectf(t, pok && strings.has_prefix(path, fmt.tprintf("%s/.heimdall/worktree-marks/", x.layout.bridge_home)), "the bridge's own marker: %s", path)
	muid, _, mmode, _ := lx_owner(path)
	testing.expectf(t, muid == 1000 && mmode & 0o077 == 0, "heimdall's, private (%d %o)", muid, mmode)
}

@(private = "file")
lx_sink_mu: sync.Mutex
@(private = "file")
lx_sink_checked: bool
@(private = "file")
lx_sink_problem: string
@(private = "file")
lx_sink_handoff: string

// lx_sink_probe runs in the helper with the pid of box's `git bundle create` before the
// helper reads its pipe (a large bundle keeps git and its pack-objects child blocked on
// that pipe meanwhile): once both are box's git, every descriptor they hold is read
// from /proc. The probe reads as box (this helper thread only, for the moment): the
// container's root has no CAP_SYS_PTRACE, so only the same uid may read another
// process's fd and exe links.
@(private = "file")
lx_sink_probe :: proc(pid: posix.pid_t) {
	if !lx_become(1001, 1001) do return
	defer lx_become_root()
	is_box_git :: proc(pid: int) -> bool {
		status, err := os.read_entire_file(fmt.tprintf("/proc/%d/status", pid), context.temp_allocator)
		if err != nil do return false
		text := string(status)
		buf: [1024]u8
		n := posix.readlink(strings.clone_to_cstring(fmt.tprintf("/proc/%d/exe", pid), context.temp_allocator), &buf[0], len(buf))
		return n > 0 && strings.has_suffix(string(buf[:n]), "/git") && strings.contains(text, "\nUid:\t1001\t1001") && !strings.contains(text, "State:\tZ")
	}
	children :: proc(parent: int) -> [dynamic]int {
		out := make([dynamic]int, context.temp_allocator)
		entries, _ := os.read_all_directory_by_path("/proc", context.temp_allocator)
		for e in entries {
			p, ok := strconv.parse_int(e.name)
			if !ok do continue
			stat, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", p), context.temp_allocator)
			if err != nil do continue
			text := string(stat)
			close := strings.last_index_byte(text, ')')
			if close < 0 do continue
			fields := strings.fields(text[close + 1:], context.temp_allocator)
			if len(fields) > 1 {
				if pp, pok := strconv.parse_int(fields[1]); pok && pp == parent do append(&out, p)
			}
		}
		return out
	}
	sync.mutex_lock(&lx_sink_mu)
	handoff := lx_sink_handoff
	sync.mutex_unlock(&lx_sink_mu)
	started := time.tick_now()
	for time.duration_seconds(time.tick_since(started)) < 5 {
		kids := children(int(pid))
		if !is_box_git(int(pid)) || len(kids) == 0 || !is_box_git(kids[0]) {
			time.sleep(2 * time.Millisecond)
			continue
		}
		problem := ""
		pipes, inspected := 0, 0
		procs_seen := make([dynamic]int, context.temp_allocator)
		append(&procs_seen, int(pid))
		append(&procs_seen, ..kids[:])
		for p in procs_seen {
			entries, derr := os.read_all_directory_by_path(fmt.tprintf("/proc/%d/fd", p), context.temp_allocator)
			if derr != nil do continue
			inspected += 1
			for e in entries {
				buf: [1024]u8
				m := posix.readlink(strings.clone_to_cstring(e.fullpath, context.temp_allocator), &buf[0], len(buf))
				target := string(buf[:m]) if m > 0 else ""
				if strings.contains(target, handoff) do problem = fmt.tprintf("pid %d fd %s -> %s", p, e.name, target)
				if strings.has_prefix(target, "pipe:") do pipes += 1
			}
		}
		sync.mutex_lock(&lx_sink_mu)
		lx_sink_checked = inspected == len(procs_seen) && pipes > 0
		lx_sink_problem = strings.clone(problem, runtime.heap_allocator())
		sync.mutex_unlock(&lx_sink_mu)
		return
	}
}

@(test)
remote_uid_linux_box_never_holds_the_hand_off_descriptor :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	repo := fmt.tprintf("%s/r", x.layout.box_home)
	out, code := lx_run_as(1001, 1001, {"/bin/sh", "-c", fmt.tprintf("set -e; git clone -q %s %s; cd %s; head -c 1048576 /dev/urandom > big; git add big; git -c user.name=B -c user.email=b@x commit -qm big; git rev-parse HEAD", x.url, repo, repo)}, x.layout.box_home)
	if !testing.expectf(t, code == 0, "box repo: %s", out) do return
	head := out[len(out) - 40:]
	sync.mutex_lock(&lx_sink_mu)
	lx_sink_checked, lx_sink_problem, lx_sink_handoff = false, "", strings.clone(x.helper.handoff, runtime.heap_allocator())
	sync.mutex_unlock(&lx_sink_mu)
	x.helper.sink_started = lx_sink_probe
	if !testing.expect(t, lx_become(1000, 1000)) do return
	resp, ok := bridge_uid_helper_call({op = "bundle_out", as = "box", cwd = repo, rev = head})
	lx_become_root()
	x.helper.sink_started = nil
	if !testing.expect(t, ok && resp.ok && resp.path != "", resp.error) do return
	sync.mutex_lock(&lx_sink_mu)
	checked, problem := lx_sink_checked, lx_sink_problem
	sync.mutex_unlock(&lx_sink_mu)
	testing.expect(t, checked, "box's git and its pack-objects were inspected while they wrote the bundle (into a pipe)")
	testing.expectf(t, problem == "", "box held a descriptor in the hand-off dir: %s", problem)
	uid, gid, mode, _ := lx_owner(resp.path)
	testing.expectf(t, uid == 0 && gid == 1000 && mode == 0o640, "root:heimdall 0640 (got %d:%d %o)", uid, gid, mode)
	fi, _ := os.lstat(resp.path, context.temp_allocator)
	testing.expectf(t, fi.size > 1024 * 1024, "the whole bundle went through the pipe (%d bytes)", fi.size)
}

// ---- A stubbed hub ------------------------------------------------------------------------

@(private = "file")
LX_Hub :: struct {
	listener: net.TCP_Socket,
	port:     int,
	mu:       sync.Mutex,
	seen:     [dynamic]string, // "<path>\n<body>"
	th:       ^thread.Thread,
	stop:     bool,
}

@(private = "file")
lx_hub_start :: proc(s: ^LX_Hub) -> bool {
	l, err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if err != nil do return false
	s.listener = l
	ep, _ := net.bound_endpoint(l)
	s.port = ep.port
	s.seen = make([dynamic]string, runtime.heap_allocator())
	s.th = thread.create_and_start_with_poly_data(s, proc(s: ^LX_Hub) {
		context.allocator = runtime.heap_allocator()
		for {
			client, _, aerr := net.accept_tcp(s.listener)
			if aerr != nil do return
			if sync.atomic_load(&s.stop) {net.close(client); return}
			lx_hub_serve(s, client)
			free_all(context.temp_allocator)
		}
	})
	return true
}

@(private = "file")
lx_hub_serve :: proc(s: ^LX_Hub, client: net.TCP_Socket) {
	defer net.close(client)
	buf := make([dynamic]u8, 0, 4096, context.temp_allocator)
	chunk: [8192]u8
	header_end := -1
	for header_end < 0 {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n == 0 do return
		append(&buf, ..chunk[:n])
		header_end = strings.index(string(buf[:]), "\r\n\r\n")
	}
	head := string(buf[:header_end])
	lines := strings.split(head, "\r\n", context.temp_allocator)
	parts := strings.split(lines[0], " ", context.temp_allocator)
	path := parts[1] if len(parts) > 1 else ""
	length := 0
	for line in lines[1:] {
		colon := strings.index_byte(line, ':')
		if colon < 0 do continue
		if strings.to_lower(line[:colon], context.temp_allocator) == "content-length" do length, _ = strconv.parse_int(strings.trim_space(line[colon + 1:]))
	}
	for len(buf) - (header_end + 4) < length {
		n, err := net.recv_tcp(client, chunk[:])
		if err != nil || n == 0 do break
		append(&buf, ..chunk[:n])
	}
	body := string(buf[header_end + 4:])
	sync.mutex_lock(&s.mu)
	append(&s.seen, strings.concatenate({path, "\n", body}, runtime.heap_allocator()))
	sync.mutex_unlock(&s.mu)
	reply := `{"data":{"accepted":true}}`
	if strings.contains(path, "/lease/next") do reply = `{"data":{"lease":null}}`
	resp := fmt.tprintf("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n", len(reply))
	_, _ = net.send_tcp(client, transmute([]byte)resp)
	_, _ = net.send_tcp(client, transmute([]byte)reply)
}

@(private = "file")
lx_hub_stop :: proc(s: ^LX_Hub) {
	sync.atomic_store(&s.stop, true)
	if conn, err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = s.port}); err == nil do net.close(conn)
	thread.join(s.th)
	thread.destroy(s.th)
	net.close(s.listener)
}

@(private = "file")
lx_hub_seen :: proc(s: ^LX_Hub, path_part: string) -> string {
	sync.mutex_lock(&s.mu); defer sync.mutex_unlock(&s.mu)
	for r in s.seen do if strings.contains(r[:strings.index_byte(r, '\n')], path_part) do return r
	return ""
}

// lx_box_agent_run: an agent process, as box, that the bridge knows as the launch root of
// (inst, launch key): it is forked, drops to box, waits until the test registered its pid
// (caller_registry_put, what a PTY spawn records), then execs argv.
@(private = "file")
lx_box_agent_run :: proc(x: ^LX, inst, launch_key: string, argv: []string, cwd: string) -> (output: string, exit: int, registered: bool) {
	exe := strings.clone_to_cstring(argv[0], context.temp_allocator)
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	cenv := []cstring{"PATH=/usr/local/bin:/usr/bin:/bin", strings.clone_to_cstring(fmt.tprintf("HOME=%s", x.layout.box_home), context.temp_allocator), "LC_ALL=C", nil}
	ccwd := strings.clone_to_cstring(cwd, context.temp_allocator)
	groups := [1]posix.gid_t{posix.gid_t(REMOTE_BOX_UID)}
	gate, outp: [2]posix.FD
	if posix.pipe(&gate) != .OK || posix.pipe(&outp) != .OK do return "", -1, false
	pid := posix.fork()
	if pid == 0 {
		posix.dup2(gate[0], 0)
		posix.dup2(outp[1], 1)
		posix.dup2(outp[1], 2)
		for fd in 3 ..< 4096 do posix.close(posix.FD(fd))
		if uid_helper_setgroups(1, &groups[0]) != 0 || posix.setgid(posix.gid_t(REMOTE_BOX_UID)) != .OK || posix.setuid(posix.uid_t(REMOTE_BOX_UID)) != .OK do posix._exit(126)
		if posix.chdir(ccwd) != .OK do posix._exit(126)
		b: [1]u8
		for posix.read(0, &b[0], 1) < 0 {}
		posix.execve(exe, raw_data(cargv), raw_data(cenv))
		posix._exit(127)
	}
	posix.close(gate[0])
	posix.close(outp[1])
	registered = pid > 0 && caller_registry_put(inst, launch_key, i32(pid))
	posix.write(gate[1], raw_data(string("g")), 1)
	posix.close(gate[1])
	out, _ := uid_helper_read_all(outp[0], 4 * 1024 * 1024)
	posix.close(outp[0])
	status: c.int
	for posix.waitpid(pid, &status, {}) < 0 && posix.errno() == .EINTR {}
	return strings.trim_space(string(out)), int(posix.WEXITSTATUS(status)) if posix.WIFEXITED(status) else -1, registered
}

// What ham-ctl does on the wire (one JSONL request on bridge.sock, the endpoint taken
// from the shim's environment); python3 stands in for the ham-ctl binary.
@(private = "file")
LX_FAKE_HAM_CTL :: `#!/usr/bin/python3
import json, os, socket, sys
ep = os.environ.get("HEIMDALL_BRIDGE_ENDPOINT", "")
if not ep.startswith("unix:"):
    print("no unix endpoint: " + ep)
    sys.exit(3)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(ep[len("unix:"):])
req = {"v": 1, "id": "r1", "method": "agent." + sys.argv[1] + "." + sys.argv[2], "params": json.loads(sys.argv[3])}
s.sendall((json.dumps(req) + "\n").encode())
buf = b""
while not buf.endswith(b"\n"):
    c = s.recv(65536)
    if not c:
        break
    buf += c
sys.stdout.write(buf.decode())
`

// Plan 3.4: "an agent can still run ham-ctl (lease next, submit) as box". The agent's
// process (uid 1001, the bridge's launch root) runs the ham-ctl shim from its run dir in
// /run/heimdall/agents (the endpoint and instance id come from there; on Linux the
// bridge identifies the caller by its process, so no token is exported), reaches
// bridge.sock (0660), and the bridge enriches lease next and submit with git run as box
// through the helper and relays both to the (stubbed) hub.
@(test)
remote_uid_linux_an_agent_can_still_run_ham_ctl_lease_next_and_submit_as_box :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	lx_record_start(&x)
	defer lx_record_stop()
	// The bridge's umask in remote mode (bridge_remote_uid_start).
	old_mask := posix.umask(posix.mode_t{.IWGRP, .IROTH, .IWOTH, .IXOTH})
	defer posix.umask(old_mask)
	hub: LX_Hub
	if !testing.expect(t, lx_hub_start(&hub), "the stub hub listens") do return
	defer lx_hub_stop(&hub)
	inst, launch_key := "inst_lxctl", "h_lxctl"
	old_records := bridge_local_token_records
	old_url, old_token, old_run := bridge_config.daemon_url, bridge_config.bridge_token, bridge_config.local_endpoint_run_dir
	old_up := sync.atomic_load(&bridge_hub_runtime_up)
	old_ctl := os.get_env("HEIMDALL_HAM_CTL_BIN", runtime.heap_allocator())
	defer {
		bridge_local_token_records = old_records
		bridge_config.daemon_url, bridge_config.bridge_token, bridge_config.local_endpoint_run_dir = old_url, old_token, old_run
		sync.atomic_store(&bridge_hub_runtime_up, old_up)
		caller_registry_reset()
		bridge_runtime_remove_launch(inst)
		if old_ctl != "" do os.set_env("HEIMDALL_HAM_CTL_BIN", old_ctl)
		else do os.unset_env("HEIMDALL_HAM_CTL_BIN")
	}
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, runtime.heap_allocator())
	append(&bridge_local_token_records, Bridge_Local_Agent_Token_Record{agent_instance_id = inst, token_hash = launch_key, instance_token = "itok_lxctl", role = .Agent})
	bridge_config.daemon_url = fmt.aprintf("http://127.0.0.1:%d", hub.port, allocator = runtime.heap_allocator())
	bridge_config.bridge_token = "test-only"
	bridge_config.local_endpoint_run_dir = x.layout.agents_dir
	sync.atomic_store(&bridge_hub_runtime_up, true)
	ctl := fmt.tprintf("%s/ham-ctl-fake", x.root)
	_ = os.write_entire_file(ctl, transmute([]byte)string(LX_FAKE_HAM_CTL))
	posix.chmod(strings.clone_to_cstring(ctl, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
	os.set_env("HEIMDALL_HAM_CTL_BIN", ctl)

	spec := Delivery_Repo_Spec{repo_id = "repo_lxctl", name = "o/app", vcs = "git", remote_url = libvcs.normalize_repo_url(x.url), clone_url = x.url, dest = "main", branch = "heimdall/task_lxctl"}
	run_dir := bridge_runtime_default_run_dir(inst)
	sock := fmt.tprintf("%s/bridge.sock", x.layout.agents_dir)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	g := delivery_git()
	home := delivery_home()
	clone := delivery_managed_clone_path(home, spec.repo_id)
	workdir := delivery_worktree_path(home, spec, "task_lxctl")
	_, wok, wdetail := delivery_ensure_worktree(g, home, spec, "task_lxctl", clone, workdir)
	listening := bridge_local_endpoint_start_unix(Bridge_Local_Endpoint_Config{unix_socket_path = sock})
	_ = bridge_make_directory_all(run_dir)
	shim_ok := bridge_bootstrap_write_ham_ctl_wrapper(run_dir, strings.concatenate({"unix:", sock}, context.temp_allocator), "", inst)
	lx_become_root()
	if !testing.expectf(t, wok, "worktree: %s", wdetail) do return
	if !testing.expect(t, listening && shim_ok, "bridge.sock and the run dir's ham-ctl shim") do return
	bridge_runtime_record_launch(Bridge_Runtime_Launch{agent_instance_id = strings.clone(inst), run_dir = strings.clone(run_dir)})
	shim := bridge_prespawn_ctl_bin_path(run_dir)
	suid, sgid, smode, _ := lx_owner(shim)
	testing.expectf(t, suid == 1000 && sgid == 1001 && smode & 0o050 == 0o050 && smode & 0o007 == 0, "the shim is heimdall:box, box may read and run it, nobody else (%d:%d %o)", suid, sgid, smode)

	// The agent works and commits in its worktree.
	aout, acode := lx_run_as(1001, 1001, {"/bin/sh", "-c", fmt.tprintf("set -e; cd %s; echo f > f.txt; git add f.txt; git -c user.name=A -c user.email=a@x commit -qm f; git rev-parse HEAD", workdir)}, workdir)
	if !testing.expectf(t, acode == 0 && len(aout) >= 40, "agent commit: %s", aout) do return
	head := aout[len(aout) - 40:]

	// ham-ctl lease next, as box.
	ops_before := len(lx_helper_ops())
	next_params := strings.concatenate({`{"cwd":"`, workdir, `"}`}, context.temp_allocator)
	nout, ncode, nreg := lx_box_agent_run(&x, inst, launch_key, {"/usr/bin/timeout", "60", "/bin/sh", shim, "lease", "next", next_params}, workdir)
	testing.expect(t, nreg, "the agent process is the launch root")
	testing.expectf(t, ncode == 0 && strings.contains(nout, `"ok":true`) && !strings.contains(nout, `"error"`), "lease next as box: %d %s", ncode, nout)
	sent_next := lx_hub_seen(&hub, "/api/v1/agent-actions/lease/next")
	testing.expectf(t, strings.contains(sent_next, head), "the hub got next with the box worktree's HEAD as vcs_base: %q", sent_next)
	next_ops := len(lx_helper_ops()) - ops_before

	// ham-ctl lease submit, as box (no prose: the local relay refuses an unsealed summary).
	ops_before = len(lx_helper_ops())
	submit_params := strings.concatenate({`{"workdir":"`, workdir, `","placement_workdir":"`, workdir, `"}`}, context.temp_allocator)
	sout, scode, sreg := lx_box_agent_run(&x, inst, launch_key, {"/usr/bin/timeout", "60", "/bin/sh", shim, "lease", "submit", submit_params}, workdir)
	testing.expect(t, sreg, "the agent process is the launch root")
	testing.expectf(t, scode == 0 && strings.contains(sout, `"ok":true`) && !strings.contains(sout, `"error"`), "lease submit as box: %d %s", scode, sout)
	sent_submit := lx_hub_seen(&hub, "/api/v1/agent-actions/lease/submit")
	testing.expectf(t, strings.contains(sent_submit, `"vcs"`) && strings.contains(sent_submit, head), "the hub got submit with the vcs facts of box's HEAD: %q", sent_submit)

	// The git behind both ran as box through the helper, in box's worktree; the bridge's
	// own git ran only in its mirrors.
	ops := lx_helper_ops()
	submit_git := 0
	for r in ops[ops_before:] do if r.op == "git" && remote_uid_path_under(r.cwd, workdir) do submit_git += 1
	testing.expectf(t, next_ops > 0 && submit_git > 0, "next (%d) and submit (%d) ran git as box", next_ops, submit_git)
	for r in ops do testing.expectf(t, remote_uid_path_under(r.cwd, x.layout.box_home), "helper op %s in %s", r.op, r.cwd)
	for r in lx_bridge_gits() do testing.expectf(t, remote_uid_path_under(r.cwd, remote_uid_mirrors_dir()), "bridge git in %s: %v", r.cwd, r.argv)
}

@(test)
remote_uid_linux_a_granted_lease_leaves_the_run_dir_and_task_md_readable_by_box :: proc(t: ^testing.T) {
	if !lx_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	x: LX
	defer lx_close(&x)
	if !lx_open(&x, t) do return
	old_mask := posix.umask(posix.mode_t{.IWGRP, .IROTH, .IWOTH, .IXOTH})
	defer posix.umask(old_mask)
	run_dir := fmt.tprintf("%s/instances/inst_lxmd", x.layout.agents_dir)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	_ = bridge_make_directory_all(run_dir)
	wrote := bridge_taskv2_materialize_task_md(run_dir, `{"task":{"task_id":"task_lxmd","title":"t"}}`, pack_version = "v1", keep_bootstrap = false)
	lx_become_root()
	testing.expect(t, wrote, "TASK.md is written")
	out, code := lx_run_as(1001, 1001, {"/bin/sh", "-c", "ls . >/dev/null && cat TASK.md TASK.md.version"}, run_dir)
	testing.expectf(t, code == 0 && strings.contains(out, "task_lxmd"), "box reads its run dir and TASK.md: %d %s", code, out)
	_, wcode := lx_run_as(1001, 1001, {"/bin/sh", "-c", "echo x > TASK.md"}, run_dir)
	testing.expect(t, wcode != 0, "box cannot write TASK.md")
	_, _, mode, _ := lx_owner(fmt.tprintf("%s/TASK.md", run_dir))
	testing.expectf(t, mode & 0o007 == 0, "nobody else reads it (%o)", mode)
}

// ---- C3.5: inside the remote-bridge image ---------------------------------------------------

// Run by scripts/remote-bridge/image-tests.sh as root INSIDE the image built from
// scripts/remote-bridge/Dockerfile (HEIMDALL_IMAGE_TESTS=1): the image's own users
// (heimdall 1000, box 1001), its git, and the production layout
// (remote_uid_layout_default: /home/heimdall, /home/box, /run/heimdall/...).
@(private = "file")
lx_image_enabled :: proc(t: ^testing.T) -> bool {
	if os.get_env("HEIMDALL_IMAGE_TESTS", context.temp_allocator) != "1" || posix.geteuid() != 0 {
		fmt.println("SKIP (C3.5 image test): needs root in the remote-bridge image; run scripts/remote-bridge/image-tests.sh")
		return false
	}
	return true
}

// The first lease for a project after a start clones it (plan §3.7 "Clone on start":
// nothing is pre-cloned): the bridge clones its bare mirror as heimdall, bundles it to
// box, and box makes the clone and the task's worktree. Driven through
// bridge_taskv2_ensure_pack_worktree, the proc the bridge runs on a lease pack (the hub
// command and lease next), with the pack a repo lease carries.
@(test)
remote_image_clone_a_test_repo_on_the_first_lease :: proc(t: ^testing.T) {
	if !lx_image_enabled(t) do return
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	l := remote_uid_layout_default()
	if ok, why := remote_entry_prepare_uid_dirs(l); !testing.expect(t, ok, why) do return
	origin := "/srv/c35/origin.git"
	url := "file:///srv/c35/origin.git"
	script := `set -e; rm -rf /srv/c35; mkdir -p /srv/c35; git init -q --bare -b main /srv/c35/origin.git; git init -q -b main /srv/c35/seed;
		cd /srv/c35/seed; echo one > app.txt; git add app.txt; git -c user.name=T -c user.email=t@x commit -qm base; git push -q /srv/c35/origin.git main;
		chown -R 1000:1000 /srv/c35/origin.git`
	if out, code := lx_run_as(0, 0, {"/bin/sh", "-c", script}); !testing.expectf(t, code == 0, "origin: %s", out) do return
	mirror := fmt.tprintf("%s/mirrors/repo_c35.git", l.bridge_home)
	testing.expect(t, !os.exists(mirror), "nothing is pre-cloned")
	git := bridge_runtime_find_on_path("git")
	h := new(Uid_Helper, runtime.heap_allocator())
	h.layout = l
	h.allowed_uid = REMOTE_BRIDGE_UID
	h.switch_uid = true
	h.git = strings.clone(git, runtime.heap_allocator())
	if ok, why := uid_helper_init(h); !testing.expect(t, ok, why) do return
	if !testing.expect(t, uid_helper_listen(h), "helper listens") do return
	th := thread.create_and_start_with_poly_data(h, proc(h: ^Uid_Helper) {
		context.allocator = runtime.heap_allocator()
		uid_helper_accept_loop(h)
	})
	sync.atomic_store(&bridge_remote_active, true)
	bridge_remote_uid_set_for_test(l, true)
	remote_git_local_urls_ok = true // test-only seam: the origin is a local file:// repo, reached without a token
	defer {
		lx_become_root()
		remote_git_local_urls_ok = false
		remote_git_forget()
		bridge_remote_uid_set_for_test({}, false)
		sync.atomic_store(&bridge_remote_active, false)
		uid_helper_stop(h)
		thread.join(th); thread.destroy(th)
		uid_helper_close(h)
	}
	// Built by concatenation: fmt's format syntax treats braces as directives.
	pack := strings.concatenate({`{"task_id":"task_c35","placement":{"repo":{"repo_id":"repo_c35","name":"o/app","vcs":"git","remote_url":"`,
		libvcs.normalize_repo_url(url), `","clone_url":"`, url, `","dest":"main","branch":"heimdall/task_c35"}}}`}, context.temp_allocator)
	if !testing.expect(t, lx_become(1000, 1000)) do return
	started := time.tick_now()
	filled := delivery_fill_pack_json(pack) // as the hub command path does before the worktree
	ok := bridge_taskv2_ensure_pack_worktree(filled)
	elapsed := time.tick_since(started)
	home := strings.clone(delivery_home())
	spec := Delivery_Repo_Spec{repo_id = "repo_c35", name = "o/app", branch = "heimdall/task_c35"}
	clone := strings.clone(delivery_managed_clone_path(home, "repo_c35"))
	workdir := strings.clone(delivery_worktree_path(home, spec, "task_c35"))
	lx_become_root()
	if !testing.expect(t, ok, "the lease's worktree is made") do return
	fmt.printfln("C35 clone on first lease: %.2f s (mirror %s, clone %s, worktree %s)", time.duration_seconds(elapsed), mirror, clone, workdir)
	muid, _, _, mok := lx_owner(mirror)
	testing.expectf(t, mok && muid == 1000, "the mirror is the bridge's (uid %d)", muid)
	for p in ([]string{clone, workdir, fmt.tprintf("%s/app.txt", workdir)}) {
		uid, _, _, pok := lx_owner(p)
		testing.expectf(t, pok && uid == 1001, "%s is box's (uid %d)", p, uid)
	}
	branch, _ := lx_run_as(1001, 1001, {"/usr/bin/git", "-C", workdir, "rev-parse", "--abbrev-ref", "HEAD"}, workdir)
	testing.expect_value(t, branch, "heimdall/task_c35")
	testing.expect(t, remote_uid_path_under(clone, l.box_home) && remote_uid_path_under(workdir, l.box_home), "clone and worktree are in box's home")
}
