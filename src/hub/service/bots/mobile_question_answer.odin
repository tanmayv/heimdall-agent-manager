package bots

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import jsonx "odin_test:lib/jsonx"
import channelvault "odin_test:lib/channelvault"

MOBILE_ANSWER_SAVED :: "Answer saved."
MOBILE_ANSWER_ALREADY :: "These questions have already been answered."
MOBILE_ANSWER_STALE :: "These questions are no longer current. Open the latest conversation message."
MOBILE_ANSWER_INVALID :: "That answer did not match. Use the buttons or the numbered reply format on the question."

Mobile_Question_Binding :: struct {
	id, owner, provider, account, recipient, sender, event_id: string,
	event_time: string,
}

Mobile_Question_Snapshot :: struct {
	prepared: Channel_Vault_Prepared,
	authority: Channel_Vault_Authority,
	source: domain.Chat_Message,
}

mobile_question_binding :: proc(s: ^Bots_Service,provider: string,event: channel.Inbound) -> (Mobile_Question_Binding,bool,domain.Domain_Error) {
	if !event.chat_is_private do return {},false,{}
	account:=channel_event_account(provider,event.update_key)
	if account=="" do return {},false,{}
	binding, found, err:=bots_find_binding(s,provider,event.external_chat_id,event.external_user_id)
	if err.code!=.None || !found do return {},false,err
	if binding.state!=.Active || !canonical_channel_enabled(s,provider,binding.owner_user_id) ||
	   !canonical_channel_sender_matches(provider,binding.external_chat_id,binding.external_user_id,event) ||
	   !bots_gate_on(s.experiments,binding.owner_user_id) {
		return {},false,{}
	}
	state, active, state_err:=iface.bot_web_activation_get(s.repo,binding.owner_user_id)
	if state_err.code!=.None do return {},false,state_err
	grant, granted, grant_err:=iface.bot_channel_conversion_binding_get(s.repo,binding.binding_id)
	if grant_err.code!=.None do return {},false,grant_err
	if !active || !state.enabled || state.bot_id!=binding.bot_id || !granted || grant.activation_generation!=state.generation do return {},false,{}
	entitled, ent_err:=bots_channel_entitled(s,provider,binding.owner_user_id)
	if ent_err.code!=.None || !entitled do return {},false,ent_err
	if event.kind!=.Question_Choice || provider=="whatsapp" {
		at,at_ok:=platform.rfc3339_to_unix_ms(event.provider_time)
		start,start_ok:=platform.rfc3339_to_unix_ms(binding.created_at)
		if !at_ok || !start_ok || at<start ||
		   (at/1000==start/1000 && (provider=="whatsapp" ||
		     (grant.pairing_update_key!="" && !telegram_update_after_pairing(event.update_key,grant.pairing_update_key)))) {
			return {},false,{}
		}
	} else if grant.pairing_update_key!="" && !telegram_update_after_pairing(event.update_key,grant.pairing_update_key) {
		return {},false,{}
	}
	return {binding.binding_id,binding.owner_user_id,provider,account,binding.external_chat_id,binding.external_user_id,event.update_key,event.provider_time},true,{}
}

mobile_question_snapshot :: proc(s: ^Bots_Service,repos: ^iface.Repositories,bind: Mobile_Question_Binding,event: channel.Inbound,req: Mobile_Question_Request) -> (Mobile_Question_Snapshot,string,domain.Domain_Error) {
	q, found, err:=repos.bots.channel_question_lookup(repos.bots.ctx,"",req.code,true)
	if err.code!=.None do return {},"",err
	if !found || q.owner!=bind.owner || q.provider!=bind.provider || q.binding_id!=bind.id ||
	   q.account!=bind.account || q.expires_at_ms<=bots_now_ms(s) ||
	   (req.button && (!q.native || event.choice.presented_message_id!=q.native_message_id ||
	     (q.provider=="telegram" && event.choice.callback_id==""))) {
		return {},MOBILE_ANSWER_STALE,{}
	}
	p, prep_err:=read_channel_conversion_source(s,repos,bind.owner,"","","",q.message_id)
	if prep_err.code==.Forbidden || prep_err.code==.Not_Found do return {},MOBILE_ANSWER_STALE,{}
	if prep_err.code!=.None do return {},"",prep_err
	if p.request.operation!="open_question" || p.provider!=bind.provider || p.request.binding_id!=bind.id ||
	   p.recipient!=bind.recipient || p.external_user_id!=bind.sender || channel_event_account(p.provider,p.origin_event_id)!=bind.account {
		return {},MOBILE_ANSWER_STALE,{}
	}
	source, source_found, read_err:=iface.content_get_message(&repos.content,q.message_id)
	if read_err.code!=.None && read_err.code!=.Not_Found do return {},"",read_err
	if !source_found do return {},MOBILE_ANSWER_STALE,{}
	// Duplicate/already-answered wins over the last-visible check on retries.
	if disposition, duplicate_err:=mobile_question_previous(&repos.content,source,bind.event_id); disposition!="" || duplicate_err.code!=.None {
		return {},disposition,duplicate_err
	}
	latest, visible, latest_err:=iface.content_latest_user_visible_message(&repos.content,source.conversation_id,source.owner_user_id)
	if latest_err.code!=.None && latest_err.code!=.Not_Found do return {},"",latest_err
	if !visible || latest.message_id!=source.message_id do return {},MOBILE_ANSWER_STALE,{}
	authority, authority_err:=channel_vault_authority(s,bind.owner,p.bridge_id)
	if authority_err.code!=.None do return {},"",authority_err
	return {p,authority,source},"",{}
}

