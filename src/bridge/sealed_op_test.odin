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
	return test_vault_seal(doc, key, 1, context.temp_allocator)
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
			testing.expectf(t, authority == .Sealed || authority == .Exempt || reason == READ_ONLY_GIT, "%q may spawn a process but is classed read-only", command_type)
		}
		if authority == .Exempt do testing.expectf(t, strings.has_prefix(reason, "F") || strings.contains(reason, "residual risk"), "exempt %q must name its owner, got %q", command_type, reason)
	}
	for required in ([]string{
		"lsp_start", "fs_delete", "fs_move", "fs_create_file", "fs_make_dir", "fs_write_file", "fs_batch_write",
		"vcs_commit", "vcs_revert", "vcs_stage", "vcs_unstage", "vcs_save_file", "vcs_push", "vcs_pull", "vcs_upload", "vcs_sync",
		"shell_set_port", "browser_config", "bridge_uninstall", "permission_decision",
	}) {
		authority, _ := bridge_command_authority(required)
		testing.expectf(t, authority == .Sealed, "%q must be sealed", required)
	}
}
