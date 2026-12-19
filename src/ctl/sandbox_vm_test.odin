#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// XDG_RUNTIME_DIR is process-global: the tests that set it run one at a time.
@(private = "file")
vm_env_mu: sync.Mutex

@(private = "file")
vm_test_dir :: proc(tag: string) -> string {
	// Short: a unix socket path must fit sun_path (104 bytes on macOS), and the
	// macOS $TMPDIR alone is about 50.
	d := fmt.tprintf("/tmp/hvm-%s-%d", tag, time.to_unix_nanoseconds(time.now()) % 1_000_000_000)
	_ = os.make_directory_all(d)
	return d
}

@(test)
test_sandbox_vm_hold_line_parse :: proc(t: ^testing.T) {
	secret := sandboxchan.stream_secret_new()
	hex: sandboxchan.Stream_Secret_Hex
	sandboxchan.stream_secret_to_hex(&secret, &hex)
	line := fmt.tprintf("%s 40123 inst_a h1 %s\n", contracts.SANDBOX_VM_HOLD_MAGIC, string(hex[:]))
	h, ok := ctl_sandbox_vm_hold_parse(line)
	testing.expect(t, ok && h.port == 40123 && h.instance == "inst_a" && h.token_hash == "h1" && h.secret == secret, "parsed")
	bad := []string{
		"", "HAMVM1 40123 inst_a h1",
		fmt.tprintf("HAMVM0 40123 inst_a h1 %s", string(hex[:])),
		fmt.tprintf("HAMVM1 0 inst_a h1 %s", string(hex[:])),
		fmt.tprintf("HAMVM1 70000 inst_a h1 %s", string(hex[:])),
		"HAMVM1 40123 inst_a h1 nothex",
		fmt.tprintf("HAMVM1 40123 inst_a h1 %s extra", string(hex[:])),
	}
	for b in bad {
		_, bok := ctl_sandbox_vm_hold_parse(b)
		testing.expectf(t, !bok, "%q refused", b)
	}
}

@(test)
test_sandbox_vm_names_quoting_and_ssh_args :: proc(t: ^testing.T) {
	testing.expect(t, ctl_sandbox_vm_name_ok("inst_a-0123abcd"), "generated name")
	gen := ctl_sandbox_vm_sock_name("inst_a")
	testing.expectf(t, ctl_sandbox_vm_name_ok(gen) && len(gen) == len("inst_a-") + 16 && gen != ctl_sandbox_vm_sock_name("inst_a"), "per-launch name %q", gen)
	for bad in ([]string{"", "../x", "a/b", "a b", "a;b", strings.repeat("a", 97, context.temp_allocator)}) {
		testing.expectf(t, !ctl_sandbox_vm_name_ok(bad), "%q refused", bad)
	}
	testing.expect_value(t, ctl_shell_quote(`it's $HOME "x"`), `'it'\''s $HOME "x"'`)
	vm := Ctl_Sandbox_VM{helper = "/var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl-0123456789abcdef", ssh = "/usr/bin/ssh", port = "55552", user = "core", identity = "/Users/me/.local/share/containers/podman/machine/machine", known_hosts = "/Users/me/run/sandbox-vm/known_hosts", podman = "/opt/homebrew/bin/podman"}
	remote := ctl_sandbox_vm_launch_remote(vm, "inst_a-01", {"podman", "run", "-c", `exec "$@" 3<&-`, "it's"})
	testing.expect_value(t, remote, `'/var/home/core/.local/share/heimdall-sandbox/bin/ham-ctl-0123456789abcdef' 'sandbox' 'vm-launch' '--channel-from-name' 'inst_a-01' '--' 'podman' 'run' '-c' 'exec "$@" 3<&-' 'it'\''s'`)
	args := ctl_sandbox_vm_ssh_args(vm, true, remote)
	joined := strings.join(args, " ", context.temp_allocator)
	want := "/usr/bin/ssh -F /dev/null -p 55552 -i /Users/me/.local/share/containers/podman/machine/machine -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/Users/me/run/sandbox-vm/known_hosts -o GlobalKnownHostsFile=/dev/null -o HostKeyAlias=heimdall-podman-vm -o LogLevel=ERROR -o ConnectTimeout=10 -tt core@127.0.0.1 --"
	testing.expectf(t, strings.has_prefix(joined, want), "ssh args: %s", joined)
	testing.expect_value(t, args[len(args) - 1], remote)
	for never in ([]string{"StrictHostKeyChecking=no", "/dev/null -o UserKnown", "UserKnownHostsFile=/dev/null"}) {
		testing.expectf(t, !strings.contains(joined, never), "never %q", never)
	}
	hold := ctl_sandbox_vm_ssh_args(vm, false, "x")
	testing.expect(t, strings.contains(strings.join(hold, " ", context.temp_allocator), " -T core@127.0.0.1 -- x"), "vm-hold runs without a PTY")
	_, ok := ctl_sandbox_vm_from_args({"--vm-helper", vm.helper, "--vm-ssh-port", "55552", "--vm-ssh-user", "core", "--vm-ssh-identity", "/i", "--vm-known-hosts", "/k"})
	testing.expect(t, ok, "complete options")
	_, missing := ctl_sandbox_vm_from_args({"--vm-helper", vm.helper, "--vm-ssh-port", "0", "--vm-ssh-user", "core", "--vm-ssh-identity", "/i", "--vm-known-hosts", "/k"})
	testing.expect(t, !missing, "bad port refused")
}

