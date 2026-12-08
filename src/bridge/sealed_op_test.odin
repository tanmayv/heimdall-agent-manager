#+build !windows
package main

import "base:runtime"
import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import ws "odin_test:lib/ws"

// Sealed operations (F1): the seal checks themselves, the handlers that now need one,
// and the audit that every Hub command is classified.

SEALED_TEST_BRIDGE :: "brg_sealed_op_test"

Sealed_Test_Fixture :: struct {
	prev_daemon_id: string,
	prev_key:       string,
	had_key:        bool,
}

// sealed_test_open makes this process an unlocked bridge SEALED_TEST_BRIDGE holding
// TEST_ENC_VAULT_KEY. The caller holds bridge_test_config_mutex.
sealed_test_open :: proc() -> (f: Sealed_Test_Fixture) {
	f.prev_daemon_id = keystore_test_set_daemon_id(SEALED_TEST_BRIDGE)
	f.prev_key, f.had_key = os.lookup_env("HEIMDALL_VAULT_KEYRING", context.allocator)
	_ = os.set_env("HEIMDALL_VAULT_KEYRING", test_keyring_env_value(TEST_ENC_VAULT_KEY))
	return
}

sealed_test_close :: proc(f: ^Sealed_Test_Fixture) {
	if f.had_key { _ = os.set_env("HEIMDALL_VAULT_KEYRING", f.prev_key); delete(f.prev_key) } else { os.unset_env("HEIMDALL_VAULT_KEYRING") }
	bridge_config.daemon_id = f.prev_daemon_id
}

sealed_test_nonce :: proc() -> string {
	raw: [16]byte
	crypto.rand_bytes(raw[:])
	return string(hex.encode(raw[:], context.temp_allocator))
}

// sealed_test_doc builds the sealed document; params_json is the params object.
sealed_test_doc :: proc(kind, target, params_json: string, bridge_id := SEALED_TEST_BRIDGE, boot_id := "", ts: i64 = 0, nonce := "") -> string {
	boot := boot_id if boot_id != "" else bridge_unseal_boot_id()
	when_ms := ts if ts != 0 else bridge_now_unix_ms()
	n := nonce if nonce != "" else sealed_test_nonce()
	return fmt.tprintf(`{{"bridge_id":%q,"session_id":%q,"kind":%q,"boot_id":%q,"nonce":%q,"timestamp":%d,"params":%s}}`, bridge_id, target, kind, boot, n, when_ms, params_json)
}

sealed_test_seal :: proc(doc: string, key := TEST_ENC_VAULT_KEY) -> string {
	return test_vault_seal_command(doc, key, 1, context.temp_allocator)
}

sealed_test_open_direct :: proc(sealed, kind, target: string) -> (ok: bool, message: string) {
	kr := test_keyring_from_hex(TEST_ENC_VAULT_KEY)
	params, _, why := bridge_sealed_op_open(sealed, kind, target, &kr, SEALED_TEST_BRIDGE, bridge_unseal_boot_id(), bridge_now_unix_ms())
	return params != nil, why
}

@(test)
test_sealed_op_open_accepts_only_a_bound_fresh_seal :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)

	good := sealed_test_seal(sealed_test_doc("fs_delete", "/root/a", `{"path":"x"}`))
	ok, why := sealed_test_open_direct(good, "fs_delete", "/root/a")
	testing.expectf(t, ok, "a bound fresh seal opens, got %q", why)
	ok, why = sealed_test_open_direct(good, "fs_delete", "/root/a")
	testing.expect(t, !ok && strings.contains(why, "replayed"), "the same seal never authorizes twice")

	Case :: struct { name, sealed, kind, target, want: string }
	cases := []Case{
		{"missing", "", "fs_delete", "/r", "must be sealed"},
		{"not armored", "plain", "fs_delete", "/r", "malformed"},
		{"other kind", sealed_test_seal(sealed_test_doc("fs_make_dir", "/r", `{}`)), "fs_delete", "/r", "different session kind"},
		{"other target", sealed_test_seal(sealed_test_doc("fs_delete", "/other", `{}`)), "fs_delete", "/r", "different session"},
		{"other bridge", sealed_test_seal(sealed_test_doc("fs_delete", "/r", `{}`, bridge_id = "brg_other")), "fs_delete", "/r", "different bridge"},
		{"old boot", sealed_test_seal(sealed_test_doc("fs_delete", "/r", `{}`, boot_id = "00ff")), "fs_delete", "/r", "previous bridge process"},
		{"expired", sealed_test_seal(sealed_test_doc("fs_delete", "/r", `{}`, ts = bridge_now_unix_ms() - 120_000)), "fs_delete", "/r", "expired"},
		{"other key", sealed_test_seal(sealed_test_doc("fs_delete", "/r", `{}`), strings.concatenate({"00", TEST_ENC_VAULT_KEY[2:]}, context.temp_allocator)), "fs_delete", "/r", "invalid vault seal"},
		{"params not an object", sealed_test_seal(sealed_test_doc("fs_delete", "/r", `"x"`)), "fs_delete", "/r", "malformed"},
		{"extra member", sealed_test_seal(strings.concatenate({strings.trim_suffix(sealed_test_doc("fs_delete", "/r", `{}`), "}"), `,"cmd":"x"}`}, context.temp_allocator)), "fs_delete", "/r", "malformed"},
	}
	for c in cases {
		ok, why = sealed_test_open_direct(c.sealed, c.kind, c.target)
		testing.expectf(t, !ok && strings.contains(why, c.want), "%s: want %q, got ok=%v %q", c.name, c.want, ok, why)
	}

	params, cause, msg := bridge_sealed_op_open(good, "fs_delete", "/root/a", nil, SEALED_TEST_BRIDGE, bridge_unseal_boot_id(), bridge_now_unix_ms())
	testing.expect(t, params == nil && cause == "vault_locked" && strings.contains(msg, "vault locked"), "a locked bridge refuses")
}

