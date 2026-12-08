package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import vault "odin_test:lib/vault"

@(private = "file")
BOOT :: "00112233445566778899aabbccddeeff"
@(private = "file")
NOW :: i64(1_900_000_000_000)

@(private = "file")
keyring :: proc(t: ^testing.T, epoch: u32 = 2) -> vault.Vault_Keyring {
	key: [32]byte
	for &b, i in key do b = byte(i) + byte(epoch)
	kr, ok := vault.keyring_from_single_key("usr_grant", vault.Vault_Id{0 = 7}, epoch, key[:])
	testing.expect(t, ok)
	return kr
}

@(private = "file")
fields :: proc(kind := APP_GRANT_OP_PUT, nonce := "") -> map[string]json.Value {
	@(static) count: int
	count += 1
	m := make(map[string]json.Value, context.temp_allocator)
	m["bridge_id"], m["session_id"], m["kind"], m["boot_id"] = json.String("brg_a"), json.String("env_a"), json.String(kind), json.String(BOOT)
	m["timestamp"] = json.Integer(NOW)
	m["nonce"] = json.String(nonce if nonce != "" else fmt.tprintf("app-grant-test-nonce-%d-%d-%p", os.get_pid(), count, &m))
	m["app_id"] = json.String("app_a")
	if kind == APP_GRANT_OP_REMOVE do return m
	m["project_id"], m["project_path"], m["manifest_path"] = json.String("prj_a"), json.String("/home/o/photos"), json.String(".ninjy/apps/photos.json")
	m["ref_kind"], m["ref"] = json.String("branch"), json.String("main")
	return m
}

@(private = "file")
seal :: proc(t: ^testing.T, kr: ^vault.Vault_Keyring, m: map[string]json.Value) -> string {
	bytes, err := json.marshal(m, allocator = context.temp_allocator)
	token, ok := vault.seal_command(bytes, kr, context.temp_allocator)
	testing.expect(t, err == nil && ok)
	return token
}

@(private = "file")
try :: proc(t: ^testing.T, kr: ^vault.Vault_Keyring, m: map[string]json.Value, want: App_Grant_Error, kind := APP_GRANT_OP_PUT, loc := #caller_location) -> App_Grant_Op {
	op, err := app_grant_open(seal(t, kr, m), kind, "env_a", kr, "brg_a", BOOT, NOW)
	testing.expect_value(t, err, want, loc)
	return op
}

@(private = "file")
data_dir :: proc(name: string) -> string {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-grant-%s-%d", os.get_env("HOME", context.temp_allocator), name, os.get_pid())
	vcs_test_rm(dir)
	return dir
}

