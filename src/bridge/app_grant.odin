package main

// Standing app grants (docs/app-grants.md): the owner lets this bridge prepare and run one app
// environment unattended, the app and its scripts alike. A grant arrives once, sealed like a shell enc_spec and through the same
// checks, and is kept only on this bridge. The Hub is trusted (docs/app-grants.md): it keeps a flag, and
// nothing here stops a hostile one from having a forged grant sealed. Code and commands come from the grant and the checkout. What runs under
// a grant is in app_session.odin.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import ws "odin_test:lib/ws"
import vault "odin_test:lib/vault"

APP_GRANT_OP_PUT :: "app_grant"
APP_GRANT_OP_REMOVE :: "app_grant_remove"
APP_GRANT_FILE_MAX :: 16 * 1024

// App_Grant is also the stored file.
App_Grant :: struct {
	version:       int,
	bridge_id:     string,
	app_id:        string,
	env_id:        string,
	project_id:    string,
	project_path:  string, // top level of the owner's checkout on this bridge
	manifest_path: string,
	ref_kind:      string, // "branch" or "tag"
	ref:           string,
}

// App_Grant_Request is what the Hub asked to run. An empty project_id means "not stated".
App_Grant_Request :: struct {
	app_id, env_id, project_id: string,
}

App_Grant_Error :: enum {
	None,
	Vault_Locked,
	Bad_Seal,    // not sealed, another vault, or it does not authenticate
	Stale_Epoch, // sealed before the vault key was rotated
	Wrong_Target, // another bridge, bridge process, environment or command kind
	Expired,     // too old, or already used
	Invalid,     // unknown, missing or invalid field
	Missing,     // never granted, or removed
	Mismatch,    // the stored grant is for something else
	Unreadable,  // the stored grant is damaged or not private
	Store_Failed,
}

// Codes are stable; the UI shows them.
@(rodata) APP_GRANT_ERROR_CODES := [App_Grant_Error]string {
	.None = "", .Vault_Locked = "vault_locked", .Bad_Seal = "grant_bad_seal", .Stale_Epoch = "grant_stale_epoch",
	.Wrong_Target = "grant_wrong_target", .Expired = "grant_expired", .Invalid = "grant_invalid", .Missing = "grant_missing",
	.Mismatch = "grant_mismatch", .Unreadable = "grant_unreadable", .Store_Failed = "grant_store_failed",
}

@(private = "file")
app_grant_mutex: sync.Mutex

// Outside <data_dir>/apps, whose entries are app ids.
@(private = "file")
grant_path :: proc(data_dir, env_id: string) -> string {
	return bridge_app_join(data_dir, "/app-grants/", env_id, ".json")
}

app_grant_release :: proc(g: ^App_Grant) -> Bridge_App_Release {
	return {.Tag if g.ref_kind == "tag" else .Branch, g.ref}
}

@(private = "file")
grant_valid :: proc(g: ^App_Grant) -> bool {
	if g.version != 1 || g.bridge_id == "" || !bridge_app_id_valid(g.app_id) || !bridge_app_id_valid(g.env_id) || !bridge_app_id_valid(g.project_id) do return false
	if g.ref_kind != "branch" && g.ref_kind != "tag" do return false
	return bridge_app_project_path_valid(g.project_path) && bridge_app_manifest_path_valid(g.manifest_path) &&
		bridge_app_ref_valid(g.ref, pattern = g.ref_kind == "tag")
}

// app_fields_exact: an object with exactly these members, each a string except the integers named.
app_fields_exact :: proc(text: string, strings_of, integers: []string) -> (object: json.Object, ok: bool) {
	// A raw NUL ends the core tokenizer early.
	if strings.index_byte(text, 0) >= 0 do return
	parser := json.make_parser(transmute([]byte)text, .JSON, true, context.temp_allocator)
	value, err := json.parse_value(&parser)
	if err != nil || parser.curr_token.kind != .EOF do return
	object = value.(json.Object) or_return
	if len(object) != len(strings_of) + len(integers) do return
	for name in strings_of do _ = object[name].(json.String) or_return
	for name in integers do _ = object[name].(json.Integer) or_return
	return object, true
}

App_Grant_Op :: struct {
	remove: bool,
	grant:  App_Grant, // only app_id and env_id for a removal
}

