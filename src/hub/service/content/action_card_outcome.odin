package content

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

// Deciding an action card sends its agent the outcome as a user message. The hub
// marks that message, so it does not expire a question waiting in the same chat
// (the freshness rule: sqlite.QUESTION_FRESHNESS_ROW reads the same key). The
// client only names the card. Every fact is checked here, and an outcome that
// does not check out is an ordinary message.

// action_card_outcome_metadata returns the marker for the outcome of card_id in
// conversation c, or "". A marker is given once per card: the receipt keeps a
// decided card from covering a later, ordinary message. The caller must store
// the message when it gets one.
@(private)
action_card_outcome_metadata :: proc(s: ^Content_Service, auth: contracts.Auth_Context, c: domain.Chat_Conversation, card_id: string) -> string {
	if card_id == "" || s.cards == nil || s.content.claim_message_request == nil || !contracts.is_user_auth(auth) do return ""
	context.allocator = context.temp_allocator
	card, found, _ := iface.card_get(s.cards, domain.Card_ID(card_id))
	if !found || card.owner_user_id != c.owner_user_id do return ""
	switch card.status {
	case domain.CARD_STATUS_ACCEPTED, domain.CARD_STATUS_REJECTED, domain.CARD_STATUS_DISCARDED: // Reject in chat discards
	case: return ""
	}
	if !action_card_sent_by(s, card, c.agent_instance_id) do return ""
	receipt := strings.concatenate({"action_card_outcome:", string(card.card_id)})
	if first, err := s.content.claim_message_request(s.content.ctx, receipt); !first || err.code != .None do return ""
	marker: struct { action_card_outcome: struct { card_id: string } }
	marker.action_card_outcome.card_id = string(card.card_id)
	raw, err := json.marshal(marker)
	return string(raw) if err == nil else ""
}

// The agent attached the card to a chat message, or created it (action_refs of a
// created action card are written by the hub from its creator's token).
@(private = "file")
action_card_sent_by :: proc(s: ^Content_Service, card: domain.Card, instance_id: string) -> bool {
	if instance_id == "" do return false
	sender, sent, _ := iface.content_action_card_sender(s.content, card.owner_user_id, string(card.card_id))
	if sent && sender == instance_id do return true
	if domain.card_kind_for_provider(card.provider) != domain.CARD_KIND_APPROVAL do return false
	return jsonx.extract_string(card.action_refs_json, "agent_instance_id", "", true) == instance_id
}
