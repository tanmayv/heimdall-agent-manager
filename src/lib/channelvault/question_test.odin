package channelvault

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(test)
test_question_proof_authenticates_the_exact_sealed_fields_and_scope :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	kr:=bot_channel_vault_test_keyring(t)
	defer vault.keyring_wipe(&kr)
	group,invalid:=contracts.multi_question_parse(`{"version":1,"questions":[{"id":"q","text":"Choose one","options":[{"id":"a","label":"First"}]}]}`,false)
	if !testing.expect(t,invalid=="",invalid) do return
	group.questions[0].text,_=vault.seal_string(group.questions[0].text,&kr,context.temp_allocator)
	group.questions[0].options[0].label,_=vault.seal_string("First",&kr,context.temp_allocator)
	body,_:=vault.seal_string("Original question",&kr,context.temp_allocator)
	bundle:=contracts.bot_channel_question_bundle(body,group)
	req:=bot_channel_vault_test_request(&kr,"open_question",bundle)
	proof,signed:=sign_authored_question(reply_scope(req),body,group,&kr,context.temp_allocator)
	if !testing.expect(t,signed) do return
	req.source_proof=proof
	opened:=bot_channel_vault_test_convert(t,req,&kr,"ok")
	out: contracts.Bot_Channel_Question_Bundle
	if !testing.expect(t,json.unmarshal_string(opened,&out,allocator=context.temp_allocator)==nil && len(out.group.questions)==1) do return
	testing.expect(t,out.body=="Original question" && out.group.questions[0].text=="Choose one" && out.group.questions[0].options[0].label=="First")
	mismatch:=req
	mismatch.reply_message_id="msg_other"
	_ = bot_channel_vault_test_convert(t,mismatch,&kr,"invalid_scope")
	changed:=group
	changed.questions[0].options[0].label,_=vault.seal_string("Different label",&kr,context.temp_allocator)
	altered:=bot_channel_vault_test_request(&kr,"open_question",contracts.bot_channel_question_bundle(body,changed))
	altered.source_proof=proof
	_ = bot_channel_vault_test_convert(t,altered,&kr,"invalid_scope")
	not_authorized:=bot_channel_vault_test_request(&kr,"open",body)
	not_authorized.source_proof=proof
	_ = bot_channel_vault_test_convert(t,not_authorized,&kr,"invalid_scope")
	oversized,_:=vault.seal_string(strings.repeat("z",contracts.BOT_CHANNEL_QUESTION_MAX_BYTES),&kr,context.temp_allocator)
	proof,signed=sign_authored_question(reply_scope(req),oversized,group,&kr,context.temp_allocator)
	testing.expect(t,!signed && proof=="","oversize forms retain the web path; the sensitive lane cap does not grow")
}
