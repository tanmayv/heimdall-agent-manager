package http

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import content "odin_test:hub/service/content"
import bots "odin_test:hub/service/bots"
import vault "odin_test:lib/vault"

Conversation_Write_State :: struct {
	generation: i64,
	enabled: bool,
	instance_id: string,
	denial: domain.Domain_Error,
}
Conversation_Write_Policy :: struct {
	ctx: rawptr,
	read: proc(ctx: rawptr, auth: contracts.Auth_Context, cid: string) -> (Conversation_Write_State, domain.Domain_Error),
	deliver: proc(ctx: rawptr, svc: ^content.Content_Service, auth: contracts.Auth_Context, m: domain.Chat_Message, generation: i64) -> content.Message_Delivery,
}
conversation_write_state :: proc(h: ^Content_Handlers, auth: contracts.Auth_Context, cid: string) -> (Conversation_Write_State, domain.Domain_Error) {
	if h.write_policy.read == nil do return {}, {}
	return h.write_policy.read(h.write_policy.ctx, auth, cid)
}

conversation_control_allowed :: proc(h: ^Content_Handlers, auth: contracts.Auth_Context, cid: string, require_live := false) -> domain.Domain_Error {
	state, err := conversation_write_state(h, auth, cid)
	if err.code != .None do return err
	if state.denial.code != .None do return state.denial
	if state.generation == 0 do return {}
	if !state.enabled do return domain.domain_error(.Conflict, "this conversation is paused")
	if require_live do return conversation_require_live(h.content.agents, state.instance_id)
	return {}
}

// Only a committed winner invokes the ordinary delivery and WebSocket effects.
// Admission, receipt, sealed message, and preview share the same database transaction.
send_generation_message :: proc(h: ^Content_Handlers, auth: contracts.Auth_Context, cid: string, input: content.Message_Input, body: string) -> (domain.Chat_Message, content.Message_Delivery, bool, domain.Domain_Error) {
	value, parse_err := json.parse(body, parse_integers=true, allocator=context.temp_allocator)
	obj, object_ok := value.(json.Object)
	key, key_ok := obj["idempotency_key"].(json.String)
	expected, generation_ok := obj["activation_generation"].(json.Integer)
	if parse_err != nil || !object_ok || !key_ok || len(strings.trim_space(string(key))) == 0 || len(key) > 128 || !generation_ok || expected < 1 do return {}, {}, false, domain.domain_error(.Validation_Failed, "a request key and activation generation are required")
	_, _, payload, seal_result := vault.envelope_parse(input.body, context.temp_allocator)
	defer delete(payload, context.temp_allocator)
	if seal_result != .Ok do return {}, {}, false, domain.domain_error(.Validation_Failed, "this conversation requires a vault-sealed message")
	id := content.scoped_message_id("msg_web_", cid, string(key))
	defer delete(id)
	uow, begun, err := iface.unit_of_work_begin(h.content.uow_factory)
	if !begun do return {}, {}, false, err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	state, policy_err := conversation_write_state(h, auth, cid)
	if policy_err.code != .None do return {}, {}, false, policy_err
	if state.denial.code != .None do return {}, {}, false, state.denial
	if state.generation == 0 do return {}, {}, false, domain.domain_error(.Conflict, "conversation identity changed")
	repo := &uow.repos.content
	if repo.claim_message_request == nil do return {}, {}, false, domain.domain_error(.Internal_Error, "chat receipt repository is unavailable")
	inserted, claim_err := repo.claim_message_request(repo.ctx, id)
	if claim_err.code != .None do return {}, {}, false, claim_err
	if !inserted {
		saved, found, get_err := iface.content_get_message(repo, id)
		if !found do return {}, {}, false, get_err
		body_matches := saved.body==input.body
		meta_matches := client_voice_metadata_equal(saved.metadata_json,input.metadata_json)
		if repo.message_request_body_digest!=nil {
			digest, digest_err := repo.message_request_body_digest(repo.ctx,id)
			if digest_err.code!=.None do return {},{},false,digest_err
			if digest!="" {
				body_matches = digest==contracts.bot_channel_vault_sha256_hex(transmute([]byte)input.body,context.temp_allocator)
				meta_matches = input.metadata_json==""
			}
		}
		if saved.conversation_id != cid || string(saved.owner_user_id) != auth.user_id ||
		   !body_matches || saved.artifact_ids_json != artifact_json_or_empty(input.artifact_ids_json) ||
		   !meta_matches {
			return {}, {}, false, domain.domain_error(.Conflict, "this request key already belongs to another message")
		}
		return saved, {.Pending, contracts.MESSAGE_DELIVERY_REASON_DELIVERY_UNAVAILABLE}, false, {}
	}
	if !state.enabled || i64(expected) != state.generation do return {}, {}, false, domain.domain_error(.Conflict, "conversation activation changed; refresh before sending")
	local := h.content^
	local.content = repo
	local.agents = &uow.repos.agents
	input := input
	note := bots.prepare_web_voice_note(h.voice_notes,uow.repos,auth,input)
	hold := note.artifact_id!="" && note.fallback==""
	if note.artifact_id!="" {
		digest := contracts.bot_channel_vault_sha256_hex(transmute([]byte)input.body,context.temp_allocator)
		if digest_err:=repo.set_message_request_body_digest(repo.ctx,id,digest); digest_err.code!=.None do return {},{},false,digest_err
		input.metadata_json=bots.web_voice_note_fallback("transcription failed" if hold else note.fallback)
	}
	m, saved, write_err := content.persist_user_message(&local, auth, cid, input, id, state.generation if hold else 0)
	if !saved do return {}, {}, false, write_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, {}, false, commit_err
	m.message_id = strings.clone(id, context.temp_allocator)
	if hold {
		final, won, _ := bots.finish_web_voice_note(h.voice_notes,h.content,m,note)
		if !won do return m,{.Pending,"transcribing"},false,{}
		m=final
	}
	if m.message_status=="transcription_cancelled" do return m,{.Pending,m.message_status},true,{}
	if h.write_policy.deliver != nil do return m, h.write_policy.deliver(h.write_policy.ctx,h.content,auth,m,state.generation), true, {}
	delivery, _ := content.deliver_user_message(h.content, auth, cid, m)
	return m, delivery, true, {}
}

