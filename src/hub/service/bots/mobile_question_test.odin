package bots

import "core:encoding/json"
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

Mobile_Test_Send :: struct {
	account,now,body,quote,receipt: string,
	buttons: []channel.Question_Button,
	outbound, confirmations: int,
}

mobile_test_send_question :: proc(raw: rawptr,chat,body,quote: string,buttons: []channel.Question_Button) -> (string,channel.Channel_Error) {
	f:=(^Mobile_Test_Send)(raw)
	if chat!="fake-recipient" do return "",{kind=.Invalid_Request}
	f.body=strings.clone(body,context.temp_allocator)
	f.quote=strings.clone(quote,context.temp_allocator)
	f.buttons=make([]channel.Question_Button,len(buttons),context.temp_allocator)
	for item,i in buttons do f.buttons[i]={strings.clone(item.label,context.temp_allocator),strings.clone(item.payload,context.temp_allocator)}
	f.outbound+=1
	return fmt.aprintf("provider-%d",f.outbound),{}
}

mobile_test_send_text :: proc(raw: rawptr,chat,body: string) -> (string,channel.Channel_Error) {
	if strings.has_prefix(body,"Answer saved") || strings.has_prefix(body,"These questions") || strings.has_prefix(body,"That answer") {
		f:=(^Mobile_Test_Send)(raw)
		f.receipt=body
		f.confirmations+=1
		return strings.clone("confirmation"),{}
	}
	return mobile_test_send_question(raw,chat,body,"",nil)
}

mobile_test_send_quote :: proc(raw: rawptr,chat,body,quote: string) -> (string,channel.Channel_Error) {
	return mobile_test_send_question(raw,chat,body,quote,nil)
}

mobile_test_ack :: proc(raw: rawptr,id,receipt: string) -> channel.Channel_Error {
	f:=(^Mobile_Test_Send)(raw)
	f.receipt=receipt
	f.confirmations+=1
	return {}
}

mobile_test_account :: proc(raw: rawptr) -> string {return (^Mobile_Test_Send)(raw).account}
mobile_test_clock :: proc(raw: rawptr) -> string {return (^Mobile_Test_Send)(raw).now}

Mobile_Test :: struct {
	vault_fixture: Vault_Roundtrip,
	fake: Mobile_Test_Send,
	adapter: channel.Channel_Adapter,
	svc: content.Content_Service,
	clock: platform.Clock,
	instance: domain.Agent_Instance,
	s: ^Bots_Service,
}

mobile_test_open :: proc(t: ^testing.T,f: ^Mobile_Test,provider: string) -> bool {
	if !roundtrip_boot(t,&f.vault_fixture) do return false
	af:=&f.vault_fixture.fixture
	f.s=&af.pair.service
	f.fake={account="123",now="2026-11-17T12:01:00Z"}
	f.clock={ctx=&f.fake,now=mobile_test_clock}
	f.adapter={ctx=&f.fake,provider=provider,quote_account=mobile_test_account,
		send_text=mobile_test_send_text,send_text_quote=mobile_test_send_quote,send_question=mobile_test_send_question,
		answer_question_callback=mobile_test_ack}
	f.s.clock=&f.clock
	f.s.canonical_telegram=provider=="telegram"
	f.s.canonical_whatsapp_owner="alice" if provider=="whatsapp" else ""
	f.s.adapter=&f.adapter if provider=="telegram" else nil
	f.s.whatsapp=&f.adapter if provider=="whatsapp" else nil
	if provider=="whatsapp" do f.adapter.reply_window_ms=channel.WHATSAPP_REPLY_WINDOW_MS
	f.svc={content=&af.repos.content,agents=&af.repos.agents,uow_factory=&af.pair.uow,clock=&f.clock,ids=&af.ids,
		reply_proof={ctx=f.s,commit=record_canonical_reply_proof}}
	f.s.canonical_content=&f.svc
	f.s.ui_origin="https://hub.example.test"
	active, err:=set_web_activation(f.s,"alice",true,0)
	if !testing.expect(t,err.code==.None,err.message) do return false
	if !make_conversion_binding(t,af,"mobile_binding",provider,1) do return false
	inst, found, read_err:=iface.agent_get_instance(&af.repos.agents,active.agent_instance_id)
	f.instance=inst
	return testing.expect(t,found && read_err.code==.None,read_err.message)
}

