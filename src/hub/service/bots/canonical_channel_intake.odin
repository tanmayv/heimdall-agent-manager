package bots

import "core:strings"
import "core:encoding/json"
import "core:strconv"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"

Canonical_Intake_Disposition :: enum { Legacy, Handled, Retry }

Canonical_Intake :: struct {
	disposition: Canonical_Intake_Disposition,
	message_id: string,
	delivery: content.Message_Delivery,
}

// CHANNEL_MEDIA_STORAGE_FULL replaces an attachment the owner's artifact
// storage (storage.artifacts, budgets Q6) cannot hold.
CHANNEL_MEDIA_STORAGE_FULL :: "Attachment not stored: your artifact storage is full."

// Verified providers share this admission. No raw text is committed or put in
// a legacy queue. The caller may not advance its cursor on a Retry result.
accept_canonical_channel_text :: proc(s: ^Bots_Service, svc: ^content.Content_Service, provider: string, event: channel.Inbound) -> (Canonical_Intake, domain.Domain_Error) {
	if !event.chat_is_private || (event.kind != .Text && event.kind != .Media) do return {.Legacy,"",{}},{}
	binding, bound, binding_err := bots_find_binding(s,provider,event.external_chat_id,event.external_user_id)
	defer domain.channel_binding_destroy(&binding)
	if binding_err.code != .None do return {.Retry,"",{}},binding_err
	if !bound do return {.Legacy,"",{}},{}
	owner := binding.owner_user_id
	activation, activated, read_err := iface.bot_web_activation_get(s.repo,owner)
	defer domain.bot_web_activation_destroy(&activation)
	if read_err.code != .None do return {.Retry,"",{}},read_err
	if !activated do return {.Legacy,"",{}},{}
	if !activation.enabled || !canonical_channel_sender_matches(provider,binding.external_chat_id,binding.external_user_id,event) ||
	   !bots_gate_on(s.experiments,owner) {
		return {.Handled,"",{}},{}
	}
	grant, current, grant_err := iface.bot_channel_conversion_binding_get(s.repo,binding.binding_id)
	if grant_err.code != .None do return {.Retry,"",{}},grant_err
	if !current || grant.activation_generation != activation.generation do return {.Handled,"",{}},{}
	if event.update_key == "" || (len(event.text)==0 && event.kind==.Text) || len(event.text)>contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT || !utf8.valid_string(event.text) {
		return {.Handled,"",{}},bots_detail_error(.Validation_Failed,"channel_text_invalid")
	}
	received_ms, time_valid := platform.rfc3339_to_unix_ms(event.provider_time)
	bound_ms, bind_time_valid := platform.rfc3339_to_unix_ms(binding.created_at)
	// Provider timestamps can be second-resolution. Accept the binding second;
	// the durable provider update identity then prevents cross-binding replay.
	if !time_valid || !bind_time_valid || received_ms/1000 < bound_ms/1000 do return {.Handled,"",{}},{}
	// WhatsApp event IDs are opaque. Fail closed for the pairing second
	// rather than admitting an old queued event on an unprovable ordering.
	if provider==domain.CHANNEL_PROVIDER_WHATSAPP && received_ms/1000==bound_ms/1000 do return {.Handled,"",{}},{}
	if provider==domain.CHANNEL_PROVIDER_TELEGRAM && received_ms/1000==bound_ms/1000 && grant.pairing_update_key!="" &&
	   !telegram_update_after_pairing(event.update_key,grant.pairing_update_key) {
		return {.Handled,"",{}},{}
	}
	id := content.scoped_message_id("msg_channel_",activation.conversation_id,event.update_key)
	defer delete(id)
	if used, used_err := iface.bot_channel_conversion_origin_exists(s.repo,binding.binding_id,event.update_key,id); used_err.code != .None {
		return {.Retry,"",{}},used_err
	} else if used {
		return {.Handled,strings.clone(id),{}},{}
	}
	media: Canonical_Media_Seal
	defer delete(media.token)
	message := event
	auth := contracts.Auth_Context{kind=.Internal_User,user_id=owner}
	voice_job: Voice_Note_Job
	if event.kind==.Media {
		media_note: string
		media_err: domain.Domain_Error
		media,media_note,media_err = seal_canonical_channel_media(s,owner,binding.binding_id,id,provider,event)
		if media_err.code!=.None do return {.Retry,"",{}},media_err
		if media.token!="" && !content.artifact_storage_fits(svc,owner,len(media.token)) {
			// storage.artifacts is full (budgets Q6): the message is delivered
			// with a note in place of the attachment instead of being retried.
			delete(media.token)
			media.token=""
			media_note=CHANNEL_MEDIA_STORAGE_FULL
		}
		message.kind=.Text
		if event.media.kind==.Voice || event.media.kind==.Audio {
			if media.token=="" {
				if media_note!="not transcribed: too large" && media_note!=CHANNEL_MEDIA_STORAGE_FULL do media_note="not transcribed: audio unavailable"
			} else if media.duration_s>contracts.VOICE_NOTE_MAX_SECONDS {
				media_note="not transcribed: too long"
			} else {
				reason: string
				voice_job, reason = prepare_voice_note(s,auth,provider)
				if reason=="" do reason=contracts.VOICE_NOTE_GENERIC_FAILURE
				media_note=strings.concatenate({"not transcribed: ",reason},context.temp_allocator)
			}
		}
		if media_note!="" {
			message.text=channel_media_body(event.text,media_note)
		} else if message.text=="" {
			message.text="Attachment"
		}
	}
	sealed_source: Channel_Vault_Prepared
	token, seal_err := seal_channel_input(s,owner,binding.binding_id,id,provider,message,&sealed_source)
	defer delete(token)
	if seal_err.code != .None {
		if used,used_err := iface.bot_channel_conversion_origin_exists(s.repo,binding.binding_id,event.update_key,id); used && used_err.code==.None {
			return {.Handled,strings.clone(id),{}},{}
		}
		return {.Retry,"",{}},seal_err
	}

	rate_fallback: string
	defer delete(rate_fallback)
	if voice_job.bridge_id!="" {
		rate_message := message
		rate_message.text=channel_media_body(event.text,"not transcribed: hourly limit")
		limited_source: Channel_Vault_Prepared
		rate_fallback,seal_err=seal_channel_input(s,owner,binding.binding_id,id,provider,rate_message,&limited_source)
		if seal_err.code!=.None do return {.Retry,"",{}},seal_err
		if limited_source!=sealed_source do return {.Retry,"",{}},bots_detail_error(.Conflict,"channel_media_source_changed")
	}
	if media.token!="" && media.source!=sealed_source {
		return {.Retry,"",{}},bots_detail_error(.Conflict,"channel_media_source_changed")
	}
	uow, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {.Retry,"",{}},begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	if used,used_err := iface.bot_channel_conversion_origin_exists(&uow.repos.bots,binding.binding_id,event.update_key,id); used_err.code != .None {
		return {.Retry,"",{}},used_err
	} else if used {
		return {.Handled,strings.clone(id),{}},{}
	}
	prepared, source_err := read_channel_conversion_source(s,uow.repos,owner,binding.binding_id,event.update_key,id,"")
	if source_err.code != .None do return {.Retry,"",{}},source_err
	if prepared != sealed_source || prepared.request.activation_generation != activation.generation || prepared.request.binding_generation != grant.binding_generation ||
	   prepared.request.conversation_id != activation.conversation_id || prepared.provider != provider ||
	   !canonical_channel_sender_matches(provider,prepared.recipient,prepared.external_user_id,event) {
		return {.Retry,"",{}},bots_detail_error(.Conflict,"channel_origin_changed")
	}
	local := svc^
	local.content=&uow.repos.content
	local.agents=&uow.repos.agents
	artifacts, artifact_id: string
	if media.token!="" {
		kind := domain.channel_media_kind_text(domain.Channel_Media_Kind(event.media.kind))
		art, created, art_err := content.create_artifact(&local,auth,{
			kind=kind,name="Channel attachment",mime=media.mime,content=media.token,
			origin_kind="conversation_chat",origin_ref=activation.conversation_id,
			agent_instance_id=activation.agent_instance_id,
		})
		if !created do return {.Retry,"",{}},art_err
		artifact_id = art.artifact_id
		raw, enc_err := json.marshal([]string{artifact_id},allocator=context.temp_allocator)
		if enc_err!=nil do return {.Retry,"",{}},bots_detail_error(.Internal_Error,"channel_attachment_encode_failed")
		artifacts=string(raw)
	}
	hold := false
	body := token
	if voice_job.bridge_id!="" {
		hold = voice_note_rate_allowed(local.content,domain.User_ID(owner),platform.clock_now(s.clock))
		if !hold do body=rate_fallback
	}
	m,saved,save_err := content.persist_user_message(&local,auth,activation.conversation_id,{body=body,artifact_ids_json=artifacts},id,activation.generation if hold else 0)
	if !saved do return {.Retry,"",{}},save_err
	if origin_err := iface.bot_channel_conversion_origin_insert(&uow.repos.bots,{id,binding.binding_id,event.update_key,event.external_message_id}); origin_err.code != .None {
		return {.Retry,"",{}},origin_err
	}
	if quote_err := record_canonical_quote(&uow.repos.bots,event,provider,binding.binding_id,owner,activation.conversation_id,id); quote_err.code!=.None {
		return {.Retry,"",{}},quote_err
	}
	if updated, update_err := iface.content_set_authenticated_channel_origin(local.content,m.owner_user_id,m.conversation_id,id,provider,binding.binding_id); !updated {
		return {.Retry,"",{}},update_err
	}
	if provider==domain.CHANNEL_PROVIDER_WHATSAPP && uow.repos.bots.canonical_binding_touch!=nil {
		if touch_err := uow.repos.bots.canonical_binding_touch(uow.repos.bots.ctx,binding.binding_id,event.provider_time); touch_err.code!=.None {
			return {.Retry,"",{}},touch_err
		}
	}
	committed, commit_err := bots_uow_commit(&uow)
	if !committed do return {.Retry,"",{}},commit_err
	if hold {
		body, metadata, reason := voice_note_transcribe(s,svc,voice_job,artifact_id,m.body)
		// A bounded, authenticated failure may replace only the presealed
		// fallback body. In all other cases the durable generic note survives.
		if reason!="" do metadata=""
		final, won, _, finish_err := content.finalize_transcribing_user_message(svc,m,body,metadata)
		if finish_err.code!=.None || !won {
			return {.Handled,strings.clone(id),{.Pending,"transcribing"}},{}
		}
		m=final
	}
	publish_canonical_channel_change(s,m,"message_created")
	if m.message_status=="transcription_cancelled" do return {.Handled, strings.clone(id),{.Pending,m.message_status}},{}
	delivery := deliver_canonical_message(s,svc,auth,m,activation.generation)
	if delivery.state==.Pending && s.repo.channel_queue_feedback!=nil {
		_ = s.repo.channel_queue_feedback(s.repo.ctx,id)
	}
	return {.Handled,strings.clone(id),delivery},{}
}

// Telegram's bot-scoped update counter prevents a delayed pre-pair event in
// the same second from being admitted after a replacement pairing.
telegram_update_after_pairing :: proc(event, paired: string) -> bool {
	e := strings.last_index_byte(event,':')
	p := strings.last_index_byte(paired,':')
	if e<0 || p<0 || event[:e]!=paired[:p] || !strings.has_prefix(event[:e],"telegram:") do return false
	next, ok_next := strconv.parse_u64(event[e+1:])
	last, ok_last := strconv.parse_u64(paired[p+1:])
	return ok_next && ok_last && next>last
}

channel_media_body :: proc(caption,note: string) -> string {
	if caption=="" do return note
	room := contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT - len(note) - 2
	cut := min(len(caption),room)
	for cut<len(caption) && cut>0 && caption[cut]&0xc0==0x80 do cut-=1
	return strings.concatenate({caption[:cut],"\n\n",note},context.temp_allocator)
}
