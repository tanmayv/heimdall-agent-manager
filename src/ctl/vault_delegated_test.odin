package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

// ham-ctl's bridge keyring is delegated: the bridge holds the keys and answers
// agent.vault.status|seal|open|call. These tests stand in a fake bridge (backed by a
// real keyring) behind the transport seam and check that ham-ctl works through it
// without ever holding key bytes.

@(private = "file", thread_local)
fake_bridge_kr: vault.Vault_Keyring

@(private = "file", thread_local)
fake_bridge_status: string

@(private = "file", thread_local)
fake_bridge_methods: [dynamic]string

@(private = "file")
fake_reply :: proc(data: string) -> (string, bool) {
	return strings.concatenate({`{"v":1,"id":"t","ok":true,"data":`, data, "}"}), true
}

@(private = "file")
fake_error :: proc(code: string) -> (string, bool) {
	return strings.concatenate({`{"v":1,"id":"t","ok":false,"error":{"code":"`, code, `","message":"x"}}`}), true
}

@(private = "file")
fake_bridge :: proc(method, params_json: string) -> (string, bool) {
	append(&fake_bridge_methods, strings.clone(method, context.temp_allocator))
	switch method {
	case "agent.vault.status":
		return strings.clone(fake_bridge_status), true
	case "agent.vault.seal":
		p: Ctl_Vault_Seal_Params
		if json.unmarshal_string(params_json, &p, allocator = context.temp_allocator) != nil do return fake_error("bad_request")
		plain, _ := base64.decode(p.data_b64, allocator = context.temp_allocator)
		token, ok := vault.seal(plain, &fake_bridge_kr, context.temp_allocator)
		if !ok do return fake_error("internal")
		return fake_reply(strings.concatenate({`{"token":"`, token, `"}`}, context.temp_allocator))
	case "agent.vault.open":
		p: Ctl_Vault_Open_Params
		if json.unmarshal_string(params_json, &p, allocator = context.temp_allocator) != nil do return fake_error("bad_request")
		plain, res := vault.open(p.sealed, &fake_bridge_kr, context.temp_allocator)
		switch res {
		case .Ok:
		case .Unknown_Epoch: return fake_error("unknown_epoch")
		case .Other_Vault:   return fake_error("other_vault")
		case .Not_Armored, .Malformed, .Auth_Failed, .No_Keyring: return fake_error("auth_failed")
		}
		encoded, _ := base64.encode(transmute([]byte)plain, allocator = context.temp_allocator)
		return fake_reply(strings.concatenate({`{"data_b64":"`, encoded, `"}`}, context.temp_allocator))
	case "agent.app.seal":
		// The real bridge checks the document's shape (agent_app_seal.odin); this fake
		// refuses one marker document so the refusal path is covered.
		p: Ctl_App_Seal_Params
		if json.unmarshal_string(params_json, &p, allocator = context.temp_allocator) != nil do return fake_error("bad_request")
		if strings.contains(p.document, "shell_start") do return fake_error("refused")
		token, ok := vault.seal_command_string(p.document, &fake_bridge_kr, context.temp_allocator)
		if !ok do return fake_error("vault_locked")
		return fake_reply(strings.concatenate({`{"sealed":"`, token, `"}`}, context.temp_allocator))
	case "agent.vault.call":
		p: Ctl_Vault_Call_Params
		if json.unmarshal_string(params_json, &p, allocator = context.temp_allocator) != nil do return fake_error("bad_request")
		if p.op != vault.ORACLE_OP_TOPIC_KEY_TAG do return fake_error("refused")
		k: topicvault.Oracle_Key_Tag_Params
		if json.unmarshal_string(p.params, &k, allocator = context.temp_allocator) != nil do return fake_error("bad_request")
		tag, ok := topicvault.key_tag(k.key, k.project, k.role, &fake_bridge_kr)
		if !ok do return fake_error("bad_request")
		return fake_reply(strings.concatenate({`{"tag":"`, tag, `"}`}, context.temp_allocator))
	}
	return fake_error("bad_request")
}

@(private = "file")
fake_bridge_open :: proc(t: ^testing.T) {
	key: [32]byte
	for i in 0 ..< len(key) do key[i] = u8(i + 7)
	kr, ok := vault.keyring_from_single_key(TEST_V2_USER, TEST_V2_VAULT, 1, key[:])
	testing.expect(t, ok)
	fake_bridge_kr = kr
	fake_bridge_status = `{"v":1,"id":"t","ok":true,"data":{"status":"unlocked","configured":true,"user_id":"usr_ctl_test","vault_id":"5c0f31a87702de90","current_epoch":1}}`
	fake_bridge_methods = make([dynamic]string, context.temp_allocator)
	ctl_vault_set_transport(fake_bridge)
}

@(private = "file")
fake_bridge_close :: proc() {
	ctl_vault_set_transport(nil)
	vault.keyring_wipe(&fake_bridge_kr)
}

