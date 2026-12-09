package main

import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strings"
import channelvault "odin_test:lib/channelvault"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

// ── Agent vault service (bridge-local) ──────────────────────────────────────
// Local agents never receive key material. ham-ctl builds a delegated keyring
// (vault.keyring_from_oracle) from the public metadata in agent.vault.status and
// sends every key operation here:
//
//   agent.vault.seal  {data_b64}        -> {token}       content envelope, current epoch
//   agent.vault.open  {sealed}          -> {data_b64}    content envelope, any held epoch
//                     (not "token": the local endpoint refuses any "token" key in params
//                     as a credential spoof, wrapper_endpoint.odin bridge_local_spoofable_params)
//   agent.vault.call  {op, params}      -> op result     the named vault.ORACLE_OP_* only
//
// The bridge runs each operation with its own keyring and returns only the result.
// Seals are ordinary content envelopes for this account. Command specs that the
// bridge executes are sealed in a separate domain the agent service never produces.
// Channel operations are refused for a scope that names another agent.
// There is no agent operation that returns the keyring or resets the vault; reset is
// `ham-bridge vault reset`, run by the user on this machine.

// Agent_Vault_Keyring_Reader lets tests supply a keyring; production reads the
// bridge's own.
Agent_Vault_Keyring_Reader :: #type proc() -> (vault.Vault_Keyring, bool)

Agent_Vault_Seal_Params :: struct {
	data_b64: string,
}

Agent_Vault_Seal_Result :: struct {
	token: string,
}

Agent_Vault_Open_Params :: struct {
	sealed: string,
}

Agent_Vault_Open_Result :: struct {
	data_b64: string,
}

Agent_Vault_Call_Params :: struct {
	op:     string,
	params: string,
}

// agent_vault_open_error maps an open failure to the stable error code ham-ctl
// turns back into a vault.Open_Result.
agent_vault_open_error :: proc(res: vault.Open_Result) -> string {
	switch res {
	case .Ok:            return ""
	case .Not_Armored:   return "not_armored"
	case .Malformed:     return "malformed"
	case .Other_Vault:   return "other_vault"
	case .Unknown_Epoch: return "unknown_epoch"
	case .Auth_Failed:   return "auth_failed"
	case .No_Keyring:    return "vault_locked"
	}
	return "auth_failed"
}

// bridge_agent_vault_rpc serves agent.vault.seal|open|call for the agent in rec.
bridge_agent_vault_rpc :: proc(request_id, op, params: string, rec: Bridge_Local_Agent_Token_Record, read_keyring: Agent_Vault_Keyring_Reader = bridge_read_vault_keyring) -> string {
	kr, have := read_keyring()
	defer vault.keyring_wipe(&kr)
	if !have || !vault.keyring_validate(&kr) || vault.keyring_is_delegated(&kr) {
		return bridge_local_response_error(request_id, "vault_locked", "vault is locked or not enrolled on this bridge")
	}
	switch op {
	case "vault.seal":
		return agent_vault_seal(request_id, params, &kr)
	case "vault.open":
		return agent_vault_open(request_id, params, &kr)
	case "vault.call":
		return agent_vault_call(request_id, params, rec, &kr)
	}
	return bridge_local_response_error(request_id, "bad_request", "unknown vault operation")
}

@(private = "file")
agent_vault_seal :: proc(request_id, params: string, kr: ^vault.Vault_Keyring) -> string {
	in_: Agent_Vault_Seal_Params
	if json.unmarshal_string(params, &in_, allocator = context.temp_allocator) != nil {
		return bridge_local_response_error(request_id, "bad_request", "vault.seal requires data_b64")
	}
	plain, dec_err := base64.decode(in_.data_b64, allocator = context.temp_allocator)
	defer if len(plain) > 0 do crypto.zero_explicit(raw_data(plain), len(plain))
	if dec_err != nil do return bridge_local_response_error(request_id, "bad_request", "data_b64 is not valid base64")
	token, ok := vault.seal(plain, kr, context.temp_allocator)
	if !ok do return bridge_local_response_error(request_id, "internal", "vault seal failed")
	data, enc_ok := vault.wire_encode(Agent_Vault_Seal_Result{token = token}, context.temp_allocator)
	if !enc_ok do return bridge_local_response_error(request_id, "internal", "could not encode result")
	return bridge_local_response_data(request_id, data)
}