@(test)
test_sealed_op_permission_allow_needs_a_seal_and_uses_its_values :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator() // the relay keeps its own clones
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)

	id := "inst_sealed_perm"
	testing.expect(t, bridge_permission_register(Bridge_Permission_Pending{request_id = strings.clone("perm_s1"), agent_instance_id = strings.clone(id)}))
	unsealed := fmt.tprintf(`{{"type":"permission_decision","command_id":"c1","agent_instance_id":%q,"request_id":"perm_s1","decision":"allow"}}`, id)
	testing.expect(t, !bridge_ext_permission_handle_decision_frame(unsealed), "an unsealed allow is refused")

	// The cleartext says allow; the seal says deny. The seal wins.
	sealed := sealed_test_seal(sealed_test_doc("permission_decision", "perm_s1", fmt.tprintf(`{{"agent_instance_id":%q,"decision":"deny","message":"no"}}`, id)))
	frame := fmt.tprintf(`{{"type":"permission_decision","command_id":"c2","agent_instance_id":%q,"request_id":"perm_s1","decision":"allow","sealed_op":%q}}`, id, sealed)
	testing.expect(t, bridge_ext_permission_handle_decision_frame(frame), "a sealed decision resolves")
	decision, reason, timed_out := bridge_permission_wait_ex(id, "perm_s1", 1000, "none", nil)
	testing.expect_value(t, decision, "deny")
	testing.expect_value(t, reason, "no")
	testing.expect(t, !timed_out)

	// A seal for another blocker never resolves this one.
	testing.expect(t, bridge_permission_register(Bridge_Permission_Pending{request_id = strings.clone("perm_s2"), agent_instance_id = strings.clone(id)}))
	other := sealed_test_seal(sealed_test_doc("permission_decision", "perm_other", fmt.tprintf(`{{"agent_instance_id":%q,"decision":"allow","message":""}}`, id)))
	testing.expect(t, !bridge_ext_permission_handle_decision_frame(fmt.tprintf(`{{"type":"permission_decision","request_id":"perm_s2","decision":"allow","sealed_op":%q}}`, other)))
	_ = bridge_permission_cancel_instance(id)
}

@(private = "file")
sealed_fake_ws :: proc() -> (conn: ws.Connection, read_fd: posix.FD, ok: bool) {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) != .OK do return {}, -1, false
	return ws.Connection{connected = true, socket = net.TCP_Socket(fds[1])}, fds[0], true
}

@(private = "file")
sealed_read_reply :: proc(fd: posix.FD) -> string {
	buf: [8192]byte
	n := posix.read(fd, &buf[0], len(buf))
	if n <= 0 do return ""
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

// sealed_run_handler runs a Hub command handler against a socketpair and returns
// what it sent back.
sealed_run_handler :: proc(t: ^testing.T, handler: Bridge_Hub_Command_Handler, frame: string) -> string {
	conn, read_fd, ok := sealed_fake_ws()
	testing.expect(t, ok, "fake ws connection created")
	if !ok do return ""
	defer posix.close(read_fd)
	defer posix.close(posix.FD(conn.socket))
	handler(&conn, frame)
	return sealed_read_reply(read_fd)
}

@(test)
test_sealed_op_browser_config_write_needs_a_seal :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)

	before := bridge_browser_binary_get(context.temp_allocator)
	reply := sealed_run_handler(t, bridge_browser_handle_config, `{"type":"browser_config","command_id":"bc1","write":true,"browser_binary":"/bin/sh"}`)
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "must be sealed"), "an unsealed write is refused, got %q", reply)
	testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), before)

	sealed := sealed_test_seal(sealed_test_doc("browser_config", "brg_other_target", `{"browser_binary":"/bin/sh"}`))
	reply = sealed_run_handler(t, bridge_browser_handle_config, fmt.tprintf(`{{"type":"browser_config","command_id":"bc2","write":true,"sealed_op":%q}}`, sealed))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "different session"), "a seal for another target is refused, got %q", reply)
	testing.expect_value(t, bridge_browser_binary_get(context.temp_allocator), before)
}