@(test)
test_ctl_delegated_keyring_holds_no_key_bytes :: proc(t: ^testing.T) {
	fake_bridge_open(t)
	defer fake_bridge_close()
	kr, ok := ctl_vault_keyring_from_bridge()
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, ok, "status with metadata yields a delegated keyring") do return
	testing.expect(t, vault.keyring_is_delegated(&kr))
	testing.expect_value(t, kr.count, 0)
	testing.expect_value(t, kr.current_epoch, u32(1))
	zero: [vault.KEY_BYTES]byte
	for e in kr.entries do testing.expect(t, e.key == zero, "a delegated keyring carries no key bytes")
	_, has_key := vault.keyring_current_key(&kr)
	testing.expect(t, !has_key)
	_, serialized := vault.keyring_serialize(&kr, context.temp_allocator)
	testing.expect(t, !serialized, "a delegated keyring cannot be serialized")
	for m in fake_bridge_methods do testing.expect(t, m == "agent.vault.status", m)
}

@(test)
test_ctl_delegated_keyring_seals_and_opens_through_bridge :: proc(t: ^testing.T) {
	fake_bridge_open(t)
	defer fake_bridge_close()
	kr, ok := ctl_vault_keyring_from_bridge()
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, ok) do return
	token, sealed := ctl_vault_seal("task body", &kr, context.temp_allocator)
	testing.expect(t, sealed && is_vault_armored(token), token)
	direct, direct_res := vault.open(token, &fake_bridge_kr, context.temp_allocator)
	testing.expect(t, direct_res == .Ok && direct == "task body", "the bridge's keyring opens what ham-ctl sealed")
	plain, res := ctl_vault_open(token, &kr, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == "task body", plain)
	// Display fallback and embedded tokens still go through the delegate.
	shown := ctl_decrypt_or_fallback_armored(token, &kr, true, context.temp_allocator)
	testing.expect_value(t, shown, "task body")
	embedded := vault.replace_embedded_tokens(strings.concatenate({"a ", token, " b"}, context.temp_allocator), &kr, allocator = context.temp_allocator)
	testing.expect_value(t, embedded, "a task body b")
	// Derived operations (topic key tags) match the bridge's own result.
	tag, tagged := topicvault.key_tag("deploy-notes", "proj_1", "", &kr)
	want, _ := topicvault.key_tag("deploy-notes", "proj_1", "", &fake_bridge_kr)
	testing.expect(t, tagged && tag == want, tag)
}

@(test)
test_ctl_delegated_open_maps_bridge_errors :: proc(t: ^testing.T) {
	fake_bridge_open(t)
	defer fake_bridge_close()
	kr, ok := ctl_vault_keyring_from_bridge()
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, ok) do return
	// A token under an epoch the bridge does not hold.
	other_key: [32]byte
	other, _ := vault.keyring_from_single_key(TEST_V2_USER, TEST_V2_VAULT, 7, other_key[:])
	defer vault.keyring_wipe(&other)
	token, _ := vault.seal_string("x", &other, context.temp_allocator)
	_, res := ctl_vault_open(token, &kr, context.temp_allocator)
	testing.expect_value(t, res, vault.Open_Result.Unknown_Epoch)
	testing.expect_value(t, ctl_vault_open_result("other_vault"), vault.Open_Result.Other_Vault)
	testing.expect_value(t, ctl_vault_open_result("vault_locked"), vault.Open_Result.No_Keyring)
	testing.expect_value(t, ctl_vault_open_result("anything else"), vault.Open_Result.Auth_Failed)
}

@(test)
test_ctl_delegated_keyring_refuses_incomplete_status :: proc(t: ^testing.T) {
	bad := []string{
		`{"ok":false,"error":{"code":"not_found"}}`,
		`{"ok":true,"data":{"status":"locked","configured":true}}`,
		`{"ok":true,"data":{"user_id":"usr_ctl_test","vault_id":"5c0f31a87702de90","current_epoch":0}}`,
		`{"ok":true,"data":{"user_id":"usr_ctl_test","vault_id":"nothex","current_epoch":1}}`,
		`{"ok":true,"data":{"user_id":"bad id","vault_id":"5c0f31a87702de90","current_epoch":1}}`,
		// The removed key-material shape is never accepted.
		`{"ok":true,"data":{"keyring_b64":"SEtSMg==","current_epoch":1}}`,
	}
	for r in bad {
		kr, ok := ctl_vault_keyring_from_status(r)
		vault.keyring_wipe(&kr)
		testing.expectf(t, !ok, "must reject: %s", r)
	}
}

@(test)
test_ctl_delegated_app_documents_are_sealed_by_the_bridge :: proc(t: ^testing.T) {
	fake_bridge_open(t)
	defer fake_bridge_close()
	document := `{"type":"app_secret","app_id":"app_1","env_id":"appenv_p","name":"API_KEY","value":"v"}`
	sealed, problem := ctl_vault_bridge_app_seal(document, context.temp_allocator)
	if !testing.expect_value(t, problem, "") do return
	plain, res := vault.open_command(sealed, &fake_bridge_kr, 0, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == document, "the bridge seals the app document under the command label")
	_, as_content := vault.open(sealed, &fake_bridge_kr, context.temp_allocator)
	testing.expect_value(t, as_content, vault.Open_Result.Auth_Failed)
	_, refused := ctl_vault_bridge_app_seal(`{"kind":"shell_start"}`, context.temp_allocator)
	testing.expect_value(t, refused, "the bridge refused to seal this app change")
	testing.expect(t, fake_bridge_methods[len(fake_bridge_methods) - 1] == "agent.app.seal")
}