mobile_question_idempotency :: proc(event_id: string) -> string {
	return contracts.bot_channel_vault_sha256_hex(transmute([]byte)event_id,context.temp_allocator)
}

// A matching key is already durably accepted. Suppress a duplicate WA/text
// confirmation, while Telegram can still close the retried callback spinner.
MOBILE_ANSWER_REPLAY :: "replayed"

mobile_question_previous :: proc(repo: ^iface.Content_Repository,source: domain.Chat_Message,event_id: string) -> (string,domain.Domain_Error) {
	previous, found, err:=iface.content_get_message(repo,content.question_answer_id(source.message_id))
	if err.code==.Not_Found do return "",{}
	if err.code!=.None do return "",err
	if !found || previous.owner_user_id!=source.owner_user_id || previous.conversation_id!=source.conversation_id ||
	   previous.message_type!="multi_question_answer" {
		return "",domain.domain_error(.Internal_Error,"invalid durable answer linkage")
	}
	metadata,_:=jsonx.extract_raw_object(previous.metadata_json,"multi_question_answer",top_level_only=true,allocator=context.temp_allocator)
	key:=jsonx.extract_string(metadata,"idempotency_key",top_level_only=true,allocator=context.temp_allocator)
	return MOBILE_ANSWER_REPLAY if key==mobile_question_idempotency(event_id) else MOBILE_ANSWER_ALREADY,{}
}

mobile_question_read :: proc(s: ^Bots_Service,bind: Mobile_Question_Binding,event: channel.Inbound,req: Mobile_Question_Request) -> (Mobile_Question_Snapshot,string,domain.Domain_Error) {
	uow,ok,err:=iface.unit_of_work_begin(s.uow_factory)
	if !ok do return {},"",err
	defer iface.unit_of_work_rollback(&uow)
	return mobile_question_snapshot(s,uow.repos,bind,event,req)
}

mobile_question_answer :: proc(s: ^Bots_Service,bind: Mobile_Question_Binding,event: channel.Inbound,req: Mobile_Question_Request) -> (string,domain.Domain_Error) {
	if req.code=="" do return MOBILE_ANSWER_INVALID,{}
	start,status,read_err:=mobile_question_read(s,bind,event,req)
	if status!="" || read_err.code!=.None do return status,read_err
	group, invalid:=content.question_group_from_metadata(start.source.metadata_json)
	if invalid!="" do return MOBILE_ANSWER_STALE,{}
	plain, complete:=parse_mobile_question_answers(req,group)
	if !complete do return MOBILE_ANSWER_INVALID,{}
	defer channelvault.wipe(plain.summary)
	if len(plain.summary)>contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT do return MOBILE_ANSWER_INVALID,{}
	answer_id:=content.question_answer_id(start.source.message_id)
	to_seal:=event
	to_seal.kind=.Text
	to_seal.text=plain.summary
	sealed, seal_err:=seal_channel_input(s,bind.owner,bind.id,answer_id,bind.provider,to_seal)
	if seal_err.code!=.None {
		if already, err:=mobile_question_previous(s.canonical_content.content,start.source,bind.event_id); already!="" || err.code!=.None do return already,err
		if seal_err.code==.Forbidden || seal_err.code==.Conflict || seal_err.code==.Not_Found do return MOBILE_ANSWER_STALE,{}
		return "",seal_err
	}
	defer delete(sealed)
	for &answer in plain.choices {
		if answer.custom_text=="" do continue
		to_seal.text=answer.custom_text
		token, err:=seal_channel_input(s,bind.owner,bind.id,answer_id,bind.provider,to_seal)
		if err.code!=.None {
			if already, check_err:=mobile_question_previous(s.canonical_content.content,start.source,bind.event_id); already!="" || check_err.code!=.None {
				return already,check_err
			}
			if err.code==.Forbidden || err.code==.Conflict || err.code==.Not_Found do return MOBILE_ANSWER_STALE,{}
			return "",err
		}
		answer.custom_text=token
	}
	uow, begun, begin_err:=iface.unit_of_work_begin(s.uow_factory)
	if !begun do return "",begin_err
	defer if uow.ctx!=nil do iface.unit_of_work_rollback(&uow)
	current, disposition, current_err:=mobile_question_snapshot(s,uow.repos,bind,event,req)
	if disposition!="" || current_err.code!=.None do return disposition,current_err
	if current.prepared!=start.prepared || current.authority!=start.authority ||
	   current.source.metadata_json!=start.source.metadata_json {
		return MOBILE_ANSWER_STALE,{}
	}
	local:=s.canonical_content^
	local.content=&uow.repos.content
	local.agents=&uow.repos.agents
	auth:=contracts.Auth_Context{kind=.Internal_User,user_id=bind.owner}
	submission:=contracts.Multi_Question_Submission{version=1,idempotency_key=mobile_question_idempotency(bind.event_id),body=sealed,answers=plain.choices}
	saved, inserted, save_err:=content.persist_question_answer(&local,auth,start.source.conversation_id,start.source.message_id,submission)
	#partial switch save_err.code {
	case .Question_Stale: return MOBILE_ANSWER_STALE,{}
	case .Question_Answered: return MOBILE_ANSWER_ALREADY,{}
	case .Question_Invalid: return MOBILE_ANSWER_INVALID,{}
	case .None:
	case: return "",save_err
	}
	if !inserted do return MOBILE_ANSWER_REPLAY,{}
	external_id:=event.external_message_id if event.kind==.Text else ""
	if origin_err:=iface.bot_channel_conversion_origin_insert(&uow.repos.bots,{saved.message_id,bind.id,bind.event_id,external_id}); origin_err.code!=.None {
		return "",origin_err
	}
	if ok, origin_err:=iface.content_set_authenticated_channel_origin(local.content,saved.owner_user_id,saved.conversation_id,saved.message_id,bind.provider,bind.id); !ok {
		return "",origin_err
	}
	if bind.provider=="whatsapp" && uow.repos.bots.canonical_binding_touch!=nil {
		if touch_err:=uow.repos.bots.canonical_binding_touch(uow.repos.bots.ctx,bind.id,bind.event_time); touch_err.code!=.None do return "",touch_err
	}
	committed, commit_err:=bots_uow_commit(&uow)
	if !committed do return "",commit_err
	content.deliver_question_answer(s.canonical_content,auth,saved)
	publish_canonical_channel_change(s,saved,"message_created")
	return MOBILE_ANSWER_SAVED,{}
}