// The hand-off directory must be a real 0700 directory owned by this user.
@(test)
test_sandbox_vm_sock_dir_is_private :: proc(t: ^testing.T) {
	sync.lock(&vm_env_mu)
	defer sync.unlock(&vm_env_mu)
	saved := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	defer _ = os.set_env("XDG_RUNTIME_DIR", saved)
	root := vm_test_dir("dir")
	_ = os.set_env("XDG_RUNTIME_DIR", root)
	dir, ok := ctl_sandbox_vm_sock_dir(true)
	testing.expect(t, ok && dir == fmt.tprintf("%s/heimdall-sandbox", root), dir)
	st: posix.stat_t
	_ = posix.lstat(strings.clone_to_cstring(dir, context.temp_allocator), &st)
	testing.expect(t, st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} == {}, "0700")
	_ = posix.chmod(strings.clone_to_cstring(dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH})
	_, wide := ctl_sandbox_vm_sock_dir(false)
	testing.expect(t, !wide, "a 0755 directory is refused")
	_ = os.remove(dir)
	_ = posix.symlink(strings.clone_to_cstring(root, context.temp_allocator), strings.clone_to_cstring(dir, context.temp_allocator))
	_, linked := ctl_sandbox_vm_sock_dir(false)
	testing.expect(t, !linked, "a symlink is refused")
	_ = os.remove(dir)
	_, bad_name := ctl_sandbox_vm_sock_path("../x", true)
	testing.expect(t, !bad_name, "bad name refused")
}

@(private = "file")
Vm_Bridge :: struct {
	listener:     local_socket.Socket,
	secret:       sandboxchan.Stream_Secret,
	conn:         local_socket.Socket,
	ok:           bool,
	reason:       string,
}

@(private = "file")
Vm_Hold :: struct {
	line:   Ctl_Sandbox_Hold_Line,
	path:   string,
	ready:  posix.FD,
	code:   int,
}

