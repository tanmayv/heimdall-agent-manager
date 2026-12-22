package content

import "core:strings"
import jsonx "odin_test:lib/jsonx"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import platform "odin_test:hub/platform"

// Persistence only: callers with a UOW commit the message, conversation preview
// and their receipt together before invoking deliver_user_message.
persist_user_message :: proc(s:^Content_Service,auth:contracts.Auth_Context,cid:string,input:Message_Input, request_message_id := "", transcription_generation := i64(0))->(domain.Chat_Message,bool,domain.Domain_Error) {
	c,ok,err:=get_conversation(s,auth,cid)
	if !ok do return {},false,err
	if s.agent_configuration_service!=nil {
		if valid,e:=agent.validate_instance_message_configuration(s.agent_configuration_service,c.owner_user_id,c.agent_instance_id);!valid do return {},false,e
	} else {
		if idle,e:=agent.reconfiguration_require_idle(&agent.Agent_Service{agents=s.agents},c.agent_instance_id);!idle do return {},false,e
	}
	if valid,e:=validate_initial_message_for_owner(s,c.owner_user_id,input);!valid do return {},false,e
	now:=platform.clock_now(s.clock)
	kind:=input.message_type;if kind=="" do kind="text"
	id := request_message_id
	if id == "" do id = platform.generate_id(s.ids, "msg_")
	m:=domain.Chat_Message{message_id=id,conversation_id=c.conversation_id,owner_user_id=c.owner_user_id,direction="user_to_agent",sender_agent_id=c.agent_id,sender_agent_instance_id=c.agent_instance_id,body=input.body,artifact_ids_json=artifact_json_or_empty(input.artifact_ids_json),message_type=kind,metadata_json=input.metadata_json,created_at=now}
	if kind=="text" {
		if marker:=action_card_outcome_metadata(s,auth,c,input.action_card_id);marker!="" {
			// The browser route only permits user-supplied voice metadata.
			// Keep the authenticated marker when a composer reports a card in a call.
			voice, has_voice := jsonx.extract_raw_object(m.metadata_json,"voice",top_level_only=true,allocator=context.temp_allocator)
			m.metadata_json=marker
			if has_voice {
				m.metadata_json=strings.concatenate({marker[:len(marker)-1],`,"voice":`,voice,"}"},context.temp_allocator)
			}
		}
	}
	hold_for_transcription := transcription_generation>0
	if hold_for_transcription do m.message_status="transcribing"
	saved,written,werr:=iface.content_save_message(s.content,m)
	if !written do return {},false,werr
	if hold_for_transcription {
		if s.content.set_transcription_generation==nil do return {},false,domain.domain_error(.Internal_Error,"transcription generation repository is unavailable")
		if fence_err:=s.content.set_transcription_generation(s.content.ctx,id,transcription_generation); fence_err.code!=.None do return {},false,fence_err
	}
	c.last_message_preview=input.body;c.last_message_at=now;c.updated_at=now
	if _,updated,uerr:=iface.content_save_conversation(s.content,c);!updated do return {},false,uerr
	if !hold_for_transcription do acp_delivery_record_sent(s,c,saved)
	return saved,true,{}
}

// Shared normal user-message effects, always invoked after durable persistence.
// The delivery result of a user message (D5). Accepted: the running agent's
// bridge was sent the notice. Pending: the message is stored and unread but
// the agent is not running (or still starting), or its bridge could not be
// reached; reason says which. A message to a stopped or dead agent is never
// Accepted. No agent bound: nothing to deliver (Accepted).
Message_Delivery_State :: enum u8 { Accepted, Pending }
Message_Delivery :: struct { state: Message_Delivery_State, reason: string }

MESSAGE_DELIVERY_STATE_WIRE := [Message_Delivery_State]string{.Accepted = contracts.MESSAGE_DELIVERY_ACCEPTED, .Pending = contracts.MESSAGE_DELIVERY_PENDING}

message_delivery_state_wire :: proc(state: Message_Delivery_State) -> string { return MESSAGE_DELIVERY_STATE_WIRE[state] }

// message_delivery_for: the result for an agent row read after the notice
// was (or was not) sent. A row in no running state, or one still launching
// (the notice waits in the bridge inbox for its readiness), is pending.
message_delivery_for :: proc(inst: domain.Agent_Instance, found, notified: bool, notify_err: domain.Domain_Error) -> Message_Delivery {
	if !found do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_FOUND}
	// An external agent pulls; its message is stored and waits, never accepted.
	if domain.agent_instance_is_external(inst) {
		// Detach stamps stopped_at: nobody will pull this inbox again.
		if inst.stopped_at != "" do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING}
		return {.Pending, contracts.MESSAGE_DELIVERY_REASON_EXTERNAL_PULL}
	}
	if !agent.runtime_expected_active(inst.runtime_status) || inst.runtime_status == "stopping" do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING}
	if !notified do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_BRIDGE_OFFLINE if notify_err.code == .Bridge_Offline else contracts.MESSAGE_DELIVERY_REASON_DELIVERY_UNAVAILABLE}
	if inst.runtime_status == "launching" || inst.runtime_status == "starting" do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_AGENT_STARTING}
	return {.Accepted, ""}
}

