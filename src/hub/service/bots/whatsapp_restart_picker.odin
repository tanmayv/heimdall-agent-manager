package bots

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import channel "odin_test:hub/service/channel"
import vault "odin_test:lib/vault"

RESTART_TTL_MS :: 120_000
RESTART_CODE_LEN :: 12
RESTART_PAGE_SIZE :: 8
RESTART_MAX_MODELS :: 5
RESTART_FRESH :: "That setup menu is no longer valid. Send /restart for a fresh menu."
RESTART_NONE :: "No eligible setup is available for that choice. Check your machines and providers, then send /restart for a fresh menu."

Restart_Request :: struct {
	recognized, root: bool,
	ordinal: int,
	code: string,
}

Restart_Action :: enum {Current, Change, Bridge, Model, Apply, Bridge_Page, Model_Page}
Restart_Choice :: struct {
	action: Restart_Action,
	bridge, provider, profile, model, transport: string,
	page: int,
}
Restart_Snapshot :: struct {
	binding: Mobile_Question_Binding,
	inst: domain.Agent_Instance,
	scope: string,
	activation, generation: i64,
}

restart_request :: proc(event: channel.Inbound) -> Restart_Request {
	if event.kind != .Text do return {}
	body := strings.trim_space(event.text)
	cmd :: "/restart"
	if body == cmd do return {recognized=true, root=true}
	if !strings.has_prefix(body,cmd) || len(body)<=len(cmd) || !restart_space(body[len(cmd)]) do return {}
	req := Restart_Request{recognized=true}
	tail := strings.trim_space(body[len(cmd):])
	if len(tail)>RESTART_CODE_LEN && restart_space(tail[RESTART_CODE_LEN]) && vault.is_lower_hex(tail[:RESTART_CODE_LEN]) {
		req.code = tail[:RESTART_CODE_LEN]
		tail = strings.trim_space(tail[RESTART_CODE_LEN:])
	}
	if len(tail)<1 || len(tail)>2 || tail[0]=='0' do return req
	for c in tail do if c<'0' || c>'9' do return req
	req.ordinal, _ = strconv.parse_int(tail)
	return req
}

restart_space :: proc(c: u8) -> bool { return c==' ' || c=='\t' || c=='\r' || c=='\n' }

// Share the canonical mobile binding verifier, but do not allow an address
// alias to initiate or confirm lifecycle changes in a different chat.
restart_capture :: proc(s: ^Bots_Service, event: channel.Inbound) -> (Restart_Snapshot,bool,domain.Domain_Error) {
	bind, valid, err := mobile_question_binding(s,domain.CHANNEL_PROVIDER_WHATSAPP,event)
	if !valid || err.code!=.None do return {},false,err
	a := s.whatsapp
	if a==nil || a.quote_account==nil || a.quote_account(a.ctx)!=bind.account || bind.recipient!=event.external_chat_id do return {},false,{}
	now, sent := bots_now_ms(s), bots_stamp_ms(bind.event_time)
	// Provider events have second precision. Allow clock skew on the early
	// side only; a delayed delivery/retry must not reopen a control window.
	if now<=0 || sent<=0 || sent>now+30_000 || now-sent>=RESTART_TTL_MS do return {},false,{}
	state, found, state_err := iface.bot_web_activation_get(s.repo,bind.owner)
	if !found || state_err.code!=.None do return {},false,state_err
	grant, granted, grant_err := iface.bot_channel_conversion_binding_get(s.repo,bind.id)
	if !granted || grant_err.code!=.None do return {},false,grant_err
	if !state.enabled || state.generation!=grant.activation_generation ||
	   channel_event_account(bind.provider,grant.pairing_update_key)!=bind.account {
		return {},false,{}
	}
	g := Canonical_Lifecycle_Guard{s,bind.owner,state.conversation_id,state.agent_instance_id,state.generation}
	inst, inst_err := canonical_lifecycle_state(&g)
	if inst_err.code==.Not_Found || inst_err.code==.Conflict do return {},false,{}
	if inst_err.code!=.None do return {},false,inst_err
	// An exact immutable snapshot of the authority and launch choice. Provider
	// event/quote IDs are per message, not part of the pairing identity.
	config := struct {
		binding, owner, account, chat, sender, conversation, instance: string,
		activation, generation: i64,
		revision, run_count: int,
		epoch, bridge, provider, profile, model, transport, override, stopped_by, stop_reason: string,
		project, project_path, permission_mode: string,
	}{
		bind.id,bind.owner,bind.account,bind.recipient,bind.sender,state.conversation_id,state.agent_instance_id,
		state.generation,grant.binding_generation,inst.configuration_revision,inst.run_count,
		inst.launch_epoch,inst.bridge_id,inst.provider,inst.provider_profile,inst.model,
		inst.runtime_transport,inst.runtime_transport_override,inst.stopped_by,inst.stop_reason,
		string(inst.project_id),inst.project_path,inst.permission_mode,
	}
	raw, enc := json.marshal(config,allocator=context.temp_allocator)
	if enc!=nil do return {},false,domain.domain_error(.Internal_Error,"cannot capture restart menu scope")
	return {bind,inst,contracts.bot_channel_vault_sha256_hex(raw,context.temp_allocator),state.generation,grant.binding_generation},true,{}
}

