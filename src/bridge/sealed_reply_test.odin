#+build !windows
package main

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

// Sealed replies: file listings and repository reads leave the bridge sealed, so the
// Hub that relays them reads no names, paths, history or contents, and a repository
// outside the allowed roots is never read.

SREPLY_NAME :: "sreply-private-name.txt"
SREPLY_BODY :: "sreply-private-body"
SREPLY_MESSAGE :: "sreply private commit message"

@(private = "file")
sreply_id :: proc() -> string {
	raw: [8]byte
	crypto.rand_bytes(raw[:])
	return string(hex.encode(raw[:], context.temp_allocator))
}

// sreply_run sends one Hub frame to the fs or vcs dispatcher over a socketpair and
// returns the JSON it sent back.
@(private = "file")
sreply_run :: proc(t: ^testing.T, type, frame: string) -> string {
	fds: [2]posix.FD
	if posix.socketpair(.UNIX, .STREAM, posix.Protocol(0), &fds) != .OK {
		testing.fail_now(t, "socketpair")
	}
	conn := ws.Connection{connected = true, socket = net.TCP_Socket(fds[1])}
	defer posix.close(fds[0])
	defer posix.close(fds[1])
	handled := bridge_vcs_handle_command(&conn, type, frame) if strings.has_prefix(type, "vcs_") else bridge_fs_handle_command(&conn, type, frame)
	testing.expectf(t, handled, "%s handled", type)
	buf := make([]byte, 1 << 20, context.temp_allocator)
	n := posix.read(fds[0], raw_data(buf), len(buf))
	if n <= 0 do return ""
	reply := string(buf[:n])
	if brace := strings.index_byte(reply, '{'); brace >= 0 do reply = reply[brace:]
	return strings.clone(reply, context.temp_allocator)
}

// sreply_open asserts reply is a sealed envelope that keeps none of `hidden` in the
// clear, and returns the reply it seals.
@(private = "file")
sreply_open :: proc(t: ^testing.T, reply, type: string, hidden: []string) -> string {
	for h in hidden do testing.expectf(t, !strings.contains(reply, h), "%s leaks %q in the clear: %s", type, h, reply)
	testing.expectf(t, strings.contains(reply, fmt.tprintf(`"type":"%s"`, type)), "%s keeps its routing type: %s", type, reply)
	sealed := extract_json_string(reply, "sealed", "", context.temp_allocator)
	testing.expectf(t, strings.has_prefix(sealed, vault.VAULT_V2_PREFIX), "%s is sealed: %s", type, reply)
	opened, ok := test_decrypt_hex(sealed, FS_TEST_VAULT_KEY, context.temp_allocator)
	testing.expectf(t, ok, "%s opens with the vault key", type)
	return opened
}

@(private = "file")
sreply_locked_vault :: proc() -> (Vault_Status, vault.Vault_Keyring) {
	return .Locked, {}
}

// sreply_git_repo makes a committed git repo at dir holding SREPLY_NAME, then edits
// the file so the worktree has a change.
@(private = "file")
sreply_git_repo :: proc(dir: string) -> bool {
	vcs_test_rm(dir)
	if os.make_directory_all(dir) != nil do return false
	if !vcs_test_git("git", "init", "-q", "-b", "main", dir) do return false
	if !vcs_test_git("git", "-C", dir, "config", "user.email", "test@example.com") do return false
	if !vcs_test_git("git", "-C", dir, "config", "user.name", "Test User") do return false
	vcs_test_write(dir, SREPLY_NAME, SREPLY_BODY + "\n")
	if !vcs_test_git("git", "-C", dir, "add", ".") do return false
	if !vcs_test_git("git", "-C", dir, "commit", "-q", "-m", SREPLY_MESSAGE) do return false
	vcs_test_write(dir, SREPLY_NAME, SREPLY_BODY + "\nsecond line\n")
	return true
}