deliver_user_message :: proc(s:^Content_Service,auth:contracts.Auth_Context,cid:string,m:domain.Chat_Message, pending: Maybe(Message_Delivery) = nil, expected: ^domain.Agent_Instance = nil)->(Message_Delivery,domain.Domain_Error) {
	if m.message_status=="transcribing" || m.message_status=="transcription_cancelled" do return {.Pending,m.message_status},{}
	c,ok,err:=get_conversation(s,auth,cid)
	if !ok do return {.Pending, contracts.MESSAGE_DELIVERY_REASON_CONVERSATION_UNAVAILABLE},err
	notify_message_attention(s,m)
	notified: bool
	nerr: domain.Domain_Error
	if pending==nil do notified,nerr=notify_agent_message_checked(s,c,"user_to_agent","user",m.message_id,"User",expected,m.created_at)
	record_activity_and_maybe_nudge(s,cid,m.created_at)
	note_user_activity(s,c.agent_instance_id)
	if waiting, has_wait := pending.?; has_wait do return waiting, {}
	if c.agent_instance_id=="" do return {.Accepted, ""},{}
	inst,found:=domain.Agent_Instance{},false
	if s.agents!=nil do inst,found,_=iface.agent_get_instance(s.agents,c.agent_instance_id)
	return message_delivery_for(inst,found,notified,nerr),nerr
}

// User_Activity_Hook reports a USER event addressed to an agent instance
// (chat, action card, question answer) after it committed. Wiring points it at
// the task engine's coordinator idle-stop stamp (taskv2.note_user_activity).
// Agent-authored messages, notices and reads never call it.
User_Activity_Hook :: struct {
	ctx: rawptr,
	run: proc(ctx: rawptr, instance_id: string),
}

note_user_activity :: proc(s:^Content_Service, instance_id:string) {
	if s==nil || s.user_activity.run==nil || instance_id=="" do return
	s.user_activity.run(s.user_activity.ctx,instance_id)
}

// note_action_card_answered: the user accepting / rejecting / discarding an
// action card an agent sent them (chat send --actions) is a user event for
// that agent. Cards no message carried (curator cards) have no addressee.
note_action_card_answered :: proc(s:^Content_Service, owner:domain.User_ID, card_id:string) {
	if s==nil || s.user_activity.run==nil do return
	sender,found,_:=iface.content_action_card_sender(s.content,owner,card_id)
	if found do note_user_activity(s,sender)
}

// Complete an already-admitted ordinary message. Empty body preserves the
// sealed fallback that was saved with the recording. A retry or recovery
// worker that loses the transition must not repeat the delivery side effects.
finalize_transcribing_user_message :: proc(s: ^Content_Service, pending: domain.Chat_Message, body, metadata: string) -> (domain.Chat_Message,bool,i64,domain.Domain_Error) {
	uow, began, err := iface.unit_of_work_begin(s.uow_factory)
	if !began do return {},false,0,err
	defer if uow.ctx!=nil do iface.unit_of_work_rollback(&uow)
	local := s^
	local.content=&uow.repos.content
	local.agents=&uow.repos.agents
	old, found, read_err := iface.content_get_message(local.content,pending.message_id)
	if !found || read_err.code!=.None do return {},false,0,read_err
	if old.owner_user_id!=pending.owner_user_id || old.conversation_id!=pending.conversation_id ||
	   old.direction!="user_to_agent" || old.message_status!="transcribing" {return old,false,0,{}}
	if local.content.transcription_generation==nil do return {},false,0,domain.domain_error(.Internal_Error,"transcription generation repository is unavailable")
	generation, gen_err := local.content.transcription_generation(local.content.ctx,old.message_id)
	if gen_err.code!=.None do return {},false,0,gen_err
	activation, active, activation_err := iface.bot_web_activation_get(&uow.repos.bots,string(old.owner_user_id))
	defer domain.bot_web_activation_destroy(&activation)
	if activation_err.code!=.None do return {},false,0,activation_err
	// A revoked hold is retained for the user, not admitted to the agent
	// inbox or its delivery journal under the replacement activation.
	release := generation>0 && active && activation.enabled && activation.generation==generation &&
		activation.conversation_id==old.conversation_id && activation.agent_instance_id==old.sender_agent_instance_id
	status := "complete" if release else "transcription_cancelled"
	body, metadata := body, metadata
	if body=="" || !release {
		body=old.body
		metadata=old.metadata_json
	}
	m, saved, update_err := iface.content_update_message(local.content,old.owner_user_id,old.conversation_id,old.message_id,body,status,metadata)
	if !saved do return {},false,0,update_err
	c, exists, conv_err := iface.content_get_conversation(local.content,m.conversation_id)
	if !exists || conv_err.code!=.None do return {},false,0,conv_err
	if c.last_message_at==m.created_at && c.last_message_preview==old.body {
		c.last_message_preview=m.body
		if _, updated, preview_err := iface.content_save_conversation(local.content,c); !updated do return {},false,0,preview_err
	}
	if release do acp_delivery_record_sent(&local,c,m)
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx=nil
	if !committed do return {},false,0,commit_err
	return m,true,generation,{}
}