@(test)
test_sealed_op_bridge_uninstall_needs_a_seal :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)

	reply := sealed_run_handler(t, bridge_hub_handle_uninstall_command, `{"type":"bridge_uninstall","command_id":"cmd_uninst_sealed_1","mode":"purge"}`)
	testing.expectf(t, strings.contains(reply, `"failed"`) && strings.contains(reply, "must be sealed"), "an unsealed uninstall is refused, got %q", reply)

	// A seal whose mode is not one the bridge knows is refused too.
	sealed := sealed_test_seal(sealed_test_doc("bridge_uninstall", SEALED_TEST_BRIDGE, `{"mode":"rm -rf"}`))
	reply = sealed_run_handler(t, bridge_hub_handle_uninstall_command, fmt.tprintf(`{{"type":"bridge_uninstall","command_id":"cmd_uninst_sealed_2","mode":"purge","sealed_op":%q}}`, sealed))
	testing.expectf(t, strings.contains(reply, `"failed"`) && strings.contains(reply, "malformed"), "an unknown sealed mode is refused, got %q", reply)
}

// Every Hub command is classified; a new one fails here until someone decides whether
// it needs a seal. Anything that may spawn a process is never read-only.
@(test)
test_hub_command_authority_covers_every_command :: proc(t: ^testing.T) {
	seen := make(map[string]bool, allocator = context.temp_allocator)
	for command_type in HUB_TO_BRIDGE_RUNTIME_FRAME_TYPES do seen[command_type] = true
	for route in bridge_hub_command_table do seen[route.type] = true
	for extra in ([]string{"work_delivery_git", "taskv2_merge_worktree", "vcs_show_file", "install_acp_adapter", "start_agent"}) do seen[extra] = true
	for command_type in seen {
		authority, reason := bridge_command_authority(command_type)
		testing.expectf(t, authority != .Unknown, "hub command %q has no authority class in bridge_command_authority", command_type)
		if bridge_command_may_spawn_process(command_type) {
			testing.expectf(t, authority == .Sealed || authority == .Pinned || authority == .Exempt || reason == READ_ONLY_GIT, "%q may spawn a process but is classed read-only", command_type)
		}
		if authority == .Exempt do testing.expectf(t, strings.has_prefix(reason, "F") || strings.contains(reason, "residual risk"), "exempt %q must name its owner, got %q", command_type, reason)
	}
	for required in ([]string{
		"lsp_start", "fs_delete", "fs_move", "fs_create_file", "fs_make_dir", "fs_write_file", "fs_batch_write",
		"vcs_commit", "vcs_revert", "vcs_stage", "vcs_unstage", "vcs_save_file", "vcs_push", "vcs_pull", "vcs_upload", "vcs_sync",
		"shell_set_port", "browser_config", "bridge_uninstall", "permission_decision",
		BRIDGE_UPDATE_DOWNGRADE_KIND, // R1: a bridge_update to an older release
	}) {
		authority, _ := bridge_command_authority(required)
		testing.expectf(t, authority == .Sealed, "%q must be sealed", required)
	}
	// F9: install and connector commands are no longer exempt.
	for required in ([]string{"auto_update_config", "mcp_transform", "provider_extension_install", "install_acp_adapter"}) {
		authority, _ := bridge_command_authority(required)
		testing.expectf(t, authority == .Sealed || authority == .Pinned, "%q must be sealed or pinned, got %v", required, authority)
	}
}

// ---- fs mutations ---------------------------------------------------------

// sealed_fs_root makes a fresh directory under the shared fs test base (the same
// global bridge_fs_root value fs_management_test.odin pins) and returns its real path.
@(private = "file")
sealed_fs_root :: proc(t: ^testing.T, tag: string) -> string {
	base := os.get_env_alloc("TMPDIR", context.temp_allocator)
	if strings.trim_space(base) == "" do base = "/tmp"
	base = strings.trim_right(base, "/")
	if resolved, err := os.get_absolute_path(base, context.temp_allocator); err == nil do base = resolved
	// A process-wide pin shared with other tests, so it outlives this test on purpose.
	if bridge_fs_root != base do bridge_fs_root = strings.clone(base, runtime.heap_allocator())
	root := fmt.tprintf("%s/ham_sealed_fs_%s_%s", base, tag, sealed_test_nonce()[:8])
	testing.expect(t, os.make_directory_all(root) == nil, "made test root")
	return sealed_canon(root)
}