// End to end without a VM: a stand-in bridge listener, vm-hold dialling it
// over loopback and handing the authenticated stream over the unix socket, and
// vm-launch's take receiving it. Bytes then flow both ways, and the hand-off is
// one-shot.
@(test)
test_sandbox_vm_hold_hands_the_authenticated_stream_once :: proc(t: ^testing.T) {
	// The in-process launch tests dup2 onto fd 3 and close it later (same mutex as
	// sandbox_forward_test.odin): run apart so they never clobber these sockets.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	sync.lock(&vm_env_mu)
	defer sync.unlock(&vm_env_mu)
	saved := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	defer _ = os.set_env("XDG_RUNTIME_DIR", saved)
	_ = os.set_env("XDG_RUNTIME_DIR", vm_test_dir("e2e"))

	l, port, listening := sandboxchan.stream_listen_loopback()
	if !testing.expect(t, listening, "listening") do return
	defer local_socket.close(l)
	br := Vm_Bridge{listener = l, secret = sandboxchan.stream_secret_new()}
	bth := thread.create_and_start_with_poly_data(&br, proc(b: ^Vm_Bridge) {
		conn, ready, _ := sandboxchan.stream_accept(b.listener, 3 * time.Second)
		if !ready do return
		b.conn = conn
		b.ok, b.reason = sandboxchan.stream_handshake_server(conn, &b.secret, "inst_vm", "hash_vm", sandboxchan.stream_deadline(sandboxchan.STREAM_HANDSHAKE_TIMEOUT))
	})
	path, path_ok := ctl_sandbox_vm_sock_path("inst_vm-0001", true)
	if !testing.expect(t, path_ok, path) do return
	fds: [2]posix.FD
	if !testing.expect(t, posix.pipe(&fds) == .OK, "pipe") do return
	defer posix.close(fds[0])
	hold := Vm_Hold{line = {port = port, instance = "inst_vm", token_hash = "hash_vm", secret = br.secret}, path = path, ready = fds[1]}
	hth := thread.create_and_start_with_poly_data(&hold, proc(h: ^Vm_Hold) {
		h.code = ctl_sandbox_vm_hold_run(&h.line, {127, 0, 0, 1}, h.path, h.ready)
		posix.close(h.ready)
	})
	ready: [6]byte
	testing.expect(t, posix.read(fds[0], &ready[0], 6) == 6 && string(ready[:]) == "ready\n", "ready printed")
	fd, took := ctl_sandbox_vm_take(path, 2 * time.Second)
	thread.join(hth); thread.destroy(hth)
	thread.join(bth); thread.destroy(bth)
	testing.expectf(t, br.ok, "bridge side: %s", br.reason)
	testing.expect_value(t, hold.code, 0)
	testing.expect(t, hold.line.secret == sandboxchan.Stream_Secret{}, "vm-hold wiped its copy of the secret")
	if !testing.expect(t, took, "took the channel") do return
	defer posix.close(fd)
	defer local_socket.close(br.conn)
	testing.expect(t, sandboxchan.send_all(local_socket.Socket(fd), transmute([]byte)string("box->bridge")), "write")
	buf: [11]byte
	testing.expect(t, sandboxchan.recv_all(br.conn, buf[:]) && string(buf[:]) == "box->bridge", "bridge reads the box's bytes")
	testing.expect(t, !os.exists(path), "hand-off socket removed")
	_, again := ctl_sandbox_vm_take(path, 200 * time.Millisecond)
	testing.expect(t, !again, "one-shot")
}

// vm-hold refuses to hand anything over when the bridge's proof fails.
@(test)
test_sandbox_vm_hold_wrong_secret_hands_nothing :: proc(t: ^testing.T) {
	// The in-process launch tests dup2 onto fd 3 and close it later (same mutex as
	// sandbox_forward_test.odin): run apart so they never clobber these sockets.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	sync.lock(&vm_env_mu)
	defer sync.unlock(&vm_env_mu)
	saved := os.get_env("XDG_RUNTIME_DIR", context.temp_allocator)
	defer _ = os.set_env("XDG_RUNTIME_DIR", saved)
	_ = os.set_env("XDG_RUNTIME_DIR", vm_test_dir("bad"))
	l, port, _ := sandboxchan.stream_listen_loopback()
	defer local_socket.close(l)
	br := Vm_Bridge{listener = l, secret = sandboxchan.stream_secret_new()}
	bth := thread.create_and_start_with_poly_data(&br, proc(b: ^Vm_Bridge) {
		conn, ready, _ := sandboxchan.stream_accept(b.listener, 3 * time.Second)
		if !ready do return
		b.ok, b.reason = sandboxchan.stream_handshake_server(conn, &b.secret, "inst_vm", "hash_vm", sandboxchan.stream_deadline(time.Second))
		local_socket.close(conn)
	})
	path, _ := ctl_sandbox_vm_sock_path("inst_vm-0002", true)
	line := Ctl_Sandbox_Hold_Line{port = port, instance = "inst_vm", token_hash = "hash_vm", secret = sandboxchan.stream_secret_new()}
	code := ctl_sandbox_vm_hold_run(&line, {127, 0, 0, 1}, path, -1)
	thread.join(bth); thread.destroy(bth)
	testing.expect_value(t, code, 1)
	testing.expect(t, !br.ok, "bridge refused")
	testing.expect(t, !os.exists(path), "no hand-off socket")
}

