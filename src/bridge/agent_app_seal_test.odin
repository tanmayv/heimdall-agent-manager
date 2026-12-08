package main

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// agent.app.seal seals app documents for an agent and nothing else.

@(private = "file")
BOOT :: "00112233445566778899aabbccddeeff"
@(private = "file")
NOW :: i64(1_900_000_000_000)

@(private = "file")
app_seal_test_keyring :: proc(t: ^testing.T) -> vault.Vault_Keyring {
	key: [32]byte
	for &b, i in key do b = byte(0x40 + i)
	kr, ok := vault.keyring_from_single_key("usr_app_seal", vault.Vault_Id{0 = 9}, 2, key[:])
	testing.expect(t, ok)
	return kr
}

@(private = "file")
app_seal_test_nonce :: proc() -> string {
	random: [16]byte
	crypto.rand_bytes(random[:])
	return vault.hex_encode_lower(random[:], context.temp_allocator)
}

@(private = "file")
APP_SEAL_TEST_GRANT :: `{"bridge_id":"brg_a","session_id":"env_a","kind":"app_grant","boot_id":"00112233445566778899aabbccddeeff","nonce":"agent-chosen","app_id":"app_a","project_id":"prj_a","project_path":"/home/o/photos","manifest_path":".ninjy/apps/photos.json","ref_kind":"branch","ref":"main","timestamp":1}`