// sealed_canon is bridge_fs_canonicalize_existing in the temp allocator.
@(private = "file")
sealed_canon :: proc(path: string) -> string {
	real := bridge_fs_canonicalize_existing(path)
	defer delete(real)
	return strings.clone(real, context.temp_allocator)
}

@(private = "file")
sealed_fs_run :: proc(t: ^testing.T, type, frame: string) -> string {
	conn, read_fd, ok := sealed_fake_ws()
	testing.expect(t, ok, "fake ws connection created")
	if !ok do return ""
	defer posix.close(read_fd)
	defer posix.close(posix.FD(conn.socket))
	testing.expect(t, bridge_fs_handle_command(&conn, type, frame), "fs command handled")
	return sealed_read_reply(read_fd)
}

@(private = "file")
sealed_fs_touch :: proc(t: ^testing.T, path: string) {
	testing.expect(t, os.write_entire_file_from_string(path, "x") == nil, "seeded file")
}

@(test)
test_sealed_op_fs_mutations_need_a_seal_and_use_its_paths :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	root := sealed_fs_root(t, "mut")
	defer os.remove_all(root)
	sealed_fs_touch(t, fmt.tprintf("%s/a.txt", root))
	sealed_fs_touch(t, fmt.tprintf("%s/victim.txt", root))

	// Unsealed: every mutation is refused and nothing changes.
	unsealed := []struct{ type, frame: string }{
		{"fs_delete", fmt.tprintf(`{{"type":"fs_delete","command_id":"%s","root":%q,"path":"victim.txt"}}`, sealed_test_nonce(), root)},
		{"fs_make_dir", fmt.tprintf(`{{"type":"fs_make_dir","command_id":"%s","root":%q,"path":"newdir"}}`, sealed_test_nonce(), root)},
		{"fs_create_file", fmt.tprintf(`{{"type":"fs_create_file","command_id":"%s","root":%q,"path":"new.txt"}}`, sealed_test_nonce(), root)},
		{"fs_move", fmt.tprintf(`{{"type":"fs_move","command_id":"%s","root":%q,"from":"victim.txt","to":"moved.txt"}}`, sealed_test_nonce(), root)},
		{"fs_write_file", fmt.tprintf(`{{"type":"fs_write_file","command_id":"%s","root":%q,"path":"victim.txt","content":"y"}}`, sealed_test_nonce(), root)},
		{"fs_batch_write", fmt.tprintf(`{{"type":"fs_batch_write","command_id":"%s","root":%q,"files":[{{"path":"victim.txt","content":"y"}}]}}`, sealed_test_nonce(), root)},
	}
	for c in unsealed {
		reply := sealed_fs_run(t, c.type, c.frame)
		testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "must be sealed"), "%s unsealed must be refused, got %q", c.type, reply)
	}
	testing.expect(t, os.exists(fmt.tprintf("%s/victim.txt", root)), "nothing was deleted or moved")
	testing.expect(t, !os.exists(fmt.tprintf("%s/newdir", root)) && !os.exists(fmt.tprintf("%s/new.txt", root)), "nothing was created")

	// Sealed: the cleartext path names the victim, the seal names a.txt; a.txt goes.
	seal := sealed_test_seal(sealed_test_doc("fs_delete", root, `{"path":"a.txt","recursive":false}`))
	reply := sealed_fs_run(t, "fs_delete", fmt.tprintf(`{{"type":"fs_delete","command_id":"%s","root":%q,"path":"victim.txt","sealed_op":%q}}`, sealed_test_nonce(), root, seal))
	testing.expectf(t, strings.contains(reply, `"ok":true`), "sealed delete succeeds, got %q", reply)
	testing.expect(t, !os.exists(fmt.tprintf("%s/a.txt", root)), "the sealed path was deleted")
	testing.expect(t, os.exists(fmt.tprintf("%s/victim.txt", root)), "the cleartext path was not")

	seal = sealed_test_seal(sealed_test_doc("fs_make_dir", root, `{"path":"newdir"}`))
	reply = sealed_fs_run(t, "fs_make_dir", fmt.tprintf(`{{"type":"fs_make_dir","command_id":"%s","root":%q,"path":"x","sealed_op":%q}}`, sealed_test_nonce(), root, seal))
	testing.expectf(t, strings.contains(reply, `"ok":true`) && os.is_dir(fmt.tprintf("%s/newdir", root)), "sealed mkdir succeeds, got %q", reply)

	seal = sealed_test_seal(sealed_test_doc("fs_move", root, `{"from":"victim.txt","to":"moved.txt"}`))
	reply = sealed_fs_run(t, "fs_move", fmt.tprintf(`{{"type":"fs_move","command_id":"%s","root":%q,"from":"a","to":"b","sealed_op":%q}}`, sealed_test_nonce(), root, seal))
	testing.expectf(t, strings.contains(reply, `"ok":true`) && os.exists(fmt.tprintf("%s/moved.txt", root)), "sealed move succeeds, got %q", reply)

	// A seal for another root (the Hub swapping the project) is refused.
	other := sealed_fs_root(t, "other")
	defer os.remove_all(other)
	seal = sealed_test_seal(sealed_test_doc("fs_create_file", other, `{"path":"new.txt"}`))
	reply = sealed_fs_run(t, "fs_create_file", fmt.tprintf(`{{"type":"fs_create_file","command_id":"%s","root":%q,"path":"new.txt","sealed_op":%q}}`, sealed_test_nonce(), root, seal))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "different session"), "a seal for another root is refused, got %q", reply)

	// Batch: the files must be exactly the sealed paths.
	seal = sealed_test_seal(sealed_test_doc("fs_batch_write", root, `{"paths":["moved.txt"]}`))
	reply = sealed_fs_run(t, "fs_batch_write", fmt.tprintf(`{{"type":"fs_batch_write","command_id":"%s","root":%q,"files":[{{"path":"victim2.txt","content":"y"}}],"sealed_op":%q}}`, sealed_test_nonce(), root, seal))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "not the ones sealed"), "batch with other paths is refused, got %q", reply)
}