@(private = "file")
Fake_Grant_Bridge :: struct { sock: local_socket.Socket, reply: string, request: [512]byte, n: int }

// The wrapper's stream request and the grant reply it accepts.
@(test)
test_sandbox_vm_attach_stream_grant :: proc(t: ^testing.T) {
	// The in-process launch tests dup2 onto fd 3 and close it later (same mutex as
	// sandbox_forward_test.odin): run apart so they never clobber these sockets.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	hex := strings.repeat("ab", 32, context.temp_allocator)
	cases := []struct { reply: string, ok: bool }{
		{strings.concatenate({`{"v":1,"id":"sandbox-attach","ok":true,"data":{"stream":{"port":40123,"instance":"inst_a","token_hash":"h","secret":"`, hex, `"}}}`, "\n"}, context.temp_allocator), true},
		{`{"v":1,"id":"sandbox-attach","ok":false,"error":{"code":"unauthenticated"}}` + "\n", false},
		{`{"v":1,"id":"sandbox-attach","ok":true,"data":{"stream":{"port":40123,"instance":"inst_a","token_hash":"h","secret":"short"}}}` + "\n", false},
		{`{"v":1,"id":"sandbox-attach","ok":true,"data":{"attached":true}}` + "\n", false},
	}
	for c in cases {
		a, b, _ := local_socket.pair()
		f := Fake_Grant_Bridge{sock = b, reply = c.reply}
		th := thread.create_and_start_with_poly_data(&f, proc(f: ^Fake_Grant_Bridge) {
			f.n = local_socket.recv(f.sock, f.request[:])
			_ = local_socket.send(f.sock, transmute([]byte)f.reply)
		})
		g, ok := ctl_sandbox_attach_stream(a)
		thread.join(th); thread.destroy(th)
		testing.expectf(t, ok == c.ok, "reply %q: ok=%v", c.reply, ok)
		if ok do testing.expect(t, g.port == 40123 && g.instance == "inst_a" && g.token_hash == "h" && g.secret == hex, "grant fields")
		testing.expect(t, f.n > 0 && strings.contains(string(f.request[:f.n]), `"params":{"transport":"stream"}`), "asked for the stream transport")
		local_socket.close(a); local_socket.close(b)
	}
}

// vm-hold's launch line goes on the ssh session's stdin (never argv), and the
// wrapper waits for "ready"; a VM side that never says ready fails the launch.
@(test)
test_sandbox_vm_hold_start_stdin_and_ready :: proc(t: ^testing.T) {
	// The in-process launch tests dup2 onto fd 3 and close it later (same mutex as
	// sandbox_forward_test.odin): run apart so they never clobber these sockets.
	sync.mutex_lock(&vault_test_mutex)
	defer sync.mutex_unlock(&vault_test_mutex)
	dir := vm_test_dir("start")
	got_path := fmt.tprintf("%s/line", dir)
	g := Ctl_Sandbox_Stream_Grant{port = 40123, instance = "inst_a", token_hash = "h", secret = strings.repeat("cd", 32, context.temp_allocator)}
	script := fmt.tprintf(`IFS= read -r l; printf '%%s' "$l" > '%s'; echo ready; sleep 0.2`, got_path)
	p, ok := ctl_sandbox_vm_hold_start({}, "inst_a-01", g, {"/bin/sh", "-c", script})
	testing.expect(t, ok, "ready seen")
	if ok do _, _ = os.process_wait(p)
	data, _ := os.read_entire_file(got_path, context.temp_allocator)
	testing.expect_value(t, string(data), fmt.tprintf("HAMVM1 40123 inst_a h %s", strings.repeat("cd", 32, context.temp_allocator)))
	started := time.tick_now()
	_, silent := ctl_sandbox_vm_hold_start({}, "inst_a-02", g, {"/bin/sh", "-c", "read -r l; echo 'sandbox vm-hold: refused' >&2; exit 1"})
	testing.expect(t, !silent && time.tick_since(started) < 5 * time.Second, "no ready: launch fails promptly")
}