@(test)
test_app_grant_open_checks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	kr := keyring(t)
	op := try(t, &kr, fields(), .None)
	testing.expect_value(t, op.grant, App_Grant{1, "brg_a", "app_a", "env_a", "prj_a", "/home/o/photos", ".ninjy/apps/photos.json", "branch", "main"})

	// Binding: another bridge, environment, operation, or an earlier bridge process.
	for name in ([]string{"bridge_id", "session_id", "kind", "boot_id"}) {
		m := fields()
		m[name] = json.String("other")
		try(t, &kr, m, .Wrong_Target)
	}
	m := fields()
	m["kind"] = json.String("run") // a shell spec
	try(t, &kr, m, .Wrong_Target)
	try(t, &kr, fields(), .Invalid, kind = "run")
	try(t, &kr, fields(), .Invalid, kind = APP_GRANT_OP_REMOVE) // a grant is not a removal

	// Freshness: too old, too new, and once only.
	for ts in ([]i64{NOW - 61_000, NOW + 61_000, 0}) {
		m = fields()
		m["timestamp"] = json.Integer(ts)
		try(t, &kr, m, .Expired)
	}
	m = fields()
	try(t, &kr, m, .None)
	try(t, &kr, m, .Expired)
	m = fields(nonce = "short")
	try(t, &kr, m, .Expired)

	// Exactly the known fields, with valid values.
	m = fields()
	m["cmd"] = json.String("sh")
	try(t, &kr, m, .Invalid)
	m = fields()
	m["app_kind"] = json.String("app") // one grant covers the app and its scripts
	try(t, &kr, m, .Invalid)
	for name in ([]string{"project_id", "project_path", "manifest_path", "ref_kind", "ref", "app_id", "nonce", "timestamp"}) {
		m = fields()
		delete_key(&m, name)
		try(t, &kr, m, .Invalid)
		m[name] = json.Boolean(true)
		try(t, &kr, m, .Invalid)
	}
	bad := [][2]string{{"project_id", ""}, {"project_path", "photos"}, {"project_path", "/a/../b"}, {"manifest_path", "app.json"}, {"ref_kind", "commit"}, {"ref", ""}, {"ref", "--upload-pack=x"}, {"ref", "ma*"}, {"app_id", "../x"}}
	for change in bad {
		m = fields()
		m[change[0]] = json.String(change[1])
		try(t, &kr, m, .Invalid)
	}

	// The seal: locked, plaintext, changed, another vault, an older key.
	token := seal(t, &kr, fields())
	open :: proc(token: string, kr: ^vault.Vault_Keyring) -> App_Grant_Error {
		_, err := app_grant_open(token, APP_GRANT_OP_PUT, "env_a", kr, "brg_a", BOOT, NOW)
		return err
	}
	testing.expect_value(t, open(token, nil), App_Grant_Error.Vault_Locked)
	testing.expect_value(t, open(`{"app_id":"app_a"}`, &kr), App_Grant_Error.Bad_Seal)
	last := token[len(token) - 8]
	changed := strings.concatenate({token[:len(token) - 8], "B" if last == 'A' else "A", token[len(token) - 7:]})
	testing.expect_value(t, open(changed, &kr), App_Grant_Error.Bad_Seal)
	other := kr
	other.vault_id[0] = 9
	testing.expect_value(t, open(token, &other), App_Grant_Error.Bad_Seal)
	rotated := keyring(t, 3)
	testing.expect_value(t, open(token, &rotated), App_Grant_Error.Stale_Epoch)
	for code, i in APP_GRANT_ERROR_CODES do testing.expect(t, (code == "") == (i == .None))
}

@(test)
test_app_grant_store_lookup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := data_dir("store")
	defer vcs_test_rm(dir)
	kr := keyring(t)
	want := App_Grant_Request{app_id = "app_a", env_id = "env_a", project_id = "prj_a"}
	look :: proc(t: ^testing.T, dir: string, want: App_Grant_Request, err: App_Grant_Error, bridge := "brg_a", loc := #caller_location) -> App_Grant {
		g, got := app_grant_lookup(dir, bridge, want)
		testing.expect_value(t, got, err, loc)
		return g
	}
	look(t, dir, want, .Missing)
	op := try(t, &kr, fields(), .None)
	testing.expect_value(t, app_grant_apply(dir, &op), App_Grant_Error.None)
	// Every lookup reads the file, so this is also what a restarted bridge sees.
	testing.expect_value(t, look(t, dir, want, .None), op.grant)
	look(t, dir, {app_id = "app_a", env_id = "env_a"}, .None)
	look(t, dir, {app_id = "app_a", env_id = "env_b"}, .Missing)
	look(t, dir, {app_id = "app_b", env_id = "env_a"}, .Mismatch)
	look(t, dir, {app_id = "app_a", env_id = "env_a", project_id = "prj_b"}, .Mismatch)
	look(t, dir, want, .Mismatch, bridge = "brg_b")
	look(t, dir, {app_id = "app_a", env_id = "../env_a"}, .Invalid)

	path := bridge_app_join(dir, "/app-grants/env_a.json")
	when ODIN_OS != .Windows {
		info, err := os.lstat(path, context.temp_allocator)
		testing.expect(t, err == nil && info.mode == {.Read_User, .Write_User}, "the file is private")
		testing.expect(t, os.chmod(path, {.Read_User, .Write_User, .Read_Group}) == nil)
		look(t, dir, want, .Unreadable)
		testing.expect(t, os.chmod(path, {.Read_User, .Write_User}) == nil)
	}

	// Sending again replaces.
	m := fields()
	m["ref"] = json.String("release")
	again := try(t, &kr, m, .None)
	testing.expect_value(t, app_grant_apply(dir, &again), App_Grant_Error.None)
	testing.expect_value(t, look(t, dir, want, .None).ref, "release")

	// Removing revokes; removing twice is fine; the used grant cannot be sent again.
	gone := try(t, &kr, fields(APP_GRANT_OP_REMOVE), .None, kind = APP_GRANT_OP_REMOVE)
	for _ in 0 ..< 2 do testing.expect_value(t, app_grant_apply(dir, &gone), App_Grant_Error.None)
	look(t, dir, want, .Missing)
	try(t, &kr, m, .Expired)

	good, _ := json.marshal(op.grant, allocator = context.temp_allocator)
	for text in ([]string{"", "{", "[]", "{}", strings.concatenate({string(good[:len(good) - 1]), `,"cmd":"sh"}`}), strings.concatenate({string(good), "\x00"}), strings.concatenate({string(good), "{}"})}) {
		testing.expect(t, bridge_retry_atomic_write(path, transmute([]byte)text))
		look(t, dir, want, .Unreadable)
	}
	testing.expect(t, bridge_retry_atomic_write(path, good))
	look(t, dir, want, .None)
}