@(test)
test_sealed_op_fs_roots_outside_the_allowed_roots_are_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	_ = sealed_fs_root(t, "base")

	// A real directory outside fs_root, the run dirs and the extra roots.
	home := os.get_env_alloc("HOME", context.temp_allocator)
	outside := fmt.tprintf("%s/.cache/heimdall-tests/sealed_outside_%s", home, sealed_test_nonce()[:8])
	testing.expect(t, os.make_directory_all(outside) == nil, "made outside dir")
	defer os.remove_all(outside)
	outside_real := sealed_canon(outside)

	_, allowed := bridge_fs_effective_root(outside)
	testing.expect(t, !allowed, "a directory outside every allowed root is not a root")
	seal := sealed_test_seal(sealed_test_doc("fs_make_dir", outside_real, `{"path":"pwn"}`))
	reply := sealed_fs_run(t, "fs_make_dir", fmt.tprintf(`{{"type":"fs_make_dir","command_id":"%s","root":%q,"path":"pwn","sealed_op":%q}}`, sealed_test_nonce(), outside, seal))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "outside the allowed root"), "even sealed, got %q", reply)
	testing.expect(t, !os.exists(fmt.tprintf("%s/pwn", outside)), "nothing was created outside")

	// Listed as an extra root, through a symlinked spelling, it is allowed.
	link := fmt.tprintf("%s/ham_sealed_link_%s", bridge_fs_root, sealed_test_nonce()[:8])
	testing.expect(t, posix.symlink(strings.clone_to_cstring(outside_real, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)) == .OK, "made symlink")
	defer os.remove(link)
	bridge_fs_set_extra_roots({link})
	defer bridge_fs_set_extra_roots(nil)
	resolved, ok := bridge_fs_effective_root(outside)
	testing.expectf(t, ok && resolved == outside_real, "an extra root is allowed under its real path, got %q %v", resolved, ok)
	if ok && raw_data(resolved) != raw_data(bridge_fs_root) do delete(resolved)
	seal = sealed_test_seal(sealed_test_doc("fs_make_dir", outside_real, `{"path":"ok"}`))
	reply = sealed_fs_run(t, "fs_make_dir", fmt.tprintf(`{{"type":"fs_make_dir","command_id":"%s","root":%q,"path":"ok","sealed_op":%q}}`, sealed_test_nonce(), outside, seal))
	testing.expectf(t, strings.contains(reply, `"ok":true`), "sealed mkdir in an extra root succeeds, got %q", reply)

	// "/" is never an extra root.
	bridge_fs_set_extra_roots({"/"})
	testing.expect_value(t, len(bridge_fs_extra_roots), 0)
}

// ---- vcs mutations --------------------------------------------------------

@(private = "file")
sealed_vcs_run :: proc(t: ^testing.T, type, frame: string) -> string {
	conn, read_fd, ok := sealed_fake_ws()
	testing.expect(t, ok, "fake ws connection created")
	if !ok do return ""
	defer posix.close(read_fd)
	defer posix.close(posix.FD(conn.socket))
	testing.expect(t, bridge_vcs_handle_command(&conn, type, frame), "vcs command handled")
	return sealed_read_reply(read_fd)
}

