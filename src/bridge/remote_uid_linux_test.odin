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
import "core:os"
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
	return true
}

@(private = "file")
lx_close :: proc(x: ^LX) {
	lx_become_root()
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