@(test)
test_app_grant_commit_stays_in_the_granted_rule :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := data_dir("commit")
	defer vcs_test_rm(dir)
	origin, project, data := bridge_app_join(dir, "/origin.git"), bridge_app_join(dir, "/project"), bridge_app_join(dir, "/data")
	_ = os.make_directory_all(project)
	git :: proc(t: ^testing.T, dir: string, args: ..string, loc := #caller_location) -> string {
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "git", "-C", dir, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false")
		append(&argv, ..args)
		state, out, errs, err := os.process_exec({command = argv[:]}, context.temp_allocator)
		testing.expectf(t, err == nil && state.success, "git %v: %s", args, string(errs), loc = loc)
		return strings.trim_space(string(out))
	}
	commit :: proc(t: ^testing.T, project, message: string) -> string {
		git(t, project, "commit", "-q", "--allow-empty", "-m", message)
		return git(t, project, "rev-parse", "HEAD")
	}
	check :: proc(t: ^testing.T, data: string, g: ^App_Grant, wanted, want, code: string, loc := #caller_location) {
		got, err := app_grant_commit(data, g, wanted)
		testing.expectf(t, got == want && err.code == code, "got %q %q (%s)", got, err.code, err.message, loc = loc)
		bridge_app_error_destroy(err)
	}
	git(t, dir, "init", "-q", "--bare", "-b", "main", origin)
	git(t, dir, "init", "-q", "-b", "main", project)
	git(t, project, "remote", "add", "origin", origin)
	_ = os.make_directory_all(bridge_app_join(project, "/.ninjy/apps"))
	testing.expect(t, os.write_entire_file(bridge_app_join(project, "/.ninjy/apps/a.json"), `{"version":1,"name":"A","processes":{"web":{"run":"./run","role":"web"}}}`) == nil)
	git(t, project, "add", "-A")
	one := commit(t, project, "one")
	two := commit(t, project, "two")
	git(t, project, "push", "-q", "origin", "main")
	git(t, project, "checkout", "-q", "-b", "side", one)
	side := commit(t, project, "side")
	git(t, project, "push", "-q", "origin", "side")
	git(t, project, "tag", "v1", one)
	git(t, project, "push", "-q", "origin", "v1")

	g := App_Grant{1, "brg_a", "app_a", "env_a", "prj_a", project, ".ninjy/apps/a.json", "branch", "main"}
	check(t, data, &g, "", two, "")
	check(t, data, &g, one, one, "")
	check(t, data, &g, side, "", "commit_not_published")
	check(t, data, &g, strings.repeat("a", 40), "", "commit_not_published")
	check(t, data, &g, "main", "", "invalid_commit")

	// A commit prepared under an earlier grant is refused once the rule no longer contains it.
	code, prepare_err := bridge_app_prepare_published({data, "app_a", project, ".ninjy/apps/a.json"}, app_grant_release(&g), two)
	testing.expect(t, prepare_err.code == "", prepare_err.message)
	bridge_app_code_destroy(&code)
	g.ref = "side"
	check(t, data, &g, "", side, "")
	check(t, data, &g, two, "", "commit_not_published")
	g.ref_kind, g.ref = "tag", "v*"
	check(t, data, &g, "", one, "")
	check(t, data, &g, two, "", "commit_not_published")
	// A rewritten branch takes the commit away.
	git(t, project, "push", "-q", "--force", "origin", "side:main")
	g.ref_kind, g.ref = "branch", "main"
	check(t, data, &g, two, "", "commit_not_published")
	// No origin: refused, never guessed.
	vcs_test_rm(origin)
	check(t, data, &g, one, "", "fetch_failed")
}