@(test)
test_agent_app_seal_accepts_app_documents_with_a_fresh_binding :: proc(t: ^testing.T) {
	kr := app_seal_test_keyring(t)
	defer vault.keyring_wipe(&kr)
	nonce := app_seal_test_nonce()
	plain, problem := agent_app_seal_document(APP_SEAL_TEST_GRANT, NOW, nonce)
	if !testing.expect_value(t, problem, "") do return
	o, exact := app_fields_exact(plain, {"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "project_id", "project_path", "manifest_path", "ref_kind", "ref"}, {"timestamp"})
	testing.expect(t, exact, plain)
	testing.expect_value(t, string(o["nonce"].(json.String)), nonce)
	testing.expect_value(t, i64(o["timestamp"].(json.Integer)), NOW)

	// What the service seals is a grant the target bridge accepts.
	sealed, sealed_ok := vault.seal_command_string(plain, &kr, context.temp_allocator)
	testing.expect(t, sealed_ok)
	op, err := app_grant_open(sealed, APP_GRANT_OP_PUT, "env_a", &kr, "brg_a", BOOT, NOW)
	testing.expect_value(t, err, App_Grant_Error.None)
	testing.expect_value(t, op.grant.project_path, "/home/o/photos")

	others := []string{
		`{"bridge_id":"brg_a","session_id":"env_a","kind":"app_grant_remove","boot_id":"b","nonce":"n","app_id":"app_a","timestamp":1}`,
		`{"bridge_id":"brg_a","session_id":"env_a","kind":"app_volume_delete","boot_id":"b","nonce":"n","app_id":"app_a","name":"db","timestamp":1}`,
		`{"bridge_id":"brg_a","session_id":"run_1","kind":"app_run_secret","boot_id":"b","nonce":"n","app_id":"app_a","env_id":"env_a","input":"token","name":"","data":"v","timestamp":1,"offset":0}`,
		`{"bridge_id":"brg_a","session_id":"run_1","kind":"app_run_file","boot_id":"b","nonce":"n","app_id":"app_a","env_id":"env_a","input":"f","name":"a.csv","data":"eA==","timestamp":1,"offset":0}`,
	}
	for doc in others {
		_, other_problem := agent_app_seal_document(doc, NOW, nonce)
		testing.expectf(t, other_problem == "", "%s: %s", doc, other_problem)
	}
	// Stored documents are sealed as given: they carry no binding.
	secret, _ := vault.wire_encode(contracts.App_Secret_Document{contracts.APP_SECRET_DOCUMENT, "app_a", "env_a", "API_KEY", "v"}, context.temp_allocator)
	same, secret_problem := agent_app_seal_document(secret, NOW, nonce)
	testing.expect(t, secret_problem == "" && same == secret, secret_problem)
	reference, _ := vault.wire_encode(contracts.App_Secret_Reference_Document{contracts.APP_SECRET_REFERENCE_DOCUMENT, "app_a", "env_a", "API_KEY", "app_b", "env_b", "KEY"}, context.temp_allocator)
	_, reference_problem := agent_app_seal_document(reference, NOW, nonce)
	testing.expect_value(t, reference_problem, "")
}

@(test)
test_agent_app_seal_refuses_everything_else :: proc(t: ^testing.T) {
	refused := []string{
		// Other command documents: a shell start spec, a sealed op, an agent-run shape.
		`{"cmd":"id","cwd":"/","timestamp":1,"nonce":"n","bridge_id":"brg_a","session_id":"sh_1","kind":"shell","boot_id":"b"}`,
		`{"bridge_id":"brg_a","session_id":"sh_1","kind":"shell_set_port","boot_id":"b","nonce":"n","timestamp":7,"params":{"server_port":8080}}`,
		`{"bridge_id":"brg_a","session_id":"sh_1","kind":"fs_write","boot_id":"b","nonce":"n","timestamp":7}`,
		// An app kind with an extra, a missing or a mistyped member.
		`{"bridge_id":"brg_a","session_id":"env_a","kind":"app_grant_remove","boot_id":"b","nonce":"n","app_id":"app_a","timestamp":1,"cmd":"id"}`,
		`{"bridge_id":"brg_a","session_id":"env_a","kind":"app_grant_remove","boot_id":"b","nonce":"n","timestamp":1}`,
		`{"bridge_id":"brg_a","session_id":"env_a","kind":"app_grant_remove","boot_id":"b","nonce":"n","app_id":"app_a","timestamp":"1"}`,
		// Both discriminators, an unknown type, and not an object.
		`{"type":"app_secret","kind":"app_grant_remove","app_id":"a","env_id":"e","name":"n","value":"v"}`,
		`{"type":"provider_profile","app_id":"a","env_id":"e","name":"n","value":"v"}`,
		`["app_grant"]`, `not json`, ``,
	}
	for doc in refused {
		_, problem := agent_app_seal_document(doc, NOW, "nonce")
		testing.expectf(t, problem != "", "refused: %s", doc)
	}
	for params in ([]string{`{"document":"{\"kind\":\"shell\"}"}`, `not json`}) {
		response := bridge_agent_app_seal_rpc("r1", params)
		defer delete(response)
		testing.expectf(t, strings.contains(response, `"refused"`) || strings.contains(response, `"bad_request"`), "%s: %s", params, response)
	}
	route := bridge_agent_route("agent.app.seal", "{}")
	testing.expect(t, route.kind == .Local && route.local_op == "app.seal")
	testing.expect(t, bridge_agent_method_allowed("agent.app.seal"))
}

// Stored app secrets carry the command label: the agent vault service cannot read
// one, while a secret stored before the label existed still opens on the bridge.
@(test)
test_app_secret_documents_are_command_sealed :: proc(t: ^testing.T) {
	kr := app_seal_test_keyring(t)
	defer vault.keyring_wipe(&kr)
	document, _ := vault.wire_encode(contracts.App_Secret_Document{contracts.APP_SECRET_DOCUMENT, "app_a", "env_a", "API_KEY", "hunter2"}, context.temp_allocator)
	sealed, ok := vault.seal_command_string(document, &kr, context.temp_allocator)
	testing.expect(t, ok)
	_, as_content := vault.open(sealed, &kr, context.temp_allocator)
	testing.expect_value(t, as_content, vault.Open_Result.Auth_Failed)
	legacy, legacy_ok := vault.seal_string(document, &kr, context.temp_allocator)
	testing.expect(t, legacy_ok)
	for token in ([]string{sealed, legacy}) {
		start := App_Start{app_id = "app_a", env_id = "env_a", secrets = {{name = "API_KEY", sealed = token}}}
		values, code, _ := app_secrets_open(&start, {"API_KEY"}, &kr)
		testing.expect(t, code == "" && len(values) == 1 && values[0][1] == "hunter2", code)
		app_secrets_wipe(values)
	}
}
