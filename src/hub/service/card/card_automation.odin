package card

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import agent_service "odin_test:hub/service/agent"

// Automation delivery alerts (F3). The actions package writes these cards
// (src/hub/service/actions/delivery_alert.odin) with a deterministic id that
// card creation can never produce (generated ids are crd_<hex>), so the id and
// the provider together identify a system alert; a user or agent card that
// merely claims the provider is not one.
AUTOMATION_ALERT_CARD_PREFIX :: "crd_automation_"

is_automation_alert_card :: proc(card: domain.Card) -> bool {
	return card.provider == domain.CARD_PROVIDER_AUTOMATION_DELIVERY && strings.has_prefix(string(card.card_id), AUTOMATION_ALERT_CARD_PREFIX)
}

// accept_automation_alert: with a Start agent action, start the alert's target
// instance as a user start, and accept the card only once the start succeeded,
// so a failed start stays visible for a retry. Without one, accepting
// acknowledges it. The instance comes from action_refs (written by the hub,
// not updatable); the agent service re-checks that it belongs to the caller.
// Start never replaces a running process: the card may be stale, so the
// instance must still be stopped now, and the start itself refuses a live
// process (if_live=Refuse under the lifecycle lock) instead of relaunching.
accept_automation_alert :: proc(s: ^Card_Service, auth: contracts.Auth_Context, card: domain.Card) -> (domain.Card, bool, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, false, domain.domain_error(.Forbidden, "only the user may act on an automation alert")
	if !strings.contains(card.operations_json, `"op":"agent.start"`) do return mark_card_accepted(s, card)
	instance_id := attention_json_field(card.action_refs_json, "agent_instance_id")
	if instance_id == "" do return {}, false, domain.domain_error(.Validation_Failed, "automation alert has no target agent")
	if s.agents == nil do return {}, false, domain.domain_error(.Internal_Error, "agent service is not configured")
	started_inst, started, err := agent_service.start_instance(s.agents, auth, instance_id, .User_Start)
	if !started do return {}, false, err
	domain.agent_instance_destroy(&started_inst)
	return mark_card_accepted(s, card)
}
