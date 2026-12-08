package channelvault

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:encoding/json"
import "core:mem"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(private)
QUESTION_PROOF_PURPOSE :: "heimdall-bot-author-question-v1"

// Authenticate the exact sealed body and metadata that the web form stores.
// This author-side operation never accepts a Hub request.
sign_authored_question :: proc(scope: Reply_Scope, body: string, group: contracts.Multi_Question_Group, kr: ^vault.Vault_Keyring, allocator := context.allocator) -> (string,bool) {
	if !reply_scope_valid(scope) || kr==nil || !vault.keyring_validate(kr) || vault.keyring_user_id(kr)!=scope.owner_user_id do return "",false
	if vault.keyring_is_delegated(kr) do return sign_authored_question_delegated(scope,body,group,kr,allocator)
	vid, epoch, _, parsed := vault.envelope_header(body)
	if parsed!=.Ok || vid!=kr.vault_id do return "",false
	key, have := vault.keyring_key_for_epoch(kr,epoch)
	payload := contracts.bot_channel_question_bundle(body,group)
	if !have || payload=="" do return "",false
	record, ok := proof_data(scope,payload,QUESTION_PROOF_PURPOSE)
	if !ok do return "",false
	derived := proof_key(key)
	defer crypto.zero_explicit(&derived,size_of(derived))
	tag: [32]byte
	defer crypto.zero_explicit(&tag,size_of(tag))
	hmac.sum(.SHA256,tag[:],record,derived[:])
	return string(hex.encode(tag[:],allocator)),true
}

@(private)
open_question :: proc(req: contracts.Bot_Channel_Vault_Request,payload: string,kr: ^vault.Vault_Keyring,allocator: mem.Allocator) -> (string,string) {
	body: contracts.Bot_Channel_Question_Bundle
	if json.unmarshal_string(payload,&body,allocator=context.temp_allocator)!=nil do return "","invalid_scope"
	vid, epoch, _, parsed := vault.envelope_header(body.body)
	if parsed!=.Ok || vid!=kr.vault_id do return "","invalid_scope"
	key, have := vault.keyring_key_for_epoch(kr,epoch)
	if !have do return "","key_unavailable"
	record, ok := proof_data(reply_scope(req),payload,QUESTION_PROOF_PURPOSE)
	tag, tag_ok := hex.decode(transmute([]byte)req.source_proof,context.temp_allocator)
	defer wipe(string(tag))
	derived := proof_key(key)
	defer crypto.zero_explicit(&derived,size_of(derived))
	if !ok || !tag_ok || len(tag)!=32 || !hmac.verify(.SHA256,tag,record,derived[:]) do return "","invalid_scope"
	// Validate the exact shape before opening any field.
	raw_group, enc := json.marshal(body.group,allocator=context.temp_allocator)
	if enc!=nil do return "","invalid_scope"
	body.group, _ = contracts.multi_question_parse(string(raw_group),true)
	if len(body.group.questions)==0 || !contracts.multi_question_valid_text(body.body,true,65536) do return "","invalid_scope"
	opens := make([dynamic]string,context.temp_allocator)
	defer for plain in opens do wipe(plain)
	body.body, ok = open_question_field(body.body,kr,&opens)
	if !ok do return "","invalid_scope"
	for &question in body.group.questions {
		question.text, ok = open_question_field(question.text,kr,&opens)
		if !ok do return "","invalid_scope"
		for &option in question.options {
			option.label, ok = open_question_field(option.label,kr,&opens)
			if !ok do return "","invalid_scope"
		}
	}
	raw, err := json.marshal(body,allocator=allocator)
	if err!=nil || len(raw)>contracts.BOT_CHANNEL_QUESTION_MAX_BYTES {
		wipe(string(raw))
		delete(raw,allocator)
		return "","invalid_scope"
	}
	return string(raw),"ok"
}

@(private="file")
open_question_field :: proc(sealed: string,kr: ^vault.Vault_Keyring,opens: ^[dynamic]string) -> (string,bool) {
	text, opened := vault.open(sealed,kr,context.temp_allocator)
	append(opens,text)
	return text,opened==.Ok && utf8.valid_string(text)
}