@(private = "file")
agent_vault_open :: proc(request_id, params: string, kr: ^vault.Vault_Keyring) -> string {
	in_: Agent_Vault_Open_Params
	if json.unmarshal_string(params, &in_, allocator = context.temp_allocator) != nil || in_.sealed == "" {
		return bridge_local_response_error(request_id, "bad_request", "vault.open requires sealed")
	}
	plain, res := vault.open(in_.sealed, kr, context.temp_allocator)
	defer if len(plain) > 0 do crypto.zero_explicit(raw_data(plain), len(plain))
	if res != .Ok do return bridge_local_response_error(request_id, agent_vault_open_error(res), "vault token could not be opened")
	encoded, enc_err := base64.encode(transmute([]byte)plain, allocator = context.temp_allocator)
	if enc_err != nil do return bridge_local_response_error(request_id, "internal", "could not encode result")
	defer crypto.zero_explicit(raw_data(encoded), len(encoded))
	data, ok := vault.wire_encode(Agent_Vault_Open_Result{data_b64 = encoded}, context.temp_allocator)
	if !ok do return bridge_local_response_error(request_id, "internal", "could not encode result")
	defer crypto.zero_explicit(raw_data(data), len(data))
	return bridge_local_response_data(request_id, data)
}

@(private = "file")
agent_vault_call :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record, kr: ^vault.Vault_Keyring) -> string {
	in_: Agent_Vault_Call_Params
	if json.unmarshal_string(params, &in_, allocator = context.temp_allocator) != nil || in_.op == "" {
		return bridge_local_response_error(request_id, "bad_request", "vault.call requires op and params")
	}
	refused :: "refused"
	result: string
	ok: bool
	switch in_.op {
	case vault.ORACLE_OP_CHANNEL_SEAL_AUTHORED:
		p: channelvault.Oracle_Seal_Authored_Params
		if json.unmarshal_string(in_.params, &p, allocator = context.temp_allocator) != nil do break
		defer if len(p.plaintext) > 0 do crypto.zero_explicit(raw_data(p.plaintext), len(p.plaintext))
		// An agent authors replies only as itself.
		if p.scope.agent_instance_id == "" || p.scope.agent_instance_id != rec.agent_instance_id {
			return bridge_local_response_error(request_id, refused, "channel scope names another agent")
		}
		token, proof, authored := channelvault.seal_authored(p.scope, p.plaintext, kr, context.temp_allocator)
		if !authored do break
		result, ok = vault.wire_encode(channelvault.Oracle_Seal_Authored_Result{token = token, proof = proof}, context.temp_allocator)
	case vault.ORACLE_OP_CHANNEL_SIGN_QUESTION:
		p: channelvault.Oracle_Sign_Question_Params
		if json.unmarshal_string(in_.params, &p, allocator = context.temp_allocator) != nil do break
		if p.scope.agent_instance_id == "" || p.scope.agent_instance_id != rec.agent_instance_id {
			return bridge_local_response_error(request_id, refused, "channel scope names another agent")
		}
		proof, signed := channelvault.sign_authored_question(p.scope, p.body, p.group, kr, context.temp_allocator)
		if !signed do break
		result, ok = vault.wire_encode(channelvault.Oracle_Sign_Question_Result{proof = proof}, context.temp_allocator)
	case vault.ORACLE_OP_TOPIC_KEY_TAG:
		p: topicvault.Oracle_Key_Tag_Params
		if json.unmarshal_string(in_.params, &p, allocator = context.temp_allocator) != nil do break
		tag, tagged := topicvault.key_tag(p.key, p.project, p.role, kr)
		if !tagged do break
		result, ok = vault.wire_encode(topicvault.Oracle_Key_Tag_Result{tag = tag}, context.temp_allocator)
	case:
		return bridge_local_response_error(request_id, refused, strings.concatenate({"unknown vault operation: ", in_.op}, context.temp_allocator))
	}
	if !ok do return bridge_local_response_error(request_id, "bad_request", "vault operation failed")
	return bridge_local_response_data(request_id, result)
}
