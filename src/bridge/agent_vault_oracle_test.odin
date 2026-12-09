package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import channelvault "odin_test:lib/channelvault"
import vault "odin_test:lib/vault"

// Agents get vault OPERATIONS from their bridge, never key material, and cannot
// reset the vault (hardening of the local agent API).

@(private = "file", thread_local)
oracle_test_kr: vault.Vault_Keyring

@(private = "file")
oracle_test_reader :: proc() -> (vault.Vault_Keyring, bool) {
	return oracle_test_kr, vault.keyring_validate(&oracle_test_kr)
}

@(private = "file")
oracle_test_locked :: proc() -> (vault.Vault_Keyring, bool) {
	return {}, false
}

@(private = "file")
oracle_test_setup :: proc(t: ^testing.T) {
	key: [32]byte
	for i in 0 ..< len(key) do key[i] = u8(0xa0 + i)
	vid := vault.Vault_Id{1, 2, 3, 4, 5, 6, 7, 8}
	kr, ok := vault.keyring_from_single_key("usr_oracle", vid, 3, key[:])
	testing.expect(t, ok)
	oracle_test_kr = kr
}

@(private = "file")
oracle_test_rec :: proc() -> Bridge_Local_Agent_Token_Record {
	return Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_self", role = .Agent}
}

@(private = "file")
oracle_test_data :: proc(t: ^testing.T, response: string) -> json.Object {
	root, err := json.parse_string(response, allocator = context.temp_allocator)
	testing.expectf(t, err == nil, "response parses: %s", response)
	obj, _ := root.(json.Object)
	ok, _ := obj["ok"].(json.Boolean)
	testing.expectf(t, bool(ok), "ok response: %s", response)
	data, _ := obj["data"].(json.Object)
	return data
}

@(private = "file")
oracle_test_error_code :: proc(response: string) -> string {
	root, err := json.parse_string(response, allocator = context.temp_allocator)
	if err != nil do return ""
	obj, _ := root.(json.Object)
	e, _ := obj["error"].(json.Object)
	code, _ := e["code"].(json.String)
	return string(code)
}

@(test)
test_agent_vault_key_material_and_reset_are_not_agent_methods :: proc(t: ^testing.T) {
	for method in ([]string{"agent.vault.get", "agent.vault.reset", "agent.vault.keyring"}) {
		testing.expectf(t, !bridge_agent_method_allowed(method), "%s must not be dispatchable", method)
		testing.expectf(t, !bridge_local_method_allowed(method, .Agent), "%s refused for agent tokens", method)
		testing.expectf(t, !bridge_local_method_allowed(method, .Wrapper), "%s refused for wrapper tokens", method)
		testing.expectf(t, bridge_agent_route(method, "{}").kind == .Unknown, "%s has no route", method)
	}
	// The local op names are gone too, even if something routed to them.
	for op in ([]string{"vault.get", "vault.reset"}) {
		response := bridge_local_handle_agent_local_op("r1", op, "{}", oracle_test_rec())
		defer delete(response)
		testing.expectf(t, oracle_test_error_code(response) == "bad_request", "%s: %s", op, response)
		testing.expect(t, !strings.contains(response, "keyring_b64"), response)
	}
	for method in ([]string{"agent.vault.status", "agent.vault.seal", "agent.vault.open", "agent.vault.call", "agent.shell.start"}) {
		testing.expectf(t, bridge_local_method_allowed(method, .Agent), "%s allowed", method)
	}
}

@(test)
test_agent_vault_status_metadata_is_public_only :: proc(t: ^testing.T) {
	oracle_test_setup(t)
	defer vault.keyring_wipe(&oracle_test_kr)
	out: Bridge_Agent_Vault_Status
	bridge_agent_vault_status_metadata(&out, oracle_test_reader)
	testing.expect_value(t, out.user_id, "usr_oracle")
	testing.expect_value(t, out.vault_id, "0102030405060708")
	testing.expect_value(t, out.current_epoch, u32(3))
	encoded, _ := vault.wire_encode(out, context.temp_allocator)
	key_b64, _ := base64.encode(oracle_test_kr.entries[0].key[:], allocator = context.temp_allocator)
	testing.expect(t, !strings.contains(encoded, key_b64) && !strings.contains(encoded, "keyring"), encoded)
	locked: Bridge_Agent_Vault_Status
	bridge_agent_vault_status_metadata(&locked, oracle_test_locked)
	testing.expect(t, locked.user_id == "" && locked.vault_id == "" && locked.current_epoch == 0)
}

