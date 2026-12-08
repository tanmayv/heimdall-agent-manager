package main

// App data (docs/app-data.md): the owner's secrets, opened only for a start, and volumes, the durable
// directories <data_dir>/apps/<app>/<env>/volumes/<name> outside every checkout.
//
// The Hub passes secrets on as ciphertext and cannot say what one is for: the sealed document names
// its app, environment and secret, and reusing one elsewhere needs a reference the owner sealed too.

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import app_manifest "odin_test:lib/app_manifest"
import vault "odin_test:lib/vault"
import ws "odin_test:lib/ws"

// ── Secrets ─────────────────────────────────────────────────────────────────

// app_secrets_open returns the value of every declared secret, or a code and the secret it is about.
// A stored secret may be older than the vault's current key. The values are temp; the caller wipes
// them with app_secrets_wipe.
app_secrets_open :: proc(start: ^App_Start, names: []string, kr: ^vault.Vault_Keyring) -> (values: [][2]string, code, about: string) {
	list := make([dynamic][2]string, context.temp_allocator)
	for name in names {
		sent: ^contracts.App_Secret_Wire
		for &secret in start.secrets do if secret.name == name do sent = &secret
		value: string
		code = "app_secrets_unavailable"
		if sent != nil do value, code = app_secret_open(start, sent, kr)
		if code != "" {
			app_secrets_wipe(list[:])
			return nil, code, name
		}
		append(&list, [2]string{name, value})
	}
	return list[:], "", ""
}

app_secrets_wipe :: proc(values: [][2]string) {
	for pair in values do crypto.zero_explicit(raw_data(pair[1]), len(pair[1]))
}

@(private = "file")
app_secret_open :: proc(start: ^App_Start, sent: ^contracts.App_Secret_Wire, kr: ^vault.Vault_Keyring) -> (value, code: string) {
	if kr == nil do return "", "vault_locked"
	app_id, env_id, name := start.app_id, start.env_id, sent.name
	if sent.reference != "" {
		reference: contracts.App_Secret_Reference_Document
		reference, code = app_sealed_document(sent.reference, contracts.APP_SECRET_REFERENCE_DOCUMENT, contracts.App_Secret_Reference_Document, kr)
		if code != "" do return
		if reference.app_id != app_id || reference.env_id != env_id || reference.name != name do return "", "secret_unreadable"
		app_id, env_id, name = reference.from_app_id, reference.from_env_id, reference.from_name
	}
	secret: contracts.App_Secret_Document
	secret, code = app_sealed_document(sent.sealed, contracts.APP_SECRET_DOCUMENT, contracts.App_Secret_Document, kr)
	if code != "" do return
	if secret.app_id != app_id || secret.env_id != env_id || secret.name != name ||
	   len(secret.value) > app_manifest.VALUE_MAX_BYTES || strings.index_byte(secret.value, 0) >= 0 {
		crypto.zero_explicit(raw_data(secret.value), len(secret.value))
		return "", "secret_unreadable" // an environment variable holds no NUL
	}
	return secret.value, ""
}

// app_sealed_document opens a stored document whose members are exactly the string fields of T.
@(private = "file")
app_sealed_document :: proc(sealed, type: string, $T: typeid, kr: ^vault.Vault_Keyring) -> (document: T, code: string) {
	// Stored secrets carry the command label, so the agent vault service can never
	// open one; any held epoch reads it. A secret stored before the command label
	// existed is content-labelled and stays readable until it is set again.
	text, res := vault.open_command(sealed, kr, 0, context.temp_allocator)
	if res == .Auth_Failed do text, res = vault.open(sealed, kr, context.temp_allocator)
	if res == .Unknown_Epoch || res == .No_Keyring do return {}, "secret_locked"
	if res != .Ok do return {}, "secret_unreadable"
	defer crypto.zero_explicit(raw_data(text), len(text))
	when T == contracts.App_Secret_Document {
		names := []string{"type", "app_id", "env_id", "name", "value"}
	} else {
		names := []string{"type", "app_id", "env_id", "name", "from_app_id", "from_env_id", "from_name"}
	}
	o, exact := app_fields_exact(text, names, {})
	if !exact || string(o["type"].(json.String)) != type do return {}, "secret_unreadable"
	if json.unmarshal(transmute([]byte)text, &document, .JSON, context.temp_allocator) != nil do return {}, "secret_unreadable"
	return document, ""
}

// ── Volumes ─────────────────────────────────────────────────────────────────