mobile_test_event :: proc(f: ^Mobile_Test,id,text: string) -> channel.Inbound {
	return {kind=.Text,chat_is_private=true,provider_time="2026-11-17T12:00:01Z",
		update_key=fmt.tprintf("%s:%s:%s",f.adapter.provider,f.fake.account,id),
		external_chat_id="fake-recipient",external_user_id="fake-sender",external_message_id=id,text=text}
}

mobile_test_seed :: proc(t: ^testing.T,f: ^Mobile_Test) -> string {
	result,err:=accept_canonical_channel_text(f.s,&f.svc,f.adapter.provider,mobile_test_event(f,"70","seed request"))
	if !testing.expect(t,err.code==.None && result.message_id!="",err.message) do return ""
	return result.message_id
}

MOBILE_TEST_SINGLE :: `{"version":1,"questions":[{"id":"route","text":"Which route?","options":[{"id":"west","label":"West"},{"id":"east","label":"East"}]}]}`
MOBILE_TEST_GROUPED :: `{"version":1,"questions":[{"id":"topics","text":"Which topics?","selection_mode":"multiple","options":[{"id":"design","label":"Design"},{"id":"quality","label":"Quality"}]},{"id":"notes","text":"Any note?","options":[{"id":"none","label":"No notes"}]}]}`

mobile_test_author :: proc(t: ^testing.T,f: ^Mobile_Test,input,raw: string) -> domain.Chat_Message {
	group, invalid:=contracts.multi_question_parse(raw,false)
	if !testing.expect(t,invalid=="",invalid) do return {}
	kr:=&f.vault_fixture.kr
	for &question in group.questions {
		question.text,_=vault.seal_string(question.text,kr)
		for &opt in question.options do opt.label,_=vault.seal_string(opt.label,kr)
	}
	body,_:=vault.seal_string("Choose next steps",kr)
	meta,_:=json.marshal(struct {multi_question: contracts.Multi_Question_Group}{group},allocator=context.temp_allocator)
	current, found, read_err:=iface.agent_get_instance(f.svc.agents,f.instance.agent_instance_id)
	if !testing.expect(t,found && read_err.code==.None,read_err.message) do return {}
	f.instance=current
	scope, origin, err:=prepare_canonical_reply(f.s,f.instance,input)
	if !testing.expect(t,err.code==.None && scope.input_message_id==input && origin.route_status==domain.REPLY_ROUTE_EXPLICIT,err.message) do return {}
	proof, signed:=channelvault.sign_authored_question(scope,body,group,kr)
	if !testing.expect(t,signed) do return {}
	auth:=contracts.Auth_Context{kind=.Instance_Token,user_id="alice",agent_instance_id=f.instance.agent_instance_id}
	m,saved,save_err:=content.send_agent_message_with_id(&f.svc,auth,f.instance.agent_instance_id,
		{body=body,message_type="multi_question",metadata_json=string(meta),reply_to_message_id=input},scope.reply_message_id,&f.instance,{input,proof})
	if !testing.expect(t,saved && save_err.code==.None,save_err.message) do return {}
	return m
}

mobile_test_present :: proc(t: ^testing.T,f: ^Mobile_Test,source: domain.Chat_Message) -> domain.Bot_Channel_Question {
	_, question_err:=content.question_group_from_metadata(source.metadata_json)
	testing.expect(t,question_err=="",question_err)
	bots_canonical_egress_tick(f.s,f.adapter.provider,bots_now_ms(f.s))
	ledger,found,err:=f.s.repo.channel_question_lookup(f.s.repo.ctx,source.message_id,"",true)
	state,_:=f.s.repo.channel_reply_state(f.s.repo.ctx,source.message_id,"alice")
	if !testing.expectf(t,err.code==.None && found,"presentation receipt missing (state %q, error %v)",state,err) do return {}
	return ledger
}

mobile_test_answer :: proc(t: ^testing.T,f: ^Mobile_Test,event: channel.Inbound) {
	handled,err:=handle_mobile_question(f.s,f.adapter.provider,event)
	testing.expect(t,handled && err.code==.None,err.message)
}