@(test)
test_agent_vault_seal_open_round_trip :: proc(t: ^testing.T) {
	oracle_test_setup(t)
	defer vault.keyring_wipe(&oracle_test_kr)
	data_b64, _ := base64.encode(transmute([]byte)string("chat reply"), allocator = context.temp_allocator)
	sealed := bridge_agent_vault_rpc("r1", "vault.seal", strings.concatenate({`{"data_b64":"`, data_b64, `"}`}, context.temp_allocator), oracle_test_rec(), oracle_test_reader)
	defer delete(sealed)
	token, _ := oracle_test_data(t, sealed)["token"].(json.String)
	plain, res := vault.open(string(token), &oracle_test_kr, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == "chat reply", sealed)
	testing.expect(t, !strings.contains(sealed, "chat reply"))

	opened := bridge_agent_vault_rpc("r2", "vault.open", strings.concatenate({`{"sealed":"`, string(token), `"}`}, context.temp_allocator), oracle_test_rec(), oracle_test_reader)
	defer delete(opened)
	got, _ := oracle_test_data(t, opened)["data_b64"].(json.String)
	testing.expect_value(t, string(got), data_b64)

	// A token from another vault, or garbage, is refused with a stable code.
	other_key: [32]byte
	other, _ := vault.keyring_from_single_key("usr_oracle", vault.Vault_Id{9, 9, 9, 9, 9, 9, 9, 9}, 1, other_key[:])
	defer vault.keyring_wipe(&other)
	other_token, _ := vault.seal_string("x", &other, context.temp_allocator)
	refused := bridge_agent_vault_rpc("r3", "vault.open", strings.concatenate({`{"sealed":"`, other_token, `"}`}, context.temp_allocator), oracle_test_rec(), oracle_test_reader)
	defer delete(refused)
	testing.expect_value(t, oracle_test_error_code(refused), "other_vault")
}

@(test)
test_agent_vault_locked_bridge_refuses_every_operation :: proc(t: ^testing.T) {
	for op in ([]string{"vault.seal", "vault.open", "vault.call"}) {
		response := bridge_agent_vault_rpc("r1", op, `{"data_b64":"eA==","token":"x","op":"topic_key_tag","params":"{}"}`, oracle_test_rec(), oracle_test_locked)
		defer delete(response)
		testing.expectf(t, oracle_test_error_code(response) == "vault_locked", "%s: %s", op, response)
	}
}

@(private = "file")
oracle_test_call :: proc(op: string, params: $T) -> string {
	inner, _ := vault.wire_encode(params, context.temp_allocator)
	outer, _ := vault.wire_encode(Agent_Vault_Call_Params{op = op, params = inner}, context.temp_allocator)
	return outer
}

@(test)
test_agent_vault_call_channel_scope_must_be_the_caller :: proc(t: ^testing.T) {
	oracle_test_setup(t)
	defer vault.keyring_wipe(&oracle_test_kr)
	scope := channelvault.Reply_Scope{
		owner_user_id = "usr_oracle", agent_instance_id = "inst_self", conversation_id = "conv_1",
		provider = "telegram", binding_id = "bind_1", binding_generation = 1,
		input_message_id = "msg_in", reply_message_id = "msg_out",
	}
	own := bridge_agent_vault_rpc("r1", "vault.call", oracle_test_call(vault.ORACLE_OP_CHANNEL_SEAL_AUTHORED, channelvault.Oracle_Seal_Authored_Params{scope, "hello"}), oracle_test_rec(), oracle_test_reader)
	defer delete(own)
	data := oracle_test_data(t, own)
	token, _ := data["token"].(json.String)
	proof, _ := data["proof"].(json.String)
	plain, res := vault.open(string(token), &oracle_test_kr, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == "hello" && len(proof) == 64, own)

	other := scope
	other.agent_instance_id = "inst_other"
	refused := bridge_agent_vault_rpc("r2", "vault.call", oracle_test_call(vault.ORACLE_OP_CHANNEL_SEAL_AUTHORED, channelvault.Oracle_Seal_Authored_Params{other, "hello"}), oracle_test_rec(), oracle_test_reader)
	defer delete(refused)
	testing.expect_value(t, oracle_test_error_code(refused), "refused")

	unknown := bridge_agent_vault_rpc("r3", "vault.call", `{"op":"keyring_export","params":"{}"}`, oracle_test_rec(), oracle_test_reader)
	defer delete(unknown)
	testing.expect_value(t, oracle_test_error_code(unknown), "refused")
}