handle_mobile_question :: proc(s: ^Bots_Service,provider: string,event: channel.Inbound) -> (bool,domain.Domain_Error) {
	req:=mobile_question_request(event)
	if !req.recognized do return false,{}
	if req.button && !strings.has_prefix(event.choice.payload,MOBILE_QUESTION_BUTTON_PREFIX) do return true,{}
	context.allocator=context.temp_allocator
	if s==nil || s.canonical_content==nil || s.uow_factory==nil || s.repo.channel_question_lookup==nil do return req.button,{}
	if !req.button && provider=="telegram" {
		// Legacy pairings continue treating /answer as ordinary text. Only
		// the canonical conversation reserves the structured command.
		b, found, find_err:=bots_find_binding(s,provider,event.external_chat_id,event.external_user_id)
		if find_err.code!=.None do return true,find_err
		if !found do return false,{}
		_, active, state_err:=iface.bot_web_activation_get(s.repo,b.owner_user_id)
		if state_err.code!=.None do return true,state_err
		if !active do return false,{}
	}
	bind, valid, bind_err:=mobile_question_binding(s,provider,event)
	if bind_err.code!=.None do return true,bind_err
	if !valid {
		// Callback payloads are control traffic even on an unbound channel.
		// A reserved answer command cannot create a canonical user prompt.
		return true,{}
	}
	receipt, err:=mobile_question_answer(s,bind,event,req)
	if err.code!=.None do return true,err
	mobile_question_receipt(s,bind,event,receipt)
	return true,{}
}

mobile_question_receipt :: proc(s: ^Bots_Service,bind: Mobile_Question_Binding,event: channel.Inbound,receipt: string) {
	if receipt=="" do return
	a:=bots_adapter(s,bind.provider)
	if a==nil || a.quote_account==nil || a.quote_account(a.ctx)!=bind.account do return
	current, found, err:=mobile_question_binding(s,bind.provider,event)
	if !found || err.code!=.None || current!=bind do return
	if bind.provider=="telegram" && event.kind==.Question_Choice {
		if a.answer_question_callback!=nil && event.choice.callback_id!="" {
			_ = a.answer_question_callback(a.ctx,event.choice.callback_id,MOBILE_ANSWER_SAVED if receipt==MOBILE_ANSWER_REPLAY else receipt)
		}
		return
	}
	if receipt==MOBILE_ANSWER_REPLAY || a.send_text==nil do return
	if bind.provider=="whatsapp" && (bind.event_time=="" || bots_now_ms(s)-bots_stamp_ms(bind.event_time)>=a.reply_window_ms) do return
	id,_:=a.send_text(a.ctx,bind.recipient,receipt)
	delete(id)
}