mobile_test_read_answer :: proc(t: ^testing.T,f: ^Mobile_Test,source: domain.Chat_Message) -> domain.Chat_Message {
	answer,found,err:=iface.content_get_message(f.svc.content,content.question_answer_id(source.message_id))
	testing.expect(t,found && err.code==.None && answer.message_type=="multi_question_answer",err.message)
	return answer
}

@(test)
test_mobile_telegram_question_native_and_grouped :: proc(t: ^testing.T) { mobile_question_roundtrip(t,"telegram") }

@(test)
test_mobile_whatsapp_question_native_and_grouped :: proc(t: ^testing.T) { mobile_question_roundtrip(t,"whatsapp") }

mobile_question_roundtrip :: proc(t: ^testing.T,provider: string) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Mobile_Test
	if !mobile_test_open(t,&f,provider) do return
	defer activation_fixture_close(&f.vault_fixture.fixture)
	defer vault.keyring_wipe(&f.vault_fixture.kr)
	input:=mobile_test_seed(t,&f)
	if input=="" do return
	source:=mobile_test_author(t,&f,input,MOBILE_TEST_SINGLE)
	if source.message_id=="" do return
	ledger:=mobile_test_present(t,&f,source)
	if !testing.expectf(t,ledger.native && len(f.fake.buttons)==2 && f.fake.buttons[1].label=="East" && f.fake.quote=="70",
		"native %v, button count %d, original quote %q",ledger.native,len(f.fake.buttons),f.fake.quote) {
		return
	}
	testing.expect(t,strings.contains(f.fake.body,"Which route?") && !strings.contains(source.metadata_json,"Which route?") &&
		strings.contains(f.fake.body,"Open the signed-in form"))
	wrong:=mobile_test_event(&f,"71","")
	wrong.kind=.Question_Choice
	wrong.choice={"callback-a",f.fake.buttons[1].payload,"different-provider-message"}
	mobile_test_answer(t,&f,wrong)
	testing.expect_value(t,f.fake.receipt,MOBILE_ANSWER_STALE)
	foreign_event:=wrong
	foreign_event.external_user_id="wrong-user"
	foreign_event.choice.presented_message_id=ledger.native_message_id
	mobile_test_answer(t,&f,foreign_event)
	before,_:=content.question_answer_state(&f.svc,source)
	testing.expect_value(t,before.answer_message_id,"")
	native:=mobile_test_event(&f,"72","")
	native.kind=.Question_Choice
	native.choice={"callback-b",f.fake.buttons[1].payload,ledger.native_message_id}
	mobile_test_answer(t,&f,native)
	answer:=mobile_test_read_answer(t,&f,source)
	testing.expect(t,strings.contains(answer.metadata_json,`"option_ids":["east"]`) && f.fake.receipt==MOBILE_ANSWER_SAVED)
	plain,open_result:=vault.open(answer.body,&f.vault_fixture.kr)
	testing.expect(t,open_result==.Ok && strings.contains(plain,"Option 2"))
	confirmations:=f.fake.confirmations
	mobile_test_answer(t,&f,native)
	testing.expect_value(t,f.fake.confirmations,confirmations+(1 if provider=="telegram" else 0))
	again:=mobile_test_read_answer(t,&f,source)
	testing.expect_value(t,again.message_id,answer.message_id)
	origin,_:=iface.content_message_origin(f.svc.content,answer.message_id)
	testing.expect_value(t,origin,strings.concatenate({provider,"/mobile_binding"},context.temp_allocator))
	_, inserted, web_err:=content.answer_questions(&f.svc,{kind=.Internal_User,user_id="alice"},f.instance.conversation_id,source.message_id,
		{version=1,idempotency_key="web_later",body=answer.body,answers={{question_id="route",option_ids={"east"}}}})
	testing.expect(t,!inserted && web_err.code==.Question_Answered)

	group:=mobile_test_author(t,&f,answer.message_id,MOBILE_TEST_GROUPED)
	if group.message_id=="" do return
	ledger=mobile_test_present(t,&f,group)
	if !testing.expect(t,ledger.code!="" && !ledger.native && len(f.fake.buttons)==0) do return
	testing.expect(t,strings.contains(f.fake.body,"Which topics?") && strings.contains(f.fake.body,"Any note?") &&
		strings.contains(f.fake.body,"Design") && strings.contains(f.fake.body,"Quality") && strings.contains(f.fake.body,"No notes"))
	// A bare number is ordinary chat. It is not a question submission.
	numeric:=mobile_test_event(&f,"73","2")
	handled,numeric_err:=handle_mobile_question(f.s,provider,numeric)
	testing.expect(t,!handled && numeric_err.code==.None)
	submission:=fmt.tprintf("/answer %s\n1=2,1\n2=text: followed up via phone",ledger.code)
	fallback:=mobile_test_event(&f,"74",submission)
	mobile_test_answer(t,&f,fallback)
	group_answer:=mobile_test_read_answer(t,&f,group)
	testing.expect(t,strings.contains(group_answer.metadata_json,`"option_ids":["quality","design"]`) &&
		strings.contains(group_answer.metadata_json,`"custom_text":"vault:v2:`) &&
		!strings.contains(group_answer.metadata_json,"followed up via phone"))

	expiring:=mobile_test_author(t,&f,group_answer.message_id,MOBILE_TEST_SINGLE)
	if expiring.message_id=="" do return
	ledger=mobile_test_present(t,&f,expiring)
	if ledger.code=="" do return
	f.fake.now="2026-11-17T12:35:00Z"
	mobile_test_answer(t,&f,mobile_test_event(&f,"75",fmt.tprintf("/answer %s 1",ledger.code)))
	testing.expect_value(t,f.fake.receipt,MOBILE_ANSWER_STALE)
	state,_:=content.question_answer_state(&f.svc,expiring)
	testing.expect_value(t,state.answer_message_id,"")

	rebound:=mobile_test_author(t,&f,group_answer.message_id,MOBILE_TEST_SINGLE)
	if rebound.message_id=="" do return
	ledger=mobile_test_present(t,&f,rebound)
	if ledger.code=="" do return
	repo:=f.s.repo
	revoked:=iface.binding_revoke(repo,"mobile_binding",f.fake.now)
	if !testing.expect(t,revoked.code==.None,revoked.message) do return
	if !make_conversion_binding(t,&f.vault_fixture.fixture,"replacement_mobile_binding",provider,2) do return
	mobile_test_answer(t,&f,mobile_test_event(&f,"76",fmt.tprintf("/answer %s 1",ledger.code)))
	testing.expect_value(t,f.fake.receipt,MOBILE_ANSWER_STALE)
	state,_=content.question_answer_state(&f.svc,rebound)
	testing.expect_value(t,state.answer_message_id,"")
}