@(test)
test_sealed_reply_fs_listings_leave_sealed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_fs_test_vault_hook = fs_test_unlocked_vault
	defer bridge_fs_test_vault_hook = nil
	vcs_save_test_pin_tmp_root()
	root := fmt.tprintf("/tmp/ham-sreply-fs-%s", sreply_id())
	testing.expect(t, os.make_directory_all(root) == nil, "made root")
	defer vcs_test_rm(root)
	vcs_test_write(root, SREPLY_NAME, SREPLY_BODY)
	canon := bridge_fs_canonicalize_existing(root)
	defer delete(canon)

	hidden := []string{SREPLY_NAME, "sreply-private", canon}
	list := sreply_run(t, "fs_list_dir", fmt.tprintf(`{{"type":"fs_list_dir","command_id":"%s","root":%q,"path":""}}`, sreply_id(), root))
	opened := sreply_open(t, list, "fs_list_dir_result", hidden)
	testing.expectf(t, strings.contains(opened, SREPLY_NAME) && strings.contains(opened, `"ok":true`), "the listing opens to the entries: %s", opened)
	testing.expect(t, strings.contains(list, `"ok":true`), "ok stays in the clear")

	// The path names a file the Hub already asked about; the reply still seals what
	// the bridge resolved it to.
	stat := sreply_run(t, "fs_stat", fmt.tprintf(`{{"type":"fs_stat","command_id":"%s","root":%q,"path":"x/../%s"}}`, sreply_id(), root, SREPLY_NAME))
	opened = sreply_open(t, stat, "fs_stat_result", {canon})
	testing.expectf(t, strings.contains(opened, `"exists":true`), "stat opens to the result: %s", opened)

	find := sreply_run(t, "fs_find_files", fmt.tprintf(`{{"type":"fs_find_files","command_id":"%s","root":%q,"query":"priv"}}`, sreply_id(), root))
	opened = sreply_open(t, find, "fs_find_files_result", hidden)
	testing.expectf(t, strings.contains(opened, SREPLY_NAME), "find opens to the matches: %s", opened)

	// Text search: which files hold a Hub-chosen string is as private as the lines.
	grep := sreply_run(t, "fs_grep", fmt.tprintf(`{{"type":"fs_grep","command_id":"%s","root":%q,"query":"private-body"}}`, sreply_id(), root))
	opened = sreply_open(t, grep, "fs_grep_result", {SREPLY_NAME, SREPLY_BODY, canon})
	testing.expectf(t, strings.contains(opened, SREPLY_NAME) && strings.contains(opened, `"line_number":1`), "grep opens to the match: %s", opened)
	testing.expectf(t, !strings.contains(opened, SREPLY_BODY), "the matched line stays sealed inside: %s", opened)

	// Locked vault: fail closed, with the reason and nothing else.
	bridge_fs_test_vault_hook = sreply_locked_vault
	locked := sreply_run(t, "fs_list_dir", fmt.tprintf(`{{"type":"fs_list_dir","command_id":"%s","root":%q,"path":""}}`, sreply_id(), root))
	testing.expectf(t, strings.contains(locked, `"ok":false`) && strings.contains(locked, "vault_locked") && !strings.contains(locked, SREPLY_NAME) && !strings.contains(locked, `"sealed"`), "a locked vault sends no listing: %s", locked)
}

