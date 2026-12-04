package contracts

import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"

BRIDGE_FEATURE_BOT_CHANNEL_VAULT_V1 :: "bot_channel_vault_v1"
BOT_CHANNEL_VAULT_REQUEST_FRAME :: "bot_channel_vault"
BOT_CHANNEL_VAULT_RESULT_FRAME :: "bot_channel_vault_result"
BOT_CHANNEL_VAULT_MAX_PLAINTEXT :: 16_384
BOT_CHANNEL_VAULT_MAX_TOKEN :: 24_576
BOT_CHANNEL_VAULT_MAX_FRAME :: 40_000
// The extra base64 wrapper must still fit the established sensitive WS lane.
// Oversized questions remain in the signed-in web form.
BOT_CHANNEL_QUESTION_MAX_BYTES :: 28_000
BOT_CHANNEL_VAULT_MAX_AGE_MS :: 5_000
BRIDGE_FEATURE_BOT_CHANNEL_ARTIFACT_V1 :: "bot_channel_artifact_v1"
BOT_CHANNEL_ARTIFACT_OPERATION :: "seal_media_artifact"
BOT_CHANNEL_ARTIFACT_MAX_AGE_MS :: 30_000
// One ordinary vault:v2 artifact. The large response carries its existing
// base64 armor directly, without wrapping it in another base64 string.
BOT_CHANNEL_ARTIFACT_MAX_TOKEN :: ((ARTIFACT_MAX_CONTENT_BYTES + 28 + 2) / 3) * 4 + 128
BOT_CHANNEL_ARTIFACT_MAX_WIRE :: BOT_CHANNEL_ARTIFACT_MAX_TOKEN + 4096

bot_channel_vault_max_age :: proc(operation: string) -> i64 {
	return BOT_CHANNEL_ARTIFACT_MAX_AGE_MS if operation == BOT_CHANNEL_ARTIFACT_OPERATION else BOT_CHANNEL_VAULT_MAX_AGE_MS
}

// Body is padded standard base64. Seal accepts UTF-8 and seal_media accepts
// bounded provider bytes. Both return ordinary vault tokens. Open requires
// an ordinary text token and its author-only proof.
Bot_Channel_Vault_Request :: struct {
	type, request_id, operation: string,
	owner_user_id, bridge_id, agent_instance_id, conversation_id: string,
	activation_generation, expires_at_ms: i64,
	vault_id: string,
	vault_epoch: u32,
	provider, provider_event_id, binding_id: string,
	binding_generation: i64,
	input_message_id, reply_message_id, source_proof, scope_digest, body: string,
}

bot_channel_vault_seals :: proc(operation: string) -> bool {
	return operation=="seal" || operation=="seal_media" || operation==BOT_CHANNEL_ARTIFACT_OPERATION
}

bot_channel_vault_request_limit :: proc(operation: string) -> int {
	if operation==BOT_CHANNEL_ARTIFACT_OPERATION do return ARTIFACT_MAX_CONTENT_BYTES
	if bot_channel_vault_seals(operation) do return BOT_CHANNEL_VAULT_MAX_PLAINTEXT
	switch operation {
	case "open": return BOT_CHANNEL_VAULT_MAX_TOKEN
	case "open_question": return BOT_CHANNEL_QUESTION_MAX_BYTES
	}
	return 0
}

bot_channel_vault_result_limit :: proc(operation: string) -> int {
	if operation==BOT_CHANNEL_ARTIFACT_OPERATION do return BOT_CHANNEL_ARTIFACT_MAX_TOKEN
	if bot_channel_vault_seals(operation) do return BOT_CHANNEL_VAULT_MAX_TOKEN
	if operation=="open" do return BOT_CHANNEL_VAULT_MAX_PLAINTEXT
	if operation=="open_question" do return BOT_CHANNEL_QUESTION_MAX_BYTES
	return 0
}

Bot_Channel_Question_Bundle :: struct {body: string, group: Multi_Question_Group}

bot_channel_question_bundle :: proc(body: string, group: Multi_Question_Group) -> string {
	raw, err := json.marshal(Bot_Channel_Question_Bundle{body,group},allocator=context.temp_allocator)
	if err!=nil || len(raw)>BOT_CHANNEL_QUESTION_MAX_BYTES do return ""
	return string(raw)
}

Bot_Channel_Vault_Result :: struct {
	type, request_id, operation, status, scope_digest, body: string,
}

// Tokenization borrows the frame, never builds a DOM that copies Body. Only
// an actual root key qualifies; a nested type or a string value does not.
bot_channel_vault_frame_is :: proc(raw, frame_type: string) -> bool {
	tok := json.make_tokenizer(raw, .JSON, true)
	first, first_err := json.get_token(&tok)
	if first_err != nil || first.kind != .Open_Brace do return false
	depth := 1
	key_position := true
	for depth > 0 {
		value, err := json.get_token(&tok)
		if err != nil do return false
		if depth == 1 && key_position {
			key_position = false
			if value.kind == .String && value.text == "\"type\"" {
				colon, colon_err := json.get_token(&tok)
				if colon_err != nil || colon.kind != .Colon do return false
				kind, kind_err := json.get_token(&tok)
				return kind_err == nil && kind.kind == .String && len(kind.text) >= 2 && kind.text[1:len(kind.text)-1] == frame_type
			}
		}
		#partial switch value.kind {
		case .Open_Brace, .Open_Bracket: depth += 1
		case .Close_Brace, .Close_Bracket: depth -= 1
		case .Comma: if depth == 1 do key_position = true
		}
	}
	return false
}

// Metadata-only correlation digest. The connection identity and waiter
// source checks still apply. This is not the secret authorship proof.
bot_channel_vault_scope_digest :: proc(req: Bot_Channel_Vault_Request, allocator := context.allocator) -> (string, bool) {
	metadata := req
	metadata.scope_digest, metadata.body = "", ""
	raw, err := json.marshal(metadata, allocator = context.temp_allocator)
	defer if len(raw) > 0 do crypto.zero_explicit(raw_data(raw), len(raw))
	if err != nil do return "", false
	return bot_channel_vault_sha256_hex(raw, allocator), true
}

bot_channel_vault_sha256_hex :: proc(data: []byte, allocator := context.allocator) -> string {
	ctx: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return string(hex.encode(digest[:], allocator))
}
