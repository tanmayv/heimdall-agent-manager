package bots

import "core:strings"
import "core:crypto"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import channel "odin_test:hub/service/channel"
import vault "odin_test:lib/vault"
import speech "odin_test:lib/speech"

Channel_Vault_Exchange :: struct {
	ctx: rawptr,
	run: proc(ctx: rawptr, generation: int, req: contracts.Bot_Channel_Vault_Request) -> (contracts.Bot_Channel_Vault_Result, bool),
}

// A provider adapter may use the borrowed UTF-8 text during the callback.
// The conversion does not perform a provider send or decide its disposition.
Bound_Reply_Consumer :: struct {
	ctx: rawptr,
	accept: proc(ctx: rawptr, provider, recipient, text: string),
	accept_prepared: proc(ctx: rawptr, prepared: Channel_Vault_Prepared, authority: Channel_Vault_Authority, text: string),
}

// Called by verified channel intake before any message/spool write. The caller
// owns the returned ordinary vault envelope and its provider-event receipt.
seal_channel_input :: proc(s: ^Bots_Service, owner, binding_id, input_message_id, provider: string, event: channel.Inbound, snapshot: ^Channel_Vault_Prepared = nil) -> (string, domain.Domain_Error) {
	if event.kind != .Text || event.external_chat_id == "" || event.external_user_id == "" ||
	   len(event.text) == 0 || len(event.text) > contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT || !utf8.valid_string(event.text) {
		return "", bots_detail_error(.Validation_Failed, "channel_vault_invalid_input")
	}
	return convert_channel_text(s, {owner=owner, binding=binding_id, input=input_message_id, provider=provider, event=event}, {}, snapshot)
}

// The originating message and destination are resolved from durable records.
// No caller-selected ciphertext, recipient or proof enters the open path.
with_bound_channel_reply :: proc(s: ^Bots_Service, owner, reply_message_id: string, consumer: Bound_Reply_Consumer) -> domain.Domain_Error {
	if reply_message_id == "" || (consumer.accept == nil && consumer.accept_prepared == nil) do return bots_detail_error(.Validation_Failed, "channel_vault_invalid_reply")
	_, err := convert_channel_text(s, {owner=owner, reply=reply_message_id}, consumer)
	return err
}

@(private="file")
Conversion_Intent :: struct {
	owner, binding, input, provider, reply: string,
	event: channel.Inbound,
	media: []byte,
	artifact_media: bool,
}

// Read both authorities in one transaction. Release the transaction before
// writing to a socket, waiting for the bridge, or invoking the recipient.
@(private="file")
channel_conversion_snapshot :: proc(s: ^Bots_Service, intent: Conversion_Intent) -> (Channel_Vault_Prepared, Channel_Vault_Authority, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	uow, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, {}, begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	prepared, err := read_channel_conversion_source(s, uow.repos, intent.owner, intent.binding, intent.event.update_key, intent.input, intent.reply)
	if err.code != .None do return {}, {}, err
	if intent.reply == "" && (prepared.provider != intent.provider || !canonical_channel_sender_matches(intent.provider,prepared.recipient,prepared.external_user_id,intent.event)) {
		return {}, {}, bots_detail_error(.Forbidden, "channel_vault_origin_mismatch")
	}
	authority, auth_err := channel_vault_authority(s, intent.owner, prepared.bridge_id)
	if auth_err.code != .None do return {}, {}, auth_err
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, {}, commit_err
	return prepared, authority, {}
}