// app_volume_directory is the owner-only directory of a volume. Without `create` it must exist: a
// volume that was used before is never replaced by an empty one.
app_volume_directory :: proc(data_dir, app_id, env_id, name: string, create: bool) -> (path, code: string) {
	if !app_manifest.name_valid(name) do return "", "app_volume_failed"
	parent, made := app_env_directory(data_dir, app_id, env_id, "volumes")
	if !made do return "", "app_volume_failed"
	path = bridge_app_join(parent, "/", name)
	info, err := os.lstat(path, context.temp_allocator)
	switch {
	case err == .Not_Exist && !create: return "", "app_volume_missing"
	case err == .Not_Exist:
		if !bridge_app_private_directory(path) do return "", "app_volume_failed"
	case err != nil || info.type != .Directory: return "", "app_volume_failed"
	}
	return path, ""
}

// app_volume_open is app_volume_directory as a start's volumes say. A volume the Hub does not name is
// not made.
app_volume_open :: proc(data_dir: string, ref: Bridge_App_Session, volumes: []contracts.App_Volume_Wire, name: string) -> (path, code: string) {
	create := false
	for volume in volumes do if volume.name == name do create = volume.create
	return app_volume_directory(data_dir, ref.app_id, ref.env_id, name, create)
}

// app_volume_delete removes a volume's data on the owner's sealed order, which passes the checks of a
// grant and needs none to be in force. Nothing may be using it. Deleting what is gone is not an error.
app_volume_delete :: proc(gate: ^App_Gate, m: ^Bridge_Shell_Session_Map, env_id, sealed: string, kr: ^vault.Vault_Keyring, boot_id: string, now_ms: i64, expected_app := "", expected_name := "") -> (code: string) {
	if !bridge_app_id_valid(env_id) do return "invalid_payload"
	o: json.Object
	o, code = app_sealed_open(sealed, {contracts.APP_VOLUME_DELETE_COMMAND}, {"app_id", "name"}, {}, gate.bridge_id, env_id, kr, boot_id, now_ms)
	if code != "" do return
	app_id, name := string(o["app_id"].(json.String)), string(o["name"].(json.String))
	if !bridge_app_id_valid(app_id) || !app_manifest.name_valid(name) do return "invalid_payload"
	if expected_name != "" && (app_id != expected_app || name != expected_name) do return "grant_wrong_target"
	key := app_env_claim_key(env_id)
	if !app_start_claim(key) do return "busy"
	defer app_start_release(key)
	if app_volume_used(m, app_id, env_id, name) do return "app_volume_in_use"

	path: string
	path, code = app_volume_directory(gate.data_dir, app_id, env_id, name, false)
	if code != "" && code != "app_volume_missing" do return
	deleted, made := app_env_directory(gate.data_dir, app_id, env_id, "deleted")
	if !made do return "app_volume_failed"
	if code == "" {
		// Moved first, so a removal that is interrupted never leaves half a volume to start on.
		@(static) counter: int
		target := bridge_app_join(deleted, "/", fmt.tprintf("%d-%d", time.to_unix_nanoseconds(time.now()), sync.atomic_add(&counter, 1)))
		if os.rename(path, target) != nil do return "app_volume_failed"
	}
	// Also what an earlier interrupted deletion left.
	return "" if os.remove_all(deleted) == nil else "app_volume_failed"
}

@(private = "file")
app_volume_used :: proc(m: ^Bridge_Shell_Session_Map, app_id, env_id, name: string) -> bool {
	sync.mutex_guard(&m.mu)
	for _, s in m.sessions {
		if s.kind == .App && s.app.app_id == app_id && s.app.env_id == env_id && app_session_alive(s) && app_session_has_volume(s.app, name) do return true
	}
	return false
}

app_session_has_volume :: proc(s: Bridge_App_Session, name: string) -> bool {
	return strings.contains(bridge_app_join("\n", s.volumes), bridge_app_join("\n", name, "\n"))
}

App_Volume_Delete_Wire :: struct {
	command_id, env_id, sealed, app_id, name: string,
}

bridge_hub_handle_app_volume_delete :: proc(conn: ^ws.Connection, text: string) {
	cmd: App_Volume_Delete_Wire
	code := "invalid_payload"
	if json.unmarshal(transmute([]byte)text, &cmd, .JSON, context.temp_allocator) == nil {
		status, kr := bridge_vault_status_and_key()
		defer vault.keyring_wipe(&kr)
		gate := app_gate()
		code = app_sessions_known()
		if code == "" do code = app_volume_delete(&gate, &bridge_shell_session_map, cmd.env_id, cmd.sealed, &kr if status == .Unlocked else nil, bridge_unseal_boot_id(), bridge_now_unix_ms(), cmd.app_id, cmd.name)
	}
	if code != "" do fmt.printfln("bridge app volume delete refused: %s", code)
	app_reply(conn, struct {type, command_id: string, ok, target_verified: bool, error: Bridge_Result_Error}{"app_volume_delete_result", cmd.command_id, code == "", code == "" && cmd.name != "", app_error(code)})
}