@(test)
test_agent_shell_start_validates_before_sealing :: proc(t: ^testing.T) {
	for params in ([]string{`not json`, `{"bridge_id":"../x","kind":"shell"}`, `{"kind":""}`}) {
		response := bridge_agent_shell_start_rpc("r1", params, oracle_test_rec())
		defer delete(response)
		testing.expectf(t, oracle_test_error_code(response) == "bad_request", "%s: %s", params, response)
	}
}

@(test)
test_agent_vault_seals_never_open_as_commands :: proc(t: ^testing.T) {
	oracle_test_setup(t)
	defer vault.keyring_wipe(&oracle_test_kr)
	spec := `{"cmd":"id","cwd":"/","timestamp":1,"nonce":"00112233445566778899aabbccddeeff","bridge_id":"brg_x","session_id":"sh_x","kind":"shell","boot_id":"00ff"}`
	data_b64, _ := base64.encode(transmute([]byte)spec, allocator = context.temp_allocator)
	sealed := bridge_agent_vault_rpc("r1", "vault.seal", strings.concatenate({`{"data_b64":"`, data_b64, `"}`}, context.temp_allocator), oracle_test_rec(), oracle_test_reader)
	defer delete(sealed)
	token, _ := oracle_test_data(t, sealed)["token"].(json.String)
	_, opened := bridge_open_current_epoch_token(string(token), &oracle_test_kr, context.temp_allocator)
	testing.expect(t, !opened, "an agent-sealed token is refused by every command opener")

	// And an agent cannot read a command the user sealed.
	cmd, _ := vault.seal_command_string(spec, &oracle_test_kr, context.temp_allocator)
	refused := bridge_agent_vault_rpc("r2", "vault.open", strings.concatenate({`{"sealed":"`, cmd, `"}`}, context.temp_allocator), oracle_test_rec(), oracle_test_reader)
	defer delete(refused)
	testing.expect_value(t, oracle_test_error_code(refused), "auth_failed")
	plain, ok := bridge_open_current_epoch_token(cmd, &oracle_test_kr, context.temp_allocator)
	testing.expect(t, ok && plain == spec)
}

@(test)
test_agent_shell_set_port_op_matches_sealed_op_shape :: proc(t: ^testing.T) {
	op := Agent_Shell_Set_Port_Op{bridge_id = "brg_a", session_id = "sh_1", kind = "shell_set_port", boot_id = "b", nonce = "n", timestamp = 7}
	op.params.server_port = 8080
	text, ok := vault.wire_encode(op, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, text, `{"bridge_id":"brg_a","session_id":"sh_1","kind":"shell_set_port","boot_id":"b","nonce":"n","timestamp":7,"params":{"server_port":8080}}`)
	for params in ([]string{`{"session_id":"sh_1","server_port":0}`, `{"session_id":"../x","server_port":80}`, `{"bridge_id":"a/b","session_id":"sh_1","server_port":80}`}) {
		response := bridge_agent_shell_set_port_rpc("r1", params, oracle_test_rec())
		defer delete(response)
		testing.expectf(t, oracle_test_error_code(response) == "bad_request", "%s: %s", params, response)
	}
}

// Every agent.vault.* request shape ham-ctl sends must pass the local endpoint's
// spoof guard, which runs before any handler. In v0.5.145 agent.vault.open sent
// {"token": ...}, the guard refused it as a credential, and no agent on any bridge
// could decrypt a message, title or task.
@(test)
agent_vault_request_shapes_pass_the_local_spoof_guard :: proc(t: ^testing.T) {
	shapes := []string{
		`{"data_b64":"aGk="}`,                               // agent.vault.seal
		`{"sealed":"vault:v2:2cec19f798f238c9:e1:AAAA"}`,    // agent.vault.open
		`{"op":"topic_key_tag","params":"{}"}`,             // agent.vault.call
	}
	for shape in shapes {
		testing.expectf(t, !bridge_local_spoofable_params(shape), "the spoof guard refuses %s", shape)
	}
	testing.expect(t, bridge_local_spoofable_params(`{"token":"vault:v2:x"}`), "a token key is still refused")
}