Mobile_Web_Race :: struct {f: ^Mobile_Test, source: string, inserted: bool, err: domain.Domain_Error}

mobile_web_wins_during_seal :: proc(raw: rawptr,generation: int,req: contracts.Bot_Channel_Vault_Request) -> (contracts.Bot_Channel_Vault_Result,bool) {
	r:=(^Mobile_Web_Race)(raw)
	f:=r.f
	if req.operation=="seal" && !r.inserted {
		body,_:=vault.seal_string("Web wins",&f.vault_fixture.kr)
		_,r.inserted,r.err=content.answer_questions(&f.svc,{kind=.Internal_User,user_id="alice"},f.instance.conversation_id,r.source,
			{version=1,idempotency_key="web_race",body=body,answers={{question_id="route",option_ids={"west"}}}})
	}
	return roundtrip_exchange(&f.vault_fixture,generation,req)
}

@(test)
test_mobile_question_web_race_and_supersession :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Mobile_Test
	if !mobile_test_open(t,&f,"telegram") do return
	defer activation_fixture_close(&f.vault_fixture.fixture)
	defer vault.keyring_wipe(&f.vault_fixture.kr)
	input:=mobile_test_seed(t,&f)
	if input=="" do return
	old:=mobile_test_author(t,&f,input,MOBILE_TEST_SINGLE)
	if old.message_id=="" do return
	old_code:=mobile_test_present(t,&f,old).code
	source:=mobile_test_author(t,&f,input,MOBILE_TEST_SINGLE)
	if source.message_id=="" do return
	code:=mobile_test_present(t,&f,source).code
	if old_code=="" || code=="" do return
	mobile_test_answer(t,&f,mobile_test_event(&f,"75",fmt.tprintf("/answer %s 1",old_code)))
	testing.expect_value(t,f.fake.receipt,MOBILE_ANSWER_STALE)
	race:=Mobile_Web_Race{f=&f,source=source.message_id}
	f.s.channel_vault_exchange={ctx=&race,run=mobile_web_wins_during_seal}
	mobile_test_answer(t,&f,mobile_test_event(&f,"76",fmt.tprintf("/answer %s 2",code)))
	testing.expect(t,race.inserted && race.err.code==.None && f.fake.receipt==MOBILE_ANSWER_ALREADY)
	winner:=mobile_test_read_answer(t,&f,source)
	plain,result:=vault.open(winner.body,&f.vault_fixture.kr)
	testing.expect(t,result==.Ok && plain=="Web wins" && strings.contains(winner.metadata_json,`"option_ids":["west"]`))
}