restart_save_and_send :: proc(s: ^Bots_Service, event: channel.Inbound, snap: Restart_Snapshot, title: string, choices: []Restart_Choice, labels: []string) -> domain.Domain_Error {
	code, ok := platform.random_hex(RESTART_CODE_LEN/2,context.temp_allocator)
	if !ok do return domain.domain_error(.Internal_Error,"cannot create restart menu code")
	body := strings.builder_make(context.temp_allocator)
	strings.write_string(&body,title)
	for label, i in labels do fmt.sbprintf(&body,"\n%d. %s",i+1,label)
	fmt.sbprintf(&body,"\n\nReply directly to this menu with /restart <number>, or send /restart %s <number>. This menu expires in 2 minutes.",code)
	text := strings.to_string(body)
	// The WhatsApp text limit is 4096 characters. Staying under it in bytes
	// avoids splitting a menu across provider messages and quote IDs.
	if len(text)>4096 do return domain.domain_error(.Internal_Error,"restart menu exceeds the provider text limit")
	raw, enc := json.marshal(choices,allocator=context.temp_allocator)
	if enc!=nil do return domain.domain_error(.Internal_Error,"cannot encode restart menu")
	if err := s.repo.restart_menu_save(s.repo.ctx,{binding_id=snap.binding.id,code=code,scope=snap.scope,choices_json=string(raw)}); err.code!=.None do return err
	current, valid, read_err := restart_capture(s,event)
	if read_err.code!=.None || !valid || current.scope!=snap.scope do return read_err
	a := s.whatsapp
	id, send_err := a.send_text(a.ctx,snap.binding.recipient,text)
	defer delete(id)
	if send_err.kind!=.None || id=="" do return {}
	return s.repo.restart_menu_sent(s.repo.ctx,snap.binding.id,code,id,bots_now_ms(s)+RESTART_TTL_MS)
}

restart_notice :: proc(s: ^Bots_Service, event: channel.Inbound, snap: Restart_Snapshot, text: string) {
	current, valid, err := restart_capture(s,event)
	// The accepted action can change configuration/run count, so only compare
	// the scoped conversation identity already checked by capture.
	if err.code!=.None || !valid || current.binding!=snap.binding || current.inst.agent_instance_id!=snap.inst.agent_instance_id ||
	   current.inst.conversation_id!=snap.inst.conversation_id || current.activation!=snap.activation ||
	   current.generation!=snap.generation { return }
	id, _ := s.whatsapp.send_text(s.whatsapp.ctx,snap.binding.recipient,text)
	delete(id)
}