@(private="file")
convert_channel_text :: proc(s: ^Bots_Service, intent: Conversion_Intent, consumer: Bound_Reply_Consumer, snapshot: ^Channel_Vault_Prepared = nil) -> (string, domain.Domain_Error) {
	initial, authority, ref_err := channel_conversion_snapshot(s, intent)
	if ref_err.code != .None do return "", ref_err
	req := initial.request
	req.vault_id, req.vault_epoch = authority.vault_id, authority.vault_epoch
	if intent.reply == "" do req.body = intent.event.text
	if len(intent.media) > 0 {
		req.operation = "seal_media"
		if intent.artifact_media && len(intent.media) > contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT {
			if !authority.artifact_seal do return "", bots_detail_error(.Bridge_Offline, "channel_media_artifact_unsupported")
			req.operation = contracts.BOT_CHANNEL_ARTIFACT_OPERATION
		}
		req.body = string(intent.media)
	}
	if s.channel_vault_exchange.run == nil do return "", bots_detail_error(.Bridge_Offline, "channel_vault_bridge_unavailable")
	result, received := s.channel_vault_exchange.run(s.channel_vault_exchange.ctx, authority.connection_generation, req)
	defer contracts.bot_channel_vault_result_destroy(&result)
	if !received do return "", bots_detail_error(.Bridge_Timeout, "channel_vault_exchange_unavailable")
	// A bridge may have finished after pairing, placement or the vault changed.
	// Always resolve the original references again before releasing any bytes.
	current, now, current_err := channel_conversion_snapshot(s, intent)
	if current_err.code != .None do return "", current_err
	if current != initial do return "", bots_detail_error(.Conflict, "channel_vault_source_changed")
	if now != authority do return "", bots_detail_error(.Conflict, "channel_vault_authority_changed")
	if result.operation != req.operation do return "", bots_detail_error(.Conflict, "channel_vault_operation_mismatch")
	switch result.status {
	case "ok":
	case "vault_locked", "key_unavailable": return "", domain.vault_locked_error(initial.bridge_id)
	case "stale_placement": return "", bots_detail_error(.Conflict, "channel_vault_placement_changed")
	case "owner_mismatch", "invalid_scope": return "", bots_detail_error(.Forbidden, "channel_vault_scope_refused")
	case: return "", bots_detail_error(.Validation_Failed, "channel_vault_invalid_response")
	}
	if intent.reply != "" {
		if len(result.body) == 0 || len(result.body) > contracts.bot_channel_vault_result_limit(req.operation) || !utf8.valid_string(result.body) do return "", bots_detail_error(.Validation_Failed, "channel_vault_invalid_response")
		if consumer.accept_prepared!=nil do consumer.accept_prepared(consumer.ctx,current,now,result.body)
		else do consumer.accept(consumer.ctx,current.provider,current.recipient,result.body)
		return "", {}
	}
	if len(result.body) > contracts.bot_channel_vault_result_limit(req.operation) do return "", bots_detail_error(.Validation_Failed, "channel_vault_invalid_response")
	vid, epoch, cipher, parsed := vault.envelope_parse(result.body, context.temp_allocator)
	defer delete(cipher, context.temp_allocator)
	expected, valid_id := vault.vault_id_from_hex(authority.vault_id)
	if parsed != .Ok || !valid_id || vid != expected || epoch != authority.vault_epoch || len(cipher) != len(req.body) + vault.HEADER_BYTES {
		return "", bots_detail_error(.Validation_Failed, "channel_vault_invalid_envelope")
	}
	if snapshot != nil do snapshot^ = current
	return strings.clone(result.body), {}
}

Canonical_Media_Seal :: struct {
	token, mime: string,
	source: Channel_Vault_Prepared,
	duration_s: f64,
}

// Only the exact verified provider update may fetch its media. We request at
// one scoped vault conversion and use the normal artifact envelope. Large
// voice media uses the artifact-sized wire lane, not chunked storage.
seal_canonical_channel_media :: proc(s: ^Bots_Service, owner, binding, input, provider: string, event: channel.Inbound) -> (Canonical_Media_Seal,string,domain.Domain_Error) {
	a := bots_adapter(s,provider)
	if a==nil || a.media_fetch==nil || event.media.file_ref=="" do return {},"Attachment unavailable.",{}
	voice := event.media.kind == .Voice || event.media.kind == .Audio
	too_large := "not transcribed: too large" if voice else "Attachment exceeds the current channel upload limit."
	max_bytes := i64(contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT)
	if voice do max_bytes = i64(contracts.ARTIFACT_MAX_CONTENT_BYTES)
	if a.media.fetch_max_bytes > 0 do max_bytes = min(max_bytes, a.media.fetch_max_bytes)
	if event.media.size > max_bytes do return {},too_large,{}
	intent := Conversion_Intent{owner=owner,binding=binding,input=input,provider=provider,event=event,artifact_media=voice}
	initial, authority, auth_err := channel_conversion_snapshot(s,intent)
	if auth_err.code!=.None do return {},"",auth_err
	if !canonical_channel_sender_matches(provider,initial.recipient,initial.external_user_id,event) do return {},"",channel_conversion_denied()
	f, provider_err := a.media_fetch(a.ctx,event.media.file_ref,max_bytes)
	defer {
		if len(f.bytes)>0 do crypto.zero_explicit(raw_data(f.bytes),len(f.bytes))
		delete(f.bytes)
		delete(f.mime)
	}
	#partial switch provider_err.kind {
	case .None:
	case .Media_Too_Large: return {},too_large,{}
	case .Media_Unavailable,.Invalid_Request: return {},"Attachment unavailable.",{}
	case: return {},"",bots_detail_error(.Provider_Unavailable,"channel_media_fetch_pending")
	}
	if len(f.bytes)==0 do return {},"Attachment unavailable.",{}
	if len(f.bytes)>int(max_bytes) do return {},too_large,{}
	if voice && len(f.bytes)>contracts.BOT_CHANNEL_VAULT_MAX_PLAINTEXT && !authority.artifact_seal {
		return {},"Attachment unavailable.",{}
	}
	intent.media=f.bytes
	confirmed: Channel_Vault_Prepared
	token, conversion_err := convert_channel_text(s,intent,{},&confirmed)
	if conversion_err.code!=.None do return {},"",conversion_err
	if initial!=confirmed {
		delete(token)
		return {},"",bots_detail_error(.Conflict,"channel_media_source_changed")
	}
	mime := bots_media_mime(event.media.kind,f.mime if f.mime!="" else event.media.mime)
	if event.media.kind==.Image do mime=bots_media_sniff_image(f.bytes,mime)
	duration: f64
	if voice do _, duration = speech.audio_info(f.bytes)
	return {token,strings.clone(mime,context.temp_allocator),confirmed,duration},"",{}
}