@(test)
test_sealed_op_vcs_mutations_need_a_seal_and_use_its_values :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	vcs_save_test_pin_tmp_root()
	repo := vcs_test_make_marker_repo("sealed-op", ".git")
	defer vcs_test_rm(repo)
	root := sealed_canon(repo)

	// Unsealed: every write is refused before git runs.
	for type in ([]string{"vcs_stage", "vcs_unstage", "vcs_revert", "vcs_commit", "vcs_upload", "vcs_push", "vcs_sync", "vcs_pull", "vcs_save_file"}) {
		reply := sealed_vcs_run(t, type, fmt.tprintf(`{{"type":%q,"command_id":"%s","root":%q,"path":"a.txt","message":"m","content":"x"}}`, type, sealed_test_nonce(), repo))
		testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "must be sealed"), "%s unsealed must be refused, got %q", type, reply)
	}

	// Sealed save: the seal names hello.txt, the cleartext names other.txt.
	content := test_fs_write_seal("hello world", TEST_ENC_VAULT_KEY, repo, "hello.txt")
	seal := sealed_test_seal(sealed_test_doc("vcs_save_file", repo, `{"path":"hello.txt"}`))
	reply := sealed_vcs_run(t, "vcs_save_file", fmt.tprintf(`{{"type":"vcs_save_file","command_id":"%s","root":%q,"path":"other.txt","content":%q,"sealed_op":%q}}`, sealed_test_nonce(), repo, content, seal))
	testing.expectf(t, strings.contains(reply, `"ok":true`), "a sealed save succeeds, got %q", reply)
	testing.expect(t, os.exists(fmt.tprintf("%s/hello.txt", root)) && !os.exists(fmt.tprintf("%s/other.txt", root)), "the sealed path was written, the cleartext one was not")

	// A commit seal for another repository is refused.
	seal = sealed_test_seal(sealed_test_doc("vcs_commit", "/tmp", `{"message":"m","amend":false}`))
	reply = sealed_vcs_run(t, "vcs_commit", fmt.tprintf(`{{"type":"vcs_commit","command_id":"%s","root":%q,"message":"m","sealed_op":%q}}`, sealed_test_nonce(), repo, seal))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "different session"), "a seal for another repo is refused, got %q", reply)

	// A repository outside the allowed roots is refused, sealed or not.
	reply = sealed_vcs_run(t, "vcs_upload", fmt.tprintf(`{{"type":"vcs_upload","command_id":"%s","root":"/etc","sealed_op":%q}}`, sealed_test_nonce(), sealed_test_seal(sealed_test_doc("vcs_upload", "/etc", `{}`))))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "outside the allowed root"), "a repo outside the allowed roots is refused, got %q", reply)
}

// F1: shell_set_port takes its port only from a seal bound to the session, and a
// port the bridge itself listens on is refused at set_port and at tunnel_open.
@(test)
test_sealed_op_shell_set_port_needs_a_seal_and_refuses_bridge_ports :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)

	data_dir := fmt.tprintf("/tmp/ham-sealed-port-%d", os.get_pid())
	_ = os.make_directory(data_dir)
	defer vcs_test_rm(data_dir)
	prev_data_dir, prev_local_port := bridge_config.data_dir, bridge_config.local_endpoint_port
	bridge_config.data_dir = data_dir
	bridge_config.local_endpoint_port = 45917
	defer { bridge_config.data_dir = prev_data_dir; bridge_config.local_endpoint_port = prev_local_port }

	SID :: "sh_sealed_port"
	{
		rec := bridge_shell_session_clone(Bridge_Shell_Session{session_id = SID, shell_id = SID, kind = .Server, status = .Running, server_port = 3000}, bridge_shell_session_map_allocator(&bridge_shell_session_map))
		bridge_shell_session_register(&bridge_shell_session_map, &rec)
	}
	defer {
		heap := bridge_shell_session_map_allocator(&bridge_shell_session_map)
		sync.mutex_lock(&bridge_shell_session_map.mu)
		_, gone := delete_key(&bridge_shell_session_map.sessions, SID)
		sync.mutex_unlock(&bridge_shell_session_map.mu)
		bridge_shell_session_free_fields(gone, heap)
	}
	port_of :: proc() -> int {
		s, _ := bridge_shell_session_scalars(&bridge_shell_session_map, SID)
		return s.server_port
	}

	reply := sealed_run_handler(t, bridge_hub_handle_shell_set_port, `{"type":"shell_set_port","session_id":"sh_sealed_port","command_id":"p1","server_port":22}`)
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "must be sealed"), "an unsealed set_port is refused, got %q", reply)
	testing.expect_value(t, port_of(), 3000)

	other := sealed_test_seal(sealed_test_doc("shell_set_port", "sh_other", `{"server_port":8080}`))
	reply = sealed_run_handler(t, bridge_hub_handle_shell_set_port, fmt.tprintf(`{{"type":"shell_set_port","session_id":%q,"command_id":"p2","server_port":8080,"sealed_op":%q}}`, SID, other))
	testing.expectf(t, strings.contains(reply, `"ok":false`), "a seal for another session is refused, got %q", reply)
	testing.expect_value(t, port_of(), 3000)

	owned := sealed_test_seal(sealed_test_doc("shell_set_port", SID, `{"server_port":45917}`))
	reply = sealed_run_handler(t, bridge_hub_handle_shell_set_port, fmt.tprintf(`{{"type":"shell_set_port","session_id":%q,"command_id":"p3","server_port":45917,"sealed_op":%q}}`, SID, owned))
	testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "bridge_owned_port"), "a bridge-owned port is refused even sealed, got %q", reply)
	testing.expect_value(t, port_of(), 3000)

	good := sealed_test_seal(sealed_test_doc("shell_set_port", SID, `{"server_port":8080}`))
	reply = sealed_run_handler(t, bridge_hub_handle_shell_set_port, fmt.tprintf(`{{"type":"shell_set_port","session_id":%q,"command_id":"p4","server_port":22,"sealed_op":%q}}`, SID, good))
	testing.expectf(t, strings.contains(reply, `"ok":true`), "a sealed set_port succeeds, got %q", reply)
	testing.expect_value(t, port_of(), 8080) // from the seal, not the cleartext 22

	// A session record already holding a bridge-owned port (declared at start) is
	// never dialled.
	if updated, ok := bridge_shell_session_set_server_port(&bridge_shell_session_map, SID, 45917); ok {
		bridge_shell_session_snapshot_destroy(&bridge_shell_session_map, updated)
	}
	reply = sealed_run_handler(t, bridge_hub_handle_tunnel_open, fmt.tprintf(`{{"type":"tunnel_open","stream_id":"st_sealed","session_id":%q}}`, SID))
	testing.expectf(t, strings.contains(reply, "bridge_owned_port"), "tunnel_open refuses a bridge-owned port, got %q", reply)

	testing.expect(t, bridge_port_is_bridge_owned(45917))
	testing.expect(t, !bridge_port_is_bridge_owned(0))
}