restart_root :: proc(s: ^Bots_Service, event: channel.Inbound, snap: Restart_Snapshot) -> domain.Domain_Error {
	current := restart_current(snap.inst)
	if err := restart_target_check(s,snap,current); err.code!=.None {
		title := fmt.tprintf("The current setup cannot be restarted. %s",restart_unavailable_reason(err))
		return restart_save_and_send(s,event,snap,title,
			{{action=.Change}},{"Change setup"})
	}
	return restart_save_and_send(s,event,snap,"Restart this conversation's agent?",
		{current,{action=.Change}}, {fmt.tprintf("Restart with current settings\n   %s",restart_full_label(s,current)),"Change setup"})
}

// Admit the control and its verified provider window together, without
// recording a conversation message. Replayed events cannot refresh the window.
restart_claim :: proc(s: ^Bots_Service, event: channel.Inbound) -> (Restart_Snapshot,bool,domain.Domain_Error) {
	uow, opened, err := iface.unit_of_work_begin(s.uow_factory)
	if !opened do return {},false,err
	defer if uow.ctx!=nil do iface.unit_of_work_rollback(&uow)
	if uow.nested do return {},false,domain.domain_error(.Conflict,"restart control requires its own transaction")
	snap, valid, capture_err := restart_capture(s,event)
	if capture_err.code!=.None || !valid do return {},false,capture_err
	repo := &uow.repos.bots
	claimed, claim_err := repo.restart_claim_event(repo.ctx,mobile_question_idempotency(snap.binding.event_id),bots_now_ms(s))
	if claim_err.code!=.None || !claimed do return {},false,claim_err
	if repo.canonical_binding_touch!=nil {
		if err := repo.canonical_binding_touch(repo.ctx,snap.binding.id,snap.binding.event_time); err.code!=.None do return {},false,err
	}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	return snap,committed,commit_err
}

// Invoked only for signed, account-verified, opted-in canonical WhatsApp
// traffic. Even rejected controls stay out of the conversation prompt path.
handle_whatsapp_restart :: proc(s: ^Bots_Service, event: channel.Inbound) -> (bool,domain.Domain_Error) {
	req := restart_request(event)
	if !req.recognized do return false,{}
	context.allocator = context.temp_allocator
	if s.agents==nil || s.providers==nil || s.uow_factory==nil || s.whatsapp==nil || s.whatsapp.send_text==nil ||
	   s.repo.restart_claim_event==nil { return true,{} }
	// On uncertain delivery, don't send another menu or dispatch another
	// lifecycle operation for a previously claimed provider event.
	snap, claimed, claim_err := restart_claim(s,event)
	if claim_err.code!=.None || !claimed do return true,claim_err
	if req.root do return true,restart_root(s,event,snap)

	menu, found, err := s.repo.restart_menu_get(s.repo.ctx,snap.binding.id)
	if err.code!=.None do return true,err
	matched := req.code==menu.code if req.code!="" else event.quote.present && event.quote.message_id==menu.provider_message_id
	if !found || menu.scope!=snap.scope || menu.consumed || menu.provider_message_id=="" || menu.expires_at_ms<=bots_now_ms(s) ||
	   !matched || req.ordinal<1 {
		restart_notice(s,event,snap,RESTART_FRESH)
		return true,{}
	}
	options: []Restart_Choice
	if enc := json.unmarshal(transmute([]u8)menu.choices_json,&options,allocator=context.temp_allocator); enc!=nil {
		return true,domain.domain_error(.Internal_Error,"cannot read stored restart menu")
	}
	if req.ordinal>len(options) {
		restart_notice(s,event,snap,RESTART_FRESH)
		return true,{}
	}
	consumed, take_err := s.repo.restart_menu_consume(s.repo.ctx,menu.binding_id,menu.code,bots_now_ms(s))
	if take_err.code!=.None do return true,take_err
	if !consumed {
		restart_notice(s,event,snap,RESTART_FRESH)
		return true,{}
	}
	choice := options[req.ordinal-1]
	switch choice.action {
	case .Current,.Apply:
		restart_apply(s,event,snap,menu,choice)
	case .Change,.Bridge,.Model,.Bridge_Page,.Model_Page:
		return true,restart_choice_menu(s,event,snap,choice)
	}
	return true,{}
}