// app_grant_open authenticates a sealed grant or removal with the checks every enc_spec gets:
// current epoch, then binding, then freshness. The binding's session is the environment id and
// its kind is the operation, so a shell spec is never a grant and a grant is never a shell.
app_grant_open :: proc(sealed, kind, env_id: string, kr: ^vault.Vault_Keyring, bridge_id, boot_id: string, now_ms: i64) -> (op: App_Grant_Op, err: App_Grant_Error) {
	if kr == nil do return {}, .Vault_Locked
	op.remove = kind == APP_GRANT_OP_REMOVE
	if !op.remove && kind != APP_GRANT_OP_PUT do return {}, .Invalid
	if len(sealed) > APP_GRANT_FILE_MAX do return {}, .Invalid
	if _, epoch, _, res := vault.envelope_header(sealed); res == .Ok && epoch < kr.current_epoch do return {}, .Stale_Epoch
	text, opened := bridge_open_current_epoch_token(sealed, kr, context.temp_allocator)
	if !opened do return {}, .Bad_Seal

	binding := []string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id"}
	scope := []string{"project_id", "project_path", "manifest_path", "ref_kind", "ref"}
	names := make([dynamic]string, context.temp_allocator)
	append(&names, ..binding)
	if !op.remove do append(&names, ..scope)
	o, exact := app_fields_exact(text, names[:], {"timestamp"})
	if !exact do return {}, .Invalid
	get :: proc(o: json.Object, name: string) -> string {
		s, _ := o[name].(json.String)
		return string(s)
	}
	spec := Bridge_Shell_Enc_Spec{bridge_id = get(o, "bridge_id"), session_id = get(o, "session_id"), kind = get(o, "kind"), boot_id = get(o, "boot_id")}
	if bridge_enc_spec_check_binding(spec, bridge_id, env_id, kind, boot_id) != "" do return {}, .Wrong_Target
	op.grant = {version = 1, bridge_id = bridge_id, app_id = get(o, "app_id"), env_id = env_id}
	if !op.remove {
		op.grant.project_id, op.grant.project_path = get(o, "project_id"), get(o, "project_path")
		op.grant.manifest_path = get(o, "manifest_path")
		op.grant.ref_kind, op.grant.ref = get(o, "ref_kind"), get(o, "ref")
		if !grant_valid(&op.grant) do return {}, .Invalid
	} else if !bridge_app_id_valid(op.grant.app_id) || !bridge_app_id_valid(env_id) do return {}, .Invalid
	if bridge_enc_spec_check_fresh(i64(o["timestamp"].(json.Integer)), get(o, "nonce"), now_ms) != "" do return {}, .Expired
	return op, .None
}

// app_grant_apply stores a grant (replacing the earlier one) or removes it.
app_grant_apply :: proc(data_dir: string, op: ^App_Grant_Op) -> App_Grant_Error {
	sync.mutex_guard(&app_grant_mutex)
	path := grant_path(data_dir, op.grant.env_id)
	if op.remove {
		if err := os.remove(path); err != nil && err != .Not_Exist do return .Store_Failed
		return .None
	}
	bytes, err := json.marshal(op.grant, allocator = context.temp_allocator)
	if err != nil || !bridge_retry_atomic_write(path, bytes) do return .Store_Failed
	return .None
}

// app_grant_lookup returns the grant in force, or why there is none. Strings use the temp
// allocator. It reads the file every time, so a removal takes effect at once.
app_grant_lookup :: proc(data_dir, bridge_id: string, want: App_Grant_Request) -> (g: App_Grant, err: App_Grant_Error) {
	if !bridge_app_id_valid(want.app_id) || !bridge_app_id_valid(want.env_id) do return {}, .Invalid
	sync.mutex_guard(&app_grant_mutex)
	path := grant_path(data_dir, want.env_id)
	info, stat_err := os.lstat(path, context.temp_allocator)
	if stat_err == .Not_Exist do return {}, .Missing
	if stat_err != nil || info.type != .Regular || info.size > APP_GRANT_FILE_MAX do return {}, .Unreadable
	when ODIN_OS != .Windows {
		// Windows relies on the ACL inherited from the user's profile.
		if info.mode & {.Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other} != {} do return {}, .Unreadable
	}
	raw, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil do return {}, .Unreadable
	names := []string{"bridge_id", "app_id", "env_id", "project_id", "project_path", "manifest_path", "ref_kind", "ref"}
	if _, exact := app_fields_exact(string(raw), names, {"version"}); !exact do return {}, .Unreadable
	if json.unmarshal(raw, &g, .JSON, context.temp_allocator) != nil || !grant_valid(&g) do return {}, .Unreadable
	if g.bridge_id != bridge_id || g.app_id != want.app_id || g.env_id != want.env_id do return {}, .Mismatch
	if want.project_id != "" && want.project_id != g.project_id do return {}, .Mismatch
	return g, .None
}

// app_grant_commit resolves the commit to run under a grant. Repository, ref rule and manifest
// path come from the grant; `commit` is the Hub's wish ("" for the newest) and must belong to the
// rule on origin now. `commit` in the result belongs to the caller.
app_grant_commit :: proc(data_dir: string, g: ^App_Grant, commit := "") -> (resolved: string, err: Bridge_App_Error) {
	source := Bridge_App_Source{data_dir, g.app_id, g.project_path, g.manifest_path}
	return bridge_app_release_commit(source, app_grant_release(g), commit)
}

// bridge_hub_handle_app_grant_op is the app_grant_op command: {command_id, kind, env_id, sealed}.
bridge_hub_handle_app_grant_op :: proc(conn: ^ws.Connection, text: string) {
	cmd: struct {command_id, kind, env_id, sealed: string}
	err := App_Grant_Error.Invalid
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		status, kr := bridge_vault_status_and_key()
		defer vault.keyring_wipe(&kr)
		op: App_Grant_Op
		op, err = app_grant_open(cmd.sealed, cmd.kind, cmd.env_id, &kr if status == .Unlocked else nil, bridge_config.daemon_id, bridge_unseal_boot_id(), bridge_now_unix_ms())
		if err == .None do err = app_grant_apply(bridge_config.data_dir, &op)
	}
	if err != .None do fmt.printfln("bridge app grant refused: %s", APP_GRANT_ERROR_CODES[err])
	app_reply(conn, struct {type, command_id: string, ok: bool, error: Bridge_Result_Error}{"app_grant_op_result", cmd.command_id, err == .None, app_error(APP_GRANT_ERROR_CODES[err])})
}