@(test)
test_sealed_reply_vcs_reads_leave_sealed :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_fs_test_vault_hook = fs_test_unlocked_vault
	defer bridge_fs_test_vault_hook = nil
	vcs_save_test_pin_tmp_root()
	repo := fmt.tprintf("/tmp/ham-sreply-git-%s", sreply_id())
	defer vcs_test_rm(repo)
	if !sreply_git_repo(repo) {
		testing.fail_now(t, "git repo setup failed")
	}

	hidden := []string{SREPLY_NAME, SREPLY_BODY, SREPLY_MESSAGE, "second line"}
	files := sreply_run(t, "vcs_files", fmt.tprintf(`{{"type":"vcs_files","command_id":"%s","root":%q}}`, sreply_id(), repo))
	opened := sreply_open(t, files, "vcs_files_result", hidden)
	testing.expectf(t, strings.contains(opened, SREPLY_NAME), "vcs_files opens to the changed file: %s", opened)

	// vcs_diff names its file in the request, so only what the bridge read is checked.
	diff := sreply_run(t, "vcs_diff", fmt.tprintf(`{{"type":"vcs_diff","command_id":"%s","root":%q,"path":%q}}`, sreply_id(), repo, SREPLY_NAME))
	opened = sreply_open(t, diff, "vcs_diff_result", {SREPLY_BODY, "second line"})
	testing.expectf(t, strings.contains(opened, "second line"), "vcs_diff opens to the hunks: %s", opened)

	log := sreply_run(t, "vcs_log", fmt.tprintf(`{{"type":"vcs_log","command_id":"%s","root":%q}}`, sreply_id(), repo))
	opened = sreply_open(t, log, "vcs_log_result", hidden)
	testing.expectf(t, strings.contains(opened, SREPLY_MESSAGE), "vcs_log opens to the history: %s", opened)

	cdiff := sreply_run(t, "vcs_commit_diff", fmt.tprintf(`{{"type":"vcs_commit_diff","command_id":"%s","root":%q,"base_ref":"HEAD"}}`, sreply_id(), repo))
	opened = sreply_open(t, cdiff, "vcs_commit_diff_result", hidden)
	testing.expectf(t, strings.contains(opened, "second line"), "vcs_commit_diff opens to the hunks: %s", opened)

	cfiles := sreply_run(t, "vcs_commit_diff", fmt.tprintf(`{{"type":"vcs_commit_diff","command_id":"%s","root":%q,"base_ref":"HEAD","list_files":true}}`, sreply_id(), repo))
	opened = sreply_open(t, cfiles, "vcs_commit_diff_result", hidden)
	testing.expectf(t, strings.contains(opened, SREPLY_NAME), "the commit file list opens to the files: %s", opened)

	// vcs_show_file seals its content field (task fetch relays the token to ham-ctl).
	show := sreply_run(t, "vcs_show_file", fmt.tprintf(`{{"type":"vcs_show_file","command_id":"%s","root":%q,"rev":"HEAD","path":%q}}`, sreply_id(), repo, SREPLY_NAME))
	testing.expectf(t, strings.contains(show, `"ok":true`) && !strings.contains(show, SREPLY_BODY), "show_file content is not in the clear: %s", show)
	content := extract_json_string(show, "content", "", context.temp_allocator)
	body, ok := test_decrypt_hex(content, FS_TEST_VAULT_KEY, context.temp_allocator)
	testing.expectf(t, ok && body == SREPLY_BODY + "\n", "show_file content opens to the file at HEAD, got %q", body)

	bridge_fs_test_vault_hook = sreply_locked_vault
	show = sreply_run(t, "vcs_show_file", fmt.tprintf(`{{"type":"vcs_show_file","command_id":"%s","root":%q,"rev":"HEAD","path":%q}}`, sreply_id(), repo, SREPLY_NAME))
	testing.expectf(t, strings.contains(show, "vault_locked") && !strings.contains(show, SREPLY_BODY), "a locked vault sends no content: %s", show)
	log = sreply_run(t, "vcs_log", fmt.tprintf(`{{"type":"vcs_log","command_id":"%s","root":%q}}`, sreply_id(), repo))
	testing.expectf(t, strings.contains(log, "vault_locked") && !strings.contains(log, SREPLY_MESSAGE), "a locked vault sends no history: %s", log)
}

@(test)
test_sealed_reply_vcs_reads_outside_allowed_roots_are_refused :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	bridge_fs_test_vault_hook = fs_test_unlocked_vault
	defer bridge_fs_test_vault_hook = nil
	vcs_save_test_pin_tmp_root()
	// A real repository outside fs_root (/tmp here), the run dirs and the extra roots.
	home := os.get_env_alloc("HOME", context.temp_allocator)
	outside := fmt.tprintf("%s/.cache/heimdall-tests/sreply_outside_%s", home, sreply_id())
	defer vcs_test_rm(outside)
	if !sreply_git_repo(outside) {
		testing.fail_now(t, "git repo setup failed")
	}
	_, allowed := bridge_fs_effective_root(outside)
	testing.expect(t, !allowed, "the repository is outside every allowed root")

	for type in ([]string{"vcs_capabilities", "vcs_status", "vcs_files", "vcs_diff", "vcs_log", "vcs_commit_diff", "vcs_workspaces", "vcs_show_file"}) {
		for root in ([]string{outside, " ", ""}) {
			frame := fmt.tprintf(`{{"type":%q,"command_id":"%s","root":%q,"path":%q,"rev":"HEAD","base_ref":"HEAD"}}`, type, sreply_id(), root, SREPLY_NAME)
			reply := sreply_run(t, type, frame)
			testing.expectf(t, strings.contains(reply, `"ok":false`) && strings.contains(reply, "outside the allowed root"), "%s at root %q must be refused, got %s", type, root, reply)
			testing.expectf(t, !strings.contains(reply, SREPLY_BODY) && !strings.contains(reply, SREPLY_MESSAGE) && !strings.contains(reply, `"sealed"`), "%s read nothing: %s", type, reply)
		}
	}
	list := sreply_run(t, "fs_list_dir", fmt.tprintf(`{{"type":"fs_list_dir","command_id":"%s","root":%q,"path":""}}`, sreply_id(), outside))
	testing.expectf(t, strings.contains(list, `"ok":false`) && strings.contains(list, "path_outside_root") && !strings.contains(list, SREPLY_NAME), "a listing outside the roots is refused: %s", list)
}
