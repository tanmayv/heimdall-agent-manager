package bots

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import platform "odin_test:hub/platform"
import channelvault "odin_test:lib/channelvault"
import vault "odin_test:lib/vault"

Quote_Send_Fixture :: struct {
	targets: [dynamic]string,
	fail_quote: channel.Channel_Error_Kind,
	account: string,
	recipient: string,
}

quote_send_account :: proc(raw: rawptr) -> string { return (^Quote_Send_Fixture)(raw).account }

quote_send_plain :: proc(raw: rawptr, chat, body: string) -> (string,channel.Channel_Error) {
	return quote_send_native(raw,chat,body,"")
}

quote_send_native :: proc(raw: rawptr, chat, body, target: string) -> (string,channel.Channel_Error) {
	f := (^Quote_Send_Fixture)(raw)
	f.recipient=chat
	append(&f.targets,strings.clone(target,context.allocator))
	if target!="" && f.fail_quote!=.None do return "",{kind=f.fail_quote}
	return fmt.aprintf("accepted-%d",len(f.targets)),{}
}

quote_test_author :: proc(t: ^testing.T, s: ^Bots_Service, svc: ^content.Content_Service, kr: ^vault.Vault_Keyring, inst: domain.Agent_Instance, source, body: string) -> string {
	scope, origin, err := prepare_canonical_reply(s,inst,source)
	if !testing.expect(t,err.code==.None && scope.input_message_id==source && origin.route_status==domain.REPLY_ROUTE_EXPLICIT,err.message) do return ""
	token, proof, sealed := channelvault.seal_authored(scope,body,kr)
	if !testing.expect(t,sealed) do return ""
	snapshot:=inst
	auth:=contracts.Auth_Context{kind=.Instance_Token,user_id=string(inst.owner_user_id),agent_instance_id=inst.agent_instance_id}
	msg, saved, save_err := content.send_agent_message_with_id(svc,auth,inst.agent_instance_id,{body=token,reply_to_message_id=source},
		scope.reply_message_id,&snapshot,{source,proof})
	if !testing.expect(t,saved && save_err.code==.None,save_err.message) do return ""
	return msg.message_id
}

quote_test_ingress :: proc(t: ^testing.T, s: ^Bots_Service, svc: ^content.Content_Service, provider, account, external_id, target, body: string) -> domain.Chat_Message {
	event := channel.Inbound{
		kind=.Text,chat_is_private=true,provider_time="2026-11-17T12:00:01Z",
		update_key=fmt.tprintf("%s:%s:%s",provider,account,external_id),
		external_chat_id="fake-recipient",external_user_id="fake-sender",external_message_id=external_id,text=body,
		quote={present=target!="",message_id=target},
	}
	result, err := accept_canonical_channel_text(s,svc,provider,event)
	if !testing.expect(t,result.disposition==.Handled && err.code==.None && result.message_id!="",err.message) do return {}
	msg, found, read_err := iface.content_get_message(svc.content,result.message_id)
	testing.expect(t,found && read_err.code==.None,read_err.message)
	return msg
}

quote_test_expect_original :: proc(t: ^testing.T, s: ^Bots_Service, kr: ^vault.Vault_Keyring, msg: domain.Chat_Message, target, plain: string) {
	display := channel_quote_display(s,msg)
	if !testing.expect(t,display.present && display.message_id==target) do return
	if target=="" {
		testing.expect_value(t,display.body,"")
		return
	}
	text, opened := vault.open(display.body,kr)
	testing.expect(t,opened==.Ok && text==plain && display.body!=plain,"the link resolves the sealed canonical original")
}

@(test)
test_canonical_telegram_quote_round_trip :: proc(t: ^testing.T) { quote_round_trip(t,"telegram") }

@(test)
test_canonical_whatsapp_quote_round_trip :: proc(t: ^testing.T) { quote_round_trip(t,"whatsapp") }

