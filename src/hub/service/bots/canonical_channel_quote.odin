package bots

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import channel "odin_test:hub/service/channel"
import content "odin_test:hub/service/content"
import vault "odin_test:lib/vault"

// Adapter-owned keys are provider:account:event. Neither a different bot
// account nor a provider's untrusted nested copy is evidence of an original.
channel_event_account :: proc(provider, update_key: string) -> string {
	start := len(provider)+1
	if len(update_key)<=start || update_key[:len(provider)]!=provider || update_key[len(provider)]!=':' do return ""
	tail := update_key[start:]
	end := strings.index_byte(tail,':')
	if end<=0 || end==len(tail)-1 do return ""
	for c in transmute([]byte)tail[:end] {
		if c<'0' || c>'9' do return ""
	}
	return tail[:end]
}

record_canonical_quote :: proc(repo: ^iface.Bot_Repository, event: channel.Inbound, provider, binding, owner, conversation, id: string) -> domain.Domain_Error {
	if !event.quote.present do return {}
	if repo.channel_quote_target==nil || repo.channel_quote_insert==nil do return domain.domain_error(.Internal_Error,"channel quote repository is not configured")
	target: string
	defer delete(target)
	if account := channel_event_account(provider,event.update_key); account!="" && event.quote.message_id!="" {
		err: domain.Domain_Error
		target, err = repo.channel_quote_target(repo.ctx,provider,account,binding,owner,conversation,event.quote.message_id)
		if err.code!=.None do return err
	}
	if target==id do return repo.channel_quote_insert(repo.ctx,id,"")
	return repo.channel_quote_insert(repo.ctx,id,target)
}

// Only the authenticated chat/message serializers call this projection. The
// original stays encrypted through the Hub; clients bound and open it locally.
channel_quote_display :: proc(raw: rawptr, m: domain.Chat_Message) -> content.Channel_Quote_Display {
	s := (^Bots_Service)(raw)
	if s==nil || s.repo==nil || s.repo.channel_quote_get==nil || m.direction!="user_to_agent" ||
	   !strings.has_prefix(m.message_id,"msg_channel_") {
		return {}
	}
	context.allocator=context.temp_allocator
	quote, found, err := s.repo.channel_quote_get(s.repo.ctx,string(m.owner_user_id),m.conversation_id,m.message_id)
	if !found || err.code!=.None do return {}
	if quote.target_message_id=="" do return {present=true}
	if _,_,_, parsed := vault.envelope_header(quote.sealed_body); parsed!=.Ok do return {present=true}
	return {true,quote.target_message_id,quote.sealed_body}
}