// Every sealed_op command, sent unsealed through the real Hub command dispatcher, is
// refused for the missing seal: a command classified Sealed without a check fails here.
@(test)
test_sealed_op_every_sealed_command_refuses_an_unsealed_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	bridge_fs_set_extra_roots({"/tmp"})
	defer bridge_fs_set_extra_roots(nil)

	missing := fmt.tprintf("ham_sealed_absent_%s", sealed_test_nonce()[:8])
	for command in SEALED_OP_COMMANDS {
		frame := fmt.tprintf(
			`{{"type":%q,"command_id":"c_%s","session_id":"sh_sealed_absent","request_id":"blk_sealed_absent","agent_instance_id":"inst_x","decision":"allow","root":"/tmp","path":%q,"from":%q,"to":"%s_b","recursive":true,"files":[{{"path":%q,"content":"x"}}],"write":true,"browser_binary":"/bin/sh","mode":"keep_data","purge":false,"server_port":4321,"language":"go","cmd":"gopls","args":"","cwd":"/tmp","message":"m"}}`,
			command, command, missing, missing, missing, missing)
		if command == "permission_decision" {
			testing.expectf(t, !bridge_ext_permission_handle_decision_frame(frame), "%s: an unsealed allow is refused", command)
			continue
		}
		if command == "lsp_start" {
			// Replies go to the session's queue, not the socket: the session must not exist.
			bridge_hub_handle_command(nil, frame)
			testing.expectf(t, !bridge_lsp_session_exists("sh_sealed_absent"), "%s: unsealed start spawned", command)
			continue
		}
		reply := sealed_run_handler(t, bridge_hub_handle_command, frame)
		testing.expectf(t, strings.contains(reply, "must be sealed"), "%s: an unsealed frame must be refused for the missing seal, got %q", command, reply)
	}
	testing.expect(t, !os.exists(fmt.tprintf("/tmp/%s", missing)), "no unsealed command touched the file system")
}

// ---- bridge_update downgrade (R1) -----------------------------------------

@(private = "file")
sealed_read_all :: proc(fd: posix.FD) -> string {
	out := strings.builder_make(context.temp_allocator)
	buf: [8192]byte
	for {
		pfd := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&pfd, 1, 0) <= 0 do break
		n := posix.read(fd, &buf[0], len(buf))
		if n <= 0 do break
		strings.write_string(&out, string(buf[:n]))
	}
	return strings.to_string(out)
}

@(private = "file")
sealed_downgrade_frame :: proc(target: string, sealed := "", command_id := "c_dg") -> string {
	seal := fmt.tprintf(`,"sealed_op":%q`, sealed) if sealed != "" else ""
	return fmt.tprintf(`{{"type":"bridge_update","command_id":%q,"target_version":%q,"download_url":"https://example.invalid/b.tar.gz","sha256":"%s","force":true,"allow_downgrade":true,"drain_timeout_seconds":0%s}}`, command_id, target, strings.repeat("a", 64, context.temp_allocator), seal)
}

