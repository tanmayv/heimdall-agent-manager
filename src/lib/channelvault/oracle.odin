package channelvault

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// Delegated (oracle) forms of the author-side operations. A delegated keyring holds
// no key, so ham-ctl sends the structured inputs to the key holder (its local
// bridge), which runs the same procedure with its real keyring and returns only the
// result. The wire shapes below are shared by both sides.

Oracle_Seal_Authored_Params :: struct {
	scope:     Reply_Scope,
	plaintext: string,
}

Oracle_Seal_Authored_Result :: struct {
	token: string,
	proof: string,
}

Oracle_Sign_Question_Params :: struct {
	scope: Reply_Scope,
	body:  string,
	group: contracts.Multi_Question_Group,
}

Oracle_Sign_Question_Result :: struct {
	proof: string,
}

@(private)
seal_authored_delegated :: proc(scope: Reply_Scope, plaintext: string, kr: ^vault.Vault_Keyring, allocator := context.allocator) -> (token, source_proof: string, ok: bool) {
	params, err := json.marshal(Oracle_Seal_Authored_Params{scope, plaintext}, allocator = context.temp_allocator)
	if err != nil do return "", "", false
	defer wipe(string(params))
	raw, called := kr.oracle.call(vault.ORACLE_OP_CHANNEL_SEAL_AUTHORED, string(params), context.temp_allocator)
	if !called do return "", "", false
	out: Oracle_Seal_Authored_Result
	if json.unmarshal_string(raw, &out, allocator = context.temp_allocator) != nil do return "", "", false
	if !vault.is_armored(out.token) || len(out.proof) != 64 do return "", "", false
	return strings.clone(out.token, allocator), strings.clone(out.proof, allocator), true
}

@(private)
sign_authored_question_delegated :: proc(scope: Reply_Scope, body: string, group: contracts.Multi_Question_Group, kr: ^vault.Vault_Keyring, allocator := context.allocator) -> (string, bool) {
	params, err := json.marshal(Oracle_Sign_Question_Params{scope, body, group}, allocator = context.temp_allocator)
	if err != nil do return "", false
	raw, called := kr.oracle.call(vault.ORACLE_OP_CHANNEL_SIGN_QUESTION, string(params), context.temp_allocator)
	if !called do return "", false
	out: Oracle_Sign_Question_Result
	if json.unmarshal_string(raw, &out, allocator = context.temp_allocator) != nil || len(out.proof) != 64 do return "", false
	return strings.clone(out.proof, allocator), true
}
