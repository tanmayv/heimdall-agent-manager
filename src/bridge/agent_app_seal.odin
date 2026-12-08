package main

import "core:crypto"
import "core:encoding/json"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// ── agent.app.seal (bridge-local) ───────────────────────────────────────────
// `ham-ctl app` from an agent (grant, grant removal, volume delete, run secret and
// file inputs, stored secrets and secret references). The agent never holds the
// key, so its own bridge seals these app documents under the command label for it
// (by user decision, like agent shells and cross-bridge runs; agent roles and
// permissions will narrow this later).
//
// The service is narrow: it seals ONLY a document whose kind (or type) is one of
// the app documents below and whose members are exactly that document's members,
// so it can never produce a shell spec, a sealed op, a provider profile, a voice
// secret or an agent run. Executed orders get a fresh nonce and timestamp from
// this bridge; the target bridge still checks binding, boot and freshness.

Agent_App_Seal_Params :: struct {
	document: string,
}

Agent_App_Seal_Result :: struct {
	sealed: string,
}

// Agent_App_Shape is one app document: its discriminator value and exact members.
@(private = "file")
Agent_App_Shape :: struct {
	name:     string,
	texts:    []string,
	integers: []string,
	order:    bool, // an executed order: nonce and timestamp are set by this bridge
}

// The exact members of each app document (app_grant.odin, app_run.odin,
// app_data.odin). Package-level so the slices outlive agent_app_shape.
@(private = "file", rodata)
agent_app_grant_texts := [?]string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "project_id", "project_path", "manifest_path", "ref_kind", "ref"}
@(private = "file", rodata)
agent_app_grant_remove_texts := [?]string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id"}
@(private = "file", rodata)
agent_app_volume_delete_texts := [?]string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "name"}
@(private = "file", rodata)
agent_app_run_input_texts := [?]string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "env_id", "input", "name", "data"}
@(private = "file", rodata)
agent_app_secret_texts := [?]string{"type", "app_id", "env_id", "name", "value"}
@(private = "file", rodata)
agent_app_secret_reference_texts := [?]string{"type", "app_id", "env_id", "name", "from_app_id", "from_env_id", "from_name"}
@(private = "file", rodata)
agent_app_order_integers := [?]string{"timestamp"}
@(private = "file", rodata)
agent_app_run_input_integers := [?]string{"timestamp", "offset"}

// agent_app_shape returns the shape of a document's kind or type, or false.
@(private = "file")
agent_app_shape :: proc(discriminator, value: string) -> (shape: Agent_App_Shape, ok: bool) {
	switch discriminator {
	case "kind":
		switch value {
		case APP_GRANT_OP_PUT:
			return {value, agent_app_grant_texts[:], agent_app_order_integers[:], true}, true
		case APP_GRANT_OP_REMOVE:
			return {value, agent_app_grant_remove_texts[:], agent_app_order_integers[:], true}, true
		case contracts.APP_VOLUME_DELETE_COMMAND:
			return {value, agent_app_volume_delete_texts[:], agent_app_order_integers[:], true}, true
		case APP_RUN_SECRET, APP_RUN_FILE:
			return {value, agent_app_run_input_texts[:], agent_app_run_input_integers[:], true}, true
		}
	case "type":
		switch value {
		case contracts.APP_SECRET_DOCUMENT:
			return {value, agent_app_secret_texts[:], nil, false}, true
		case contracts.APP_SECRET_REFERENCE_DOCUMENT:
			return {value, agent_app_secret_reference_texts[:], nil, false}, true
		}
	}
	return {}, false
}

// agent_app_seal_document checks one app document and returns the exact plaintext
// to seal (with this bridge's nonce and timestamp for an order), or a refusal.
agent_app_seal_document :: proc(document: string, now_ms: i64, nonce: string) -> (plaintext: string, problem: string) {
	if len(document) == 0 || len(document) > APP_RUN_INPUT_MAX do return "", "the app document is empty or too large"
	parsed, err := json.parse_string(document, .JSON, true, context.temp_allocator)
	if err != nil do return "", "the app document is not a JSON object"
	object, is_object := parsed.(json.Object)
	if !is_object do return "", "the app document is not a JSON object"
	discriminator := "kind"
	value, has_kind := object["kind"].(json.String)
	if !has_kind {
		discriminator = "type"
		has_type: bool
		value, has_type = object["type"].(json.String)
		if !has_type || "kind" in object do return "", "refused: not an app document"
	} else if "type" in object do return "", "refused: not an app document"
	shape, known := agent_app_shape(discriminator, string(value))
	if !known do return "", "refused: not an app document"
	exact, ok := app_fields_exact(document, shape.texts, shape.integers)
	if !ok do return "", "refused: the app document has unexpected or missing members"
	if !shape.order do return document, ""
	exact["nonce"] = json.String(nonce)
	exact["timestamp"] = json.Integer(now_ms)
	bytes, merr := json.marshal(exact, allocator = context.temp_allocator)
	if merr != nil do return "", "the app document could not be encoded"
	return string(bytes), ""
}

bridge_agent_app_seal_rpc :: proc(request_id, params: string) -> string {
	in_: Agent_App_Seal_Params
	if !vault.wire_decode(params, &in_) do return bridge_local_response_error(request_id, "bad_request", "invalid app seal params")
	random_bytes: [16]byte
	crypto.rand_bytes(random_bytes[:])
	plaintext, problem := agent_app_seal_document(in_.document, agent_run_remote_backend.now_ms(), vault.hex_encode_lower(random_bytes[:], context.temp_allocator))
	if problem != "" do return bridge_local_response_error(request_id, "refused", problem)
	defer crypto.zero_explicit(raw_data(plaintext), len(plaintext))
	sealed, sealed_ok := agent_run_remote_backend.seal(plaintext)
	if !sealed_ok do return bridge_local_response_error(request_id, "vault_locked", "vault is locked on this bridge; the app document cannot be sealed")
	data, encoded := vault.wire_encode(Agent_App_Seal_Result{sealed}, context.temp_allocator)
	if !encoded do return bridge_local_response_error(request_id, "internal", "could not encode the sealed app document")
	return bridge_local_response_data(request_id, data)
}