// A Hub cannot roll a bridge back to an older signed release: the downgrade and its
// version come from the user's seal. Upgrades need none.
@(test)
test_sealed_op_bridge_update_downgrade_needs_a_seal_for_that_version :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	CURRENT :: "0.5.150"

	// Unsealed, even with the frame's allow_downgrade=true: refused.
	version, allowed, refusal := bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.140"), CURRENT, "v0.5.140")
	testing.expectf(t, !allowed && version == "" && strings.contains(refusal, "must be sealed"), "an unsealed downgrade is refused, got %v %q %q", allowed, version, refusal)

	// Sealed by the device to exactly this version: allowed, and the version is the sealed one.
	sealed := sealed_test_seal(sealed_test_doc(BRIDGE_UPDATE_DOWNGRADE_KIND, SEALED_TEST_BRIDGE, `{"target_version":"0.5.140"}`))
	version, allowed, refusal = bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.140", sealed), CURRENT, "v0.5.140")
	testing.expectf(t, allowed && refusal == "" && version == "0.5.140", "a sealed downgrade installs the sealed version, got %v %q %q", allowed, version, refusal)

	// The Hub swaps the version behind a valid seal: refused.
	sealed = sealed_test_seal(sealed_test_doc(BRIDGE_UPDATE_DOWNGRADE_KIND, SEALED_TEST_BRIDGE, `{"target_version":"0.5.140"}`))
	version, allowed, refusal = bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.100", sealed), CURRENT, "v0.5.100")
	testing.expectf(t, !allowed && strings.contains(refusal, "sealed a downgrade to 0.5.140"), "a version swapped behind the seal is refused, got %v %q", allowed, refusal)

	// A seal without a version, for another operation, or for another bridge: refused.
	for doc in ([]string{
		sealed_test_doc(BRIDGE_UPDATE_DOWNGRADE_KIND, SEALED_TEST_BRIDGE, `{}`),
		sealed_test_doc("bridge_uninstall", SEALED_TEST_BRIDGE, `{"target_version":"0.5.140"}`),
		sealed_test_doc(BRIDGE_UPDATE_DOWNGRADE_KIND, SEALED_TEST_BRIDGE, `{"target_version":"0.5.140"}`, bridge_id = "brg_other"),
	}) {
		version, allowed, refusal = bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.140", sealed_test_seal(doc)), CURRENT, "v0.5.140")
		testing.expectf(t, !allowed && refusal != "", "a mismatched seal is refused, got %v %q for %s", allowed, refusal, doc)
	}
	// A replayed seal (same nonce) is refused.
	once := sealed_test_seal(sealed_test_doc(BRIDGE_UPDATE_DOWNGRADE_KIND, SEALED_TEST_BRIDGE, `{"target_version":"0.5.140"}`))
	_, allowed, _ = bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.140", once), CURRENT, "v0.5.140")
	testing.expect(t, allowed, "first use of a seal is accepted")
	_, allowed, refusal = bridge_update_authorize_from_frame(sealed_downgrade_frame("v0.5.140", once), CURRENT, "v0.5.140")
	testing.expectf(t, !allowed && refusal != "", "a replayed seal is refused, got %q", refusal)

	// Upgrades and a reinstall of the running version need no seal (F3 checks them).
	for target in ([]string{"v0.5.151", "0.5.150", "v0.6.0"}) {
		version, allowed, refusal = bridge_update_authorize_from_frame(sealed_downgrade_frame(target), CURRENT, target)
		testing.expectf(t, refusal == "" && !allowed && version == target, "upgrade to %s is unaffected, got %v %q %q", target, allowed, version, refusal)
	}
}

// Through the real handler: an unsealed downgrade fails before anything is staged.
@(test)
test_sealed_op_bridge_update_unsealed_downgrade_stages_nothing :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)
	data_dir := fmt.tprintf("/tmp/ham_sealed_dg_%s", sealed_test_nonce()[:8])
	defer os.remove_all(data_dir)
	prev_data := bridge_config.data_dir
	bridge_config.data_dir = data_dir
	defer bridge_config.data_dir = prev_data

	conn, read_fd, ok := sealed_fake_ws()
	testing.expect(t, ok, "fake ws connection created")
	if !ok do return
	defer posix.close(read_fd)
	defer posix.close(posix.FD(conn.socket))
	bridge_hub_handle_update_command(&conn, sealed_downgrade_frame("v0.0.1", command_id = fmt.tprintf("cmd_dg_%s", sealed_test_nonce()[:8])))
	reply := sealed_read_all(read_fd)
	testing.expectf(t, strings.contains(reply, `"failed"`) && strings.contains(reply, "must be sealed"), "an unsealed downgrade fails for the missing seal, got %q", reply)
	testing.expect(t, !os.exists(fmt.tprintf("%s/updates", data_dir)), "nothing is staged")
}