quote_round_trip :: proc(t: ^testing.T, provider: string) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Vault_Roundtrip
	if !testing.expect(t,roundtrip_boot(t,&f)) do return
	defer activation_fixture_close(&f.fixture)
	defer vault.keyring_wipe(&f.kr)
	af:=&f.fixture
	s:=&af.pair.service
	repo:=&af.repos.bots
	sender := Quote_Send_Fixture{account="123"}
	a := channel.Channel_Adapter{ctx=&sender,provider=provider,send_text=quote_send_plain,
		quote_account=quote_send_account,send_text_quote=quote_send_native}
	svc := content.Content_Service{content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&af.pair.clock,ids=&af.ids,
		reply_proof={ctx=s,commit=record_canonical_reply_proof}}
	s.canonical_content=&svc
	clock:=platform.Clock{now=pairing_test_clock}
	s.clock=&clock
	if provider=="telegram" {
		s.canonical_telegram=true
		s.adapter=&a
	} else {
		s.canonical_whatsapp_owner="alice"
		s.whatsapp=&a
		a.reply_window_ms=channel.WHATSAPP_REPLY_WINDOW_MS
	}
	active, activation_err := set_web_activation(s,"alice",true,0)
	if !testing.expect(t,activation_err.code==.None,activation_err.message) do return
	if !make_conversion_binding(t,af,"quote_binding",provider,1) do return
	first := quote_test_ingress(t,s,&svc,provider,"123","70","","canonical original")
	if first.message_id=="" do return
	text_quote := quote_test_ingress(t,s,&svc,provider,"123","71","70","follow-up")
	quote_test_expect_original(t,s,&f.kr,text_quote,first.message_id,"canonical original")
	unknown := quote_test_ingress(t,s,&svc,provider,"123","72","unknown-provider-id","unknown reply")
	quote_test_expect_original(t,s,&f.kr,unknown,"","")
	wrong_account := quote_test_ingress(t,s,&svc,provider,"456","73","70","another account")
	quote_test_expect_original(t,s,&f.kr,wrong_account,"","")
	forged := text_quote
	forged.owner_user_id="bob"
	testing.expect(t,!channel_quote_display(s,forged).present)
	forged=text_quote
	forged.conversation_id="another-conversation"
	testing.expect(t,!channel_quote_display(s,forged).present)

	inst, found, read_err := iface.agent_get_instance(&af.repos.agents,active.agent_instance_id)
	if !testing.expect(t,found && read_err.code==.None,read_err.message) do return
	original_response := strings.repeat("authenticated agent reply ",190,context.temp_allocator)
	reply := quote_test_author(t,s,&svc,&f.kr,inst,first.message_id,original_response)
	if reply=="" do return
	bots_canonical_egress_tick(s,provider,bots_now_ms(s))
	if !testing.expect(t,len(sender.targets)==2 && sender.targets[0]=="70" && sender.targets[1]=="" && sender.recipient=="fake-recipient",
		"only the primary part uses the exact R7 source and original recipient") {
		return
	}
	// Replying to either accepted provider part resolves the one shared message.
	for target in ([]string{"accepted-1","accepted-2"}) {
		follow := quote_test_ingress(t,s,&svc,provider,"123",strings.concatenate({target,"-follow"},context.temp_allocator),target,"quoted bot response")
		quote_test_expect_original(t,s,&f.kr,follow,reply,original_response)
	}
	wrong_receipt_account := quote_test_ingress(t,s,&svc,provider,"456","79","accepted-1","foreign receipt")
	quote_test_expect_original(t,s,&f.kr,wrong_receipt_account,"","")
	if !testing.expect(t,sqlite.exec(&af.pair.conn,fmt.tprintf("DELETE FROM chat_messages WHERE message_id='%s';",reply))) do return
	follow_after_purge := quote_test_ingress(t,s,&svc,provider,"123","81","accepted-1","original deleted")
	quote_test_expect_original(t,s,&f.kr,follow_after_purge,"","")

	sender.fail_quote=.Quote_Unavailable
	fallback := quote_test_author(t,s,&svc,&f.kr,inst,first.message_id,"safe fallback")
	if fallback=="" do return
	bots_canonical_egress_tick(s,provider,bots_now_ms(s))
	testing.expect(t,len(sender.targets)==4 && sender.targets[2]=="70" && sender.targets[3]=="","only a definite quote rejection permits one unquoted retry")
	status, _ := repo.channel_reply_state(repo.ctx,fallback,"alice")
	testing.expect_value(t,status,"sent")
	sender.fail_quote=.Transient
	uncertain := quote_test_author(t,s,&svc,&f.kr,inst,first.message_id,"must not be sent twice")
	if uncertain=="" do return
	bots_canonical_egress_tick(s,provider,bots_now_ms(s))
	bots_canonical_egress_tick(s,provider,bots_now_ms(s)+10_000)
	testing.expect_value(t,len(sender.targets),5)
	status, _ = repo.channel_reply_state(repo.ctx,uncertain,"alice")
	testing.expect_value(t,status,"unknown")

	// If the configured provider account changes, regular source-bound text
	// still sends, but a reference from the old account never rides with it.
	sender.account="456"
	sender.fail_quote=.None
	new_account_reply := quote_test_author(t,s,&svc,&f.kr,inst,first.message_id,"unquoted after provider change")
	if new_account_reply=="" do return
	bots_canonical_egress_tick(s,provider,bots_now_ms(s))
	testing.expect(t,len(sender.targets)==6 && sender.targets[5]=="")
	old_account_quote := quote_test_ingress(t,s,&svc,provider,"123","82","accepted-6","cannot quote a receipt from another account")
	quote_test_expect_original(t,s,&f.kr,old_account_quote,"","")

	revoked := iface.binding_revoke(repo,"quote_binding",CONVERSION_AT)
	if !testing.expect(t,revoked.code==.None,revoked.message) do return
	quote_test_expect_original(t,s,&f.kr,text_quote,"","")
	if !make_conversion_binding(t,af,"replacement_quote_binding",provider,2) do return
	cross_binding := quote_test_ingress(t,s,&svc,provider,"123","83","70","cannot quote an older pairing")
	quote_test_expect_original(t,s,&f.kr,cross_binding,"","")
}