@(test)
test_mobile_question_oversized_labels_fall_back_without_dropping_options :: proc(t: ^testing.T) {
	code:="0123456789abcdef0123"
	g:=contracts.Multi_Question_Group{version=1,questions={{id="q",text="Which?",selection_mode="single",options={
		{id="short",label="Short"},{id="long",label="A longer option label"},{id="third",label="Third"},{id="fourth",label="Fourth"},
	}}}}
	for provider in ([]string{"telegram","whatsapp"}) {
		presentation:=mobile_question_presentation({"Pick one",g},code,provider,"https://hub.example.test",true)
		testing.expect_value(t,len(presentation.buttons),4 if provider=="telegram" else 0)
		for label in ([]string{"Short","A longer option label","Third","Fourth"}) do testing.expect(t,strings.contains(presentation.text,label))
		testing.expect(t,strings.contains(presentation.text,"/answer 0123456789abcdef0123 1"))
	}
	g.questions[0].options=g.questions[0].options[:3]
	fallback:=mobile_question_presentation({"Pick one",g},code,"whatsapp","",true)
	testing.expect(t,len(fallback.buttons)==0,"the WhatsApp label limit applies even when the button count fits")
}

// The outcome of a decided action card leaves a phone question answerable; an
// ordinary message still expires it.
@(test)
test_mobile_question_survives_an_action_card_outcome :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator
	f: Mobile_Test
	if !mobile_test_open(t,&f,"telegram") do return
	defer activation_fixture_close(&f.vault_fixture.fixture)
	defer vault.keyring_wipe(&f.vault_fixture.kr)
	impl: sqlite.Card_Repo_SQLite
	cards:=sqlite.new_card_repository(&impl,&f.vault_fixture.fixture.pair.conn)
	f.svc.cards=&cards
	input:=mobile_test_seed(t,&f)
	if input=="" do return
	for marked,i in ([]bool{true,false}) {
		source:=mobile_test_author(t,&f,input,MOBILE_TEST_SINGLE)
		if source.message_id=="" do return
		ledger:=mobile_test_present(t,&f,source)
		if ledger.code=="" do return
		card_id:=fmt.tprintf("crd_mobile_%d",i)
		_,created,card_err:=iface.card_create(&cards,{card_id=domain.Card_ID(card_id),owner_user_id="alice",title="Approve",provider="agent",
			source_refs_json="[]",operations_json="[]",guard_json="{}",status=domain.CARD_STATUS_ACCEPTED,kind=domain.CARD_KIND_APPROVAL,
			action_refs_json=strings.concatenate({`{"agent_instance_id":"`,f.instance.agent_instance_id,`"}`}),created_at=f.fake.now,updated_at=f.fake.now})
		if !testing.expect(t,created,card_err.message) do return
		body,_:=vault.seal_string("outcome",&f.vault_fixture.kr)
		_,sent,send_err:=content.persist_user_message(&f.svc,{kind=.Internal_User,user_id="alice"},f.instance.conversation_id,
			{body=body,artifact_ids_json="[]",action_card_id=card_id if marked else ""})
		if !testing.expect(t,sent,send_err.message) do return
		mobile_test_answer(t,&f,mobile_test_event(&f,fmt.tprintf("%d",80+i),fmt.tprintf("/answer %s 1",ledger.code)))
		testing.expect_value(t,f.fake.receipt,MOBILE_ANSWER_SAVED if marked else MOBILE_ANSWER_STALE)
	}
}