// Compare only the client-owned namespace, not server-added markers such as
// action_card_outcome. Map order and equivalent JSON number encodings are not
// request identity, but different sealed playback excerpts are.
client_voice_metadata_equal :: proc(stored, incoming: string) -> bool {
	left := client_voice_metadata(stored)
	right := client_voice_metadata(incoming)
	if len(left) != len(right) do return false
	for key, expected in left {
		actual, found := right[key]
		if !found || !client_voice_field_equal(expected, actual) do return false
	}
	return true
}

client_voice_metadata :: proc(raw: string) -> json.Object {
	if raw == "" do return nil
	value, err := json.parse_string(raw, parse_integers=true, allocator=context.temp_allocator)
	obj, ok := value.(json.Object)
	if err != nil || !ok do return nil
	voice, _ := obj["voice"].(json.Object)
	return voice
}

client_voice_field_equal :: proc(a, b: json.Value) -> bool {
	#partial switch v in a {
	case json.String:
		text, ok := b.(json.String)
		return ok && v == text
	case json.Integer:
		if num, ok := b.(json.Integer); ok do return v == num
		if num, ok := b.(json.Float); ok && -9223372036854775808.0 <= num && num < 9223372036854775808.0 {
			return i64(v) == i64(num) && f64(i64(num)) == num
		}
	case json.Float:
		if num, ok := b.(json.Float); ok do return v == num
		if _, ok := b.(json.Integer); ok do return client_voice_field_equal(b,a)
	}
	return false
}

conversation_require_live :: proc(repo: ^iface.Agent_Repository, instance_id: string) -> domain.Domain_Error {
	inst, found, instance_err := iface.agent_get_instance(repo, instance_id)
	defer domain.agent_instance_destroy(&inst)
	if !found do return instance_err
	switch inst.runtime_status {
	case "running", "idle", "busy": return {}
	case: return domain.domain_error(.Conflict, "start the agent and wait until it is running before sending")
	}
}
